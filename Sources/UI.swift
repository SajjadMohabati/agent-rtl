import AppKit
import SwiftUI

struct AppSettings: Codable, Equatable {
    var fontFile: String = "Vazirmatn"
    var fontSize: Double = 15
}

@MainActor
final class Store: ObservableObject {
    @Published var apps: [TargetApp] = []
    @Published var enabled: Set<String> = [] {
        didSet { defaults.set(Array(enabled), forKey: "enabled") }
    }
    @Published var appSettings: [String: AppSettings] = [:] {
        didSet {
            saveSettings()
            rebuild()
        }
    }
    @Published var rtl: Bool = true {
        didSet {
            defaults.set(rtl, forKey: "rtl")
            rebuild()
        }
    }
    @Published var status: [String: String] = [:]
    @Published var busy = false
    @Published var showInfo = false

    private let defaults = UserDefaults.standard
    private var sources: [AppKind: String] = [:]
    private var icons: [String: NSImage] = [:]
    private var timer: Timer?

    init() {
        refreshApps()
        let saved = Set(defaults.stringArray(forKey: "enabled") ?? [])
        let validIDs = Set(apps.filter(\.isInstalled).map(\.id))
        enabled = saved.intersection(validIDs)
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
        rebuild()
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(appSettings) {
            defaults.set(data, forKey: "appSettings")
        }
    }

    func settings(for app: TargetApp) -> AppSettings {
        appSettings[app.id] ?? AppSettings()
    }

    func fontBinding(for app: TargetApp) -> Binding<String> {
        Binding(
            get: { self.settings(for: app).fontFile },
            set: { newValue in
                var current = self.settings(for: app)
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
                current.fontSize = newValue
                self.appSettings[app.id] = current
            }
        )
    }

    func refreshApps() {
        apps = Engine.discover()
        var loaded: [String: NSImage] = [:]
        for app in apps {
            if let img = Engine.icon(for: app) {
                loaded[app.id] = img
            }
        }
        icons = loaded
    }

    func icon(for app: TargetApp) -> NSImage? {
        icons[app.id]
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
    }

    private func rebuild() {
        var map: [AppKind: String] = [:]
        for kind in AppKind.allCases {
            let cfg = appSettings[kind.rawValue] ?? AppSettings()
            map[kind] = Engine.source(for: kind, font: cfg.fontFile, size: cfg.fontSize, rtl: rtl)
        }
        sources = map
    }

    func set(enabled on: Bool, app: TargetApp) {
        guard app.isInstalled else { return }
        if on {
            enabled.insert(app.id)
        } else {
            enabled.remove(app.id)
            status[app.id] = nil
        }
    }

    var activeEnabledApps: [TargetApp] {
        apps.filter { $0.isInstalled && enabled.contains($0.id) }
    }

    func tick() async {
        for app in activeEnabledApps {
            guard Engine.isRunning(app) else {
                status[app.id] = "بسته — «اعمال و اجرا» را بزن"
                continue
            }
            let targets = await Engine.targets(port: app.port)
            guard !targets.isEmpty else {
                status[app.id] = "بدون پورت دیباگ — یک‌بار ری‌استارت لازم است"
                continue
            }
            guard let source = sources[app.kind] else { continue }
            var marked = 0
            for target in targets {
                if let count = try? await Engine.inject(ws: target.ws, source: source) {
                    marked += count
                }
            }
            status[app.id] = marked > 0 ? "فعال — \(marked) بلوک متن" : "در انتظار محتوا"
        }
    }

    func apply() {
        guard !busy else { return }
        busy = true
        Task {
            for app in activeEnabledApps {
                status[app.id] = "در حال آماده‌سازی…"
                if Engine.isRunning(app) {
                    if (await Engine.targets(port: app.port)).isEmpty {
                        status[app.id] = "ری‌استارت…"
                        let ok = await Engine.restart(app)
                        if !ok { status[app.id] = "پورت دیباگ بالا نیامد" }
                    }
                } else {
                    Engine.launch(app)
                    try? await Task.sleep(nanoseconds: 800_000_000)
                }
            }
            await tick()
            busy = false
        }
    }

