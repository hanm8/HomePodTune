// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Foundation

/// Single-writer ring buffer. The writer (realtime thread) never blocks: it publishes
/// its position with a trylock. The reader takes a short lock to read the position.
public final class Ring: @unchecked Sendable {
    public let capacity: Int
    private let buf: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var wTotal = 0
    private var pubTotal = 0
    private var pubHost: UInt64 = 0

    public init(capacity: Int) {
        self.capacity = capacity
        buf = .allocate(capacity: capacity)
        buf.initialize(repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        buf.deallocate()
        lock.deallocate()
    }

    /// Realtime-safe. `endHost` is the host time of the sample just after the last one written.
    public func write(_ p: UnsafePointer<Float>, count n: Int, endHost: UInt64) {
        var pos = wTotal % capacity
        var rem = n
        var src = p
        while rem > 0 {
            let c = min(rem, capacity - pos)
            memcpy(buf + pos, src, c * MemoryLayout<Float>.size)
            src += c
            rem -= c
            pos = (pos + c) % capacity
        }
        wTotal += n
        if os_unfair_lock_trylock(lock) {
            pubTotal = wTotal
            pubHost = endHost
            os_unfair_lock_unlock(lock)
        }
    }

    public func published() -> (total: Int, host: UInt64) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return (pubTotal, pubHost)
    }

    /// Copies samples [end - count, end). Indices before the start of the stream read as zero.
    public func read(endingAt end: Int, count: Int, into out: UnsafeMutablePointer<Float>) {
        var start = end - count
        var dst = out
        var rem = count
        if start < 0 {
            let z = min(-start, count)
            memset(dst, 0, z * MemoryLayout<Float>.size)
            dst += z
            rem -= z
            start = 0
        }
        var pos = start % capacity
        while rem > 0 {
            let c = min(rem, capacity - pos)
            memcpy(dst, buf + pos, c * MemoryLayout<Float>.size)
            dst += c
            rem -= c
            pos = (pos + c) % capacity
        }
    }
}
