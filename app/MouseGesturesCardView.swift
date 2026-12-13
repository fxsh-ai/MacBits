import AppKit
import SwiftUI

struct MouseGesturesCardView: View {
    @ObservedObject var mouseGestures: MouseGestureTweak
    let accessibilityGranted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                MouseGesturesPreview()
                    .frame(width: 220, height: 126)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Mouse Gestures")
                                .font(.headline)
                            Text("Turn any extra mouse button into native 4-finger trackpad gestures and live layer swiping.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Toggle("", isOn: $mouseGestures.isEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .accessibilityLabel("Enable Mouse Gestures")
                    }

                    Text("Click any button badge below to listen and detect a button from your mouse, or use Detect Button to add another one.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if mouseGestures.isEnabled && !accessibilityGranted {
                        Label(
                            "Grant Accessibility above to activate mouse gestures.",
                            systemImage: "lock.shield"
                        )
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                    } else if mouseGestures.isEnabled, let helper = mouseGestures.conflictingMouseHelperName {
                        Label(
                            "\(helper) is also running. Turn off overlapping button mappings there if gestures conflict.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text("Button (click to detect)")
                        .frame(width: 148, alignment: .leading)
                    Text("Click")
                        .padding(.leading, 4)
                        .frame(width: 168, alignment: .leading)
                    Text("Hold & Drag")
                        .padding(.leading, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer()
                        .frame(width: 20)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

                ForEach(mouseGestures.profile.bindings) { binding in
                    mappingRow(for: binding)
                }

                HStack(spacing: 10) {
                    let isAdding = mouseGestures.captureTarget == .addNew
                    Button {
                        mouseGestures.startCapturing(for: .addNew)
                    } label: {
                        Label(
                            isAdding ? "Press any extra mouse button..." : "Detect Button",
                            systemImage: isAdding ? "dot.radiowaves.left.and.right" : "plus"
                        )
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .tint(isAdding ? .accentColor : nil)
                    .disabled(!accessibilityGranted)

                    if mouseGestures.captureTarget != nil {
                        Button("Cancel") {
                            mouseGestures.cancelCapture()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()
                }
                .padding(.top, 2)
            }
            .disabled(!mouseGestures.isEnabled)
            .opacity(mouseGestures.isEnabled ? 1.0 : 0.55)

            Divider()

            HStack {
                Toggle("Natural horizontal space swipe", isOn: $mouseGestures.profile.naturalHorizontalSwipe)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                    .disabled(!mouseGestures.isEnabled)

                Spacer()

                Button("Reset Defaults") {
                    mouseGestures.resetToDefaults()
                }
                .controlSize(.small)
                .disabled(mouseGestures.isDefaultProfile)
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
        .onExitCommand {
            mouseGestures.cancelCapture()
        }
        .onDisappear {
            mouseGestures.cancelCapture()
        }
    }

    private func mappingRow(for binding: MouseButtonBinding) -> some View {
        let isCapturing = mouseGestures.captureTarget == .rebind(binding.id)
        let isJustDetected = mouseGestures.recentlyDetectedBindingID == binding.id
        let buttonTitle = MouseButtonFormatter.title(for: binding.buttonNumber)
        let buttonSubtitle = MouseButtonFormatter.subtitle(for: binding.buttonNumber)

        let clickBinding = Binding<MouseClickAction>(
            get: {
                mouseGestures.profile.bindings.first(where: { $0.id == binding.id })?.click ?? binding.click
            },
            set: { newValue in
                guard let idx = mouseGestures.profile.bindings.firstIndex(where: { $0.id == binding.id }) else { return }
                mouseGestures.profile.bindings[idx].click = newValue
            }
        )
        let dragBinding = Binding<MouseDragAction>(
            get: {
                mouseGestures.profile.bindings.first(where: { $0.id == binding.id })?.drag ?? binding.drag
            },
            set: { newValue in
                guard let idx = mouseGestures.profile.bindings.firstIndex(where: { $0.id == binding.id }) else { return }
                mouseGestures.profile.bindings[idx].drag = newValue
            }
        )

        return HStack(spacing: 10) {
            Button {
                mouseGestures.startCapturing(for: .rebind(binding.id))
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isCapturing ? "dot.radiowaves.left.and.right" : "computermouse")
                        .font(.caption)
                        .foregroundStyle(isCapturing ? Color.accentColor : (isJustDetected ? Color.green : Color.secondary))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(isCapturing ? "Press button..." : buttonTitle)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(isCapturing ? Color.accentColor : Color.primary)
                            .lineLimit(1)
                        Text(isCapturing ? "Esc to cancel" : buttonSubtitle)
                            .font(.caption2)
                            .foregroundStyle(isJustDetected ? Color.green : Color.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(width: 148, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            isCapturing
                                ? Color.accentColor.opacity(0.14)
                                : (isJustDetected ? Color.green.opacity(0.12) : Color.primary.opacity(0.05))
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isCapturing
                                ? Color.accentColor.opacity(0.75)
                                : (isJustDetected ? Color.green.opacity(0.65) : Color.primary.opacity(0.10)),
                            lineWidth: isCapturing || isJustDetected ? 1.2 : 0.75
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(!accessibilityGranted)
            .help("Click, then press any extra mouse button to assign it here")
            .accessibilityLabel(isCapturing ? "Listening for mouse button" : "Detect button for \(buttonTitle)")

            Picker("", selection: clickBinding) {
                ForEach(MouseClickAction.allCases) { action in
                    Text(action.title).tag(action)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(width: 168)
            .accessibilityLabel("\(buttonTitle) click action")

            Picker("", selection: dragBinding) {
                ForEach(MouseDragAction.allCases) { action in
                    Text(action.title).tag(action)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("\(buttonTitle) hold and drag action")

            Button {
                mouseGestures.removeBinding(id: binding.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .frame(width: 20)
            .opacity(mouseGestures.profile.bindings.count > 1 ? 0.7 : 0.2)
            .disabled(mouseGestures.profile.bindings.count <= 1)
            .help("Remove button row")
            .accessibilityLabel("Remove \(buttonTitle)")
        }
    }
}

private struct MouseGesturesPreview: View {
    private enum DemoStep: Int, CaseIterable {
        case spaces
        case missionControl
        case appExpose
        case layerSwipe

        var title: String {
            switch self {
            case .spaces: return "Switch Spaces"
            case .missionControl: return "Mission Control"
            case .appExpose: return "App Exposé"
            case .layerSwipe: return "Layer Swipe"
            }
        }

        var cueIcon: String {
            switch self {
            case .spaces: return "arrow.left.and.right"
            case .missionControl: return "arrow.up"
            case .appExpose: return "arrow.down"
            case .layerSwipe: return "square.3.layers.3d"
            }
        }

        var highlightMiddle: Bool {
            self != .layerSwipe
        }

        var offset: CGSize {
            switch self {
            case .spaces: return CGSize(width: 10, height: 0)
            case .missionControl: return CGSize(width: 0, height: -8)
            case .appExpose: return CGSize(width: 0, height: 8)
            case .layerSwipe: return CGSize(width: -8, height: 0)
            }
        }
    }

    @State private var step: DemoStep = .spaces
    @State private var loopTimer: Timer?

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.11, green: 0.17, blue: 0.25),
                    Color(red: 0.17, green: 0.15, blue: 0.30),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            HStack(spacing: 16) {
                mouseDiagram
                    .offset(reduceMotion ? .zero : step.offset)

                VStack(alignment: .leading, spacing: 5) {
                    Image(systemName: step.cueIcon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                    Text(step.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)

                    Text(step.highlightMiddle ? "Middle + Drag" : "Back Click / Drag")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.70))
                }
                .animation(nil, value: step)
                .frame(width: 96, alignment: .leading)
            }
            .padding(.horizontal, 14)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            advanceStep()
        }
        .onAppear {
            guard !reduceMotion else { return }
            loopTimer = Timer.scheduledTimer(withTimeInterval: 2.1, repeats: true) { _ in
                Task { @MainActor in
                    advanceStep()
                }
            }
        }
        .onDisappear {
            loopTimer?.invalidate()
            loopTimer = nil
        }
        .accessibilityLabel("Preview of Mouse Gestures")
    }

    private var mouseDiagram: some View {
        ZStack {
            VStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.white.opacity(0.28))
                    .frame(width: 4, height: 12)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(step.highlightMiddle ? Color.white.opacity(0.28) : Color(red: 0.38, green: 0.72, blue: 1.0))
                    .frame(width: 5, height: 14)
            }
            .offset(x: -27, y: -4)

            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.14))
                .frame(width: 50, height: 74)
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.32), lineWidth: 1)
                )

            Capsule()
                .fill(step.highlightMiddle ? Color(red: 0.38, green: 0.72, blue: 1.0) : Color.white.opacity(0.42))
                .frame(width: 8, height: 18)
                .offset(y: -15)
        }
        .frame(width: 58, height: 78)
    }

    private func advanceStep() {
        let all = DemoStep.allCases
        let nextIndex = (step.rawValue + 1) % all.count
        let next = all[nextIndex]
        if reduceMotion {
            step = next
        } else {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.84)) {
                step = next
            }
        }
    }
}
