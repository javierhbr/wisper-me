import Foundation
import XCTest
import WisprCore
@testable import WisprM

final class PreferencesTests: XCTestCase {
    func testDefaultParakeetMigratesToQuantizedCoreMLWithoutChangingCustomModels() throws {
        let old = Data(#"{"engine":"Parakeet","parakeetModel":"mlx-community/parakeet-tdt-0.6b-v3"}"#.utf8)
        let migrated = try JSONDecoder().decode(Preferences.self, from: old)
        XCTAssertEqual(migrated.parakeetModel, SpeechEngine.coreMLParakeetModel)
        XCTAssertEqual(Preferences().parakeetModel, SpeechEngine.coreMLParakeetModel)
        let custom = Data(#"{"parakeetModel":"/Users/example/my-mlx-model"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: custom).parakeetModel, "/Users/example/my-mlx-model")
    }

    func testOldPreferencesMigrateWithoutResettingPrivacyChoices() throws {
        let old = Data(#"{"engine":"Parakeet","autoInsert":false,"keepHistory":true,"polish":false,"endpoint":"http://localhost:1234/v1/chat/completions"}"#.utf8)
        let preferences = try JSONDecoder().decode(Preferences.self, from: old)
        XCTAssertEqual(preferences.engine.rawValue, "Parakeet")
        XCTAssertFalse(preferences.autoInsert)
        XCTAssertTrue(preferences.keepHistory)
        XCTAssertFalse(preferences.polish)
        XCTAssertEqual(preferences.polishingProvider, .modelServer)
        XCTAssertFalse(preferences.spokenCommands)
        XCTAssertEqual(preferences.endpoint, "http://localhost:1234/v1/chat/completions")
    }
    func testCorrectedWhisperPresetAliasesMigrate() throws {
        let old = Data(#"{"whisperModel":"mlx-community/whisper-small"}"#.utf8)
        let preferences = try JSONDecoder().decode(Preferences.self, from: old)
        XCTAssertEqual(preferences.whisperModel, "mlx-community/whisper-small-mlx")
    }

    func testNewPreferencesOfferAppleIntelligenceWithoutEnablingCorrection() {
        let preferences = Preferences()
        XCTAssertFalse(preferences.polish)
        XCTAssertEqual(preferences.polishingProvider, .appleIntelligence)
    }

    func testExistingEnabledServerIsPreserved() throws {
        let old = Data(#"{"polish":true,"textModel":"local-model"}"#.utf8)
        let preferences = try JSONDecoder().decode(Preferences.self, from: old)
        XCTAssertTrue(preferences.polish)
        XCTAssertEqual(preferences.polishingProvider, .modelServer)
        XCTAssertEqual(preferences.textModel, "local-model")
    }

    func testPolishingProviderRoundTrips() throws {
        var preferences = Preferences()
        preferences.polish = true
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertEqual(restored.polishingProvider, .appleIntelligence)
        XCTAssertTrue(restored.polish)
    }
}
