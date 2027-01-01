import DeviceHubClient
import DeviceHubMedia
import Foundation
import ImageIO
import Observation
import Security
import UniformTypeIdentifiers

/// Services that accept the owner's own key. All use the same chat format.
enum AIProvider: String, CaseIterable, Identifiable {
    case apple, gemini, groq, openRouter, openAI, claude
    var id: String { rawValue }

    var name: String {
        switch self {
        case .apple: "Apple (on this iPhone)"
        case .gemini: "Google Gemini"
        case .groq: "Groq"
        case .openRouter: "OpenRouter"
        case .openAI: "OpenAI"
        case .claude: "Claude"
        }
    }
    var cost: String {
        switch self {
        case .apple: "Free. Private. Simple requests only."
        case .gemini, .groq, .openRouter: "Has a free plan with daily limits."
        case .openAI, .claude: "Paid. The company charges your account."
        }
    }
    var base: String {
        switch self {
        case .apple: ""
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .groq: "https://api.groq.com/openai/v1"
        case .openRouter: "https://openrouter.ai/api/v1"
        case .openAI: "https://api.openai.com/v1"
        case .claude: "https://api.anthropic.com/v1"
        }
    }
    var keyPage: URL? {
        switch self {
        case .apple: nil
        case .gemini: URL(string: "https://aistudio.google.com/apikey")
        case .groq: URL(string: "https://console.groq.com/keys")
        case .openRouter: URL(string: "https://openrouter.ai/settings/keys")
        case .openAI: URL(string: "https://platform.openai.com/api-keys")
        case .claude: URL(string: "https://platform.claude.com/settings/keys")
        }
    }
    /// Known to accept images. The owner can pick another one from the list.
    var suggested: String {
        switch self {
        case .gemini: "gemini-3.5-flash-lite"
        case .groq: "qwen/qwen3.8-27b"
        case .openRouter: "openrouter/free"
        case .claude: "claude-haiku-5-5"
        case .apple, .openAI: ""
        }
    }
    /// Shown before the first Start sharing.
    var sharingNotice: String {
        let what = self == .gemini
            ? "While sharing is on, your voice and your screen go to Google Gemini nonstop, including notifications."
            : "While sharing is on, the words you say and a picture of your screen for each request go to \(name), including notifications."
        let rules = self == .gemini || self == .openRouter
            ? " On free plans they may be used to improve AI, and people may review them." : " Their privacy rules apply, and paid plans charge you."
        return what + rules + (self == .gemini ? " You must be 18 or older." : "") + " Stop before opening banking, passwords or private chats."
    }
    var warning: String {
        let shared = "When you say “Sky”, SkyPhone sends your words and a picture of your screen to \(name)."
        switch self {
        case .apple: return "Nothing leaves this iPhone."
        case .gemini: return shared + " On the free plan, Google may use them to improve its products and people may review them. Google asks you not to send private information, and you must be 18 or older."
        case .openRouter: return shared + " OpenRouter passes them to other AI companies. Free models may keep or train on them."
        default: return shared + " Their privacy rules apply."
        }
    }
}

/// Keys stay in this iPhone's Keychain. They only go to the chosen company.
@MainActor @Observable final class AISettings {
    static let shared = AISettings()
    private static let store = UserDefaults.standard

    var provider: AIProvider { didSet { Self.store.set(provider.rawValue, forKey: "free.ai") } }
    private(set) var savedKeys: Set<AIProvider> = []
    private(set) var models: [AIProvider: [String]] = [:]
    private(set) var chosen: [AIProvider: String] = [:]
    private(set) var agreed: Set<AIProvider> = []
    var speaks: Bool { didSet { Self.store.set(!speaks, forKey: "free.ai.silent") } }

    private init() {
        provider = AIProvider(rawValue: Self.store.string(forKey: "free.ai") ?? "") ?? .gemini
        speaks = !Self.store.bool(forKey: "free.ai.silent")
        for item in AIProvider.allCases where item != .apple {
            if Self.readKey(item) != nil { savedKeys.insert(item) }
            if let model = Self.store.string(forKey: "free.ai.model." + item.rawValue) { chosen[item] = model }
            if Self.store.bool(forKey: "free.ai.agreed." + item.rawValue) { agreed.insert(item) }
            if Self.store.bool(forKey: Self.sharingKey(item)) { sharing.insert(item) }
        }
    }

    func model(for provider: AIProvider) -> String { chosen[provider] ?? provider.suggested }
    func choose(_ model: String, for provider: AIProvider) {
        chosen[provider] = model
        Self.store.set(model, forKey: "free.ai.model." + provider.rawValue)
    }
    func agree(_ yes: Bool, to provider: AIProvider) {
        if yes { agreed.insert(provider) } else { agreed.remove(provider) }
        Self.store.set(yes, forKey: "free.ai.agreed." + provider.rawValue)
    }

    /// Start sharing sends everything the owner says, so it has its own consent.
    private(set) var sharing: Set<AIProvider> = []
    private static func sharingKey(_ provider: AIProvider) -> String {
        provider == .gemini ? "free.ai.live.agreed" : "free.ai.share.agreed." + provider.rawValue
    }
    func share(_ yes: Bool, with provider: AIProvider) {
        if yes { sharing.insert(provider) } else { sharing.remove(provider) }
        Self.store.set(yes, forKey: Self.sharingKey(provider))
        if yes { agree(true, to: provider) }
    }
    var liveKey: String? { sharing.contains(.gemini) ? Self.readKey(.gemini) : nil }

