import XCTest
@testable import InferoidNotesKit

final class UpdatesTests: XCTestCase {
    func testReleaseVersionsCompareNumerically() {
        XCTAssertTrue(AppUpdater.isNewer("0.7.2", than: "0.7.1"))
        XCTAssertTrue(AppUpdater.isNewer("0.7.10", than: "0.7.9"))
        XCTAssertTrue(AppUpdater.isNewer("1.0", than: "0.9.9"))
        XCTAssertFalse(AppUpdater.isNewer("0.7.1", than: "0.7.1"))
        XCTAssertFalse(AppUpdater.isNewer("0.7.0", than: "0.7.1"))
        XCTAssertFalse(AppUpdater.isNewer("0.7", than: "0.7.0"))
    }

    func testModelUpdatesOnlyMoveForward() {
        let first = ModelUpdater.firstRevision, mirror = "4eb6b2d5955ac598cd35c3a488f73ee0978e098d"
        XCTAssertTrue(ModelUpdater.isUpdate(installed: first, published: mirror, replaces: [first]))
        XCTAssertTrue(ModelUpdater.isUpdate(installed: first, published: mirror, replaces: []))   // first pack: always
        XCTAssertFalse(ModelUpdater.isUpdate(installed: mirror, published: mirror, replaces: [first]))
        // a development install already on a newer pack than the published manifest is not "updated" backwards
        XCTAssertFalse(ModelUpdater.isUpdate(installed: mirror, published: first, replaces: []))
        XCTAssertFalse(ModelUpdater.isUpdate(installed: "unknown", published: mirror, replaces: [first]))
    }
}
