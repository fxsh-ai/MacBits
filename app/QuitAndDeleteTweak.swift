import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os
import SwiftUI

private final class FloatingCompanionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Watches Finder via AXObserver notifications (plus lightweight poll) for
/// "The item “X” can’t be moved to the Trash because it’s open."
/// and displays a native frosted-glass "Quit & Delete" card directly below Finder's alert.
@MainActor
final class QuitAndDeleteTweak: ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            if isEnabled {
                start()
            } else {
                stop()
            }
        }
    }

    private static let enabledDefaultsKey = "macbits.quitAndDelete.enabled"
    private static let logger = Logger(subsystem: "com.macbits.app", category: "QuitAndDelete")
    nonisolated static let alertOwnerBundles: Set<String> = [
        "com.apple.finder",
        "com.apple.coreservices.uiagent",
        "com.apple.UserNotificationCenter",
    ]
    private nonisolated static let openAppPatterns: [NSRegularExpression] = [
        #"The item [“"](.+?)[”"] can[’']t be moved to the Trash because it[’']s open"#,
        #"[“"](.+?)[”"] can[’']t be moved to the Trash because it[’']s open"#,
        #"because the item [“"](.+?)[”"] is in use"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private var pollTimer: DispatchSourceTimer?
    private var visibleWatchTimer: DispatchSourceTimer?
    private var appActivateObserver: NSObjectProtocol?
    private var finderObserver: AXObserver?
    private var observedFinderPID: pid_t = 0
    private var observedAlertWindow: AXUIElement?
    private var panel: FloatingCompanionPanel?
    private var currentAppName: String?
    private var currentAlertWindow: AXUIElement?
    private var dismissedAlertKey: String?
    private var isHiding: Bool = false
    private let checkInFlightLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledDefaultsKey) == nil {
            defaults.set(true, forKey: Self.enabledDefaultsKey)
        }
        self.isEnabled = defaults.bool(forKey: Self.enabledDefaultsKey)
        if isEnabled {
            start()
        }
    }

    deinit {
        pollTimer?.cancel()
        visibleWatchTimer?.cancel()
        if let obs = appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let obs = finderObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
    }

    func start() {
        stop()
        attachFinderObserverIfNeeded()
        appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let isFinder = app?.bundleIdentifier == "com.apple.finder"
            Task { @MainActor [weak self] in
                self?.handleFrontmostAppChanged(isFinder: isFinder)
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(750), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                guard Self.shouldPollForAlerts(frontmostBundleID: frontBundle, hasVisiblePanel: self.panel != nil) else {
                    return
                }
                self.checkNowAsync()
            }
        }
        timer.resume()
        pollTimer = timer
    }

    func stop() {
        pollTimer?.cancel()
        pollTimer = nil
        visibleWatchTimer?.cancel()
        visibleWatchTimer = nil
        if let obs = appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            appActivateObserver = nil
        }
        detachFinderObserver()
        hidePanel(animated: false)
    }

    private func handleFrontmostAppChanged(isFinder: Bool) {
        if isFinder {
            attachFinderObserverIfNeeded()
            checkNowAsync()
        }
        guard let p = panel, !isHiding else { return }
        if isFinder {
            p.orderFrontRegardless()
        } else {
            p.orderOut(nil)
        }
    }

    private func attachFinderObserverIfNeeded() {
        if finderObserver != nil && observedFinderPID > 0 && kill(observedFinderPID, 0) == 0 {
            return
        }
        guard AXIsProcessTrusted() else { return }
        guard let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) else {
            return
        }
        if finderObserver != nil && observedFinderPID == finder.processIdentifier {
            return
        }
        detachFinderObserver()

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let watcher = Unmanaged<QuitAndDeleteTweak>.fromOpaque(refcon).takeUnretainedValue()
            let notifName = notification as String
            if notifName == (kAXWindowCreatedNotification as String) || notifName == (kAXFocusedWindowChangedNotification as String) {
                watcher.checkElementImmediately(element)
            } else {
                watcher.checkNowAsync()
            }
        }
        guard AXObserverCreate(finder.processIdentifier, callback, &observer) == .success,
              let obs = observer
        else {
            return
        }

        let finderEl = AXUIElementCreateApplication(finder.processIdentifier)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for notif in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXUIElementDestroyedNotification] {
            AXObserverAddNotification(obs, finderEl, notif as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        finderObserver = obs
        observedFinderPID = finder.processIdentifier
    }

    private func detachFinderObserver() {
        if let obs = finderObserver {
            if let win = observedAlertWindow {
                AXObserverRemoveNotification(obs, win, kAXUIElementDestroyedNotification as CFString)
                observedAlertWindow = nil
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
            finderObserver = nil
            observedFinderPID = 0
        }
    }

    private func watchAlertWindowDestruction(_ alertWindow: AXUIElement) {
        if let obs = finderObserver {
            if let prev = observedAlertWindow {
                AXObserverRemoveNotification(obs, prev, kAXUIElementDestroyedNotification as CFString)
            }
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            AXObserverAddNotification(obs, alertWindow, kAXUIElementDestroyedNotification as CFString, refcon)
            observedAlertWindow = alertWindow
        }

        visibleWatchTimer?.cancel()
        let win = alertWindow
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
        timer.setEventHandler { [weak self] in
            var posVal: CFTypeRef?
            let alive = AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posVal) == .success
            if !alive {
                Task { @MainActor [weak self] in
                    self?.visibleWatchTimer?.cancel()
                    self?.visibleWatchTimer = nil
                    self?.dismissedAlertKey = nil
                    if self?.panel != nil && self?.isHiding == false {
                        self?.hidePanel(animated: true)
                    }
                }
            }
        }
        timer.resume()
        visibleWatchTimer = timer
    }

    nonisolated private func checkElementImmediately(_ element: AXUIElement) {
        if let alert = Self.matchAlert(in: element, fallbackWindow: element) {
            Task { @MainActor [weak self] in
                self?.handleTick(trusted: true, detected: alert)
            }
            return
        }
        checkNowAsync()
    }

    nonisolated private func checkNowAsync() {
        let acquired = checkInFlightLock.withLock { inFlight -> Bool in
            if inFlight { return false }
            inFlight = true
            return true
        }
        guard acquired else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer {
                self?.checkInFlightLock.withLock { $0 = false }
            }
            let trusted = AXIsProcessTrusted()
            let detected = trusted ? Self.detectOpenAppAlert() : nil
            Task { @MainActor [weak self] in
                self?.handleTick(trusted: trusted, detected: detected)
            }
        }
    }

    struct DetectedAlert: @unchecked Sendable {
        let appName: String
        let frame: CGRect
        let window: AXUIElement
        let key: String
    }

    nonisolated static func shouldPollForAlerts(frontmostBundleID: String?, hasVisiblePanel: Bool) -> Bool {
        if hasVisiblePanel { return true }
        guard let bid = frontmostBundleID else { return false }
        return alertOwnerBundles.contains(bid)
    }

    nonisolated static func candidateAlertPIDs(
        runningApps: [(pid: pid_t, bundleID: String?)],
        ownPID: pid_t
    ) -> [pid_t] {
        var candidatePIDs: [pid_t] = []
        var seenPIDs: Set<pid_t> = [ownPID]
        for app in runningApps {
            guard app.pid > 0,
                  !seenPIDs.contains(app.pid),
                  let bid = app.bundleID,
                  alertOwnerBundles.contains(bid)
            else { continue }
            seenPIDs.insert(app.pid)
            candidatePIDs.append(app.pid)
        }
        return candidatePIDs
    }

    nonisolated static func detectOpenAppAlert(ownPID: pid_t = ProcessInfo.processInfo.processIdentifier) -> DetectedAlert? {
        let runningApps = NSWorkspace.shared.runningApplications.map {
            (pid: $0.processIdentifier, bundleID: $0.bundleIdentifier)
        }
        let candidatePIDs = candidateAlertPIDs(runningApps: runningApps, ownPID: ownPID)

        for pid in candidatePIDs {
            let appEl = AXUIElementCreateApplication(pid)
            var candidateWindows: [AXUIElement] = []

            var focusedVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedVal) == .success,
               let focusedWin = focusedVal {
                candidateWindows.append(focusedWin as! AXUIElement)
            }

            var windowsVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsVal) == .success,
               let windows = windowsVal as? [AXUIElement] {
                for win in windows where !candidateWindows.contains(where: { CFEqual($0, win) }) {
                    candidateWindows.append(win)
                }
            }

            for win in candidateWindows {
                var sheetsVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, "AXSheets" as CFString, &sheetsVal) == .success,
                   let sheets = sheetsVal as? [AXUIElement] {
                    for sheet in sheets {
                        if let alert = matchAlert(in: sheet, fallbackWindow: win) {
                            return alert
                        }
                    }
                }

                guard let frame = windowFrame(of: win), frame.width <= 820 && frame.height <= 550 else {
                    continue
                }
                if let alert = matchAlert(in: win, fallbackWindow: win) {
                    return alert
                }
            }
        }
        return nil
    }

    private nonisolated static func matchAlert(in element: AXUIElement, fallbackWindow: AXUIElement) -> DetectedAlert? {
        guard let appName = findOpenAppName(in: element, maxDepth: 6),
              let frame = windowFrame(of: element) ?? windowFrame(of: fallbackWindow)
        else {
            return nil
        }
        let key = "\(appName)@\(Int(frame.origin.x)),\(Int(frame.origin.y))"
        return DetectedAlert(appName: appName, frame: frame, window: element, key: key)
    }

    private nonisolated static func findOpenAppName(in element: AXUIElement, maxDepth: Int) -> String? {
        guard maxDepth >= 0 else { return nil }

        for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            var val: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attr as CFString, &val) == .success,
               let str = val as? String, str.count >= 12,
               let appName = extractOpenAppName(from: str) {
                return appName
            }
        }

        var childrenVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenVal) == .success,
           let children = childrenVal as? [AXUIElement] {
            for child in children {
                if let appName = findOpenAppName(in: child, maxDepth: maxDepth - 1) {
                    return appName
                }
            }
        }
        return nil
    }

    nonisolated static func extractOpenAppName(from rawText: String) -> String? {
        let normalized = rawText
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for regex in openAppPatterns {
            if let match = regex.firstMatch(in: normalized, options: [], range: range),
               let nameRange = Range(match.range(at: 1), in: normalized) {
                let name = String(normalized[nameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    return name
                }
            }
        }
        return nil
    }

    private nonisolated static func windowFrame(of window: AXUIElement) -> CGRect? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posAX = posVal, let sizeAX = sizeVal
        else {
            return nil
        }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posAX as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeAX as! AXValue, .cgSize, &size),
              size.width > 50, size.height > 30
        else {
            return nil
        }
        return CGRect(origin: pos, size: size)
    }

    private func handleTick(trusted: Bool, detected: DetectedAlert?) {
        guard isEnabled else {
            hidePanel(animated: false)
            return
        }
        if trusted {
            attachFinderObserverIfNeeded()
        }

        guard let alert = detected else {
            dismissedAlertKey = nil
            if panel != nil && !isHiding {
                hidePanel(animated: true)
            }
            return
        }
        if dismissedAlertKey == alert.key {
            return
        }
        let finderIsFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
        currentAlertWindow = alert.window
        if currentAppName != alert.appName || panel == nil || isHiding {
            showPanel(appName: alert.appName, finderAXFrame: alert.frame, alertKey: alert.key, visibleImmediately: finderIsFront)
            watchAlertWindowDestruction(alert.window)
        } else {
            repositionPanel(finderAXFrame: alert.frame)
            if finderIsFront && panel?.isVisible == false {
                panel?.orderFrontRegardless()
            } else if !finderIsFront && panel?.isVisible == true {
                panel?.orderOut(nil)
            }
        }
    }

    private func showPanel(
        appName: String,
        finderAXFrame: CGRect,
        alertKey: String,
        visibleImmediately: Bool
    ) {
        hidePanel(animated: false)
        currentAppName = appName
        isHiding = false

        let contentView = QuitAndDeleteCompanionView(
            appName: appName,
            onQuitAndDelete: { [weak self] in
                guard let self else { return }
                self.dismissedAlertKey = alertKey
                self.dismissFinderAlert()
                self.hidePanel(animated: true)
                Task {
                    await Self.forceQuitAndDeleteApp(named: appName)
                }
            }
        )

        let hosting = FirstMouseHostingView(rootView: contentView)
        let panelWidth = max(finderAXFrame.width, 260)
        let panelHeight: CGFloat = 54

        let p = FloatingCompanionPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.animationBehavior = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .none : .alertPanel
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = hosting
        p.alphaValue = 1

        self.panel = p
        repositionPanel(finderAXFrame: finderAXFrame)
        if visibleImmediately {
            p.orderFrontRegardless()
        }
    }

    private func repositionPanel(finderAXFrame: CGRect) {
        guard let p = panel else { return }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900
        let panelSize = p.frame.size
        let x = finderAXFrame.origin.x + (finderAXFrame.width - panelSize.width) / 2.0
        let finderBottomAppKit = primaryHeight - (finderAXFrame.origin.y + finderAXFrame.height)
        let y = max(12, finderBottomAppKit - panelSize.height - 10)
        p.setFrame(NSRect(x: x, y: y, width: panelSize.width, height: panelSize.height), display: true)
    }

    private func dismissFinderAlert() {
        guard let win = currentAlertWindow else { return }
        if let okButton = Self.findButton(in: win, titles: ["OK", "Cancel"], maxDepth: 8) {
            AXUIElementPerformAction(okButton, kAXPressAction as CFString)
        }
    }

    private nonisolated static func findButton(in element: AXUIElement, titles: [String], maxDepth: Int) -> AXUIElement? {
        guard maxDepth >= 0 else { return nil }
        var roleVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleVal) == .success,
           let role = roleVal as? String,
           role == (kAXButtonRole as String) {
            var titleVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleVal) == .success,
               let title = titleVal as? String,
               titles.contains(title) {
                return element
            }
        }
        var childrenVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenVal) == .success,
           let children = childrenVal as? [AXUIElement] {
            for child in children {
                if let found = findButton(in: child, titles: titles, maxDepth: maxDepth - 1) {
                    return found
                }
            }
        }
        return nil
    }

    private func hidePanel(animated: Bool) {
        visibleWatchTimer?.cancel()
        visibleWatchTimer = nil
        if let obs = finderObserver, let win = observedAlertWindow {
            AXObserverRemoveNotification(obs, win, kAXUIElementDestroyedNotification as CFString)
            observedAlertWindow = nil
        }

        guard let p = panel else {
            currentAppName = nil
            currentAlertWindow = nil
            isHiding = false
            return
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        p.animationBehavior = (!animated || reduceMotion) ? .none : .utilityWindow
        p.orderOut(nil)
        panel = nil
        currentAppName = nil
        currentAlertWindow = nil
        isHiding = false
    }

    // MARK: - Standalone Quit & Move to Trash

    private static func forceQuitAndDeleteApp(named appName: String) async {
        let lowerTarget = appName.lowercased()
        let strippedTarget = lowerTarget.hasSuffix(".app") ? String(lowerTarget.dropLast(4)) : lowerTarget

        var bundlePath: String?
        let running = NSWorkspace.shared.runningApplications.filter { app in
            let loc = (app.localizedName ?? "").lowercased()
            let urlStem = (app.bundleURL?.deletingPathExtension().lastPathComponent ?? "").lowercased()
            return loc == strippedTarget || urlStem == strippedTarget
        }
        for app in running {
            if bundlePath == nil, let url = app.bundleURL, url.pathExtension.lowercased() == "app" {
                bundlePath = url.path
            }
            _ = app.terminate()
        }

        if !running.isEmpty {
            try? await Task.sleep(nanoseconds: 900_000_000)
            for app in running where !app.isTerminated {
                _ = app.forceTerminate()
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }

        if bundlePath == nil {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let fileName = appName.lowercased().hasSuffix(".app") ? appName : "\(appName).app"
            let candidates = ["/Applications/\(fileName)", "\(home)/Applications/\(fileName)"]
            bundlePath = candidates.first { FileManager.default.fileExists(atPath: $0) }
        }

        guard let resolvedPath = bundlePath, FileManager.default.fileExists(atPath: resolvedPath) else {
            logger.warning("Could not locate app bundle for \(appName, privacy: .public)")
            return
        }

        let appURL = URL(fileURLWithPath: resolvedPath)
        var trashed: Bool = await withCheckedContinuation { continuation in
            NSWorkspace.shared.recycle([appURL]) { _, error in
                continuation.resume(returning: error == nil)
            }
        }
        if !trashed {
            trashed = await trashViaFinderPrompt(resolvedPath)
        }
        if !trashed {
            logger.warning("Failed to move \(resolvedPath, privacy: .public) to Trash")
        }
    }

    private nonisolated static func trashViaFinderPrompt(_ path: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = [
                    "-e", "on run argv",
                    "-e", "tell application \"Finder\" to delete (POSIX file (item 1 of argv) as alias)",
                    "-e", "end run",
                    path,
                ]
                proc.standardOutput = Pipe()
                proc.standardError = Pipe()
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    continuation.resume(returning: !FileManager.default.fileExists(atPath: path))
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }
}

private struct QuitAndDeleteCompanionView: View {
    let appName: String
    let onQuitAndDelete: () -> Void

    var body: some View {
        cardContent
            .accessibilityLabel("Quit and delete \(appName)")
    }

    @ViewBuilder
    private var cardContent: some View {
        let button = Button(role: .destructive, action: onQuitAndDelete) {
            Text("Quit & Delete")
                .foregroundStyle(Color(nsColor: .systemRed))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .padding(12)

        if #available(macOS 26.0, *) {
            button
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        } else {
            button
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.primary.opacity(0.14), lineWidth: 0.75)
                )
        }
    }
}
