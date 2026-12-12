import Foundation

public enum GitHubError: LocalizedError, Equatable {
    case noToken, unauthorized, http(Int, String), graphQL(String)

    public var errorDescription: String? {
        switch self {
        case .noToken: "No GitHub token. Run `gh auth login` or add a token in Settings."
        case .unauthorized: "GitHub rejected the token (401)."
        case let .http(code, body): Self.describe(code, body)
        case let .graphQL(message): "GitHub: \(message)"
        }
    }
}

extension GitHubError {
    /// GitHub's API errors are JSON with a message. Its gateways answer 502, 503 and 504 with an HTML page, which says nothing.
    static func describe(_ code: Int, _ body: String) -> String {
        if let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
           let message = object["message"] as? String, !message.isEmpty {
            return "GitHub: \(message.prefix(200))"
        }
        return (500...599).contains(code) ? "GitHub is not responding (HTTP \(code))." : "GitHub returned HTTP \(code)."
    }
}

public enum TokenSource {
    /// GUI apps get no shell PATH, so the usual gh install locations are probed directly.
    public static func resolve() throws -> String {
        let env = ProcessInfo.processInfo.environment
        if let token = env["GH_TOKEN"] ?? env["GITHUB_TOKEN"], !token.isEmpty { return token }
        let home = NSHomeDirectory(), user = NSUserName()
        let candidates = [
            "/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh",
            "/etc/profiles/per-user/\(user)/bin/gh", "\(home)/.nix-profile/bin/gh", "/run/current-system/sw/bin/gh",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["auth", "token", "--hostname", "github.com"]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if process.terminationStatus == 0, !token.isEmpty { return token }
        }
        throw GitHubError.noToken
    }
}

public struct GitHubClient: Sendable {
    public let token: String

    public init(token: String) { self.token = token }

    /// GitHub runs the fields of a query one after another and cuts a request off after about 10 s. One query for all
    /// 4 lists took 14 s with 24 open PRs and often ended in a 504. So each list is searched for ids alone, in parallel,
    /// and the PRs are then loaded by id, 10 per request and in parallel, which takes about 3 s per request.
    public func fetch(first: Int = 50, mergedDays: Int = 3) async throws -> Sections {
        let queries = Self.searches + [Self.mergedSearch(days: mergedDays, now: .now)]
        let searches = try await send(queries.map { try Self.body(Self.searchQuery, ["q": $0, "n": first]) })
        let chunks = try Self.chunks(searches: searches)
        let pullRequests = try await send(chunks.map { try Self.body(Self.pullRequestsQuery, ["ids": $0]) })
        return try Self.decode(Self.combine(searches: searches, chunks: chunks, pullRequests: pullRequests))
    }

    /// Rolling window: "Last day" is the last 24 hours. Search takes a full timestamp after merged:>=.
    static func mergedSearch(days: Int, now: Date) -> String {
        "is:pr is:merged author:@me archived:false merged:>=\(now.addingTimeInterval(-Double(days) * 86_400).ISO8601Format()) sort:updated-desc"
    }

