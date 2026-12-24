import CoreAudio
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

    private typealias Row = MicrophonePriority.Row

    func testEveryConnectedMicrophoneIsListedBelowTheSystemDefaultUntilRanked() {
        XCTAssertEqual(
            MicrophonePriority.rows(ranked: [], connected: ["headset", "built-in"]),
            [.systemDefault, .microphone("headset"), .microphone("built-in")]
        )
        XCTAssertEqual(
            MicrophonePriority.rows(ranked: ["studio", "built-in"], connected: ["headset", "built-in"]),
            [.microphone("studio"), .microphone("built-in"), .systemDefault, .microphone("headset")]
        )
    }

    func testDraggingAboveTheSystemDefaultRanksAMicrophone() {
        let rows: [Row] = [.microphone("studio"), .systemDefault, .microphone("headset"), .microphone("built-in")]
        XCTAssertEqual(
            MicrophonePriority.ranking(afterMoving: .microphone("built-in"), onto: .systemDefault, in: rows),
            ["studio", "built-in"]
        )
        XCTAssertEqual(
            MicrophonePriority.ranking(afterMoving: .microphone("built-in"), onto: .microphone("studio"), in: rows),
            ["built-in", "studio"]
        )
    }

    func testDraggingBelowTheSystemDefaultUnranksAMicrophone() {
        let rows: [Row] = [.microphone("studio"), .microphone("built-in"), .systemDefault, .microphone("headset")]
        XCTAssertEqual(
            MicrophonePriority.ranking(afterMoving: .microphone("studio"), onto: .systemDefault, in: rows),
            ["built-in"]
        )
        XCTAssertEqual(
            MicrophonePriority.ranking(afterMoving: .microphone("built-in"), onto: .microphone("headset"), in: rows),
            ["studio"]
        )
    }

    func testDraggingTheSystemDefaultMovesTheLine() {
        let rows: [Row] = [.microphone("studio"), .systemDefault, .microphone("headset"), .microphone("built-in")]
        XCTAssertEqual(
            MicrophonePriority.ranking(afterMoving: .systemDefault, onto: .microphone("headset"), in: rows),
            ["studio", "headset"]
        )
        XCTAssertEqual(
            MicrophonePriority.ranking(afterMoving: .systemDefault, onto: .microphone("studio"), in: rows),
            []
        )
    }

    func testDraggingBelowTheSystemDefaultOnlyChangesNothing() {
        let rows: [Row] = [.microphone("studio"), .systemDefault, .microphone("headset"), .microphone("built-in")]
        XCTAssertEqual(
            MicrophonePriority.ranking(afterMoving: .microphone("built-in"), onto: .microphone("headset"), in: rows),
            ["studio"]
        )
        XCTAssertEqual(
            MicrophonePriority.ranking(afterMoving: .microphone("gone"), onto: .systemDefault, in: rows),
            ["studio"]
        )
    }

    func testSettingTheRankingPersistsItWithoutDuplicates() {
        let defaults = makeDefaults()
        let settings = Settings(defaults: defaults)
        settings.setMicrophonePriority([headset, studio, headset])
        XCTAssertEqual(Settings(defaults: defaults).microphonePriority, [headset, studio])
        settings.setMicrophonePriority([])
        XCTAssertEqual(Settings(defaults: defaults).microphonePriority, [])
    }

    func testSystemDefaultIsNextOnlyWhenNoRankedMicrophoneIsConnected() {
        let ranked = ["studio", "built-in"]
        XCTAssertTrue(MicrophonePriority.fallbackIsNext(
            ranked: ranked, connected: ["headset"], source: .microphone))
        XCTAssertTrue(MicrophonePriority.fallbackIsNext(
            ranked: [], connected: ["headset"], source: .microphone))
        XCTAssertFalse(MicrophonePriority.fallbackIsNext(
            ranked: ranked, connected: ["built-in"], source: .microphone))
        XCTAssertFalse(MicrophonePriority.fallbackIsNext(
            ranked: ranked, connected: ["headset"], source: .systemAudio))
    }

    func testSymbolFollowsTheKindOfDevice() {
        XCTAssertEqual(MicrophonePriority.symbol(name: "Leo’s AirPods Pro 3", transport: nil), "airpodspro")
        XCTAssertEqual(
            MicrophonePriority.symbol(name: "MacBook Pro Microphone", transport: kAudioDeviceTransportTypeBuiltIn),
            "laptopcomputer"
        )
        XCTAssertEqual(
            MicrophonePriority.symbol(name: "HD Pro Webcam C920", transport: kAudioDeviceTransportTypeUSB),
            "web.camera"
        )
        XCTAssertEqual(
            MicrophonePriority.symbol(name: "Headset", transport: kAudioDeviceTransportTypeBluetooth),
            "headphones"
        )
        XCTAssertEqual(MicrophonePriority.symbol(name: "Studio XLR", transport: nil), "mic")
    }

    private func statuses(connected: [String], source: AudioSource) -> [MicrophonePriority.Status] {
        let ranked = ["studio", "built-in", "headset"]
        return ranked.map {
            MicrophonePriority.status(of: $0, ranked: ranked, connected: connected, source: source)
        }
    }

    func testOnlyTheHighestConnectedMicrophoneIsNext() {
        XCTAssertEqual(
            statuses(connected: ["headset", "built-in"], source: .microphone),
            [.disconnected, .next, .connected]
        )
    }

    func testFirstRankedMicrophoneIsNextWhenConnected() {
        XCTAssertEqual(
            statuses(connected: ["built-in", "studio"], source: .microphone),
            [.next, .connected, .disconnected]
        )
    }

    func testNoMicrophoneIsNextWhileListeningToSystemAudio() {
        XCTAssertEqual(
            statuses(connected: ["headset", "built-in"], source: .systemAudio),
            [.disconnected, .connected, .connected]
        )
    }

    func testRenamedMicrophoneKeepsItsRankAndPersistsTheNewName() {
        let defaults = makeDefaults()
        let settings = Settings(defaults: defaults)
        settings.addMicrophone(studio)
        settings.addMicrophone(builtIn)

        let renamed = Microphone(uid: studio.uid, name: "Desk Mic")
        settings.updateMicrophoneNames(from: [headset, renamed])
        XCTAssertEqual(settings.microphonePriority, [renamed, builtIn])
        XCTAssertEqual(Settings(defaults: defaults).microphonePriority, [renamed, builtIn])
    }

    func testUnreadableNameDoesNotReplaceTheStoredOne() {
        let settings = Settings(defaults: makeDefaults())
        settings.addMicrophone(studio)
        settings.updateMicrophoneNames(from: [Microphone(uid: studio.uid, name: studio.uid)])
        XCTAssertEqual(settings.microphonePriority, [studio])
    }

    func testMalformedStoredPriorityLoadsEmpty() {
        let defaults = makeDefaults()
        let key = "microphonePriority.v1"
        Settings(defaults: defaults).addMicrophone(studio)
        // Proves the key is the one Settings reads, so the corruption lands.
        XCTAssertNotNil(defaults.data(forKey: key))

        defaults.set(Data("not json".utf8), forKey: key)
        XCTAssertEqual(Settings(defaults: defaults).microphonePriority, [])
    }
}
