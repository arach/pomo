import AppKit
import XCTest
@testable import PomoWindowing

final class ManagedWindowTests: XCTestCase {
    func testManagedTargetRoundTripsThroughJSON() throws {
        let target = ManagedWindowTarget(
            windowID: 42,
            processIdentifier: 123,
            bundleIdentifier: "com.google.Chrome",
            applicationName: "Google Chrome",
            title: "YouTube",
            frame: CGRect(x: 100, y: 80, width: 520, height: 340)
        )

        let data = try JSONEncoder().encode(target)
        let decoded = try JSONDecoder().decode(ManagedWindowTarget.self, from: data)

        XCTAssertEqual(decoded, target)
    }

    func testAppKitToAccessibilityFrameFlipsAroundDesktopTop() throws {
        let desktopTop = try XCTUnwrap(NSScreen.screens.first?.frame.maxY)
        let appKitFrame = CGRect(x: 120, y: 180, width: 520, height: 340)

        let result = ManagedWindowController.accessibilityFrame(fromAppKit: appKitFrame)

        XCTAssertEqual(result.minX, appKitFrame.minX)
        XCTAssertEqual(result.minY, desktopTop - appKitFrame.maxY)
        XCTAssertEqual(result.size, appKitFrame.size)
    }

    func testParkingOriginLeavesOnlyCoveredCornerHandleAtDesktopEdge() {
        let frame = CGRect(x: 100, y: 220, width: 560, height: 419)
        let screens = [
            CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            CGRect(x: 0, y: 0, width: 1512, height: 982),
            CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        ]

        let result = ManagedWindowController.parkingOrigin(
            for: frame,
            screenFrames: screens
        )

        XCTAssertEqual(result.x, 4072 - 40)
        XCTAssertEqual(result.y, 1440 - 40)
    }

    func testParkedLaunchFramePreservesRequestedSize() {
        let requested = CGRect(x: 320, y: 180, width: 560, height: 419)

        let result = ManagedWindowController.parkedAccessibilityFrame(for: requested)

        XCTAssertEqual(result.size, requested.size)
        let accessibilityScreens = NSScreen.screens.map {
            ManagedWindowController.accessibilityFrame(fromAppKit: $0.frame)
        }
        XCTAssertEqual(result.minX, (accessibilityScreens.map(\.maxX).max() ?? 40) - 40)
        XCTAssertEqual(result.minY, (accessibilityScreens.map(\.maxY).max() ?? 40) - 40)
    }

    func testParkedCoverMatchesTheOnlyVisibleChromeIntersection() throws {
        let cover = ManagedWindowController.parkedCoverAppKitFrame()
        let accessibilityCover = ManagedWindowController.accessibilityFrame(fromAppKit: cover)
        let screens = NSScreen.screens.map {
            ManagedWindowController.accessibilityFrame(fromAppKit: $0.frame)
        }

        XCTAssertEqual(accessibilityCover.width, 40)
        let outermostScreen = try XCTUnwrap(
            screens.max { lhs, rhs in lhs.maxX < rhs.maxX }
        )
        XCTAssertEqual(accessibilityCover.height, 40)
        XCTAssertEqual(accessibilityCover.minX, outermostScreen.maxX - 40)
        XCTAssertEqual(accessibilityCover.minY, outermostScreen.maxY - 40)
    }

    func testLaunchCoverMatchesChromesBottomRightClamp() throws {
        let size = CGSize(width: 560, height: 419)
        let cover = ManagedWindowController.launchCoverAppKitFrame(for: size)
        let accessibilityCover = ManagedWindowController.accessibilityFrame(fromAppKit: cover)
        let outermostScreen = try XCTUnwrap(
            NSScreen.screens
                .map { ManagedWindowController.accessibilityFrame(fromAppKit: $0.frame) }
                .max { lhs, rhs in lhs.maxX < rhs.maxX }
        )

        XCTAssertEqual(accessibilityCover.size, size)
        XCTAssertEqual(accessibilityCover.maxX, outermostScreen.maxX)
        XCTAssertEqual(accessibilityCover.maxY, outermostScreen.maxY)
    }

