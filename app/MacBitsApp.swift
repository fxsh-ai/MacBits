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

@MainActor
final class MacBitsAppDelegate: NSObject, NSApplicationDelegate {
    let layerSwipe: LayerSwipeTweak
    let mouseGestures: MouseGestureTweak
    let quitAndDelete = QuitAndDeleteTweak()
    let loginItem = LoginItemController()
    let windowController = MacBitsWindowController()

    override init() {
        let swipe = LayerSwipeTweak()
        self.layerSwipe = swipe
        self.mouseGestures = MouseGestureTweak(layerSwipe: swipe)
        super.init()
    }

    func openMainWindow() {
        windowController.show(
            layerSwipe: layerSwipe,
            mouseGestures: mouseGestures,
            quitAndDelete: quitAndDelete,
            loginItem: loginItem
        )
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openMainWindow()
        }
        return true
    }
}

@main
struct MacBitsApp: App {
    @NSApplicationDelegateAdaptor(MacBitsAppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MacBitsMenuView(
                layerSwipe: appDelegate.layerSwipe,
                mouseGestures: appDelegate.mouseGestures,
                quitAndDelete: appDelegate.quitAndDelete,
                loginItem: appDelegate.loginItem,
                onOpenApp: { appDelegate.openMainWindow() }
            )
        } label: {
            MacBitsMenuIcon(
                layerSwipe: appDelegate.layerSwipe,
                mouseGestures: appDelegate.mouseGestures,
                quitAndDelete: appDelegate.quitAndDelete
            )
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MacBitsMenuIcon: View {
    @ObservedObject var layerSwipe: LayerSwipeTweak
    @ObservedObject var mouseGestures: MouseGestureTweak
    @ObservedObject var quitAndDelete: QuitAndDeleteTweak

    var body: some View {
        let active = layerSwipe.isEnabled || mouseGestures.isEnabled || quitAndDelete.isEnabled
        Image(systemName: active ? "square.3.layers.3d.top.filled" : "square.3.layers.3d")
    }
}

struct MacBitsMenuView: View {
    @ObservedObject var layerSwipe: LayerSwipeTweak
    @ObservedObject var mouseGestures: MouseGestureTweak
    @ObservedObject var quitAndDelete: QuitAndDeleteTweak
    @ObservedObject var loginItem: LoginItemController
    let onOpenApp: () -> Void

    private var anyBitEnabled: Bool {
        layerSwipe.isEnabled || mouseGestures.isEnabled || quitAndDelete.isEnabled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("MacBits")
                    .font(.callout.weight(.semibold))
                Spacer()
                Button(anyBitEnabled ? "Disable All" : "Enable All") {
                    let target = !anyBitEnabled
                    layerSwipe.isEnabled = target
                    mouseGestures.isEnabled = target
                    quitAndDelete.isEnabled = target
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                toggleRow("3-Finger Layer Swipe", isOn: $layerSwipe.isEnabled)
                toggleRow("Mouse Gestures", isOn: $mouseGestures.isEnabled)
                toggleRow("Quit & Delete", isOn: $quitAndDelete.isEnabled)
            }

            Divider()

            Toggle("Launch at Login", isOn: Binding(
                get: { loginItem.isEnabled },
                set: { loginItem.setEnabled($0) }
            ))
            .font(.caption)
            .toggleStyle(.checkbox)

            HStack {
                Button("Open MacBits...", action: onOpenApp)
                    .controlSize(.small)
                Spacer()
                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q")
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 228)
        .onAppear {
            layerSwipe.refreshStatus()
            mouseGestures.refreshStatus()
            loginItem.refresh()
        }
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.callout)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}
