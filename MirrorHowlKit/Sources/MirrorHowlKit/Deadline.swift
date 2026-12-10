import Foundation
import os

/// Runs work with a deadline that holds even when the work ignores cancellation (a request that never answers): the
/// caller gets the timeout error on time and the work is cancelled and left to end by itself.
public enum Deadline {
    public static func run<T: Sendable>(seconds: Double, timeoutError: Error,
                                        _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let state = OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>(initialState: nil)
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            state.withLock { $0 = cont }
            // Resumes the caller once: whichever finishes first wins.
            @Sendable func finish(_ result: Result<T, Error>) {
                guard let c = state.withLock({ c -> CheckedContinuation<T, Error>? in defer { c = nil }; return c }) else { return }
                c.resume(with: result)
            }
            let job = Task {
                do { finish(.success(try await work())) } catch { finish(.failure(error)) }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                job.cancel()
                finish(.failure(timeoutError))
            }
        }
    }
}
