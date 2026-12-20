import Foundation
import Observation

struct LibraryData: Codable {
    var liked: [String] = []
    var saved: [String] = []
    var starred: [String] = []
    var hidden: [String] = []
    var followed: [String] = []
    var history: [String] = []
    var notes: [String: String] = [:]
    var records: [String: Project] = [:]
    var recentQueries: [String] = []
    var channels = Story.channels
    var interests: [String] = []
    var account: Account? {
        didSet {
            if oldValue?.id != account?.id {
                githubFollowing = nil
                followingUpdated = nil
            }
        }
    }
    // nil means the first sync hasn't finished. An empty array is a verified empty list.
    var githubFollowing: [Account]?
    var followingUpdated: Date?
    var following: [Account] {
        let remote = account == nil ? [] : githubFollowing ?? []
        var seen = Set(remote.map(\.id))
        let local = followed.compactMap { name -> Account? in
            guard seen.insert(name.lowercased()).inserted else { return nil }
            let repo = records.values.first { $0.author.lowercased() == name.lowercased() }
            return repo?.owner ?? Account(login: repo?.author ?? name)
        }
        return local + remote
    }
    func followsOnGitHub(_ name: String) -> Bool {
        account != nil && githubFollowing?.contains { $0.id == name.lowercased() } == true
    }
    var rememberHistory = true

