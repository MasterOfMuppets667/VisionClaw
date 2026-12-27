import Foundation

/// Which action-agent backend the app talks to. Both speak the same protocol;
/// only the endpoint and token differ.
/// Order matters: `allCases` drives the picker, and the first segment reads as
/// the primary option. Cloud leads because it is the default.
enum AgentBackend: String, CaseIterable {
  case cloud = "Cloud"
  case selfHosted = "Self-hosted"
}

/// Which Live API architecture speaks. Natural is the native-audio model:
/// the most lifelike voice, but slower to first audio. Fast is the
/// half-cascade (streaming ASR + LLM + TTS), built for latency.
enum VoiceEngine: String, CaseIterable {
  /// OpenAI GPT-Live: speech to speech, hears tone and emotion. Separate API key.
  case chatgpt = "chatgpt"
  /// OpenAI Realtime (gpt-realtime-2.1): also speech to speech, and takes camera frames.
  case chatgptVision = "chatgptVision"
  case gemini4 = "gemini4"
  /// Gemini 4 Neon: test whether the Live API accepts it. If not, the server
  /// refuses at setup and the diagnostics show why.
  case neon = "neon"
  case natural = "natural"
  case fast = "fast"

  static let defaultsKey = "voiceEngine"

  var label: String {
    switch self {
    case .chatgpt: return "ChatGPT Live"
    case .chatgptVision: return "ChatGPT + kamera"
    case .gemini4: return "Gemini 4"
    case .neon: return "Gemini Neon (test)"
    case .natural: return "2.5 Natural"
    case .fast: return "2.5 Fast"
    }
  }

  var isOpenAI: Bool { self == .chatgpt || self == .chatgptVision }

  var modelPath: String {
    switch self {
    // Gemini 4 Live: same Live API endpoint, lower latency, thinking defaults
    // to MINIMAL when thinkingConfig is omitted. The 2.5 models below are being
    // retired by Google (announced for 13 Dec 2026) and stay only as a fallback.
    case .chatgpt: return "gpt-live-1.1"
    case .chatgptVision: return "gpt-realtime-2.1"
    case .gemini4: return "models/gemini-4-live"
    case .neon: return "models/gemini-4-neon"
    case .natural: return "models/gemini-2.5-flash-native-audio-preview-12-2025"
    case .fast: return "models/gemini-live-2.5-flash-preview"
    }
  }
}

/// Gemini 4 Live thinking level. Minimal (the default when thinkingConfig is
/// omitted) answers fastest; higher levels reason first and start speaking later.
enum ThinkingLevel: String, CaseIterable {
  case minimal, low, medium, high

  static let defaultsKey = "geminiThinkingLevel"

  var label: String {
    switch self {
    case .minimal: return "Szybko"
    case .low: return "Niskie"
    case .medium: return "Średnie"
    case .high: return "Wysokie"
    }
  }

  /// Value for generationConfig.thinkingConfig.thinkingLevel; nil = omit (minimal).
  var apiValue: String? { self == .minimal ? nil : rawValue }
}

/// OpenAI voices: API name + description (Playground Live, 2026-12-14). GPT-Live
/// takes all of them; the Realtime API only the classic set (`realtimeOK`).
/// No Polish voice exists: every one speaks Polish with its own accent.
enum OpenAIVoices {
  static let defaultsKey = "openAIVoice"
  static let all: [(name: String, info: String)] = [
    ("marin", "K, ożywiony"), ("willow", "K, ekspresyjny, irl."), ("gleam", "K, ciepły"),
    ("juni", "K, ekspresyjny, niem."), ("nuri", "K, ciepły, niem."), ("noeul", "K, lekki, kor."),
    ("brise", "K, wyraźny, fr."), ("halo", "K, bryt."), ("pearl", "K, austr."), ("calandria", "K, hiszp."),
    ("luciernaga", "K, hiszp."), ("bossa", "K, port."), ("nira", "K, miękki, hindi"), ("harema", "K, jap."),
    ("cedar", "M, pogodny"), ("ripple", "M, ciepły, austr."), ("vesper", "M, rzeczowy, bryt."),
    ("stone", "M, spokojny, irl."), ("meridian", "M, wyważony"), ("flitz", "M, zadziorny, niem."),
    ("sillage", "M, ciepły, fr."), ("tempo", "M, port."), ("shida", "M, jap."), ("compas", "M, hiszp."),
    ("hornero", "M, hiszp."), ("destello", "M, hiszp."),
    ("coral", "K, swobodny"), ("sage", "K, pewny siebie"), ("shimmer", "K, opanowany"), ("quartz", "K, austr."),
    ("delta", "K, płd. USA"), ("alloy", "M, zrównoważony"), ("ash", "M, luźny"), ("ballad", "M, wesoły"),
    ("echo", "M, ciekawski"), ("verse", "M, spokojny"), ("beacon", "M, filip."), ("cinder", "M, płd. USA"),
  ]
  static let realtimeOK: Set<String> = [
    "marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse",
  ]
}

