import Foundation
import OSLog

/// Read with: log show --predicate 'subsystem == "com.cwandt.spoon"'
let spoonLog = Logger(subsystem: "com.cwandt.spoon", category: "gmail")

/// Thin async Gmail REST client for one account. Handles auth headers,
/// 401 → token refresh retry, and 429/5xx backoff.
public struct GmailClient: Sendable {
    public let accountId: String
    private let tokens: TokenManager
    /// Sync-engine traffic (backfill, repair, incremental, launch refetches):
    /// waits at the lower quota line so it can never crowd out a user action.
    let background: Bool
    private static let base = "https://gmail.googleapis.com/gmail/v1/users/me/"

    public init(accountId: String, tokens: TokenManager, background: Bool = false) {
        self.accountId = accountId
        self.tokens = tokens
        self.background = background
    }

    // MARK: - Endpoints

    public struct Profile: Decodable, Sendable {
        public let emailAddress: String
        public let historyId: String
        /// "The total number of threads in the mailbox." Gmail doesn't say
        /// whether spam and trash count; backfill skips both, so as a
        /// backfill target this is approximate.
        public let threadsTotal: Int?
    }

    public func profile() async throws -> Profile {
        try await get("profile")
    }

    // MARK: - Request plumbing

    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        try await request(path: path, method: "GET", query: query, body: nil)
    }

    func post<T: Decodable>(_ path: String, json: [String: Any]) async throws -> T {
        let body = try JSONSerialization.data(withJSONObject: json)
        return try await request(path: path, method: "POST", query: [], body: body)
    }

    func put<T: Decodable>(_ path: String, json: [String: Any]) async throws -> T {
        let body = try JSONSerialization.data(withJSONObject: json)
        return try await request(path: path, method: "PUT", query: [], body: body)
    }

    /// DELETE with no response body expected.
    func delete(_ path: String) async throws {
        struct Nothing: Decodable {}
        let _: Nothing = try await request(path: path, method: "DELETE", query: [], body: nil)
    }

    private func request<T: Decodable>(path: String, method: String,
                                       query: [URLQueryItem], body: Data?) async throws -> T {
        var comps = URLComponents(string: Self.base + path)!
        if !query.isEmpty { comps.queryItems = query }
        let url = comps.url!

        await QuotaGate.shared.acquire(account: accountId, cost: Self.cost(method: method, path: path),
                                       cap: background ? QuotaGate.backgroundCap : QuotaGate.cap)
        var attempt = 0
        var forceRefresh = false
        while true {
            attempt += 1
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.httpBody = body
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                // The default 60 s is not enough for a send with attachments
                // on a slow link: a 9 MB attachment is a 16 MB body, over a
                // minute at phone-hotspot speeds, and it timed out on every
                // attempt. Allow for 20 KB/s.
                // ponytail: messages.send takes raw bytes at its /upload
                // endpoint, a quarter smaller; switch if big sends stay slow.
                req.timeoutInterval = max(60, Double(body.count) / 20_000)
            }
            let token = try await tokens.accessToken(for: accountId, forceRefresh: forceRefresh)
            forceRefresh = false
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            let data: Data, resp: URLResponse
            do {
                (data, resp) = try await URLSession.shared.data(for: req)
            } catch let e as URLError where attempt <= 5 && Self.retryable(e, method: method) {
                // A blip (wake from sleep, Wi-Fi handoff) used to fail the
                // call outright — an autosave tick surfaced it as an error.
                try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt)) * 1_000_000_000))
                continue
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200...299:
                // DELETE (and some modify calls) return an empty body.
                let payload = data.isEmpty ? Data("{}".utf8) : data
                return try JSONDecoder().decode(T.self, from: payload)
            case 401 where attempt <= 2:
                forceRefresh = true
            case 403, 429, 500...599:
                // Gmail's own words for the refusal (quota, scope, policy):
                // the status code alone can't tell them apart.
                if String(decoding: data, as: UTF8.self).contains("ateLimitExceeded") {
                    await QuotaGate.shared.noteRefusal(account: accountId)
                }
                if attempt == 1 {
                    spoonLog.notice("Gmail \(code) for \(accountId, privacy: .public) on \(method, privacy: .public) \(path, privacy: .public): \(String(decoding: data.prefix(1500), as: UTF8.self), privacy: .public)")
                }
                guard attempt <= 5 else {
                    throw MailError.http(code, String(data: data, encoding: .utf8) ?? "")
                }
                // 2/4/8/16/32s (62s): a per-minute quota 403 needs the window
                // to roll over. The gate can't see a just-quit process's or
                // another device's spend, so the retry must outlast a window.
                try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt)) * 1_000_000_000))
            default:
                throw MailError.http(code, String(data: data, encoding: .utf8) ?? "")
            }
        }
    }

    /// Network failures worth another try. A request that never left the
    /// machine is always safe to resend; one that timed out or dropped
    /// mid-flight may have landed, so only idempotent methods resend it —
    /// a second POST drafts/ would leave a duplicate draft behind.
    static func retryable(_ e: URLError, method: String) -> Bool {
        switch e.code {
        case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
            return true
        case .timedOut, .networkConnectionLost, .secureConnectionFailed:
            return method != "POST"
        default:
            return false
        }
    }
}

