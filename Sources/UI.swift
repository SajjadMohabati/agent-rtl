import AppKit
import SwiftUI

// MARK: - Monochrome Menu Bar Template Icon

enum MenuBarIcon {
    static let templateImage: NSImage = {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setFill()
            NSColor.black.setStroke()

            let rightX: CGFloat = 15.2
            let barH: CGFloat = 1.4
            let radius: CGFloat = barH / 2

            func drawBar(y: CGFloat, width: CGFloat) {
                let rect = NSRect(x: rightX - width, y: y, width: width, height: barH)
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            }

            // Three crisp right-aligned bars
            drawBar(y: 12.8, width: 12.2)
            drawBar(y: 9.8, width: 8.8)
            drawBar(y: 6.8, width: 5.6)

            // Refined leftward RTL arrow at bottom
            let arrowY: CGFloat = 3.8
            let startX: CGFloat = rightX - 0.7
            let endX: CGFloat = 3.2
            let head: CGFloat = 2.1

            let shaft = NSBezierPath()
            shaft.lineWidth = 1.4
            shaft.lineCapStyle = .round
            shaft.lineJoinStyle = .round
            shaft.move(to: NSPoint(x: startX, y: arrowY))
            shaft.line(to: NSPoint(x: endX, y: arrowY))
            shaft.stroke()

            let arrowHead = NSBezierPath()
            arrowHead.lineWidth = 1.4
            arrowHead.lineCapStyle = .round
            arrowHead.lineJoinStyle = .round
            arrowHead.move(to: NSPoint(x: endX + head, y: arrowY + head))
            arrowHead.line(to: NSPoint(x: endX, y: arrowY))
            arrowHead.line(to: NSPoint(x: endX + head, y: arrowY - head))
            arrowHead.stroke()

            return true
        }
        image.isTemplate = true
        return image
    }()
}

// MARK: - Settings & Store

struct AppSettings: Codable, Equatable {
    var fontFile: String = "Vazirmatn"
    var fontSize: Double = 15
}

