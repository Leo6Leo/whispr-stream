import XCTest
@testable import WhisprStream

@MainActor
final class MicrophonePriorityTests: XCTestCase {
    private let studio = Microphone(uid: "studio", name: "Studio XLR")
    private let builtIn = Microphone(uid: "built-in", name: "MacBook Pro Microphone")
    private let headset = Microphone(uid: "headset", name: "Headset")

    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "WhisprStreamTests.\(UUID().uuidString)")!
    }

    func testNoRankingFollowsTheSystemDefault() {
        XCTAssertEqual(
            MicrophonePriority.candidates(ranked: [], connected: ["headset", "built-in"]),
            [nil]
        )
    }

    func testDisconnectedMicrophoneFallsThroughToTheNext() {
        XCTAssertEqual(
            MicrophonePriority.candidates(
                ranked: ["studio", "built-in"],
                connected: ["headset", "built-in"]
            ),
            ["built-in", nil]
        )
    }

    func testRankingWinsOverDeviceOrder() {
        XCTAssertEqual(
            MicrophonePriority.candidates(
                ranked: ["studio", "built-in"],
                connected: ["built-in", "studio"]
            ),
            ["studio", "built-in", nil]
        )
    }

    func testNothingRankedConnectedUsesTheSystemDefault() {
        XCTAssertEqual(
            MicrophonePriority.candidates(ranked: ["studio"], connected: ["headset"]),
            [nil]
        )
    }

    func testPriorityDefaultsEmptyAndPersistsInOrder() {
        let defaults = makeDefaults()
        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.microphonePriority, [])

        settings.addMicrophone(builtIn)
        settings.addMicrophone(studio)
        settings.addMicrophone(headset)
        settings.addMicrophone(studio)
        settings.moveMicrophone(uid: studio.uid, by: -1)
        XCTAssertEqual(Settings(defaults: defaults).microphonePriority, [studio, builtIn, headset])

        settings.removeMicrophone(uid: headset.uid)
        XCTAssertEqual(Settings(defaults: defaults).microphonePriority, [studio, builtIn])
    }

    func testMovingPastEitherEndChangesNothing() {
        let settings = Settings(defaults: makeDefaults())
        settings.addMicrophone(studio)
        settings.addMicrophone(builtIn)
        settings.moveMicrophone(uid: studio.uid, by: -1)
        settings.moveMicrophone(uid: builtIn.uid, by: 1)
        XCTAssertEqual(settings.microphonePriority, [studio, builtIn])
    }
}
