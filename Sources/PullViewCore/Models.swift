import Foundation

/// GitHub enum values stay as raw strings so a new server-side value never breaks decoding.
public struct PullRequest: Decodable, Identifiable, Sendable, Hashable {
    public let id: String
    public let number: Int
    public let title: String
    public let url: URL
    public let isDraft: Bool
    public let createdAt: Date
    public let mergedAt: Date?
    public let additions: Int
    public let deletions: Int
    public let author: Login?
    public let mergedBy: Login?
    public let repository: Repository
    public let baseRefName: String
    public let headRefName: String
    public let reviewDecision: String?
    public let mergeStateStatus: String?
    public let isMergeQueueEnabled: Bool
    public let autoMergeRequest: AutoMerge?
    public let mergeQueueEntry: QueueEntry?
    public let stack: Stack?
    public let stackEntry: StackEntry?
    public let statusCheckRollup: CheckRollup?

    public var checks: [Check] { statusCheckRollup?.latest ?? [] }

    /// The stack's page, `…/owner/repo/stack/N`. Built from this PR's URL, since the API has no URL for a stack.
    public var stackURL: URL? {
        stack?.number.map { url.deletingLastPathComponent().deletingLastPathComponent().appending(path: "stack/\($0)") }
    }
}

public struct Nodes<T: Decodable & Sendable & Hashable>: Decodable, Sendable, Hashable {
    public let nodes: [T]
    /// Size of the full connection, which can exceed `nodes.count` when the page is capped.
    public let totalCount: Int?

    private enum Key: CodingKey { case nodes, totalCount }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        // GitHub nulls single nodes the token cannot read (e.g. a SAML-protected org); drop them.
        nodes = try c.decode([T?].self, forKey: .nodes).compactMap { $0 }
        totalCount = try c.decodeIfPresent(Int.self, forKey: .totalCount)
    }
}

public struct Login: Decodable, Sendable, Hashable {
    public let login: String
}

public struct Repository: Decodable, Sendable, Hashable {
    public let nameWithOwner: String
    public var name: String { nameWithOwner.split(separator: "/").last.map(String.init) ?? nameWithOwner }
}

public struct AutoMerge: Decodable, Sendable, Hashable {
    public let mergeMethod: String
    public let enabledBy: Login?
}

public struct QueueEntry: Decodable, Sendable, Hashable {
    public let position: Int
    public let state: String
    public let estimatedTimeToMerge: Int?
    public let enqueuedAt: Date
}

public struct Stack: Decodable, Sendable, Hashable {
    public let id: String
    /// Numbered like a PR within its repository.
    public let number: Int?
    public let size: Int
    public let entries: Nodes<Entry>

    /// A position counted among the entries. GitHub keeps positions when PRs leave a stack, so the last PR left of
    /// 11 still reports position 11, in a stack of 1. Past the fetched page the position stays as reported.
    public func rank(_ position: Int) -> Int {
        entries.nodes.count == size ? entries.nodes.filter { $0.position <= position }.count : position
    }

    public struct Entry: Decodable, Sendable, Hashable {
        public let position: Int
        public let pullRequest: Member? // nil when the viewer cannot read that PR
    }

    public struct Member: Decodable, Sendable, Hashable {
        public let number: Int
        public let title: String
        public let state: String
        public let url: URL
    }
}

public struct StackEntry: Decodable, Sendable, Hashable {
    public let position: Int
}

public struct CheckRollup: Decodable, Sendable, Hashable {
    /// Counts every run in `contexts`, so a superseded failure keeps it at FAILURE.
    public let state: String
    /// Every run on the head commit. A workflow that ran twice lists its jobs twice.
    public let contexts: Nodes<Check>
    /// The newest run of each check, as GitHub's own checks list shows them. A cancelled run does not count
    /// once its rerun exists.
    public let latest: [Check]

    private enum Key: CodingKey { case state, contexts }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        state = try c.decode(String.self, forKey: .state)
        contexts = try c.decode(Nodes<Check>.self, forKey: .contexts)
        var newest: [String: Int] = [:]
        for check in contexts.nodes { newest[check.key] = max(newest[check.key] ?? 0, check.run) }
        latest = contexts.nodes.filter { newest[$0.key] == $0.run }
    }
}

/// One CI signal: either a GitHub Actions/App check run or a legacy commit status.
public struct Check: Decodable, Sendable, Hashable {
    public enum Outcome: Int, Sendable, Comparable {
        case failed, pending, passed, skipped
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    public let name: String
    public let url: URL?
    public let outcome: Outcome
    /// Runs of one check share a key: the workflow, its trigger and the job name, as GitHub lists them.
    let key: String
    /// The check run's database ID, which grows with each run. 0 for a commit status, which has one per context.
    let run: Int

