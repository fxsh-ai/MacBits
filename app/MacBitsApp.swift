import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class LoginItemController: ObservableObject {
    @Published var isEnabled: Bool = (SMAppService.mainApp.status == .enabled)
    @Published var errorMessage: String?

    func refresh() {
        isEnabled = (SMAppService.mainApp.status == .enabled)
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            isEnabled = (SMAppService.mainApp.status == .enabled)
        } catch {
            isEnabled = (SMAppService.mainApp.status == .enabled)
            errorMessage = "Could not update Login Item: \(error.localizedDescription)"
        }
    }
}

@main
struct MacBitsApp: App {
    @StateObject private var layerSwipe = LayerSwipeTweak()
    @StateObject private var loginItem = LoginItemController()

    var body: some Scene {
        MenuBarExtra {
            MacBitsMenuView(layerSwipe: layerSwipe, loginItem: loginItem)
        } label: {
            Image(systemName: layerSwipe.isEnabled ? "square.3.layers.3d.top.filled" : "square.3.layers.3d")
        }
        .menuBarExtraStyle(.window)
    }
}

struct MacBitsMenuView: View {
    @ObservedObject var layerSwipe: LayerSwipeTweak
    @ObservedObject var loginItem: LoginItemController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            Divider()

            tweakSection

            Divider()

            permissionsSection

            Divider()

            footer
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            layerSwipe.refreshStatus()
            loginItem.refresh()
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("MacBits")
                    .font(.headline)
                Text("Small macOS utilities")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if layerSwipe.isEnabled && layerSwipe.accessibilityGranted {
                Label("\(layerSwipe.currentLayerCount) layers", systemImage: "square.2.layers.3d")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var anyTweakEnabled: Bool {
        layerSwipe.isEnabled
    }

    private func setAllTweaksEnabled(_ enabled: Bool) {
        layerSwipe.isEnabled = enabled
    }

    private var tweakSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Bits")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(anyTweakEnabled ? "Disable All" : "Enable All") {
                    setAllTweaksEnabled(!anyTweakEnabled)
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }

            Toggle(isOn: $layerSwipe.isEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("3-Finger Layer Swipe")
                        .font(.callout.weight(.medium))
                    Text("Swipe 3 fingers left or right to send the front window layer behind the next one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)

            if layerSwipe.isEnabled {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Live swipe animation", isOn: $layerSwipe.useLiveAnimation)
                        .font(.caption)
                        .toggleStyle(.checkbox)
                        .disabled(!layerSwipe.screenRecordingGranted)

                    if layerSwipe.attachedTrackpadCount == 0 {
                        Label("No multitouch trackpad detected", systemImage: "exclamationmark.triangle")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    if layerSwipe.systemThreeFingerConflict {
                        Label(
                            "macOS 3-finger swipe or drag is enabled in Trackpad Settings and may intercept gestures.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.leading, 2)
            }
        }
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Permissions")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            permissionRow(
                title: "Accessibility",
                subtitle: "Required to reorder windows",
                granted: layerSwipe.accessibilityGranted,
                actionLabel: "Grant"
            ) {
                layerSwipe.requestAccessibility()
            }

            permissionRow(
                title: "Screen Recording",
                subtitle: "Enables 120fps live swipe animation",
                granted: layerSwipe.screenRecordingGranted,
                actionLabel: "Enable"
            ) {
                layerSwipe.requestScreenRecording()
            }
        }
    }

    private func permissionRow(
        title: String,
        subtitle: String,
        granted: Bool,
        actionLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(granted ? .green : .secondary)
                .font(.callout)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.medium))
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if !granted {
                Button(actionLabel, action: action)
                    .controlSize(.small)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Launch at Login", isOn: Binding(
                get: { loginItem.isEnabled },
                set: { newValue in
                    loginItem.setEnabled(newValue)
                }
            ))
            .font(.caption)
            .toggleStyle(.checkbox)

            if let err = loginItem.errorMessage {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Refresh") {
                    layerSwipe.refreshStatus()
                    loginItem.refresh()
                }
                .controlSize(.small)

                Spacer()

                Button("Quit MacBits") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q")
                .controlSize(.small)
            }
        }
    }
}
