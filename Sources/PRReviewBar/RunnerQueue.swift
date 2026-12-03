import Foundation

/// A self-hosted runner to follow, as set in Settings.
struct RunnerConfiguration: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    /// A label the runner has, as `runs-on` names it in workflows.
    var label = ""
    /// Where the workflows using the runner live: an organization or user account, whose workflow files are
    /// searched for the label, or a single `owner/repo`.
    var scope = ""

    var trimmedLabel: String { label.trimmingCharacters(in: .whitespaces) }
    var trimmedScope: String { scope.trimmingCharacters(in: .whitespaces) }
    var isComplete: Bool { !trimmedLabel.isEmpty && !trimmedScope.isEmpty }
    /// Names the lookup behind the runner; editing the label or scope gives a new one.
    var searchKey: String { "\(trimmedScope.lowercased()) \(trimmedLabel.lowercased())" }
}

/// What code search found for a runner, kept between launches.
struct RunnerRepositories: Codable, Sendable {
    var repositories: [String]
    var updated: Date
}

/// A GitHub Actions job waiting for, or running on, a self-hosted runner.
struct RunnerJob: Identifiable, Hashable, Sendable {
    enum Status: Sendable {
        case queued, running
    }

    /// A job can need more than one followed label, so the label is part of its identity.
    var id: String { "\(label)/\(jobID)" }
    let jobID: Int
    /// The followed runner label (as set in Settings) this job asks for.
    let label: String
    let name: String
    let workflowName: String
    /// nameWithOwner
    let repository: String
    let branch: String?
    /// The run's title: the PR title or the commit message.
    let title: String
    let actor: String?
    let url: URL
    let status: Status
    let runnerName: String?
    let createdAt: Date
    let startedAt: Date?

    var repositoryName: String { repository.split(separator: "/").last.map(String.init) ?? repository }

    /// When the job started waiting, or started running.
    var since: Date { status == .running ? (startedAt ?? createdAt) : createdAt }
}

/// Jobs for self-hosted runner labels, gathered from the workflow runs of the repositories that use them.
///
/// Listing runners and their jobs needs admin rights on the organization or repository, so the queue is put
/// together from the repositories' active workflow runs instead.
enum RunnerQueue {
    /// Run states that can still have jobs waiting for or holding a runner.
    private static let activeRunStatuses: Set<String> = ["queued", "in_progress", "waiting", "pending", "requested"]

    private struct Account: Decodable {
        /// "User" or "Organization".
        let type: String
    }

    private struct SearchResponse: Decodable {
        struct Item: Decodable {
            struct Repository: Decodable {
                let fullName: String
            }
            let repository: Repository
        }
        let items: [Item]
    }

    private struct RunsResponse: Decodable {
        struct Run: Decodable {
            struct Actor: Decodable {
                let login: String
            }
            let id: Int
            let status: String?
            let displayTitle: String?
            let headBranch: String?
            let triggeringActor: Actor?
            let actor: Actor?
        }
        let workflowRuns: [Run]
    }

    private struct JobsResponse: Decodable {
        struct Job: Decodable {
            let id: Int
            let name: String
            let status: String
            let labels: [String]
            let runnerName: String?
            let createdAt: Date
            let startedAt: Date?
            let htmlUrl: URL?
            let workflowName: String?
        }
        let jobs: [Job]
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Repositories whose workflow files mention the label: in `scope` when it is an `owner/repo`, or found with
    /// code search across the organization or user account `scope`. Code search allows only a few requests a
    /// minute, so callers cache the result.
    static func discoverRepositories(label: String, scope: String) async throws -> [String] {
        if scope.contains("/") { return [scope] }

        // Code search names organizations and users with different qualifiers.
        let account = try decoder.decode(Account.self, from: try await GitHub.run(["api", "users/\(scope)"]))
        let qualifier = account.type == "Organization" ? "org" : "user"
        let query = "\(label) \(qualifier):\(scope) path:.github/workflows"
        let data = try await GitHub.run(["api", "-X", "GET", "search/code", "-f", "q=\(query)", "-f", "per_page=100"])
        let response = try decoder.decode(SearchResponse.self, from: data)
        return Set(response.items.map(\.repository.fullName)).sorted()
    }

    /// Jobs asking for any of the labels, each repository checked for the labels whose workflows it holds.
    /// Running jobs first (longest running on top), then queued jobs in the order they were queued.
    static func fetch(labelsByRepository: [String: Set<String>]) async throws -> [RunnerJob] {
        let results = await withTaskGroup(of: Result<[RunnerJob], Error>.self) { group in
            for (repository, labels) in labelsByRepository {
                group.addTask {
                    do { return .success(try await RunnerQueue.jobs(in: repository, labels: labels)) } catch { return .failure(error) }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }

        // One inaccessible repository shouldn't hide the rest of the queue; fail only when every request failed.
        var jobs: [RunnerJob] = []
        var firstError: Error?
        var anySucceeded = false
        for result in results {
            switch result {
            case .success(let repositoryJobs):
                jobs += repositoryJobs
                anySucceeded = true
            case .failure(let error):
                firstError = firstError ?? error
            }
        }
        if !anySucceeded, let firstError { throw firstError }

        return jobs.sorted { lhs, rhs in
            if lhs.status != rhs.status { return lhs.status == .running }
            return lhs.since < rhs.since
        }
    }

    private static func jobs(in repository: String, labels: Set<String>) async throws -> [RunnerJob] {
        // The newest runs come first; active ones are recent, so one page covers them.
        let runsData = try await GitHub.run(["api", "repos/\(repository)/actions/runs?per_page=30"])
        let runs = try decoder.decode(RunsResponse.self, from: runsData).workflowRuns
            .filter { activeRunStatuses.contains($0.status ?? "") }

        return try await withThrowingTaskGroup(of: [RunnerJob].self) { group in
            for run in runs {
                group.addTask {
                    let data = try await GitHub.run(["api", "repos/\(repository)/actions/runs/\(run.id)/jobs?per_page=100"])
                    return try decoder.decode(JobsResponse.self, from: data).jobs.flatMap { job -> [RunnerJob] in
                        guard let url = job.htmlUrl else { return [] }
                        let status: RunnerJob.Status
                        switch job.status {
                        case "queued": status = .queued
                        case "in_progress": status = .running
                        default: return []
                        }
                        // GitHub matches runner labels case-insensitively.
                        let matching = labels.sorted().filter { label in
                            job.labels.contains { $0.caseInsensitiveCompare(label) == .orderedSame }
                        }
                        return matching.map { label in RunnerJob(
                            jobID: job.id,
                            label: label,
                            name: job.name,
                            workflowName: job.workflowName ?? "",
                            repository: repository,
                            branch: run.headBranch,
                            title: run.displayTitle ?? job.name,
                            actor: (run.triggeringActor ?? run.actor)?.login,
                            url: url,
                            status: status,
                            runnerName: job.runnerName.flatMap { $0.isEmpty ? nil : $0 },
                            createdAt: job.createdAt,
                            // GitHub fills started_at for queued jobs too; it only means something once running.
                            startedAt: status == .running ? job.startedAt : nil
                        ) }
                    }
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }
    }
}
