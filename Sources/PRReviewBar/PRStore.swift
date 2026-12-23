import AppKit
import Observation
import ServiceManagement

@MainActor
@Observable
final class PRStore {
    static let shared = PRStore()

    private static let refreshInterval: Duration = .seconds(5 * 60)
    /// The runner queue moves faster than review requests, so it is polled more often while it has jobs.
    private static let busyRunnerRefreshInterval: Duration = .seconds(2 * 60)
    /// How long the repositories found for a runner are trusted before searching again.
    private static let runnerRepositoriesMaxAge: TimeInterval = 6 * 3600

    private(set) var pullRequests: [PullRequest] = []
    /// PRs the user reviewed earlier where all their review threads got a reply.
    private(set) var answeredPullRequests: [PullRequest] = []
    /// The user's own open PRs.
    private(set) var myPullRequests: [PullRequest] = []
    private(set) var errorMessage: String?
    private(set) var lastUpdated: Date?
    private var isLoadingPullRequests = false
    var isLoading: Bool { isLoadingPullRequests || isLoadingRunnerJobs }

    /// The user's login, once the first refresh has returned.
    private(set) var viewer: String?

    /// Jobs running on or waiting for the runners in `activeRunners`.
    private(set) var runnerJobs: [RunnerJob] = []
    private(set) var runnerErrorMessage: String?
    private(set) var runnerLastUpdated: Date?
    private var isLoadingRunnerJobs = false
    /// A refresh asked for while one was under way, e.g. because the settings changed meanwhile.
    @ObservationIgnored private var runnerRefreshRequested = false

    /// Repositories whose workflows use each runner, by `RunnerConfiguration.searchKey`.
    @ObservationIgnored private var runnerRepositoryCache: [String: RunnerRepositories] =
        PRStore.decoded([String: RunnerRepositories].self, forKey: "runnerRepositoryCache") ?? [:] {
        didSet { PRStore.encode(runnerRepositoryCache, forKey: "runnerRepositoryCache") }
    }

    enum Tab: String {
        case toReview, mine, runner
    }

    // Demo values go in the initial values, which don't run `didSet`, so they are never saved.
    var selectedTab: Tab =
        Demo.isEnabled ? Demo.tab : UserDefaults.standard.string(forKey: "selectedTab").flatMap(Tab.init) ?? .toReview {
        didSet {
            UserDefaults.standard.set(selectedTab.rawValue, forKey: "selectedTab")
            // Opening the tab shows a fresh queue rather than one up to a few minutes old.
            if selectedTab == .runner, runnerLastUpdated.map({ Date.now.timeIntervalSince($0) > 30 }) ?? true {
                Task { await refreshRunnerJobs() }
            }
        }
    }

    // MARK: Settings

    /// Logins whose PRs are starred and pinned at the top, as typed in Settings (comma or space separated).
    var priorityAuthorsText: String =
        Demo.isEnabled ? Demo.priorityAuthorsText : UserDefaults.standard.string(forKey: "priorityAuthors") ?? "" {
        didSet { UserDefaults.standard.set(priorityAuthorsText, forKey: "priorityAuthors") }
    }

    /// Logins from `priorityAuthorsText`, without a leading "@".
    var priorityAuthors: Set<String> {
        Set(
            priorityAuthorsText
                .split(whereSeparator: { $0 == "," || $0.isWhitespace })
                .map { $0.hasPrefix("@") ? String($0.dropFirst()) : String($0) }
                .map { $0.lowercased() }
                .filter { !$0.isEmpty }
        )
    }

    /// Full repository names (`owner/repo`) hidden from the review list unless the author is starred.
    var ignoredRepositoriesText: String =
        Demo.isEnabled ? "" : UserDefaults.standard.string(forKey: "ignoredRepositories") ?? "" {
        didSet { UserDefaults.standard.set(ignoredRepositoriesText, forKey: "ignoredRepositories") }
    }

    /// Repository names from `ignoredRepositoriesText`, compared case-insensitively.
    var ignoredRepositories: Set<String> {
        Set(
            ignoredRepositoriesText
                .split(whereSeparator: { $0 == "," || $0.isWhitespace })
                .map { $0.lowercased() }
                .filter { !$0.isEmpty }
        )
    }

    func ignoreRepository(_ repository: String) {
        var repositories = ignoredRepositories
        repositories.insert(repository.lowercased())
        ignoredRepositoriesText = repositories.sorted().joined(separator: ", ")
    }

