import Foundation

/// Waits for answers from the other side (file acks, camera status), keyed by id, with a timeout.
/// All on the main actor, so each continuation is resumed exactly once.
@MainActor
public final class PendingReplies<T: Sendable> {
    private var waiting: [UInt32: (token: UUID, cont: CheckedContinuation<T, Error>)] = [:]

    public init() {}

    public func wait(_ key: UInt32, timeout: Duration, timeoutError: Error) async throws -> T {
        let token = UUID()
        return try await withCheckedThrowingContinuation { cont in
            // A newer wait on the same key replaces the older one.
            waiting.removeValue(forKey: key)?.cont.resume(throwing: CancellationError())
            waiting[key] = (token, cont)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self, self.waiting[key]?.token == token else { return }
                self.waiting.removeValue(forKey: key)?.cont.resume(throwing: timeoutError)
            }
        }
    }

    public func resolve(_ key: UInt32, _ value: T) { waiting.removeValue(forKey: key)?.cont.resume(returning: value) }

    public func failAll(_ error: Error) {
        let all = waiting
        waiting.removeAll()
        for entry in all.values { entry.cont.resume(throwing: error) }
    }

    public var count: Int { waiting.count }
}
