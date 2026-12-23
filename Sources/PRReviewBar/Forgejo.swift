import Foundation
import Security

enum ForgejoError: LocalizedError {
    case invalidAddress
    case missingToken
    case requestFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidAddress: "Forgejo: the server address has to be an https:// URL"
        case .missingToken: "Forgejo: add an access token in Settings"
        case .requestFailed(let message): "Forgejo: \(message)"
        }
    }
}

/// Pull requests and the Actions queue of a Forgejo server, read through its REST API.
///
/// As on GitHub, listing runners needs admin rights, so the queue is put together from the repositories' active runs.
struct Forgejo: Sendable {
    typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let server: URL
    private let token: String
    private let load: Load

    init(address: String, token: String, load: @escaping Load = Forgejo.send) throws {
        guard let server = Self.serverURL(address) else { throw ForgejoError.invalidAddress }
        guard !token.isEmpty else { throw ForgejoError.missingToken }
        self.server = server
        self.token = token
        self.load = load
    }

    /// The address as typed, with or without a scheme. Only https: the token goes with every request.
    static func serverURL(_ address: String) -> URL? {
        let address = address.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: address.contains("://") ? address : "https://\(address)"),
              url.scheme?.lowercased() == "https", url.host()?.isEmpty == false
        else { return nil }
        return url
    }

    private struct SearchResponse: Decodable {
        struct Repository: Decodable {
            let fullName: String
            let hasActions: Bool?
            let archived: Bool?
        }
        let data: [Repository]
    }

    private struct RunsResponse: Decodable {
        struct Run: Decodable {
            struct User: Decodable {
                let login: String
            }
            let id: Int
            let title: String?
            let workflowId: String?
            let prettyref: String?
            let triggerUser: User?
            let created: Date
            let started: Date?
            let htmlUrl: URL?
        }
        let workflowRuns: [Run]
    }

    private struct Job: Decodable {
        struct Step: Decodable {
            let started: Date?
        }
        let id: Int
        let name: String
        let status: String
        let runsOn: [String]?
        let htmlUrl: URL?
        /// Only in the answer for a single job.
        let steps: [Step]?
    }

    private struct Failure: Decodable {
        let message: String
    }

    /// `scope` itself when it is an `owner/repo`, otherwise the owner's repositories with Actions turned on. Their
    /// workflow files aren't read: a server of one's own has no request budget to save.
    func discoverRepositories(scope: String) async throws -> [String] {
        if scope.contains("/") { return [scope] }

        let pageSize = 50
        var found: [String] = []
        var page = 1
        while true {
            // "owner/" searches by the owner's name, which a public server with thousands of repositories needs. It
            // can match more than that one owner.
            let response: SearchResponse = try await get(
                "repos/search", [("q", "\(scope)/"), ("limit", "\(pageSize)"), ("page", "\(page)")]
            )
            found += response.data
                .filter { $0.hasActions == true && $0.archived != true }
                .map(\.fullName)
                .filter { $0.lowercased().hasPrefix("\(scope.lowercased())/") }
            // The server may allow smaller pages than asked for, so only an empty one is surely past the end.
            if response.data.isEmpty { return found.sorted() }
            page += 1
        }
    }

    /// Jobs of the repository running on, or waiting for, a runner with one of the labels.
    func jobs(in repository: String, labels: Set<String>) async throws -> [RunnerJob] {
        // A run with a job in either state is "running" or "waiting" itself.
        let runs: RunsResponse = try await get(
            "repos/\(repository)/actions/runs",
            [("status", "running"), ("status", "waiting"), ("limit", "50"), ("page", "1")]
        )
        return try await withThrowingTaskGroup(of: [RunnerJob].self) { group in
            for run in runs.workflowRuns {
                group.addTask { try await jobs(of: run, in: repository, labels: labels) }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }
    }

    private func jobs(of run: RunsResponse.Run, in repository: String, labels: Set<String>) async throws -> [RunnerJob] {
        let jobs: [Job] = try await get("repos/\(repository)/actions/runs/\(run.id)/jobs")
        var result: [RunnerJob] = []
        for job in jobs {
            let status: RunnerJob.Status
            switch job.status {
            case "waiting": status = .queued
            case "running": status = .running
            default: continue  // "blocked" waits for another job, not for a runner
            }
            let matching = labels.sorted().filter { label in
                (job.runsOn ?? []).contains { $0.caseInsensitiveCompare(label) == .orderedSame }
            }
            guard !matching.isEmpty, let url = job.htmlUrl ?? run.htmlUrl else { continue }

            var startedAt: Date?
            if status == .running {
                // The list has no times. The run's start is too early for a job that had to wait for a runner.
                let details: Job? = try? await get("repos/\(repository)/actions/jobs/\(job.id)")
                startedAt = details?.steps?.compactMap(\.started).min() ?? run.started
            }
            result += matching.map { label in RunnerJob(
                host: .forgejo,
                jobID: job.id,
                label: label,
                name: job.name,
                workflowName: run.workflowId.map { ($0 as NSString).deletingPathExtension } ?? "",
                repository: repository,
                branch: run.prettyref,
                title: run.title ?? job.name,
                actor: run.triggerUser?.login,
                url: url,
                status: status,
                runnerName: nil,
                createdAt: run.created,
                startedAt: startedAt
            ) }
        }
        return result
    }

    // MARK: Pull requests

    /// Where the server lists the pull requests waiting for the user's review.
    var reviewRequestsURL: URL {
        server.appending(path: "pulls").appending(queryItems: [URLQueryItem(name: "type", value: "review_requested")])
    }

    private struct User: Decodable {
        let login: String
    }

    private struct FoundPullRequest: Decodable, Hashable {
        struct Repository: Decodable, Hashable {
            let fullName: String
        }
        let number: Int
        let repository: Repository
    }

    private struct Pull: Decodable {
        struct Head: Decodable {
            let sha: String
        }
        struct Base: Decodable {
            struct Repository: Decodable {
                let sshUrl: String?
            }
            let ref: String
            let repo: Repository?
        }
        let title: String
        let htmlUrl: URL
        let draft: Bool?
        let mergeable: Bool?
        let updatedAt: Date
        let user: User?
        let comments: Int?
        let reviewComments: Int?
        let head: Head
        let base: Base
    }

    private struct Review: Decodable {
        let id: Int
        let state: String
        let user: User?
        let commentsCount: Int?
        let dismissed: Bool?
    }

    private struct ReviewComment: Decodable {
        let id: Int
        let path: String
        let position: Int?
        let originalPosition: Int?
        let user: User?
        /// Set once the thread is resolved.
        let resolver: User?
    }

    private struct CombinedStatus: Decodable {
        let state: String
    }

    /// The same lists as `GitHub.fetchQueue()`. `login` is the token's owner: asking the server for it would need
    /// one more permission.
    func fetchQueue(login: String) async throws -> GitHub.Queue {
        async let requestedPulls = search("review_requested")
        async let reviewedPulls = search("reviewed")
        async let ownPulls = search("created")
        let (requested, reviewed, own) = try await (requestedPulls, reviewedPulls, ownPulls)

        let pulls = try await withThrowingTaskGroup(of: (FoundPullRequest, PullRequest).self) { group in
            for found in Set(requested + reviewed + own) {
                group.addTask { (found, try await pullRequest(found, login: login)) }
            }
            return try await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        func newestFirst(_ found: [FoundPullRequest]) -> [PullRequest] {
            found.compactMap { pulls[$0] }.sorted { $0.updatedAt > $1.updatedAt }
        }
        let ownSet = Set(own)
        let requests = newestFirst(requested).filter { !$0.isDraft }
        let requestedURLs = Set(requests.map(\.url))
        return GitHub.Queue(
            reviewRequests: requests,
            answered: newestFirst(reviewed.filter { !ownSet.contains($0) })
                .filter { $0.allMyThreadsAnswered && !requestedURLs.contains($0.url) },
            mine: newestFirst(own),
            viewer: login
        )
    }

    /// Open pull requests the token's owner is related to in the given way.
    private func search(_ relation: String) async throws -> [FoundPullRequest] {
        try await get("repos/issues/search", [
            ("type", "pulls"), ("state", "open"), (relation, "true"), ("limit", "50"), ("page", "1"),
        ])
    }

    private func pullRequest(_ found: FoundPullRequest, login: String) async throws -> PullRequest {
        let repository = found.repository.fullName
        let path = "repos/\(repository)/pulls/\(found.number)"
        async let pullRequest: Pull = get(path)
        async let allReviews: [Review] = get("\(path)/reviews", [("limit", "50"), ("page", "1")])
        let (pull, reviews) = try await (pullRequest, allReviews)

        async let combined: CombinedStatus = get("repos/\(repository)/commits/\(pull.head.sha)/status")
        let threads = try await threads(in: reviews.filter { ($0.commentsCount ?? 0) > 0 }, of: path)
        let status = try await combined

        func isMe(_ user: User?) -> Bool { user?.login.caseInsensitiveCompare(login) == .orderedSame }
        let mine = threads.filter { isMe($0.first?.user) }

        // Each reviewer's latest verdict; a plain comment doesn't replace it. Requests are in the list of reviews too:
        // the pull request's own requested_reviewers also names those who have already reviewed. A team has no user.
        var verdicts: [String: String] = [:]
        var requested: Set<String> = []
        for review in reviews.sorted(by: { $0.id < $1.id }) where review.dismissed != true {
            let login = review.user?.login ?? ""
            switch review.state {
            case "REQUEST_REVIEW": requested.insert(login)
            case "APPROVED", "REQUEST_CHANGES":
                requested.remove(login)
                verdicts[login] = review.state
            default: break
            }
        }
        func reviewers(_ state: String) -> [String] { verdicts.filter { $0.value == state }.keys.sorted() }
        let approvers = reviewers("APPROVED")
        let changeRequesters = reviewers("REQUEST_CHANGES")

        let checks: PullRequest.CheckState? = switch status.state {
        case "success", "warning", "skipped": .success
        case "failure", "error": .failure
        case "pending": .pending
        default: nil  // empty without any status
        }

        return PullRequest(
            number: found.number,
            title: pull.title,
            url: pull.htmlUrl,
            isDraft: pull.draft ?? false,
            updatedAt: pull.updatedAt,
            repository: .init(nameWithOwner: repository),
            author: .init(login: pull.user?.login ?? "ghost"),
            commentsCount: (pull.comments ?? 0) + (pull.reviewComments ?? 0),
            myThreadsCount: mine.count,
            answeredThreadsCount: mine.count { !isMe($0.last?.user) },
            threadsAwaitingReplyCount: threads.count { !isMe($0.last?.user) },
            reviewDecision: !changeRequesters.isEmpty ? .changesRequested
                : !requested.isEmpty ? .reviewRequired
                : !approvers.isEmpty ? .approved : nil,
            checks: checks,
            // Forgejo also calls a draft unmergeable, whether or not it conflicts.
            hasConflicts: pull.mergeable == false && pull.draft != true,
            approvers: approvers,
            changeRequesters: changeRequesters,
            host: .forgejo,
            checkoutHint: "This pull request is on a Forgejo server, which gh can't read. Get its commits with "
                + "`git fetch \(pull.base.repo?.sshUrl ?? "origin") refs/pull/\(found.number)/head` and compare them with "
                + "the \(pull.base.ref) branch of the same repository."
        )
    }

    /// Unresolved review threads, comments oldest first. A reply belongs to the review it answers, so a thread is the
    /// review's comments on one line.
    private func threads(in reviews: [Review], of path: String) async throws -> [[ReviewComment]] {
        try await withThrowingTaskGroup(of: [[ReviewComment]].self) { group in
            for review in reviews {
                group.addTask {
                    let comments: [ReviewComment] = try await get("\(path)/reviews/\(review.id)/comments")
                    return Dictionary(grouping: comments) {
                        "\($0.path):\($0.position ?? 0):\($0.originalPosition ?? 0)"
                    }
                    .values
                    .filter { thread in !thread.contains { $0.resolver != nil } }
                    .map { $0.sorted { $0.id < $1.id } }
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }
    }

    // MARK: Requests

    private func get<Value: Decodable>(_ path: String, _ query: [(String, String)] = []) async throws -> Value {
        var url = server.appending(path: "api/v1/\(path)")
        if !query.isEmpty { url.append(queryItems: query.map { URLQueryItem(name: $0.0, value: $0.1) }) }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("token \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await load(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status != 401 else { throw ForgejoError.requestFailed("the server didn't accept the access token") }
        guard status == 200 else {
            let message = (try? JSONDecoder().decode(Failure.self, from: data))?.message
            throw ForgejoError.requestFailed(message.flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Value.self, from: data)
    }

    /// Never follows a redirect, which could take the token to another server.
    private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }

    private static let session = URLSession(configuration: .ephemeral, delegate: RedirectBlocker(), delegateQueue: nil)

    static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

/// The Forgejo access token, in the login keychain.
enum ForgejoToken {
    private static var query: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "com.dniklewicz.PRReviewBar.forgejo",
            kSecAttrAccount: "access-token",
        ]
    }

    /// May block on a keychain prompt: the app is ad-hoc signed, so after an update macOS asks again whether it may
    /// read the item.
    static func read() -> String? {
        var result: CFTypeRef?
        let query = query.merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// An empty token removes the item. False when the keychain refused.
    static func save(_ token: String) -> Bool {
        let removed = SecItemDelete(query as CFDictionary)
        guard !token.isEmpty else { return removed == errSecSuccess || removed == errSecItemNotFound }
        let item = query.merging([kSecValueData: Data(token.utf8), kSecAttrLabel: "PRReviewBar Forgejo token"]) { $1 }
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
