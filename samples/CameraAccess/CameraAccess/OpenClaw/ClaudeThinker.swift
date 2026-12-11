import Foundation
import UIKit

/// The "deep thinker" behind the deep_think tool. Gemini Live stays the fast
/// voice; hard tasks (solving problems, reading documents, careful translation)
/// go here with a sharp photo, and Gemini reads the answer back.
///
/// Raw HTTP to the Messages API: there is no official Anthropic SDK for Swift.
enum ClaudeThinker {
  static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
  static let model = "claude-opus-5-5"

  static var apiKey: String {
    SettingsManager.shared.claudeAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static var isConfigured: Bool { !apiKey.isEmpty }

  /// Appended to the Gemini system instruction when a Claude key is set, so the
  /// voice model knows when to hand a task over (the user's own prompt may say
  /// it has no tools).
  static let voiceGuidance = """
    Wyjątek od zasady, że nie masz narzędzi: masz narzędzie deep_think. Przekazuje ono trudne zadanie \
    do Claude, mocniejszego modelu, który dokładnie myśli i dostaje ostre zdjęcie z okularów. Używaj go, \
    gdy zadanie wymaga starannego rozumowania: rozwiązanie zadania, testu albo obliczeń, analiza albo \
    dokładne przetłumaczenie dokumentu lub dłuższego tekstu, porównanie opcji, pytanie wieloetapowe, \
    albo gdy użytkownik mówi „pomyśl", „zastanów się", „rozwiąż". Nie używaj go do zwykłej rozmowy, \
    krótkich opisów tego, co widać, ani do tłumaczenia mowy na żywo. Zanim go wywołasz, powiedz krótko \
    „Chwilę, sprawdzam". W argumencie question przekaż pełne pytanie użytkownika z potrzebnym kontekstem \
    rozmowy. Gdy wróci odpowiedź, przeczytaj ją naturalnie po polsku, nie zmieniając faktów ani liczb.
    """

  private static let systemPrompt = """
    Pomagasz osobie noszącej okulary Ray-Ban Meta. Dostajesz jej pytanie i zwykle zdjęcie z kamery \
    okularów, czyli to, na co właśnie patrzy. Twoją odpowiedź przeczyta na głos asystent głosowy, więc \
    pisz po polsku, zwykłym tekstem: bez markdownu, nagłówków, list, tabel i symboli. Najpierw podaj \
    wynik albo odpowiedź w jednym lub dwóch zdaniach, potem krótko uzasadnij. Trzymaj się około 120 słów, \
    chyba że zadanie wymaga więcej, na przykład tłumaczenie całego dokumentu. Liczby i wzory zapisuj tak, \
    jak się je czyta na głos. Jeśli zdjęcie jest nieczytelne albo nie pasuje do pytania, powiedz to wprost \
    i co poprawić, na przykład podejść bliżej albo ustawić kartkę prosto.
    """

  static func think(question: String, image: UIImage?) async -> ToolResult {
    let key = apiKey
    guard !key.isEmpty else {
      return .failure("Brak klucza Claude w ustawieniach aplikacji.")
    }

    var content: [[String: Any]] = []
    if let image, let jpeg = prepareJPEG(image) {
      content.append([
        "type": "image",
        "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()],
      ])
    }
    content.append(["type": "text", "text": question.isEmpty ? "Co tu widać?" : question])

    let body: [String: Any] = [
      "model": model,
      "max_tokens": 16000,
      "system": systemPrompt,
      "output_config": ["effort": SettingsManager.shared.claudeEffort],
      // Server-side refusal fallback: if a safety classifier declines, the API
      // re-runs the request on a fallback model inside the same call.
      "fallbacks": "default",
      "messages": [["role": "user", "content": content]],
    ]

    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.timeoutInterval = 120
    request.setValue(key, forHTTPHeaderField: "x-api-key")
    request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
    request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
    request.setValue("application/json", forHTTPHeaderField: "content-type")

    do {
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
      let started = Date()
      let (data, response) = try await URLSession.shared.data(for: request)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
      NSLog("[Claude] HTTP %d in %.1fs, request-id %@", status, Date().timeIntervalSince(started),
            (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "request-id") ?? "-")

      guard status == 200 else {
        let message = ((json["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(status)"
        switch status {
        case 401: return .failure("Klucz Claude jest nieprawidłowy (\(message)).")
        case 402, 403: return .failure("Brak dostępu albo środków na koncie API Claude (\(message)).")
        case 429: return .failure("Claude jest chwilowo przeciążony albo przekroczono limit. Spróbuj za chwilę.")
        default: return .failure("Claude zwrócił błąd: \(message)")
        }
      }
      if (json["stop_reason"] as? String) == "refusal" {
        return .failure("Claude odmówił odpowiedzi na to pytanie.")
      }
      let blocks = json["content"] as? [[String: Any]] ?? []
      let text = blocks
        .filter { ($0["type"] as? String) == "text" }
        .compactMap { $0["text"] as? String }
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return text.isEmpty ? .failure("Claude nie zwrócił odpowiedzi.") : .success(text)
    } catch {
      return .failure("Nie udało się połączyć z Claude: \(error.localizedDescription)")
    }
  }

  /// Long edge capped at 1568 px: the size Claude reads best, and far less
  /// upload and latency than a full-resolution glasses photo.
  private static func prepareJPEG(_ image: UIImage) -> Data? {
    let maxEdge: CGFloat = 1568
    let pixelWidth = image.size.width * image.scale
    let pixelHeight = image.size.height * image.scale
    guard pixelWidth > 0, pixelHeight > 0 else { return nil }
    let scale = min(1, maxEdge / max(pixelWidth, pixelHeight))
    let target = CGSize(width: (pixelWidth * scale).rounded(), height: (pixelHeight * scale).rounded())
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: target))
    }
    return resized.jpegData(compressionQuality: 0.9)
  }
}