/// Prebuilt Gemini voices (the TTS voice set the Live API accepts). Empty = the
/// model's default voice.
enum GeminiVoices {
  static let defaultsKey = "geminiVoiceName"
  static let all: [(name: String, style: String)] = [
    ("Zephyr", "jasny"), ("Puck", "energiczny"), ("Charon", "rzeczowy"), ("Kore", "stanowczy"),
    ("Fenrir", "pobudzony"), ("Leda", "młodzieńczy"), ("Orus", "stanowczy"), ("Aoede", "lekki"),
    ("Callirrhoe", "swobodny"), ("Autonoe", "jasny"), ("Enceladus", "z oddechem"), ("Iapetus", "wyraźny"),
    ("Umbriel", "swobodny"), ("Algieba", "gładki"), ("Despina", "gładki"), ("Erinome", "wyraźny"),
    ("Algenib", "chropawy"), ("Rasalgethi", "rzeczowy"), ("Laomedeia", "energiczny"), ("Achernar", "miękki"),
    ("Alnilam", "stanowczy"), ("Schedar", "równy"), ("Gacrux", "dojrzały"), ("Pulcherrima", "wyrazisty"),
    ("Achird", "przyjazny"), ("Zubenelgenubi", "luźny"), ("Vindemiatrix", "łagodny"), ("Sadachbia", "żywy"),
    ("Sadaltager", "z wiedzą"), ("Sulafat", "ciepły"),
  ]
}

/// Where video comes from. The app is a vision assistant first -- it opens
/// looking at the world through the phone -- and glasses are one capture
/// source, selected here, rather than a mode the user must decide about at
/// launch. Raw values are stored in UserDefaults under `captureSource`, which
/// views also observe via @AppStorage so a change applies without a relaunch.
enum CaptureSource: String, CaseIterable {
  case iPhoneCamera = "iphone"
  case glasses = "glasses"

  static let defaultsKey = "captureSource"

  var label: String {
    switch self {
    case .iPhoneCamera: return "iPhone Camera"
    case .glasses: return "Glasses"
    }
  }
}

final class SettingsManager {
  static let shared = SettingsManager()

  private let defaults = UserDefaults.standard

  private enum Key: String {
    case geminiAPIKey
    case agentBackend
    case openClawHost
    case openClawPort
    case openClawHookToken
    case openClawGatewayToken
    case cloudGatewayURL
    case cloudGatewayToken
    case geminiSystemPrompt
    case speakerOutputEnabled
    case videoStreamingEnabled
    case proactiveNotificationsEnabled
  }

  private init() {}

  // MARK: - Gemini

  var geminiAPIKey: String {
    get { defaults.string(forKey: Key.geminiAPIKey.rawValue) ?? Secrets.geminiAPIKey }
    set { defaults.set(newValue, forKey: Key.geminiAPIKey.rawValue) }
  }

  var geminiSystemPrompt: String {
    get { defaults.string(forKey: Key.geminiSystemPrompt.rawValue) ?? GeminiConfig.defaultSystemInstruction }
    set { defaults.set(newValue, forKey: Key.geminiSystemPrompt.rawValue) }
  }

  // MARK: - OpenClaw

  var openClawHost: String {
    get { defaults.string(forKey: Key.openClawHost.rawValue) ?? Secrets.openClawHost }
    set { defaults.set(newValue, forKey: Key.openClawHost.rawValue) }
  }

  var openClawPort: Int {
    get {
      let stored = defaults.integer(forKey: Key.openClawPort.rawValue)
      return stored != 0 ? stored : Secrets.openClawPort
    }
    set { defaults.set(newValue, forKey: Key.openClawPort.rawValue) }
  }

  var openClawHookToken: String {
    get { defaults.string(forKey: Key.openClawHookToken.rawValue) ?? Secrets.openClawHookToken }
    set { defaults.set(newValue, forKey: Key.openClawHookToken.rawValue) }
  }

  var openClawGatewayToken: String {
    get { defaults.string(forKey: Key.openClawGatewayToken.rawValue) ?? Secrets.openClawGatewayToken }
    set { defaults.set(newValue, forKey: Key.openClawGatewayToken.rawValue) }
  }

  // MARK: - Agent backend selection

