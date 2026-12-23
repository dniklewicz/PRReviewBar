import AppKit
import SwiftUI

/// Made-up PRs and runner jobs for screenshots, shown when the app is launched with `PRREVIEWBAR_DEMO` set:
///
///     open -n --env PRREVIEWBAR_DEMO=toReview build/PRReviewBar.app
///
/// The value picks the tab (`toReview`, `mine` or `runner`); any other value opens the review queue. In demo mode
/// nothing is fetched from GitHub, no notifications are posted and saved settings are left alone.
///
/// With `PRREVIEWBAR_SNAPSHOT` set to a file path as well, the app draws the panel into that PNG file and quits;
/// `Scripts/screenshots.sh` uses it to update the README images.
enum Demo {
    static let value = ProcessInfo.processInfo.environment["PRREVIEWBAR_DEMO"]
    static var isEnabled: Bool { value != nil }
    static let snapshotPath = ProcessInfo.processInfo.environment["PRREVIEWBAR_SNAPSHOT"]

    static var tab: PRStore.Tab { value.flatMap(PRStore.Tab.init) ?? .toReview }

    static let viewer = "alex-dev"
    static let priorityAuthorsText = "priya-n"
    static let runners = [RunnerConfiguration(label: "mac-mini-m4", scope: "acme")]

    static var queue: GitHub.Queue {
        GitHub.Queue(
            reviewRequests: [
                pr("api", 412, "Add rate limiting to the public API", by: "priya-n", minutesAgo: 18, comments: 4),
                pr("web-app", 1287, "New onboarding flow", by: "priya-n", minutesAgo: 95, comments: 1, draft: true),
                pr("api", 418, "Retry webhook deliveries with exponential backoff", by: "tomasz-w", minutesAgo: 42,
                   comments: 6, myThreads: 2, answered: 1),
                pr("api", 409, "Bump swift-nio to 2.72", by: "sam-r", minutesAgo: 60 * 26, comments: 0),
                pr("ios-app", 733, "Offline mode for saved articles", by: "marco-dev", minutesAgo: 7, comments: 12),
                pr("ios-app", 729, "Fix VoiceOver labels in the settings screen", by: "lena-k", minutesAgo: 60 * 5,
                   comments: 2),
            ],
            answered: [
                pr("web-app", 1279, "Move session storage to Redis", by: "lena-k", minutesAgo: 25, comments: 9,
                   myThreads: 3, answered: 3),
            ],
            mine: [
                pr("api", 415, "Stream large exports instead of buffering them", by: viewer, minutesAgo: 12, comments: 5,
                   decision: .approved, checks: .success),
                pr("web-app", 1284, "Replace moment.js with date-fns", by: viewer, minutesAgo: 50, comments: 7,
                   awaitingReply: 2, decision: .changesRequested, checks: .failure),
                pr("ios-app", 731, "Cache thumbnails on disk", by: viewer, minutesAgo: 60 * 3, comments: 1,
                   decision: .reviewRequired, checks: .pending),
                pr("design-system", 88, "Dark mode tokens", by: viewer, minutesAgo: 60 * 30, comments: 0, draft: true,
                   checks: .success, conflicts: true),
            ],
            viewer: viewer
        )
    }

    static var runnerJobs: [RunnerJob] {
        [
            job(1, "ios-app", "Offline mode for saved articles", workflow: "CI", name: "UI tests", by: "marco-dev",
                status: .running, minutesAgo: 14),
            job(2, "api", "Stream large exports instead of buffering them", workflow: "Release", name: "Build",
                by: viewer, status: .running, minutesAgo: 3),
            job(3, "ios-app", "Fix VoiceOver labels in the settings screen", workflow: "CI", name: "Unit tests",
                by: "lena-k", status: .queued, minutesAgo: 9),
            job(4, "web-app", "Move session storage to Redis", workflow: "CI", name: "e2e", by: "lena-k",
                status: .queued, minutesAgo: 4),
        ]
    }

