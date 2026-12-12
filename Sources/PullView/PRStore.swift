import Foundation
import Observation
import PullViewCore

enum TokenMode: String {
    static let key = "tokenMode"
    case cli, personal
}

@MainActor @Observable
final class PRStore {
    static let intervalKey = "refreshInterval"
    static let mergedDaysKey = "recentlyMergedDays"
    static let hiddenKey = "hiddenRepositories"
    static let filterKey = "repositoryFilter"

    /// A merge action under way or just ended, per PR.
    enum MergeState: Equatable { case running, done(MergeResult), failed(String) }

    /// The fetched lists without the hidden repositories. The menu bar counts these.
    private(set) var sections: Sections?
    /// As fetched, so unhiding a repository needs no request.
    private var fetched: Sections?
    /// Repositories left out of the menu and the count, as "owner/name".
    private(set) var hidden = Set(UserDefaults.standard.stringArray(forKey: hiddenKey) ?? [])
    /// The repository the menu is narrowed to. Kept across launches.
    private(set) var repositoryFilter = UserDefaults.standard.string(forKey: filterKey)
    private(set) var merges: [PullRequest.ID: MergeState] = [:]
    private(set) var error: String?
    private(set) var lastUpdated: Date?
    private(set) var isLoading = false
    /// Hover details per PR, preloaded after a poll and refetched once they are 5 minutes old.
    private(set) var details: [PullRequest.ID: (detail: PRDetail, fetchedAt: Date)] = [:]
    private(set) var failed: Set<PullRequest.ID> = []
    private var inFlight: Set<PullRequest.ID> = []
    private var token: String?
    /// Bumped on every credential change; a fetch started under an older value is discarded.
    private var generation = 0
    private var refreshAgain = false
    private var loop: Task<Void, Never>?

    init() { start() }

    /// Fixed data and no polling, for the README screenshots.
    init(sections: Sections, details: [PullRequest.ID: PRDetail]) {
        self.sections = sections
        self.details = details.mapValues { ($0, .now) }
        lastUpdated = .now
    }

    var interval: Int {
        let value = UserDefaults.standard.integer(forKey: Self.intervalKey)
        return value == 0 ? 60 : max(value, 15)
    }

    var mergedDays: Int {
        let value = UserDefaults.standard.integer(forKey: Self.mergedDaysKey)
        return (1...7).contains(value) ? value : 3
    }

    /// The filter while its repository has PRs listed. Without any, the menu would be empty with no chip to leave it.
    var activeFilter: String? { repositoryFilter.flatMap { (sections?.repositories ?? []).contains($0) ? $0 : nil } }

    /// What the menu lists: `sections`, narrowed to the chosen repository.
    var shown: Sections? {
        guard let sections, let repository = activeFilter else { return sections }
        return sections.filter { $0.repository.nameWithOwner == repository }
    }