  var voiceEngine: VoiceEngine {
    get {
      guard let raw = defaults.string(forKey: VoiceEngine.defaultsKey),
            let engine = VoiceEngine(rawValue: raw) else { return .gemini4 }
      return engine
    }
    set { defaults.set(newValue.rawValue, forKey: VoiceEngine.defaultsKey) }
  }
  var thinkingLevel: ThinkingLevel {
    get { ThinkingLevel(rawValue: defaults.string(forKey: ThinkingLevel.defaultsKey) ?? "") ?? .minimal }
    set { defaults.set(newValue.rawValue, forKey: ThinkingLevel.defaultsKey) }
  }

  /// Anthropic API key for the deep_think tool (Claude). Empty = tool off.
  var claudeAPIKey: String {
    get { defaults.string(forKey: "claudeAPIKey") ?? "" }
    set { defaults.set(newValue, forKey: "claudeAPIKey") }
  }

  /// OpenAI API key for the ChatGPT voice engine (GPT-Live).
  var openAIAPIKey: String {
    get { defaults.string(forKey: "openAIAPIKey") ?? "" }
    set { defaults.set(newValue, forKey: "openAIAPIKey") }
  }

  /// GPT-Live voice; fixed for a session once it starts.
  var openAIVoice: String {
    get { defaults.string(forKey: OpenAIVoices.defaultsKey) ?? "marin" }
    set { defaults.set(newValue, forKey: OpenAIVoices.defaultsKey) }
  }

  /// Claude effort for deep_think: low | medium | high.
  var claudeEffort: String {
    get { defaults.string(forKey: "claudeEffort") ?? "medium" }
    set { defaults.set(newValue, forKey: "claudeEffort") }
  }

  /// Prebuilt voice name for Gemini Live; empty means the model default.
  var geminiVoiceName: String {
    get { defaults.string(forKey: GeminiVoices.defaultsKey) ?? "" }
    set { defaults.set(newValue, forKey: GeminiVoices.defaultsKey) }
  }


  var captureSource: CaptureSource {
    get {
      guard let raw = defaults.string(forKey: CaptureSource.defaultsKey),
            let source = CaptureSource(rawValue: raw) else { return .iPhoneCamera }
      return source
    }
    set { defaults.set(newValue.rawValue, forKey: CaptureSource.defaultsKey) }
  }

  /// Cloud by default: the hosted gateway needs nothing installed and keeps
  /// working with the phone away from home, which self-hosting cannot do.
  var agentBackend: AgentBackend {
    get {
      guard let raw = defaults.string(forKey: Key.agentBackend.rawValue),
            let backend = AgentBackend(rawValue: raw) else { return .cloud }
      return backend
    }
    set { defaults.set(newValue.rawValue, forKey: Key.agentBackend.rawValue) }
  }

  /// Full base URL of the hosted gateway, scheme included (e.g. "https://gw.example.com" or "http://1.2.3.4:8788").
  var cloudGatewayURL: String {
    get { defaults.string(forKey: Key.cloudGatewayURL.rawValue) ?? Secrets.cloudGatewayURL }
    set { defaults.set(newValue, forKey: Key.cloudGatewayURL.rawValue) }
  }

  var cloudGatewayToken: String {
    get { defaults.string(forKey: Key.cloudGatewayToken.rawValue) ?? Secrets.cloudGatewayToken }
    set { defaults.set(newValue, forKey: Key.cloudGatewayToken.rawValue) }
  }

  // MARK: - Audio

  var speakerOutputEnabled: Bool {
    get { defaults.bool(forKey: Key.speakerOutputEnabled.rawValue) }
    set { defaults.set(newValue, forKey: Key.speakerOutputEnabled.rawValue) }
  }

  // MARK: - Video

  var videoStreamingEnabled: Bool {
    get { defaults.object(forKey: Key.videoStreamingEnabled.rawValue) as? Bool ?? true }
    set { defaults.set(newValue, forKey: Key.videoStreamingEnabled.rawValue) }
  }

  // MARK: - Notifications

  var proactiveNotificationsEnabled: Bool {
    get { defaults.object(forKey: Key.proactiveNotificationsEnabled.rawValue) as? Bool ?? true }
    set { defaults.set(newValue, forKey: Key.proactiveNotificationsEnabled.rawValue) }
  }

  // MARK: - Reset

  func resetAll() {
    for key in [Key.geminiAPIKey, .geminiSystemPrompt, .agentBackend, .openClawHost, .openClawPort,
                .openClawHookToken, .openClawGatewayToken, .cloudGatewayURL, .cloudGatewayToken,
                .speakerOutputEnabled, .videoStreamingEnabled,
                .proactiveNotificationsEnabled] {
      defaults.removeObject(forKey: key.rawValue)
    }
  }
}
