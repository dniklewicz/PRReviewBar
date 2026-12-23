import AppKit

/// Opens a new Terminal window running Claude Code for a PR.
@MainActor
enum ClaudeLauncher {
    enum Mode {
        /// Starts the review right away.
        case review
        /// Opens an idle session that knows which PR it is about.
        case session
    }

    /// Initial prompt passed to `claude` in review mode, until changed in Settings. `{url}` is replaced with the PR URL.
    nonisolated static let defaultReviewPrompt = "/code-review {url}"

    /// Appended to the system prompt in session mode, so nothing runs until the user asks.
    static let sessionContextTemplate =
        "This session was opened from PRReviewBar for the pull request {url} (\"{title}\"). "
        + "Wait for the user's instructions; do not start a review on your own."

    /// Where local clones live (set in Settings); a clone named like the repo is used as the working directory.
    private static var projectsRoot: URL {
        let path = PRStore.shared.projectsFolder.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return FileManager.default.homeDirectoryForCurrentUser }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    private static let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")

    static func start(_ mode: Mode, for pr: PullRequest) {
        let directory = localClone(of: pr.repository) ?? existingProjectsRoot
        let label = "\(pr.repository.name)#\(pr.number)"
        let hint = pr.checkoutHint.map { " \($0)" } ?? ""
        let titlePrefix: String
        let arguments: String
        switch mode {
        case .review:
            let template = PRStore.shared.reviewPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = (template.isEmpty ? defaultReviewPrompt : template)
                .replacingOccurrences(of: "{url}", with: pr.url.absoluteString) + hint
            titlePrefix = "Review"
            arguments = shellQuoted(prompt)
        case .session:
            let context = sessionContextTemplate
                .replacingOccurrences(of: "{url}", with: pr.url.absoluteString)
                .replacingOccurrences(of: "{title}", with: pr.title) + hint
            titlePrefix = "PR"
            arguments = "--name \(shellQuoted(label)) --append-system-prompt \(shellQuoted(context))"
        }

        // A .command file opens in Terminal without needing Automation (Apple Events) permission.
        // Terminal runs it in a login shell, so `claude` resolves from the user's PATH.
        let script = """
            #!/bin/zsh -l
            rm -f -- "$0"
            cd \(shellQuoted(directory.path)) || exit 1
            printf '\\e]0;%s %s\\a' \(shellQuoted(titlePrefix)) \(shellQuoted(label))
            claude \(arguments)
            """

        do {
            let folder = FileManager.default.temporaryDirectory.appending(path: "PRReviewBar")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "claude-\(pr.repository.name)-\(pr.number)-\(UUID().uuidString.prefix(8)).command")
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)

            NSWorkspace.shared.open([file], withApplicationAt: terminalURL, configuration: NSWorkspace.OpenConfiguration())
        } catch {
            NSSound.beep()
            NSLog("PRReviewBar: failed to launch Claude: \(error)")
        }
    }

    /// The projects folder, or the home folder when it doesn't exist (the script would stop at `cd`).
    private static var existingProjectsRoot: URL {
        var isDirectory: ObjCBool = false
        let root = projectsRoot
        return FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) && isDirectory.boolValue
            ? root
            : FileManager.default.homeDirectoryForCurrentUser
    }

    private static func localClone(of repository: PullRequest.Repository) -> URL? {
        let candidate = projectsRoot.appending(path: repository.name)
        let gitDir = candidate.appending(path: ".git")
        return FileManager.default.fileExists(atPath: gitDir.path) ? candidate : nil
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
