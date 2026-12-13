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

    private var isChecking = false
    private var lastSilentCheck: Date?
    private static let silentCheckCooldown: TimeInterval = 6 * 3600

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    func check(silent: Bool = false) {
        if isChecking { return }
        if silent, let last = lastSilentCheck,
            Date().timeIntervalSince(last) < Self.silentCheckCooldown
        {
            return
        }
        isChecking = true
        if silent {
            lastSilentCheck = Date()
        } else {
            state = .checking
        }

        Task {
            defer { isChecking = false }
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

    /// Runs a one-shot ephemeral URLSession and immediately invalidates it so zero
    /// CFNetwork/URLCache memory or threads stay resident between update checks.
    private func performOneShot(_ request: URLRequest, bypassProxy: Bool) async throws -> (Data, URLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 15
        if bypassProxy {
            config.connectionProxyDictionary = [:]
        }
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await performOneShot(request, bypassProxy: false)
        } catch {
            return try await performOneShot(request, bypassProxy: true)
        }
    }

    private func fetchLatestRelease() async throws -> ReleaseInfo? {
        guard let url = URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AgentRTL/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await perform(request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 404 { return nil }
            if http.statusCode == 403 || http.statusCode == 429 {
                return try await fetchLatestReleaseFromWeb()
            }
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

    private func fetchLatestReleaseFromWeb() async throws -> ReleaseInfo? {
        guard let url = URL(string: "https://github.com/\(Self.repo)/releases/latest") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("AgentRTL/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (_, response) = try await perform(request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 404 { return nil }
            guard (200...299).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
        }

        guard let finalURL = response.url,
            let range = finalURL.path.range(of: "/releases/tag/")
        else { return nil }

        let tag = String(finalURL.path[range.upperBound...])
        let cleanVersion = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV /"))
        guard !cleanVersion.isEmpty else { return nil }

        let dmgURL =
            URL(string: "https://github.com/\(Self.repo)/releases/download/\(tag)/AgentRTL.dmg")
            ?? finalURL
        return ReleaseInfo(
            version: cleanVersion,
            downloadURL: dmgURL,
            releasePageURL: finalURL,
            notes: ""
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
