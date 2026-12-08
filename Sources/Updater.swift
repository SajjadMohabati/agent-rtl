import AppKit
import Foundation

struct ReleaseInfo: Equatable {
    let version: String
    let downloadURL: URL
    let releasePageURL: URL
    let notes: String
}

@MainActor
final class Updater: ObservableObject {
    static let repo = "SajjadMohabati/agent-rtl"

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(ReleaseInfo)
        case failed
    }

    @Published var state: State = .idle
    @Published var dismissedVersion: String?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    func check(silent: Bool = false) {
        if !silent { state = .checking }
        Task {
            do {
                guard let release = try await fetchLatestRelease() else {
                    if !silent { state = .upToDate }
                    return
                }
                if Self.isNewer(release.version, than: currentVersion) {
                    if !silent || dismissedVersion != release.version {
                        dismissedVersion = nil
                        state = .available(release)
                    }
                } else if !silent {
                    state = .upToDate
                }
            } catch {
                if !silent { state = .failed }
            }
        }
    }

    func openDownload(_ release: ReleaseInfo) {
        NSWorkspace.shared.open(release.downloadURL)
    }

    func dismiss(_ release: ReleaseInfo) {
        dismissedVersion = release.version
        state = .idle
    }

    private func fetchLatestRelease() async throws -> ReleaseInfo? {
        guard let url = URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AgentRTL/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 404 { return nil }
            guard (200...299).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tag = json["tag_name"] as? String,
            let htmlString = json["html_url"] as? String,
            let htmlURL = URL(string: htmlString)
        else { return nil }

        let cleanVersion = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        var downloadURL = htmlURL

        if let assets = json["assets"] as? [[String: Any]] {
            if let dmg = assets.first(where: {
                ($0["name"] as? String)?.lowercased().hasSuffix(".dmg") == true
            }), let urlStr = dmg["browser_download_url"] as? String, let assetURL = URL(string: urlStr) {
                downloadURL = assetURL
            }
        }

        let notes = (json["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ReleaseInfo(
            version: cleanVersion,
            downloadURL: downloadURL,
            releasePageURL: htmlURL,
            notes: notes
        )
    }

    static func isNewer(_ remote: String, than local: String) -> Bool {
        let r = remote.split(separator: ".").map { Int($0) ?? 0 }
        let l = local.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(r.count, l.count)
        for i in 0..<count {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }
}