    private enum Key: String, CodingKey {
        case __typename, name, status, conclusion, detailsUrl, context, state, targetUrl, databaseId, checkSuite
    }

    private struct Suite: Decodable {
        let workflowRun: Run?
        struct Run: Decodable {
            let event: String?
            let workflow: Workflow?
        }
        struct Workflow: Decodable { let name: String }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        if try c.decode(String.self, forKey: .__typename) == "CheckRun" {
            name = try c.decode(String.self, forKey: .name)
            url = try c.decodeIfPresent(String.self, forKey: .detailsUrl).flatMap(URL.init(string:))
            outcome = Self.outcome(status: try c.decode(String.self, forKey: .status),
                                   conclusion: try c.decodeIfPresent(String.self, forKey: .conclusion))
            run = try c.decodeIfPresent(Int.self, forKey: .databaseId) ?? 0
            let workflow = try c.decodeIfPresent(Suite.self, forKey: .checkSuite)?.workflowRun
            key = "\(workflow?.workflow?.name ?? "")\n\(workflow?.event ?? "")\n\(name)"
        } else {
            name = try c.decode(String.self, forKey: .context)
            url = try c.decodeIfPresent(String.self, forKey: .targetUrl).flatMap(URL.init(string:))
            outcome = Self.outcome(statusState: try c.decode(String.self, forKey: .state))
            run = 0
            key = "status\n\(name)"
        }
    }

    static func outcome(status: String, conclusion: String?) -> Outcome {
        guard status == "COMPLETED" else { return .pending }
        switch conclusion {
        case "SUCCESS": return .passed
        case "NEUTRAL", "SKIPPED", "STALE": return .skipped
        default: return .failed // FAILURE, TIMED_OUT, CANCELLED, ACTION_REQUIRED, STARTUP_FAILURE
        }
    }

    static func outcome(statusState: String) -> Outcome {
        switch statusState {
        case "SUCCESS": return .passed
        case "PENDING", "EXPECTED": return .pending
        default: return .failed // FAILURE, ERROR
        }
    }
}

public struct Sections: Decodable, Sendable, Hashable {
    public private(set) var created: [PullRequest]
    public private(set) var assigned: [PullRequest]
    public private(set) var review: [PullRequest]
    /// The viewer's PRs merged in the chosen window, newest merge first. Not part of `all`.
    public private(set) var merged: [PullRequest]
    /// Search match counts; above the list length when a section is capped.
    public private(set) var createdTotal: Int, assignedTotal: Int, reviewTotal: Int, mergedTotal: Int
    /// GraphQL errors that came back next to usable data, e.g. one org blocking the token.
    public internal(set) var warning: String?
    /// The account the token belongs to.
    public let viewer: Login?

    private enum Key: CodingKey { case created, assigned, review, merged, viewer }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        viewer = try c.decodeIfPresent(Login.self, forKey: .viewer)
        let created = try c.decode(Nodes<PullRequest>.self, forKey: .created)
        let assigned = try c.decode(Nodes<PullRequest>.self, forKey: .assigned)
        let review = try c.decode(Nodes<PullRequest>.self, forKey: .review)
        (self.created, self.assigned, self.review) = (created.nodes, assigned.nodes, review.nodes)
        createdTotal = created.totalCount ?? created.nodes.count
        assignedTotal = assigned.totalCount ?? assigned.nodes.count
        reviewTotal = review.totalCount ?? review.nodes.count
        let merged = try c.decode(Nodes<PullRequest>.self, forKey: .merged)
        // Search cannot sort by merge time; newest merge first, so groupedByStack puts the latest group on top.
        self.merged = merged.nodes.sorted { ($0.mergedAt ?? .distantPast) > ($1.mergedAt ?? .distantPast) }
        mergedTotal = merged.totalCount ?? merged.nodes.count
    }

    public var all: [PullRequest] { created + assigned + review }

    /// The repositories of the listed PRs, merged ones included, in order of first appearance.
    public var repositories: [String] {
        var seen = Set<String>()
        return (all + merged).map(\.repository.nameWithOwner).filter { seen.insert($0).inserted }
    }

    /// The lists without the PRs `keep` rejects. A total that counted rejected PRs falls back to the PRs left.
    public func filter(_ keep: (PullRequest) -> Bool) -> Sections {
        var copy = self
        func kept(_ prs: [PullRequest], _ total: Int) -> ([PullRequest], Int) {
            let left = prs.filter(keep)
            return (left, left.count == prs.count ? total : left.count)
        }
        (copy.created, copy.createdTotal) = kept(created, createdTotal)
        (copy.assigned, copy.assignedTotal) = kept(assigned, assignedTotal)
        (copy.review, copy.reviewTotal) = kept(review, reviewTotal)
        (copy.merged, copy.mergedTotal) = kept(merged, mergedTotal)
        return copy
    }
}
