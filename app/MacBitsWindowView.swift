import AppKit
import Combine
import SwiftUI

/// Manages the optional on-demand MacBits showcase/settings window without adding a Dock icon
/// or forcing the window open at login.
@MainActor
final class MacBitsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show(
        layerSwipe: LayerSwipeTweak,
        mouseGestures: MouseGestureTweak,
        smoothScroll: SmoothScrollTweak,
        quitAndDelete: QuitAndDeleteTweak,
        loginItem: LoginItemController
    ) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = MacBitsWindowView(
            layerSwipe: layerSwipe,
            mouseGestures: mouseGestures,
            smoothScroll: smoothScroll,
            quitAndDelete: quitAndDelete,
            loginItem: loginItem
        )
        let hosting = NSHostingView(rootView: rootView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 910),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "MacBits"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.center()
        win.contentView = hosting
        win.delegate = self
        self.window = win

        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        // Release the SwiftUI hosting tree on close so demo timers and permission polling stop cleanly.
        window?.contentView = nil
        window = nil
    }
}

struct MacBitsWindowView: View {
    @ObservedObject var layerSwipe: LayerSwipeTweak
    @ObservedObject var mouseGestures: MouseGestureTweak
    @ObservedObject var smoothScroll: SmoothScrollTweak
    @ObservedObject var quitAndDelete: QuitAndDeleteTweak
    @ObservedObject var loginItem: LoginItemController

    @State private var showPermissionBanner: Bool = false
    @State private var permissionBannerJustCompleted: Bool = false
    @State private var dismissWorkItem: DispatchWorkItem?
    @State private var pollTimer: Timer?

    private var allPermissionsGranted: Bool {
        layerSwipe.accessibilityGranted && layerSwipe.screenRecordingGranted
    }

