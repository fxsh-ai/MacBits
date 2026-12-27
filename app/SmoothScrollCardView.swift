import AppKit
import SwiftUI

struct SmoothScrollCardView: View {
    @ObservedObject var smoothScroll: SmoothScrollTweak
    let accessibilityGranted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                SmoothScrollPreview()
                    .frame(width: 220, height: 126)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Smooth Scrolling")
                                .font(.headline)
                            Text("Turns stepped mouse wheel ticks into 120 fps trackpad scrolling with momentum and elastic overscroll.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Toggle("", isOn: $smoothScroll.isEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .accessibilityLabel("Enable Smooth Scrolling")
                    }

                    Text("Native trackpad and Magic Mouse scrolling pass through untouched. Command and Control zoom gestures also pass through.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if smoothScroll.isEnabled && !accessibilityGranted {
                        Label(
                            "Grant Accessibility above to activate smooth scrolling.",
                            systemImage: "lock.shield"
                        )
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                    } else if smoothScroll.isEnabled, let helper = smoothScroll.conflictingScrollHelperName {
                        Label(
                            "\(helper) is also running. Turn off smooth scrolling there so the two do not double-smooth.",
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

            VStack(alignment: .leading, spacing: 10) {
                sliderRow(
                    title: "Speed",
                    value: $smoothScroll.settings.speed,
                    range: SmoothScrollSettings.speedRange,
                    formatted: String(format: "%.1fx", smoothScroll.settings.speed)
                )

                sliderRow(
                    title: "Smoothness",
                    value: $smoothScroll.settings.smoothness,
                    range: SmoothScrollSettings.smoothnessRange,
                    formatted: String(format: "%.1fx", smoothScroll.settings.smoothness)
                )
            }
            .disabled(!smoothScroll.isEnabled)
            .opacity(smoothScroll.isEnabled ? 1.0 : 0.55)

            Divider()

            HStack(spacing: 16) {
                Toggle("Reverse wheel direction", isOn: $smoothScroll.settings.reverseDirection)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                    .disabled(!smoothScroll.isEnabled)

                Toggle("Shift + wheel scrolls horizontally", isOn: $smoothScroll.settings.horizontalWithShift)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                    .disabled(!smoothScroll.isEnabled)

                Spacer()

                Button("Reset Defaults") {
                    smoothScroll.resetToDefaults()
                }
                .controlSize(.small)
                .disabled(smoothScroll.isDefaultSettings)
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

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        formatted: String
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.caption)
                .frame(width: 82, alignment: .leading)
            Slider(value: value, in: range, step: 0.1)
                .controlSize(.small)
            Text(formatted)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
    }
}

private struct SmoothScrollPreview: View {
    @State private var scrolledDown: Bool = false
    @State private var loopTimer: Timer?

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.11, green: 0.16, blue: 0.24),
                    Color(red: 0.16, green: 0.20, blue: 0.30),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Mini scrollable page with smooth momentum glide
            ZStack(alignment: .trailing) {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(0..<8, id: \.self) { idx in
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(idx % 3 == 0 ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.18))
                                .frame(width: idx % 3 == 0 ? 18 : 10, height: 10)
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.white.opacity(idx % 2 == 0 ? 0.24 : 0.14))
                                .frame(width: idx % 3 == 0 ? 96 : (idx % 2 == 0 ? 116 : 82), height: 8)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .offset(y: scrolledDown ? -26 : 16)

                // Trackpad-style overlay scrollbar thumb
                Capsule()
                    .fill(Color.white.opacity(0.55))
                    .frame(width: 3, height: 28)
                    .offset(y: scrolledDown ? 24 : -24)
                    .padding(.trailing, 5)
            }
            .frame(width: 174, height: 92)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(red: 0.14, green: 0.18, blue: 0.26).opacity(0.95))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: .black.opacity(0.26), radius: 8, y: 4)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            toggleStep()
        }
        .onAppear {
            guard !reduceMotion else { return }
            loopTimer = Timer.scheduledTimer(withTimeInterval: 2.1, repeats: true) { _ in
                Task { @MainActor in
                    toggleStep()
                }
            }
        }
        .onDisappear {
            loopTimer?.invalidate()
            loopTimer = nil
        }
        .accessibilityLabel("Preview of smooth mouse wheel scrolling")
    }

    private func toggleStep() {
        if reduceMotion {
            scrolledDown.toggle()
        } else {
            withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.75)) {
                scrolledDown.toggle()
            }
        }
    }
}
