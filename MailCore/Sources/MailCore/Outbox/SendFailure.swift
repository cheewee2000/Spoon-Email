import Foundation

/// What a failed send should do next.
///
/// The outbox used to answer this the same way for everything: mark the item
/// `failed`, then flip every failed item back to `scheduled` a minute later,
/// forever. That retries a message Gmail will never accept (a malformed
/// address, an attachment over the limit, a revoked account) every sixty
/// seconds for as long as the app runs, and it gives a send that failed only
/// because the train went into a tunnel the same one-minute heartbeat as one
/// that failed on its merits.
public enum SendDisposition: Equatable, Sendable {
    /// Worth another attempt later — offline, a timeout, a 5xx, a 429.
    case retry
    /// Gmail refused the message itself, or the account needs signing in
    /// again. No amount of waiting fixes it; the user has to.
    case permanent
}

public enum SendFailure {
    /// Gmail's quota/5xx responses and every transport error that means the
    /// request never landed. A 4xx other than 429 is the server saying the
    /// message is wrong, which is the user's to fix.
    ///
    /// Unlike `GmailClient.retryable`, a non-idempotent POST that timed out
    /// mid-flight still counts as retryable here: the outbox is the one
    /// caller that can't leave a send un-attempted, and a duplicate send is
    /// the lesser evil against a message that silently never goes.
    public static func disposition(for error: Error) -> SendDisposition {
        if let mail = error as? MailError {
            if mail.isAuthFailure { return .permanent }
            if case .http(let code, _) = mail {
                if code == 429 || (500...599).contains(code) { return .retry }
                return .permanent
            }
            if case .notConfigured = mail { return .permanent }
            return .retry
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
                 .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff,
                 .timedOut, .networkConnectionLost, .secureConnectionFailed:
                return .retry
            default:
                return .permanent
            }
        }
        // An error type nobody classified: assume the network, not the
        // message. A send that waits is recoverable; one dropped isn't.
        return .retry
    }

    /// How long to wait before attempt number `attempts + 1`.
    ///
    /// Exponential from 30 s, capped at 10 minutes so a send that queued
    /// overnight still goes out promptly once the link is back rather than
    /// sitting through an hours-long backoff. (A returning link also pumps
    /// the queue immediately, which is the common case; this cap is for the
    /// flaky-link one, where the monitor never saw the path drop.)
    public static func backoff(attempts: Int) -> TimeInterval {
        let capped = min(max(attempts, 1), 10)
        return min(30 * pow(2, Double(capped - 1)), 600)
    }

    /// Attempts after which a retryable send stops retrying on its own and
    /// waits to be told to (a manual retry, or the link coming back).
    public static let maxAttempts = 12
}