    private var anyBitEnabled: Bool {
        layerSwipe.isEnabled || mouseGestures.isEnabled || smoothScroll.isEnabled || quitAndDelete.isEnabled
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerRow

                if showPermissionBanner {
                    permissionBanner
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .top)),
                            removal: .opacity.combined(with: .move(edge: .top))
                        ))
                }

                HStack(alignment: .top, spacing: 16) {
                    layerSwipeCard
                    quitAndDeleteCard
                }

                MouseGesturesCardView(
                    mouseGestures: mouseGestures,
                    accessibilityGranted: layerSwipe.accessibilityGranted
                )

                SmoothScrollCardView(
                    smoothScroll: smoothScroll,
                    accessibilityGranted: layerSwipe.accessibilityGranted
                )

                footerBar
            }
            .padding(.horizontal, 24)
            .padding(.top, 34)
            .padding(.bottom, 22)
        }
        .frame(minWidth: 740, minHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            layerSwipe.refreshStatus()
            mouseGestures.refreshStatus()
            smoothScroll.refreshStatus()
            loginItem.refresh()
            showPermissionBanner = !allPermissionsGranted
            startPermissionPollingIfNeeded()
        }
        .onDisappear {
            stopPermissionPolling()
            dismissWorkItem?.cancel()
            dismissWorkItem = nil
        }
        .onChange(of: allPermissionsGranted) { _, granted in
            handlePermissionStateChange(granted: granted)
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 12) {
            if let appIcon = NSApp.applicationIconImage {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 44, height: 44)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("MacBits")
                    .font(.title2.weight(.semibold))
                Text("Small macOS tools that live quietly in your menu bar.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(anyBitEnabled ? "Disable All" : "Enable All") {
                let target = !anyBitEnabled
                layerSwipe.isEnabled = target
                mouseGestures.isEnabled = target
                smoothScroll.isEnabled = target
                quitAndDelete.isEnabled = target
            }
            .controlSize(.regular)
        }
    }

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            if permissionBannerJustCompleted {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.green)
                    Text("Permissions granted. You are all set.")
                        .font(.callout.weight(.medium))
                    Spacer()
                }
                .padding(.vertical, 4)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Setup required")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Text("This disappears once granted")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    if !layerSwipe.accessibilityGranted {
                        permissionPill(
                            title: "Accessibility",
                            detail: "Needed for window layers, mouse gestures, smooth scrolling, and Finder alerts",
                            actionTitle: "Grant"
                        ) {
                            layerSwipe.requestAccessibility()
                        }
                    }

                    if !layerSwipe.screenRecordingGranted {
                        permissionPill(
                            title: "Screen Recording",
                            detail: "Enables smooth live 120fps layer swiping",
                            actionTitle: "Enable"
                        ) {
                            layerSwipe.requestScreenRecording()
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    permissionBannerJustCompleted ? Color.green.opacity(0.35) : Color.primary.opacity(0.08),
                    lineWidth: 1
                )
        )
    }

    private func permissionPill(
        title: String,
        detail: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(actionTitle, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private var layerSwipeCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            LayerSwipePreview()
                .frame(height: 170)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("3-Finger Layer Swipe")
                        .font(.headline)
                    Text("Swipe 3 fingers right to push the top layer to the back, or left to pull the previous layer back on top.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: $layerSwipe.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Side-by-side windows move together as one layer. Swiping across multiple layers in one drag or rapid burst keeps the layer you came from right next to where you land.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Live swipe animation", isOn: $layerSwipe.useLiveAnimation)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                    .disabled(!layerSwipe.isEnabled || !layerSwipe.screenRecordingGranted)
                    .padding(.top, 2)

                if layerSwipe.systemThreeFingerConflict {
                    Label(
                        "Turn off 3-finger horizontal swipe/drag in Trackpad Settings so macOS does not intercept it.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var quitAndDeleteCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            QuitAndDeletePreview()
                .frame(height: 170)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Quit & Delete")
                        .font(.headline)
                    Text("Adds a floating Quit & Delete button right below Finder's \"can't move to Trash because it's open\" alert.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: $quitAndDelete.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Text("One click closes the running app, dismisses Finder's warning, and moves the app bundle straight to Trash.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var footerBar: some View {
        HStack {
            Toggle("Launch MacBits at Login", isOn: Binding(
                get: { loginItem.isEnabled },
                set: { loginItem.setEnabled($0) }
            ))
            .font(.caption)
            .toggleStyle(.checkbox)

            if let err = loginItem.errorMessage {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            }

            Spacer()

            Text("Close this window anytime. MacBits stays in the menu bar.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func handlePermissionStateChange(granted: Bool) {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil

        if granted {
            stopPermissionPolling()
            guard showPermissionBanner else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                permissionBannerJustCompleted = true
            }
            let item = DispatchWorkItem {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.9)) {
                    showPermissionBanner = false
                }
            }
            dismissWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.15, execute: item)
        } else {
            permissionBannerJustCompleted = false
            withAnimation(.easeOut(duration: 0.22)) {
                showPermissionBanner = true
            }
            startPermissionPollingIfNeeded()
        }
    }

    private func startPermissionPollingIfNeeded() {
        stopPermissionPolling()
        guard !allPermissionsGranted else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { _ in
            Task { @MainActor in
                layerSwipe.refreshStatus()
                mouseGestures.refreshStatus()
                smoothScroll.refreshStatus()
            }
        }
    }

    private func stopPermissionPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }
}

// MARK: - Live Interactive Feature Visuals