    /// Folder holding local clones; a clone named like the repository becomes Claude's working directory.
    var projectsFolder: String = UserDefaults.standard.string(forKey: "projectsFolder") ?? "~" {
        didSet { UserDefaults.standard.set(projectsFolder, forKey: "projectsFolder") }
    }

    /// First prompt of a Claude review session; `{url}` is replaced with the PR URL.
    var reviewPrompt: String = UserDefaults.standard.string(forKey: "reviewPrompt") ?? ClaudeLauncher.defaultReviewPrompt {
        didSet { UserDefaults.standard.set(reviewPrompt, forKey: "reviewPrompt") }
    }

    /// Self-hosted runners whose queues are shown, in the order set in Settings. None hides the tab.
    var runners: [RunnerConfiguration] = Demo.isEnabled
        ? Demo.runners
        : PRStore.decoded([RunnerConfiguration].self, forKey: "runners") ?? PRStore.migratedRunners() {
        didSet {
            PRStore.encode(runners, forKey: "runners")
            runnersChanged()
        }
    }

    /// Address of a Forgejo server whose runners can be followed too. Empty when Forgejo isn't used.
    var forgejoServer: String = Demo.isEnabled ? "" : UserDefaults.standard.string(forKey: "forgejoServer") ?? "" {
        didSet {
            UserDefaults.standard.set(forgejoServer, forKey: "forgejoServer")
            runnersChanged()
            forgejoPullRequestsChanged()
        }
    }

    /// The user's login on the Forgejo server. Empty when only its runners are followed, not its pull requests.
    var forgejoLogin: String = Demo.isEnabled ? "" : UserDefaults.standard.string(forKey: "forgejoLogin") ?? "" {
        didSet {
            UserDefaults.standard.set(forgejoLogin, forKey: "forgejoLogin")
            forgejoPullRequestsChanged()
        }
    }

    private var trimmedForgejoLogin: String { forgejoLogin.trimmingCharacters(in: .whitespaces) }
    var usesForgejoPullRequests: Bool { usesForgejo && !trimmedForgejoLogin.isEmpty }

    var usesForgejo: Bool { !forgejoServer.trimmingCharacters(in: .whitespaces).isEmpty }

    private(set) var forgejoToken = ""
    /// False at launch until the token is read from the keychain.
    @ObservationIgnored private var isForgejoTokenLoaded = false

    func setForgejoToken(_ token: String) {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token != forgejoToken else { return }
        forgejoToken = token
        isForgejoTokenLoaded = true
        let saved = ForgejoToken.save(token)
        runnersChanged()
        forgejoPullRequestsChanged()
        if !saved { runnerErrorMessage = "Couldn't save the Forgejo token in the keychain" }
    }

    @ObservationIgnored private var pendingPullRequestRefresh: Task<Void, Never>?

    /// Drops the pull requests of the previous settings and, once typing has paused, asks with the new ones.
    private func forgejoPullRequestsChanged() {
        guard !Demo.isEnabled else { return }
        let hadPullRequests = queues.removeValue(forKey: .forgejo) != nil
        publishQueues()
        pendingPullRequestRefresh?.cancel()
        guard usesForgejoPullRequests || hadPullRequests else { return }
        pendingPullRequestRefresh = Task {
            repeat { try? await Task.sleep(for: .seconds(1.5)) } while isLoadingPullRequests && !Task.isCancelled
            guard !Task.isCancelled else { return }
            await refreshPullRequests()
        }
    }

    /// Runners with both a label and a scope, on a host that is set up.
    var activeRunners: [RunnerConfiguration] {
        runners.filter { $0.isComplete && ($0.host == .github || usesForgejo) }
    }

    /// The queues of `activeRunners`, once each, in their order.
    var runnerGroups: [RunnerGroup] {
        var seen = Set<RunnerGroup>()
        return activeRunners.map(\.group).filter { seen.insert($0).inserted }
    }

    /// The group's label, with the host when both hosts have a runner with that label.
    func title(of group: RunnerGroup) -> String {
        runnerGroups.count { $0.label == group.label } > 1 ? "\(group.label) (\(group.host.name))" : group.label
    }

    var hasRunners: Bool { !activeRunners.isEmpty }

    @ObservationIgnored private var pendingRunnerRefresh: Task<Void, Never>?

