import Foundation
import UIKit

/// ChatGPT that sees: OpenAI Realtime API (gpt-realtime-2.1) over WebSocket.
///
/// Speech to speech like GPT-Live (the model hears the raw audio, tone and
/// emotion), and it also takes images: camera frames go in as `input_image`
/// conversation items, so it can comment on what the glasses see, the way the
/// ChatGPT app does with the camera on. The API takes stills, not video, so the
/// app sends a small frame every few seconds and a sharp one for look_closely.
///
/// Drop-in for GeminiLiveService. Protocol: openai-python `types/realtime`
/// (session.update, input_audio_buffer.append, conversation.item.create,
/// response.output_audio.delta, input_audio_buffer.speech_started,
/// response.function_call_arguments.done, response.done, error).
@MainActor
final class OpenAIRealtimeService: GeminiLiveService {
  static let baseURL = "wss://api.openai.com/v1/realtime"
  /// Ambient frames: small and cheap. Every frame is billed as input tokens and
  /// stays in context, so old ones are deleted (see `liveImageIds`).
  private static let ambientInterval: TimeInterval = 3
  private static let ambientLongEdge: CGFloat = 768
  private static let stillLongEdge: CGFloat = 1600
  private static let keptAmbientFrames = 2

  private var socket: URLSessionWebSocketTask?
  private var receiver: Task<Void, Never>?
  private var connectWaiter: CheckedContinuation<Bool, Never>?
  private let socketDelegate = RealtimeSocketDelegate()
  private var session: URLSession!
  private let outQueue = DispatchQueue(label: "openai.realtime.send", qos: .userInitiated)

  private var lastAmbientFrame = Date.distantPast
  private var liveImageIds: [String] = []
  private var transcribedByDelta: Set<String> = []

  override init() {
    super.init()
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 30
    session = URLSession(configuration: config, delegate: socketDelegate, delegateQueue: nil)
  }

  // MARK: - GeminiLiveService interface

