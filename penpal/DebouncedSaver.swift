//
//  DebouncedSaver.swift
//  penpal
//
//  Coalesces rapid store mutations into one background disk write.
//  Previously every saved training sample JSON-encoded its entire store on
//  the main thread (font + fragments + VAE + RL = four full writes per
//  sample), which is what made calibration stutter.
//
//  Usage: capture a value-type snapshot of the payload on the caller's
//  thread, then hand the encode+write closure to `schedule`. Snapshots are
//  copy-on-write so the capture is cheap; the expensive encode runs on a
//  shared utility queue after a short quiet period.
//

import Foundation
import os

// nonisolated: writes run on a background queue by design — this must not
// inherit the project's default MainActor isolation.
nonisolated final class DebouncedSaver: @unchecked Sendable {

    /// One serial queue for all stores — writes never contend with the UI.
    private static let queue = DispatchQueue(label: "penpal.disk-writer", qos: .utility)

    private struct State {
        var token: UInt64 = 0
        var pendingItem: DispatchWorkItem?
        var pendingWork: (() -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let delay: TimeInterval

    init(delay: TimeInterval = 0.8) {
        self.delay = delay
    }

    /// Replaces any not-yet-run write with this one.
    /// The closure must only capture value-type snapshots (thread safety).
    func schedule(_ work: @escaping () -> Void) {
        let item: DispatchWorkItem = lock.withLock { state in
            state.pendingItem?.cancel()
            state.token &+= 1
            let currentToken = state.token
            state.pendingWork = work
            let scheduled = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let body: (() -> Void)? = self.lock.withLock { s in
                    guard s.token == currentToken else { return nil }
                    let captured = s.pendingWork
                    s.pendingWork = nil
                    s.pendingItem = nil
                    return captured
                }
                body?()
            }
            state.pendingItem = scheduled
            return scheduled
        }
        if delay <= 0 {
            Self.queue.async(execute: item)
        } else {
            Self.queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    /// Synchronously executes any pending write on `Self.queue` and waits for
    /// in-flight disk writes to finish before returning (used on backgrounding
    /// or before switching hand profiles so no mutation is ever lost).
    func flushSync() {
        let immediate: (() -> Void)? = lock.withLock { state in
            state.pendingItem?.cancel()
            state.pendingItem = nil
            state.token &+= 1
            let captured = state.pendingWork
            state.pendingWork = nil
            return captured
        }
        Self.queue.sync {
            immediate?()
        }
    }

    /// Drops a not-yet-run write. Use before an out-of-band replace (import)
    /// so a stale snapshot cannot overwrite the new file a moment later.
    func cancel() {
        lock.withLock { state in
            state.pendingItem?.cancel()
            state.pendingItem = nil
            state.pendingWork = nil
            state.token &+= 1
        }
    }

    /// Encode-and-write helper for the common Codable-snapshot case.
    static func write<T: Codable>(_ snapshot: T, to url: URL, label: String) {
        do {
            let encoded = try JSONEncoder().encode(snapshot)
            try encoded.write(to: url, options: .atomic)
        } catch {
            print("\(label) save failed: \(error)")
        }
    }
}
