import Foundation

// Synthetic data only; no network. Run through tools/test.sh.

var passed = 0
var failed = 0

func check(_ label: String, _ cond: Bool) {
    if cond { passed += 1; print("  PASS: \(label)") }
    else    { failed += 1; print("  FAIL: \(label)") }
}

@main
enum FallbackPolishTests {
    static func main() {
        typealias F = FallbackPolish

        // When to fall back
        check("usage limit falls back", F.reason(provider: .claude, error: CLITextError.usageLimit) == .usageLimit)
        check("timeout falls back", F.reason(provider: .codex, error: CLITextError.timeout) == .timeout)
        check("CLI crash or missing falls back",
              F.reason(provider: .claude, error: CLITextError.nonzeroExit(1)) == .unavailable
              && F.reason(provider: .claude, error: CLITextError.unavailable) == .unavailable
              && F.reason(provider: .claude, error: CLITextError.launchFailed) == .unavailable
              && F.reason(provider: .claude, error: CLITextError.emptyOutput) == .unavailable)
        check("CLI safety gate refusal uses the backup, never the CLI",
              F.reason(provider: .claude, error: CLITextError.managedConfiguration) == .blocked
              && F.reason(provider: .codex, error: CLITextError.unsafeConfiguration) == .blocked)
        check("oversized input does not fall back", F.reason(provider: .claude, error: CLITextError.inputTooLarge) == nil)
        check("cancellation does not fall back", F.reason(provider: .claude, error: URLError(.cancelled)) == nil)
        check("Gemini and Apple never fall back",
              F.reason(provider: .gemini, error: CLITextError.usageLimit) == nil
              && F.reason(provider: .apple, error: CLITextError.timeout) == nil)
        check("HUD reason names the provider",
              F.describe(.usageLimit, provider: .claude) == "Claude 用量已達上限"
              && F.describe(.timeout, provider: .codex) == "Codex 逾時")

        // Cool-down
        var cooldown = F.Cooldown()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        check("no cool-down before any limit", !cooldown.isActive(for: .claude, at: t0))
        cooldown.noteUsageLimit(provider: .claude, at: t0)
        check("cool-down active right after", cooldown.isActive(for: .claude, at: t0.addingTimeInterval(1)))
        check("cool-down active at 9 minutes", cooldown.isActive(for: .claude, at: t0.addingTimeInterval(540)))
        check("cool-down over after 10 minutes (CLI tried again)", !cooldown.isActive(for: .claude, at: t0.addingTimeInterval(601)))
        check("cool-down is per provider", !cooldown.isActive(for: .codex, at: t0.addingTimeInterval(1)))

        // Host setting
        check("default name gets default port", F.parseHost("mac-mini") == F.Endpoint(host: "mac-mini", port: 8742))
        check("name with port", F.parseHost(" Mac-Mini:9000 ") == F.Endpoint(host: "mac-mini", port: 9000))
        check("Tailscale address", F.parseHost("100.66.231.50") == F.Endpoint(host: "100.66.231.50", port: 8742))
        check("full MagicDNS name", F.parseHost("mac-mini.tail1234.ts.net")?.host == "mac-mini.tail1234.ts.net")
        for bad in ["", "http://mac-mini", "mac-mini/v1", "mac-mini:0", "mac-mini:abc", "a:b:c", "-x", "[::1]", "user@host", "mac mini"] {
            check("rejects host \"\(bad)\"", F.parseHost(bad) == nil)
        }
        let defaults = UserDefaults(suiteName: "fallback-tests-\(UUID().uuidString)")!
        check("no host when unset", F.hostSetting(defaults) == "")
        check("backup off without a host (new install)", !F.isEnabled(defaults))
        defaults.set(true, forKey: F.enabledKey)
        check("switch alone does not enable it", !F.isEnabled(defaults))
        defaults.removeObject(forKey: F.enabledKey)
        defaults.set(" mac-mini ", forKey: F.hostKey)
        check("saved host is trimmed", F.hostSetting(defaults) == "mac-mini")
        check("backup on once a host is saved", F.isEnabled(defaults))
        defaults.set(false, forKey: F.enabledKey)
        check("backup can be turned off", !F.isEnabled(defaults))

        // Tailscale-only routing
        check("Tailscale range edges", F.isTailscaleIPv4("100.64.0.1") && F.isTailscaleIPv4("100.127.255.254"))
        check("outside Tailscale range",
              !F.isTailscaleIPv4("100.128.0.1") && !F.isTailscaleIPv4("100.63.255.255")
              && !F.isTailscaleIPv4("192.168.1.40") && !F.isTailscaleIPv4("100.66.231")
              && !F.isTailscaleIPv4("100.66.231.500"))
        let up: [(name: String, address: String)] = [("lo0", "127.0.0.1"), ("en0", "192.168.1.20"), ("utun4", "100.104.113.91")]
        check("Tailscale up and target on tailnet", F.routesThroughTailscale(resolved: ["100.66.231.50"], interfaces: up))
        check("Tailscale off: refused",
              !F.routesThroughTailscale(resolved: ["100.66.231.50"], interfaces: [("en0", "192.168.1.20")]))
        check("carrier NAT network in the same range: refused",
              !F.routesThroughTailscale(resolved: ["100.66.231.50"], interfaces: up + [("en7", "100.70.1.2")]))
        check("name resolving to a LAN address: refused",
              !F.routesThroughTailscale(resolved: ["192.168.1.40"], interfaces: up))
        check("any non-Tailscale address among results: refused",
              !F.routesThroughTailscale(resolved: ["100.66.231.50", "192.168.1.40"], interfaces: up))
        check("unresolved: refused", !F.routesThroughTailscale(resolved: [], interfaces: up))

        // Request
        let prompt = TranscriptionMode.standard.systemPrompt(transcript: "我們明天下午三點集合", priorContext: nil)
        check("backup prompt carries no screen context", !prompt.contains("<screen_context>"))
        let body = (try? F.requestBody(prompt: prompt, transcriptLength: 10)) ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let messages = json["messages"] as? [[String: Any]] ?? []
        check("one user message holding exactly the prompt",
              messages.count == 1 && messages.first?["role"] as? String == "user" && messages.first?["content"] as? String == prompt)
        check("deterministic, no streaming, thinking off",
              (json["temperature"] as? Int) == 0 && (json["stream"] as? Bool) == false
              && ((json["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool) == false)
        check("output cap has a floor", (json["max_tokens"] as? Int) == 256)
        let long = (try? JSONSerialization.jsonObject(with: (try? F.requestBody(prompt: "x", transcriptLength: 5000)) ?? Data())) as? [String: Any]
        check("output cap has a ceiling", (long?["max_tokens"] as? Int) == 2048)

        // Response
        func reply(_ content: Any?) -> Data {
            var message: [String: Any] = ["role": "assistant"]
            if let content = content { message["content"] = content }
            return (try? JSONSerialization.data(withJSONObject: ["choices": [["message": message]]])) ?? Data()
        }
        check("envelope removed", (try? F.parse(status: 200, data: reply("<polished>我們明天下午三點集合。</polished>")).get()) == "我們明天下午三點集合。")
        check("plain answer kept", (try? F.parse(status: 200, data: reply("  好的。 ")).get()) == "好的。")
        check("401 is unauthorized", F.parse(status: 401, data: Data()) == .failure(.unauthorized))
        check("server error class", F.parse(status: 503, data: Data()) == .failure(.httpStatus(503)))
        check("malformed body", F.parse(status: 200, data: Data("not json".utf8)) == .failure(.invalidResponse))
        check("empty answer", F.parse(status: 200, data: reply("<polished> </polished>")) == .failure(.emptyOutput))
        check("missing content", F.parse(status: 200, data: reply(nil)) == .failure(.emptyOutput))
        check("failure categories for the log",
              F.Failure.notOnTailnet.category == "notOnTailnet" && F.Failure.httpStatus(500).category == "http500")
        let both = FallbackPolishError(reason: "Claude 用量已達上限", failure: .unreachable).localizedDescription
        check("HUD text names both failures", both == "Claude 用量已達上限，連不到 Mac mini，已保留辨識原文")

        print("\n\(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
