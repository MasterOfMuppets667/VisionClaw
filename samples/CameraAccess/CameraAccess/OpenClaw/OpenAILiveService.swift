import Foundation
import UIKit

/// ChatGPT voice in the glasses: OpenAI GPT-Live over a primary WebSocket.
///
/// Speech to speech: the model hears the raw microphone audio (tone, emotion,
/// laughter), not a transcript, and answers with its own expressive voice.
///
/// Drop-in for GeminiLiveService: the session view model keeps calling the same
/// methods and callbacks. Differences hidden here:
/// - GPT-Live takes no images. Anything about what the glasses see, and every
///   hard task, goes out as a client delegation: the app answers it with the
///   existing deep_think path (Claude + a sharp photo from the glasses) and
///   returns the result as speakable commentary.
/// - One audio format both ways: PCM16 24 kHz. The mic is captured at 16 kHz,
///   so it is upsampled here; playback already runs at 24 kHz.
/// - No turn-complete or interrupted events: inferred from the audio stream.
///
/// Protocol: openai-python `types/live` (session.start / session.started,
/// session.input_audio.append, session.output_audio.delta,
/// session.input_transcript.delta, session.output_transcript.delta,
/// session.delegation.created, session.commentary.append, error, session.closed).
@MainActor
final class OpenAILiveService: GeminiLiveService {
  static let endpoint = URL(string: "wss://api.openai.com/v1/live/sessions")!
  static let audioRate = 24000
  /// session.commentary.append is limited to 500 tokens.
  private static let maxCommentaryChars = 1200

  private var socket: URLSessionWebSocketTask?
  private var receiver: Task<Void, Never>?
  private var connectWaiter: CheckedContinuation<Bool, Never>?
  private let socketDelegate = OpenAISocketDelegate()
  private var session: URLSession!
  private let outQueue = DispatchQueue(label: "openai.live.send", qos: .userInitiated)

  private var lastAudioDelta = Date.distantPast
  private var lastUserSpeech = Date.distantPast
  private var turnEndCheck: Task<Void, Never>?
  private var bargeInCheck: Task<Void, Never>?
  /// Recent conversation, newest last: who spoke and what (from the live
  /// transcripts). It is the only way to know what a delegation is about:
  /// session.delegation.created carries an id, not the task text.
  private var transcript: [(user: Bool, text: String)] = []

  override init() {
    super.init()
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 30
    session = URLSession(configuration: config, delegate: socketDelegate, delegateQueue: nil)
  }

