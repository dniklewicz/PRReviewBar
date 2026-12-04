import SwiftUI

/// Preferences that tie the app to a particular person, team or machine.
struct SettingsView: View {
    @Bindable var store: PRStore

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
                        TextField("Label", text: binding(for: runner.id, \.label), prompt: Text("Runner label"))
                        TextField("Scope", text: binding(for: runner.id, \.scope), prompt: Text("Owner or owner/repo"))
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
                    store.runners.append(RunnerConfiguration(scope: store.runners.last?.scope ?? ""))
                }
            } header: {
                Text("Self-hosted runners")
            } footer: {
                Text("Shows a tab with the GitHub Actions jobs running on, or waiting for, runners with these labels. The scope is an organization or user account, whose workflow files are searched for the label, or a single repository as owner/repo. Leave the list empty to hide the tab.")
                    .settingsFootnote()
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
    /// A binding to one field of a runner, found by id so that removing a row can't leave a binding to a
    /// stale index behind.
    func binding(
        for id: RunnerConfiguration.ID,
        _ field: WritableKeyPath<RunnerConfiguration, String> & Sendable
    ) -> Binding<String> {
        let store = store
        return Binding(
            get: { store.runners.first { $0.id == id }?[keyPath: field] ?? "" },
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
