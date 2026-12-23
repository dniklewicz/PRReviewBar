import Foundation

/// Where pull requests and runner jobs come from.
enum ForgeHost: String, Codable, Sendable {
    case github, forgejo

    var name: String {
        switch self {
        case .github: "GitHub"
        case .forgejo: "Forgejo"
        }
    }
}

/// The runners with one label on one host; the panel shows a queue for each.
struct RunnerGroup: Hashable, Sendable {
    let host: ForgeHost
    let label: String
}

/// A self-hosted runner to follow, as set in Settings.
struct RunnerConfiguration: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var host = ForgeHost.github
    /// A label the runner has, as `runs-on` names it in workflows.
    var label = ""
    /// Where the workflows using the runner live: an organization or user account, whose workflow files are
    /// searched for the label, or a single `owner/repo`.
    var scope = ""

    var trimmedLabel: String { label.trimmingCharacters(in: .whitespaces) }
    var trimmedScope: String { scope.trimmingCharacters(in: .whitespaces) }
    var isComplete: Bool { !trimmedLabel.isEmpty && !trimmedScope.isEmpty }
    var group: RunnerGroup { RunnerGroup(host: host, label: trimmedLabel) }
    /// Names the lookup behind a GitHub runner; editing the label or scope gives a new one.
    var searchKey: String { "\(trimmedScope.lowercased()) \(trimmedLabel.lowercased())" }
}

extension RunnerConfiguration {
    /// Settings saved before Forgejo was supported have no host.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        host = try container.decodeIfPresent(ForgeHost.self, forKey: .host) ?? .github
        label = try container.decode(String.self, forKey: .label)
        scope = try container.decode(String.self, forKey: .scope)
    }
}

/// The repositories found for a runner, kept between launches.
struct RunnerRepositories: Codable, Sendable {
    var repositories: [String]
    var updated: Date
}

/// A GitHub or Forgejo Actions job waiting for, or running on, a self-hosted runner.
struct RunnerJob: Identifiable, Hashable, Sendable {
    enum Status: Sendable {
        case queued, running
    }

    /// A job can need more than one followed label, so the label is part of its identity.
    var id: String { "\(host.rawValue)/\(label)/\(jobID)" }
    let host: ForgeHost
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

    var group: RunnerGroup { RunnerGroup(host: host, label: label) }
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

    private struct WorkflowsResponse: Decodable {
        struct Payload: Decodable {
            struct Owner: Decodable {
                struct Repositories: Decodable {
                    struct PageInfo: Decodable {
                        let hasNextPage: Bool
                        let endCursor: String?
                    }
                    struct Repository: Decodable {
                        struct Tree: Decodable {
                            struct Entry: Decodable {
                                struct Blob: Decodable {
                                    let text: String?
                                }
                                let object: Blob?
                            }
                            let entries: [Entry]?
                        }
                        let nameWithOwner: String
                        let workflows: Tree?
                    }
                    let pageInfo: PageInfo
                    let nodes: [Repository]
                }
                let repositories: Repositories
            }
            let repositoryOwner: Owner?
        }
        let data: Payload
    }

    /// The account's repositories with the text of their workflow files, a page at a time.
    private static let workflowsQuery = """
        query($owner: String!, $after: String) {
          repositoryOwner(login: $owner) {
            repositories(first: 50, after: $after, isArchived: false) {
              pageInfo { hasNextPage endCursor }
              nodes {
                nameWithOwner
                workflows: object(expression: "HEAD:.github/workflows") {
                  ... on Tree { entries { object { ... on Blob { text } } } }
                }
              }
            }
          }
        }
        """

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

    /// Repositories whose workflow files name the label: in `scope` when it is an `owner/repo`, or across the
    /// organization or user account `scope`, from its repositories' workflow files on the default branch. Callers
    /// cache the result, since it reads every repository of the account.
    ///
    /// Code search would be one request, but it leaves out most repositories it hasn't indexed, private ones above
    /// all, so it found one repository of twenty.
    static func discoverRepositories(label: String, scope: String) async throws -> [String] {
        if scope.contains("/") { return [scope] }

        let pattern = labelPattern(label)
        var found: [String] = []
        var cursor: String?
        repeat {
            var arguments = ["api", "graphql", "-f", "query=\(workflowsQuery)", "-f", "owner=\(scope)"]
            if let cursor { arguments += ["-f", "after=\(cursor)"] }
            let data = try await GitHub.run(arguments)
            guard let repositories = try decoder.decode(WorkflowsResponse.self, from: data).data.repositoryOwner?
                .repositories
            else { throw GitHubError.commandFailed("No GitHub account named \(scope)") }

            for repository in repositories.nodes {
                let texts = repository.workflows?.entries?.compactMap(\.object?.text) ?? []
                if texts.contains(where: { pattern.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }) {
                    found.append(repository.nameWithOwner)
                }
            }
            cursor = repositories.pageInfo.hasNextPage ? repositories.pageInfo.endCursor : nil
        } while cursor != nil
        return found.sorted()
    }

    /// The label as a YAML value in a workflow: `runs-on: local`, `[self-hosted, local]`, a `- local` list item, or
    /// quoted anywhere, as in an expression. Not inside other text, so `/usr/local/bin` or "a local server" in a
    /// step don't count. GitHub matches labels case-insensitively.
    private static func labelPattern(_ label: String) -> NSRegularExpression {
        let label = NSRegularExpression.escapedPattern(for: label)
        let pattern = #"(?:[:\[,]|^\s*-)\s*"# + label + #"\s*(?:$|[,\]#])|["']"# + label + #"["']"#
        // The label is escaped, so the pattern always compiles.
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .anchorsMatchLines])
    }

    /// Jobs asking for any of the labels, each repository checked (with `jobs`) for the labels it may use.
    static func fetch(
        labelsByRepository: [String: Set<String>],
        jobs: @escaping @Sendable (_ repository: String, _ labels: Set<String>) async throws -> [RunnerJob]
    ) async throws -> [RunnerJob] {
        let results = try await withThrowingTaskGroup(of: Result<[RunnerJob], Error>.self) { group in
            for (repository, labels) in labelsByRepository {
                group.addTask {
                    do {
                        return .success(try await jobs(repository, labels))
                    } catch let error as URLError {
                        // The server can't be reached, so don't wait for every repository to time out.
                        throw error
                    } catch {
                        return .failure(error)
                    }
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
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
        return jobs
    }

    /// Running jobs first (longest running on top), then queued jobs in the order they were queued.
    static func sorted(_ jobs: [RunnerJob]) -> [RunnerJob] {
        jobs.sorted { lhs, rhs in
            if lhs.status != rhs.status { return lhs.status == .running }
            return lhs.since < rhs.since
        }
    }

    /// The jobs of a GitHub repository.
    @Sendable static func jobs(in repository: String, labels: Set<String>) async throws -> [RunnerJob] {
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
                            host: .github,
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
