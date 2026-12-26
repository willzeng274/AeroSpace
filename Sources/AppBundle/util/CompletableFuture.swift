import Common
import Dispatch

final class CompletableFuture<T>: Sendable {
    nonisolated(unsafe) private var value: T?
    private let semaphore = DispatchSemaphore(value: 0)

    func complete(_ t: T) {
        unsafe value = t
        semaphore.signal()
    }

    /// `nil` if nothing completed the future in time.
    func blockingGet(timeout: DispatchTimeInterval) -> T? {
        semaphore.wait(timeout: .now() + timeout) == .success ? unsafe value : nil
    }

    func blockingGet() -> T {
        semaphore.wait()
        return unsafe value.orDie("semaphore should have been signaled")
    }
}
