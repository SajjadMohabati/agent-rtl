import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

@main
struct AgentRTLApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = Store()
    @StateObject private var updater = Updater()

    init() {
        // The one runnable check for the injection path: it drives exactly what the window drives,
        // against a live DevTools port, and exits non-zero when nothing got marked.
        //   AgentRTL --check 9222
        if let index = CommandLine.arguments.firstIndex(of: "--check") {
            let port =
                CommandLine.arguments.count > index + 1
                ? Int(CommandLine.arguments[index + 1]) ?? 9222 : 9222
            let appKind = AppKind.allCases.first { $0.port == port } ?? .antigravity
            let source = Engine.source(for: appKind, font: "Vazirmatn", size: 15, rtl: true)
            Task {
                let targets = await Engine.targets(port: port, app: appKind)
                guard !targets.isEmpty else {
                    print("FAIL no page target on port \(port)")
                    exit(1)
                }
                var total = 0
                for target in targets {
                    let marked = (try? await Engine.inject(ws: target.ws, source: source)) ?? -1
                    print("target \(target.ws) -> \(marked) blocks")
                    total += max(marked, 0)
                }
                print(total > 0 ? "OK marked \(total)" : "FAIL nothing matched")
                exit(total > 0 ? 0 : 1)
            }
            RunLoop.main.run()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environmentObject(store)
                .environmentObject(updater)
                .environment(\.layoutDirection, .rightToLeft)
        } label: {
            Image(nsImage: MenuBarIcon.templateImage)
                .accessibilityLabel("Agent RTL")
        }
        .menuBarExtraStyle(.window)
    }
}
