import AppKit
import Foundation
import Observation

/// Keeps the app up to date with the latest GitHub release, which the release workflow publishes as
/// PRReviewBar.zip whenever a version tag is pushed. Everything goes through `gh`, like the rest of the app.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()

    nonisolated static let repository = "dniklewicz/PRReviewBar"
    private nonisolated static let assetName = "PRReviewBar.zip"
    private static let checkInterval: Duration = .seconds(6 * 3600)

    struct Release: Equatable, Sendable {
        let tag: String
        let version: String
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(Release)
        case installing(Release)
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var lastChecked: Date?

    var installAutomatically: Bool = UserDefaults.standard.object(forKey: "installUpdatesAutomatically") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(installAutomatically, forKey: "installUpdatesAutomatically")
            if installAutomatically, availableRelease != nil {
                Task { await install() }
            }
        }
    }

    let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"

    var availableRelease: Release? {
        if case .available(let release) = state { release } else { nil }
    }

    var isInstalling: Bool {
        if case .installing = state { true } else { false }
    }

    /// Only an app bundle can replace itself; `swift run` starts a bare executable.
    var canUpdate: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    private init() {}

    func start() {
        guard canUpdate else { return }
        Task {
            // Let the first queue refresh and the network settle after login before asking GitHub.
            try? await Task.sleep(for: .seconds(30))
            while !Task.isCancelled {
                await check()
                try? await Task.sleep(for: Self.checkInterval)
            }
        }
    }

    func check() async {
        guard canUpdate else { return }
        switch state {
        case .checking, .installing: return
        default: break
        }
        state = .checking

        do {
            let release = try await Self.latestRelease()
            lastChecked = .now
            guard let release, Self.isVersion(release.version, newerThan: currentVersion) else {
                state = .upToDate
                return
            }
            state = .available(release)
            if installAutomatically {
                await install()
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func install() async {
        guard let release = availableRelease else { return }
        state = .installing(release)
        do {
            try await Self.replaceApp(at: Bundle.main.bundleURL, with: release)
            relaunch()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Opens the app again once this process has quit, from a shell that outlives it.
    private func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; open "$2""#,
            "sh", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path,
        ]
        do {
            try process.run()
            NSApplication.shared.terminate(nil)
        } catch {
            state = .failed("Installed, but couldn't relaunch: \(error.localizedDescription). Quit and open PRReviewBar again.")
        }
    }
}

// MARK: - Work off the main actor

private extension Updater {
    struct LatestRelease: Decodable {
        struct Asset: Decodable {
            let name: String
        }
        let tagName: String
        let assets: [Asset]
    }

    enum UpdateError: LocalizedError {
        case notWritable(String)
        case badDownload(String)

        var errorDescription: String? {
            switch self {
            case .notWritable(let folder): "Can't update: no write access to \(folder)"
            case .badDownload(let reason): "The downloaded update is invalid: \(reason)"
            }
        }
    }

    /// The latest published release carrying the app, or nil when there is none.
    nonisolated static func latestRelease() async throws -> Release? {
        let data: Data
        do {
            data = try await GitHub.run(["api", "repos/\(repository)/releases/latest"])
        } catch GitHubError.commandFailed(let message) where message.contains("HTTP 404") {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let latest = try decoder.decode(LatestRelease.self, from: data)
        guard latest.assets.contains(where: { $0.name == assetName }) else { return nil }
        let version = latest.tagName.hasPrefix("v") ? String(latest.tagName.dropFirst()) : latest.tagName
        return Release(tag: latest.tagName, version: version)
    }

    /// Compares dotted versions number by number, so 1.10 is newer than 1.9.
    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// Downloads the release, checks that it is this app at that version with an intact signature, and swaps it
    /// in for the running bundle in one step. The running process keeps its already loaded code.
    nonisolated static func replaceApp(at appURL: URL, with release: Release) async throws {
        let fileManager = FileManager.default
        let folder = appURL.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: folder.path) else {
            throw UpdateError.notWritable(folder.path)
        }

        // On the same volume as the app, so the final swap is a rename.
        let work = try fileManager.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: appURL, create: true
        )
        defer { try? fileManager.removeItem(at: work) }

        _ = try await GitHub.run([
            "release", "download", release.tag, "--repo", repository, "--pattern", assetName, "--dir", work.path,
        ])
        let extracted = work.appendingPathComponent("extracted")
        try await runTool("/usr/bin/ditto", ["-x", "-k", work.appendingPathComponent(assetName).path, extracted.path])

        let newApp = extracted.appendingPathComponent(appURL.lastPathComponent)
        guard let bundle = Bundle(url: newApp) else {
            throw UpdateError.badDownload("no \(appURL.lastPathComponent) inside")
        }
        guard bundle.bundleIdentifier == Bundle.main.bundleIdentifier else {
            throw UpdateError.badDownload("unexpected bundle identifier \(bundle.bundleIdentifier ?? "none")")
        }
        guard bundle.infoDictionary?["CFBundleShortVersionString"] as? String == release.version else {
            throw UpdateError.badDownload("it isn't version \(release.version)")
        }
        try await runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])
        // The app isn't notarized, so a quarantine flag would stop it from opening. gh doesn't set one, but be sure.
        try? await runTool("/usr/bin/xattr", ["-dr", "com.apple.quarantine", newApp.path])

        _ = try fileManager.replaceItemAt(appURL, withItemAt: newApp)
    }

    nonisolated static func runTool(_ path: String, _ arguments: [String]) async throws {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            let stderr = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderr
            try process.run()
            let errorOutput = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(decoding: errorOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let tool = URL(fileURLWithPath: path).lastPathComponent
                throw UpdateError.badDownload(message.isEmpty ? "\(tool) failed" : "\(tool): \(message)")
            }
        }.value
    }
}
