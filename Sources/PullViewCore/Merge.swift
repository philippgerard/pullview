import Foundation

public enum MergeMethod: String, Sendable, CaseIterable, Hashable {
    case merge = "MERGE", squash = "SQUASH", rebase = "REBASE"
}

/// The one merge action a PR's details offer, as GitHub's merge box offers one at a time.
public struct MergeOffer: Sendable, Hashable {
    public enum Action: Sendable, Hashable {
        /// Merge now.
        case merge
        /// Merge once the requirements are met: "merge when ready" with a merge queue, auto-merge without one.
        case whenReady
        case cancelWhenReady
        case dequeue
    }

    public let action: Action
    /// The PRs it covers: this one and the unmerged ones below it in its stack. GitHub merges a stack bottom up.
    public let count: Int
    /// A member of a stack of 2 or more, which merges through GitHub's stack requests.
    public let stacked: Bool
    /// The base branch merges through a queue, which also sets the merge method.
    public let queue: Bool
    /// The methods to choose from; empty when the queue or an earlier request decides.
    public let methods: [MergeMethod]
    public let defaultMethod: MergeMethod?
}

public enum MergeResult: Sendable, Hashable {
    case merged, queued, whenReady, cancelled, dequeued
    /// GitHub accepted a stack merge and was still working on it when polling stopped.
    case started
}

extension PullRequest {
    /// Nil for a PR the viewer cannot merge or that cannot merge yet: merged, draft, conflicting,
    /// or blocked where the repository has neither a merge queue nor auto-merge.
    public func mergeOffer(_ detail: PRDetail) -> MergeOffer? {
        guard mergedAt == nil, let repo = detail.repository, repo.canMerge else { return nil }
        let stacked = (stack?.size ?? 0) > 1 && stackEntry != nil
        func offer(_ action: MergeOffer.Action, count: Int = 1, methods: [MergeMethod] = []) -> MergeOffer {
            MergeOffer(action: action, count: count, stacked: stacked, queue: isMergeQueueEnabled,
                       methods: methods, defaultMethod: methods.isEmpty ? nil : repo.defaultMethod)
        }
        if mergeQueueEntry != nil { return offer(.dequeue) }
        if autoMergeRequest != nil { return offer(.cancelWhenReady) }
        guard !isDraft, mergeStateStatus != "DIRTY" else { return nil }

        var count = 1
        if stacked, let stack, let position = stackEntry?.position {
            let below = stack.entries.nodes.filter { $0.position <= position }
            // A closed PR below breaks the chain.
            guard !below.contains(where: { $0.pullRequest?.state == "CLOSED" }) else { return nil }
            count = max(below.filter { $0.pullRequest?.state != "MERGED" }.count, 1)
        }
        if isMergeQueueEnabled { return offer(.whenReady, count: count) }
        guard !repo.methods.isEmpty else { return nil }
        if ["CLEAN", "UNSTABLE", "HAS_HOOKS"].contains(mergeStateStatus) { return offer(.merge, count: count, methods: repo.methods) }
        return repo.autoMergeAllowed ? offer(.whenReady, count: count, methods: repo.methods) : nil
    }
}

