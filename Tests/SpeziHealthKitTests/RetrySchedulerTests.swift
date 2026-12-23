//
// This source file is part of the Stanford Spezi open-source project
//
// SPDX-FileCopyrightText: 2026 Stanford University and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

@testable import SpeziHealthKit
import Testing


@Suite("Retry Scheduler")
@MainActor
struct RetrySchedulerTests {
    @Test("Failed operations are retried until they succeed", .timeLimit(.minutes(1)))
    func retrySchedulerRetriesUntilSuccess() async throws {
        struct Failure: Error {}
        let (attempts, continuation) = AsyncStream.makeStream(of: Int.self)
        var numAttempts = 0
        let scheduler = RetryScheduler(backoff: .init(initialDelay: .milliseconds(1), maxDelay: .milliseconds(5))) {
            numAttempts += 1
            continuation.yield(numAttempts)
            if numAttempts < 3 {
                throw Failure()
            }
        }
        // requests made while a retry is pending are coalesced.
        scheduler.schedule()
        scheduler.schedule()
        for await attempt in attempts where attempt == 3 { break }
        try await Task.sleep(for: .milliseconds(100))
        #expect(numAttempts == 3)

        // the scheduler can be used again after it succeeded.
        scheduler.schedule()
        for await attempt in attempts where attempt == 4 { break }
        #expect(numAttempts == 4)
    }

    @Test("A retry requested while an attempt is running leads to another attempt", .timeLimit(.minutes(1)))
    func retrySchedulerRequestDuringAttempt() async throws {
        let (attempts, continuation) = AsyncStream.makeStream(of: Int.self)
        var numAttempts = 0
        var scheduler: RetryScheduler?
        scheduler = RetryScheduler(backoff: .init(initialDelay: .milliseconds(1), maxDelay: .milliseconds(5))) {
            numAttempts += 1
            if numAttempts == 1 {
                scheduler?.schedule()
            }
            continuation.yield(numAttempts)
        }
        scheduler?.schedule()
        for await attempt in attempts where attempt == 2 { break }
        #expect(numAttempts == 2)
        scheduler = nil
    }

    @Test("Cancelling prevents pending retries")
    func retrySchedulerCancel() async throws {
        var numAttempts = 0
        let scheduler = RetryScheduler(backoff: .init(initialDelay: .milliseconds(50), maxDelay: .milliseconds(50))) {
            numAttempts += 1
        }
        scheduler.schedule()
        scheduler.cancel()
        try await Task.sleep(for: .milliseconds(200))
        #expect(numAttempts == 0)
    }

    @Test("Retry backoff is exponential, bounded, and resettable")
    func retryBackoff() {
        var backoff = RetryBackoff(initialDelay: .seconds(5), maxDelay: .seconds(60))
        #expect((0..<6).map { _ in backoff.nextDelay() } == [5, 10, 20, 40, 60, 60].map { Duration.seconds($0) })
        for _ in 0..<100 {
            _ = backoff.nextDelay()
        }
        #expect(backoff.nextDelay() == .seconds(60))
        backoff.reset()
        #expect(backoff.nextDelay() == .seconds(5))
    }
}

#endif