  nonisolated static var apiKey: String {
    SettingsManager.shared.openAIAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  nonisolated static var isConfigured: Bool { !apiKey.isEmpty && !apiKey.hasPrefix("YOUR_") }

  // MARK: - GeminiLiveService interface

  override func connect() async -> Bool {
    let key = Self.apiKey
    guard Self.isConfigured else {
      connectionState = .error("Brak klucza OpenAI w ustawieniach")
      return false
    }
    connectionState = .connecting
    lastCloseReason = nil
    transcript = []

    return await withCheckedContinuation { (waiter: CheckedContinuation<Bool, Never>) in
      self.connectWaiter = waiter

      socketDelegate.onOpen = { [weak self] in
        Task { @MainActor in
          guard let self else { return }
          self.connectionState = .settingUp
          self.startReceiving()
          self.sendStart()
        }
      }
      socketDelegate.onClose = { [weak self] code, reason in
        let text = reason.flatMap { String(data: $0, encoding: .utf8) } ?? "brak powodu"
        Task { @MainActor in
          guard let self else { return }
          if self.lastCloseReason == nil { self.lastCloseReason = "code \(code.rawValue): \(text)" }
          self.finishConnect(false)
          self.connectionState = .disconnected
          self.isModelSpeaking = false
          self.onDisconnected?("Połączenie zamknięte (code \(code.rawValue): \(text))")
        }
      }
      socketDelegate.onError = { [weak self] error in
        let text = error?.localizedDescription ?? "nieznany błąd"
        Task { @MainActor in
          guard let self else { return }
          self.finishConnect(false)
          self.connectionState = .error(text)
          self.isModelSpeaking = false
          self.onDisconnected?(text)
        }
      }

      var request = URLRequest(url: Self.endpoint)
      request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
      socket = session.webSocketTask(with: request)
      socket?.resume()
      DiagLog.log("ChatGPT: łączę z \(SettingsManager.shared.voiceEngine.modelPath)")

      let attempt = socket
      Task {
        try? await Task.sleep(nanoseconds: 15_000_000_000)
        await MainActor.run {
          // A timer left over from an earlier attempt must not fail this one.
          guard self.socket === attempt else { return }
          self.finishConnect(false)
          if self.connectionState == .connecting || self.connectionState == .settingUp {
            self.connectionState = .error("Przekroczony czas łączenia z OpenAI")
          }
        }
      }
    }
  }

  override func disconnect() {
    if socket != nil, connectionState == .ready {
      sendJSON(["type": "session.close"])
    }
    turnEndCheck?.cancel()
    bargeInCheck?.cancel()
    receiver?.cancel()
    receiver = nil
    socket?.cancel(with: .normalClosure, reason: nil)
    socket = nil
    socketDelegate.onOpen = nil
    socketDelegate.onClose = nil
    socketDelegate.onError = nil
    onToolCall = nil
    onToolCallCancellation = nil
    connectionState = .disconnected
    isModelSpeaking = false
    finishConnect(false)
  }

  override func sendAudio(data: Data) {
    guard connectionState == .ready else { return }
    outQueue.async { [weak self] in
      let pcm = Self.upsample16to24(data)
      self?.sendJSON(["type": "session.input_audio.append", "audio": pcm.base64EncodedString()])
    }
  }

  /// GPT-Live has no image input. Frames are dropped; deep_think takes its own
  /// sharp photo when a delegation needs to see.
  override func sendVideoFrame(image: UIImage, quality: CGFloat = GeminiConfig.videoJPEGQuality) {}

  /// The router answers in Gemini's toolResponse shape. Translate it into a
  /// commentary for the delegation whose id became the call id.
  override func sendToolResponse(_ response: [String: Any]) {
    guard let tool = response["toolResponse"] as? [String: Any],
          let first = (tool["functionResponses"] as? [[String: Any]])?.first,
          let id = first["id"] as? String else { return }
    let body = first["response"] as? [String: Any] ?? [:]
    let text = (body["result"] as? String) ?? (body["error"] as? String) ?? "Nie udało się wykonać zadania."
    DiagLog.log("ChatGPT: odpowiedź na zlecenie (\(text.count) znaków)")
    sendCommentary(text, delegationId: id)
  }

  /// Proactive updates (finished tasks, reminders): something to say out loud.
  override func sendTextMessage(_ text: String) {
    guard connectionState == .ready else { return }
    sendCommentary(text, delegationId: nil)
  }

  // MARK: - Session

  private func sendStart() {
    let settings = SettingsManager.shared
    var instructions = GeminiConfig.systemInstruction + "\n\n" + Self.voiceGuidance
    if !ClaudeThinker.isConfigured {
      instructions += "\n\nUwaga: w ustawieniach nie ma klucza Claude, więc zlecenia nie zadziałają. "
        + "Gdy coś zlecisz i dostaniesz błąd, powiedz krótko, że trzeba wpisać klucz Claude w ustawieniach."
    }
    let voice = settings.openAIVoice
    let start: [String: Any] = [
      "type": "session.start",
      "session": [
        "model": settings.voiceEngine.modelPath,
        "instructions": instructions,
        "audio": [
          "format": ["type": "audio/pcm", "rate": Self.audioRate],
          "output": ["voice": voice.isEmpty ? "marin" : voice],
        ],
        // The app does the delegated work itself (Claude + photo).
        "delegation": ["type": "client"],
      ] as [String: Any],
    ]
    sendJSON(start)
  }

  /// Spoken guidance for GPT-Live. It cannot see, so seeing is delegated.
  static let voiceGuidance = """
    Mówisz głosem do osoby w okularach Ray-Ban Meta. Słyszysz jej prawdziwy głos: zwracaj uwagę na ton, \
    emocje i tempo i odpowiadaj naturalnie, z emocjami, jak żywy rozmówca. Odpowiadaj po polsku, chyba że \
    użytkownik poprosi inaczej. Sam nie widzisz obrazu z kamery. Masz jednak pomocnika, który widzi ostre \
    zdjęcie z okularów i dokładnie myśli. Zlecaj mu zadanie (delegacja), gdy: użytkownik pyta, co widzi, \
    co to jest, prosi o przeczytanie, opisanie albo przetłumaczenie tekstu przed sobą; gdy trzeba rozwiązać \
    zadanie, test albo obliczenia; gdy pytanie wymaga starannego rozumowania albo aktualnej wiedzy. Zanim \
    zlecisz, powiedz krótko coś w rodzaju „Chwilę, patrzę”. Gdy wróci wynik, przekaż go naturalnie, \
    nie zmieniając faktów ani liczb. Nie zgaduj, co jest na obrazie, zanim przyjdzie wynik. Zwykłą \
    rozmowę i tłumaczenie mowy na żywo prowadź sam, bez zleceń.
    """

  private func sendCommentary(_ text: String, delegationId: String?) {
    var content = text
    if content.count > Self.maxCommentaryChars {
      content = String(content.prefix(Self.maxCommentaryChars)) + "…"
    }
    sendJSON([
      "type": "session.commentary.append",
      "content": content,
      // Required, nullable: null = general context.
      "delegation_id": delegationId.map { $0 as Any } ?? NSNull(),
    ])
  }

  private func finishConnect(_ ok: Bool) {
    if let waiter = connectWaiter {
      connectWaiter = nil
      waiter.resume(returning: ok)
    }
  }

  private nonisolated func sendJSON(_ json: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: json),
          let string = String(data: data, encoding: .utf8) else { return }
    Task { @MainActor [weak self] in
      self?.socket?.send(.string(string)) { error in
        if let error { NSLog("[OpenAI] send failed: %@", error.localizedDescription) }
      }
    }
  }