    /// Draws the panel to the PNG file at `path`, then quits.
    @MainActor
    static func writeSnapshot(to path: String) async {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = NSHostingView(rootView: PanelView(store: .shared))
        // Let the panel lay out and size its window first.
        try? await Task.sleep(for: .seconds(1))
        if let view = window.contentView, let image = roundedSnapshot(of: view) {
            try? image.write(to: URL(fileURLWithPath: path))
        }
        exit(0)
    }

    /// The view on the window background, with rounded corners and a hairline border like the menu bar panel's.
    @MainActor
    private static func roundedSnapshot(of view: NSView) -> Data? {
        let bounds = view.bounds
        guard let content = view.bitmapImageRepForCachingDisplay(in: bounds),
              let output = view.bitmapImageRepForCachingDisplay(in: bounds),
              let context = NSGraphicsContext(bitmapImageRep: output)
        else { return nil }
        view.cacheDisplay(in: bounds, to: content)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.clear(CGRect(origin: .zero, size: CGSize(width: output.pixelsWide, height: output.pixelsHigh)))
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
            shape.addClip()
            NSColor.windowBackgroundColor.setFill()
            bounds.fill()
            // Plain `draw(in:)` copies, transparency included, which would wipe the background.
            content.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSColor.separatorColor.setStroke()
            shape.lineWidth = 1
            shape.stroke()
        }
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return output.representation(using: .png, properties: [:])
    }

    private static func pr(
        _ repository: String,
        _ number: Int,
        _ title: String,
        by author: String,
        minutesAgo: Int,
        comments: Int,
        draft: Bool = false,
        myThreads: Int = 0,
        answered: Int = 0,
        awaitingReply: Int = 0,
        decision: PullRequest.ReviewDecision? = nil,
        checks: PullRequest.CheckState? = nil,
        conflicts: Bool = false
    ) -> PullRequest {
        PullRequest(
            number: number,
            title: title,
            url: URL(string: "https://github.com/acme/\(repository)/pull/\(number)")!,
            isDraft: draft,
            updatedAt: .now.addingTimeInterval(TimeInterval(-minutesAgo * 60)),
            repository: .init(nameWithOwner: "acme/\(repository)"),
            author: .init(login: author),
            commentsCount: comments,
            myThreadsCount: myThreads,
            answeredThreadsCount: answered,
            threadsAwaitingReplyCount: awaitingReply,
            reviewDecision: decision,
            checks: checks,
            hasConflicts: conflicts,
            approvers: [],
            changeRequesters: []
        )
    }

    private static func job(
        _ id: Int,
        _ repository: String,
        _ title: String,
        workflow: String,
        name: String,
        by actor: String,
        status: RunnerJob.Status,
        minutesAgo: Int
    ) -> RunnerJob {
        let since = Date.now.addingTimeInterval(TimeInterval(-minutesAgo * 60))
        return RunnerJob(
            host: .github,
            jobID: id,
            label: "mac-mini-m4",
            name: name,
            workflowName: workflow,
            repository: "acme/\(repository)",
            branch: nil,
            title: title,
            actor: actor,
            url: URL(string: "https://github.com/acme/\(repository)/actions")!,
            status: status,
            runnerName: nil,
            createdAt: since,
            startedAt: status == .running ? since : nil
        )
    }
}

extension PullRequest {
    /// For `Demo`; real PRs come from `init(node:viewer:)`.
    fileprivate init(
        number: Int, title: String, url: URL, isDraft: Bool, updatedAt: Date, repository: Repository, author: Author,
        commentsCount: Int, myThreadsCount: Int, answeredThreadsCount: Int, threadsAwaitingReplyCount: Int,
        reviewDecision: ReviewDecision?, checks: CheckState?, hasConflicts: Bool, approvers: [String],
        changeRequesters: [String]
    ) {
        self.number = number
        self.title = title
        self.url = url
        self.isDraft = isDraft
        self.updatedAt = updatedAt
        self.repository = repository
        self.author = author
        self.commentsCount = commentsCount
        self.myThreadsCount = myThreadsCount
        self.answeredThreadsCount = answeredThreadsCount
        self.threadsAwaitingReplyCount = threadsAwaitingReplyCount
        self.reviewDecision = reviewDecision
        self.checks = checks
        self.hasConflicts = hasConflicts
        self.approvers = approvers
        self.changeRequesters = changeRequesters
    }
}