@MainActor
final class Store: ObservableObject {
    @Published var apps: [TargetApp] = []
    @Published var enabled: Set<String> = [] {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(Array(enabled), forKey: "enabled")
        }
    }
    @Published var appSettings: [String: AppSettings] = [:] {
        didSet {
            guard appSettings != oldValue else { return }
            scheduleSettingsApply()
        }
    }
    @Published var rtl: Bool = true {
        didSet {
            guard rtl != oldValue else { return }
            defaults.set(rtl, forKey: "rtl")
            invalidateSources()
            triggerTick(forceProbe: false)
        }
    }
    @Published var status: [String: String] = [:]
    @Published var busy = false
    @Published var busyAppIDs: Set<String> = []

    private let defaults = UserDefaults.standard
    private var sources: [AppKind: (hash: String, source: String)] = [:]
    private var icons: [String: NSImage] = [:]

    // Persistent event-driven browser CDP sessions (zero polling once connected).
    private var sessions: [String: CDPBrowserSession] = [:]
    private var sessionConnecting: Set<String> = []
    private var appliedHashByTarget: [String: String] = [:]
    private var countByTarget: [String: Int] = [:]
    private var lastProbeByTarget: [String: Date] = [:]
    private var appIDByTarget: [String: String] = [:]

    private var timer: Timer?
    private var timerInterval: TimeInterval = 0
    private var settingsDebounceTask: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appNapActivity: NSObjectProtocol?

    private var isTicking = false
    private var pendingTick = false
    private var pendingForceProbe = false
    private var autoRestartAttempted: Set<String> = []
    private var lastFailedRestart: Set<String> = []

    private static let probeInterval: TimeInterval = 15.0
    private static let healthyPollInterval: TimeInterval = 5.0
    private static let waitingPollInterval: TimeInterval = 4.0

    init() {
        refreshApps()
        let validIDs = Set(apps.filter(\.isInstalled).map(\.id))
        if defaults.object(forKey: "enabled") == nil {
            enabled = validIDs
        } else {
            let saved = Set(defaults.stringArray(forKey: "enabled") ?? [])
            enabled = saved.intersection(validIDs)
        }
        rtl = defaults.object(forKey: "rtl") as? Bool ?? true

        if let data = defaults.data(forKey: "appSettings"),
            let decoded = try? JSONDecoder().decode([String: AppSettings].self, from: data)
        {
            appSettings = decoded
        } else {
            let legacyFont = defaults.string(forKey: "font") ?? "Vazirmatn"
            let legacySize = defaults.object(forKey: "size") as? Double ?? 15
            var initial: [String: AppSettings] = [:]
            for kind in AppKind.allCases {
                initial[kind.rawValue] = AppSettings(fontFile: legacyFont, fontSize: legacySize)
            }
            appSettings = initial
        }

        if !CommandLine.arguments.contains("--check") {
            installWorkspaceObservers()
            start()
        }
    }

    deinit {
        timer?.invalidate()
        settingsDebounceTask?.cancel()
        if let token = appNapActivity {
            ProcessInfo.processInfo.endActivity(token)
        }
        for session in sessions.values {
            session.stop()
        }
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
    }

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let watchedBundleIDs = Set(AppKind.allCases.map(\.bundleID))

        let launchObs = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard
                let runningApp = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                let bid = runningApp.bundleIdentifier,
                watchedBundleIDs.contains(bid)
            else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.triggerTick(forceProbe: false)
                if let app = self.activeEnabledApps.first(where: { $0.bundleID == bid }) {
                    self.autoAttachIfNeeded(for: [app], initialDelayNs: 1_500_000_000)
                }
            }
        }

        let termObs = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard
                let runningApp = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                let bid = runningApp.bundleIdentifier,
                let kind = AppKind.allCases.first(where: { $0.bundleID == bid })
            else { return }
            Task { @MainActor [weak self] in
                self?.handleAppTerminated(kind)
            }
        }

        workspaceObservers = [launchObs, termObs]
    }

    private func stopSession(forAppID appID: String) {
        sessionConnecting.remove(appID)
        if let session = sessions.removeValue(forKey: appID) {
            session.stop()
        }
    }

    private func handleAppTerminated(_ kind: AppKind) {
        stopSession(forAppID: kind.rawValue)
        clearTargetState(forAppID: kind.rawValue)
        autoRestartAttempted.remove(kind.rawValue)
        lastFailedRestart.remove(kind.rawValue)
        if enabled.contains(kind.rawValue) {
            setStatus("بسته", for: kind.rawValue)
        }
        updatePollingSchedule()
    }

    private func scheduleSettingsApply() {
        settingsDebounceTask?.cancel()
        settingsDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self else { return }
            self.saveSettings()
            self.invalidateSources()
            self.triggerTick(forceProbe: false)
        }
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(appSettings) {
            defaults.set(data, forKey: "appSettings")
        }
    }

    private func invalidateSources() {
        sources.removeAll(keepingCapacity: true)
        let activeFonts = Set(
            activeEnabledApps.compactMap { app -> String? in
                let f = settings(for: app).fontFile
                return f.isEmpty ? nil : f
            }
        )
        Engine.pruneFontCache(keeping: activeFonts)

        // Push updated script/CSS immediately to all live persistent CDP sessions.
        for app in activeEnabledApps {
            if let session = sessions[app.id] {
                let compiled = compiledSource(for: app)
                session.update(hash: compiled.hash, source: compiled.source)
            }
        }
    }

    private func compiledSource(for app: TargetApp) -> (hash: String, source: String) {
        let cfg = settings(for: app)
        let hash = Engine.configHash(for: app.kind, font: cfg.fontFile, size: cfg.fontSize, rtl: rtl)
        if let cached = sources[app.kind], cached.hash == hash {
            return cached
        }
        let src = Engine.source(for: app.kind, font: cfg.fontFile, size: cfg.fontSize, rtl: rtl)
        let entry = (hash: hash, source: src)
        sources[app.kind] = entry
        return entry
    }

    private func setStatus(_ value: String?, for appID: String) {
        if status[appID] != value {
            status[appID] = value
        }
    }

    private func clearTargetState(forAppID appID: String) {
        let keys = appIDByTarget.compactMap { $0.value == appID ? $0.key : nil }
        for key in keys {
            appliedHashByTarget.removeValue(forKey: key)
            countByTarget.removeValue(forKey: key)
            lastProbeByTarget.removeValue(forKey: key)
            appIDByTarget.removeValue(forKey: key)
        }
    }

    func settings(for app: TargetApp) -> AppSettings {
        appSettings[app.id] ?? AppSettings()
    }

    func fontSummary(for app: TargetApp) -> String {
        let cfg = settings(for: app)
        guard !cfg.fontFile.isEmpty else { return "پیش‌فرض" }
        let label = Engine.fontOptions.first(where: { $0.file == cfg.fontFile })?.label ?? cfg.fontFile
        return "\(label) \(Int(cfg.fontSize))"
    }

    func fontBinding(for app: TargetApp) -> Binding<String> {
        Binding(
            get: { self.settings(for: app).fontFile },
            set: { newValue in
                var current = self.settings(for: app)
                guard current.fontFile != newValue else { return }
                current.fontFile = newValue
                self.appSettings[app.id] = current
            }
        )
    }

    func sizeBinding(for app: TargetApp) -> Binding<Double> {
        Binding(
            get: { self.settings(for: app).fontSize },
            set: { newValue in
                var current = self.settings(for: app)
                guard current.fontSize != newValue else { return }
                current.fontSize = newValue
                self.appSettings[app.id] = current
            }
        )
    }

    func refreshApps() {
        let discovered = Engine.discover()
        if discovered != apps {
            apps = discovered
        }
        for app in discovered where icons[app.id] == nil {
            if let img = Engine.icon(for: app) {
                icons[app.id] = img
            }
        }
    }

    func icon(for app: TargetApp) -> NSImage? {
        icons[app.id]
    }

    func isBusy(_ app: TargetApp) -> Bool {
        busy || busyAppIDs.contains(app.id)
    }

    var isAnyBusy: Bool {
        busy || !busyAppIDs.isEmpty
    }

    var activeAppCount: Int {
        activeEnabledApps.filter { status[$0.id]?.hasPrefix("فعال") == true }.count
    }

    func start() {
        triggerTick(forceProbe: false)
        autoAttachIfNeeded(for: activeEnabledApps.filter { Engine.isRunning($0) }, initialDelayNs: 0)
    }

    /// If an enabled app is running without a debug port (either at Agent RTL startup or launched
    /// later from Dock/Spotlight), automatically restart it once with `--remote-debugging-port`.
    private func autoAttachIfNeeded(for candidates: [TargetApp], initialDelayNs: UInt64) {
        guard !candidates.isEmpty else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            if initialDelayNs > 0 {
                try? await Task.sleep(nanoseconds: initialDelayNs)
            }
            for app in candidates {
                guard !self.isBusy(app),
                    !self.autoRestartAttempted.contains(app.id),
                    self.sessions[app.id] == nil
                else { continue }
                guard self.enabled.contains(app.id), Engine.isRunning(app) else { continue }

                var wsURL = await Engine.browserWebSocketURL(port: app.port)
                if wsURL == nil {
                    // Brief retry in case the app is mid-launch and still binding its DevTools port.
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    guard self.enabled.contains(app.id), Engine.isRunning(app) else { continue }
                    wsURL = await Engine.browserWebSocketURL(port: app.port)
                }

                guard wsURL == nil else {
                    self.triggerTick(forceProbe: false)
                    continue
                }
                self.autoRestartAttempted.insert(app.id)
                self.apply(app)
            }
        }
    }

    private func updateAppNapState() {
        let anyActive = activeEnabledApps.contains { Engine.isRunning($0) }
        if anyActive {
            if appNapActivity == nil {
                appNapActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep],
                    reason: "Keep persistent CDP RTL injection responsive for running target apps"
                )
            }
        } else if let token = appNapActivity {
            ProcessInfo.processInfo.endActivity(token)
            appNapActivity = nil
        }
    }

    private func updatePollingSchedule() {
        updateAppNapState()
        let enabledApps = activeEnabledApps
        let needsPolling = enabledApps.contains { app in
            Engine.isRunning(app) && sessions[app.id] == nil
        }

        // Zero timer wakeups when no enabled app needs connecting; persistent CDP sessions are event-driven.
        guard needsPolling else {
            timer?.invalidate()
            timer = nil
            timerInterval = 0
            return
        }

        let desired = Self.waitingPollInterval
        if timer != nil && timerInterval == desired { return }

        timer?.invalidate()
        timerInterval = desired
        let newTimer = Timer.scheduledTimer(withTimeInterval: desired, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.triggerTick(forceProbe: false)
            }
        }
        newTimer.tolerance = desired * 0.3
        timer = newTimer
    }

    func set(enabled on: Bool, app: TargetApp) {
        guard app.isInstalled else { return }
        if on {
            enabled.insert(app.id)
            triggerTick(forceProbe: false)
            if Engine.isRunning(app) {
                autoAttachIfNeeded(for: [app], initialDelayNs: 0)
            }
        } else {
            enabled.remove(app.id)
            stopSession(forAppID: app.id)
            clearTargetState(forAppID: app.id)
            sources.removeValue(forKey: app.kind)
            setStatus(nil, for: app.id)
            invalidateSources()
            updatePollingSchedule()
        }
    }

    var activeEnabledApps: [TargetApp] {
        apps.filter { $0.isInstalled && enabled.contains($0.id) }
    }

    func triggerTick(forceProbe: Bool = false) {
        if isTicking {
            pendingTick = true
            if forceProbe { pendingForceProbe = true }
            return
        }
        isTicking = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performTick(forceProbe: forceProbe)
            self.isTicking = false
            self.updatePollingSchedule()
            if self.pendingTick {
                let nextForce = self.pendingForceProbe
                self.pendingTick = false
                self.pendingForceProbe = false
                self.triggerTick(forceProbe: nextForce)
            }
        }
    }

    private func connectSession(for app: TargetApp, wsURL: String) {
        guard sessions[app.id] == nil, !sessionConnecting.contains(app.id) else { return }
        sessionConnecting.insert(app.id)
        let compiled = compiledSource(for: app)
        let appID = app.id

        let session = CDPBrowserSession(
            app: app.kind,
            port: app.port,
            wsURL: wsURL,
            hash: compiled.hash,
            source: compiled.source,
            onStatus: { [weak self] totalBlocks, activeTargets in
                Task { @MainActor [weak self] in
                    guard let self, self.enabled.contains(appID) else { return }
                    if activeTargets == 0 {
                        self.setStatus("در انتظار صفحه…", for: appID)
                    } else {
                        self.setStatus(
                            totalBlocks > 0 ? "فعال · \(totalBlocks) بلوک" : "فعال · در انتظار محتوا",
                            for: appID
                        )
                    }
                }
            },
            onDisconnect: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.sessionConnecting.remove(appID)
                    self.sessions.removeValue(forKey: appID)
                    if self.enabled.contains(appID) {
                        self.triggerTick(forceProbe: false)
                    } else {
                        self.updatePollingSchedule()
                    }
                }
            }
        )

        sessions[appID] = session
        sessionConnecting.remove(appID)
        lastFailedRestart.remove(appID)
        setStatus("متصل · در انتظار محتوا", for: appID)
        session.start()
        updatePollingSchedule()
    }

    private func performTick(forceProbe: Bool) async {
        for app in activeEnabledApps {
            guard !busyAppIDs.contains(app.id) else { continue }
            guard Engine.isRunning(app) else {
                stopSession(forAppID: app.id)
                clearTargetState(forAppID: app.id)
                setStatus("بسته", for: app.id)
                continue
            }

            if let existing = sessions[app.id] {
                if forceProbe {
                    let compiled = compiledSource(for: app)
                    existing.update(hash: compiled.hash, source: compiled.source)
                }
                continue
            }

            if let wsURL = await Engine.browserWebSocketURL(port: app.port) {
                connectSession(for: app, wsURL: wsURL)
                continue
            }

            if !lastFailedRestart.contains(app.id) {
                setStatus("نیاز به ری‌استارت", for: app.id)
            }
        }
    }

    /// Global apply & launch for all enabled installed apps.
    func apply() {
        guard !busy else { return }
        busy = true
        Task {
            for app in activeEnabledApps {
                await applySingle(app)
            }
            busy = false
            triggerTick(forceProbe: true)
        }
    }

    /// Individual apply & launch for a single app.
    func apply(_ app: TargetApp) {
        guard app.isInstalled, !isBusy(app) else { return }
        enabled.insert(app.id)
        busyAppIDs.insert(app.id)
        Task {
            await applySingle(app)
            busyAppIDs.remove(app.id)
            triggerTick(forceProbe: true)
        }
    }

    private func applySingle(_ app: TargetApp) async {
        clearTargetState(forAppID: app.id)
        lastFailedRestart.remove(app.id)
        setStatus("در حال آماده‌سازی…", for: app.id)
        if Engine.isRunning(app) {
            if await Engine.browserWebSocketURL(port: app.port) == nil {
                stopSession(forAppID: app.id)
                setStatus("در حال ری‌استارت…", for: app.id)
                let ok = await Engine.restart(app)
                if !ok {
                    lastFailedRestart.insert(app.id)
                    setStatus("پورت دیباگ بالا نیامد", for: app.id)
                }
            }
        } else {
            stopSession(forAppID: app.id)
            setStatus("در حال اجرا…", for: app.id)
            let launched = await Engine.launch(app)
            if !launched {
                lastFailedRestart.insert(app.id)
                setStatus("اجرای برنامه ناموفق بود", for: app.id)
                return
            }
            for _ in 0..<50 {
                try? await Task.sleep(nanoseconds: 300_000_000)
                if await Engine.browserWebSocketURL(port: app.port) != nil { break }
            }
        }
    }
}