  private func startReceiving() {
    receiver = Task { [weak self] in
      while !Task.isCancelled {
        guard let self, let socket = self.socket else { break }
        do {
          let message = try await socket.receive()
          switch message {
          case .string(let text): self.handle(text)
          case .data(let data): if let text = String(data: data, encoding: .utf8) { self.handle(text) }
          @unknown default: break
          }
        } catch {
          if !Task.isCancelled {
            self.finishConnect(false)
            self.connectionState = .disconnected
            self.isModelSpeaking = false
            self.onDisconnected?(error.localizedDescription)
          }
          break
        }
      }
    }
  }

  // MARK: - Server events

  private func handle(_ text: String) {
    guard let data = text.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let type = json["type"] as? String else { return }

    switch type {
    case "session.started":
      connectionState = .ready
      DiagLog.log("ChatGPT: sesja gotowa")
      finishConnect(true)

    case "session.output_audio.delta":
      guard let b64 = json["delta"] as? String, let audio = Data(base64Encoded: b64) else { return }
      lastAudioDelta = Date()
      isModelSpeaking = true
      onAudioReceived?(audio)
      scheduleTurnEnd()

    case "session.input_transcript.delta":
      guard let delta = json["delta"] as? String, !delta.isEmpty else { return }
      append(delta, user: true)
      lastUserSpeech = Date()
      onInputTranscription?(delta)
      if isModelSpeaking { checkBargeIn() }

    case "session.output_transcript.delta":
      guard let delta = json["delta"] as? String, !delta.isEmpty else { return }
      append(delta, user: false)
      onOutputTranscription?(delta)

    case "session.delegation.created":
      guard let delegation = json["delegation"] as? [String: Any],
            let id = delegation["id"] as? String,
            (delegation["target"] as? String ?? "client") == "client" else { return }
      delegate(id: id)

    case "error":
      let error = json["error"] as? [String: Any] ?? [:]
      let message = (error["message"] as? String) ?? "nieznany błąd"
      let code = (error["code"] as? String) ?? "?"
      DiagLog.log("ChatGPT błąd [\(code)]: \(message)")
      if connectionState != .ready {
        lastCloseReason = "\(code): \(message)"
        connectionState = .error("OpenAI: \(message)")
        finishConnect(false)
      }

    case "session.closed":
      let reason = json["reason"] as? String ?? "?"
      let usage = (json["usage"] as? [String: Any])?["seconds"] as? Double
      DiagLog.log("ChatGPT: sesja zamknięta (\(reason))" + (usage.map { ", \(Int($0)) s" } ?? ""))
      lastCloseReason = reason
      connectionState = .disconnected
      isModelSpeaking = false
      onDisconnected?("Sesja ChatGPT zamknięta: \(reason)")

    default:
      break
    }
  }

