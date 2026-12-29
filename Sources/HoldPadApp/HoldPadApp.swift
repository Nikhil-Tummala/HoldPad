import AppKit
import HoldPadCore
import HoldPadRuntime
import ServiceManagement
import SwiftUI

@MainActor private final class HoldPadLifecycle: NSObject, NSApplicationDelegate {
    let model = HoldPadModel(restoreOnStop: CommandLine.arguments.contains("--attended-beta-test"))

    func applicationDidFinishLaunching(_ notification: Notification) {
        print("HoldPad menu bar app launched. Controls are off.")
    }

    func applicationDidBecomeActive(_ notification: Notification) { model.refreshSystemStatus() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.phase != .off else { return .terminateNow }
        model.disable { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

struct HoldPadApp: App {
    @NSApplicationDelegateAdaptor(HoldPadLifecycle.self) private var lifecycle

    var body: some Scene {
        MenuBarExtra {
            HoldPadMenu(model: lifecycle.model)
        } label: {
            HoldPadStatusMark(model: lifecycle.model)
        }
        Settings {
            HoldPadSettings(model: lifecycle.model)
                .tint(HoldPadTheme.accent)
        }
    }
}

private struct HoldPadStatusMark: View {
    @ObservedObject var model: HoldPadModel

    var body: some View {
        Label {
            Text(model.phase == .on ? "HoldPad — on" : "HoldPad — off")
        } icon: {
            Image(nsImage: model.phase == .on ? Self.active : Self.inactive)
        }
    }

    // The two rails echo the app icon. Filled rails identify the enabled state without relying on color.
    private static let active = mark(filled: true)
    private static let inactive = mark(filled: false)

    private static func mark(filled: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 19, height: 15), flipped: false) { _ in
            NSColor.black.set()
            let outline = NSBezierPath(roundedRect: NSRect(x: 0.75, y: 1.75, width: 17.5, height: 11.5), xRadius: 3, yRadius: 3)
            outline.lineWidth = 1.4
            outline.stroke()
            for x in [3.25, 13.75] {
                let rail = NSBezierPath(roundedRect: NSRect(x: x, y: 4, width: 2, height: 7), xRadius: 1, yRadius: 1)
                if filled { rail.fill() } else { rail.lineWidth = 0.6; rail.stroke() }
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

private struct HoldPadMenu: View {
    @ObservedObject var model: HoldPadModel

    var body: some View {
        Text("HoldPad")
        if model.restoreOnStop { Text("Attended test · restores levels when stopped") }
        Text(model.notice)
        if !model.monitoringAllowed {
            Button("Open Input Monitoring…", action: model.openInputMonitoring)
            Button("Reveal HoldPad in Finder", action: model.revealAppInFinder)
            Button("Check permission again", action: model.refreshPermissions)
        }
        if model.phase == .on {
            if model.unavailable[.brightness] != nil { Text("Brightness unavailable — see Trackpad Settings") }
            if model.unavailable[.volume] != nil { Text("Volume unavailable — see Trackpad Settings") }
        }
        if model.preferences.media.hasEnabledAction && !model.mediaPostingAllowed {
            Text("Media keys need permission — see Trackpad Settings")
        }
        Divider()
        ControlButton(model: model)
        SettingsLink { Text("Trackpad Settings…") }
        Divider()
        Button("Quit HoldPad") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

private enum HoldPadTheme {
    static let accent = Color.indigo
    static let brightness = Color.teal
    static let volume = Color.indigo
    static let spacing: CGFloat = 16
    static let smallSpacing: CGFloat = 8
    static let radius: CGFloat = 16
    static let markSize: CGFloat = 52
    static let frontEdgeHeight: CGFloat = 164
    static let dividerWidth: CGFloat = 20
    static let settingsMinWidth: CGFloat = 680
    static let settingsMinHeight: CGFloat = 620
}

private struct ControlButton: View {
    @ObservedObject var model: HoldPadModel

    var body: some View {
        if model.phase == .starting || model.phase == .on {
            Button(model.phase == .starting ? "Cancel enabling" : "Disable controls") { model.disable() }
        } else {
            Button(model.phase == .stopping ? "Stopping…" : "Enable controls", action: model.enable)
                .disabled(!model.canEnable)
        }
    }
}

private struct HoldPadSettings: View {
    @ObservedObject var model: HoldPadModel
    @State private var draft: HoldPadPreferences

    init(model: HoldPadModel) {
        self.model = model
        _draft = State(initialValue: model.preferences)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HoldPadTheme.spacing) {
                header
                if model.restoreOnStop {
                    Label("Attended test · restores original volume and brightness on stop", systemImage: "checkmark.shield")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !model.monitoringAllowed { permissionCard }
                GroupBox {
                    VStack(alignment: .leading, spacing: HoldPadTheme.smallSpacing) {
                        Text("Hold the modifier, then slide one finger along an edge. Your pointer keeps moving.")
                            .foregroundStyle(.secondary)
                        Picker("Activation modifier", selection: $draft.activation) {
                            ForEach(HoldPadPreferences.Activation.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        Text("Use this key by itself. A finger already on the trackpad will not activate a control.")
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                } label: { Label("Activation", systemImage: "command") }

                GroupBox {
                    VStack(alignment: .leading, spacing: HoldPadTheme.spacing) {
                        ZonePreview(draft: $draft)
                        Text("Drag an inside divider or use the width sliders. The uncolored area has no action.")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack(alignment: .top, spacing: HoldPadTheme.spacing) {
                            EdgeInspector(slider: .brightness, edge: $draft.brightness, level: model.levels[.brightness],
                                          unavailable: model.unavailable[.brightness])
                            Divider()
                            EdgeInspector(slider: .volume, edge: $draft.volume, level: model.levels[.volume],
                                          unavailable: model.unavailable[.volume])
                        }
                    }
                } label: { Label("Trackpad layout", systemImage: "rectangle.split.3x1") }
                mediaCard
                loginCard
                footer
            }.padding(HoldPadTheme.spacing)
        }
        .frame(minWidth: HoldPadTheme.settingsMinWidth, minHeight: HoldPadTheme.settingsMinHeight)
        .onChange(of: model.preferences) { _, next in draft = next }
        .onAppear { model.refreshSystemStatus() }
    }

    private var header: some View {
        HStack(spacing: HoldPadTheme.spacing) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
            .resizable().scaledToFit()
            .frame(width: HoldPadTheme.markSize, height: HoldPadTheme.markSize)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("HoldPad").font(.largeTitle.bold())
                if let release = Bundle.main.object(forInfoDictionaryKey: "HoldPadReleaseVersion") as? String {
                    Text(release).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Text(model.notice).foregroundStyle(.secondary)
            }
            Spacer()
            ControlButton(model: model).buttonStyle(.borderedProminent)
        }
    }

    private var permissionCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: HoldPadTheme.smallSpacing) {
                Text("Add this HoldPad app in Input Monitoring so it can detect your modifier while another app is open. If an older build is listed but permission is still off, remove that entry and add this copy. Quit and reopen the same build if macOS asks.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Open System Settings", action: model.openInputMonitoring)
                    Button("Reveal This App", action: model.revealAppInFinder)
                    Button("Check Again", action: model.refreshPermissions)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: { Label("Input Monitoring is off", systemImage: "hand.raised") }
    }

    private var loginCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: HoldPadTheme.smallSpacing) {
                Text("Open HoldPad in the menu bar at login. Trackpad controls still start off.").foregroundStyle(.secondary)
                HStack {
                    switch model.loginStatus {
                    case .enabled:
                        Label("Opens at login", systemImage: "checkmark.circle")
                        Button("Remove from Login Items") { model.setLaunchAtLogin(false) }
                    case .requiresApproval:
                        Label("Waiting for approval", systemImage: "exclamationmark.circle")
                        Button("Open Login Items…", action: model.openLoginItems)
                        Button("Cancel Registration") { model.setLaunchAtLogin(false) }
                    case .notRegistered:
                        Button("Open at Login") { model.setLaunchAtLogin(true) }
                    case .notFound:
                        Text("Login item unavailable. Keep one copy of HoldPad in Applications and reopen it.")
                            .font(.caption).foregroundStyle(.secondary)
                    @unknown default:
                        Text("Login item status is unavailable.").foregroundStyle(.secondary)
                    }
                }
                if let message = model.loginNotice { Text(message).font(.caption).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: { Label("Launch at login", systemImage: "power") }
    }

    private var mediaCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: HoldPadTheme.smallSpacing) {
                Toggle("Use the top edge for media controls", isOn: $draft.media.enabled)
                if draft.media.enabled {
                    Text("Hold the same modifier and tap with one finger. Lift to send the command; a physical click is not needed.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Toggle(isOn: $draft.media.previous) { Label("Previous Track", systemImage: "backward.end.fill") }
                        Toggle(isOn: $draft.media.playPause) { Label("Play/Pause", systemImage: "playpause.fill") }
                        Toggle(isOn: $draft.media.next) { Label("Next Track", systemImage: "forward.end.fill") }
                    }
                    Slider(value: $draft.media.height, in: MediaStrip.heightRange, step: 0.01) {
                        Text("Strip height · \(draft.media.height.formatted(.percent.precision(.fractionLength(0))))")
                    }
                    Slider(value: $draft.media.previousWidth, in: MediaStrip.sideWidthRange, step: 0.01) {
                        Text("Previous width · \(draft.media.previousWidth.formatted(.percent.precision(.fractionLength(0))))")
                    }
                    Slider(value: $draft.media.nextWidth, in: MediaStrip.sideWidthRange, step: 0.01) {
                        Text("Next width · \(draft.media.nextWidth.formatted(.percent.precision(.fractionLength(0))))")
                    }
                    Text("Play/Pause uses the space between the outside zones. Disabled zones stay inactive.")
                        .font(.caption).foregroundStyle(.secondary)
                    if draft.media.hasEnabledAction {
                        if !model.preferences.media.hasEnabledAction {
                            Text("Apply Settings before granting media-key permission.").foregroundStyle(.secondary)
                        } else if !model.mediaPostingAllowed {
                            Text("Media keys require macOS event-posting permission (Accessibility on supported macOS versions). Volume and brightness do not need it.")
                                .font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Request Media Key Access…", action: model.requestMediaPermission)
                                Button("Open Accessibility Settings…", action: model.openAccessibilitySettings)
                                Button("Check Again", action: model.refreshPermissions)
                            }
                        } else if let notice = model.mediaNotice {
                            Text(notice).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: { Label("Media controls", systemImage: "playpause") }
    }

    private var footer: some View {
        HStack {
            Text(draft != model.preferences ? "Apply saves this layout and turns controls off." : "Emergency stop: Esc three times or ⌃⌥⌘Esc")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Use Defaults") { draft = HoldPadPreferences() }
                .disabled(draft == HoldPadPreferences())
            Button("Apply Settings") { _ = model.apply(draft) }
                .buttonStyle(.borderedProminent)
                .disabled(draft == model.preferences || model.busy)
        }
    }
}

private struct EdgeInspector: View {
    let slider: SystemSlider
    @Binding var edge: HoldPadPreferences.Edge
    let level: Double?
    let unavailable: String?

    private var title: String { slider == .brightness ? "Brightness · Left edge" : "Volume · Right edge" }

    var body: some View {
        VStack(alignment: .leading, spacing: HoldPadTheme.smallSpacing) {
            Toggle(title, isOn: $edge.enabled).font(.headline)
            Slider(value: $edge.width, in: HoldPadPreferences.Edge.widthRange, step: 0.01) {
                Text("Width · \(edge.width.formatted(.percent.precision(.fractionLength(0))))")
            }
                .accessibilityLabel("\(title) width")
                .accessibilityValue("\(Int((edge.width * 100).rounded())) percent")
            Slider(value: $edge.sensitivity, in: HoldPadPreferences.Edge.sensitivityRange, step: 0.05) {
                Text("Sensitivity · \(edge.sensitivity.formatted(.number.precision(.fractionLength(0...2))))×")
            }
                .accessibilityLabel("\(title) sensitivity")
                .accessibilityValue("\(edge.sensitivity.formatted()) times")
            Toggle("Reverse direction", isOn: $edge.reversed).accessibilityLabel("Reverse \(title.lowercased()) direction")
            if let unavailable { Text(unavailable).foregroundStyle(.secondary).font(.caption) }
            else if let level {
                Text("Level · \(level.formatted(.percent.precision(.fractionLength(0))))")
                    .foregroundStyle(.secondary).font(.caption).monospacedDigit()
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ZonePreview: View {
    @Binding var draft: HoldPadPreferences

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let neutral = height * CGFloat(draft.geometry.topBand)
            let left = width * draft.brightness.width
            let right = width * draft.volume.width
            ZStack(alignment: .topLeading) {
                Rectangle().fill(.quaternary)
                VStack(spacing: 0) {
                    if draft.media.enabled {
                        HStack(spacing: 0) {
                            band("backward.end.fill", tint: HoldPadTheme.accent, enabled: draft.media.previous)
                                .frame(width: width * draft.media.previousWidth)
                            band("playpause.fill", tint: HoldPadTheme.accent, enabled: draft.media.playPause)
                                .frame(maxWidth: .infinity)
                            band("forward.end.fill", tint: HoldPadTheme.accent, enabled: draft.media.next)
                                .frame(width: width * draft.media.nextWidth)
                        }.frame(height: neutral)
                    } else {
                        Rectangle().fill(.secondary.opacity(0.10)).frame(height: neutral)
                    }
                    HStack(spacing: 0) {
                        band("sun.max", tint: HoldPadTheme.brightness, enabled: draft.brightness.enabled).frame(width: left)
                        Spacer(minLength: 0)
                        band("speaker.wave.2", tint: HoldPadTheme.volume, enabled: draft.volume.enabled).frame(width: right)
                    }
                }
                handle(width: $draft.brightness.width, total: width, fromRight: false)
                    .position(x: left, y: (height + neutral) / 2)
                handle(width: $draft.volume.width, total: width, fromRight: true)
                    .position(x: width - right, y: (height + neutral) / 2)
            }
            .clipShape(RoundedRectangle(cornerRadius: HoldPadTheme.radius))
            .coordinateSpace(name: "HoldPad zone canvas")
        }
        .frame(height: HoldPadTheme.frontEdgeHeight)
        .accessibilityHidden(true) // the equivalent width sliders support VoiceOver and keyboard input
    }

    private func band(_ symbol: String, tint: Color, enabled: Bool) -> some View {
        ZStack {
            Rectangle().fill(tint.opacity(enabled ? 0.20 : 0.06))
            Image(systemName: symbol).font(.title3).foregroundStyle(enabled ? .primary : .secondary)
        }
    }

    private func handle(width: Binding<Double>, total: Double, fromRight: Bool) -> some View {
        Capsule().fill(.secondary)
            .frame(width: 4, height: 30)
            .frame(width: HoldPadTheme.dividerWidth, height: 52)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("HoldPad zone canvas")).onChanged { drag in
                guard total > 0 else { return }
                let position = (fromRight ? total - drag.location.x : drag.location.x) / total
                let range = HoldPadPreferences.Edge.widthRange
                width.wrappedValue = min(max(position, range.lowerBound), range.upperBound)
            })
    }
}
