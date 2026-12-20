import Foundation
import Security
import UIKit

struct RecommendationBackup: Codable {
    struct Record: Codable {
        var fullName: String
        var tags: [String]
        var language: String?
        var author: String
        var stars: Int?
        var pushedAt: String?
    }
    var liked: [String] = []
    var saved: [String] = []
    var starred: [String] = []
    var hidden: [String] = []
    var history: [String] = []
    var interests: [String] = []
    var channels: [String] = Story.channels
    var records: [String: Record] = [:]
    var savedAt = Date()

    enum CodingKeys: String, CodingKey {
        case liked, saved, starred, hidden, history, interests, channels, records, savedAt
    }
    init() {}
    init(liked: [String], saved: [String], starred: [String], hidden: [String], history: [String],
         interests: [String], channels: [String], records: [String: Record], savedAt: Date) {
        self.liked = liked; self.saved = saved; self.starred = starred; self.hidden = hidden
        self.history = history; self.interests = interests; self.channels = channels
        self.records = records; self.savedAt = savedAt
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        liked = try c.decodeIfPresent([String].self, forKey: .liked) ?? []
        saved = try c.decodeIfPresent([String].self, forKey: .saved) ?? []
        starred = try c.decodeIfPresent([String].self, forKey: .starred) ?? []
        hidden = try c.decodeIfPresent([String].self, forKey: .hidden) ?? []
        history = try c.decodeIfPresent([String].self, forKey: .history) ?? []
        interests = try c.decodeIfPresent([String].self, forKey: .interests) ?? []
        channels = try c.decodeIfPresent([String].self, forKey: .channels) ?? Story.channels
        records = try c.decodeIfPresent([String: Record].self, forKey: .records) ?? [:]
        savedAt = try c.decodeIfPresent(Date.self, forKey: .savedAt) ?? .distantPast
    }
}

struct FeedState: Codable {
    var served: [String: Double] = [:]
    var cursors: [String: Int] = [:]
    init(served: [String: Double] = [:], cursors: [String: Int] = [:]) {
        self.served = served; self.cursors = cursors
    }
    enum CodingKeys: String, CodingKey { case served, cursors }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        served = try c.decodeIfPresent([String: Double].self, forKey: .served) ?? [:]
        cursors = try c.decodeIfPresent([String: Int].self, forKey: .cursors) ?? [:]
    }
}

/// 推荐相关的轻量记忆存在钥匙串里，重装以后仍能读回，不再从头开始推荐。
enum RecommendationVault {
    private static let service = "app.starleaf.explore.memory"
    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
    static func load<T: Decodable>(_ type: T.Type, account: String) -> T? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
            let data = result as? Data
        else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
    static func save<T: Encodable>(_ value: T, account: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let q = query(account)
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(q as CFDictionary, values as CFDictionary)
        guard status == errSecItemNotFound else { return }
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

@MainActor
final class FeedMemory {
    static let shared = FeedMemory()
    private var state: FeedState
    private var task: Task<Void, Never>?
    private var dirty = false
    private init() {
        state = RecommendationVault.load(FeedState.self, account: "feed") ?? FeedState()
        let flush: @Sendable (Notification) -> Void = { _ in
            Task { @MainActor in FeedMemory.shared.saveNow() }
        }
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main, using: flush)
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main, using: flush)
    }
    func served() -> [String: Double] { state.served }
    func mark(_ id: String) {
        let now = Date().timeIntervalSince1970
        if let last = state.served[id], now - last < 60 { return }
        state.served[id] = now
        if state.served.count > 600 {
            let newest = state.served.sorted { $0.value > $1.value }.prefix(500)
            state.served = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        schedule()
    }
    func cursor(for key: String) -> Int { max(1, state.cursors[key] ?? 1) }
    func setCursor(_ page: Int, for key: String) {
        let value = max(1, page)
        guard state.cursors[key] != value else { return }
        state.cursors[key] = value
        schedule()
    }
    private func schedule() {
        dirty = true
        task?.cancel()
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }
    func saveNow() {
        task?.cancel()
        task = nil
        guard dirty else { return }
        dirty = false
        RecommendationVault.save(state, account: "feed")
    }
}

@MainActor
final class RecommendationBackupWriter {
    static let shared = RecommendationBackupWriter()
    private var pending: RecommendationBackup?
    private var task: Task<Void, Never>?
    private init() {
        let flush: @Sendable (Notification) -> Void = { _ in
            Task { @MainActor in RecommendationBackupWriter.shared.flush() }
        }
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main, using: flush)
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main, using: flush)
    }
    func schedule(_ backup: RecommendationBackup) {
        pending = backup
        task?.cancel()
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }
    func flush() {
        guard let pending else { return }
        self.pending = nil
        RecommendationVault.save(pending, account: "backup")
    }
}

extension LibraryData {
    func recommendationBackup() -> RecommendationBackup {
        let keep = Set(liked + saved + starred + history)
        var compact = [String: RecommendationBackup.Record]()
        for id in keep where Story.lookup[id] == nil {
            guard let project = records[id] else { continue }
            compact[id] = RecommendationBackup.Record(
                fullName: project.full_name, tags: Array(project.tags.prefix(10)), language: project.language,
                author: project.author, stars: project.stargazers_count, pushedAt: project.pushed_at)
            if compact.count >= 300 { break }
        }
        return RecommendationBackup(
            liked: liked, saved: saved, starred: starred, hidden: hidden, history: history,
            interests: interests, channels: channels, records: compact, savedAt: Date())
    }
    mutating func restoreRecommendation(_ backup: RecommendationBackup) {
        liked = backup.liked
        saved = backup.saved
        starred = backup.starred
        hidden = backup.hidden
        history = backup.history
        interests = backup.interests
        if !backup.channels.isEmpty { channels = backup.channels }
        for (id, item) in backup.records where records[id] == nil {
            records[id] = Project(
                full_name: item.fullName, owner: Account(login: item.author), stargazers_count: item.stars,
                language: item.language, topics: item.tags, pushed_at: item.pushedAt)
        }
    }
}