    enum CodingKeys: String, CodingKey {
        case liked, saved, starred, hidden, followed, history, notes, records, recentQueries, channels, interests
        case account, githubFollowing, followingUpdated, rememberHistory
    }
    init() {}
    // 老版本保存的 library.json 没有新增字段，逐个 decodeIfPresent 兜底，避免升级后读不出本机资料。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        liked = try container.decodeIfPresent([String].self, forKey: .liked) ?? []
        saved = try container.decodeIfPresent([String].self, forKey: .saved) ?? []
        starred = try container.decodeIfPresent([String].self, forKey: .starred) ?? []
        hidden = try container.decodeIfPresent([String].self, forKey: .hidden) ?? []
        followed = try container.decodeIfPresent([String].self, forKey: .followed) ?? []
        history = try container.decodeIfPresent([String].self, forKey: .history) ?? []
        notes = try container.decodeIfPresent([String: String].self, forKey: .notes) ?? [:]
        records = try container.decodeIfPresent([String: Project].self, forKey: .records) ?? [:]
        recentQueries = try container.decodeIfPresent([String].self, forKey: .recentQueries) ?? []
        channels = try container.decodeIfPresent([String].self, forKey: .channels) ?? Story.channels
        interests = try container.decodeIfPresent([String].self, forKey: .interests) ?? []
        account = try container.decodeIfPresent(Account.self, forKey: .account)
        githubFollowing = try container.decodeIfPresent([Account].self, forKey: .githubFollowing)
        followingUpdated = try container.decodeIfPresent(Date.self, forKey: .followingUpdated)
        rememberHistory = try container.decodeIfPresent(Bool.self, forKey: .rememberHistory) ?? true
    }

    mutating func update(_ project: Project) {
        if project.stargazers_count != nil || records[project.id] == nil { records[project.id] = project }
    }
    mutating func visit(_ project: Project) {
        if rememberHistory {
            history = Array(([project.id] + history).unique().prefix(200))
            update(project)
        }
    }
    mutating func toggle(_ key: WritableKeyPath<LibraryData, [String]>, _ id: String, for project: Project) {
        if self[keyPath: key].contains(id) {
            self[keyPath: key].removeAll { $0 == id }
        } else {
            self[keyPath: key].insert(id, at: 0)
        }
        update(project)
    }
    mutating func trimRecords() {
        let keep = Set(liked + saved + history + Array(notes.keys))
        records = records.filter { keep.contains($0.key) || followed.contains($0.value.author.lowercased()) }
    }
    func projects(_ ids: [String]) -> [Project] { ids.compactMap { records[$0] ?? Story.lookup[$0]?.project } }
    func follows(_ project: Project) -> Bool { followed.contains(project.author.lowercased()) }

    struct TasteProfile {
        var tags: [String: Double] = [:]
        var languages: [String: Double] = [:]
        var authors: [String: Double] = [:]
    }

    /// 把显式兴趣与互动行为（喜欢、收藏、GitHub Star、笔记、浏览）换算成标签、语言、作者的偏好权重。
    func taste() -> TasteProfile {
        var profile = TasteProfile()
        for channel in interests {
            profile.tags[channel, default: 0] += 5
            if let query = Story.queries[channel], query.hasPrefix("topic:") {
                profile.tags[String(query.dropFirst("topic:".count)), default: 0] += 2.5
            }
        }
        var weights: [String: Double] = [:]
        for id in liked { weights[id, default: 0] += 0.55 }
        for id in saved { weights[id, default: 0] += 0.45 }
        for id in starred { weights[id, default: 0] += 0.65 }
        for id in notes.keys { weights[id, default: 0] += 0.4 }
        for id in history { weights[id, default: 0] += 0.15 }
        for (id, weight) in weights {
            guard let project = records[id] ?? Story.lookup[id]?.project else { continue }
            let tags = project.tags
            // 标签多的项目摊薄一些，避免一个项目把所有标签都顶上去
            let value = weight * min(1, 4 / Double(max(tags.count, 1)))
            for tag in tags { profile.tags[tag, default: 0] += value }
            if let language = project.language?.lowercased() {
                profile.languages[language, default: 0] += value
            }
            profile.authors[project.author.lowercased(), default: 0] += value
        }
        return profile
    }

    func score(
        _ project: Project, profile: TasteProfile, rotation: Int = 0, seen: [String: Double] = [:],
        now: Date = Date()
    ) -> Double {
        var score = 0.0
        if !Set(interests).isDisjoint(with: project.tags) { score += 12 }
        for tag in project.tags { score += profile.tags[tag, default: 0] }
        if let language = project.language?.lowercased() {
            score += min(2, profile.languages[language, default: 0])
        }
        score += min(2, profile.authors[project.author.lowercased(), default: 0])
        if !project.date.isEmpty, let days = ageInDays(project.date) {
            score += max(0, 1 - max(0, days) / 180) * 1.2
        }
        if let stars = project.stargazers_count {
            score += min(1, log10(Double(max(stars, 0)) + 1) / 5) * 0.8
        }
        if history.contains(project.id) { score -= 0.6 }
        // 每次会话按轮换种子扰动，并让最近已曝光过的项目下沉，顺序不再固定
        score += noise(project.id, rotation) * 0.8
        if let stamp = seen[project.id] {
            let hours = max(0, now.timeIntervalSince1970 - stamp) / 3600
            let recency = max(0, 1 - hours / (14 * 24))
            score -= recency * 5
        }
        return score
    }

    /// 不依赖 Swift 随机哈希的稳定噪声，同一进程和跨进程结果一致。
    private func noise(_ id: String, _ rotation: Int) -> Double {
        var hash: UInt64 = 1469598103934665603
        for byte in "\(id)|\(rotation)".utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return Double(hash % 10_000) / 10_000
    }

    private func ageInDays(_ date: String) -> Double? {
        let parts = date.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        components.timeZone = TimeZone(identifier: "UTC")
        guard let day = Calendar(identifier: .gregorian).date(from: components) else { return nil }
        return Date().timeIntervalSince(day) / 86400
    }

    private func ranked(
        _ pool: [Project], _ profile: TasteProfile, rotation: Int, seen: [String: Double], now: Date
    ) -> [Project] {
        pool.sorted { lhs, rhs in
            let a = score(lhs, profile: profile, rotation: rotation, seen: seen, now: now)
            let b = score(rhs, profile: profile, rotation: rotation, seen: seen, now: now)
            return a == b ? lhs.id < rhs.id : a > b
        }
    }

    /// 限制单一频道在推荐里的占比，避免整个列表被同一频道刷屏。
    private func diversify(_ sorted: [Project]) -> [Project] {
        var pool = sorted
        var result = [Project]()
        var counts = [String: Int]()
        while !pool.isEmpty {
            let index = pool.firstIndex { counts[$0.tags.first ?? "", default: 0] < 4 } ?? 0
            let item = pool.remove(at: index)
            counts[item.tags.first ?? "", default: 0] += 1
            result.append(item)
        }
        return result
    }

    func suggestions(
        _ channel: String, rotation: Int = 0, seen: [String: Double] = [:], now: Date = Date()
    ) -> [Project] {
        let pool = Story.projects.filter { !hidden.contains($0.id) }
        let profile = taste()
        if channel != "推荐" {
            return ranked(
                pool.filter { $0.tags.contains(channel) }, profile, rotation: rotation, seen: seen, now: now)
        }
        return diversify(ranked(pool, profile, rotation: rotation, seen: seen, now: now))
    }
}

