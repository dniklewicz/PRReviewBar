import AppKit
import UserNotifications

/// Posts a system notification for every PR that newly appears in the review queue or gets all the user's comments answered.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    /// Above this many new PRs in one refresh, post a single summary instead of one per PR.
    private static let maxIndividualNotifications = 3
    private static let seenKey = "seenPullRequestURLs"
    private static let answeredKey = "answeredPullRequestURLs"
    private static let ownStatesKey = "ownPullRequestStates"

    /// What is remembered about one of the user's own PRs between refreshes.
    private struct OwnState: Codable {
        var approvers: [String]
        var changeRequesters: [String]
        var checksFailed: Bool
        var threadsAwaitingReply: Int

        init(_ pr: PullRequest) {
            approvers = pr.approvers
            changeRequesters = pr.changeRequesters
            checksFailed = pr.checks == .failure
            threadsAwaitingReply = pr.threadsAwaitingReplyCount
        }
    }
    nonisolated private static let urlKey = "url"

    private let center = UNUserNotificationCenter.current()

    func setUp() {
        center.delegate = self
        // The completion-handler form: the macOS 15 SDK's center isn't Sendable, so Swift 6.0 refuses the async one.
        // The handler runs on a background queue. Older compilers (Swift 6.1) make a plain closure here main-actor
        // isolated, which crashes at launch when it's called; @Sendable keeps it nonisolated.
        center.requestAuthorization(options: [.alert, .sound]) { @Sendable _, _ in }
    }

    /// Compares against the PRs seen on the previous refresh (persisted across launches).
    /// The very first run only records the current state, so existing PRs don't trigger a flood. Each host has its own
    /// record, so that neither turning one on nor its failure makes PRs look new.
    func handleRefresh(_ queue: GitHub.Queue, from host: ForgeHost, reviewRequestsURL: URL, notify: Bool) {
        let suffix = host == .github ? "" : ".\(host.rawValue)"
        let newRequests = newlySeen(queue.reviewRequests, key: Self.seenKey + suffix, notify: notify)
            .filter { !isIgnored($0) }
            .sorted { isPriority($0) && !isPriority($1) }
        if newRequests.count > Self.maxIndividualNotifications {
            postSummary(of: newRequests, url: reviewRequestsURL)
        } else {
            newRequests.forEach { post($0, heading: "Review requested") }
        }

        // A PR leaves this list when the user replies and comes back on the next answer, so it notifies again.
        newlySeen(queue.answered, key: Self.answeredKey + suffix, notify: notify)
            .forEach { post($0, heading: "Your comments answered") }

        notifyAboutOwn(queue.mine, key: Self.ownStatesKey + suffix, notify: notify)
    }

    /// Approvals, change requests, failed checks and new threads to answer on the user's own PRs.
    /// A PR seen for the first time only records its state.
    private func notifyAboutOwn(_ pullRequests: [PullRequest], key: String, notify: Bool) {
        let defaults = UserDefaults.standard
        let previous = defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([String: OwnState].self, from: $0) }
        let current = Dictionary(
            pullRequests.map { ($0.url.absoluteString, OwnState($0)) },
            uniquingKeysWith: { first, _ in first }
        )
        defer { defaults.set(try? JSONEncoder().encode(current), forKey: key) }

        guard notify, let previous else { return }

        for pr in pullRequests {
            guard let old = previous[pr.url.absoluteString], let new = current[pr.url.absoluteString] else { continue }

            let newApprovers = new.approvers.filter { !old.approvers.contains($0) }
            if !newApprovers.isEmpty {
                post(pr, heading: "✅ Approved", subtitle: mentions(newApprovers))
            }
            let newChangeRequesters = new.changeRequesters.filter { !old.changeRequesters.contains($0) }
            if !newChangeRequesters.isEmpty {
                post(pr, heading: "Changes requested", subtitle: mentions(newChangeRequesters))
            }
            if new.checksFailed && !old.checksFailed {
                post(pr, heading: "Checks failed", subtitle: "")
            }
            if new.threadsAwaitingReply > old.threadsAwaitingReply {
                let count = new.threadsAwaitingReply
                post(pr, heading: "New review comments", subtitle: count == 1 ? "1 thread to answer" : "\(count) threads to answer")
            }
        }
    }

    private func mentions(_ logins: [String]) -> String {
        logins.map { "@\($0)" }.joined(separator: ", ")
    }

    /// Records `pullRequests` under `key` and returns the ones that weren't there on the previous refresh.
    private func newlySeen(_ pullRequests: [PullRequest], key: String, notify: Bool) -> [PullRequest] {
        let defaults = UserDefaults.standard
        defer { defaults.set(pullRequests.map(\.url.absoluteString), forKey: key) }

        guard notify, let seen = defaults.stringArray(forKey: key).map(Set.init) else { return [] }
        return pullRequests.filter { !seen.contains($0.url.absoluteString) }
    }

    private func isPriority(_ pr: PullRequest) -> Bool {
        PRStore.shared.priorityAuthors.contains(pr.author.login.lowercased())
    }

    /// Ignored repositories suppress review-request alerts unless the author is starred.
    private func isIgnored(_ pr: PullRequest) -> Bool {
        let store = PRStore.shared
        return store.ignoredRepositories.contains(pr.repository.nameWithOwner.lowercased()) && !isPriority(pr)
    }

    /// `subtitle` defaults to the PR author.
    private func post(_ pr: PullRequest, heading: String, subtitle: String? = nil) {
        let content = UNMutableNotificationContent()
        content.title = (isPriority(pr) ? "⭐ " : "") + "\(heading) · \(pr.repository.name) #\(pr.number)"
        content.subtitle = subtitle ?? "@\(pr.author.login)"
        content.body = pr.title
        content.sound = .default
        content.userInfo = [Self.urlKey: pr.url.absoluteString]
        center.add(UNNotificationRequest(identifier: "\(heading) \(pr.url.absoluteString)", content: content, trigger: nil))
    }

    private func postSummary(of prs: [PullRequest], url: URL) {
        let content = UNMutableNotificationContent()
        content.title = "\(prs.count) new review requests"
        content.body = prs.prefix(4).map { "\($0.repository.name) #\($0.number): \($0.title)" }.joined(separator: "\n")
        content.sound = .default
        content.userInfo = [Self.urlKey: url.absoluteString]
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let string = response.notification.request.content.userInfo[Self.urlKey] as? String,
              let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Show banners even while the panel is open (the app counts as active then).
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
