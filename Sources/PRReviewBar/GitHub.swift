import Foundation

struct PullRequest: Identifiable, Hashable, Sendable {
    struct Repository: Decodable, Hashable, Sendable {
        let nameWithOwner: String

        var name: String { nameWithOwner.split(separator: "/").last.map(String.init) ?? nameWithOwner }
    }

    struct Author: Decodable, Hashable, Sendable {
        let login: String
    }

    let number: Int
    let title: String
    let url: URL
    let isDraft: Bool
    let updatedAt: Date
    let repository: Repository
    let author: Author
    /// Conversation comments plus review comments.
    let commentsCount: Int
    /// Unresolved review threads started by the user.
    let myThreadsCount: Int
    /// Of those, the ones where somebody else wrote the latest comment.
    let answeredThreadsCount: Int

    /// Unresolved review threads where somebody else wrote the latest comment. Meaningful on the user's own PRs.
    let threadsAwaitingReplyCount: Int
    let reviewDecision: ReviewDecision?
    /// Combined state of the checks on the head commit; nil when the repository has none.
    let checks: CheckState?
    let hasConflicts: Bool
    /// Logins whose latest review approves the PR.
    let approvers: [String]
    /// Logins whose latest review requests changes.
    let changeRequesters: [String]
    var host = ForgeHost.github
    /// How to get the PR's commits, for a host `gh` can't read. Added to what Claude is told.
    var checkoutHint: String?

    enum ReviewDecision: Sendable {
        case approved, changesRequested, reviewRequired
    }

    enum CheckState: Sendable {
        case success, failure, pending
    }

    var id: URL { url }

    /// The user left review threads and every one of them got a reply.
    var allMyThreadsAnswered: Bool { myThreadsCount > 0 && answeredThreadsCount == myThreadsCount }

    /// Compact time since last activity, e.g. "5m", "3h", "2d".
    var age: String {
        let seconds = Int(Date.now.timeIntervalSince(updatedAt))
        switch seconds {
        case ..<3600: return "\(max(seconds / 60, 1))m"
        case ..<86_400: return "\(seconds / 3600)h"
        default: return "\(seconds / 86_400)d"
        }
    }
}

extension PullRequest {
    init(node: GitHub.Node, viewer: String) {
        number = node.number
        title = node.title
        url = node.url
        isDraft = node.isDraft
        updatedAt = node.updatedAt
        repository = node.repository
        // GitHub returns a null author for deleted accounts.
        author = node.author ?? Author(login: "ghost")
        commentsCount = node.totalCommentsCount ?? 0

        let mine = node.reviewThreads.nodes.filter { !$0.isResolved && $0.comments.nodes.first?.author?.login == viewer }
        myThreadsCount = mine.count
        answeredThreadsCount = mine.count { $0.comments.nodes.last?.author?.login != viewer }
        threadsAwaitingReplyCount = node.reviewThreads.nodes.count {
            !$0.isResolved && $0.comments.nodes.last?.author?.login != viewer
        }

        reviewDecision = switch node.reviewDecision {
        case "APPROVED": .approved
        case "CHANGES_REQUESTED": .changesRequested
        case "REVIEW_REQUIRED": .reviewRequired
        default: nil
        }
        checks = switch node.commits.nodes.first?.commit.statusCheckRollup?.state {
        case "SUCCESS": .success
        case "FAILURE", "ERROR": .failure
        case "PENDING", "EXPECTED": .pending
        default: nil
        }
        hasConflicts = node.mergeable == "CONFLICTING"

        func reviewers(_ state: String) -> [String] {
            node.latestOpinionatedReviews.nodes.filter { $0.state == state }.compactMap(\.author?.login).sorted()
        }
        approvers = reviewers("APPROVED")
        changeRequesters = reviewers("CHANGES_REQUESTED")
    }
}

enum GitHubError: LocalizedError {
    case ghNotFound
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .ghNotFound:
            "gh CLI not found (brew install gh)"
        case .commandFailed(let message):
            message.isEmpty ? "gh command failed" : message
        }
    }
}

enum GitHub {
    /// GUI apps don't inherit the shell PATH, so look in the usual install locations.
    private static let ghPath: String? = [
        "/opt/homebrew/bin/gh",
        "/usr/local/bin/gh",
        "/usr/bin/gh",
    ].first { FileManager.default.isExecutableFile(atPath: $0) }

