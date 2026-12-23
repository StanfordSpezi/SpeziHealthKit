//
// This source file is part of the Stanford Spezi open-source project
//
// SPDX-FileCopyrightText: 2026 Stanford University and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import Foundation
import HealthKit
import Spezi
@testable import SpeziHealthKit
import SpeziTesting
import Testing


private actor CallRecordingStandard: Standard, HealthKitConstraint {
    enum Call {
        case added
        case deleted
    }

    private(set) var calls: [Call] = []

    func handleNewSamples<Sample>(
        _ addedSamples: some Collection<Sample> & Sendable,
        ofType sampleType: SampleType<Sample>
    ) async throws {
        calls.append(.added)
    }

    func handleDeletedObjects<Sample>(
        _ deletedObjects: some Collection<HKDeletedObject> & Sendable,
        ofType sampleType: SampleType<Sample>
    ) async throws {
        calls.append(.deleted)
    }
}


// Uses a different sample type than the other tests, since the storage is shared between all tests in the process.
@Suite("Anchor Storage", .serialized)
@MainActor
struct AnchorStorageTests {
    private let sampleType = SampleType.flightsClimbed
    private let standard = CallRecordingStandard()
    private let healthKit = HealthKit()

    init() {
        withDependencyResolution(standard: standard) { [healthKit] in
            healthKit
        }
    }

    /// Finds the file in which the sample type's anchor is persisted.
    private func anchorFileUrl() throws -> URL {
        let filename = "edu.stanford.Spezi.SpeziHealthKit.queryAnchors.\(sampleType.id).localstorage"
        let enumerator = FileManager.default.enumerator(at: .applicationSupportDirectory, includingPropertiesForKeys: nil)
        let url = enumerator?.lazy.compactMap { $0 as? URL }.first { $0.lastPathComponent == filename }
        return try #require(url)
    }

    @Test("Additions are delivered before deletions")
    func additionsBeforeDeletions() async throws {
        defer {
            try? healthKit.queryAnchors.store(nil, for: sampleType)
        }
        try healthKit.queryAnchors.store(nil, for: sampleType)
        let collector = HealthKitSampleCollector(
            source: .collectSamples,
            healthKit: healthKit,
            standard: standard,
            sampleType: sampleType,
            timeRange: .ever,
            predicate: nil,
            deliverySetting: .init(startSetting: .manual, continueInBackground: false)
        )
        let sample = HKQuantitySample(
            type: sampleType.hkSampleType,
            quantity: HKQuantity(unit: .count(), doubleValue: 1),
            start: .now,
            end: .now
        )
        // HKDeletedObject has no public initializer
        let deletedObject = try #require((HKDeletedObject.self as NSObject.Type).init() as? HKDeletedObject)
        try await collector.processQueryResult(
            added: [sample],
            deleted: [deletedObject],
            previousAnchor: QueryAnchor(),
            newAnchor: QueryAnchor(HKQueryAnchor(fromValue: 1))
        )
        #expect(await standard.calls == [.added, .deleted])
    }

    @Test("Query anchors are excluded from backups")
    func anchorsExcludedFromBackup() throws {
        defer {
            try? healthKit.queryAnchors.store(nil, for: sampleType)
        }
        try healthKit.queryAnchors.store(QueryAnchor(HKQueryAnchor(fromValue: 1)), for: sampleType)
        let values = try anchorFileUrl().resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test("A failed reset is reported, and can be retried")
    func failedResetThrows() async throws {
        let anchor = QueryAnchor(HKQueryAnchor(fromValue: 1))
        try healthKit.queryAnchors.store(anchor, for: sampleType)
        // prevent the file from being deleted
        let path = try anchorFileUrl().path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path)
            try? healthKit.queryAnchors.store(nil, for: sampleType)
        }
        await #expect(throws: (any Error).self) {
            try await healthKit.resetSampleCollection(for: sampleType)
        }
        #expect(try healthKit.queryAnchors.load(for: sampleType) == anchor)

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path)
        try await healthKit.resetSampleCollection(for: sampleType)
        #expect(try healthKit.queryAnchors.load(for: sampleType) == nil)
    }
}

#endif