    /// Hover details for many PRs in one request, keyed by PR id. A PR that fails to resolve is left out.
    public func fetchDetails(ids: [String]) async throws -> [String: PRDetail] {
        guard !ids.isEmpty else { return [:] }
        let variables = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ("id\($0.offset)", $0.element) })
        return try Self.decodeDetails(await post(query: Self.detailsQuery(count: ids.count), variables: variables), ids: ids)
    }

    private func post(query: String, variables: [String: Any]) async throws -> Data {
        try await post(Self.body(query, variables))
    }

    static func body(_ query: String, _ variables: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
    }

    /// The responses in the order of `bodies`. One failed request fails them all, so a list never shows with PRs missing.
    private func send(_ bodies: [Data]) async throws -> [Data] {
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for (i, body) in bodies.enumerated() { group.addTask { (i, try await post(body)) } }
            var responses = [Data](repeating: Data(), count: bodies.count)
            for try await (i, data) in group { responses[i] = data }
            return responses
        }
    }

    /// A gateway error or a dropped connection is usually over a moment later, so the request runs up to 3 times.
    /// A mutation runs once: a retry after a lost answer would merge or enqueue a second time.
    func post(_ body: Data, retry: Bool = true) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://api.github.com/graphql")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        for pause in (retry ? [1, 3, nil] : [nil]) as [Int?] {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200 { return data }
                if code == 401 { throw GitHubError.unauthorized }
                guard let pause, [502, 503, 504].contains(code) else { throw GitHubError.http(code, String(decoding: data, as: UTF8.self)) }
                try await Task.sleep(for: .seconds(pause))
            } catch let error as URLError where pause != nil && [.timedOut, .networkConnectionLost].contains(error.code) {
                try await Task.sleep(for: .seconds(pause ?? 0))
            }
        }
        throw GitHubError.http(0, "") // unreachable: the last attempt returns or throws
    }

    /// A response's `data` and its error messages. GraphQL can return both.
    static func object(_ response: Data) throws -> (data: [String: Any], errors: [String]) {
        let root = try JSONSerialization.jsonObject(with: response) as? [String: Any]
        let errors = (root?["errors"] as? [[String: Any]])?.compactMap { $0["message"] as? String } ?? []
        guard let data = root?["data"] as? [String: Any] else {
            throw GitHubError.graphQL(errors.isEmpty ? "empty response" : errors.joined(separator: "; "))
        }
        return (data, errors)
    }

    private static func ids(_ search: [String: Any]) -> [String] {
        // A search hit that is no pull request comes back as an empty object.
        (((search["search"] as? [String: Any])?["nodes"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any])?["id"] as? String }
    }

    /// The found PR ids, each once, 10 per request.
    static func chunks(searches: [Data]) throws -> [[String]] {
        var seen = Set<String>()
        let ids = try searches.flatMap { try ids(object($0).data) }.filter { seen.insert($0).inserted }
        return stride(from: 0, to: ids.count, by: 10).map { Array(ids[$0..<min($0 + 10, ids.count)]) }
    }

    /// Rebuilds the response `decode` reads: each list's ids replaced by the PRs loaded for them.
    /// A PR that did not resolve becomes null, which `Nodes` drops.
    static func combine(searches: [Data], chunks: [[String]], pullRequests: [Data]) throws -> Data {
        let found = try searches.map(object), loaded = try pullRequests.map(object)
        var byID: [String: Any] = [:]
        for (chunk, response) in zip(chunks, loaded) {
            for (id, node) in zip(chunk, response.data["nodes"] as? [Any] ?? []) { byID[id] = node }
        }
        var data: [String: Any] = ["viewer": found.first?.data["viewer"] ?? NSNull()]
        for (name, search) in zip(["created", "assigned", "review", "merged"], found) {
            let ids = ids(search.data)
            data[name] = ["totalCount": (search.data["search"] as? [String: Any])?["totalCount"] ?? ids.count,
                          "nodes": ids.map { byID[$0] ?? NSNull() }]
        }
        var root: [String: Any] = ["data": data]
        var seen = Set<String>()
        let errors = (found + loaded).flatMap(\.errors).filter { seen.insert($0).inserted }
        if !errors.isEmpty { root["errors"] = errors.map { ["message": $0] } }
        return try JSONSerialization.data(withJSONObject: root)
    }

    private struct Envelope<T: Decodable>: Decodable {
        struct Message: Decodable { let message: String }
        let data: T?
        let errors: [Message]?
        var messages: String? { errors?.map(\.message).joined(separator: "; ") }

        static func decode(_ data: Data) throws -> Self {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(Self.self, from: data)
        }
    }

    public static func decode(_ data: Data) throws -> Sections {
        let envelope = try Envelope<Sections>.decode(data)
        guard var sections = envelope.data else { throw GitHubError.graphQL(envelope.messages ?? "empty response") }
        sections.warning = envelope.messages
        return sections
    }

    public static func decodeDetails(_ data: Data, ids: [String]) throws -> [String: PRDetail] {
        let envelope = try Envelope<[String: PRDetail?]>.decode(data)
        guard let nodes = envelope.data else { throw GitHubError.graphQL(envelope.messages ?? "empty response") }
        var details: [String: PRDetail] = [:]
        for (i, id) in ids.enumerated() { details[id] = nodes["p\(i)"] ?? nil }
        return details
    }

    /// One aliased `node` per PR, each with its own id variable, because `isRequired` needs that PR's id.
    static func detailsQuery(count: Int) -> String {
        let variables = (0..<count).map { "$id\($0): ID!" }.joined(separator: ", ")
        let nodes = (0..<count).map {
            "p\($0): node(id: $id\($0)) { ... on PullRequest {\(detailFields.replacingOccurrences(of: "$id", with: "$id\($0)"))} }"
        }
        return "query(\(variables)) {\n\(nodes.joined(separator: "\n"))\n}"
    }

    /// Created, assigned and review, in the order `combine` names them. The merged search follows.
    static let searches = [
        "is:open is:pr author:@me archived:false sort:updated-desc",
        "is:open is:pr assignee:@me -author:@me archived:false sort:updated-desc",
        "is:open is:pr review-requested:@me archived:false sort:updated-desc",
    ]

    // shortcut: first 50 PRs per section, first 50 merged PRs in the window, and 100 check contexts per PR;
    // totals and the rollup state still cover all.
    static let searchQuery = """
    query($q: String!, $n: Int!) {
      viewer { login }
      search(query: $q, type: ISSUE, first: $n) { totalCount: issueCount nodes { ... on PullRequest { id } } }
    }
    """

    static let pullRequestsQuery = """
    query($ids: [ID!]!) { nodes(ids: $ids) { ...pr } }
    fragment pr on PullRequest {
      id number title url isDraft createdAt mergedAt additions deletions
      author { login }
      mergedBy { login }
      repository { nameWithOwner }
      baseRefName headRefName reviewDecision mergeStateStatus isMergeQueueEnabled
      autoMergeRequest { mergeMethod enabledBy { login } }
      mergeQueueEntry { position state estimatedTimeToMerge enqueuedAt }
      stack { id number size entries(first: 50) { nodes { position pullRequest { number title state url } } } }
      stackEntry { position }
      statusCheckRollup {
        state
        contexts(first: 100) { totalCount nodes {
          __typename
          ... on CheckRun { databaseId name status conclusion detailsUrl checkSuite { workflowRun { event workflow { name } } } }
          ... on StatusContext { context state targetUrl }
        } }
      }
    }
    """

    // shortcut: 10 labels, 20 reviews and requests, 100 threads, the last 100 request events.
    static let detailFields = """
      changedFiles
      commits { totalCount }
      labels(first: 10) { totalCount nodes { name } }
      latestOpinionatedReviews(first: 20, writersOnly: true) { totalCount nodes { state submittedAt author { login } } }
      reviewRequests(first: 20) { totalCount nodes { asCodeOwner requestedReviewer {
        ... on User { login } ... on Bot { login } ... on Mannequin { login } ... on Team { combinedSlug } } } }
      reviewThreads(first: 100) { totalCount nodes { isResolved } }
      viewerLatestReview { submittedAt }
      timelineItems(itemTypes: [REVIEW_REQUESTED_EVENT], last: 100) { nodes { ... on ReviewRequestedEvent {
        createdAt actor { login } requestedReviewer { ... on User { login } ... on Team { combinedSlug } } } } }
      statusCheckRollup { contexts(first: 100) { nodes { __typename
        ... on CheckRun { name isRequired(pullRequestId: $id) }
        ... on StatusContext { name: context isRequired(pullRequestId: $id) } } } }
      repository { viewerPermission viewerDefaultMergeMethod mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed autoMergeAllowed }
    """
}
