import CoreAudio
import Foundation
import Observation
import os

/// The observable per-app audio state: running apps, their volume, boost, mute and output device.
///
/// An app is tapped only while it needs processing (volume other than 100 %, muted, or
/// routed to a device other than the system output). Otherwise its audio is left untouched,
/// so audio-capture consent is requested only when the user first changes one of these.
@MainActor
@Observable
final class AppAudioModel {
    /// What the panel shows for one app.
    struct AppState: Identifiable, Equatable {
        let app: AudioApp
        /// The volume, where 1 means 100 % and up to ``GainProcessor/maxBoost``.
        var volume: Float
        var isMuted: Bool
        /// The output device chosen for the app, or `nil` to follow the system output.
        var preferredDeviceUID: String?
        /// The device the app actually plays on, or `nil` when there is no output device.
        var deviceUID: String?
        /// Whether a Process Tap is currently processing this app.
        var isProcessed: Bool

        var id: String { app.id }
        /// Whether the volume or mute differs from the defaults.
        var hasCustomVolume: Bool { isMuted || volume != 1 }
        /// Whether the chosen device is not connected, so the app falls back to the system output.
        var isPreferredDeviceMissing: Bool { preferredDeviceUID != nil && deviceUID != preferredDeviceUID }
        /// Whether the app plays on a device other than the system output.
        var isRerouted: Bool { deviceUID != nil && !isOnSystemOutput }
        /// Whether the app needs a Process Tap.
        var needsProcessing: Bool { hasCustomVolume || isRerouted }
        /// Whether ``deviceUID`` is the system output device. Set by the model.
        var isOnSystemOutput = true
        /// Whether the app is boosted above 100 %.
        var isBoosted: Bool { !isMuted && volume > 1 }
        /// The linear gain applied to the app.
        var gain: Float { isMuted ? 0 : GainProcessor.gain(forVolume: volume) }
    }

    /// Apps that play audio or have custom settings, then the others.
    private(set) var apps: [AppState] = []
    /// The last error, shown inline in the panel.
    private(set) var errorMessage: String?
    /// Set when a processed app plays but no audio reaches the tap, which means audio-capture
    /// permission was refused.
    private(set) var needsCapturePermission = false

