import Foundation
import Testing
@testable import PRReviewBar

/// Answers by path, as `server` would; anything else is a 404.
private func forgejo(_ answers: [String: String]) throws -> Forgejo {
    try Forgejo(address: "git.example.com", token: "secret") { request in
        let url = request.url!
        #expect(request.value(forHTTPHeaderField: "Authorization") == "token secret")
        let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "page" }?.value
        let relation = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { ["created", "reviewed", "review_requested"].contains($0.name) }?.name
        if let relation, let body = answers[relation] {
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let path = url.path().replacingOccurrences(of: "/api/v1/", with: "") + (page.map { "?\($0)" } ?? "")
        let body = answers[path]
        let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
        return (Data((body ?? #"{"message":"not found"}"#).utf8), response)
    }
}

@Test func settingsFromBeforeForgejoStillLoad() throws {
    let saved = #"[{"id":"3EACCFDE-0000-4000-8000-000000000000","label":"mac","scope":"acme"}]"#
    let runners = try JSONDecoder().decode([RunnerConfiguration].self, from: Data(saved.utf8))
    #expect(runners.map(\.host) == [.github])
    #expect(runners.map(\.label) == ["mac"])

    let forgejo = [RunnerConfiguration(host: .forgejo, label: "local", scope: "apps")]
    #expect(try JSONDecoder().decode([RunnerConfiguration].self, from: JSONEncoder().encode(forgejo)) == forgejo)
}

@Test func addressIsHTTPSOnly() {
    #expect(Forgejo.serverURL(" git.example.com ")?.absoluteString == "https://git.example.com")
    #expect(Forgejo.serverURL("https://example.com/forgejo") != nil)
    #expect(Forgejo.serverURL("http://git.example.com") == nil)
    #expect(Forgejo.serverURL("") == nil)
}

@Test func findsTheOwnersRepositoriesWithActions() async throws {
    let forgejo = try forgejo([
        "repos/search?1": """
            {"data":[{"full_name":"apps/One","has_actions":true,"archived":false},
                     {"full_name":"apps/NoActions","has_actions":false,"archived":false},
                     {"full_name":"apps/Old","has_actions":true,"archived":true},
                     {"full_name":"apps2/Other","has_actions":true,"archived":false}]}
            """,
        "repos/search?2": #"{"data":[{"full_name":"apps/Two","has_actions":true}]}"#,
        "repos/search?3": #"{"data":[]}"#,
    ])
    #expect(try await forgejo.discoverRepositories(scope: "Apps") == ["apps/One", "apps/Two"])
    #expect(try await forgejo.discoverRepositories(scope: "kits/One") == ["kits/One"])
}

@Test func readsRunningAndWaitingJobs() async throws {
    let forgejo = try forgejo([
        "repos/apps/One/actions/runs?1": """
            {"workflow_runs":[{"id":7,"title":"Fix login","workflow_id":"tests.yml","prettyref":"main",
              "trigger_user":{"login":"darek"},"created":"2026-12-23T11:00:00+01:00",
              "started":"2026-12-23T11:00:05+01:00","html_url":"https://git.example.com/apps/One/actions/runs/3"}]}
            """,
        "repos/apps/One/actions/runs/7/jobs": """
            [{"id":1,"name":"build","status":"running","runs_on":["self-hosted","Local"]},
             {"id":2,"name":"test","status":"waiting","runs_on":["local"]},
             {"id":3,"name":"deploy","status":"blocked","runs_on":["local"]},
             {"id":4,"name":"lint","status":"success","runs_on":["local"]},
             {"id":5,"name":"sign","status":"waiting","runs_on":["signing"]},
             {"id":6,"name":"none","status":"waiting","runs_on":null}]
            """,
        "repos/apps/One/actions/jobs/1": """
            {"id":1,"name":"build","status":"running","runs_on":["local"],
             "steps":[{"started":"2026-12-23T11:20:00+01:00"},{"started":null}]}
            """,
    ])
    let jobs = RunnerQueue.sorted(try await forgejo.jobs(in: "apps/One", labels: ["local"]))
    #expect(jobs.map(\.name) == ["build", "test"])
    #expect(jobs.map(\.status) == [.running, .queued])
    #expect(jobs[0].since == ISO8601DateFormatter().date(from: "2026-12-23T10:20:00Z"))
    #expect(jobs[0].workflowName == "tests")
    #expect(jobs.allSatisfy { $0.host == .forgejo && $0.actor == "darek" })
}

/// Shaped like the answers of Forgejo 17.
@Test func sortsPullRequestsIntoTheQueue() async throws {
    func found(_ numbers: Int...) -> String {
        "[" + numbers.map { #"{"number":\#($0),"repository":{"full_name":"apps/App"}}"# }.joined(separator: ",") + "]"
    }
    func pull(_ number: Int, by author: String, draft: Bool = false, mergeable: Bool = true) -> String {
        """
        {"title":"PR \(number)","html_url":"https://git.example.com/apps/App/pulls/\(number)","draft":\(draft),
         "mergeable":\(mergeable),"updated_at":"2026-12-23T1\(number):00:00Z","user":{"login":"\(author)"},"comments":1,
         "review_comments":2,"requested_reviewers":[{"login":"ola"}],"head":{"sha":"s\(number)"},
         "base":{"ref":"main","repo":{"ssh_url":"ssh://git@git.example.com/apps/App.git"}}}
        """
    }
    func comment(_ id: Int, _ line: Int, by author: String, resolved: Bool = false) -> String {
        """
        {"id":\(id),"path":"a.txt","position":\(line),"original_position":0,"user":{"login":"\(author)"},
         "resolver":\(resolved ? #"{"login":"ola"}"# : "null")}
        """
    }
    let pulls = "repos/apps/App/pulls"
    let forgejo = try forgejo([
        "created": found(1), "review_requested": found(3, 4), "reviewed": found(1, 2, 5),
        "\(pulls)/1": pull(1, by: "darek", mergeable: false), "\(pulls)/2": pull(2, by: "ola"),
        "\(pulls)/3": pull(3, by: "ola"), "\(pulls)/4": pull(4, by: "ola", draft: true, mergeable: false),
        "\(pulls)/5": pull(5, by: "ola"),
        "\(pulls)/1/reviews?1": """
            [{"id":1,"state":"REQUEST_REVIEW","user":{"login":"ola"},"comments_count":0},
             {"id":2,"state":"APPROVED","user":{"login":"ola"},"comments_count":1}]
            """,
        "\(pulls)/1/reviews/2/comments": "[\(comment(9, 1, by: "ola"))]",
        "\(pulls)/2/reviews?1": #"[{"id":3,"state":"REQUEST_CHANGES","user":{"login":"darek"},"comments_count":4}]"#,
        "\(pulls)/2/reviews/3/comments": """
            [\(comment(12, 1, by: "ola")),\(comment(10, 1, by: "darek")),
             \(comment(11, 2, by: "darek", resolved: true))]
            """,
        "\(pulls)/3/reviews?1": #"[{"id":4,"state":"REQUEST_REVIEW","user":{"login":"darek"}}]"#,
        "\(pulls)/4/reviews?1": "[]",
        "\(pulls)/5/reviews?1": #"[{"id":5,"state":"COMMENT","user":{"login":"darek"},"comments_count":1}]"#,
        "\(pulls)/5/reviews/5/comments": "[\(comment(13, 1, by: "darek"))]",
        "repos/apps/App/commits/s1/status": #"{"state":"failure"}"#,
        "repos/apps/App/commits/s2/status": #"{"state":""}"#,
        "repos/apps/App/commits/s3/status": #"{"state":"pending"}"#,
        "repos/apps/App/commits/s4/status": #"{"state":"success"}"#,
        "repos/apps/App/commits/s5/status": #"{"state":"success"}"#,
    ])
    let queue = try await forgejo.fetchQueue(login: "Darek")

    // A draft doesn't ask for a review yet, and a thread without an answer (5) isn't answered.
    #expect(queue.reviewRequests.map(\.number) == [3])
    #expect(queue.reviewRequests[0].reviewDecision == .reviewRequired)
    #expect(queue.answered.map(\.number) == [2])
    #expect(queue.answered[0].myThreadsCount == 1)
    #expect(queue.answered[0].checks == nil)

    let mine = try #require(queue.mine.first)
    #expect(queue.mine.count == 1)
    #expect(mine.reviewDecision == .approved)
    #expect(mine.approvers == ["ola"])
    #expect(mine.checks == .failure)
    #expect(mine.hasConflicts)
    #expect(mine.threadsAwaitingReplyCount == 1)
    #expect(mine.commentsCount == 3)
    #expect(mine.host == .forgejo)
    #expect(mine.checkoutHint?.contains("refs/pull/1/head") == true)
}

@Test func reportsWhatTheServerSaid() async throws {
    let forgejo = try forgejo([:])
    await #expect(throws: ForgejoError.self) { try await forgejo.jobs(in: "apps/One", labels: ["local"]) }
    #expect(throws: ForgejoError.self) { try Forgejo(address: "git.example.com", token: "") }
}

@Test func anUnreachableServerFailsAtOnce() async {
    await #expect(throws: URLError.self) {
        try await RunnerQueue.fetch(labelsByRepository: ["a/a": ["x"], "a/b": ["x"]]) { repository, _ in
            if repository == "a/a" { throw URLError(.cannotConnectToHost) }
            try await Task.sleep(for: .seconds(30))
            return []
        }
    }
}
