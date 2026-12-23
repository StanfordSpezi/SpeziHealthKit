//
// This source file is part of the Stanford Spezi open-source project
//
// SPDX-FileCopyrightText: 2022 Stanford University and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import HealthKit
import OSLog
import Spezi
import SwiftUI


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


final class HealthKitSampleCollector<Sample: _HKSampleWithSampleType>: HealthDataCollector {
    /// How this ``HealthKitSampleCollector`` was created, i.e. what it was created for.
    ///
    /// The reason why this type exists is that in the case of the ``CollectSamples`` API specifically,
    /// we want to offer the ability to reset the underlying anchor and start date, which requires us to have the ability to stop a collector.
    /// Should SpeziHealthKit, at some point in the future, start registering additional sample collectors, we'd end up accidentally disabling those as well
    /// when we really just want to disable the ``CollectSamples``-associated ones.
    enum Source {
        /// This instance of the ``HealthKitSampleCollector`` was created by a ``CollectSamples`` instance.
        case collectSamples
    }
    
    /// The result of processing a batch of query results.
    enum BatchOutcome: Equatable {
        /// The standard handled the batch, and the persisted anchor was advanced to the batch's new anchor.
        case anchorAdvanced
        /// The standard handled the batch, but the persisted anchor was changed by someone else while the batch was being handled
        /// (e.g., the sample collection was reset, or an overlapping query for the same sample type advanced it),
        /// or the collector was stopped in the meantime,
        /// so the batch's new anchor was not persisted.
        case superseded
    }
    
    private enum ContinuousQueryOutcome {
        case finished
        case superseded
    }
    
    private enum QueryVariant {
        case anchorQuery(Task<Void, Never>)
        case backgroundDelivery(HKHealthStore.BackgroundObserverQueryInvalidator)
    }
    
    let source: Source
    // This needs to be unowned since the HealthKit module will establish a strong reference to the data source.
    private unowned let healthKit: HealthKit
    private let standard: any HealthKitConstraint
    
    let sampleType: SampleType<Sample>
    private let timeRange: HealthKitQueryTimeRange
    private let predicate: NSPredicate?
    let deliverySetting: HealthDataCollectorDeliverySetting
    @MainActor private(set) var isActive = false
    /// Whether the collector was stopped, and not started again since. In this case, batches that are still being handled must not advance the anchor.
    @MainActor private var isStopped = false
    private var queryVariant: QueryVariant?
    /// Re-runs the query after a failed background update, so that the samples aren't held back until the next HealthKit change or app launch.
    @MainActor private lazy var backgroundRetries = RetryScheduler { [weak self] in
        guard let self, self.isActive else {
            return
        }
        do {
            try await self.anchoredSingleObjectQuery()
        } catch {
            self.healthKit.logger.error("Retrying background update for \(self.sampleType.hkSampleType) failed: \(error)")
            throw error
        }
    }
    
    /// The last successfully-processed query anchor, as persisted in the ``HealthKit-swift.class`` module's anchor storage.
    ///
    /// - throws: if the anchor exists but could not be read. We intentionally don't fall back to an empty anchor in this case.
    @MainActor var persistedAnchor: QueryAnchor {
        get throws {
            try healthKit.queryAnchors.load(for: sampleType) ?? QueryAnchor()
        }
    }
    
    private var healthStore: HKHealthStore { healthKit.healthStore }
    

    required init(
        source: Source,
        healthKit: HealthKit,
        standard: any HealthKitConstraint,
        sampleType: SampleType<Sample>,
        timeRange: HealthKitQueryTimeRange,
        predicate: NSPredicate?,
        deliverySetting: HealthDataCollectorDeliverySetting
    ) {
        self.source = source
        self.healthKit = healthKit
        self.standard = standard
        self.sampleType = sampleType
        self.deliverySetting = deliverySetting
        self.timeRange = timeRange.adjustedToWholeMinute()
        self.predicate = predicate
    }
    