@Observable @MainActor
final class Library {
    private(set) var data = LibraryData()
    var failure: String?
    private(set) var syncingFollowing = false
    private(set) var followingError: String?
    private(set) var connectionID = UUID()
    private let fetchFollowing: @Sendable () async throws -> [Account]
    private let file: URL
    private let isDefaultFile: Bool
    private var readFailed = false
    private(set) var changesID = UUID()
    func didChangeStar(_ project: Project, starred: Bool? = nil) {
        changesID = UUID()
        edit { data in
            data.update(project)
            if let starred {
                data.starred.removeAll { $0 == project.id }
                if starred { data.starred = Array(([project.id] + data.starred).unique().prefix(200)) }
            }
        }
    }
    func uninterested(_ project: Project) {
        edit { data in
            data.hidden.removeAll { $0 == project.id }
            data.hidden = Array(([project.id] + data.hidden).prefix(200))
        }
    }
    init(
        file: URL? = nil,
        fetchFollowing: @escaping @Sendable () async throws -> [Account] = { try await GitHub.shared.following() }
    ) {
        self.fetchFollowing = fetchFollowing
        let folder = URL.applicationSupportDirectory
        self.file = file ?? folder.appending(path: "library.json")
        self.isDefaultFile = file == nil
        do {
            try FileManager.default.createDirectory(
                at: self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: self.file.path) {
                data = try JSONDecoder().decode(LibraryData.self, from: Data(contentsOf: self.file))
            } else if isDefaultFile,
                let backup = RecommendationVault.load(RecommendationBackup.self, account: "backup")
            {
                var restored = LibraryData()
                restored.restoreRecommendation(backup)
                data = restored
                try? JSONEncoder().encode(restored).write(
                    to: self.file, options: [.atomic, .completeFileProtection])
            }
        } catch {
            readFailed = true
            failure = "本地资料暂时无法读取。为保护原有内容，请解锁后重新打开应用。"
        }
        if isDefaultFile, !readFailed {
            RecommendationBackupWriter.shared.schedule(data.recommendationBackup())
        }
    }
    @discardableResult
    func edit(_ action: (inout LibraryData) -> Void) -> Bool {
        guard !readFailed else {
            failure = "资料只读，请重新打开应用。"
            return false
        }
        var copy = data
        action(&copy)
        copy.trimRecords()
        do {
            try JSONEncoder().encode(copy).write(to: file, options: [.atomic, .completeFileProtection])
            if data.account != copy.account {
                connectionID = UUID()
                changesID = UUID()
                followingError = nil
                syncingFollowing = false
            }
            data = copy
            if isDefaultFile { RecommendationBackupWriter.shared.schedule(copy.recommendationBackup()) }
            return true
        } catch {
            failure = "保存失败，请检查设备剩余空间。"
            return false
        }
    }
    func syncFollowing(automatic: Bool = false) async {
        if automatic, let last = data.followingUpdated, data.githubFollowing != nil,
            (0..<3600).contains(Date().timeIntervalSince(last))
        {
            return
        }
        guard data.account != nil, !syncingFollowing else { return }
        let id = connectionID
        syncingFollowing = true
        followingError = nil
        defer { if id == connectionID { syncingFollowing = false } }
        do {
            let accounts = try await FetchPolicy.refresh { try await self.fetchFollowing() }
            guard id == connectionID, !Task.isCancelled else { return }
            if !edit({
                $0.githubFollowing = accounts
                $0.followingUpdated = Date()
            }) {
                followingError = "无法保存 GitHub 关注列表。"
            }
        } catch {
            if id == connectionID && !Task.isCancelled { followingError = error.userMessage }
        }
    }

    func like(_ p: Project) { edit { $0.toggle(\.liked, p.id, for: p) } }
    func save(_ p: Project) { edit { $0.toggle(\.saved, p.id, for: p) } }
    func follow(_ p: Project) { edit { $0.toggle(\.followed, p.author.lowercased(), for: p) } }
}

@MainActor @Observable
final class Results {
    private(set) var items: [Project] = []
    private(set) var loading = false
    private(set) var error: String?
    private(set) var more = false
    private var page = 0
    @ObservationIgnored var onPageLoaded: (@MainActor (Int, Int) -> Void)?
    private var source = ""
    private var order = ""
    private var revision = UUID()

