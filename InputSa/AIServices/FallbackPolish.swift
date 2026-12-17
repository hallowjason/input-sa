import Foundation

/// Backup text polish on the user's own Mac mini (llama-server running
/// Gemma 4 E4B, OpenAI-compatible API), used when the selected Claude or Codex
/// CLI cannot polish. Pure parts only: settings, when to fall back, the usage
/// limit cool-down, host checks, request and response. Network code lives in
/// FallbackPolishService.
enum FallbackPolish {
    // MARK: Settings

    /// Unset means on, but only once a host is saved: the backup is the
    /// user's own server, so a new install without one never tries it.
    static let enabledKey = "com.inputsa.polishFallback"
    /// "name", "name:port" or an IPv4 address; must resolve to a Tailscale address.
    static let hostKey = "com.inputsa.polishFallback.host"
    /// Example shown in the empty host field; never used as a value.
    static let hostPlaceholder = "例如 my-mac-mini"
    static let defaultPort = 8742

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        guard !hostSetting(defaults).isEmpty else { return false }
        return defaults.object(forKey: enabledKey) == nil ? true : defaults.bool(forKey: enabledKey)
    }

    /// The saved host, or "" when none is set.
    static func hostSetting(_ defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: hostKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: When to fall back

    enum Reason: String, Equatable {
        case usageLimit, timeout, unavailable, blocked
    }

    /// Why the CLI result should be replaced by the backup, or nil when it
    /// should not. The CLI's own safety gates (managed or unverified CLI)
    /// still stop the CLI; the backup never runs any CLI, it sends the same
    /// prompt to the user's own server, so it does not get around them.
    /// Cancellation, oversized input and unrelated providers never fall back.
    static func reason(provider: APIKeyStore.PolishProvider, error: Error) -> Reason? {
        guard provider == .claude || provider == .codex else { return nil }
        guard let cli = error as? CLITextError else { return nil }
        switch cli {
        case .usageLimit: return .usageLimit
        case .timeout: return .timeout
        case .unavailable, .launchFailed, .nonzeroExit, .emptyOutput, .invalidOutput, .outputTooLarge, .inputFailed:
            return .unavailable
        case .managedConfiguration, .unsafeConfiguration:
            return .blocked
        case .inputTooLarge, .unsupportedProvider:
            return nil
        }
    }

    /// HUD wording for the reason, e.g. "Claude 用量已達上限".
    static func describe(_ reason: Reason, provider: APIKeyStore.PolishProvider) -> String {
        let name = provider == .codex ? "Codex" : "Claude"
        switch reason {
        case .usageLimit: return "\(name) 用量已達上限"
        case .timeout: return "\(name) 逾時"
        case .unavailable: return "\(name) 無法使用"
        case .blocked: return "\(name) 未通過安全檢查"
        }
    }

    /// After a usage-limit failure the CLI is skipped for a while (no point
    /// waiting for it on every piece), then tried once more.
    struct Cooldown {
        static let duration: TimeInterval = 600
        private(set) var until: Date?
        private(set) var provider: APIKeyStore.PolishProvider?

        mutating func noteUsageLimit(provider: APIKeyStore.PolishProvider, at now: Date = Date()) {
            self.provider = provider
            until = now.addingTimeInterval(Self.duration)
        }

        func isActive(for provider: APIKeyStore.PolishProvider, at now: Date = Date()) -> Bool {
            guard let until = until, self.provider == provider else { return false }
            return now < until
        }
    }

    // MARK: Host

    struct Endpoint: Equatable {
        let host: String
        let port: Int
    }

    /// Accepts "name", "name:port", "1.2.3.4" or "1.2.3.4:port"; no scheme,
    /// path, user or IPv6 literal.
    static func parseHost(_ raw: String) -> Endpoint? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty, text.count <= 253 else { return nil }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let host = String(parts[0])
        var port = defaultPort
        if parts.count == 2 {
            guard let value = Int(parts[1]), (1...65535).contains(value) else { return nil }
            port = value
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-.")
        guard !host.isEmpty, host.unicodeScalars.allSatisfy(allowed.contains),
              !host.hasPrefix("-"), !host.hasPrefix("."), !host.hasSuffix("-") else { return nil }
        return Endpoint(host: host, port: port)
    }

    /// Tailscale assigns IPv4 addresses from 100.64.0.0/10.
    static func isTailscaleIPv4(_ address: String) -> Bool {
        let octets = address.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4, address.split(separator: ".").count == 4 else { return false }
        return octets[0] == 100 && (octets[1] & 0xC0) == 64
    }

    /// The transcript may only travel inside Tailscale (WireGuard-encrypted),
    /// never as plain HTTP on a local or carrier network. True when every
    /// resolved address is a Tailscale address, a tunnel interface carries a
    /// Tailscale address (Tailscale is up), and no other interface sits in
    /// that range (a carrier-grade NAT network using 100.64.0.0/10 would make
    /// the address ambiguous).
    static func routesThroughTailscale(resolved: [String], interfaces: [(name: String, address: String)]) -> Bool {
        guard !resolved.isEmpty, resolved.allSatisfy(isTailscaleIPv4) else { return false }
        let inRange = interfaces.filter { isTailscaleIPv4($0.address) }
        guard inRange.contains(where: { $0.name.hasPrefix("utun") }) else { return false }
        return inRange.allSatisfy { $0.name.hasPrefix("utun") }
    }

    // MARK: Request and response

    /// Body for POST /v1/chat/completions. The prompt is the same one the
    /// CLI providers get (it already holds the transcript); thinking is off
    /// so the answer starts at once; output is capped near the input size.
    static func requestBody(prompt: String, transcriptLength: Int) throws -> Data {
        let maxTokens = min(2048, max(256, transcriptLength * 3))
        let body: [String: Any] = [
            "model": "input-sa-fallback",
            "messages": [["role": "user", "content": prompt]],
            "temperature": 0,
            "max_tokens": maxTokens,
            "stream": false,
            "cache_prompt": true,
            "chat_template_kwargs": ["enable_thinking": false],
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    enum Failure: Error, Equatable {
        /// No key saved, or the host setting is not usable.
        case notConfigured
        /// The host is not reachable through Tailscale (off, away, or ambiguous network).
        case notOnTailnet
        /// Nothing answered in time (mini asleep, server down).
        case unreachable
        case timeout
        case unauthorized
        case httpStatus(Int)
        case invalidResponse
        case emptyOutput

        /// Short class name for the log.
        var category: String {
            switch self {
            case .notConfigured: return "notConfigured"
            case .notOnTailnet: return "notOnTailnet"
            case .unreachable: return "unreachable"
            case .timeout: return "timeout"
            case .unauthorized: return "unauthorized"
            case .httpStatus(let code): return "http\(code)"
            case .invalidResponse: return "invalidResponse"
            case .emptyOutput: return "emptyOutput"
            }
        }

        var hudText: String {
            switch self {
            case .notConfigured: return "備援整理未設定"
            case .notOnTailnet, .unreachable: return "連不到 Mac mini"
            case .timeout: return "Mac mini 整理逾時"
            case .unauthorized: return "Mac mini 拒絕連線（金鑰不符）"
            case .httpStatus, .invalidResponse, .emptyOutput: return "Mac mini 整理失敗"
            }
        }
    }

    /// The assistant text from a chat-completions response, with the
    /// `<polished>` envelope removed like every other provider's output.
    static func parse(status: Int, data: Data) -> Result<String, Failure> {
        if status == 401 || status == 403 { return .failure(.unauthorized) }
        guard (200..<300).contains(status) else { return .failure(.httpStatus(status)) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else { return .failure(.invalidResponse) }
        let content = (message["content"] as? String) ?? ""
        let polished = TranscriptionMode.extractPolished(content)
        return polished.isEmpty ? .failure(.emptyOutput) : .success(polished)
    }
}

/// Error handed to the dictation pipeline when both the CLI and the backup
/// failed; the HUD shows both reasons.
struct FallbackPolishError: Error, LocalizedError {
    let reason: String
    let failure: FallbackPolish.Failure

    var errorDescription: String? { "\(reason)，\(failure.hudText)，已保留辨識原文" }
}
