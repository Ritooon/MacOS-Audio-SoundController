import AppKit
import SwiftUI

/// One application in the Apps card: icon, name, output device, volume bar with boost,
/// and value chip.
///
/// Clicking the icon mutes the app; clicking the value chip resets it to 100 %; clicking the
/// device opens the list of output devices.
struct AppRowView: View {
    let state: AppAudioModel.AppState
    /// The connected output devices.
    let devices: [AudioDevice]
    /// The system output device.
    let systemDevice: AudioDevice?
    let onVolumeChange: (Float) -> Void
    let onToggleMute: () -> Void
    let onReset: () -> Void
    /// Chooses the app's output device; `nil` follows the system output.
    let onSelectDevice: (String?) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsDevices = false

    /// The device the app plays on.
    private var device: AudioDevice? {
        devices.first { $0.uid == state.deviceUID }
    }

    private static let iconSize: CGFloat = 32

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                iconButton
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.app.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(state.isMuted ? theme.textDisabled : theme.textPrimary)
                        .strikethrough(state.isMuted, color: theme.textDisabled)
                        .lineLimit(1)
                    subtitle
                }
                Spacer(minLength: 6)
                valueChip
            }
            VolumeBar(
                value: state.volume,
                maximum: GainProcessor.maxBoost,
                isDimmed: state.isMuted,
                label: "\(state.app.name) volume",
                onChange: onVolumeChange
            )
            if showsDevices {
                deviceList
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .contextMenu {
            Button(state.isMuted ? "Unmute" : "Mute", action: onToggleMute)
            Button("Reset to 100 %", action: onReset)
                .disabled(!state.hasCustomVolume)
            Button("Follow system output") { onSelectDevice(nil) }
                .disabled(state.preferredDeviceUID == nil)
        }
    }

    private var iconButton: some View {
        Button(action: onToggleMute) {
            AppIcon(pid: state.app.pid)
                .frame(width: Self.iconSize, height: Self.iconSize)
                .opacity(state.isMuted ? 0.4 : 1)
                .overlay(alignment: .bottomTrailing) {
                    if state.isMuted {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(theme.surface)
                            .padding(3)
                            .background(Circle().fill(theme.accentAction))
                            .offset(x: 4, y: 4)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state.isMuted ? "Unmute \(state.app.name)" : "Mute \(state.app.name)")
        .help(state.isMuted ? "Unmute" : "Mute")
    }

    /// Playing dot and output device; a button that opens the device list.
    private var subtitle: some View {
        Button {
            withAnimation(Theme.motion(reduceMotion: reduceMotion)) { showsDevices.toggle() }
        } label: {
            HStack(spacing: 4) {
                if state.app.isPlaying {
                    Circle()
                        .fill(theme.accentSuccess)
                        .frame(width: 6, height: 6)
                }
                Image(systemName: device?.transport.symbolName(for: .output) ?? "speaker.slash.fill")
                    .font(.system(size: 9))
                Text(deviceText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(showsDevices ? 180 : 0))
            }
            .font(.system(size: 11, weight: state.isRerouted ? .semibold : .regular))
            .foregroundStyle(deviceColor)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(devices.isEmpty)
        .accessibilityLabel("\(state.app.name) output device")
        .accessibilityValue(accessibilityDeviceValue)
        .accessibilityHint(showsDevices ? "Hides the device list" : "Shows the output devices")
        .help(deviceHelp)
    }

    private var deviceText: String {
        guard let device else { return "No output device" }
        if state.isPreferredDeviceMissing {
            return "Disconnected · \(device.name)"
        }
        return device.name
    }

    private var deviceColor: Color {
        if state.isPreferredDeviceMissing { return theme.accentAction }
        return state.isRerouted ? theme.accentInfo : theme.textSecondary
    }

    private var accessibilityDeviceValue: String {
        let name = device?.name ?? "no device"
        let playing = state.app.isPlaying ? "playing" : "silent"
        if state.isPreferredDeviceMissing {
            return "Chosen device disconnected, \(playing) on \(name)"
        }
        return state.isRerouted ? "\(name), \(playing)" : "System output, \(name), \(playing)"
    }

    private var deviceHelp: String {
        if state.isPreferredDeviceMissing {
            return "The chosen device is disconnected: the app plays on the system output until it returns"
        }
        return "Choose where this app plays"
    }

    /// "System output" then every output device.
    private var deviceList: some View {
        VStack(spacing: 4) {
            DeviceOptionRow(
                symbolName: "arrow.triangle.2.circlepath",
                name: "System output" + (systemDevice.map { " · \($0.name)" } ?? ""),
                detail: "Follows the system output device",
                isSelected: state.preferredDeviceUID == nil
            ) {
                select(nil)
            }
            ForEach(devices) { device in
                DeviceOptionRow(
                    symbolName: device.transport.symbolName(for: .output),
                    name: device.name,
                    detail: device.transport.displayName,
                    isSelected: device.uid == state.preferredDeviceUID
                ) {
                    select(device.uid)
                }
            }
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: theme.shape.control, style: .continuous)
                .fill(theme.surfaceMuted)
        )
    }

    private func select(_ uid: String?) {
        onSelectDevice(uid)
        withAnimation(Theme.motion(reduceMotion: reduceMotion)) { showsDevices = false }
    }

    private var valueChip: some View {
        let percent = VolumeBarMath.percent(state.volume)
        let chip: ValueChip = if state.isMuted {
            ValueChip(text: "MUTED", foreground: theme.accentAction, background: theme.surfaceMuted)
        } else if state.isBoosted {
            ValueChip(text: "+\(percent) %", foreground: theme.boostChipText, background: theme.boostChipBackground)
        } else {
            ValueChip(
                text: "\(percent) %",
                foreground: state.hasCustomVolume ? theme.accentPrimary : theme.textSecondary,
                background: theme.surfaceMuted
            )
        }
        return Button(action: onReset) { chip }
            .buttonStyle(.plain)
            .disabled(!state.hasCustomVolume)
            .accessibilityLabel("Reset \(state.app.name) to 100 %")
            .accessibilityValue(state.isMuted ? "Muted" : "\(percent) %")
            .help(state.hasCustomVolume ? "Reset to 100 %" : "Volume untouched")
    }
}

/// The app's own icon in a rounded tile.
private struct AppIcon: View {
    let pid: pid_t

    @Environment(\.theme) private var theme

    var body: some View {
        Group {
            if let icon = NSRunningApplication(processIdentifier: pid)?.icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .padding(3)
            } else {
                Image(systemName: "app.dashed")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: theme.shape.iconButton, style: .continuous)
                .fill(theme.surfaceMuted)
        )
        .accessibilityHidden(true)
    }
}

/// Small capsules showing a count, green when active (for example apps playing).
struct SegmentIndicator: View {
    let active: Int
    let total: Int

    @Environment(\.theme) private var theme

    private static let maxSegments = 8

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0 ..< min(total, Self.maxSegments), id: \.self) { index in
                RoundedRectangle(cornerRadius: theme.shape.bar, style: .continuous)
                    .fill(index < active ? theme.accentSuccess : theme.surfaceMuted)
                    .frame(width: 10, height: 5)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("\(active) of \(total) apps playing")
    }
}