    typealias Fetch = @MainActor (String, String, Int) async throws -> [Project]
    private let fetch: Fetch

    private var usesAPI = true
    private(set) var pending: [Project]?
    private var lastCheck: Date?
    private let clock: @MainActor () -> Date
    private var guardFirst = false
    @ObservationIgnored var offset: CGFloat = 0
    convenience init(fetch: @escaping Fetch) { self.init(clock: { Date() }, fetch: fetch) }
    init(clock: @escaping @MainActor () -> Date = { Date() }, fetch: Fetch? = nil) {
        self.clock = clock
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--pagination-fixture") {
                usesAPI = false
                let fixture = PaginationFixture()
                self.fetch = { _, _, page in try await fixture.fetch(page) }
                return
            }
        #endif
        usesAPI = fetch == nil
        self.fetch = fetch ?? { try await GitHub.shared.search($0, sort: $1, page: $2) }
    }

    private var retryPage: Int?
    private(set) var receivedFirstPage = false

    func applyPending() {
        guard let pending else { return }
        revision = UUID()
        items = pending.distinct()
        more = pending.count == 24
        page = 1
        loading = false
        error = nil
        retryPage = nil
        self.pending = nil
        offset = 0
    }
    func start(
        _ query: String, sort: String = "", immediately: Bool = true, keepPosition: Bool = false,
        startPage: Int = 1
    ) async {
        guard !Task.isCancelled else { return }
        let same = source == query && order == sort && !query.isEmpty
        if same && keepPosition {
            if loading || error != nil { return }
            let age = FetchPolicy.lifetime("search/repositories", query: ["q": query])
            if let lastCheck, clock().timeIntervalSince(lastCheck) < age { return }
        }
        revision = UUID()
        guardFirst = keepPosition && same && !items.isEmpty
        if !same {
            pending = nil
            lastCheck = nil
            offset = 0
            source = query
            order = sort
            page = 0
            items = []
            receivedFirstPage = false
            more = !query.isEmpty
        }
        error = nil
        retryPage = nil
        loading = false
        // 同一查询的刷新仍回到第一页；新一轮推荐/频道流从上次离开的页继续。
        let loadPage = same ? 1 : max(1, startPage)
        if (immediately || guardFirst) && !query.isEmpty { await load(loadPage) }
    }

    func next() async {
        guard !loading, more || retryPage != nil else { return }
        await load(retryPage ?? (page + 1))
    }

    private func load(_ requested: Int) async {
        let tag = revision
        let initial = items.isEmpty || requested == 1
        loading = true
        error = nil
        retryPage = nil
        defer { if tag == revision { loading = false } }
        do {
            if requested == 1, usesAPI, items.isEmpty, FetchPolicy.mode == .normal {
                let q = source
                let ordering = order
                let cached = try? await FetchPolicy.$mode.withValue(.cached) {
                    try await GitHub.shared.search(q, sort: ordering, page: 1)
                }
                guard tag == revision, !Task.isCancelled else { return }
                if let cached, !cached.isEmpty {
                    items = cached.distinct()
                    receivedFirstPage = true
                    more = cached.count == 24
                    page = 1
                    guardFirst = true
                }
            }
            let result = try await fetch(source, order, requested)
            guard tag == revision, !Task.isCancelled else { return }
            receivedFirstPage = true
            if initial {
                // An empty refresh must not discard a previously loaded list or its cursor.
                guard !result.isEmpty || items.isEmpty else { return }
                lastCheck = clock()
                if guardFirst && !items.isEmpty {
                    if result.map(\.id) != items.prefix(result.count).map(\.id) || result.count < min(24, items.count)
                    {
                        pending = result
                    } else {
                        pending = nil
                        if !items.starts(with: result) { items.replaceSubrange(0..<result.count, with: result) }
                    }
                    return
                }
                pending = nil
                items = result.distinct()
            } else {
                var seen = Set(items.map(\.id))
                let additions = result.filter { seen.insert($0.id).inserted }
                if !additions.isEmpty { items.append(contentsOf: additions) }
            }
            page = requested
            more = result.count == 24 && page < 41
            onPageLoaded?(requested, result.count)
        } catch {
            guard tag == revision, !Task.isCancelled else { return }
            receivedFirstPage = true
            retryPage = requested
            self.error = error.userMessage
        }
    }
}