    /// Drops what belongs to runners no longer set and, once typing has paused, looks up the new ones.
    private func runnersChanged() {
        let active = activeRunners
        let keys = Set(active.map(repositoryCacheKey))
        runnerRepositoryCache = runnerRepositoryCache.filter { keys.contains($0.key) }
        let groups = Set(active.map(\.group))
        runnerJobs.removeAll { !groups.contains($0.group) }
        runnerErrorMessage = nil
        if active.isEmpty {
            runnerLastUpdated = nil
            if selectedTab == .runner { selectedTab = .toReview }
        }
        pendingRunnerRefresh?.cancel()
        pendingRunnerRefresh = Task {
            // Finding the repositories reads every workflow file of an account, so don't do it on every keystroke.
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            await refreshRunnerJobs()
        }
    }

    /// Turns the single runner of earlier versions into the first entry of the list.
    nonisolated private static func migratedRunners() -> [RunnerConfiguration] {
        let defaults = UserDefaults.standard
        let label = defaults.string(forKey: "runnerLabel") ?? ""
        let scope = defaults.string(forKey: "runnerOrganization") ?? ""
        for key in ["runnerLabel", "runnerOrganization", "runnerRepositories", "runnerRepositoriesUpdated"] {
            defaults.removeObject(forKey: key)
        }
        let runners = label.isEmpty ? [] : [RunnerConfiguration(label: label, scope: scope)]
        encode(runners, forKey: "runners")
        return runners
    }

    nonisolated private static func decoded<Value: Decodable>(_ type: Value.Type, forKey key: String) -> Value? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    nonisolated private static func encode<Value: Encodable>(_ value: Value, forKey key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }

