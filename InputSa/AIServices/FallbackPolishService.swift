import Foundation
import Darwin

/// Sends one polish request to the backup server on the user's Mac mini.
///
/// - Only to an address inside the user's Tailscale network (checked before
///   every request; see `FallbackPolish.routesThroughTailscale`). Plain HTTP
///   is used because Tailscale already encrypts the hop end to end; the
///   connection goes to the resolved Tailscale IP, never through a proxy.
/// - Bearer key from the Keychain (`APIKeyStore.polishFallbackKey`).
/// - Fails fast: 1.5 s to resolve and to reach the server, 10 s in total.
/// - Sends the transcript, the user's vocabulary, prior context and habit
///   examples (the user's own past dictations, fewer than the CLI gets) only.
///   Screen context is deliberately left out: the small local model has not
///   been evaluated with it and is more likely to copy or answer it.
/// - Nothing is logged here; the caller logs time, lengths and failure class.
final class FallbackPolishService {
    static let shared = FallbackPolishService()

    static let connectTimeout: TimeInterval = 1.5
    static let totalTimeout: TimeInterval = 10
    /// A successful health check is trusted this long (live pieces arrive in bursts).
    static let healthTTL: TimeInterval = 60

    private let session: URLSession
    private let lock = NSLock()
    private var healthyUntil: [String: Date] = [:]
    /// The app reads the Keychain; a test harness can supply the key itself.
    private let keyProvider: () -> String

    init(keyProvider: @escaping () -> String = { APIKeyStore.shared.polishFallbackKey }) {
        self.keyProvider = keyProvider
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.totalTimeout
        config.timeoutIntervalForResource = Self.totalTimeout
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = [:]
        session = URLSession(configuration: config)
    }

    /// Cancels the network work; the completion then reports a failure that
    /// callers ignore (their token checks already discard late results).
    final class Request {
        private let lock = NSLock()
        private var cancelled = false
        private var task: URLSessionTask?
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        func cancel() {
            lock.lock(); cancelled = true; let task = self.task; lock.unlock()
            task?.cancel()
        }
        fileprivate func attach(_ task: URLSessionTask) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            self.task = task
            return true
        }
    }

    /// `completion` runs on the main thread.
    @discardableResult
    func enhance(text: String, mode: TranscriptionMode, priorContext: String?,
                 habitExamples: [HabitExample] = [],
                 completion: @escaping (Result<String, FallbackPolish.Failure>) -> Void) -> Request {
        let request = Request()
        let started = Date()
        func finish(_ result: Result<String, FallbackPolish.Failure>) {
            DispatchQueue.main.async { completion(result) }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let key = self.keyProvider()
            guard !key.isEmpty, let endpoint = FallbackPolish.parseHost(FallbackPolish.hostSetting()) else {
                return finish(.failure(.notConfigured))
            }
            guard let address = Self.tailscaleAddress(for: endpoint.host) else { return finish(.failure(.notOnTailnet)) }
            let base = "http://\(address):\(endpoint.port)"
            // Deliberately no screenContext here (see the type comment).
            // Habit examples are the user's own words, so they may go to the
            // user's own Mac mini (in a smaller budget than the CLI gets).
            let prompt = mode.systemPrompt(transcript: text, priorContext: priorContext,
                                           habitExamples: habitExamples)
            guard let body = try? FallbackPolish.requestBody(prompt: prompt, transcriptLength: text.count),
                  let healthURL = URL(string: base + "/health"),
                  let chatURL = URL(string: base + "/v1/chat/completions") else { return finish(.failure(.notConfigured)) }

            self.checkHealth(base: base, url: healthURL, request: request) { healthy in
                guard healthy else { return finish(.failure(.unreachable)) }
                let remaining = Self.totalTimeout - Date().timeIntervalSince(started)
                guard remaining > 1 else { return finish(.failure(.timeout)) }
                var post = URLRequest(url: chatURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: remaining)
                post.httpMethod = "POST"
                post.setValue("application/json", forHTTPHeaderField: "Content-Type")
                post.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                post.httpBody = body
                let task = self.session.dataTask(with: post) { data, response, error in
                    if let error = error as? URLError {
                        return finish(.failure(error.code == .timedOut ? .timeout : .unreachable))
                    }
                    guard error == nil, let http = response as? HTTPURLResponse else { return finish(.failure(.unreachable)) }
                    finish(FallbackPolish.parse(status: http.statusCode, data: data ?? Data()))
                }
                guard request.attach(task) else { return finish(.failure(.unreachable)) }
                task.resume()
            }
        }
        return request
    }

    /// GET /health with the short connect timeout, skipped when the server
    /// answered within the last minute.
    private func checkHealth(base: String, url: URL, request: Request, completion: @escaping (Bool) -> Void) {
        lock.lock()
        let fresh = (healthyUntil[base] ?? .distantPast) > Date()
        lock.unlock()
        if fresh { return completion(true) }
        let probe = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.connectTimeout)
        let task = session.dataTask(with: probe) { [weak self] _, response, error in
            let ok = error == nil && (response as? HTTPURLResponse)?.statusCode == 200
            if ok, let self = self {
                self.lock.lock(); self.healthyUntil[base] = Date().addingTimeInterval(Self.healthTTL); self.lock.unlock()
            }
            completion(ok)
        }
        guard request.attach(task) else { return completion(false) }
        task.resume()
    }

    /// The host's IPv4 address when it is reachable only through Tailscale.
    /// Name resolution gets the connect timeout too (an unknown short name can
    /// otherwise wait on search domains).
    static func tailscaleAddress(for host: String) -> String? {
        let resolved = resolveIPv4(host, timeout: connectTimeout)
        guard FallbackPolish.routesThroughTailscale(resolved: resolved, interfaces: ipv4Interfaces()) else { return nil }
        return resolved.first
    }

    private static func resolveIPv4(_ host: String, timeout: TimeInterval) -> [String] {
        final class Box { var value: [String] = [] }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            var found: [String] = []
            if getaddrinfo(host, nil, &hints, &list) == 0 {
                var node = list
                while let current = node {
                    if let sockaddr = current.pointee.ai_addr, current.pointee.ai_family == AF_INET {
                        var address = sockaddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        if inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                            found.append(String(cString: buffer))
                        }
                    }
                    node = current.pointee.ai_next
                }
                freeaddrinfo(list)
            }
            box.value = found
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success ? box.value : []
    }

    private static func ipv4Interfaces() -> [(name: String, address: String)] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var result: [(name: String, address: String)] = []
        var node = head
        while let current = node {
            if let sockaddr = current.pointee.ifa_addr, sockaddr.pointee.sa_family == UInt8(AF_INET) {
                var address = sockaddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    result.append((String(cString: current.pointee.ifa_name), String(cString: buffer)))
                }
            }
            node = current.pointee.ifa_next
        }
        return result
    }
}
