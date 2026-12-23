//
// This source file is part of the Stanford Spezi open-source project
//
// SPDX-FileCopyrightText: 2026 Stanford University and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import HealthKit
@testable import SpeziHealthKit
import Testing


@Suite("Background Delivery")
@MainActor
struct BackgroundDeliveryTests {
    /// Simulates HealthKit's per-app background delivery setting.
    @MainActor
    private final class FakeHealthKit {
        struct Failure: Error {}

        private(set) var enabledTypes: Set<HKObjectType> = []
        private(set) var numEnableCalls = 0
        private(set) var numDisableCalls = 0
        var numEnableFailures = 0
        var numDisableFailures = 0
        var typesFailingToEnable: Set<HKObjectType> = []
        var operationDelay: Duration = .zero

        func makeRegistry() -> BackgroundDeliveryRegistry {
            BackgroundDeliveryRegistry(disableBackoff: .init(initialDelay: .milliseconds(1), maxDelay: .milliseconds(1))) { type in
                self.numEnableCalls += 1
                try? await Task.sleep(for: self.operationDelay)
                if self.numEnableFailures > 0 {
                    self.numEnableFailures -= 1
                    throw Failure()
                }
                if self.typesFailingToEnable.contains(type) {
                    throw Failure()
                }
                self.enabledTypes.insert(type)
            } disable: { type in
                self.numDisableCalls += 1
                try? await Task.sleep(for: self.operationDelay)
                if self.numDisableFailures > 0 {
                    self.numDisableFailures -= 1
                    throw Failure()
                }
                self.enabledTypes.remove(type)
            }
        }
    }

    private let heartRate: HKObjectType = SampleType.heartRate.hkSampleType
    private let stepCount: HKObjectType = SampleType.stepCount.hkSampleType
    private let fake = FakeHealthKit()

    private func makeObservation(
        _ registry: BackgroundDeliveryRegistry,
        onStop: @escaping @MainActor () -> Void = {}
    ) -> BackgroundDeliveryObservation {
        BackgroundDeliveryObservation(
            objectTypes: [heartRate],
            registry: registry,
            retryBackoff: .init(initialDelay: .milliseconds(1), maxDelay: .milliseconds(1)),
            stopQuery: onStop
        )
    }

    @Test("Background delivery is only disabled once there are no users left")
    func sharedUsers() async throws {
        let registry = fake.makeRegistry()
        try await registry.enable(for: [heartRate])
        try await registry.enable(for: [heartRate, stepCount])
        #expect(fake.numEnableCalls == 2)
        await registry.disable(for: [heartRate])
        #expect(fake.enabledTypes == [heartRate, stepCount])
        await registry.disable(for: [heartRate, stepCount])
        #expect(fake.enabledTypes.isEmpty)
        #expect(registry.numUsers.isEmpty)
    }

    @Test("If one type can't be enabled, the others are rolled back")
    func enableFailureRollsBack() async throws {
        let registry = fake.makeRegistry()
        try await registry.enable(for: [heartRate])
        fake.typesFailingToEnable = [stepCount]
        await #expect(throws: FakeHealthKit.Failure.self) {
            try await registry.enable(for: [heartRate, stepCount])
        }
        #expect(registry.numUsers == [heartRate: 1])
        #expect(fake.enabledTypes == [heartRate])
    }

    @Test("Failed disable operations are retried, even if the task is cancelled")
    func disableIsRetried() async throws {
        let registry = fake.makeRegistry()
        try await registry.enable(for: [heartRate])
        fake.numDisableFailures = 2
        let task = Task {
            await registry.disable(for: [heartRate])
        }
        task.cancel()
        await task.value
        #expect(fake.numDisableCalls == 3)
        #expect(fake.enabledTypes.isEmpty)
    }

    @Test("A slow disable operation doesn't affect a newer registration")
    func disableDoesNotAffectNewerRegistration() async throws {
        let registry = fake.makeRegistry()
        try await registry.enable(for: [heartRate])
        fake.operationDelay = .milliseconds(50)
        let disable = Task {
            await registry.disable(for: [heartRate])
        }
        while fake.numDisableCalls == 0 {
            await Task.yield()
        }
        try await registry.enable(for: [heartRate])
        await disable.value
        #expect(fake.enabledTypes == [heartRate])
        #expect(registry.numUsers == [heartRate: 1])
    }

    @Test("Enabling is retried, while the observer query keeps running", .timeLimit(.minutes(1)))
    func enablingIsRetried() async throws {
        fake.numEnableFailures = 3
        var isQueryStopped = false
        let observation = makeObservation(fake.makeRegistry()) { isQueryStopped = true }
        await observation.start()
        #expect(!isQueryStopped)
        while fake.enabledTypes.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(fake.numEnableCalls == 4)
        #expect(!isQueryStopped)
        await observation.stop()
        #expect(isQueryStopped)
        #expect(fake.enabledTypes.isEmpty)
    }

    @Test("Stopping ends the retries")
    func stoppingEndsRetries() async throws {
        fake.numEnableFailures = .max
        let observation = makeObservation(fake.makeRegistry())
        await observation.start()
        await observation.stop()
        let numCalls = fake.numEnableCalls
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.numEnableCalls == numCalls)
    }

    @Test("Stopping while background delivery is being enabled doesn't leave it enabled")
    func stoppingWhileEnabling() async throws {
        let registry = fake.makeRegistry()
        fake.operationDelay = .milliseconds(50)
        let observation = makeObservation(registry)
        let start = Task {
            await observation.start()
        }
        while fake.numEnableCalls == 0 {
            await Task.yield()
        }
        await observation.stop()
        await start.value
        #expect(fake.enabledTypes.isEmpty)
        #expect(registry.numUsers.isEmpty)
    }
}

#endif