    /// GraphQL rather than `gh search prs`: it also gives review comments and review threads.
    ///
    /// GitHub charges a query by the connections it could return, not by what comes back, and the hourly
    /// budget is 5000 points. PRs x threads dominates, so the page sizes here are what keeps one refresh
    /// at about 60 points; with 100 PRs x 100 threads x 2 comment connections it was about 600.
    private static let query = """
        fragment PR on PullRequest {
          number title url isDraft updatedAt totalCommentsCount reviewDecision mergeable
          commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
          latestOpinionatedReviews(first: 30) { nodes { state author { login } } }
          repository { nameWithOwner }
          author { login }
          reviewThreads(first: 50) {
            nodes {
              isResolved
              comments(first: 50) { nodes { author { login } } }
            }
          }
        }
        query {
          viewer { login }
          requested: search(query: "is:pr is:open review-requested:@me archived:false draft:false sort:updated-desc", type: ISSUE, first: 50) {
            nodes { ...PR }
          }
          reviewed: search(query: "is:pr is:open reviewed-by:@me -author:@me archived:false sort:updated-desc", type: ISSUE, first: 30) {
            nodes { ...PR }
          }
          mine: search(query: "is:pr is:open author:@me archived:false sort:updated-desc", type: ISSUE, first: 30) {
            nodes { ...PR }
          }
        }
        """

    struct Node: Decodable {
        struct Thread: Decodable {
            struct Comments: Decodable {
                struct Comment: Decodable {
                    let author: PullRequest.Author?
                }
                let nodes: [Comment]
            }
            let isResolved: Bool
            let comments: Comments
        }
        struct Threads: Decodable {
            let nodes: [Thread]
        }
        struct Reviews: Decodable {
            struct Review: Decodable {
                let state: String
                let author: PullRequest.Author?
            }
            let nodes: [Review]
        }
        struct Commits: Decodable {
            struct Node: Decodable {
                struct Commit: Decodable {
                    struct Rollup: Decodable {
                        let state: String
                    }
                    let statusCheckRollup: Rollup?
                }
                let commit: Commit
            }
            let nodes: [Node]
        }

        let number: Int
        let title: String
        let url: URL
        let isDraft: Bool
        let updatedAt: Date
        let totalCommentsCount: Int?
        let repository: PullRequest.Repository
        let author: PullRequest.Author?
        let reviewThreads: Threads
        let reviewDecision: String?
        let mergeable: String?
        let commits: Commits
        let latestOpinionatedReviews: Reviews
    }

    private struct Response: Decodable {
        struct Payload: Decodable {
            struct Viewer: Decodable {
                let login: String
            }
            struct Search: Decodable {
                let nodes: [Node]
            }
            let viewer: Viewer
            let requested: Search
            let reviewed: Search
            let mine: Search
        }
        let data: Payload
    }

    struct Queue: Sendable {
        /// Open PRs where a review is requested from the user (directly or via one of their teams).
        var reviewRequests: [PullRequest] = []
        /// PRs the user already reviewed, not in `reviewRequests`, where all their threads got a reply.
        var answered: [PullRequest] = []
        /// The user's own open PRs, drafts included, most recent activity first.
        var mine: [PullRequest] = []
        /// The user's login.
        var viewer = ""
    }

    static let reviewRequestsURL = URL(string: "https://github.com/pulls/review-requested")!

    static func fetchQueue() async throws -> Queue {
        let data = try await run(["api", "graphql", "-f", "query=\(query)"])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload = try decoder.decode(Response.self, from: data).data
        let viewer = payload.viewer.login

        let requests = payload.requested.nodes.map { PullRequest(node: $0, viewer: viewer) }
        let requestedURLs = Set(requests.map(\.url))
        let answered = payload.reviewed.nodes
            .map { PullRequest(node: $0, viewer: viewer) }
            .filter { $0.allMyThreadsAnswered && !requestedURLs.contains($0.url) }
            .sorted { $0.updatedAt > $1.updatedAt }
        let mine = payload.mine.nodes
            .map { PullRequest(node: $0, viewer: viewer) }
            .sorted { $0.updatedAt > $1.updatedAt }
        return Queue(reviewRequests: requests, answered: answered, mine: mine, viewer: viewer)
    }

    static func run(_ arguments: [String]) async throws -> Data {
        guard let ghPath else { throw GitHubError.ghNotFound }

        return try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ghPath)
            process.arguments = arguments
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr

            try process.run()
            let output = stdout.fileHandleForReading.readDataToEndOfFile()
            let errorOutput = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else {
                let message = String(decoding: errorOutput, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw GitHubError.commandFailed(message)
            }
            return output
        }.value
    }
}
