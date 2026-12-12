//
//  Lock.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import Foundation
#if canImport(os)
import os
#endif

/// A mutual exclusion lock for the caches PstReader fills as it reads, so a file can be read from several threads
/// at once. It isn't recursive: code holding it mustn't take it again.
internal final class Lock {
    #if canImport(os)
    private let pointer: UnsafeMutablePointer<os_unfair_lock>

    init() {
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: os_unfair_lock())
    }

    deinit {
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    func withLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        os_unfair_lock_lock(pointer)
        defer { os_unfair_lock_unlock(pointer) }
        return try body()
    }
    #else
    private let lock = NSLock()

    func withLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
    #endif
}

/// A value worked out the first time it's needed, then kept. Safe to use from several threads: two threads that
/// need it at once may both work it out, and both get the one that's kept.
internal final class Cached<Value> {
    private let lock = Lock()
    private var value: Value?

    func get(_ make: () throws -> Value) rethrows -> Value {
        if let value = lock.withLock({ self.value }) {
            return value
        }

        // Worked out outside the lock, since working it out can need other cached values.
        let made = try make()
        return lock.withLock {
            if let value = self.value {
                return value
            }

            self.value = made
            return made
        }
    }
}
