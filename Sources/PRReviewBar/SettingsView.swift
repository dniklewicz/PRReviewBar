import SwiftUI

/// Preferences that tie the app to a particular person, team or machine.
struct SettingsView: View {
    @Bindable var store: PRStore
    @Bindable private var updater = Updater.shared

    var body: some View {
        Form {
            Section {
                TextField("Starred authors", text: $store.priorityAuthorsText, prompt: Text("octocat, hubot"))
            } header: {
                Text("Review queue")
            } footer: {
                Text("GitHub logins, separated by commas or spaces. Their PRs are pinned at the top of the queue and marked ⭐ in notifications.")
                    .settingsFootnote()
            }

            Section {
                TextField("Ignored repositories", text: $store.ignoredRepositoriesText, prompt: Text("owner/repo, owner/another-repo"))
            } header: {
                Text("Ignore list")
            } footer: {
                Text("Repository names (owner/repo), separated by commas or spaces. PRs from starred authors still appear.")
                    .settingsFootnote()
            }

            Section {
                TextField("Projects folder", text: $store.projectsFolder, prompt: Text("~"))
                TextField("Review prompt", text: $store.reviewPrompt, prompt: Text(ClaudeLauncher.defaultReviewPrompt))
            } header: {
                Text("Claude Code")
            } footer: {
                Text("A clone named like the PR's repository inside the projects folder becomes the session's working directory. In the review prompt, {url} stands for the PR's URL.")
                    .settingsFootnote()
            }

            Section {
                ForEach(store.runners) { runner in
                    HStack(spacing: 8) {
                        if store.usesForgejo || runner.host == .forgejo {
                            Picker("Host", selection: binding(for: runner.id, \.host, default: .github)) {
                                ForEach([ForgeHost.github, .forgejo], id: \.self) { Text($0.name) }
                            }
                            .frame(width: 100)
                        }
                        TextField("Label", text: binding(for: runner.id, \.label, default: ""), prompt: Text("Runner label"))
                        TextField("Scope", text: binding(for: runner.id, \.scope, default: ""), prompt: Text("Owner or owner/repo"))
                        Button {
                            store.runners.removeAll { $0.id == runner.id }
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove this runner")
                    }
                    .labelsHidden()
                }
                Button("Add Runner") {
                    // Runners of one team usually share an owner.
                    let last = store.runners.last
                    store.runners.append(RunnerConfiguration(host: last?.host ?? .github, scope: last?.scope ?? ""))
                }
            } header: {
                Text("Self-hosted runners")
            } footer: {
                Text("Shows a tab with the Actions jobs running on, or waiting for, runners with these labels. The scope is an organization or user account, whose workflow files are searched for the label, or a single repository as owner/repo. Leave the list empty to hide the tab.")
                    .settingsFootnote()
            }

            Section {
                TextField("Server", text: $store.forgejoServer, prompt: Text(verbatim: "https://git.example.com"))
                if store.usesForgejo {
                    SecureField("Access token", text: Binding(
                        get: { store.forgejoToken },
                        set: { store.setForgejoToken($0) }
                    ))
                    TextField("Login", text: $store.forgejoLogin, prompt: Text("Only for pull requests"))
                }
            } header: {
                Text("Forgejo (optional)")
            } footer: {
                Text("Set a server to follow its runners too: each runner above then gets a choice of GitHub or Forgejo. With your login there, its pull requests join the review queue and your PRs. The token needs read access to repositories, and for pull requests also to issues. It is kept in your keychain.")
                    .settingsFootnote()
            }

            if updater.canUpdate {
                Section {
                    Toggle("Install updates automatically", isOn: $updater.installAutomatically)
                    LabeledContent("Version \(updater.currentVersion)") {
                        HStack(spacing: 8) {
                            updateStatus
                            Button("Check Now") {
                                Task { await updater.check() }
                            }
                            .disabled(updater.state == .checking || updater.isInstalling)
                        }
                    }
                } header: {
                    Text("Updates")
                } footer: {
                    Text("New versions come from the app's releases on GitHub, downloaded with gh, checked every few hours. Installing one relaunches the app. With automatic installs off, an Update button shows in the panel instead.")
                        .settingsFootnote()
                }
            }
        }
        .formStyle(.grouped)
        // The form scrolls, and the window can be made taller: a long runner list would push a window sized to
        // its content past the bottom of the screen.
        .frame(width: 480)
        .frame(minHeight: 360, idealHeight: 560, maxHeight: .infinity)
    }
}

private extension SettingsView {
    @ViewBuilder
    var updateStatus: some View {
        switch updater.state {
        case .idle:
            EmptyView()
        case .checking:
            ProgressView().controlSize(.small)
        case .upToDate:
            Text("Up to date").foregroundStyle(.secondary)
        case .available(let release):
            Button("Install \(release.version)") {
                Task { await updater.install() }
            }
        case .installing(let release):
            Text("Installing \(release.version)…").foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .lineLimit(2)
                .help(message)
        }
    }

    /// A binding to one field of a runner, found by id so that removing a row can't leave a binding to a
    /// stale index behind.
    func binding<Value: Sendable>(
        for id: RunnerConfiguration.ID,
        _ field: WritableKeyPath<RunnerConfiguration, Value> & Sendable,
        default defaultValue: Value
    ) -> Binding<Value> {
        let store = store
        return Binding(
            get: { store.runners.first { $0.id == id }?[keyPath: field] ?? defaultValue },
            set: { value in
                guard let index = store.runners.firstIndex(where: { $0.id == id }) else { return }
                store.runners[index][keyPath: field] = value
            }
        )
    }
}

private extension Text {
    func settingsFootnote() -> some View {
        font(.caption)
            .foregroundStyle(.secondary)
            // A grouped form lays footers out trailing; these read better as a left-aligned paragraph.
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