    func restart(_ app: TargetApp) {
        guard !busy, app.isInstalled else { return }
        busy = true
        status[app.id] = "ری‌استارت…"
        Task {
            let ok = await Engine.restart(app)
            status[app.id] = ok ? "آماده — در حال تزریق…" : "پورت دیباگ بالا نیامد"
            await tick()
            busy = false
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var store: Store
    @StateObject private var updater = Updater()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if case .available(let release) = updater.state {
                updateBanner(release)
            }

            VStack(spacing: 0) {
                ForEach(Array(store.apps.enumerated()), id: \.element.id) { index, app in
                    row(app)
                    if index < store.apps.count - 1 {
                        Divider()
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))

            Toggle("راست‌چین (RTL)", isOn: $store.rtl)

            HStack {
                Button(store.busy ? "در حال کار…" : "اعمال و اجرا") {
                    store.apply()
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.busy || store.activeEnabledApps.isEmpty)

                Spacer()

                updateFooterStatus
            }
        }
        .padding(16)
        .frame(width: 500)
        .task {
            store.start()
            updater.check(silent: true)
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Agent RTL").font(.title2).bold()
                    Text("v\(updater.currentVersion)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                }
                Text("راست‌چین‌سازی و تنظیم اختصاصی فونت فارسی برای Antigravity و Claude")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 8) {
                Button {
                    updater.check(silent: false)
                } label: {
                    Image(systemName: "arrow.down.circle")
                }
                .buttonStyle(.borderless)
                .help("بررسی نسخه جدید")

                Button {
                    store.refreshApps()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("بررسی مجدد اپ‌های نصب‌شده")

                Button {
                    store.showInfo.toggle()
                } label: {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.borderless)
                .help("درباره Agent RTL")
                .popover(isPresented: $store.showInfo, arrowEdge: .bottom) {
                    infoPopover
                }
            }
        }
    }

    private var infoPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Agent RTL")
                    .font(.headline)
                Text("v\(updater.currentVersion)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.12)))
            }

            Divider()

            HStack(spacing: 4) {
                Text("ساخته شده توسط")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Link(
                    "SajjadMohabati",
                    destination: URL(string: "https://github.com/SajjadMohabati")!
                )
                .font(.caption.weight(.medium))
            }

            Link(
                "github.com/SajjadMohabati/agent-rtl",
                destination: URL(string: "https://github.com/SajjadMohabati/agent-rtl")!
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .fixedSize()
        .environment(\.layoutDirection, .rightToLeft)
    }

    private func updateBanner(_ release: ReleaseInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(.blue)

            VStack(alignment: .leading, spacing: 1) {
                Text("نسخه جدید v\(release.version) منتشر شد!")
                    .font(.caption.weight(.semibold))
                Text("برای دریافت آخرین بهبودها، نسخه جدید را دانلود کنید.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("دانلود") {
                updater.openDownload(release)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button {
                updater.dismiss(release)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.blue.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.blue.opacity(0.25)))
    }

    @ViewBuilder
    private var updateFooterStatus: some View {
        switch updater.state {
        case .checking:
            Text("در حال بررسی آپدیت…")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .upToDate:
            Text("آخرین نسخه نصب است (v\(updater.currentVersion))")
                .font(.caption2)
                .foregroundStyle(.green)
        case .failed:
            Text("خطا در بررسی آپدیت")
                .font(.caption2)
                .foregroundStyle(.orange)
        default:
            Text(
                store.activeEnabledApps.isEmpty
                    ? "یک یا چند اپ نصب‌شده را انتخاب کن"
                    : "تغییر فونت و اندازه به‌صورت آنی اعمال می‌شود"
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func row(_ app: TargetApp) -> some View {
        let cfg = store.settings(for: app)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { app.isInstalled && store.enabled.contains(app.id) },
                        set: { store.set(enabled: $0, app: app) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
                .disabled(!app.isInstalled)

                appIcon(app)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(app.isInstalled ? .primary : .secondary)

                        installBadge(installed: app.isInstalled)
                    }

                    Text(subtitle(for: app))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if app.isInstalled && store.status[app.id]?.hasPrefix("بدون پورت") == true {
                    Button("ری‌استارت") { store.restart(app) }
                        .buttonStyle(.link)
                        .disabled(store.busy)
                }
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
                .frame(width: 118)

                Slider(value: store.sizeBinding(for: app), in: 11...24, step: 1)
                    .disabled(cfg.fontFile.isEmpty)

                Text("\(Int(cfg.fontSize))px")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(cfg.fontFile.isEmpty ? .tertiary : .secondary)
                    .frame(width: 34, alignment: .trailing)
            }
            .padding(.leading, 26)
            .disabled(!app.isInstalled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .opacity(app.isInstalled ? 1.0 : 0.65)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func appIcon(_ app: TargetApp) -> some View {
        if let nsImage = store.icon(for: app) {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 30, height: 30)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.secondary.opacity(0.15))
                Image(systemName: app.kind.fallbackSymbol)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 30, height: 30)
        }
    }

    private func installBadge(installed: Bool) -> some View {
        Text(installed ? "نصب‌شده" : "نصب نشده")
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(
                    installed ? Color.green.opacity(0.15) : Color.secondary.opacity(0.15)
                )
            )
            .foregroundStyle(installed ? Color.green : Color.secondary)
    }

    private func subtitle(for app: TargetApp) -> String {
        if !app.isInstalled {
            return "روی این دستگاه نصب نیست"
        }
        return store.status[app.id] ?? "غیرفعال"
    }
}
