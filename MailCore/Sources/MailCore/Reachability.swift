import Foundation
import Network

/// Whether the machine currently has a usable route to the internet.
///
/// Two jobs depend on knowing: the outbox, which must sit on a queued send
/// rather than burn an attempt (and a token refresh) against a network that
/// isn't there, and draft autosave, which falls back to the local copy and
/// pushes to Gmail once the link is back.
///
/// `NWPathMonitor` answers "is there a route", not "does Gmail answer" — a
/// captive portal or a dead DNS still reads as satisfied. That's why a send
/// failure's own classification (`SendFailure`) is the authority on what to
/// retry; this only decides whether an attempt is worth making at all, and
/// when to wake the pump early.
public final class NetworkMonitor: @unchecked Sendable {
    public static let shared = NetworkMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "spoon.network-monitor")
    private let lock = NSLock()
    private var _isOnline = true
    private var observers: [UUID: @Sendable (Bool) -> Void] = [:]

    /// Starts satisfied: until the first path update lands, assume a working
    /// link so nothing queues a send that would have gone out fine.
    public init() {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.update(path.status == .satisfied)
        }
        monitor.start(queue: queue)
    }

    public var isOnline: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isOnline
    }

    /// Called on every change, and not on a repeat of the same value, so a
    /// handler can treat each call as an edge — "the link just came back".
    @discardableResult
    public func observe(_ handler: @Sendable @escaping (Bool) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        observers[token] = handler
        lock.unlock()
        return token
    }

    public func removeObserver(_ token: UUID) {
        lock.lock()
        observers[token] = nil
        lock.unlock()
    }

    private func update(_ online: Bool) {
        lock.lock()
        guard online != _isOnline else { lock.unlock(); return }
        _isOnline = online
        let handlers = Array(observers.values)
        lock.unlock()
        for handler in handlers { handler(online) }
    }

    /// Test seam: force a value and notify, without a real interface change.
    public func setOnlineForTesting(_ online: Bool) {
        update(online)
    }
}
