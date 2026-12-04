import XCTest
@testable import Glance

final class BrowserProfilesTests: XCTestCase {
    func testOnlyProfileButtonClassesProduceLabels() {
        XCTAssertEqual(BrowserProfiles.label(classes: ["EdgeAvatarToolbarButton"], title: " Work "), "Work")
        XCTAssertEqual(BrowserProfiles.label(classes: ["AvatarToolbarButton"], title: "Personal"), "Personal")
        XCTAssertNil(BrowserProfiles.label(classes: ["ToolbarButton"], title: "Work"))
        XCTAssertNil(BrowserProfiles.label(classes: ["EdgeAvatarToolbarButton"], title: "  "))
        XCTAssertEqual(BrowserProfiles.label(classes: ["EdgeAvatarToolbarButton"], title: " Work Profile "), "Work")
        XCTAssertEqual(BrowserProfiles.label(classes: ["AvatarToolbarButton"], title: "Work Profile"), "Work Profile")
        XCTAssertEqual(BrowserProfiles.label(classes: ["EdgeAvatarToolbarButton"], title: "Profile"), "Profile")
    }

    func testCacheFreshnessPolicy() {
        let positive = BrowserProfiles.CacheEntry(pid: 100, name: "Work", timestamp: 10)
        XCTAssertTrue(BrowserProfiles.isFresh(positive, pid: 100, now: 10_000))
        XCTAssertFalse(BrowserProfiles.isFresh(positive, pid: 200, now: 11))

        let negative = BrowserProfiles.CacheEntry(pid: 100, name: nil, timestamp: 10)
        XCTAssertTrue(BrowserProfiles.isFresh(negative, pid: 100, now: 10 + BrowserProfiles.negativeCacheTTL - 1))
        XCTAssertFalse(BrowserProfiles.isFresh(negative, pid: 100, now: 10 + BrowserProfiles.negativeCacheTTL))
        XCTAssertFalse(BrowserProfiles.isFresh(negative, pid: 200, now: 11))
    }
}