// MARK: - Settings Modal Window Controller

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func show(store: Store, updater: Updater) {
        if let existing = window {
            existing.center()
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let rootView = SettingsModalView(onClose: { [weak self] in
            self?.close()
        })
        .environmentObject(store)
        .environmentObject(updater)
        .environment(\.layoutDirection, .rightToLeft)

        let hosting = NSHostingController(rootView: rootView)
        let win = NSPanel(contentViewController: hosting)
        win.title = "تنظیمات Agent RTL"
        win.styleMask = [.titled, .closable, .fullSizeContentView]
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.backgroundColor = .windowBackgroundColor
        win.delegate = self
        win.center()

        window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        // Release the hosting view hierarchy when Settings is closed to keep idle RAM minimal.
        window?.contentViewController = nil
        window = nil
    }
}

// MARK: - Minimal Design System Components

private struct MinimalCard: ViewModifier {
    var cornerRadius: CGFloat = 11
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.primary.opacity(0.075), lineWidth: 0.75)
            )
    }
}

private extension View {
    func minimalCard(cornerRadius: CGFloat = 11) -> some View {
        modifier(MinimalCard(cornerRadius: cornerRadius))
    }
}

/// Sleek monochrome pill switch matching DevNet's minimal aesthetic (no heavy blue fill).
private struct MinimalSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.8)) {
                isOn.toggle()
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? Color.primary.opacity(0.88) : Color.primary.opacity(0.14))
                    .frame(width: 30, height: 17)

                Circle()
                    .fill(isOn ? Color(nsColor: .windowBackgroundColor) : Color.primary.opacity(0.55))
                    .frame(width: 13, height: 13)
                    .padding(2)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isButton)
    }
}

