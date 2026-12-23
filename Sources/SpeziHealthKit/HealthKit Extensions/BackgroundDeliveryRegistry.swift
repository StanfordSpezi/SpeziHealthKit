//
// This source file is part of the Stanford Spezi open-source project
//
// SPDX-FileCopyrightText: 2026 Stanford University and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import HealthKit
import SpeziFoundation


/// Keeps track of which object types HealthKit's background delivery is currently needed for.
///
/// Background delivery is enabled once per app and object type, but can be used by several observations at the same time.
/// The registry enables it for the first user of an object type, and disables it once the last one is gone.
///
/// All operations run one after another. Otherwise, a slow disable operation could take effect after a newer registration already enabled the type again.
@MainActor
final class BackgroundDeliveryRegistry {
    typealias Operation = @MainActor (HKObjectType) async throws -> Void
    
    private let enableOperation: Operation
    private let disableOperation: Operation
    private let disableBackoff: RetryBackoff
    private let maxNumDisableAttempts = 3
    private let semaphore = AsyncSemaphore(value: 1)
    private(set) var numUsers: [HKObjectType: Int] = [:]
    
    init(
        disableBackoff: RetryBackoff = .init(initialDelay: .milliseconds(250), maxDelay: .seconds(1)),
        enable: @escaping Operation,
        disable: @escaping Operation
    ) {
        self.disableBackoff = disableBackoff
        self.enableOperation = enable
        self.disableOperation = disable
    }
    
    /// Registers a user for each of the object types, and enables background delivery where necessary.
    ///
    /// - throws: if background delivery could not be enabled for one of the types. In this case, no user is registered for any of them.
    func enable(for objectTypes: Set<HKObjectType>) async throws {
        await semaphore.wait()
        defer {
            semaphore.signal()
        }
        var registered: Set<HKObjectType> = []
        do {
            for objectType in objectTypes {
                if numUsers[objectType] == nil {
                    try await enableOperation(objectType)
                }
                numUsers[objectType, default: 0] += 1
                registered.insert(objectType)
            }
        } catch {
            for objectType in registered {
                await removeUser(of: objectType)
            }
            throw error
        }
    }
    
    /// Removes a user for each of the object types, and disables background delivery for those that no longer have any.
    func disable(for objectTypes: Set<HKObjectType>) async {
        // We use a new task, so that this also completes if the current task is cancelled.
        await Task {
            await semaphore.wait()
            defer {
                semaphore.signal()
            }
            for objectType in objectTypes {
                await removeUser(of: objectType)
            }
        }.value
    }
    
    private func removeUser(of objectType: HKObjectType) async {
        guard let count = numUsers[objectType] else {
            return
        }
        guard count <= 1 else {
            numUsers[objectType] = count - 1
            return
        }
        numUsers[objectType] = nil
        var backoff = disableBackoff
        for attempt in 1...maxNumDisableAttempts {
            do {
                try await disableOperation(objectType)
                return
            } catch {
                HealthKit.logger.error("Could not disable HealthKit background delivery for \(objectType) (attempt \(attempt)): \(error)")
            }
            if attempt < maxNumDisableAttempts {
                try? await Task.sleep(for: backoff.nextDelay())
            }
        }
    }
}

#endif
