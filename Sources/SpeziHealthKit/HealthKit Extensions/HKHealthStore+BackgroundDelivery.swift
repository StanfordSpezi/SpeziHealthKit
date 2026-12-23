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


extension HKHealthStore {
    // Background delivery is a per-app setting, so it doesn't matter which health store instance we use for it.
    @MainActor private static let backgroundDeliveryRegistry: BackgroundDeliveryRegistry = {
        let healthStore = HKHealthStore()
        return BackgroundDeliveryRegistry { objectType in
            try await healthStore.enableBackgroundDelivery(for: objectType, frequency: .immediate)
        } disable: { objectType in
            try await healthStore.disableBackgroundDelivery(for: objectType)
        }
    }()
    
    /// Starts an observer query for the sample types, and enables background delivery for them.
    ///
    /// HealthKit is informed that an update was processed once the `updateHandler` returns.
    @MainActor
    func startBackgroundDelivery(
        for sampleTypes: Set<HKSampleType>,
        withPredicate predicate: NSPredicate? = nil,
        updateHandler: @escaping @MainActor @Sendable (Result<Set<HKSampleType>, any Error>) async -> Void
    ) async -> BackgroundDeliveryObservation {
        let observedSampleTypes = Set(sampleTypes
            .flatMap { $0.effectiveObjectTypesForAuthorization }
            .compactMap { $0 as? HKSampleType })
        let queryDescriptors = observedSampleTypes.map { HKQueryDescriptor(sampleType: $0, predicate: predicate) }
        let observerQuery = HKObserverQuery(queryDescriptors: queryDescriptors) { query, sampleTypes, completionHandler, error in
            // From https://developer.apple.com/documentation/healthkit/hkobserverquery/executing_observer_queries
            // "Whenever a matching sample is added to or deleted from the HealthKit store,
            // the system calls the query’s update handler on the same background queue (but not necessarily the same thread)."
            // So, the observerQuery has to be @Sendable!
            
            // Sadly necessary to enable capture of the `completionHandler` within the `Task`s below (isolation error)
            nonisolated(unsafe) let completionHandler = completionHandler
            let result: Result<Set<HKSampleType>, any Error>
            if let error {
                HealthKit.logger.error(
                    """
                    Failed HealthKit background delivery for observer query \(query) on sample types \(String(describing: sampleTypes)) with error: \(error)
                    """
                )
                result = .failure(error)
            } else if let sampleTypes {
                result = .success(sampleTypes)
            } else {
                // invalid observer query update (both error and sampleTypes were nil).
                // There's nothing we can do here, but we still need to call the completion handler,
                // since HealthKit otherwise stops delivering background updates to the app after a few attempts.
                completionHandler()
                return
            }
            Task { @MainActor in
                await updateHandler(result)
                // Inform HealthKit that the data has been processed:
                // https://developer.apple.com/documentation/healthkit/hkobserverquerycompletionhandler
                completionHandler()
            }
        }
        self.execute(observerQuery)
        let observation = BackgroundDeliveryObservation(
            objectTypes: Set(observedSampleTypes),
            registry: Self.backgroundDeliveryRegistry
        ) { [self, weak observerQuery] in
            if let observerQuery {
                self.stop(observerQuery)
            }
        }
        await observation.start()
        return observation
    }
}

#endif