    /// Every repository the Settings list offers: the fetched ones and the hidden ones, which no longer arrive.
    var knownRepositories: [String] {
        Set(fetched?.repositories ?? []).union(hidden).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    func filter(by repository: String?) {
        repositoryFilter = repository
        UserDefaults.standard.set(repository, forKey: Self.filterKey)
    }

    func setHidden(_ repository: String, _ isHidden: Bool) {
        if isHidden { hidden.insert(repository) } else { hidden.remove(repository) }
        UserDefaults.standard.set(hidden.sorted(), forKey: Self.hiddenKey)
        sections = fetched?.filter { !hidden.contains($0.repository.nameWithOwner) }
    }

    /// Distinct PRs across all sections, for the menu bar count.
    var openCount: Int { Set(sections?.all.map(\.id) ?? []).count }
    var hasFailingOwnPR: Bool { sections?.created.contains(where: \.checksFailing) ?? false }

    func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                // An unstructured task keeps an in-flight fetch alive when start() replaces this loop.
                await Task { await self?.refresh() }.value
                try? await Task.sleep(for: .seconds(self?.interval ?? 60))
            }
        }
    }

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        let started = generation
        do {
            let token = try await currentToken()
            let result = try await GitHubClient(token: token).fetch(mergedDays: mergedDays)
            if started == generation {
                self.token = token
                fetched = result
                sections = result.filter { !hidden.contains($0.repository.nameWithOwner) }
                lastUpdated = .now
                let listed = Set((result.all + result.merged).map(\.id))
                details = details.filter { listed.contains($0.key) }
                failed.formIntersection(listed)
                error = nil
                preloadDetails(ids: listed)
            }
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch let error where started == generation {
            if error as? GitHubError == .unauthorized { token = nil } // re-read from gh after `gh auth refresh`
            self.error = error.localizedDescription
        } catch {}
        isLoading = false
        if refreshAgain {
            refreshAgain = false
            await refresh()
        }
    }

    /// Drops the cached token and data after a settings change and fetches with the new credentials.
    func credentialsChanged() {
        generation += 1
        token = nil
        sections = nil
        fetched = nil
        error = nil
        details = [:]
        failed = []
        refetch()
    }

    /// Fetches now, or once more after the fetch in flight, which used the old settings.
    func refetch() {
        if isLoading { refreshAgain = true } else { Task { await refresh() } }
    }

    /// Runs a merge action, then refetches so the row and its details show the new state.
    func perform(_ offer: MergeOffer, on pr: PullRequest, method: MergeMethod?) {
        guard merges[pr.id] != .running else { return }
        merges[pr.id] = .running
        Task {
            do {
                let token = try await currentToken()
                merges[pr.id] = .done(try await GitHubClient(token: token).perform(offer, on: pr, method: method))
                // What the viewer may do next changed with it.
                if let detail = details[pr.id]?.detail { details[pr.id] = (detail, .distantPast) }
                // A fetch already in flight may predate the action.
                while isLoading { try? await Task.sleep(for: .milliseconds(100)) }
                await refresh()
                merges[pr.id] = nil
            } catch {
                merges[pr.id] = .failed(error.localizedDescription)
            }
        }
    }

    func clearMerge(_ id: PullRequest.ID) {
        if merges[id] != .running { merges[id] = nil }
    }

    /// Fetches details for listed PRs that have none or are 5 minutes old, 10 PRs per request, so hovering never waits.
    /// 25 per request took 5 s, half of what GitHub allows a request.
    /// A failure keeps the old entry and the next poll retries.
    private func preloadDetails(ids: Set<PullRequest.ID>) {
        guard let token else { return }
        let due = ids.filter { !inFlight.contains($0) && (details[$0]?.fetchedAt.timeIntervalSinceNow ?? -.infinity) < -300 }
        guard !due.isEmpty else { return }
        inFlight.formUnion(due)
        let started = generation
        for chunk in stride(from: 0, to: due.count, by: 10).map({ Array(Array(due)[$0..<min($0 + 10, due.count)]) }) {
            Task {
                defer { inFlight.subtract(chunk) }
                do {
                    let fetched = try await GitHubClient(token: token).fetchDetails(ids: chunk)
                    guard started == generation else { return }
                    for id in chunk {
                        if let detail = fetched[id] { details[id] = (detail, .now); failed.remove(id) } else { failed.insert(id) }
                    }
                } catch {
                    if started == generation { failed.formUnion(chunk) }
                }
            }
        }
    }

    private func currentToken() async throws -> String {
        if let token { return token }
        let mode = TokenMode(rawValue: UserDefaults.standard.string(forKey: TokenMode.key) ?? "") ?? .cli
        let resolved: String
        if mode == .personal {
            guard let stored = Keychain.read(), !stored.isEmpty else { throw GitHubError.noToken }
            resolved = stored
        } else {
            resolved = try await Task.detached { try TokenSource.resolve() }.value
        }
        return resolved
    }
}
