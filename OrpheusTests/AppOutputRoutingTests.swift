import CoreAudio
import Foundation
import Testing
@testable import Orpheus

/// Per-app output device selection in ``AppAudioModel``.
@MainActor
@Suite("App output routing")
struct AppOutputRoutingTests {
    private struct Fixture {
        let model: AppAudioModel
        let taps: MockTapFactory
        let settings: SettingsStore
    }

    private static let music = "com.apple.Music"
    private static let chrome = "com.google.Chrome"
    private static let speakers = "speakers"
    private static let headphones = "headphones"
    private static let hdmi = "hdmi"

    private func makeFixture(saved: (SettingsStore) -> Void = { _ in }) -> Fixture {
        let processes = MockAudioProcessService()
        processes.processes = [
            AudioProcess(id: 1, pid: 10, bundleID: Self.music, isRunningOutput: true),
            AudioProcess(id: 2, pid: 20, bundleID: Self.chrome, isRunningOutput: true),
        ]
        var resolver = MockRunningAppResolver()
        resolver.add(pid: 10, name: "Music", bundleID: Self.music)
        resolver.add(pid: 20, name: "Google Chrome", bundleID: Self.chrome)

        let suite = "OrpheusTests.\(UUID().uuidString)"
        let settings = SettingsStore(defaults: UserDefaults(suiteName: suite)!)  // A fresh suite name always succeeds.
        saved(settings)

        let taps = MockTapFactory()
        let model = AppAudioModel(
            processProvider: processes,
            resolver: resolver,
            tapFactory: taps,
            settings: settings,
            excludedPID: 99,
            permissionCheckDelay: .milliseconds(10)
        )
        model.setAvailableOutputDevices(uids: [Self.speakers, Self.headphones, Self.hdmi])
        model.setOutputDevice(uid: Self.speakers)
        model.refresh()
        return Fixture(model: model, taps: taps, settings: settings)
    }

    private func state(_ fixture: Fixture, _ appID: String) -> AppAudioModel.AppState? {
        fixture.model.apps.first { $0.id == appID }
    }

    // MARK: Pure routing

    @Test func routingFollowsSystemWithoutChoice() {
        #expect(AppAudioModel.routedDeviceUID(preferredUID: nil, systemUID: "a", availableUIDs: ["a", "b"]) == "a")
    }

    @Test func routingUsesConnectedChoice() {
        #expect(AppAudioModel.routedDeviceUID(preferredUID: "b", systemUID: "a", availableUIDs: ["a", "b"]) == "b")
    }

    @Test func routingFallsBackWhenChoiceIsDisconnected() {
        #expect(AppAudioModel.routedDeviceUID(preferredUID: "b", systemUID: "a", availableUIDs: ["a"]) == "a")
    }

    @Test func routingTrustsChoiceBeforeDeviceListIsKnown() {
        #expect(AppAudioModel.routedDeviceUID(preferredUID: "b", systemUID: "a", availableUIDs: nil) == "b")
    }

    // MARK: Model

    @Test func appsFollowSystemOutputByDefault() {
        let fixture = makeFixture()

        #expect(state(fixture, Self.music)?.deviceUID == Self.speakers)
        #expect(state(fixture, Self.music)?.isRerouted == false)
        #expect(fixture.taps.made.isEmpty)
    }

    @Test func choosingDeviceTapsAppAtUnityGain() {
        let fixture = makeFixture()
        fixture.model.setOutputDevice(Self.headphones, for: Self.music)

        #expect(fixture.taps.liveTaps.count == 1)
        #expect(fixture.taps.liveTaps.first?.outputDeviceUID == Self.headphones)
        #expect(fixture.taps.liveTaps.first?.gain == 1)
        #expect(state(fixture, Self.music)?.isRerouted == true)
        #expect(state(fixture, Self.music)?.isProcessed == true)
        #expect(fixture.settings.appOutputDeviceUID(for: Self.music) == Self.headphones)
    }

    @Test func eachAppPlaysOnItsOwnDevice() {
        let fixture = makeFixture()
        fixture.model.setOutputDevice(Self.headphones, for: Self.music)
        fixture.model.setOutputDevice(Self.hdmi, for: Self.chrome)

        let routes = Set(fixture.taps.liveTaps.map(\.outputDeviceUID))
        #expect(routes == [Self.headphones, Self.hdmi])
    }

    @Test func volumeChangeKeepsTheRoute() {
        let fixture = makeFixture()
        fixture.model.setOutputDevice(Self.headphones, for: Self.music)
        fixture.model.setVolume(2, for: Self.music)

        #expect(fixture.taps.made.count == 1)
        #expect(fixture.taps.liveTaps.first?.outputDeviceUID == Self.headphones)
        #expect(fixture.taps.liveTaps.first?.gain == 2)
    }

