import AppKit
import SwiftUI

@main
struct PRReviewBarApp: App {
    @State private var store = PRStore.shared

    init() {
        if !Demo.isEnabled {
            Updater.shared.start()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(store: store)
        } label: {
            MenuBarLabel(store: store)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(store: store)
        }
        // Settings windows don't resize by default; this one holds a list that can grow long.
        .windowResizability(.contentMinSize)
        .defaultSize(width: 480, height: 560)
    }
}

private struct MenuBarLabel: View {
    let store: PRStore

    var body: some View {
        let count = store.visibleReviewQueueCount
        if store.errorMessage != nil && store.lastUpdated == nil {
            Image(systemName: "exclamationmark.triangle")
        } else if count > 0 {
            HStack(spacing: 2) {
                Image(systemName: "arrow.triangle.pull")
                Text("\(count)")
            }
        } else {
            Image(systemName: "checkmark.circle")
        }
    }
}

// MARK: - Panel

struct PanelView: View {
    @Bindable var store: PRStore
    private let updater = Updater.shared
    @Environment(\.openSettings) private var openSettings
    @State private var contentHeight: CGFloat = 0
    @State private var panelHeight: CGFloat = 0

    private static let width: CGFloat = 460
    private static let maxListHeight: CGFloat = 600

    var body: some View {
        VStack(spacing: 0) {
            tabs
            Divider()

            ScrollView {
                list
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(contentHeight, 1), Self.maxListHeight))

            Divider()
            footer
        }
        .frame(width: Self.width)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { panelHeight = $0 }
        .background(WindowHeightSync(height: panelHeight))
    }

    private var tabs: some View {
        Picker("", selection: $store.selectedTab) {
            Text("To review (\(store.visibleReviewQueueCount))").tag(PRStore.Tab.toReview)
            Text("My PRs (\(store.myPullRequests.count))").tag(PRStore.Tab.mine)
            if store.hasRunners {
                let groups = store.runnerGroups
                let title = groups.count == 1 ? groups[0].label : "Runners"
                Text(verbatim: "\(title) (\(store.runnerJobs.count))").tag(PRStore.Tab.runner)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = store.selectedTab == .runner ? store.runnerErrorMessage : store.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
            }

            switch store.selectedTab {
            case .toReview: reviewQueue
            case .mine: myPullRequests
            case .runner: runnerQueue
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private var reviewQueue: some View {
        let priority = store.priorityPullRequests
        let groups = store.groupedByRepository

        if store.answeredPullRequests.isEmpty && priority.isEmpty && groups.isEmpty {
            EmptyState(text: store.lastUpdated == nil ? "Loading…" : "No PRs waiting for your review 🎉")
        }

        if !store.answeredPullRequests.isEmpty {
            SectionHeader(
                title: "All your comments answered",
                systemImage: "arrowshape.turn.up.left.fill",
                tint: .green
            )
            ForEach(store.answeredPullRequests) { PullRequestRow(pr: $0, showsRepository: true) }
        }

        if !priority.isEmpty {
            SectionHeader(
                title: store.priorityAuthors.sorted().map { "@\($0)" }.joined(separator: ", "),
                systemImage: "star.fill",
                tint: .yellow
            )
            ForEach(priority) { PullRequestRow(pr: $0, showsRepository: true) }
        }

        ForEach(groups, id: \.repository) { group in
            let isCollapsed = store.collapsedRepositories.contains(group.repository)
            CollapsibleSectionHeader(
                title: group.repository,
                count: group.pullRequests.count,
                isCollapsed: isCollapsed
            ) {
                store.toggleCollapsed(group.repository)
            } ignore: {
                store.ignoreRepository(group.repository)
            }
            if !isCollapsed {
                ForEach(group.pullRequests) { PullRequestRow(pr: $0) }
            }
        }
    }

    @ViewBuilder
    private var myPullRequests: some View {
        if store.myPullRequests.isEmpty {
            EmptyState(text: store.lastUpdated == nil ? "Loading…" : "You have no open PRs")
        } else {
            ForEach(store.myPullRequests) { PullRequestRow(pr: $0, showsRepository: true, isOwn: true) }
                .padding(.top, 2)
        }
    }

    @ViewBuilder
    private var runnerQueue: some View {
        let groups = store.runnerGroups

        if store.runnerLastUpdated == nil && store.runnerJobs.isEmpty {
            EmptyState(text: "Loading…")
        } else if groups.count == 1 {
            if store.runnerJobs.isEmpty {
                EmptyState(text: "\(groups[0].label) is idle")
            }
            RunnerJobList(jobs: store.runnerJobs, viewer: store.viewer, showsStatusHeaders: true)
        } else if store.runnerJobs.isEmpty {
            EmptyState(text: "All runners are idle")
        } else {
            // One section per runner; a running job is told apart from a queued one by its icon.
            ForEach(groups, id: \.self) { group in
                let jobs = store.runnerJobs.filter { $0.group == group }
                SectionHeader(title: store.title(of: group), systemImage: "desktopcomputer")
                if jobs.isEmpty {
                    Text("Idle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 4)
                } else {
                    RunnerJobList(jobs: jobs, viewer: store.viewer, showsStatusHeaders: false)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                Task { await store.refresh() }
            } label: {
                if store.isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .keyboardShortcut("r")
            .disabled(store.isLoading)
            .help("Refresh (⌘R)")

            if let lastUpdated = store.selectedTab == .runner ? store.runnerLastUpdated : store.lastUpdated {
                Text("Updated \(lastUpdated.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if updater.isInstalling {
                ProgressView().controlSize(.small).help("Installing the update…")
            } else if let release = updater.availableRelease {
                Button {
                    Task { await updater.install() }
                } label: {
                    Label("Update", systemImage: "arrow.down.circle.fill")
                }
                .foregroundStyle(Color.accentColor)
                .help("Install PRReviewBar \(release.version) and relaunch")
            }

            Button("Open on GitHub") {
                NSWorkspace.shared.open(GitHub.reviewRequestsURL)
            }
            .keyboardShortcut("o")

            Menu {
                Toggle("Notifications", isOn: $store.notificationsEnabled)
                Toggle("Launch at login", isOn: $store.launchAtLogin)
                Divider()
                Button("Settings…") {
                    // The app has no Dock icon, so bring it forward or the window opens behind others.
                    NSApp.activate()
                    openSettings()
                }
                .keyboardShortcut(",")
                Button("Quit PRReviewBar") { NSApplication.shared.terminate(nil) }
            } label: {
                Image(systemName: "gearshape")
            }
            .menuIndicator(.hidden)
            .fixedSize()

            // Invisible button so ⌘Q works while the panel is open (the app has no main menu).
            Button("") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
                .hidden()
                .frame(width: 0)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct EmptyState: View {
    let text: String

    var body: some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
    }
}

/// A `MenuBarExtra` window grows with its content but doesn't shrink back (collapsing a section left
/// the panel floating in an oversized window), so its height is set by hand, keeping the top edge in place.
private struct WindowHeightSync: NSViewRepresentable {
    let height: CGFloat

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard height > 0 else { return }
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            let content = NSRect(x: 0, y: 0, width: window.contentLayoutRect.width, height: height)
            let target = window.frameRect(forContentRect: content).height
            var frame = window.frame
            guard abs(frame.height - target) > 0.5 else { return }
            frame.origin.y += frame.height - target
            frame.size.height = target
            window.setFrame(frame, display: true)
        }
    }
}

private struct SectionHeader: View {
    let title: String
    var systemImage: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage).foregroundStyle(tint)
            }
            Text(title)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.top, 12)
        .padding(.bottom, 3)
    }
}

private struct CollapsibleSectionHeader: View {
    let title: String
    let count: Int
    let isCollapsed: Bool
    let toggle: () -> Void
    let ignore: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .frame(width: 10)
                    Text(title)
                    Text(verbatim: "\(count)")
                        .padding(.horizontal, 5)
                        .background(Capsule().fill(.quaternary))
                    Spacer(minLength: 0)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isCollapsed ? "Expand" : "Collapse")

            Button(action: ignore) {
                Image(systemName: "eye.slash")
                    .font(.caption)
                    .foregroundStyle(isHovered ? .secondary : .tertiary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Ignore this repository")
        }
        .onHover { isHovered = $0 }
        .padding(.horizontal, 4)
        .padding(.top, 12)
        .padding(.bottom, 3)
    }
}

private struct PullRequestRow: View {
    let pr: PullRequest
    var showsRepository = false
    /// The user's own PR: shows its review, checks and merge state instead of the author.
    var isOwn = false

    @State private var isHovered = false

    private func tint(_ color: Color) -> AnyShapeStyle {
        isHovered ? AnyShapeStyle(.white) : AnyShapeStyle(color)
    }

    private var primaryStyle: AnyShapeStyle { isHovered ? AnyShapeStyle(.white) : AnyShapeStyle(.primary) }
    private var secondaryStyle: AnyShapeStyle {
        isHovered ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Button {
                NSWorkspace.shared.open(pr.url)
            } label: {
                details
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 0) {
                ClaudeButton(
                    systemImage: "terminal",
                    help: "Open a Claude session for this PR (no review)",
                    isRowHovered: isHovered
                ) {
                    ClaudeLauncher.start(.session, for: pr)
                }
                if !isOwn {
                    ClaudeButton(
                        systemImage: "sparkles",
                        help: "Review with Claude in Terminal",
                        isRowHovered: isHovered
                    ) {
                        ClaudeLauncher.start(.review, for: pr)
                    }
                }
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 8)
        .rowBackground(isHovered: isHovered)
        .onHover { isHovered = $0 }
        .padding(.vertical, 3)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(pr.title)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(primaryStyle)

            HStack(spacing: 6) {
                // With one host there is nothing to tell apart.
                if PRStore.shared.usesForgejoPullRequests {
                    HostIcon(host: pr.host)
                }
                Text(verbatim: "#\(pr.number)").monospacedDigit()
                if pr.isDraft {
                    Text("Draft")
                        .padding(.horizontal, 4)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(lineWidth: 0.5))
                }
                if showsRepository {
                    Text(pr.repository.name)
                }
                if isOwn {
                    ownStatus
                } else {
                    Text(verbatim: "@\(pr.author.login)")
                }
                Spacer(minLength: 0)
                if isOwn {
                    if pr.threadsAwaitingReplyCount > 0 {
                        Label("\(pr.threadsAwaitingReplyCount)", systemImage: "arrowshape.turn.up.left.fill")
                                    .monospacedDigit()
                            .fontWeight(.semibold)
                            .foregroundStyle(tint(.orange))
                            .help("\(pr.threadsAwaitingReplyCount) open review threads are waiting for your reply")
                    }
                } else if pr.myThreadsCount > 0 {
                    Label("\(pr.answeredThreadsCount)/\(pr.myThreadsCount)", systemImage: "arrowshape.turn.up.left")
                            .monospacedDigit()
                        .fontWeight(pr.allMyThreadsAnswered ? .semibold : .regular)
                        .foregroundStyle(pr.allMyThreadsAnswered ? tint(.green) : secondaryStyle)
                        .help("\(pr.answeredThreadsCount) of your \(pr.myThreadsCount) open review threads have a reply")
                }
                Label("\(pr.commentsCount)", systemImage: "bubble.left")
                    .monospacedDigit()
                    .help(pr.commentsCount == 1 ? "1 comment" : "\(pr.commentsCount) comments")
                Text(pr.age)
            }
            .font(.caption)
            .foregroundStyle(secondaryStyle)
            .labelStyle(CompactLabelStyle())
        }
    }
}