private struct SubtleTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.65 : 1.0)
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Menu Bar Popover View

struct MenuBarView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var updater: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header

            if case .available(let release) = updater.state {
                updateBanner(release)
            }

            // Apps List Card
            VStack(spacing: 0) {
                ForEach(Array(store.apps.enumerated()), id: \.element.id) { index, app in
                    appRow(app)
                    if index < store.apps.count - 1 {
                        Divider().opacity(0.35).padding(.horizontal, 12)
                    }
                }
            }
            .minimalCard()

            // Two-Tile Quick Action Row (DevNet-inspired compact split cards)
            HStack(spacing: 8) {
                // Global Apply & Launch Tile
                Button {
                    store.apply()
                } label: {
                    HStack(spacing: 8) {
                        ZStack {
                            Circle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(width: 26, height: 26)
                            if store.busy {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.6)
                            } else {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                            }
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text(store.busy ? "در حال اجرا…" : "اعمال و اجرا")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text("همه اپ‌های فعال")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .minimalCard(cornerRadius: 10)
                }
                .buttonStyle(SubtleTileButtonStyle())
                .disabled(store.isAnyBusy || store.activeEnabledApps.isEmpty)
                .opacity((store.isAnyBusy || store.activeEnabledApps.isEmpty) ? 0.45 : 1.0)

                // RTL Master Toggle Tile
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.8)) {
                        store.rtl.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        ZStack {
                            Circle()
                                .fill(store.rtl ? Color.green.opacity(0.16) : Color.primary.opacity(0.08))
                                .frame(width: 26, height: 26)
                            Image(systemName: "text.alignright")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(store.rtl ? .green : .secondary)
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text("راست‌چین")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(store.rtl ? "فعال" : "خاموش")
                                .font(.system(size: 10))
                                .foregroundStyle(store.rtl ? .green : .secondary)
                        }

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .minimalCard(cornerRadius: 10)
                }
                .buttonStyle(SubtleTileButtonStyle())
            }

            // Footer Bar
            footerBar
        }
        .padding(12)
        .frame(width: 316)
        .task {
            store.refreshApps()
            store.triggerTick(forceProbe: true)
            updater.check(silent: true)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("Agent RTL")
                .font(.system(size: 14, weight: .bold))

            Spacer()

            HStack(spacing: 5) {
                Circle()
                    .fill(store.activeAppCount > 0 ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 6.5, height: 6.5)
                Text(store.activeAppCount > 0 ? "\(store.activeAppCount) فعال" : "آماده")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            Button {
                store.refreshApps()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(SubtleTileButtonStyle())
            .help("بررسی مجدد اپ‌های نصب‌شده")
        }
        .padding(.horizontal, 3)
        .padding(.bottom, 1)
    }

    private func appRow(_ app: TargetApp) -> some View {
        let isEnabled = app.isInstalled && store.enabled.contains(app.id)
        let appStatus = store.status[app.id]
        let needsRestart =
            appStatus == "نیاز به ری‌استارت"
            || appStatus == "پورت دیباگ بالا نیامد"
            || appStatus == "اجرای برنامه ناموفق بود"
        let isActive = appStatus?.hasPrefix("فعال") == true

        return HStack(spacing: 10) {
            appIcon(app)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(app.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(app.isInstalled ? .primary : .secondary)

                    if isEnabled && (isActive || needsRestart) {
                        Circle()
                            .fill(isActive ? Color.green : Color.orange)
                            .frame(width: 5.5, height: 5.5)
                    }
                }

                Text(rowSubtitle(for: app))
                    .font(.system(size: 10.5))
                    .foregroundStyle(needsRestart ? .orange : .secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if app.isInstalled {
                // Individual Apply & Launch button
                Button {
                    store.apply(app)
                } label: {
                    ZStack {
                        Circle()
                            .fill(
                                needsRestart
                                    ? Color.orange.opacity(0.14)
                                    : Color.primary.opacity(0.07)
                            )
                            .frame(width: 24, height: 24)

                        if store.busyAppIDs.contains(app.id) {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.55)
                        } else {
                            Image(systemName: needsRestart ? "arrow.clockwise" : "play.fill")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(needsRestart ? .orange : .secondary)
                        }
                    }
                }
                .buttonStyle(SubtleTileButtonStyle())
                .disabled(store.isBusy(app))
                .help(needsRestart ? "ری‌استارت و اعمال \(app.name)" : "اعمال و اجرای \(app.name)")

                MinimalSwitch(
                    isOn: Binding(
                        get: { isEnabled },
                        set: { store.set(enabled: $0, app: app) }
                    )
                )
            } else {
                Text("نصب نیست")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .opacity(app.isInstalled ? 1.0 : 0.55)
    }

    private func updateBanner(_ release: ReleaseInfo) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.blue)
                .frame(width: 6, height: 6)

            Text("نسخه v\(release.version) منتشر شد")
                .font(.system(size: 11, weight: .medium))

            Spacer()

            Button("دانلود") {
                updater.openDownload(release)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button {
                updater.dismiss(release)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.blue.opacity(0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.blue.opacity(0.22), lineWidth: 0.75)
        )
    }

    private var footerBar: some View {
        VStack(spacing: 7) {
            Divider().opacity(0.3)

            HStack {
                Button {
                    SettingsWindowController.shared.show(store: store, updater: updater)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11))
                        Text("تنظیمات")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(SubtleTileButtonStyle())

                Spacer()

                Button {
                    NSApp.terminate(nil)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "power")
                            .font(.system(size: 11))
                        Text("خروج")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(SubtleTileButtonStyle())
            }
            .padding(.horizontal, 3)

            HStack(spacing: 4) {
                Text("v\(updater.currentVersion)")
                Text("·")
                Text("ساخته شده توسط SajjadMohabati")
            }
            .font(.system(size: 9.5))
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func appIcon(_ app: TargetApp) -> some View {
        if let nsImage = store.icon(for: app) {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.secondary.opacity(0.14))
                Image(systemName: app.kind.fallbackSymbol)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 26, height: 26)
        }
    }

    private func rowSubtitle(for app: TargetApp) -> String {
        if !app.isInstalled { return "روی این دستگاه نصب نیست" }
        return store.status[app.id] ?? "غیرفعال"
    }
}