// MARK: - Quota

/// Gmail's per-user budget is metered in "quota units" per minute (this
/// project's limit is 6000). Every request books its cost here first and
/// waits for the rolling window to drain when it would overspend. Two lines:
/// background passes stop at `backgroundCap`, so the band above it is always
/// free for interactive calls.
/// ponytail: one process's view of a per-user quota — a phone running the
/// same account spends from the same pool, which is why both caps sit well
/// under 6000.
actor QuotaGate {
    static let shared = QuotaGate()
    static let cap = 4500
    static let backgroundCap = 2000
    private let window: TimeInterval = 60
    /// The quota is per Gmail account, so each keeps its own ledger.
    private var spent: [String: [(at: Date, cost: Int)]] = [:]

    /// When Gmail last refused each account for spending past its limit.
    /// This gate only sees its own spend; a refusal is the one sign that
    /// other devices signed in to the same account are spending too.
    private var refusedAt: [String: Date] = [:]
    func noteRefusal(account: String) { refusedAt[account] = Date() }
    /// True for two minutes after a refusal. Bulk old-mail work stands down
    /// while it is: three devices each filling in years of mail used up the
    /// whole allowance between them, and new mail and sends on every device
    /// were refused for days.
    func crowded(account: String) -> Bool {
        refusedAt[account].map { Date().timeIntervalSince($0) < 120 } ?? false
    }

    func acquire(account: String, cost: Int, cap: Int) async {
        while true {
            let now = Date()
            spent[account, default: []].removeAll { now.timeIntervalSince($0.at) > window }
            let ledger = spent[account] ?? []
            let total = ledger.reduce(0) { $0 + $1.cost }
            if total + cost <= cap || ledger.isEmpty {
                spent[account, default: []].append((now, cost))
                return
            }
            // Sleep until the oldest booking leaves the window, then re-check —
            // the actor is reentrant, so several waiters race fairly for it.
            let wait = max(0.5, window - now.timeIntervalSince(ledger[0].at))
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }
}

extension GmailClient {
    /// Per-call cost from Gmail's usage-limits table.
    static func cost(method: String, path: String) -> Int {
        if path == "messages/send" { return 100 }
        if path.hasPrefix("threads") { return 10 }        // get, list, modify
        if path.hasPrefix("messages") { return 5 }        // get, list, attachments, trash
        if path.hasPrefix("drafts") {
            switch method {
            case "POST": return 10
            case "PUT": return 15
            case "DELETE": return 10
            default: return 5
            }
        }
        if path.hasPrefix("history") { return 2 }
        if path.hasPrefix("labels") { return method == "POST" ? 5 : 1 }
        if path == "profile" { return 1 }
        return 5
    }
}
