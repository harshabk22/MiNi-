import Foundation

/// A single dictated entry kept locally in Application Support (never logged to diagnostics.log).
public struct HistoryEntry: Codable, Equatable, Sendable {
    public let text: String
    public let heard: String
    public let path: String
    public let app: String
    public let date: Date

    public init(text: String, heard: String, path: String, app: String, date: Date) {
        self.text = text
        self.heard = heard
        self.path = path
        self.app = app
        self.date = date
    }
}

/// Bounded, auto-pruned local JSON store for recent dictations (supports Menu -> Recent and ⌃⌘V Paste Last).
public struct HistoryStore: Sendable {
    public let url: URL
    public let maxItems: Int
    public let maxAgeDays: Double

    public init(url: URL = Vocabulary.folder.appendingPathComponent("history.json"),
                maxItems: Int = 30,
                maxAgeDays: Double = 7) {
        self.url = url
        self.maxItems = maxItems
        self.maxAgeDays = maxAgeDays
    }

    public func load(now: Date = Date()) -> [HistoryEntry] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([HistoryEntry].self, from: data) else { return [] }
        return prune(decoded, now: now)
    }

    public func save(_ entries: [HistoryEntry], now: Date = Date()) {
        let kept = prune(entries, now: now)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(kept) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public func append(_ entry: HistoryEntry, to entries: inout [HistoryEntry], now: Date = Date()) {
        entries.insert(entry, at: 0)
        entries = prune(entries, now: now)
        save(entries, now: now)
    }

    private func prune(_ entries: [HistoryEntry], now: Date) -> [HistoryEntry] {
        let cutoff = now.addingTimeInterval(-maxAgeDays * 86400)
        return Array(entries.filter { $0.date >= cutoff }.prefix(maxItems))
    }
}
