import Foundation
import XCTest
@testable import WisprM

final class AppleIntelligencePolisherTests: XCTestCase {
    /// Opt in on a compatible Mac; ordinary tests never require the system model.
    func testLiveAppleIntelligenceIfRequested() async throws {
        guard ProcessInfo.processInfo.environment["WISPRM_LIVE_APPLE_INTELLIGENCE"] == "1" else {
            throw XCTSkip("Set WISPRM_LIVE_APPLE_INTELLIGENCE=1 to exercise the on-device system model.")
        }
        let status = AppleIntelligencePolisher.availability(language: "en")
        guard status.isAvailable else { throw XCTSkip(status.message) }
        let original = "Yesterday, Alex go to the store and buy two apple."
        let corrected = try await AppleIntelligencePolisher.polish(original, language: "en", style: .natural)
        print("Apple Intelligence grammar fixture: \(original) -> \(corrected)")
        XCTAssertNotEqual(corrected, original)
        XCTAssertTrue(corrected.contains("Alex"))
        XCTAssertTrue(corrected.contains("two"))

        let sourceText = "This damn printer don't work, and Alex need two copy."
        let editedSource = try await AppleIntelligencePolisher.polish(sourceText, language: "en", style: .natural)
        print("Apple Intelligence source-text fixture: \(sourceText) -> \(editedSource)")
        XCTAssertNotEqual(editedSource, sourceText)
        XCTAssertTrue(editedSource.contains("Alex"))
        XCTAssertTrue(editedSource.contains("two"))

        let medicalText = "The report say Alex have cancer and need two appointment."
        let editedMedicalText = try await AppleIntelligencePolisher.polish(medicalText, language: "en", style: .natural)
        print("Apple Intelligence medical-news fixture: \(medicalText) -> \(editedMedicalText)")
        XCTAssertNotEqual(editedMedicalText, medicalText)
        XCTAssertTrue(editedMedicalText.contains("Alex"))
        XCTAssertTrue(editedMedicalText.contains("cancer"))
        XCTAssertTrue(editedMedicalText.contains("two"))
    }

    func testInputBudgetCountsUTF8Bytes() throws {
        XCTAssertNoThrow(try AppleIntelligencePolisher.validateInput(String(repeating: "a", count: 6_000)))
        XCTAssertNoThrow(try AppleIntelligencePolisher.validateInput(String(repeating: "é", count: 3_000)))
        XCTAssertThrowsError(try AppleIntelligencePolisher.validateInput(String(repeating: "é", count: 3_001)))
        XCTAssertThrowsError(try AppleIntelligencePolisher.validateInput(" \n\t"))
    }

    func testOutputCleanupPreservesTranscriptStructure() throws {
        let original = "Meet Zoë at 10.\n\n- Bring two apples."
        let output = try AppleIntelligencePolisher.cleanOutput(" \n<think>private reasoning</think>" + original + "\n ", original: original)
        XCTAssertEqual(output, original)
    }

    func testUnusableOutputIsRejected() {
        for output in [" \n", "<think>unfinished", "</think>Text", "< think>Text", String(repeating: "a", count: 16_001)] {
            XCTAssertThrowsError(try AppleIntelligencePolisher.cleanOutput(output, original: "Original."))
        }
    }

    func testStringResponseDecodesCorrectedTranscript() throws {
        let response = #"{"text":"Alex went to the store.\n\nBring two apples."}"#
        XCTAssertEqual(try AppleIntelligencePolisher.decodeResponse(response, original: "Alex go to the store."),
                       "Alex went to the store.\n\nBring two apples.")
    }

    func testOneCompleteJSONFenceIsAcceptedWithoutExtractingFromCommentary() throws {
        let json = #"{"text":"Alex brought two apples."}"#
        XCTAssertEqual(try AppleIntelligencePolisher.decodeResponse("```json\n" + json + "\n```", original: "Alex bring two apple."),
                       "Alex brought two apples.")
        XCTAssertEqual(try AppleIntelligencePolisher.decodeResponse("```\n" + json + "\n```", original: "Alex bring two apple."),
                       "Alex brought two apples.")
        for response in ["Here is the correction:\n" + json, json + "\nMore commentary.",
                         "```json\n" + json + "\n```\nMore commentary.", "```json\nSorry, I cannot help.\n```"] {
            XCTAssertThrowsError(try AppleIntelligencePolisher.decodeResponse(response, original: "Original."))
        }
    }

    func testStringResponsePreservesEscapedNamesQuotesPathsAndParagraphs() throws {
        let original = "Zoë said \"two\".\n\nUse C:\\Notes\\draft.txt."
        let data = try JSONSerialization.data(withJSONObject: ["text": original])
        let response = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertEqual(try AppleIntelligencePolisher.decodeResponse(response, original: original), original)
    }

    func testRefusalAndMalformedStringResponsesCannotReplaceTranscript() {
        for response in ["Sorry, I can't help with that.", "Detected content likely to be unsafe",
                         #"{"text":""}"#, #"{"text":null}"#, #"{"explanation":"I cannot edit this."}"#,
                         #"{"text":"unfinished"#] {
            XCTAssertThrowsError(try AppleIntelligencePolisher.decodeResponse(response, original: "Original transcript."))
        }
    }

    func testCancelledPolishingDoesNotStartGeneration() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AppleIntelligencePolisher.polish("She go yesterday.", language: "en", style: .natural)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled polishing must not generate text")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
