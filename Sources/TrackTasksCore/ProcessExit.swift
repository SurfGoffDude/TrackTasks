import Foundation

public extension Process {
    /// Call before `run()`; the result blocks until the process exits.
    /// `waitUntilExit()` on the main thread spins its run loop: it returns tens of milliseconds late
    /// and lets other main-thread work in meanwhile.
    func exitWaiter() -> () -> Void {
        let exited = DispatchSemaphore(value: 0)
        terminationHandler = { _ in exited.signal() }
        return { exited.wait() }
    }
}