  override func connect() async -> Bool {
    let key = OpenAILiveService.apiKey
    let model = SettingsManager.shared.voiceEngine.modelPath
    guard OpenAILiveService.isConfigured,
          let url = URL(string: "\(Self.baseURL)?model=\(model)") else {
      connectionState = .error("Brak klucza OpenAI w ustawieniach")
      return false
    }
    connectionState = .connecting
    lastCloseReason = nil
    liveImageIds = []
    transcribedByDelta = []

    return await withCheckedContinuation { (waiter: CheckedContinuation<Bool, Never>) in
      self.connectWaiter = waiter

      socketDelegate.onOpen = { [weak self] in
        Task { @MainActor in
          guard let self else { return }
          self.connectionState = .settingUp
          self.startReceiving()
          self.sendSessionUpdate()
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

      var request = URLRequest(url: url)
      request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
      socket = session.webSocketTask(with: request)
      socket?.resume()
      DiagLog.log("ChatGPT+kamera: łączę z \(model)")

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
      let pcm = OpenAILiveService.upsample16to24(data)
      self?.sendJSON(["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
    }
  }

  /// Ambient frames (called about once a second) are thinned to one every few
  /// seconds at low detail. A still from look_closely (high JPEG quality) always
  /// goes, at high detail.
  override func sendVideoFrame(image: UIImage, quality: CGFloat = GeminiConfig.videoJPEGQuality) {
    guard connectionState == .ready else { return }
    let isStill = quality >= GeminiConfig.stillJPEGQuality
    if !isStill {
      guard Date().timeIntervalSince(lastAmbientFrame) >= Self.ambientInterval else { return }
      lastAmbientFrame = Date()
    }
    let id = "img" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20))
    if !isStill {
      liveImageIds.append(id)
      while liveImageIds.count > Self.keptAmbientFrames {
        let old = liveImageIds.removeFirst()
        sendJSON(["type": "conversation.item.delete", "item_id": old])
      }
    }
    let edge = isStill ? Self.stillLongEdge : Self.ambientLongEdge
    outQueue.async { [weak self] in
      guard let jpeg = Self.resized(image, longEdge: edge).jpegData(compressionQuality: quality) else { return }
      self?.sendJSON([
        "type": "conversation.item.create",
        "item": [
          "id": id,
          "type": "message",
          "role": "user",
          "content": [[
            "type": "input_image",
            "image_url": "data:image/jpeg;base64," + jpeg.base64EncodedString(),
            "detail": isStill ? "high" : "low",
          ]],
        ] as [String: Any],
      ])
    }
  }

  /// Router answers in Gemini's toolResponse shape -> function_call_output,
  /// then ask for the spoken reply.
  override func sendToolResponse(_ response: [String: Any]) {
    guard let tool = response["toolResponse"] as? [String: Any],
          let first = (tool["functionResponses"] as? [[String: Any]])?.first,
          let callId = first["id"] as? String else { return }
    let body = first["response"] as? [String: Any] ?? [:]
    let output = (try? JSONSerialization.data(withJSONObject: body))
      .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    sendJSON([
      "type": "conversation.item.create",
      "item": ["type": "function_call_output", "call_id": callId, "output": output],
    ])
    sendJSON(["type": "response.create"])
  }

  override func sendTextMessage(_ text: String) {
    guard connectionState == .ready else { return }
    sendJSON([
      "type": "conversation.item.create",
      "item": [
        "type": "message", "role": "user",
        "content": [["type": "input_text", "text": text]],
      ] as [String: Any],
    ])
    sendJSON(["type": "response.create"])
  }

  // MARK: - Session

  private func sendSessionUpdate() {
    let settings = SettingsManager.shared
    // GPT-Live-only voices (willow, juni...) are not accepted here.
    let voice = OpenAIVoices.realtimeOK.contains(settings.openAIVoice) ? settings.openAIVoice : "marin"
    let format: [String: Any] = ["type": "audio/pcm", "rate": OpenAILiveService.audioRate]
    var instructions = GeminiConfig.systemInstruction + "\n\n" + Self.voiceGuidance
    if ClaudeThinker.isConfigured { instructions += "\n\n" + ClaudeThinker.voiceGuidance }

    let tools: [[String: Any]] = ToolDeclarations.allDeclarations().map { decl in
      var tool: [String: Any] = ["type": "function"]
      tool["name"] = decl["name"]
      tool["description"] = decl["description"]
      tool["parameters"] = decl["parameters"]
      return tool
    }

    sendJSON([
      "type": "session.update",
      "session": [
        "type": "realtime",
        "instructions": instructions,
        "output_modalities": ["audio"],
        "audio": [
          "input": [
            "format": format,
            "transcription": ["model": "gpt-4o-mini-transcribe"],
            "turn_detection": ["type": "semantic_vad", "eagerness": "auto"],
          ] as [String: Any],
          "output": ["format": format, "voice": voice],
        ] as [String: Any],
        "tools": tools,
        "tool_choice": "auto",
      ] as [String: Any],
    ])
  }

  static let voiceGuidance = """
    Rozmawiasz głosem. Słyszysz prawdziwy głos użytkownika: zwracaj uwagę na ton, emocje i tempo i \
    odpowiadaj naturalnie, z emocjami, jak żywy rozmówca. Co kilka sekund dostajesz małe zdjęcie z kamery \
    okularów — to, na co użytkownik teraz patrzy. Możesz je komentować, gdy pyta, co widzisz. Do czytania \
    drobnego tekstu użyj narzędzia look_closely, które przysyła ostre zdjęcie.
    """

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
        if let error { NSLog("[Realtime] send failed: %@", error.localizedDescription) }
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
    case "session.updated":
      if connectionState != .ready {
        connectionState = .ready
        DiagLog.log("ChatGPT+kamera: sesja gotowa")
        finishConnect(true)
      }

    case "response.output_audio.delta":
      guard let b64 = json["delta"] as? String, let audio = Data(base64Encoded: b64) else { return }
      isModelSpeaking = true
      onAudioReceived?(audio)

    case "response.output_audio_transcript.delta":
      if let delta = json["delta"] as? String, !delta.isEmpty { onOutputTranscription?(delta) }

    case "conversation.item.input_audio_transcription.delta":
      if let delta = json["delta"] as? String, !delta.isEmpty {
        if let item = json["item_id"] as? String { transcribedByDelta.insert(item) }
        onInputTranscription?(delta)
      }

    case "conversation.item.input_audio_transcription.completed":
      let item = json["item_id"] as? String ?? ""
      if !transcribedByDelta.contains(item), let transcript = json["transcript"] as? String, !transcript.isEmpty {
        onInputTranscription?(transcript)
      }

    case "input_audio_buffer.speech_started":
      // The server cancels its reply itself; drop what is still queued here.
      if isModelSpeaking {
        isModelSpeaking = false
        onInterrupted?()
      }

    case "response.function_call_arguments.done":
      guard let callId = json["call_id"] as? String, let name = json["name"] as? String else { return }
      let argsText = json["arguments"] as? String ?? "{}"
      let args = (try? JSONSerialization.jsonObject(with: Data(argsText.utf8))) as? [String: Any] ?? [:]
      DiagLog.log("ChatGPT+kamera: narzędzie \(name)")
      onToolCall?(GeminiToolCall(functionCalls: [GeminiFunctionCall(id: callId, name: name, args: args)]))

    case "response.done":
      isModelSpeaking = false
      onTurnComplete?()

    case "error":
      let error = json["error"] as? [String: Any] ?? [:]
      let message = (error["message"] as? String) ?? "nieznany błąd"
      let code = (error["code"] as? String) ?? "?"
      DiagLog.log("ChatGPT+kamera błąd [\(code)]: \(message)")
      if connectionState != .ready {
        lastCloseReason = "\(code): \(message)"
        connectionState = .error("OpenAI: \(message)")
        finishConnect(false)
      }

    default:
      break
    }
  }

  nonisolated static func resized(_ image: UIImage, longEdge: CGFloat) -> UIImage {
    let size = image.size
    let longest = max(size.width, size.height)
    guard longest > longEdge, longest > 0 else { return image }
    let scale = longEdge / longest
    let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1
    return UIGraphicsImageRenderer(size: target, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: target))
    }
  }
}

private final class RealtimeSocketDelegate: NSObject, URLSessionWebSocketDelegate {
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