    @MainActor
    func startDataCollection() async {
        guard !isActive else {
            return
        }
        let logger = healthKit.logger
        // We need to set this before starting the query: the observer query's initial update can arrive before `startBackgroundDelivery` returns,
        // and would be ignored if we weren't active yet. This update is what re-delivers any changes that weren't handled during a previous launch.
        isActive = true
        isStopped = false
        do {
            if deliverySetting.continueInBackground {
                // set up a background query
                let queryInvalidator = try await healthStore.startBackgroundDelivery(for: [sampleType.hkSampleType]) { [weak self] result in
                    guard let self, self.isActive else {
                        // if the sample collector has been turned off, we don't want to process these.
                        if case .success((_, let completionHandler)) = result {
                            completionHandler()
                        }
                        return
                    }
                    await self.handleBackgroundUpdate(result)
                }
                guard isActive else {
                    // the collector was stopped while we were still setting up the background delivery.
                    queryInvalidator.invalidate()
                    healthStore.disableBackgroundDelivery(for: [sampleType.hkSampleType])
                    return
                }
                queryVariant = .backgroundDelivery(queryInvalidator)
            } else {
                // set up a non-background query
                startAnchoredContinuousObjectQuery()
            }
        } catch {
            isActive = false
            logger.error("Could not Process HealthKit data collection: \(error.localizedDescription)")
        }
    }
    
    
    @MainActor
    private func handleBackgroundUpdate(
        _ result: Result<(sampleTypes: Set<HKSampleType>, completionHandler: HKObserverQueryCompletionHandler), any Error>
    ) async {
        let logger = healthKit.logger
        switch result {
        case .failure(let error):
            logger.error("Error in background delivery: \(error)")
        case let .success((sampleTypes, completionHandler)):
            defer {
                // Inform to HealthKit that the data has been processed:
                // https://developer.apple.com/documentation/healthkit/hkobserverquerycompletionhandler
                completionHandler()
            }
            guard !sampleTypes.isEmpty else {
                return
            }
            let expectedSampleTypes = sampleType.effectiveSampleTypesForAuthentication.compactMapIntoSet { $0.hkSampleType }
            guard !sampleTypes.isDisjoint(with: expectedSampleTypes) else {
                logger.warning("Received Observation query types (\(sampleTypes)) are not corresponding to the CollectSamples type \(self.sampleType.hkSampleType)")
                return
            }
            do {
                try await anchoredSingleObjectQuery()
            } catch {
                logger.error("Could not query samples in a background update for \(self.sampleType.hkSampleType): \(error)")
                if isActive {
                    backgroundRetries.schedule()
                }
            }
        }
    }
    
    
    @MainActor
    func stopDataCollection() async {
        guard isActive else {
            return
        }
        isActive = false
        isStopped = true
        backgroundRetries.cancel()
        switch exchange(&queryVariant, with: nil) {
        case nil:
            break
        case .anchorQuery(let task):
            task.cancel()
        case .backgroundDelivery(let invalidator):
            invalidator.invalidate()
            healthStore.disableBackgroundDelivery(for: [sampleType.hkSampleType])
        }
    }


