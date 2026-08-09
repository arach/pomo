import XCTest
@testable import PomoComputerUse

final class SemanticComputerUseTests: XCTestCase {
    func testExactLabelOutranksDecoratedLabel() {
        let exact = SemanticComputerUse.matchScore(value: "Play", needles: ["play"])
        let decorated = SemanticComputerUse.matchScore(value: "Play (k)", needles: ["play"])

        XCTAssertNotNil(exact)
        XCTAssertNotNil(decorated)
        XCTAssertGreaterThan(exact!, decorated!)
    }

    func testYouTubeShortcutDecorationMatches() {
        XCTAssertNotNil(
            SemanticComputerUse.matchScore(value: "Pause (k)", needles: ["pause", "play"])
        )
    }

    func testUnrelatedControlDoesNotMatch() {
        XCTAssertNil(
            SemanticComputerUse.matchScore(value: "Settings", needles: ["pause", "play"])
        )
    }

    func testPlaybackReadinessUsesExpectedPlayerSurfaceAndRejectsAds() {
        let ready = BrowserPlaybackReadiness(
            pageMatchesExpectedURL: true,
            playerFound: true,
            isPlaying: false,
            canStartPlayback: false,
            isAdvertisementPlaying: false
        )
        let advertisement = BrowserPlaybackReadiness(
            pageMatchesExpectedURL: true,
            playerFound: true,
            isPlaying: true,
            canStartPlayback: false,
            isAdvertisementPlaying: true
        )

        XCTAssertTrue(ready.readyToReveal)
        XCTAssertTrue(ready.likelyPlaying)
        XCTAssertFalse(advertisement.readyToReveal)
    }

    func testExpectedYouTubeVideoMatchesDespiteQueryNoise() throws {
        let expected = try XCTUnwrap(
            URL(string: "https://www.youtube.com/watch?v=abc123&list=focus")
        )

        XCTAssertTrue(
            SemanticComputerUse.pageURL(
                "youtube.com/watch?v=abc123&t=42s",
                matches: expected
            )
        )
        XCTAssertFalse(
            SemanticComputerUse.pageURL(
                "https://youtube.com/watch?v=different",
                matches: expected
            )
        )
    }
}