extension GitHubClient {
    /// Runs the offer. A stack request covers the PRs below `pr` too.
    public func perform(_ offer: MergeOffer, on pr: PullRequest, method: MergeMethod?) async throws -> MergeResult {
        let wholeStack = offer.stacked && offer.count > 1
        switch offer.action {
        case .merge:
            // GitHub merges a stack member through its stack endpoint only, even the last one left.
            if offer.stacked { return try await mergeStack(upTo: pr, method: method) }
            _ = try await mutate("mergePullRequest", "MergePullRequestInput", Self.input(pr.id, method: method))
            return .merged
        case .whenReady:
            let data = try await mutate("enablePullRequestAutoMerge", "EnablePullRequestAutoMergeInput",
                                        Self.input(pr.id, method: offer.queue ? nil : method, includeStack: wholeStack),
                                        selection: "pullRequest { isInMergeQueue }")
            return (data["pullRequest"] as? [String: Any])?["isInMergeQueue"] as? Bool == true ? .queued : .whenReady
        case .cancelWhenReady:
            do {
                // A request made for a stack is cancelled as one.
                _ = try await mutate("disablePullRequestAutoMerge", "DisablePullRequestAutoMergeInput", Self.input(pr.id, includeStack: offer.stacked))
            } catch GitHubError.graphQL where offer.stacked {
                _ = try await mutate("disablePullRequestAutoMerge", "DisablePullRequestAutoMergeInput", Self.input(pr.id))
            }
            return .cancelled
        case .dequeue:
            _ = try await mutate("dequeuePullRequest", "DequeuePullRequestInput", ["id": pr.id])
            return .dequeued
        }
    }

    static func input(_ id: String, method: MergeMethod? = nil, includeStack: Bool = false) -> [String: Any] {
        var input: [String: Any] = ["pullRequestId": id]
        if let method { input["mergeMethod"] = method.rawValue }
        if includeStack { input["includeStack"] = true }
        return input
    }

    /// The mutation's payload. GitHub reports a refused mutation as an error beside a null payload.
    private func mutate(_ name: String, _ type: String, _ input: [String: Any], selection: String = "clientMutationId") async throws -> [String: Any] {
        let query = "mutation($input: \(type)!) { \(name)(input: $input) { \(selection) } }"
        let response = try Self.object(await post(Self.body(query, ["input": input]), retry: false))
        if let message = response.errors.first { throw GitHubError.graphQL(message) }
        return response.data[name] as? [String: Any] ?? [:]
    }

    /// GitHub's stack merge: every unmerged PR up to and including `pr`, all or none. It answers at once
    /// when it can and otherwise hands out a request to poll.
    private func mergeStack(upTo pr: PullRequest, method: MergeMethod?) async throws -> MergeResult {
        let path = "repos/\(pr.repository.nameWithOwner)/pulls/\(pr.number)/merge-async"
        var body: [String: Any] = ["merge_action": "direct_merge"]
        if let method { body["merge_method"] = method.rawValue.lowercased() }
        var answer = try await stackRequest("PUT", path, body: body)
        // shortcut: polls for a minute; a merge still running after that shows up with the next refresh.
        for _ in 0..<60 {
            switch answer.status {
            case "merged": return .merged
            case "enqueued": return .queued
            case "failed": throw GitHubError.graphQL(answer.message ?? "The stack could not be merged, so nothing was merged.")
            default:
                guard let uuid = answer.uuid else { return .started }
                try await Task.sleep(for: .seconds(1))
                answer = try await stackRequest("GET", "\(path)/\(uuid)", body: nil)
            }
        }
        return .started
    }

    private func stackRequest(_ method: String, _ path: String, body: [String: Any]?) async throws -> (status: String, message: String?, uuid: String?) {
        var request = URLRequest(url: URL(string: "https://api.github.com/\(path)")!)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return try Self.stackAnswer(code, data)
    }

    /// 200 and 202 carry a status. A refusal says why in `details.message`, except 404 and 409.
    static func stackAnswer(_ code: Int, _ data: Data) throws -> (status: String, message: String?, uuid: String?) {
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let details = root?["details"] as? [String: Any]
        let message = (details?["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if (200...299).contains(code), let status = root?["status"] as? String {
            return (status, message, details?["uuid"] as? String)
        }
        if code == 401 { throw GitHubError.unauthorized }
        if let message { throw GitHubError.graphQL(message) }
        switch code {
        case 404: throw GitHubError.graphQL("Stack merging is not available for this repository or token.")
        case 409: throw GitHubError.graphQL("A merge of this stack is already running.")
        default: throw GitHubError.http(code, String(decoding: data, as: UTF8.self))
        }
    }
}