    /// Fetches all changes since the last persisted anchor, and hands them to the standard.
    ///
    /// If the standard fails to handle the changes, the anchor is not advanced and this function throws;
    /// the changes will be delivered again the next time this function is called.
    /// It is the caller's responsibility to schedule a retry.
    @MainActor
    private func anchoredSingleObjectQuery() async throws {
        let previousAnchor = try persistedAnchor
        var anchor = previousAnchor
        nonisolated(unsafe) let predicate = self.predicate
        let (added, deleted) = try await healthKit.query(
            sampleType,
            timeRange: timeRange,
            anchor: &anchor,
            predicate: predicate
        )
        try await processQueryResult(added: added, deleted: deleted, previousAnchor: previousAnchor, newAnchor: anchor)
    }

    
    /// Starts a long-running anchored object query, which delivers all changes since the last persisted anchor, and then continues to deliver new changes.
    ///
    /// The results stream of a long-running anchored object query cannot re-deliver a batch.
    /// Therefore, if processing a batch fails, we stop the query and, after a backoff delay,
    /// start a new one from the last successfully persisted anchor, which re-delivers the failed batch.
    /// If a batch is superseded (i.e., the persisted anchor was changed by someone else while the batch was being handled),
    /// the query is restarted immediately from the now-persisted anchor, since the stream's subsequent batches would build on an anchor that is no longer current.
    /// Stopping the data collection cancels the task, including any pending restart.
    @MainActor
    private func startAnchoredContinuousObjectQuery() {
        let logger = healthKit.logger
        let task = Task { @MainActor in
            var backoff = RetryBackoff()
            while isActive && !Task.isCancelled {
                do {
                    switch try await runAnchoredContinuousObjectQuery(onBatchProcessed: { backoff.reset() }) {
                    case .finished:
                        return
                    case .superseded:
                        continue
                    }
                } catch {
                    guard isActive && !Task.isCancelled else {
                        return
                    }
                    let delay = backoff.nextDelay()
                    logger.error(
                        "Failed to process HealthKit samples for \(self.sampleType.hkSampleType). Restarting from last persisted anchor in \(delay). Error: \(error)"
                    )
                    do {
                        try await Task.sleep(for: delay)
                    } catch {
                        return
                    }
                }
            }
        }
        queryVariant = .anchorQuery(task)
    }
    
    
    @MainActor
    private func runAnchoredContinuousObjectQuery(onBatchProcessed: () -> Void) async throws -> ContinuousQueryOutcome {
        var currentAnchor = try persistedAnchor
        let samplePredicate = sampleType._makeSamplePredicate(
            filter: NSCompoundPredicate(andPredicateWithSubpredicates: [timeRange.predicate, predicate].compactMap(\.self))
        )
        let queryDescriptor = HKAnchoredObjectQueryDescriptor(
            predicates: [samplePredicate],
            anchor: currentAnchor.hkAnchor
        )
        for try await update in queryDescriptor.results(for: healthStore) {
            guard isActive && !Task.isCancelled else {
                return .finished
            }
            let newAnchor = QueryAnchor(update.newAnchor)
            let outcome = try await processQueryResult(
                added: update.addedSamples,
                deleted: update.deletedObjects,
                previousAnchor: currentAnchor,
                newAnchor: newAnchor
            )
            onBatchProcessed()
            switch outcome {
            case .anchorAdvanced:
                currentAnchor = newAnchor
            case .superseded:
                return .superseded
            }
        }
        return .finished
    }
    
    
    /// Hands a batch of query results to the standard, and advances the persisted anchor to `newAnchor` only if the standard successfully handled the batch.
    ///
    /// The anchor is advanced only if the persisted anchor still is `previousAnchor`, i.e. the anchor the batch was queried from.
    /// The check and the write are a single atomic operation with respect to all other reads and writes of this sample type's anchor
    /// (including ``HealthKit-swift.class/resetSampleCollection(for:)``).
    /// If the persisted anchor was changed while the standard was handling the batch (e.g., because the sample collection was reset,
    /// or because an overlapping query for the same sample type already advanced it), the batch is superseded and `newAnchor` is not persisted;
    /// otherwise, a stale batch could undo a reset or move the anchor backwards.
    /// The same applies if the collector was stopped in the meantime. This covers a reset during a sample type's very first batch,
    /// which the anchor comparison can't detect, since there is no stored anchor before or after the reset.
    /// The batch's samples have already been handed to the standard in that case, which is fine given the at-least-once delivery semantics.
    ///
    /// - parameter previousAnchor: The anchor the batch was queried from.
    /// - parameter newAnchor: The anchor returned by the query for this batch.
    /// - returns: Whether the persisted anchor was advanced, or the batch was superseded.
    /// - throws: if either of the standard's handlers throws, or if the anchor could not be read or persisted.
    ///     In both cases, the persisted anchor is left unchanged (or, if persisting failed, may not reflect `newAnchor`),
    ///     meaning that the batch will be delivered again by the next query.
    @MainActor
    @discardableResult
    func processQueryResult(
        added: some Collection<Sample> & Sendable,
        deleted: some Collection<HKDeletedObject> & Sendable,
        previousAnchor: QueryAnchor,
        newAnchor: QueryAnchor
    ) async throws -> BatchOutcome {
        if !deleted.isEmpty {
            try await standard.handleDeletedObjects(deleted, ofType: sampleType)
        }
        if !added.isEmpty {
            try await standard.handleNewSamples(added, ofType: sampleType)
        }
        // `resetSampleCollection(for:)` stops the collector before it clears the anchor. Since there is no suspension point
        // between this check and the write, and both happen on the main actor, a reset can't slip in between.
        guard !isStopped else {
            healthKit.logger.notice(
                "Not advancing query anchor for \(self.sampleType.hkSampleType): the collector was stopped while the batch was being handled."
            )
            return .superseded
        }
        let didStore = try healthKit.queryAnchors.compareAndStore(newAnchor, for: sampleType) { currentAnchor in
            // no stored anchor is equivalent to an empty anchor (see `persistedAnchor`).
            (currentAnchor ?? QueryAnchor()).representsSamePosition(as: previousAnchor)
        }
        guard didStore else {
            healthKit.logger.notice(
                "Not advancing query anchor for \(self.sampleType.hkSampleType): it was changed while the batch was being handled (e.g., by a reset or an overlapping query)."
            )
            return .superseded
        }
        return .anchorAdvanced
    }
}


extension HealthKitQueryTimeRange {
    /// Returns a new ``HealthKitQueryTimeRange``, with all components from the second down set to 0, and the minute rounded away from the current date.
    ///
    /// The purpose here is that we want to start the data collection at the previous full minute mark,
    /// to make it deterministic to manually entered data in HealthKit.
    func adjustedToWholeMinute() -> Self {
        let cal = Calendar.current
        func imp(_ date: Date) -> Date {
            var components = cal.dateComponents(in: .current, from: date)
            components.second = 0
            components.nanosecond = 0
            if date > .now {
                components.minute = (components.minute ?? 0) + 1
            }
            if let date = cal.date(from: components) {
                return date
            } else {
                preconditionFailure("Unable to compute date")
            }
        }
        return Self(imp(range.lowerBound)...imp(range.upperBound))
    }
}

#endif
