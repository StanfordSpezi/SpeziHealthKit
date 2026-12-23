//
// This source file is part of the Stanford Spezi open-source project
//
// SPDX-FileCopyrightText: 2026 Stanford University and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import HealthKit


/// Manages the background delivery registration that belongs to an observer query.
///
/// If background delivery can't be enabled, this is retried until it succeeds or the observation is stopped.
/// The observer query keeps running in the meantime, and still delivers updates while the app is running.
@MainActor
final class BackgroundDeliveryObservation {
    let objectTypes: Set<HKObjectType>
    private let registry: BackgroundDeliveryRegistry
    private let stopQuery: @MainActor () -> Void
    private var isEnabled = false
    private var isStopped = false
    private let retryBackoff: RetryBackoff
    private lazy var enableRetries = RetryScheduler(backoff: retryBackoff) { [weak self] in
        try await self?.enable()
    }
    
    init(
        objectTypes: Set<HKObjectType>,
        registry: BackgroundDeliveryRegistry,
        retryBackoff: RetryBackoff = RetryBackoff(),
        stopQuery: @escaping @MainActor () -> Void
    ) {
        self.objectTypes = objectTypes
        self.registry = registry
        self.retryBackoff = retryBackoff
        self.stopQuery = stopQuery
    }
    
    /// Enables background delivery, and schedules a retry if this fails.
    func start() async {
        do {
            try await enable()
        } catch {
            if !isStopped {
                enableRetries.schedule()
            }
        }
    }
    
    private func enable() async throws {
        guard !isStopped, !isEnabled else {
            return
        }
        do {
            try await registry.enable(for: objectTypes)
        } catch {
            HealthKit.logger.error("Could not enable HealthKit background delivery for \(self.objectTypes): \(error)")
            throw error
        }
        if isStopped {
            // we were stopped while enabling the background delivery.
            await registry.disable(for: objectTypes)
        } else {
            isEnabled = true
        }
    }
    
    /// Stops the observer query, and gives up the background delivery registration.
    func stop() async {
        guard !isStopped else {
            return
        }
        isStopped = true
        enableRetries.cancel()
        stopQuery()
        if isEnabled {
            isEnabled = false
            await registry.disable(for: objectTypes)
        }
    }
}

#endif