    @ObservationIgnored private let processProvider: AudioProcessProviding
    @ObservationIgnored private let resolver: RunningAppResolving
    @ObservationIgnored private let tapFactory: ProcessTapMaking
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let excludedPID: pid_t
    @ObservationIgnored private let permissionCheckDelay: Duration
    @ObservationIgnored private var taps: [String: ProcessTapControlling] = [:]
    @ObservationIgnored private var outputDeviceUID: String?
    /// UIDs of the connected output devices; `nil` until the first device list arrives.
    @ObservationIgnored private var availableOutputUIDs: Set<String>?
    @ObservationIgnored private var refreshScheduled = false
    @ObservationIgnored private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Orpheus",
        category: "AppAudioModel"
    )

    /// Creates a model.
    /// - Parameters:
    ///   - processProvider: The source of audio processes.
    ///   - resolver: Maps processes to apps.
    ///   - tapFactory: Creates per-app pipelines.
    ///   - settings: Where per-app settings are saved.
    ///   - excludedPID: A process never shown or tapped (Orpheus itself).
    ///   - permissionCheckDelay: How long a processed app may play silence before the
    ///     panel suggests checking the audio-capture permission.
    init(
        processProvider: AudioProcessProviding,
        resolver: RunningAppResolving,
        tapFactory: ProcessTapMaking,
        settings: SettingsStore,
        excludedPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        permissionCheckDelay: Duration = .seconds(4)
    ) {
        self.processProvider = processProvider
        self.resolver = resolver
        self.tapFactory = tapFactory
        self.settings = settings
        self.excludedPID = excludedPID
        self.permissionCheckDelay = permissionCheckDelay
    }

    /// Apps currently playing audio, or with custom settings.
    var activeApps: [AppState] {
        apps.filter { $0.app.isPlaying || $0.needsProcessing }
    }

    /// The other running audio apps.
    var otherApps: [AppState] {
        apps.filter { !$0.app.isPlaying && !$0.needsProcessing }
    }

    /// Whether any app is boosted above 100 %.
    var hasBoostedApp: Bool {
        apps.contains { $0.isBoosted }
    }

    /// Reads the app list and starts following changes.
    func start() {
        processProvider.startObserving { [weak self] in
            Task { @MainActor in self?.scheduleRefresh() }
        }
        refresh()
    }

    /// Stops following changes and releases every tap, giving apps their normal audio back.
    func stop() {
        processProvider.stopObserving()
        taps.values.forEach { $0.invalidate() }
        taps = [:]
    }

    /// Re-reads the app list and updates the taps.
    func refresh() {
        let processes: [AudioProcess]
        do {
            processes = try processProvider.audioProcesses()
        } catch {
            report(error)
            processes = []
        }
        let groups = AppGrouping.apps(from: processes, resolver: resolver, excludedPID: excludedPID)
        apps = groups.map { app in
            AppState(
                app: app,
                volume: settings.appVolume(for: app.id) ?? 1,
                isMuted: settings.isAppMuted(app.id),
                preferredDeviceUID: settings.appOutputDeviceUID(for: app.id),
                isProcessed: false
            )
        }
        reconcileTaps()
    }

    /// Sets the system output device, which apps without a chosen device play on.
    /// - Parameter uid: The device UID, or `nil` when there is no output device.
    func setOutputDevice(uid: String?) {
        guard uid != outputDeviceUID else { return }
        outputDeviceUID = uid
        reconcileTaps()
    }

    /// Sets the output devices that are connected. An app whose chosen device disconnects
    /// falls back to the system output, and returns to its device when it reconnects.
    /// - Parameter uids: The UIDs of the connected output devices.
    func setAvailableOutputDevices(uids: Set<String>) {
        guard uids != availableOutputUIDs else { return }
        availableOutputUIDs = uids
        reconcileTaps()
    }

    /// Chooses the output device of an app.
    /// - Parameters:
    ///   - uid: The device UID, or `nil` to follow the system output.
    ///   - appID: The app.
    func setOutputDevice(_ uid: String?, for appID: String) {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else { return }
        // Choosing the current system output means "follow the system output".
        apps[index].preferredDeviceUID = uid == outputDeviceUID ? nil : uid
        save(apps[index])
        reconcileTaps()
    }

    /// Changes an app's volume.
    /// - Parameters:
    ///   - volume: The new volume; clamped to `0...GainProcessor.maxBoost`.
    ///   - appID: The app.
    func setVolume(_ volume: Float, for appID: String) {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else { return }
        apps[index].volume = min(max(volume, 0), GainProcessor.maxBoost)
        save(apps[index])
        reconcileTaps()
    }

    /// Mutes or unmutes an app.
    /// - Parameter appID: The app.
    func toggleMute(for appID: String) {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else { return }
        apps[index].isMuted.toggle()
        save(apps[index])
        reconcileTaps()
    }

    /// Returns an app to 100 % and unmuted. Its output device is kept.
    /// - Parameter appID: The app.
    func reset(_ appID: String) {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else { return }
        apps[index].volume = 1
        apps[index].isMuted = false
        save(apps[index])
        reconcileTaps()
    }

    /// Hides the current error message.
    func dismissError() {
        errorMessage = nil
    }

    // MARK: Private

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            refreshScheduled = false
            refresh()
        }
    }

    private func save(_ state: AppState) {
        // Apps without a bundle identifier are keyed by PID, which is not stable.
        guard !state.id.hasPrefix("pid:") else { return }
        settings.setAppVolume(state.volume, for: state.id)
        settings.setAppMuted(state.isMuted, for: state.id)
        settings.setAppOutputDeviceUID(state.preferredDeviceUID, for: state.id)
    }

    /// The device an app plays on: its chosen device when connected, otherwise the system output.
    /// - Parameters:
    ///   - preferredUID: The device chosen for the app, if any.
    ///   - systemUID: The system output device, if any.
    ///   - availableUIDs: The connected output devices, or `nil` when not known yet.
    /// - Returns: The UID of the device to play on, or `nil` when there is none.
    nonisolated static func routedDeviceUID(
        preferredUID: String?,
        systemUID: String?,
        availableUIDs: Set<String>?
    ) -> String? {
        guard let preferredUID else { return systemUID }
        guard let availableUIDs else { return preferredUID }
        return availableUIDs.contains(preferredUID) ? preferredUID : systemUID
    }

    private func updateRoutes() {
        for index in apps.indices {
            let uid = Self.routedDeviceUID(
                preferredUID: apps[index].preferredDeviceUID,
                systemUID: outputDeviceUID,
                availableUIDs: availableOutputUIDs
            )
            apps[index].deviceUID = uid
            apps[index].isOnSystemOutput = uid == outputDeviceUID
        }
    }

    /// Creates, updates or releases taps so they match the app states.
    private func reconcileTaps() {
        updateRoutes()
        let wanted = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })

        for (appID, tap) in taps where wanted[appID]?.needsProcessing != true {
            tap.invalidate()
            taps[appID] = nil
        }

        for index in apps.indices {
            let state = apps[index]
            guard state.needsProcessing, let deviceUID = state.deviceUID else {
                if let tap = taps.removeValue(forKey: state.id) { tap.invalidate() }
                apps[index].isProcessed = false
                continue
            }

            if let tap = taps[state.id],
               tap.processObjectIDs == state.app.processObjectIDs,
               tap.outputDeviceUID == deviceUID {
                tap.setGain(state.gain)
                apps[index].isProcessed = true
                continue
            }

            taps.removeValue(forKey: state.id)?.invalidate()
            do {
                let tap = try tapFactory.makeTap(
                    processObjectIDs: state.app.processObjectIDs,
                    outputDeviceUID: deviceUID,
                    gain: state.gain
                )
                taps[state.id] = tap
                apps[index].isProcessed = true
                errorMessage = nil
                schedulePermissionCheck(for: state.id)
            } catch {
                apps[index].isProcessed = false
                report(error)
            }
        }
    }

    /// A tap on a playing app that never receives audio means capture permission was refused.
    private func schedulePermissionCheck(for appID: String) {
        let delay = permissionCheckDelay
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self,
                  let tap = taps[appID],
                  let state = apps.first(where: { $0.id == appID }),
                  state.app.isPlaying
            else {
                return
            }
            needsCapturePermission = !tap.hasReceivedAudio
        }
    }

    private func report(_ error: Error) {
        logger.error("\(error.localizedDescription, privacy: .public)")
        errorMessage = error.localizedDescription
    }
}
