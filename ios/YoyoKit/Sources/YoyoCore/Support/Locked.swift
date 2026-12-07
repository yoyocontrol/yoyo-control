import Foundation
import os

/// A value behind a lock: read or change it only inside `withLock`. The lock of the modules that run on every system
/// the package supports (YoyoCore, YoyoConnect, YoyoLinkClient): `Mutex` is iOS 18's and `OSAllocatedUnfairLock`
/// iOS 16's. The same unfair lock underneath, kept on the heap so that it never moves. Never call out to code that may
/// take this lock again while holding it, and never across an `await`.
package final class Locked<State>: @unchecked Sendable {
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var state: State

    package init(_ state: State) {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        self.state = state
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    package func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return try body(&state)
    }
}