    func testMaskLayoutCoversOnlyNativeChromeStrip() {
        let browserFrame = CGRect(x: 100, y: 200, width: 560, height: 419)

        let layout = ManagedWindowMaskLayout(browserFrame: browserFrame)

        XCTAssertEqual(layout.topMaskFrame.height, 30)
        XCTAssertEqual(layout.visibleContentFrame.size, CGSize(width: 560, height: 389))
        XCTAssertEqual(layout.bottomMaskFrame.height, 0)
        XCTAssertEqual(layout.bottomMaskFrame.minY, browserFrame.minY)
        XCTAssertEqual(layout.topMaskFrame.maxY, browserFrame.maxY)
    }

    func testCompanionFrameIsPositionedRelativeToHUDOnItsRight() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 950)
        let hud = CGRect(x: 300, y: 400, width: 352, height: 268)

        let result = ManagedWindowController.companionFrame(beside: hud, in: screen)

        XCTAssertEqual(result.minX, hud.maxX + 8)
        XCTAssertEqual(result.maxY, hud.maxY)
        XCTAssertEqual(result.size, CGSize(width: 560, height: 419))
    }

    func testCompanionFrameFallsBackToHUDLeftWithoutLeavingScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 950)
        let hud = CGRect(x: 1100, y: 400, width: 352, height: 268)

        let result = ManagedWindowController.companionFrame(beside: hud, in: screen)

        XCTAssertEqual(result.maxX, hud.minX - 8)
        XCTAssertGreaterThanOrEqual(result.minX, screen.minX)
        XCTAssertEqual(result.maxY, hud.maxY)
    }

    func testYouTubeWatchURLRemainsNormalFirstPartyPage() throws {
        let source = try XCTUnwrap(
            URL(string: "https://www.youtube.com/watch?v=abc123&list=PLfocus&index=2")
        )

        XCTAssertEqual(
            try ManagedWindowController.companionPresentationURL(for: source),
            source
        )
    }

    func testYouTubePlaylistRemainsNormalFirstPartyPage() throws {
        let source = try XCTUnwrap(
            URL(string: "https://www.youtube.com/playlist?list=PLfocus")
        )

        XCTAssertEqual(
            try ManagedWindowController.companionPresentationURL(for: source),
            source
        )
    }

    func testDirectYouTubeEmbedBecomesNormalWatchPage() throws {
        let source = try XCTUnwrap(
            URL(string: "https://www.youtube.com/embed/abc123?list=PLfocus&index=2&start=90&autoplay=1")
        )

        let result = try ManagedWindowController.companionPresentationURL(for: source)

        XCTAssertEqual(
            result.absoluteString,
            "https://www.youtube.com/watch?v=abc123&list=PLfocus&index=2&t=90s"
        )
    }

    func testDirectYouTubePlaylistEmbedBecomesNormalPlaylistPage() throws {
        let source = try XCTUnwrap(
            URL(string: "https://www.youtube.com/embed/videoseries?list=PLfocus&autoplay=1")
        )

        let result = try ManagedWindowController.companionPresentationURL(for: source)

        XCTAssertEqual(
            result.absoluteString,
            "https://www.youtube.com/playlist?list=PLfocus"
        )
    }

    func testChromeProfileCatalogReadsOnlyIndexedDisplayMetadata() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pomo-profile-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let localState: [String: Any] = [
            "profile": [
                "last_used": "Profile 1",
                "info_cache": [
                    "Default": ["name": "Personal", "user_name": "personal@example.com"],
                    "Profile 1": ["name": "Studio", "user_name": "studio@example.com"],
                    "Profile 3": ["name": "Work", "user_name": "work@example.com"],
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: localState)
        try data.write(to: root.appendingPathComponent("Local State"))

        let catalog = ManagedWindowController.chromeProfileCatalog(in: root)

        XCTAssertEqual(catalog.lastUsedDirectory, "Profile 1")
        XCTAssertEqual(catalog.profiles.map(\.directoryName), ["Profile 1", "Default", "Profile 3"])
        XCTAssertEqual(catalog.profiles.first?.displayName, "Studio")
        XCTAssertEqual(catalog.profiles.first?.accountLabel, "studio@example.com")
    }

    func testChromeLaunchArgumentsSelectRequestedProfileExplicitly() throws {
        let url = try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=abc123"))

        let arguments = ManagedWindowController.chromeLaunchArguments(
            presentationURL: url,
            profileDirectory: "Profile 3"
        )

        XCTAssertEqual(arguments.first, "--profile-directory=Profile 3")
        XCTAssertTrue(arguments.contains("--app=https://www.youtube.com/watch?v=abc123"))
        XCTAssertTrue(arguments.contains("--new-window"))
        XCTAssertTrue(arguments.contains("--window-size=560,419"))
    }

    func testChromeLaunchArgumentsCreateWindowAtRequestedCompanionFrame() throws {
        let url = try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=abc123"))

        let arguments = ManagedWindowController.chromeLaunchArguments(
            presentationURL: url,
            profileDirectory: "Profile 1",
            initialAccessibilityFrame: CGRect(x: 370, y: 16, width: 560, height: 419)
        )

        XCTAssertTrue(arguments.contains("--window-position=370,16"))
        XCTAssertTrue(arguments.contains("--window-size=560,419"))
    }

    func testNonYouTubeURLRemainsUnchanged() throws {
        let source = try XCTUnwrap(URL(string: "https://soundcloud.com/example/mix"))

        XCTAssertEqual(
            try ManagedWindowController.companionPresentationURL(for: source),
            source
        )
    }

    func testCompanionURLRejectsLocalFiles() {
        XCTAssertThrowsError(
            try ManagedWindowController.companionPresentationURL(
                for: URL(fileURLWithPath: "/tmp/not-a-browser-page")
            )
        )
    }

    func testNewCompanionSelectionNeverFallsBackToExistingChromeWindow() {
        let existing = ManagedWindowController.ChromeWindowRecord(
            id: 10,
            pid: 100,
            bundleIdentifier: "com.google.Chrome",
            applicationName: "Google Chrome",
            title: "Ordinary Chrome",
            bounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
            layer: 0
        )
        let companion = ManagedWindowController.ChromeWindowRecord(
            id: 11,
            pid: 100,
            bundleIdentifier: "com.google.Chrome",
            applicationName: "Google Chrome",
            title: "YouTube",
            bounds: CGRect(x: 30, y: 40, width: 560, height: 380),
            layer: 0
        )

        let result = ManagedWindowController.newCompanionCandidate(
            previousWindowIDs: [existing.id],
            records: [existing, companion]
        )

        XCTAssertEqual(result, companion)
        XCTAssertNil(
            ManagedWindowController.newCompanionCandidate(
                previousWindowIDs: [existing.id, companion.id],
                records: [existing, companion]
            )
        )
    }

    func testLaunchCandidateDeduplicationAcceptsLiveAndRememberedCopy() {
        let candidate = ManagedWindowController.ChromeWindowRecord(
            id: 42,
            pid: 100,
            bundleIdentifier: "com.google.Chrome",
            applicationName: "Google Chrome",
            title: "YouTube",
            bounds: CGRect(x: 30, y: 40, width: 560, height: 419),
            layer: 0
        )

        let result = ManagedWindowController.deduplicatedChromeWindowRecords([
            candidate,
            candidate,
        ])

        XCTAssertEqual(result, [candidate])
    }

    func testAccessibilityResolutionKeepsVerifiedTitleWhenCGTitleDisappears() {
        XCTAssertEqual(
            ManagedWindowController.accessibilityResolutionTitle(
                currentCGTitle: "   ",
                lastVerifiedTitle: "Premium video - YouTube"
            ),
            "Premium video - YouTube"
        )
        XCTAssertEqual(
            ManagedWindowController.accessibilityResolutionTitle(
                currentCGTitle: "Current Chrome title",
                lastVerifiedTitle: "Previous title"
            ),
            "Current Chrome title"
        )
    }
}