  /// Hand the delegation to the existing deep_think path. The task text is not
  /// in the event, so the question is the recent conversation.
  private func delegate(id: String) {
    Task { @MainActor in
      // Transcript deltas of the last words can trail the delegation event.
      try? await Task.sleep(nanoseconds: 300_000_000)
      let question = self.delegationQuestion()
      DiagLog.log("ChatGPT zleca zadanie Claude (id \(id.suffix(6)))")
      let call = GeminiFunctionCall(
        id: id, name: "deep_think",
        args: ["question": question, "include_photo": true])
      self.onToolCall?(GeminiToolCall(functionCalls: [call]))
    }
  }

  private func delegationQuestion() -> String {
    let lines = transcript.suffix(10).map { ($0.user ? "Użytkownik: " : "Asystent: ") + $0.text }
    let lastUser = transcript.last(where: { $0.user })?.text ?? ""
    return """
      Asystent głosowy przekazał Ci zadanie z rozmowy. Ostatnie wypowiedzi:
      \(lines.joined(separator: "\n"))

      Odpowiedz na ostatnią prośbę użytkownika: \(lastUser)
      """
  }

  private func append(_ delta: String, user: Bool) {
    if let last = transcript.last, last.user == user {
      transcript[transcript.count - 1].text += delta
    } else {
      transcript.append((user: user, text: delta))
      if transcript.count > 30 { transcript.removeFirst(transcript.count - 30) }
    }
  }

  /// No turn-complete event: the turn ends when audio stops arriving.
  private func scheduleTurnEnd() {
    turnEndCheck?.cancel()
    turnEndCheck = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 900_000_000)
      guard let self, !Task.isCancelled else { return }
      if Date().timeIntervalSince(self.lastAudioDelta) >= 0.85 {
        self.isModelSpeaking = false
        self.onTurnComplete?()
      }
    }
  }

  /// No interrupted event either. GPT-Live listens while it speaks; if the user
  /// talks and the server stops sending audio, it yielded the turn, so the
  /// audio still queued on the phone must go. A short "mhm" that the model talks
  /// over leaves playback alone.
  private func checkBargeIn() {
    bargeInCheck?.cancel()
    let spokeAt = lastUserSpeech
    bargeInCheck = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 500_000_000)
      guard let self, !Task.isCancelled else { return }
      if self.lastAudioDelta < spokeAt {
        self.isModelSpeaking = false
        self.onInterrupted?()
      }
    }
  }

  // MARK: - Audio

  /// PCM16 mono 16 kHz -> 24 kHz, linear interpolation (3 samples per 2).
  nonisolated static func upsample16to24(_ data: Data) -> Data {
    let count = data.count / 2
    guard count > 1 else { return data }
    var input = [Int16](repeating: 0, count: count)
    _ = input.withUnsafeMutableBytes { data.copyBytes(to: $0) }
    let outCount = count * 3 / 2
    var output = [Int16](repeating: 0, count: outCount)
    for j in 0..<outCount {
      let pos = Double(j) * 2.0 / 3.0
      let i = Int(pos)
      let frac = pos - Double(i)
      let a = Double(input[min(i, count - 1)])
      let b = Double(input[min(i + 1, count - 1)])
      output[j] = Int16(clamping: Int((a + (b - a) * frac).rounded()))
    }
    return output.withUnsafeBytes { Data($0) }
  }
}

private final class OpenAISocketDelegate: NSObject, URLSessionWebSocketDelegate {
  var onOpen: (() -> Void)?
  var onClose: ((URLSessionWebSocketTask.CloseCode, Data?) -> Void)?
  var onError: ((Error?) -> Void)?

  func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                  didOpenWithProtocol protocol: String?) {
    onOpen?()
  }

  func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                  didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
    onClose?(closeCode, reason)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error { onError?(error) }
  }
}
