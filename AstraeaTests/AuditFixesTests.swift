import XCTest
import CoreAudio
@testable import Astraea

/// The per-app volume audit of 2026-12-09: a second Astraea listed as an
/// app, routed apps' short sounds playing on the default output, and a
/// transient probe failure turning taps off for the session.

private let speakers = TapHALDevice(uid: "spk", name: "Speakers", sampleRate: 48000,
                                    isStereoOut: true, isAirPlay: false, hasInputStreams: false)
private let dac = TapHALDevice(uid: "usb", name: "DAC", sampleRate: 48000,
                               isStereoOut: true, isAirPlay: false, hasInputStreams: false)

final class AuditSelfExclusionTests: XCTestCase {

    private let team = CodeIdentity(teamID: "4KUMGQ48T9", isPlatform: false)

    private func astraea(pid: pid_t) -> ProcessFacts {
        ProcessFacts(
            pid: pid, bundleID: "com.techie.Astraea",
            executablePath: "/Users/me/DerivedData/Build/Products/Debug/Astraea.app/Contents/MacOS/Astraea",
            identity: team, containerBundleID: "com.techie.Astraea",
            ownApp: RunningAppFacts(pid: pid, bundleID: "com.techie.Astraea", name: "Astraea",
                                    identity: team, isRegular: false),
            parentApp: nil, containingApp: nil)
    }

    func testASecondCopyOfAstraeaIsHiddenLikeThisOne() {
        let other = AudioOwnerResolver.resolve(astraea(pid: 2), selfPID: 1,
                                               selfBundleID: "com.techie.Astraea")
        XCTAssertEqual(other, .hidden(.selfProcess, name: "Astraea"),
                       "another instance's re-render must never become a row to adjust")
    }

    func testOtherAppsAreUnaffectedBySelfExclusion() {
        let spotify = ProcessFacts(
            pid: 3, bundleID: "com.spotify.client",
            executablePath: "/Applications/Spotify.app/Contents/MacOS/Spotify",
            identity: CodeIdentity(teamID: "2FNC3A47ZF", isPlatform: false),
            containerBundleID: "com.spotify.client",
            ownApp: RunningAppFacts(pid: 3, bundleID: "com.spotify.client", name: "Spotify",
                                    identity: CodeIdentity(teamID: "2FNC3A47ZF", isPlatform: false),
                                    isRegular: true),
            parentApp: nil, containingApp: nil)
        guard case .shown(let owner) = AudioOwnerResolver.resolve(
            spotify, selfPID: 1, selfBundleID: "com.techie.Astraea") else {
            return XCTFail("Spotify must still be shown")
        }
        XCTAssertEqual(owner.key, "com.spotify.client")
    }
}

final class AuditRoutingPlanTests: XCTestCase {

    private func plan(_ desires: [TapDesire], legs: [TapLegFacts] = [])
        -> (ops: [TapPlanOp], states: [String: TapRowState]) {
        TapReconciler.plan(desires: desires, legs: legs, tapsEnabled: true,
                           permissionDenied: false, legsOnDevice: { _ in 0 },
                           device: { uid in [speakers, dac].first { $0.uid == uid } })
    }

    private func desire(devices: [String], output: String?, position: Int = 100) -> TapDesire {
        TapDesire(key: "a", position: position, isPlaying: true, pids: [1],
                  deviceUIDs: devices, outputUID: output)
    }

    func testARoutedAppOnTwoDevicesIsRoutedToItsChoice() {
        let result = plan([desire(devices: ["spk", "usb"], output: "usb")])
        XCTAssertEqual(result.ops, [.engage(key: "a", deviceUID: "usb", pids: [1], gain: 1)],
                       "two process objects on two devices must not leave a routed app unrouted")
        XCTAssertEqual(result.states["a"], .engaged)
    }

    func testARoutedAppReportingNoDeviceIsStillRouted() {
        XCTAssertEqual(plan([desire(devices: [], output: "usb")]).ops,
                       [.engage(key: "a", deviceUID: "usb", pids: [1], gain: 1)])
    }

    func testALiveRoutedLegOnTwoDevicesIsKeptNotGraced() {
        let leg = TapLegFacts(key: "a", deviceUID: "usb", pids: [1], gain: 1)
        let result = plan([desire(devices: ["spk", "usb"], output: "usb")], legs: [leg])
        XCTAssertEqual(result.ops, [], "no grace, so it is not dropped mid-play")
        XCTAssertEqual(result.states["a"], .engaged)
    }

    func testAnUnroutedAppOnTwoDevicesKeepsTheOldRule() {
        XCTAssertEqual(plan([desire(devices: ["spk", "usb"], output: nil, position: 40)]).states["a"],
                       .inert(reason: "on several outputs"))
    }
}

@MainActor
final class AuditEngineTests: XCTestCase {

    private var hal: FakeTapHAL!
    private var engine: TapEngine!
    private var pending: [(delay: TimeInterval, block: () -> Void)] = []
    private var states: [String: TapRowState] = [:]

    override func setUp() {
        super.setUp()
        hal = FakeTapHAL()
        pending = []
        states = [:]
        engine = TapEngine(hal: hal, queue: nil,
                           schedule: { [weak self] delay, block in
                               self?.pending.append((delay, block))
                               return {}
                           },
                           notify: { block in block() })
        engine.onStatesChange = { [weak self] in self?.states = $0 }
        engine.setTapsEnabled(true, probing: false)
        engine.refreshOutputDevices()
        hal.calls = []
    }

    private func desire(playing: Bool, output: String?, position: Int = 50) -> TapDesire {
        TapDesire(key: "a", position: position, isPlaying: playing, pids: [42],
                  deviceUIDs: ["spk"], outputUID: output)
    }

    func testARoutedAppKeepsItsPathForAMinuteAfterItGoesQuiet() {
        engine.apply(desires: [desire(playing: true, output: "usb")])
        pending = []
        engine.apply(desires: [desire(playing: false, output: "usb")])
        XCTAssertEqual(pending.map(\.delay), [60],
                       "the next short sound must find the route already up")
    }

    func testARoutedAppResumingOnTwoDevicesIsNotDroppedByItsOldGrace() {
        engine.apply(desires: [desire(playing: true, output: "usb")])
        engine.apply(desires: [desire(playing: false, output: "usb")])
        var resumed = desire(playing: true, output: "usb")
        resumed.deviceUIDs = ["spk", "usb"]
        engine.apply(desires: [resumed])
        hal.calls = []
        while !pending.isEmpty { pending.removeFirst().block() }
        XCTAssertFalse(hal.calls.contains { if case .destroyAggregate = $0 { return true }; return false },
                       "a routed app playing again keeps its path, whatever its own devices")
        XCTAssertEqual(states["a"], .engaged)
    }

    func testAnUnroutedAppKeepsTheShortGrace() {
        engine.apply(desires: [desire(playing: true, output: nil)])
        pending = []
        engine.apply(desires: [desire(playing: false, output: nil)])
        XCTAssertEqual(pending.map(\.delay), [3])
    }

    func testAProbeThatCannotBuildItsTapIsNotADenial() {
        hal.startStatus = -50
        hal.probeTapFails = true
        engine.apply(desires: [desire(playing: true, output: nil)])
        XCTAssertTrue(hal.calls.contains(.makeProbeTap))
        XCTAssertNotEqual(states["a"], .inert(reason: "permission needed"),
                          "one bad moment in the HAL must not turn taps off for the session")
    }
}