private struct LayerSwipePreview: View {
    @State private var swiped: Bool = false
    @State private var loopTimer: Timer?

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        ZStack {
            // Subtle macOS wallpaper backdrop
            LinearGradient(
                colors: [
                    Color(red: 0.12, green: 0.16, blue: 0.27),
                    Color(red: 0.20, green: 0.16, blue: 0.34),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Back Layer (Layer 2): single wide browser window that rises forward
            miniWindow(width: 214, height: 112, accent: Color(red: 0.35, green: 0.66, blue: 0.98), label: "Layer 2")
                .scaleEffect(swiped ? 1.0 : 0.94)
                .opacity(swiped ? 1.0 : 0.72)
                .offset(x: swiped ? 0 : -10, y: -4)

            // Front Layer (Layer 1): two side-by-side windows gliding together as one layer
            HStack(spacing: 8) {
                miniWindow(width: 106, height: 108, accent: Color(red: 0.92, green: 0.94, blue: 0.98), label: "Layer 1A", light: true)
                miniWindow(width: 106, height: 108, accent: Color(red: 0.78, green: 0.87, blue: 0.98), label: "Layer 1B", light: true)
            }
            .offset(x: swiped ? 155 : 0, y: 4)
            .scaleEffect(swiped ? 0.92 : 1.0)
            .opacity(swiped ? 0.0 : 1.0)

            // Subtle 3-finger indicator pill at bottom
            VStack {
                Spacer()
                HStack(spacing: 4) {
                    Circle().fill(.white.opacity(0.85)).frame(width: 5, height: 5)
                    Circle().fill(.white.opacity(0.85)).frame(width: 5, height: 5)
                    Circle().fill(.white.opacity(0.85)).frame(width: 5, height: 5)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .offset(x: swiped ? 28 : -28)
                .padding(.bottom, 10)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            toggleStep()
        }
        .onAppear {
            guard !reduceMotion else { return }
            loopTimer = Timer.scheduledTimer(withTimeInterval: 2.2, repeats: true) { _ in
                Task { @MainActor in
                    toggleStep()
                }
            }
        }
        .onDisappear {
            loopTimer?.invalidate()
            loopTimer = nil
        }
        .accessibilityLabel("Preview of 3-finger layer swipe")
    }

    private func toggleStep() {
        if reduceMotion {
            swiped.toggle()
        } else {
            withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                swiped.toggle()
            }
        }
    }

    private func miniWindow(width: CGFloat, height: CGFloat, accent: Color, label: String, light: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Circle().fill(Color.red.opacity(0.8)).frame(width: 5, height: 5)
                Circle().fill(Color.yellow.opacity(0.8)).frame(width: 5, height: 5)
                Circle().fill(Color.green.opacity(0.8)).frame(width: 5, height: 5)
                Spacer()
                Text(label)
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(light ? Color.black.opacity(0.45) : Color.white.opacity(0.55))
            }
            RoundedRectangle(cornerRadius: 3)
                .fill(accent.opacity(light ? 0.35 : 0.28))
                .frame(height: 10)
            RoundedRectangle(cornerRadius: 3)
                .fill(light ? Color.black.opacity(0.08) : Color.white.opacity(0.12))
                .frame(width: width * 0.62, height: 8)
            RoundedRectangle(cornerRadius: 3)
                .fill(light ? Color.black.opacity(0.06) : Color.white.opacity(0.09))
                .frame(width: width * 0.45, height: 8)
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(width: width, height: height)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(light ? Color.white.opacity(0.92) : Color(red: 0.14, green: 0.17, blue: 0.24).opacity(0.95))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.white.opacity(light ? 0.5 : 0.18), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.28), radius: 10, y: 5)
    }
}

private struct QuitAndDeletePreview: View {
    @State private var showCompanion: Bool = true
    @State private var loopTimer: Timer?

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.14, green: 0.16, blue: 0.22),
                    Color(red: 0.20, green: 0.18, blue: 0.26),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(spacing: 8) {
                // Mini Finder alert
                VStack(spacing: 6) {
                    Image(systemName: "app.dashed")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Can't move \"App\" to Trash because it's open.")
                        .font(.system(size: 9.5, weight: .medium))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("OK")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .padding(10)
                .frame(width: 186)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.25), radius: 8, y: 4)

                // Floating Quit & Delete companion card directly underneath
                Text("Quit & Delete")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .frame(width: 186, height: 30)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.red.opacity(0.32), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.24), radius: 8, y: 4)
                    .scaleEffect(showCompanion ? 1.0 : 0.90)
                    .opacity(showCompanion ? 1.0 : 0.0)
                    .offset(y: showCompanion ? 0 : -6)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            toggleStep()
        }
        .onAppear {
            guard !reduceMotion else { return }
            loopTimer = Timer.scheduledTimer(withTimeInterval: 2.6, repeats: true) { _ in
                Task { @MainActor in
                    toggleStep()
                }
            }
        }
        .onDisappear {
            loopTimer?.invalidate()
            loopTimer = nil
        }
        .accessibilityLabel("Preview of Finder Quit and Delete popup")
    }

    private func toggleStep() {
        if reduceMotion {
            showCompanion.toggle()
        } else {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                showCompanion.toggle()
            }
        }
    }
}