private extension View {
    /// Card behind a list row, filled with the accent color while hovered.
    func rowBackground(isHovered: Bool) -> some View {
        background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isHovered ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary.opacity(0.6)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(.separator, lineWidth: isHovered ? 0 : 0.5)
        )
    }
}

/// A runner's running jobs, then its queued jobs numbered in queue order.
private struct RunnerJobList: View {
    let jobs: [RunnerJob]
    let viewer: String?
    var showsStatusHeaders = true

    var body: some View {
        let running = jobs.filter { $0.status == .running }
        let queued = jobs.filter { $0.status == .queued }

        if showsStatusHeaders && !running.isEmpty {
            SectionHeader(title: "Running", systemImage: "play.circle.fill", tint: .green)
        }
        ForEach(running) { RunnerJobRow(job: $0, isOwn: isOwn($0)) }

        if showsStatusHeaders && !queued.isEmpty {
            SectionHeader(title: "Queued", systemImage: "hourglass", tint: .orange)
        }
        ForEach(Array(queued.enumerated()), id: \.element.id) { index, job in
            RunnerJobRow(job: job, position: index + 1, isOwn: isOwn(job))
        }
    }

    /// `viewer` is a GitHub login; the same name on Forgejo may be somebody else.
    private func isOwn(_ job: RunnerJob) -> Bool {
        job.host == .github && job.actor == viewer
    }
}

