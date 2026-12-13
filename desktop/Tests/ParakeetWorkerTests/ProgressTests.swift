import Foundation
import XCTest
@testable import WisprParakeetWorker

final class NativeDownloadProgressTests: XCTestCase {
    func testRepeatedCallbacksAreDeduplicatedAndNewPercentagesAreThrottled() {
        let progress = NativeDownloadProgress()
        XCTAssertEqual(progress.update(0, now: 0), 0)
        for _ in 0..<10_000 { XCTAssertNil(progress.update(0, now: 0.01)) }
        XCTAssertNil(progress.update(0.1, now: 0.01))
        XCTAssertEqual(progress.update(0.1, now: 0.1), 10)
        XCTAssertNil(progress.update(0.2, now: 0.15))
        XCTAssertEqual(progress.update(0.2, now: 0.21), 20)
        XCTAssertEqual(progress.update(1, now: 0.22), 100)
        XCTAssertNil(progress.update(1, now: 1))
    }

    func testInvalidFractionsAreIgnoredAndFiniteFractionsAreClamped() {
        let progress = NativeDownloadProgress()
        XCTAssertNil(progress.update(.nan, now: 0))
        XCTAssertNil(progress.update(.infinity, now: 0))
        XCTAssertNil(progress.update(-.infinity, now: 0))
        XCTAssertNil(progress.update(0.5, now: .nan))
        XCTAssertEqual(progress.update(-0.5, now: 0), 0)
        XCTAssertEqual(progress.update(2, now: 0.01), 100)
    }

    func testConcurrentRepeatedCallbacksEmitOnce() {
        let progress = NativeDownloadProgress()
        let lock = NSLock()
        var emissions = 0
        DispatchQueue.concurrentPerform(iterations: 1_000) { _ in
            if progress.update(0.5, now: 1) != nil {
                lock.lock(); emissions += 1; lock.unlock()
            }
        }
        XCTAssertEqual(emissions, 1)
    }
}
