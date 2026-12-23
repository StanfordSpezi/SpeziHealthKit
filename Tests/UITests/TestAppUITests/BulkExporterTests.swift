//
// This source file is part of the Stanford Spezi open-source project
//
// SPDX-FileCopyrightText: 2022 Stanford University and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import XCTest


final class BulkExporterTests: SpeziHealthKitTests {
    @MainActor
    func testBulkExport() throws {
        let app = XCUIApplication(launchArguments: ["--collectedSamplesOnly"])
        try launchAndHandleInitialStuff(app, resetEverything: true, deleteAllHealthData: true)
        sleep(for: .seconds(1))
        app.buttons["Bulk Exporter"].tap()
        app.buttons["Request full access"].tap()
        app.handleHealthKitAuthorization()
        
        app.buttons["Add Historical Data"].tap()
        XCTAssert(app.staticTexts["Adding Historical Samples…"].waitForExistence(timeout: 2))
        XCTAssert(app.staticTexts["Adding Historical Samples…"].waitForNonExistence(timeout: 120))
        XCTAssert(app.buttons["Add Historical Data"].waitForExistence(timeout: 20))
        
        XCTAssertEqual(try XCTUnwrap(app.numExportedSamples), 0)
        XCTAssertGreaterThan(try XCTUnwrap(app.numTestingSamples), 0)
        
        app.buttons["Start Bulk Export"].tap()
        sleep(for: .seconds(1.5))
        app.buttons["Pause"].tap()
        sleep(for: .seconds(2))
        app.buttons["Start"].tap()
        XCTAssert(app.staticTexts["State, completed"].waitForExistence(timeout: 180))
        XCTAssertEqual(try XCTUnwrap(app.numExportedSamples), try XCTUnwrap(app.numTestingSamples))
    }
    
    
    @MainActor
    func testBulkExportReset() throws {
        let app = XCUIApplication(launchArguments: ["--collectedSamplesOnly"])
        try launchAndHandleInitialStuff(app, resetEverything: true, deleteAllHealthData: true)
        sleep(for: .seconds(1))
        
        app.buttons["Bulk Exporter"].tap()
        app.buttons["Request full access"].tap()
        app.handleHealthKitAuthorization()
        
        app.buttons["Add Historical Data"].tap()
        XCTAssert(app.staticTexts["Adding Historical Samples…"].waitForExistence(timeout: 2))
        XCTAssert(app.staticTexts["Adding Historical Samples…"].waitForNonExistence(timeout: 120))
        XCTAssert(app.buttons["Add Historical Data"].waitForExistence(timeout: 20))
        
        XCTAssertEqual(try XCTUnwrap(app.numExportedSamples), 0)
        XCTAssertGreaterThan(try XCTUnwrap(app.numTestingSamples), 0)
        
        app.buttons["Start Bulk Export"].tap()
        sleep(for: .seconds(1.5))
        app.buttons["Pause"].tap()
        sleep(for: .seconds(3))
        let numExportedSamplesFirstSession = try XCTUnwrap(app.numExportedSamples)
        app.terminate()
        
        try launchAndHandleInitialStuff(app, resetEverything: false, deleteAllHealthData: false)
        app.buttons["Bulk Exporter"].tap()
        sleep(for: .seconds(1))
        XCTAssertEqual(try XCTUnwrap(app.numExportedSamples), 0)
        XCTAssertGreaterThan(try XCTUnwrap(app.numTestingSamples), 0)
        
        app.buttons["Start Bulk Export"].tap()
        XCTAssert(app.staticTexts["State, completed"].waitForExistence(timeout: 180))
        XCTAssertEqual(try XCTUnwrap(app.numExportedSamples) + numExportedSamplesFirstSession, try XCTUnwrap(app.numTestingSamples))
    }
    
    
    @MainActor
    func testDeleteSessionRestorationInfo() throws {
        let app = XCUIApplication(launchArguments: ["--collectedSamplesOnly"])
        try launchAndHandleInitialStuff(app, resetEverything: true, deleteAllHealthData: true)
        sleep(for: .seconds(1))
        
        app.buttons["Bulk Exporter"].tap()
        app.buttons["Request full access"].tap()
        app.handleHealthKitAuthorization()
        
        app.buttons["Add Historical Data"].tap()
        XCTAssert(app.staticTexts["Adding Historical Samples…"].waitForExistence(timeout: 2))
        XCTAssert(app.staticTexts["Adding Historical Samples…"].waitForNonExistence(timeout: 120))
        XCTAssert(app.buttons["Add Historical Data"].waitForExistence(timeout: 20))
        
        XCTAssertEqual(try XCTUnwrap(app.numExportedSamples), 0)
        XCTAssertGreaterThan(try XCTUnwrap(app.numTestingSamples), 0)
        
        app.buttons["Start Bulk Export"].tap()
        sleep(for: .seconds(1.5))
        app.buttons["Pause"].tap()
        sleep(for: .seconds(1))
        app.terminate()
        
        try launchAndHandleInitialStuff(app, resetEverything: false, deleteAllHealthData: false)
        app.buttons["Bulk Exporter"].tap()
        // The view counts the testing samples asynchronously when it appears.
        XCTAssert(app.waitForNonzeroTestingSamples(timeout: 30))
        XCTAssertEqual(try XCTUnwrap(app.numExportedSamples), 0)
        XCTAssertGreaterThan(try XCTUnwrap(app.numTestingSamples), 0)
        
        app.buttons["Reset ExportSession"].tap()
        
        app.buttons["Start Bulk Export"].tap()
        XCTAssert(app.staticTexts["State, completed"].waitForExistence(timeout: 60))
        XCTAssertEqual(try XCTUnwrap(app.numExportedSamples), try XCTUnwrap(app.numTestingSamples))
    }
}


extension XCUIApplication {
    var numExportedSamples: Int? {
        let value = self.staticTexts.matching(NSPredicate(format: "label MATCHES '# Exported Samples, .*'")).firstMatch.value
        return (value as? String).flatMap(Int.init)
    }
    
    var numTestingSamples: Int? {
        let value = self.staticTexts.matching(NSPredicate(format: "label MATCHES '# Expected Samples, .*'")).firstMatch.value
        return (value as? String).flatMap(Int.init)
    }
    
    /// Waits until the Bulk Exporter view shows a nonzero number of expected samples.
    func waitForNonzeroTestingSamples(timeout: TimeInterval) -> Bool {
        staticTexts.matching(NSPredicate(format: "label MATCHES '# Expected Samples, [1-9].*'")).firstMatch.waitForExistence(timeout: timeout)
    }
}