/// A job on a runner: what it builds, where it comes from, and how long it has been running or waiting.
private struct RunnerJobRow: View {
    let job: RunnerJob
    /// Place in the queue, for queued jobs.
    var position: Int?
    /// Started by the user.
    var isOwn = false

    @State private var isHovered = false

    private var primaryStyle: AnyShapeStyle { isHovered ? AnyShapeStyle(.white) : AnyShapeStyle(.primary) }
    private var secondaryStyle: AnyShapeStyle {
        isHovered ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary)
    }

    var body: some View {
        Button {
            NSWorkspace.shared.open(job.url)
        } label: {
            HStack(spacing: 10) {
                indicator
                details.frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .rowBackground(isHovered: isHovered)
        .onHover { isHovered = $0 }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var indicator: some View {
        Group {
            if let position {
                Text(verbatim: "\(position)")
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(isHovered ? AnyShapeStyle(.white) : AnyShapeStyle(.orange))
            } else {
                Image(systemName: "gearshape.2.fill")
                    .foregroundStyle(isHovered ? AnyShapeStyle(.white) : AnyShapeStyle(.green))
                    // A still frame catches the pulse anywhere between faint and full.
                    .symbolEffect(.pulse, isActive: !isHovered && Demo.snapshotPath == nil)
            }
        }
        .frame(width: 22)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(job.title)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .fontWeight(isOwn ? .semibold : .regular)
                .foregroundStyle(primaryStyle)
                .help(job.branch.map { "Branch: \($0)" } ?? "")

            HStack(spacing: 6) {
                Text(job.repositoryName)
                Text(verbatim: "\(job.workflowName) › \(job.name)")
                    .truncationMode(.middle)
                    .layoutPriority(-1)
                // Shown only when it tells something: with a single runner its name is the label itself.
                if let runner = job.runnerName, runner != job.label {
                    Label(runner, systemImage: "desktopcomputer").help("Runner")
                }
                if let actor = job.actor {
                    Text(verbatim: isOwn ? "you" : "@\(actor)")
                }
                Spacer(minLength: 0)
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Label(Self.duration(from: job.since, to: context.date),
                          systemImage: job.status == .running ? "timer" : "clock")
                        .monospacedDigit()
                        .help(job.status == .running ? "Running for" : "Waiting for")
                }
            }
            .lineLimit(1)
            .font(.caption)
            .foregroundStyle(secondaryStyle)
            .labelStyle(CompactLabelStyle())
        }
    }

    /// "<1m", "12m", "1h 05m".
    private static func duration(from start: Date, to end: Date) -> String {
        let minutes = max(Int(end.timeIntervalSince(start)) / 60, 0)
        switch minutes {
        case 0: return "<1m"
        case ..<60: return "\(minutes)m"
        default: return String(format: "%dh %02dm", minutes / 60, minutes % 60)
        }
    }
}

