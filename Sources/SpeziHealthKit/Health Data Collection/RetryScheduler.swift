//
// This source file is part of the Stanford Spezi open-source project
//
// SPDX-FileCopyrightText: 2026 Stanford University and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import Foundation


/// Exponential backoff used when restarting a failed sample collection query.
struct RetryBackoff {
    let initialDelay: Duration
    let maxDelay: Duration
    private var numAttempts = 0
    
    init(initialDelay: Duration = .seconds(5), maxDelay: Duration = .seconds(5 * 60)) {
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
    }
    
    /// Returns the delay to wait before the next attempt, and increments the attempt counter.
    mutating func nextDelay() -> Duration {
        defer {
            numAttempts += 1
        }
        // cap the exponent to avoid overflowing; the result is clamped to `maxDelay` anyway.
        return min(initialDelay * (1 << min(numAttempts, 16)), maxDelay)
    }
    
    /// Resets the backoff, e.g. after a successful attempt.
    mutating func reset() {
        numAttempts = 0
    }
}


/// Repeats a failed operation, with a backoff delay before each attempt, until it succeeds or is cancelled.
@MainActor
final class RetryScheduler {
    private let initialBackoff: RetryBackoff
    private let operation: @MainActor () async throws -> Void
    private var task: Task<Void, Never>?
    /// Whether there was a failure that isn't yet covered by a subsequently started attempt.
    private var needsRetry = false
    
    init(backoff: RetryBackoff = RetryBackoff(), operation: @escaping @MainActor () async throws -> Void) {
        self.initialBackoff = backoff
        self.operation = operation
    }
    
    /// Requests that the operation be retried.
    ///
    /// Requests made while a retry is already pending are coalesced into it.
    /// A request made while an attempt is running results in a further attempt, even if the running one succeeds.
    func schedule() {
        needsRetry = true
        guard task == nil else {
            return
        }
        task = Task {
            var backoff = initialBackoff
            while needsRetry {
                do {
                    try await Task.sleep(for: backoff.nextDelay())
                } catch {
                    return // cancelled
                }
                needsRetry = false
                do {
                    try await operation()
                } catch where !Task.isCancelled {
                    needsRetry = true
                } catch {}
                guard !Task.isCancelled else {
                    // `cancel()` already reset our state, and a new task might have been scheduled since.
                    return
                }
            }
            task = nil
        }
    }
    
    /// Cancels any pending retry.
    func cancel() {
        task?.cancel()
        task = nil
        needsRetry = false
    }
}

#endif