    @Test func followingSystemAgainReleasesTheTap() {
        let fixture = makeFixture()
        fixture.model.setOutputDevice(Self.headphones, for: Self.music)
        fixture.model.setOutputDevice(nil, for: Self.music)

        #expect(fixture.taps.liveTaps.isEmpty)
        #expect(fixture.settings.appOutputDeviceUID(for: Self.music) == nil)
    }

    @Test func choosingSystemDeviceMeansFollowSystem() {
        let fixture = makeFixture()
        fixture.model.setOutputDevice(Self.speakers, for: Self.music)

        #expect(state(fixture, Self.music)?.preferredDeviceUID == nil)
        #expect(fixture.taps.made.isEmpty)
    }

    @Test func customVolumeKeepsTapOnSystemOutputWhenFollowing() {
        let fixture = makeFixture()
        fixture.model.setVolume(0.5, for: Self.music)
        fixture.model.setOutputDevice(Self.hdmi, for: Self.music)
        fixture.model.setOutputDevice(nil, for: Self.music)

        #expect(fixture.taps.liveTaps.map(\.outputDeviceUID) == [Self.speakers])
    }

    @Test func resetKeepsTheChosenDevice() {
        let fixture = makeFixture()
        fixture.model.setOutputDevice(Self.headphones, for: Self.music)
        fixture.model.setVolume(0.5, for: Self.music)
        fixture.model.reset(Self.music)

        #expect(fixture.taps.liveTaps.map(\.outputDeviceUID) == [Self.headphones])
        #expect(fixture.taps.liveTaps.first?.gain == 1)
    }

    @Test func disconnectedDeviceFallsBackAndReturns() {
        let fixture = makeFixture()
        fixture.model.setOutputDevice(Self.headphones, for: Self.music)
        fixture.model.setVolume(0.5, for: Self.music)

        fixture.model.setAvailableOutputDevices(uids: [Self.speakers, Self.hdmi])
        #expect(state(fixture, Self.music)?.isPreferredDeviceMissing == true)
        #expect(fixture.taps.liveTaps.map(\.outputDeviceUID) == [Self.speakers])
        // The choice is kept while the device is away.
        #expect(fixture.settings.appOutputDeviceUID(for: Self.music) == Self.headphones)

        fixture.model.setAvailableOutputDevices(uids: [Self.speakers, Self.headphones, Self.hdmi])
        #expect(state(fixture, Self.music)?.isPreferredDeviceMissing == false)
        #expect(fixture.taps.liveTaps.map(\.outputDeviceUID) == [Self.headphones])
    }

    @Test func disconnectedDeviceAtUnityReleasesTheTap() {
        let fixture = makeFixture()
        fixture.model.setOutputDevice(Self.headphones, for: Self.music)
        fixture.model.setAvailableOutputDevices(uids: [Self.speakers])

        // Playing on the system output at 100 % needs no processing.
        #expect(fixture.taps.liveTaps.isEmpty)
    }

    @Test func systemSwitchToChosenDeviceStopsRerouting() {
        let fixture = makeFixture()
        fixture.model.setOutputDevice(Self.headphones, for: Self.music)
        fixture.model.setOutputDevice(uid: Self.headphones)

        #expect(state(fixture, Self.music)?.isRerouted == false)
        #expect(fixture.taps.liveTaps.isEmpty)
    }

    @Test func systemSwitchDoesNotMoveReroutedApp() {
        let fixture = makeFixture()
        fixture.model.setOutputDevice(Self.hdmi, for: Self.music)
        fixture.model.setOutputDevice(uid: Self.headphones)

        #expect(fixture.taps.made.count == 1)
        #expect(fixture.taps.liveTaps.map(\.outputDeviceUID) == [Self.hdmi])
    }

    @Test func savedDeviceIsAppliedOnRefresh() {
        let fixture = makeFixture { $0.setAppOutputDeviceUID(Self.hdmi, for: Self.chrome) }

        #expect(fixture.taps.liveTaps.map(\.outputDeviceUID) == [Self.hdmi])
        #expect(fixture.taps.liveTaps.first?.processObjectIDs == [2])
    }

    @Test func routeFailureIsReported() {
        let fixture = makeFixture()
        fixture.taps.error = AudioError(operation: "create the app's audio route", reason: .status(-1))
        fixture.model.setOutputDevice(Self.headphones, for: Self.music)

        #expect(fixture.model.errorMessage?.contains("audio route") == true)
        #expect(state(fixture, Self.music)?.isProcessed == false)
    }
}