/// Icon and title with a tighter gap than the default label style, for the metadata line.
private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
    }
}

private extension PullRequestRow {
    /// Review decision, checks and conflicts of the user's own PR.
    @ViewBuilder
    var ownStatus: some View {
        switch pr.reviewDecision {
        case .approved:
            Label("Approved", systemImage: "checkmark.seal.fill").foregroundStyle(tint(.green))
        case .changesRequested:
            Label("Changes requested", systemImage: "exclamationmark.bubble.fill").foregroundStyle(tint(.red))
        case .reviewRequired:
            Label("Needs review", systemImage: "eye")
        case nil:
            EmptyView()
        }

        switch pr.checks {
        case .success:
            Label("CI", systemImage: "checkmark.circle.fill").foregroundStyle(tint(.green)).help("Checks passed")
        case .failure:
            Label("CI", systemImage: "xmark.circle.fill").foregroundStyle(tint(.red)).help("Checks failed")
        case .pending:
            Label("CI", systemImage: "clock").foregroundStyle(tint(.orange)).help("Checks running")
        case nil:
            EmptyView()
        }

        if pr.hasConflicts {
            Label("Conflicts", systemImage: "exclamationmark.triangle.fill").foregroundStyle(tint(.orange))
        }
    }
}

/// Round icon button that opens Terminal with Claude Code for the PR.
private struct ClaudeButton: View {
    let systemImage: String
    let help: String
    let isRowHovered: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 30, height: 30)
                .foregroundStyle(isRowHovered ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .background(
                    Circle().fill(isHovered ? AnyShapeStyle(.white.opacity(0.25)) : AnyShapeStyle(.clear))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}