    /// Nil means use Apple's on-device model.
    var brain: CloudBrain? {
        guard provider != .apple, agreed.contains(provider), !model(for: provider).isEmpty,
              let key = Self.readKey(provider) else { return nil }
        return CloudBrain(provider: provider, model: model(for: provider), key: key)
    }

    func save(_ entered: String, for provider: AIProvider) async throws {
        let key = entered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (10...400).contains(key.count), key.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else {
            throw GlideError("That doesn’t look like a key. Copy the whole key and paste it again.")
        }
        let found = try await CloudBrain(provider: provider, model: "", key: key).check()
        try Self.writeKey(key, provider)
        savedKeys.insert(provider)
        models[provider] = found
        if model(for: provider).isEmpty, let first = found.first(where: { $0.hasPrefix("gpt-") && $0.contains("mini") }) ?? found.first {
            choose(first, for: provider)
        }
    }

    func loadModels(for provider: AIProvider) async {
        guard models[provider] == nil, let key = Self.readKey(provider) else { return }
        models[provider] = try? await CloudBrain(provider: provider, model: "", key: key).check()
    }

    func removeKey(for provider: AIProvider) {
        SecItemDelete(Self.query(provider) as CFDictionary)
        savedKeys.remove(provider)
        models[provider] = nil
        agree(false, to: provider)
        share(false, with: provider)
    }

    private static func query(_ provider: AIProvider) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "SkyPhone") + ".ai-key",
         kSecAttrAccount as String: provider.rawValue]
    }
    private static func readKey(_ provider: AIProvider) -> String? {
        var search = query(provider)
        search[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    private static func writeKey(_ key: String, _ provider: AIProvider) throws {
        SecItemDelete(query(provider) as CFDictionary)
        var item = query(provider)
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw GlideError("Couldn’t save the key. Unlock your iPhone and try again.") }
    }
}

struct CloudBrain: Sendable {
    let provider: AIProvider
    let model: String
    fileprivate let key: String

    // No cookies, cache or saved responses.
    private static let http = URLSession(configuration: .ephemeral)

    private func request(_ path: String) throws -> URLRequest {
        guard let url = URL(string: provider.base + path) else { throw GlideError("This AI isn’t available.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        if provider == .claude {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> [String: Any] {
        let data: Data, response: URLResponse
        do { (data, response) = try await Self.http.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw GlideError("I couldn’t reach \(provider.name). Check your internet.") }
        let parsed = try? JSONSerialization.jsonObject(with: data)
        let json = parsed as? [String: Any] ?? (parsed as? [[String: Any]])?.first
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status), let json else {
            let reason = SkydiveAccessDenied.reason(in: json).map { " " + String($0.prefix(160)) } ?? ""
            switch status {
            case 401, 403: throw GlideError("\(provider.name) didn’t accept your key." + reason)
            case 402: throw GlideError("\(provider.name) needs credit on your account.")
            case 404: throw GlideError("\(provider.name) doesn’t have the model “\(model)”. Pick another one.")
            case 429: throw GlideError("You reached \(provider.name)’s limit. Wait a bit, or pick another AI.")
            case 500...: throw GlideError("\(provider.name) is having problems. Try again soon.")
            default: throw GlideError("\(provider.name) couldn’t do that." + reason)
            }
        }
        return json
    }

    /// Proves the key works and returns the models it can use.
    func check() async throws -> [String] {
        // OpenRouter lists models without a key, so check the key by itself.
        if provider == .openRouter { _ = try await send(try request("/key")) }
        let json = try await send(try request("/models"))
        let ids = (json["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            .map { $0.hasPrefix("models/") ? String($0.dropFirst(7)) : $0 }
        let other = ["embed", "tts", "audio", "whisper", "transcri", "realtime", "image", "imagen", "veo", "lyria", "live",
                     "moderation", "dall-e", "sora", "aqa", "guard", "translate", "orpheus"]
        return ids.filter { id in !other.contains { id.lowercased().contains($0) } }.sorted()
    }

    func next(goal: String, done: [String], recent: [String], labels: [ScreenLabel], picture: Data?) async throws -> String {
        let words = """
            Owner’s request: \(goal.prefix(600))
            Earlier in this conversation: \(recent.isEmpty ? "nothing" : recent.joined(separator: " | "))
            Actions already taken for this request: \(done.isEmpty ? "none" : done.suffix(12).joined(separator: "; "))
            \(picture == nil ? "The owner is on SkyPhone’s own screen. Open an app first, or answer."
                             : "Text on the screen now (number. text (x,y)):\n" + CloudAction.list(labels))
            """
        var content: [[String: Any]] = [["type": "text", "text": words]]
        if let picture {
            content.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + picture.base64EncodedString()]])
        }
        var body: [String: Any] = ["model": model, "messages": [
            ["role": "system", "content": CloudAction.instructions], ["role": "user", "content": content]]]
        if provider == .gemini { body["reasoning_effort"] = "low" }
        // Claude requires a limit. Others choose their own.
        if provider == .claude { body["max_tokens"] = 1024 }
        var request = try self.request("/chat/completions")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let json = try await send(request)
        let message = (json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
        if let text = message?["content"] as? String { return text }
        let parts = message?["content"] as? [[String: Any]] ?? []
        return parts.compactMap { $0["text"] as? String }.joined()
    }

    static func picture(_ frame: RemoteDisplayFrame) async -> Data? {
        await Task.detached(priority: .userInitiated) { () -> Data? in
            let data = NSMutableData()
            guard let file = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.6,
                                            kCGImageDestinationImageMaxPixelSize: 1200]
            CGImageDestinationAddImage(file, frame.image, options as CFDictionary)
            return CGImageDestinationFinalize(file) ? data as Data : nil
        }.value
    }
}