// MARK: - Settings Modal View

struct SettingsModalView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var updater: Updater
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 10) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 34, height: 34)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("تنظیمات Agent RTL")
                            .font(.system(size: 14.5, weight: .bold))
                        Text("v\(updater.currentVersion)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    Text("فونت اختصاصی، اندازه متن و به‌روزرسانی")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            // Font & Size Per App
            VStack(alignment: .leading, spacing: 6) {
                Text("فونت و اندازه متن")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)

                VStack(spacing: 0) {
                    ForEach(Array(store.apps.enumerated()), id: \.element.id) { index, app in
                        fontSettingsRow(app)
                        if index < store.apps.count - 1 {
                            Divider().opacity(0.35).padding(.horizontal, 12)
                        }
                    }
                }
                .minimalCard()
            }

            // Updates & About
            VStack(alignment: .leading, spacing: 6) {
                Text("به‌روزرسانی و درباره")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)

                VStack(spacing: 0) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("نسخه برنامه")
                                .font(.system(size: 12, weight: .medium))
                            updateStatusText
                        }

                        Spacer()

                        if case .available(let release) = updater.state {
                            Button("دانلود v\(release.version)") {
                                updater.openDownload(release)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        } else {
                            Button("بررسی آپدیت") {
                                updater.check(silent: false)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(updater.state == .checking)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)

                    Divider().opacity(0.35).padding(.horizontal, 12)

                    HStack(spacing: 4) {
                        Text("ساخته شده توسط")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Link(
                            "SajjadMohabati",
                            destination: URL(string: "https://github.com/SajjadMohabati")!
                        )
                        .font(.system(size: 11, weight: .medium))

                        Spacer()

                        Link(
                            "GitHub",
                            destination: URL(string: "https://github.com/SajjadMohabati/agent-rtl")!
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .minimalCard()
            }

            // Bottom row
            HStack {
                Text("تغییر فونت و اندازه به‌صورت آنی اعمال می‌شود")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("بستن") {
                    onClose()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 400)
    }

    private func fontSettingsRow(_ app: TargetApp) -> some View {
        let cfg = store.settings(for: app)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let nsImage = store.icon(for: app) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 22, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.secondary.opacity(0.14))
                        Image(systemName: app.kind.fallbackSymbol)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 22, height: 22)
                }

                Text(app.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(app.isInstalled ? .primary : .secondary)

                Text(app.isInstalled ? "نصب‌شده" : "نصب نشده")
                    .font(.system(size: 9.5, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule().fill(
                            app.isInstalled ? Color.green.opacity(0.14) : Color.secondary.opacity(0.14)
                        )
                    )
                    .foregroundStyle(app.isInstalled ? Color.green : Color.secondary)

                Spacer()
            }

            HStack(spacing: 10) {
                Picker("فونت", selection: store.fontBinding(for: app)) {
                    Text("بدون تغییر").tag("")
                    ForEach(Engine.fontOptions) { option in
                        Text(option.label).tag(option.file)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 112)

                Slider(value: store.sizeBinding(for: app), in: 11...24, step: 1)
                    .disabled(cfg.fontFile.isEmpty)

                Text("\(Int(cfg.fontSize))px")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(cfg.fontFile.isEmpty ? .tertiary : .secondary)
                    .frame(width: 32, alignment: .trailing)
            }
            .disabled(!app.isInstalled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .opacity(app.isInstalled ? 1.0 : 0.55)
    }

    @ViewBuilder
    private var updateStatusText: some View {
        switch updater.state {
        case .checking:
            Text("در حال بررسی آپدیت…")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        case .upToDate:
            Text("آخرین نسخه نصب است (v\(updater.currentVersion))")
                .font(.system(size: 10.5))
                .foregroundStyle(.green)
        case .available(let release):
            Text("نسخه جدید v\(release.version) آماده دانلود است")
                .font(.system(size: 10.5))
                .foregroundStyle(.blue)
        case .failed:
            Text("خطا در بررسی آپدیت")
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
        case .idle:
            Text("نسخه فعلی v\(updater.currentVersion)")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }
}