    var notificationsEnabled: Bool = UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(notificationsEnabled, forKey: "notificationsEnabled") }
    }

    /// Repositories (nameWithOwner) whose section is collapsed in the panel.
    private(set) var collapsedRepositories: Set<String> =
        Demo.isEnabled ? [] : Set(UserDefaults.standard.stringArray(forKey: "collapsedRepositories") ?? []) {
        didSet { UserDefaults.standard.set(collapsedRepositories.sorted(), forKey: "collapsedRepositories") }
    }

    func toggleCollapsed(_ repository: String) {
        if collapsedRepositories.contains(repository) {
            collapsedRepositories.remove(repository)
        } else {
            collapsedRepositories.insert(repository)
        }
    }

    var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet {
            guard launchAtLogin != oldValue else { return }
            do {
                if launchAtLogin {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                errorMessage = "Launch at login: \(error.localizedDescription)"
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    /// PRs from priority authors, most recent activity first.
    var priorityPullRequests: [PullRequest] {
        pullRequests
            .filter { priorityAuthors.contains($0.author.login.lowercased()) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Remaining PRs grouped by repository, repos sorted alphabetically, PRs by most recent activity.
    var groupedByRepository: [(repository: String, pullRequests: [PullRequest])] {
        let authors = priorityAuthors
        let ignored = ignoredRepositories
        let others = pullRequests.filter {
            !authors.contains($0.author.login.lowercased())
                && !ignored.contains($0.repository.nameWithOwner.lowercased())
        }
        return Dictionary(grouping: others, by: \.repository.nameWithOwner)
            .map { ($0.key, $0.value.sorted { $0.updatedAt > $1.updatedAt }) }
            .sorted { $0.repository < $1.repository }
    }

    /// PR count shown for the review queue, matching the repositories and authors currently visible.
    var visibleReviewQueueCount: Int {
        priorityPullRequests.count
            + groupedByRepository.reduce(0) { $0 + $1.pullRequests.count }
            + answeredPullRequests.count
    }

    private init() {
        if Demo.isEnabled {
            let queue = Demo.queue
            pullRequests = queue.reviewRequests
            answeredPullRequests = queue.answered
            myPullRequests = queue.mine
            viewer = queue.viewer
            lastUpdated = .now
            runnerJobs = Demo.runnerJobs
            runnerLastUpdated = .now
            if let path = Demo.snapshotPath {
                Task { await Demo.writeSnapshot(to: path) }
            }
            return
        }
        if selectedTab == .runner && !hasRunners {
            selectedTab = .toReview
        }
        Notifier.shared.setUp()
        Task { await pollForever() }
        Task {
            // Only for those who use Forgejo: reading the keychain may ask for permission.
            if usesForgejo, let token = await Task.detached(operation: { ForgejoToken.read() }).value {
                forgejoToken = token
            }
            isForgejoTokenLoaded = true
            if usesForgejoPullRequests { forgejoPullRequestsChanged() }
            await pollRunnerForever()
        }
        Task { await refreshOnWake() }
    }

    func refresh() async {
        async let pullRequests: Void = refreshPullRequests()
        async let runnerJobs: Void = refreshRunnerJobs()
        _ = await (pullRequests, runnerJobs)
    }

    private func refreshPullRequests() async {
        guard !isLoadingPullRequests, !Demo.isEnabled else { return }
        isLoadingPullRequests = true
        defer { isLoadingPullRequests = false }

        let connection = [forgejoServer, forgejoToken, trimmedForgejoLogin]
        // Side by side, and one host's failure leaves the other's pull requests alone.
        async let fromGitHub = loadGitHubQueue()
        async let fromForgejo = loadForgejoQueue()
        let github = await fromGitHub
        // Answers for settings that changed meanwhile are dropped; the change has a refresh of its own coming.
        let forgejo = await fromForgejo.flatMap {
            connection == [forgejoServer, forgejoToken, trimmedForgejoLogin] ? $0 : nil
        }

        var problems: [String] = []
        for (host, loaded) in [(ForgeHost.github, github), (.forgejo, forgejo)] {
            switch loaded {
            case .success(let (queue, reviewRequestsURL)):
                queues[host] = queue
                Notifier.shared.handleRefresh(
                    queue, from: host, reviewRequestsURL: reviewRequestsURL, notify: notificationsEnabled
                )
                lastUpdated = .now
            case .failure(let error as URLError):
                problems.append("\(host.name): \(error.localizedDescription)")
            case .failure(let error):
                problems.append(error.localizedDescription)
            case nil:
                break
            }
        }
        errorMessage = problems.isEmpty ? nil : problems.joined(separator: "\n")
        publishQueues()
    }

    /// The latest pull requests of each host, kept while a later refresh fails.
    @ObservationIgnored private var queues: [ForgeHost: GitHub.Queue] = [:]

    private func publishQueues() {
        func merged(_ list: KeyPath<GitHub.Queue, [PullRequest]>) -> [PullRequest] {
            queues.values.flatMap { $0[keyPath: list] }.sorted { $0.updatedAt > $1.updatedAt }
        }
        pullRequests = merged(\.reviewRequests)
        answeredPullRequests = merged(\.answered)
        myPullRequests = merged(\.mine)
        viewer = queues[.github]?.viewer
    }

    private typealias LoadedQueue = Result<(GitHub.Queue, reviewRequestsURL: URL), Error>

    private func loadGitHubQueue() async -> LoadedQueue? {
        do {
            return .success((try await GitHub.fetchQueue(), GitHub.reviewRequestsURL))
        } catch {
            return .failure(error)
        }
    }

    /// Nil when Forgejo pull requests aren't followed, or the token isn't read yet.
    private func loadForgejoQueue() async -> LoadedQueue? {
        guard usesForgejoPullRequests, isForgejoTokenLoaded else { return nil }
        do {
            let forgejo = try Forgejo(address: forgejoServer, token: forgejoToken)
            return .success((try await forgejo.fetchQueue(login: trimmedForgejoLogin), forgejo.reviewRequestsURL))
        } catch {
            return .failure(error)
        }
    }

    func refreshRunnerJobs() async {
        guard hasRunners, !Demo.isEnabled else { return }
        guard !isLoadingRunnerJobs else {
            runnerRefreshRequested = true
            return
        }
        isLoadingRunnerJobs = true
        defer { isLoadingRunnerJobs = false }

        repeat {
            runnerRefreshRequested = false
            await loadRunnerJobs()
        } while runnerRefreshRequested && hasRunners
    }

    private func loadRunnerJobs() async {
        let configurations = activeRunners
        let connection = [forgejoServer, forgejoToken]
        // Side by side, and one host's failure leaves the other's queue alone.
        async let fromGitHub = loadRunnerJobs(from: .github, for: configurations)
        async let fromForgejo = loadRunnerJobs(from: .forgejo, for: configurations)
        let (github, forgejo) = await (fromGitHub, fromForgejo)

        // The settings changed while the requests were out, so the answer may be about other runners.
        guard configurations == activeRunners, connection == [forgejoServer, forgejoToken] else {
            runnerRefreshRequested = true
            return
        }
        if github.jobs != nil || forgejo.jobs != nil {
            runnerJobs = RunnerQueue.sorted(
                (github.jobs ?? runnerJobs.filter { $0.host == .github })
                    + (forgejo.jobs ?? runnerJobs.filter { $0.host == .forgejo })
            )
            runnerLastUpdated = .now
        }
        let problems = github.problems + forgejo.problems
        runnerErrorMessage = problems.isEmpty ? nil : problems.joined(separator: "\n")
    }

    /// The host's jobs, nil when it has no runners set or couldn't be asked, and what went wrong.
    private func loadRunnerJobs(
        from host: ForgeHost, for configurations: [RunnerConfiguration]
    ) async -> (jobs: [RunnerJob]?, problems: [String]) {
        let configurations = configurations.filter { $0.host == host }
        guard !configurations.isEmpty else { return (nil, []) }

        let forgejo: Forgejo?
        do {
            forgejo = host == .forgejo ? try Forgejo(address: forgejoServer, token: forgejoToken) : nil
        } catch {
            return (nil, [error.localizedDescription])
        }

        var problems: [String] = []
        var labelsByRepository: [String: Set<String>] = [:]
        for runner in configurations {
            do {
                let repositories = try await repositories(for: runner, forgejo: forgejo)
                if repositories.isEmpty {
                    problems.append(host == .forgejo
                        ? "Forgejo: no repositories with Actions in \(runner.trimmedScope)"
                        : "No workflows in \(runner.trimmedScope) mention the runner label \"\(runner.trimmedLabel)\"")
                }
                for repository in repositories {
                    labelsByRepository[repository, default: []].insert(runner.trimmedLabel)
                }
            } catch {
                problems.append("\(runner.trimmedLabel): \(error.localizedDescription)")
            }
        }

        guard !labelsByRepository.isEmpty else { return ([], problems) }
        do {
            let jobs = try await RunnerQueue.fetch(
                labelsByRepository: labelsByRepository, jobs: forgejo.map { $0.jobs } ?? RunnerQueue.jobs
            )
            return (jobs, problems)
        } catch let error as URLError {
            return (nil, problems + ["\(host.name): \(error.localizedDescription)"])
        } catch {
            return (nil, problems + [error.localizedDescription])
        }
    }

    private func repositoryCacheKey(_ runner: RunnerConfiguration) -> String {
        switch runner.host {
        case .github: runner.searchKey
        case .forgejo: "forgejo \(forgejoServer.lowercased()) \(runner.trimmedScope.lowercased())"
        }
    }

    /// Keeps the cached list when the lookup fails: the queue still works with a slightly old list.
    private func repositories(for runner: RunnerConfiguration, forgejo: Forgejo?) async throws -> [String] {
        let key = repositoryCacheKey(runner)
        if let cached = runnerRepositoryCache[key], Date.now.timeIntervalSince(cached.updated) < Self.runnerRepositoriesMaxAge {
            return cached.repositories
        }
        do {
            let found = if let forgejo {
                try await forgejo.discoverRepositories(scope: runner.trimmedScope)
            } else {
                try await RunnerQueue.discoverRepositories(label: runner.trimmedLabel, scope: runner.trimmedScope)
            }
            runnerRepositoryCache[key] = RunnerRepositories(repositories: found, updated: .now)
            return found
        } catch {
            if let cached = runnerRepositoryCache[key] { return cached.repositories }
            throw error
        }
    }

    private func pollForever() async {
        while !Task.isCancelled {
            await refreshPullRequests()
            try? await Task.sleep(for: Self.refreshInterval)
        }
    }

    private func pollRunnerForever() async {
        while !Task.isCancelled {
            await refreshRunnerJobs()
            try? await Task.sleep(for: runnerJobs.isEmpty ? Self.refreshInterval : Self.busyRunnerRefreshInterval)
        }
    }

    private func refreshOnWake() async {
        // Only the wake matters. Dropping the notification, which isn't Sendable, lets Swift 6.0 compile the loop.
        let wakes = NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification)
            .map { _ in }
        for await _ in wakes {
            // Give the network a moment to come back after sleep.
            try? await Task.sleep(for: .seconds(10))
            await refresh()
        }
    }
}
