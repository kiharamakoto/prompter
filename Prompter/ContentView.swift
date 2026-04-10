//
//  ContentView.swift
//  Prompter
//
//  Created by Makoto on 2026/01/18.
//

import AppKit
import Carbon
import Combine
import CoreData
import Darwin
import LocalAuthentication
import Quartz
import SwiftUI
import UniformTypeIdentifiers

enum DockSide: String, CaseIterable, Identifiable, Codable {
    case left
    case right
    case floating

    var id: String { rawValue }
    var label: String {
        switch self {
        case .left:
            return "Left"
        case .right:
            return "Right"
        case .floating:
            return "Float"
        }
    }
}

enum SearchMode: String, CaseIterable, Identifiable, Codable {
    case and
    case or

    var id: String { rawValue }
    var label: String {
        switch self {
        case .and:
            return "AND"
        case .or:
            return "OR"
        }
    }
}

struct EverywhereFolder: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var path: String
    var isFavorite: Bool
    var order: Int
    var bookmarkData: Data?

    init(
        id: UUID = UUID(),
        name: String,
        path: String,
        isFavorite: Bool = false,
        order: Int,
        bookmarkData: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.isFavorite = isFavorite
        self.order = order
        self.bookmarkData = bookmarkData
    }
}

@MainActor
final class EverywhereStore: ObservableObject {
    @Published private(set) var folders: [EverywhereFolder] = []
    @Published private(set) var favoriteFilePaths: Set<String> = []
    private let storageKey = "prompter.everywhere.v1"
    private let favoritesKey = "prompter.everywhere.favorite-files.v1"

    init() {
        load()
        loadFavorites()
        if folders.isEmpty {
            restoreDefaults()
        }
    }

    var favorites: [EverywhereFolder] {
        folders.filter { $0.isFavorite }.sorted { $0.order < $1.order }
    }

    var nonFavorites: [EverywhereFolder] {
        folders.filter { !$0.isFavorite }.sorted { $0.order < $1.order }
    }

    private func standardFolderURLIfNeeded(for folder: EverywhereFolder, resolvedURL: URL?) -> URL? {
        let path = resolvedURL?.path ?? folder.path
        guard path.contains("/Library/Containers/") else { return nil }
        return standardFolderURL(for: folder.name)
    }

    private func standardFolderURL(for name: String) -> URL? {
        switch name {
        case "Desktop":
            return standardDirectoryURL(.desktopDirectory, fallbackName: "Desktop")
        case "Downloads":
            return standardDirectoryURL(.downloadsDirectory, fallbackName: "Downloads")
        case "Pictures":
            return standardDirectoryURL(.picturesDirectory, fallbackName: "Pictures")
        case "Documents":
            return standardDirectoryURL(.documentDirectory, fallbackName: "Documents")
        default:
            return nil
        }
    }

    private func standardDirectoryURL(
        _ directory: FileManager.SearchPathDirectory,
        fallbackName: String
    ) -> URL? {
        if let url = FileManager.default.urls(for: directory, in: .userDomainMask).first,
           !url.path.contains("/Library/Containers/") {
            return url
        }
        if let homeURL = realHomeDirectory() {
            return homeURL.appendingPathComponent(fallbackName, isDirectory: true)
        }
        if let homePath = NSHomeDirectoryForUser(NSUserName()),
           !homePath.isEmpty,
           !homePath.contains("/Library/Containers/") {
            return URL(fileURLWithPath: homePath, isDirectory: true)
                .appendingPathComponent(fallbackName, isDirectory: true)
        }
        return FileManager.default.urls(for: directory, in: .userDomainMask).first
    }

    private func realHomeDirectory() -> URL? {
        guard let pwd = getpwuid(getuid()),
              let dir = pwd.pointee.pw_dir else {
            return nil
        }
        return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
    }

    func resolvedURL(for folder: EverywhereFolder) -> URL? {
        if let data = folder.bookmarkData {
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                if stale {
                    updateBookmark(for: folder.id, url: url)
                }
                if let standardURL = standardFolderURLIfNeeded(for: folder, resolvedURL: url) {
                    AppLogStore.shared.log("Everywhere: remap container path to \(standardURL.path)")
                    return standardURL
                }
                return url
            }
        }
        if let standardURL = standardFolderURLIfNeeded(for: folder, resolvedURL: nil) {
            AppLogStore.shared.log("Everywhere: remap container path to \(standardURL.path)")
            return standardURL
        }
        return URL(fileURLWithPath: folder.path)
    }

    func withSecurityScope(for folder: EverywhereFolder, _ action: (URL) -> Void) {
        guard let url = resolvedURL(for: folder) else { return }
        let didStart = url.startAccessingSecurityScopedResource()
        if didStart {
            action(url)
            url.stopAccessingSecurityScopedResource()
        } else {
            let fallbackURL = url
            AppLogStore.shared.log("Everywhere: security scope unavailable, fallback to \(fallbackURL.path)")
            action(fallbackURL)
        }
    }

    func restoreDefaults() {
        let defaults: [URL] = [
            standardFolderURL(for: "Desktop"),
            standardFolderURL(for: "Pictures"),
            standardFolderURL(for: "Downloads")
        ].compactMap { $0 }
        setFolders(from: defaults)
    }

    func addFolders(urls: [URL]) {
        let fileManager = FileManager.default
        var updated = folders
        var nextOrder = (updated.map(\.order).max() ?? -1) + 1
        for url in urls {
            guard url.isFileURL else { continue }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            guard !updated.contains(where: { $0.path == url.path }) else { continue }
            let folder = makeFolder(from: url, order: nextOrder)
            updated.append(folder)
            nextOrder += 1
        }
        guard updated != folders else { return }
        folders = updated
        save()
    }

    func removeFolder(id: UUID) {
        let updated = folders.filter { $0.id != id }
        guard updated.count != folders.count else { return }
        folders = updated
        save()
    }

    func toggleFavorite(id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].isFavorite.toggle()
        save()
    }

    func isFileFavorite(path: String) -> Bool {
        favoriteFilePaths.contains(path)
    }

    func toggleFileFavorite(path: String) {
        if favoriteFilePaths.contains(path) {
            favoriteFilePaths.remove(path)
        } else {
            favoriteFilePaths.insert(path)
        }
        objectWillChange.send()
        saveFavorites()
    }

    func updateFolderAccess(id: UUID, url: URL) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].path = url.path
        folders[index].bookmarkData = createBookmarkData(for: url)
        save()
    }

    private func setFolders(from urls: [URL]) {
        var updated: [EverywhereFolder] = []
        for (index, url) in urls.enumerated() {
            updated.append(makeFolder(from: url, order: index))
        }
        folders = updated
        save()
    }

    private func makeFolder(from url: URL, order: Int) -> EverywhereFolder {
        let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        let bookmark = createBookmarkData(for: url)
        return EverywhereFolder(name: name, path: url.path, order: order, bookmarkData: bookmark)
    }

    private func createBookmarkData(for url: URL) -> Data? {
        if let data = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            return data
        }
        return try? url.bookmarkData()
    }

    private func updateBookmark(for id: UUID, url: URL) {
        guard let data = createBookmarkData(for: url),
              let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].bookmarkData = data
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let snapshot = try? JSONDecoder().decode([EverywhereFolder].self, from: data) else {
            return
        }
        folders = snapshot
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(folders) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }

    private func loadFavorites() {
        guard let data = UserDefaults.standard.data(forKey: favoritesKey),
              let snapshot = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        favoriteFilePaths = Set(snapshot)
    }

    private func saveFavorites() {
        let snapshot = Array(favoriteFilePaths)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: favoritesKey)
    }
}

struct AppLogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let message: String
}

@MainActor
final class AppLogStore: ObservableObject {
    static let shared = AppLogStore()
    @Published private(set) var entries: [AppLogEntry] = []
    private let maxEntries = 200
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private init() {}

    func log(_ message: String) {
        let entry = AppLogEntry(timestamp: Date(), message: message)
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    func clear() {
        entries.removeAll()
    }

    func line(for entry: AppLogEntry) -> String {
        "[\(Self.formatter.string(from: entry.timestamp))] \(entry.message)"
    }
}

enum AppearanceMode: String, CaseIterable, Identifiable, Codable {
    case system
    case light
    case dark

    var id: String { rawValue }
    var label: String {
        switch self {
        case .system:
            return "Auto"
        case .light:
            return "Light"
        case .dark:
            return "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system:
            return nil
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }
}

enum CloudSyncState: Equatable {
    case synced
    case pending
    case syncing
    case error

    var iconName: String {
        switch self {
        case .synced:
            return "checkmark.icloud"
        case .pending:
            return "icloud.and.arrow.up"
        case .syncing:
            return "arrow.triangle.2.circlepath.icloud"
        case .error:
            return "exclamationmark.icloud"
        }
    }

    var label: String {
        switch self {
        case .synced:
            return "同期済み"
        case .pending:
            return "Sync pending"
        case .syncing:
            return "同期中"
        case .error:
            return "同期エラー"
        }
    }
}

enum DarkGlowColor: String, CaseIterable, Identifiable, Codable {
    case ember
    case amber
    case lime
    case teal
    case azure
    case rose
    case olive
    case copper
    case violet
    case pine

    var id: String { rawValue }
    var label: String {
        switch self {
        case .ember:
            return "Ember"
        case .amber:
            return "Amber"
        case .lime:
            return "Lime"
        case .teal:
            return "Teal"
        case .azure:
            return "Azure"
        case .rose:
            return "Rose"
        case .olive:
            return "Olive"
        case .copper:
            return "Copper"
        case .violet:
            return "Violet"
        case .pine:
            return "Pine"
        }
    }

    var color: Color {
        switch self {
        case .ember:
            return Color(red: 0.46, green: 0.18, blue: 0.10)
        case .amber:
            return Color(red: 0.85, green: 0.46, blue: 0.12)
        case .lime:
            return Color(red: 0.32, green: 0.70, blue: 0.28)
        case .teal:
            return Color(red: 0.20, green: 0.70, blue: 0.60)
        case .azure:
            return Color(red: 0.25, green: 0.45, blue: 0.90)
        case .rose:
            return Color(red: 0.86, green: 0.28, blue: 0.46)
        case .olive:
            return Color(red: 0.45, green: 0.55, blue: 0.20)
        case .copper:
            return Color(red: 0.65, green: 0.32, blue: 0.18)
        case .violet:
            return Color(red: 0.44, green: 0.26, blue: 0.70)
        case .pine:
            return Color(red: 0.18, green: 0.46, blue: 0.32)
        }
    }
}

enum LightGlowColor: String, CaseIterable, Identifiable, Codable {
    case peach
    case honey
    case mint
    case aqua
    case sky
    case blush
    case lemon
    case coral
    case lavender
    case jade

    var id: String { rawValue }
    var label: String {
        switch self {
        case .peach:
            return "Peach"
        case .honey:
            return "Honey"
        case .mint:
            return "Mint"
        case .aqua:
            return "Aqua"
        case .sky:
            return "Sky"
        case .blush:
            return "Blush"
        case .lemon:
            return "Lemon"
        case .coral:
            return "Coral"
        case .lavender:
            return "Lavender"
        case .jade:
            return "Jade"
        }
    }

    var color: Color {
        switch self {
        case .peach:
            return Color(red: 0.98, green: 0.61, blue: 0.46)
        case .honey:
            return Color(red: 0.98, green: 0.78, blue: 0.28)
        case .mint:
            return Color(red: 0.48, green: 0.88, blue: 0.60)
        case .aqua:
            return Color(red: 0.30, green: 0.82, blue: 0.82)
        case .sky:
            return Color(red: 0.36, green: 0.64, blue: 0.98)
        case .blush:
            return Color(red: 0.96, green: 0.52, blue: 0.78)
        case .lemon:
            return Color(red: 0.98, green: 0.90, blue: 0.36)
        case .coral:
            return Color(red: 0.98, green: 0.50, blue: 0.38)
        case .lavender:
            return Color(red: 0.74, green: 0.68, blue: 0.98)
        case .jade:
            return Color(red: 0.36, green: 0.82, blue: 0.54)
        }
    }
}

extension LightGlowColor {
    var darkEquivalent: DarkGlowColor {
        let light = LightGlowColor.allCases
        let dark = DarkGlowColor.allCases
        guard let index = light.firstIndex(of: self), index < dark.count else { return .ember }
        return dark[index]
    }
}

extension DarkGlowColor {
    var lightEquivalent: LightGlowColor {
        let dark = DarkGlowColor.allCases
        let light = LightGlowColor.allCases
        guard let index = dark.firstIndex(of: self), index < light.count else { return .peach }
        return light[index]
    }
}

enum WindowID {
    static let prompt = "prompt-window"
    static let settings = "settings-window"
    static let editor = "prompt-editor"
}

enum StarColor: String, CaseIterable, Identifiable, Codable {
    case red
    case orange
    case yellow
    case green
    case blue
    case teal
    case purple
    case pink
    case indigo
    case gray

    var id: String { rawValue }

    var label: String {
        switch self {
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .blue: return "Blue"
        case .teal: return "Teal"
        case .purple: return "Purple"
        case .pink: return "Pink"
        case .indigo: return "Indigo"
        case .gray: return "Gray"
        }
    }

    var color: Color {
        switch self {
        case .red:
            return Color(red: 0.93, green: 0.36, blue: 0.36)
        case .orange:
            return Color(red: 0.95, green: 0.58, blue: 0.22)
        case .yellow:
            return Color(red: 0.95, green: 0.80, blue: 0.28)
        case .green:
            return Color(red: 0.39, green: 0.75, blue: 0.45)
        case .blue:
            return Color(red: 0.38, green: 0.62, blue: 0.95)
        case .teal:
            return Color(red: 0.30, green: 0.78, blue: 0.76)
        case .purple:
            return Color(red: 0.62, green: 0.44, blue: 0.92)
        case .pink:
            return Color(red: 0.94, green: 0.40, blue: 0.68)
        case .indigo:
            return Color(red: 0.38, green: 0.36, blue: 0.88)
        case .gray:
            return Color(red: 0.58, green: 0.60, blue: 0.66)
        }
    }
}

struct Tag: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var order: Int

    init(id: UUID = UUID(), name: String, order: Int) {
        self.id = id
        self.name = name
        self.order = order
    }
}

struct TagClickStat: Codable, Hashable {
    var count: Int
    var lastClick: TimeInterval
    var score: Double
    var lastUpdated: TimeInterval

    init(count: Int, lastClick: TimeInterval, score: Double, lastUpdated: TimeInterval) {
        self.count = count
        self.lastClick = lastClick
        self.score = score
        self.lastUpdated = lastUpdated
    }

    enum CodingKeys: String, CodingKey {
        case count
        case lastClick
        case score
        case lastUpdated
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        count = try container.decodeIfPresent(Int.self, forKey: .count) ?? 0
        lastClick = try container.decodeIfPresent(TimeInterval.self, forKey: .lastClick) ?? 0
        score = try container.decodeIfPresent(Double.self, forKey: .score) ?? Double(count)
        lastUpdated = try container.decodeIfPresent(TimeInterval.self, forKey: .lastUpdated) ?? lastClick
    }
}

@MainActor
final class TagClickHistory: ObservableObject {
    @Published private(set) var stats: [UUID: TagClickStat] = [:]
    private let storageKey = "prompter.tagClickHistory.v1"
    private let halfLifeDays: Double = 14

    init() {
        load()
    }

    func recordClick(_ id: UUID) {
        let now = Date().timeIntervalSince1970
        var stat = stats[id] ?? TagClickStat(count: 0, lastClick: 0, score: 0, lastUpdated: now)
        let decayedScore = decay(stat.score, since: stat.lastUpdated, now: now)
        stat.score = decayedScore + 1
        stat.count += 1
        stat.lastClick = now
        stat.lastUpdated = now
        stats[id] = stat
        save()
    }

    func count(for id: UUID) -> Int {
        stats[id]?.count ?? 0
    }

    func lastClick(for id: UUID) -> TimeInterval {
        stats[id]?.lastClick ?? 0
    }

    func prune(keeping ids: Set<UUID>) {
        let filtered = stats.filter { ids.contains($0.key) }
        if filtered.count != stats.count {
            stats = filtered
            save()
        }
    }

    func sortedTags(_ tags: [Tag]) -> [Tag] {
        let now = Date().timeIntervalSince1970
        return tags.sorted {
            let lhsScore = score(for: $0.id, now: now)
            let rhsScore = score(for: $1.id, now: now)
            if lhsScore != rhsScore {
                return lhsScore > rhsScore
            }
            let lhsLast = lastClick(for: $0.id)
            let rhsLast = lastClick(for: $1.id)
            if lhsLast != rhsLast {
                return lhsLast > rhsLast
            }
            return $0.order < $1.order
        }
    }

    private func score(for id: UUID, now: TimeInterval) -> Double {
        guard let stat = stats[id] else { return 0 }
        return decay(stat.score, since: stat.lastUpdated, now: now)
    }

    private func decay(_ score: Double, since last: TimeInterval, now: TimeInterval) -> Double {
        let halfLife = halfLifeDays * 24 * 60 * 60
        guard halfLife > 0 else { return score }
        let delta = max(0, now - last)
        let multiplier = pow(0.5, delta / halfLife)
        return score * multiplier
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let snapshot = try? JSONDecoder().decode([String: TagClickStat].self, from: data) else {
            return
        }
        let mapped = snapshot.compactMap { key, value -> (UUID, TagClickStat)? in
            guard let id = UUID(uuidString: key) else { return nil }
            return (id, value)
        }
        stats = Dictionary(uniqueKeysWithValues: mapped)
    }

    private func save() {
        let snapshot = Dictionary(uniqueKeysWithValues: stats.map { ($0.key.uuidString, $0.value) })
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}

struct Prompt: Identifiable, Codable, Hashable {
    var id: UUID
    var title: String
    var body: String
    var tagIDs: [UUID]
    var starColor: StarColor?
    var groupPath: GroupPath?
    var isProtected: Bool
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        title: String,
        body: String,
        tagIDs: [UUID],
        starColor: StarColor? = nil,
        groupPath: GroupPath?,
        isProtected: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.tagIDs = tagIDs
        self.starColor = starColor
        self.groupPath = groupPath
        self.isProtected = isProtected
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case body
        case tagIDs
        case starColor
        case groupPath
        case isProtected
        case updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        body = try container.decode(String.self, forKey: .body)
        tagIDs = try container.decode([UUID].self, forKey: .tagIDs)
        starColor = try container.decodeIfPresent(StarColor.self, forKey: .starColor)
        groupPath = try container.decodeIfPresent(GroupPath.self, forKey: .groupPath)
        isProtected = try container.decodeIfPresent(Bool.self, forKey: .isProtected) ?? false
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(body, forKey: .body)
        try container.encode(tagIDs, forKey: .tagIDs)
        try container.encode(starColor, forKey: .starColor)
        try container.encode(groupPath, forKey: .groupPath)
        try container.encode(isProtected, forKey: .isProtected)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

struct PromptDraft: Equatable {
    var title: String
    var body: String
    var tagIDs: [UUID]
    var starColor: StarColor?
    var groupPath: GroupPath?
    var isProtected: Bool

    init(title: String, body: String, tagIDs: [UUID], starColor: StarColor?, groupPath: GroupPath?, isProtected: Bool = false) {
        self.title = title
        self.body = body
        self.tagIDs = tagIDs
        self.starColor = starColor
        self.groupPath = groupPath
        self.isProtected = isProtected
    }

    init(prompt: Prompt) {
        self.title = prompt.title
        self.body = prompt.body
        self.tagIDs = prompt.tagIDs
        self.starColor = prompt.starColor
        self.groupPath = prompt.groupPath
        self.isProtected = prompt.isProtected
    }

    static let empty = PromptDraft(title: "", body: "", tagIDs: [], starColor: nil, groupPath: nil, isProtected: false)
}

struct PromptAttachment: Identifiable, Hashable {
    var id: UUID
    var fileName: String
    var size: Int64
    var typeIdentifier: String?
    var order: Int
}

struct AttachmentDraft: Identifiable, Hashable {
    var id: UUID
    var fileName: String
    var size: Int64
    var typeIdentifier: String?
    var url: URL

    init?(url: URL) {
        guard url.isFileURL, !url.hasDirectoryPath else { return nil }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .typeIdentifierKey])
        let resolvedSize = Int64(values?.fileSize ?? 0)
        let resolvedType = values?.typeIdentifier ?? UTType(filenameExtension: url.pathExtension)?.identifier
        self.id = UUID()
        self.fileName = url.lastPathComponent
        self.size = resolvedSize
        self.typeIdentifier = resolvedType
        self.url = url
    }
}

struct GroupNode: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var children: [GroupNode]

    init(id: UUID = UUID(), name: String, children: [GroupNode] = []) {
        self.id = id
        self.name = name
        self.children = children
    }
}

struct GroupPath: Hashable, Codable {
    var ids: [UUID]

    var rootID: UUID {
        ids[0]
    }

    var leafID: UUID {
        ids[ids.count - 1]
    }

    var parentPath: GroupPath? {
        guard ids.count > 1 else { return nil }
        return GroupPath(ids: Array(ids.dropLast()))
    }

    init(ids: [UUID]) {
        self.ids = ids
    }

    enum CodingKeys: String, CodingKey {
        case ids
        case rootID
        case childID
        case grandchildID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let ids = try container.decodeIfPresent([UUID].self, forKey: .ids), !ids.isEmpty {
            self.ids = ids
            return
        }
        let root = try container.decode(UUID.self, forKey: .rootID)
        let child = try container.decodeIfPresent(UUID.self, forKey: .childID)
        let grand = try container.decodeIfPresent(UUID.self, forKey: .grandchildID)
        var ids = [root]
        if let child {
            ids.append(child)
        }
        if let grand {
            ids.append(grand)
        }
        self.ids = ids
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ids, forKey: .ids)
    }
}

enum GroupSelection: Hashable, Identifiable {
    case all
    case ungrouped
    case path(GroupPath)

    var id: String {
        switch self {
        case .all:
            return "all"
        case .ungrouped:
            return "ungrouped"
        case .path(let path):
            return path.ids.map(\.uuidString).joined(separator: "-")
        }
    }
}

struct GroupItem: Identifiable, Hashable {
    var id: UUID { path.leafID }
    let name: String
    let path: GroupPath
    let depth: Int
}

struct GroupLocation {
    let path: GroupPath
    let parentPath: GroupPath?
    let index: Int
    let node: GroupNode
}

enum GroupInsertPosition {
    case before
    case after
}

struct StoreSnapshot: Codable {
    let groups: [GroupNode]
    let prompts: [Prompt]
    let tags: [Tag]
}

struct StoreSnapshotV1: Codable {
    let groups: [GroupNode]
    let prompts: [LegacyPrompt]
}

struct LegacyPrompt: Codable {
    var id: UUID
    var title: String
    var body: String
    var tags: [String]
    var starColor: StarColor?
    var groupPath: GroupPath?
}

@MainActor
final class PromptStore: ObservableObject {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    @Published var groups: [GroupNode] {
        didSet { save() }
    }
    @Published var prompts: [Prompt] {
        didSet { save() }
    }
    @Published var tags: [Tag] {
        didSet { save() }
    }
    @Published var attachmentsByPrompt: [UUID: [PromptAttachment]] = [:]
    @Published private var protectedAccessExpiries: [UUID: Date] = [:]
    @Published private(set) var syncState: CloudSyncState = .synced
    @Published private(set) var syncErrorMessage: String?

    private let context: NSManagedObjectContext
    private var suppressSave = false
    private var sizeCache: [UUID: Int64] = [:]
    private var attachmentSizeCache: [UUID: Int64] = [:]
    private var saveTask: DispatchWorkItem?
    private var remoteChangeObserver: Any?
    private var syncEventObserver: Any?
    private var pendingPromptChanges: [UUID: Date] = [:]
    private var pendingMetadataChangeDate: Date?
    private var lastSyncDate: Date?
    private var activeSyncEvents: Set<UUID> = []
    private var syncFallbackTask: DispatchWorkItem?
    private var newPromptSeeds: [UUID: GroupPath?] = [:]

    init(context: NSManagedObjectContext) {
        self.context = context
        groups = []
        prompts = []
        tags = []
        suppressSave = true
        loadFromCoreData()
        suppressSave = false
        UserDefaults.standard.removeObject(forKey: "prompter.store.v1")
        remoteChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSPersistentStoreRemoteChange,
            object: context.persistentStoreCoordinator,
            queue: .main
        ) { [weak self] _ in
            self?.reloadFromCloud()
        }
        syncEventObserver = NotificationCenter.default.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification,
            object: PersistenceController.shared.container,
            queue: .main
        ) { [weak self] notification in
            guard let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event else { return }
            self?.handleSyncEvent(event)
        }
    }

    deinit {
        if let remoteChangeObserver {
            NotificationCenter.default.removeObserver(remoteChangeObserver)
        }
        if let syncEventObserver {
            NotificationCenter.default.removeObserver(syncEventObserver)
        }
    }

    var allTags: [Tag] {
        tags.sorted { $0.order < $1.order }
    }

    func prepareNewPrompt(id: UUID, groupPath: GroupPath?) {
        newPromptSeeds[id] = groupPath
    }

    func consumeNewPromptSeed(id: UUID) -> GroupPath? {
        let seed = newPromptSeeds[id] ?? nil
        newPromptSeeds[id] = nil
        return seed
    }

    func flushPendingSave() {
        saveTask?.cancel()
        persistToCoreData()
    }

    func isPromptPossiblyUnsynced(_ id: UUID) -> Bool {
        guard let changedAt = pendingPromptChanges[id] else { return false }
        if let lastSyncDate, changedAt <= lastSyncDate {
            return false
        }
        return true
    }

    private func markPromptChanged(_ id: UUID) {
        pendingPromptChanges[id] = Date()
        scheduleSyncFallbackClear()
        notifyUI()
        updateSyncState()
    }

    private func markMetadataChanged() {
        pendingMetadataChangeDate = Date()
        scheduleSyncFallbackClear()
        notifyUI()
        updateSyncState()
    }

    private func commitGroupOrderChange() {
        let updated = groups
        groups = updated
        markMetadataChanged()
    }

    private func markPromptRemoved(_ id: UUID) {
        pendingPromptChanges[id] = nil
        notifyUI()
        updateSyncState()
    }

    private func prunePendingChanges(upTo date: Date) {
        guard !pendingPromptChanges.isEmpty else { return }
        pendingPromptChanges = pendingPromptChanges.filter { $0.value > date }
        if let pendingMetadataChangeDate, pendingMetadataChangeDate <= date {
            self.pendingMetadataChangeDate = nil
        }
        notifyUI()
    }

    private func notifyUI() {
        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.objectWillChange.send()
            }
        }
    }

    private func scheduleSyncFallbackClear() {
        syncFallbackTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.syncErrorMessage == nil else { return }
            guard self.activeSyncEvents.isEmpty else {
                self.scheduleSyncFallbackClear()
                return
            }
            guard !self.pendingPromptChanges.isEmpty else { return }
            let now = Date()
            self.lastSyncDate = now
            self.prunePendingChanges(upTo: now)
            self.notifyUI()
            self.updateSyncState()
        }
        syncFallbackTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: task)
    }

    private func handleSyncEvent(_ event: NSPersistentCloudKitContainer.Event) {
        if event.endDate == nil {
            activeSyncEvents.insert(event.identifier)
            syncFallbackTask?.cancel()
            updateSyncState()
            return
        }

        activeSyncEvents.remove(event.identifier)
        if event.succeeded {
            syncErrorMessage = nil
            if event.type == .export, let endDate = event.endDate {
                lastSyncDate = endDate
                prunePendingChanges(upTo: endDate)
            }
            syncFallbackTask?.cancel()
        } else {
            syncErrorMessage = event.error?.localizedDescription
        }
        notifyUI()
        updateSyncState()
    }

    private func updateSyncState() {
        if let pendingMetadataChangeDate {
            if lastSyncDate == nil || pendingMetadataChangeDate > (lastSyncDate ?? .distantPast) {
                syncState = .pending
                return
            }
        }
        if syncErrorMessage != nil {
            syncState = .error
            return
        }
        if !activeSyncEvents.isEmpty {
            syncState = .syncing
            return
        }
        if !pendingPromptChanges.isEmpty {
            syncState = .pending
            return
        }
        syncState = .synced
    }

    private func ensureID<T: NSManagedObject>(_ object: T, keyPath: ReferenceWritableKeyPath<T, UUID?>, needsSave: inout Bool) -> UUID {
        if let id = object[keyPath: keyPath] {
            return id
        }
        let newID = UUID()
        object[keyPath: keyPath] = newID
        needsSave = true
        return newID
    }

    private func loadFromCoreData() {
        context.refreshAllObjects()
        let groupRequest = CDGroup.fetchRequest()
        groupRequest.sortDescriptors = [NSSortDescriptor(key: "order", ascending: true)]
        let tagRequest = CDTag.fetchRequest()
        tagRequest.sortDescriptors = [NSSortDescriptor(key: "order", ascending: true)]
        let promptRequest = CDPrompt.fetchRequest()
        promptRequest.sortDescriptors = [NSSortDescriptor(key: "title", ascending: true)]
        let attachmentRequest = CDAttachment.fetchRequest()
        attachmentRequest.sortDescriptors = [NSSortDescriptor(key: "order", ascending: true)]

        let fetchedGroups = (try? context.fetch(groupRequest)) ?? []
        let fetchedTags = (try? context.fetch(tagRequest)) ?? []
        let fetchedPrompts = (try? context.fetch(promptRequest)) ?? []
        let fetchedAttachments = (try? context.fetch(attachmentRequest)) ?? []

        var needsSave = false
        for group in fetchedGroups {
            _ = ensureID(group, keyPath: \.id, needsSave: &needsSave)
        }
        for tag in fetchedTags {
            _ = ensureID(tag, keyPath: \.id, needsSave: &needsSave)
        }
        for prompt in fetchedPrompts {
            _ = ensureID(prompt, keyPath: \.id, needsSave: &needsSave)
        }
        for attachment in fetchedAttachments {
            _ = ensureID(attachment, keyPath: \.id, needsSave: &needsSave)
        }

        groups = buildGroupTree(from: fetchedGroups)
        tags = fetchedTags.map { tag in
            Tag(id: ensureID(tag, keyPath: \.id, needsSave: &needsSave), name: tag.name, order: Int(tag.order))
        }
        sizeCache = Dictionary(uniqueKeysWithValues: fetchedPrompts.map { prompt in
            let textSize = Int64(prompt.bodyText.utf8.count)
            let promptID = ensureID(prompt, keyPath: \.id, needsSave: &needsSave)
            return (promptID, textSize > 0 ? textSize : -1)
        })
        var attachmentsByPrompt: [UUID: [PromptAttachment]] = [:]
        var attachmentSizes: [UUID: Int64] = [:]
        for attachment in fetchedAttachments {
            guard let prompt = attachment.prompt else { continue }
            let promptID = ensureID(prompt, keyPath: \.id, needsSave: &needsSave)
            let item = PromptAttachment(
                id: ensureID(attachment, keyPath: \.id, needsSave: &needsSave),
                fileName: attachment.fileName,
                size: attachment.fileSize,
                typeIdentifier: attachment.typeIdentifier,
                order: Int(attachment.order)
            )
            attachmentsByPrompt[promptID, default: []].append(item)
            attachmentSizes[promptID, default: 0] += attachment.fileSize
        }
        for (promptID, items) in attachmentsByPrompt {
            attachmentsByPrompt[promptID] = items.sorted { $0.order < $1.order }
        }
        self.attachmentsByPrompt = attachmentsByPrompt
        attachmentSizeCache = attachmentSizes
        prompts = fetchedPrompts.map { prompt in
            let tagIDs = prompt.tags.sorted { $0.order < $1.order }.map { tag in
                ensureID(tag, keyPath: \.id, needsSave: &needsSave)
            }
            let resolvedUpdatedAt = prompt.updatedAt ?? prompt.createdAt ?? Date()
            if prompt.updatedAt == nil {
                prompt.updatedAt = resolvedUpdatedAt
                needsSave = true
            }
            if prompt.createdAt == nil {
                prompt.createdAt = resolvedUpdatedAt
                needsSave = true
            }
            return Prompt(
                id: ensureID(prompt, keyPath: \.id, needsSave: &needsSave),
                title: prompt.title,
                body: prompt.bodyText,
                tagIDs: tagIDs,
                starColor: prompt.starColorRaw.flatMap { StarColor(rawValue: $0) },
                groupPath: groupPath(from: prompt.group),
                isProtected: prompt.isProtected,
                updatedAt: resolvedUpdatedAt
            )
        }
        if needsSave {
            try? context.save()
        }
    }

    private func reloadFromCloud() {
        suppressSave = true
        loadFromCoreData()
        suppressSave = false
    }

    func tagName(for id: UUID) -> String? {
        tags.first(where: { $0.id == id })?.name
    }

    func tagNames(for prompt: Prompt) -> [String] {
        let nameMap = Dictionary(uniqueKeysWithValues: tags.map { ($0.id, $0.name) })
        let orderMap = Dictionary(uniqueKeysWithValues: tags.map { ($0.id, $0.order) })
        return prompt.tagIDs
            .sorted { (orderMap[$0] ?? 0) < (orderMap[$1] ?? 0) }
            .compactMap { nameMap[$0] }
    }

    func normalizeTagName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func normalizeTagIDs(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        var result: [UUID] = []
        for id in ids {
            if seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    func addTag(name: String) -> UUID? {
        let trimmed = normalizeTagName(name)
        guard !trimmed.isEmpty else { return nil }
        if let existing = tags.first(where: { $0.name.lowercased() == trimmed.lowercased() }) {
            return existing.id
        }
        let nextOrder = (tags.map(\.order).max() ?? -1) + 1
        let tag = Tag(name: trimmed, order: nextOrder)
        tags.append(tag)
        markMetadataChanged()
        return tag.id
    }

    func tagID(for name: String, createIfNeeded: Bool = true) -> UUID? {
        let trimmed = normalizeTagName(name)
        guard !trimmed.isEmpty else { return nil }
        if let existing = tags.first(where: { $0.name.lowercased() == trimmed.lowercased() }) {
            return existing.id
        }
        return createIfNeeded ? addTag(name: trimmed) : nil
    }

    func groupItems() -> [GroupItem] {
        var items: [GroupItem] = []
        func walk(nodes: [GroupNode], parentIDs: [UUID], depth: Int) {
            for node in nodes {
                let ids = parentIDs + [node.id]
                let path = GroupPath(ids: ids)
                items.append(GroupItem(name: node.name, path: path, depth: depth))
                walk(nodes: node.children, parentIDs: ids, depth: depth + 1)
            }
        }
        walk(nodes: groups, parentIDs: [], depth: 0)
        return items
    }

    func groupSelections(includeAll: Bool = true, includeUngrouped: Bool = true) -> [GroupSelection] {
        var selections: [GroupSelection] = []
        if includeAll { selections.append(.all) }
        if includeUngrouped { selections.append(.ungrouped) }
        func walk(nodes: [GroupNode], parentIDs: [UUID]) {
            for node in nodes {
                let ids = parentIDs + [node.id]
                selections.append(.path(GroupPath(ids: ids)))
                walk(nodes: node.children, parentIDs: ids)
            }
        }
        walk(nodes: groups, parentIDs: [])
        return selections
    }

    func label(for selection: GroupSelection) -> String {
        switch selection {
        case .all:
            return "All Prompts"
        case .ungrouped:
            return "Ungrouped"
        case .path(let path):
            return label(for: path)
        }
    }

    func label(for path: GroupPath) -> String {
        let parts = path.ids.compactMap { groupName(for: $0) }
        return parts.isEmpty ? "Group" : parts.joined(separator: " › ")
    }

    func groupPath(from selection: GroupSelection) -> GroupPath? {
        if case .path(let path) = selection {
            return path
        }
        return nil
    }

    func assignPrompt(id: UUID, to groupPath: GroupPath?) {
        guard let index = prompts.firstIndex(where: { $0.id == id }) else { return }
        objectWillChange.send()
        var updated = prompts
        updated[index].groupPath = groupPath
        updated[index].updatedAt = Date()
        prompts = updated
        markPromptChanged(id)
    }

    func createPrompt(
        id: UUID = UUID(),
        title: String,
        body: String,
        tagIDs: [UUID],
        groupPath: GroupPath?,
        starColor: StarColor? = nil,
        isProtected: Bool = false
    ) -> UUID {
        let prompt = Prompt(
            id: id,
            title: title,
            body: body,
            tagIDs: normalizeTagIDs(tagIDs),
            starColor: starColor,
            groupPath: groupPath,
            isProtected: isProtected,
            updatedAt: Date()
        )
        prompts.append(prompt)
        sizeCache[prompt.id] = Int64(body.utf8.count)
        attachmentsByPrompt[prompt.id] = []
        attachmentSizeCache[prompt.id] = 0
        markPromptChanged(prompt.id)
        return prompt.id
    }

    func duplicatePrompt(id: UUID) -> UUID? {
        guard let prompt = prompts.first(where: { $0.id == id }) else { return nil }
        let newPrompt = Prompt(
            title: "\(prompt.title) Copy",
            body: prompt.body,
            tagIDs: prompt.tagIDs,
            starColor: prompt.starColor,
            groupPath: prompt.groupPath,
            isProtected: prompt.isProtected,
            updatedAt: Date()
        )
        prompts.append(newPrompt)
        copyRichText(from: prompt.id, to: newPrompt.id)
        copyAttachments(from: prompt.id, to: newPrompt.id)
        markPromptChanged(newPrompt.id)
        return newPrompt.id
    }

    func binding(for id: UUID) -> Binding<Prompt>? {
        guard prompts.contains(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { self.prompts.first(where: { $0.id == id }) ?? Prompt(title: "", body: "", tagIDs: [], starColor: nil, groupPath: nil) },
            set: { newValue in
                guard let index = self.prompts.firstIndex(where: { $0.id == id }) else { return }
                self.prompts[index] = newValue
            }
        )
    }

    func updatePrompt(id: UUID, draft: PromptDraft) {
        guard let index = prompts.firstIndex(where: { $0.id == id }) else { return }
        objectWillChange.send()
        let updatedPrompt = Prompt(
            id: prompts[index].id,
            title: draft.title,
            body: draft.body,
            tagIDs: normalizeTagIDs(draft.tagIDs),
            starColor: draft.starColor,
            groupPath: draft.groupPath,
            isProtected: draft.isProtected,
            updatedAt: Date()
        )
        var updated = prompts
        updated[index] = updatedPrompt
        prompts = updated
        sizeCache[id] = Int64(draft.body.utf8.count)
        markPromptChanged(id)
    }

    func setPromptProtection(id: UUID, isProtected: Bool) {
        guard let index = prompts.firstIndex(where: { $0.id == id }) else { return }
        guard prompts[index].isProtected != isProtected else { return }
        objectWillChange.send()
        var updated = prompts
        updated[index].isProtected = isProtected
        updated[index].updatedAt = Date()
        prompts = updated
        clearProtectedAccess(id: id)
        markPromptChanged(id)
    }

    func hasProtectedAccess(id: UUID, durationMinutes: Int) -> Bool {
        guard durationMinutes > 0 else { return false }
        guard let expiry = protectedAccessExpiries[id] else { return false }
        if expiry > Date() {
            return true
        }
        protectedAccessExpiries[id] = nil
        return false
    }

    func grantProtectedAccess(id: UUID, durationMinutes: Int) {
        guard durationMinutes > 0 else { return }
        protectedAccessExpiries[id] = Date().addingTimeInterval(Double(durationMinutes) * 60)
    }

    func clearProtectedAccess(id: UUID) {
        protectedAccessExpiries[id] = nil
    }

    func richText(for id: UUID) -> NSAttributedString {
        guard let prompt = fetchPromptObject(id: id) else {
            return NSAttributedString(string: "")
        }
        if let data = prompt.bodyRTFD,
           let attributed = try? NSAttributedString(
            data: data,
            options: [.documentType: NSAttributedString.DocumentType.rtfd],
            documentAttributes: nil
           ) {
            return attributed
        }
        return NSAttributedString(string: prompt.bodyText)
    }

    func saveRichText(id: UUID, attributedText: NSAttributedString) {
        guard let prompt = fetchPromptObject(id: id) else { return }
        let range = NSRange(location: 0, length: attributedText.length)
        let data = try? attributedText.data(
            from: range,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )
        let size = Int64(attributedText.string.utf8.count)
        if let current = prompts.first(where: { $0.id == id }) {
            prompt.isProtected = current.isProtected
        }
        prompt.bodyRTFD = data
        prompt.bodyText = attributedText.string
        prompt.bodySize = size
        prompt.updatedAt = Date()
        sizeCache[id] = size
        try? context.save()
    }

    func copyRichText(from sourceID: UUID, to destinationID: UUID) {
        guard let source = fetchPromptObject(id: sourceID),
              let destination = fetchPromptObject(id: destinationID) else {
            return
        }
        destination.bodyRTFD = source.bodyRTFD
        destination.bodyText = source.bodyText
        destination.bodySize = source.bodySize
        destination.updatedAt = Date()
        sizeCache[destinationID] = source.bodySize
        try? context.save()
    }

    func copyAttachments(from sourceID: UUID, to destinationID: UUID) {
        guard let destinationPrompt = fetchPromptObject(id: destinationID) else { return }
        let sourceItems = attachments(for: sourceID)
        guard !sourceItems.isEmpty else {
            objectWillChange.send()
            var updated = attachmentsByPrompt
            updated[destinationID] = []
            attachmentsByPrompt = updated
            attachmentSizeCache[destinationID] = 0
            return
        }
        var created: [PromptAttachment] = []
        var totalSize: Int64 = 0
        let now = Date()
        for (index, item) in sourceItems.enumerated() {
            guard let source = fetchAttachmentObject(id: item.id) else { continue }
            let attachment = CDAttachment(context: context)
            let attachmentID = UUID()
            attachment.id = attachmentID
            attachment.fileName = item.fileName
            attachment.data = source.data
            attachment.fileSize = item.size
            attachment.typeIdentifier = item.typeIdentifier
            attachment.order = Int32(index)
            attachment.createdAt = now
            attachment.prompt = destinationPrompt
            created.append(
                PromptAttachment(
                    id: attachmentID,
                    fileName: attachment.fileName,
                    size: attachment.fileSize,
                    typeIdentifier: attachment.typeIdentifier,
                    order: Int(attachment.order)
                )
            )
            totalSize += attachment.fileSize
        }
        objectWillChange.send()
        var updated = attachmentsByPrompt
        updated[destinationID] = created
        attachmentsByPrompt = updated
        attachmentSizeCache[destinationID] = totalSize
        try? context.save()
    }

    func copyPromptToClipboard(id: UUID) {
        let board = NSPasteboard.general
        board.clearContents()
        if let prompt = fetchPromptObject(id: id),
           let data = prompt.bodyRTFD {
            board.setData(data, forType: .rtfd)
            board.setString(prompt.bodyText, forType: .string)
        } else if let prompt = prompts.first(where: { $0.id == id }) {
            board.setString(prompt.body, forType: .string)
        }
    }

    func promptSizeString(id: UUID, fallbackText: String) -> String {
        let textSize: Int64
        if let cached = sizeCache[id], cached > 0 {
            textSize = cached
        } else {
            let resolved = resolvePromptSize(id: id, fallbackText: fallbackText)
            sizeCache[id] = resolved
            textSize = resolved
        }
        let total = textSize + attachmentTotalSize(id: id)
        return formatSize(total)
    }

    func sizeLabel(bytes: Int64) -> String {
        formatSize(bytes)
    }

    func attachmentBytes(promptID: UUID) -> Int64 {
        attachmentTotalSize(id: promptID)
    }

    func updatedLabel(for prompt: Prompt) -> String {
        relativeUpdatedText(from: prompt.updatedAt)
    }

    func updatedLabel(for promptID: UUID) -> String? {
        guard let prompt = prompts.first(where: { $0.id == promptID }) else { return nil }
        return relativeUpdatedText(from: prompt.updatedAt)
    }

    func relativeUpdatedText(from date: Date) -> String {
        let seconds = max(0, Date().timeIntervalSince(date))
        if seconds < 60 {
            return "Just now"
        }
        let minutes = Int(seconds / 60)
        if minutes < 60 {
            return minutes == 1 ? "1 min ago" : "\(minutes) min ago"
        }
        let hours = Int(seconds / 3600)
        if hours < 24 {
            return hours == 1 ? "1 hr ago" : "\(hours) hr ago"
        }
        let days = Int(seconds / 86400)
        if days < 7 {
            return days == 1 ? "1 day ago" : "\(days) days ago"
        }
        return PromptStore.monthDayFormatter.string(from: date)
    }

    private static let monthDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter
    }()

    func attachments(for promptID: UUID) -> [PromptAttachment] {
        let items = attachmentsByPrompt[promptID] ?? []
        return items.sorted { $0.order < $1.order }
    }

    func attachmentBadgeNames(id: UUID, limit: Int = 2) -> [String] {
        let items = attachments(for: id)
        guard !items.isEmpty else { return [] }
        if items.count <= limit {
            return items.map(\.fileName)
        }
        let visible = items.prefix(limit).map(\.fileName)
        return visible + ["+\(items.count - limit)"]
    }

    func addAttachments(promptID: UUID, urls: [URL]) {
        guard let prompt = fetchPromptObject(id: promptID) else { return }
        let fileURLs = urls.filter { $0.isFileURL && !$0.hasDirectoryPath }
        guard !fileURLs.isEmpty else { return }

        var current = attachmentsByPrompt[promptID] ?? []
        var nextOrder = (current.map(\.order).max() ?? -1) + 1
        var addedSize: Int64 = 0
        let now = Date()

        for url in fileURLs {
            guard let data = try? Data(contentsOf: url) else { continue }
            let attachment = CDAttachment(context: context)
            let attachmentID = UUID()
            attachment.id = attachmentID
            attachment.fileName = url.lastPathComponent
            attachment.data = data
            attachment.fileSize = Int64(data.count)
            attachment.typeIdentifier = UTType(filenameExtension: url.pathExtension)?.identifier
            attachment.order = Int32(nextOrder)
            attachment.createdAt = now
            attachment.prompt = prompt

            current.append(
                PromptAttachment(
                    id: attachmentID,
                    fileName: attachment.fileName,
                    size: attachment.fileSize,
                    typeIdentifier: attachment.typeIdentifier,
                    order: nextOrder
                )
            )
            addedSize += attachment.fileSize
            nextOrder += 1
        }

        objectWillChange.send()
        var updated = attachmentsByPrompt
        updated[promptID] = current
        attachmentsByPrompt = updated
        attachmentSizeCache[promptID] = (attachmentSizeCache[promptID] ?? 0) + addedSize
        if let index = prompts.firstIndex(where: { $0.id == promptID }) {
            var updatedPrompts = prompts
            updatedPrompts[index].updatedAt = Date()
            prompts = updatedPrompts
        }
        try? context.save()
        markPromptChanged(promptID)
    }

    func removeAttachment(promptID: UUID, attachmentID: UUID) {
        guard var items = attachmentsByPrompt[promptID],
              let index = items.firstIndex(where: { $0.id == attachmentID }) else { return }
        let removed = items.remove(at: index)
        var reordered: [PromptAttachment] = []
        for (order, item) in items.enumerated() {
            if let object = fetchAttachmentObject(id: item.id) {
                object.order = Int32(order)
            }
            var updated = item
            updated.order = order
            reordered.append(updated)
        }
        objectWillChange.send()
        var updated = attachmentsByPrompt
        updated[promptID] = reordered
        attachmentsByPrompt = updated
        attachmentSizeCache[promptID] = max(0, (attachmentSizeCache[promptID] ?? 0) - removed.size)
        if let index = prompts.firstIndex(where: { $0.id == promptID }) {
            var updatedPrompts = prompts
            updatedPrompts[index].updatedAt = Date()
            prompts = updatedPrompts
        }
        if let object = fetchAttachmentObject(id: attachmentID) {
            context.delete(object)
        }
        try? context.save()
        markPromptChanged(promptID)
    }

    func openAttachment(_ attachmentID: UUID) {
        guard let attachment = fetchAttachmentObject(id: attachmentID),
              let data = attachment.data else { return }
        let fileName = attachment.fileName
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("PrompterAttachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let targetURL = baseDir.appendingPathComponent("\(UUID().uuidString)-\(fileName)")
        do {
            try data.write(to: targetURL, options: .atomic)
            NSWorkspace.shared.open(targetURL)
        } catch {
            debugLog("Failed to open attachment: \(error)")
        }
    }

    func exportAttachment(_ attachmentID: UUID, to directory: URL) {
        guard let attachment = fetchAttachmentObject(id: attachmentID),
              let data = attachment.data else { return }
        let targetURL = uniqueAttachmentURL(in: directory, fileName: attachment.fileName)
        do {
            try data.write(to: targetURL, options: .atomic)
        } catch {
            debugLog("Failed to export attachment: \(error)")
        }
    }

    private func uniqueAttachmentURL(in directory: URL, fileName: String) -> URL {
        let fileManager = FileManager.default
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var candidate = directory.appendingPathComponent(fileName)
        var index = 2
        while fileManager.fileExists(atPath: candidate.path) {
            let suffix = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            candidate = directory.appendingPathComponent(suffix)
            index += 1
        }
        return candidate
    }

    private func resolvePromptSize(id: UUID, fallbackText: String) -> Int64 {
        guard let prompt = fetchPromptObject(id: id) else {
            return Int64(fallbackText.utf8.count)
        }
        if prompt.bodySize > 0 {
            return prompt.bodySize
        }
        let size = Int64(prompt.bodyText.utf8.count)
        prompt.bodySize = size
        try? context.save()
        return size
    }

    private func attachmentTotalSize(id: UUID) -> Int64 {
        if let cached = attachmentSizeCache[id] {
            return cached
        }
        let total = attachments(for: id).reduce(Int64(0)) { $0 + $1.size }
        attachmentSizeCache[id] = total
        return total
    }

    private func formatSize(_ bytes: Int64) -> String {
        let value = Double(max(bytes, 0))
        let kb = 1024.0
        let mb = kb * 1024
        let gb = mb * 1024

        if value < kb {
            return "<1KB"
        }
        if value < mb {
            let kbValue = Int(floor(value / kb))
            return "\(kbValue)KB"
        }
        if value < gb {
            return formatUnit(value / mb, unit: "MB")
        }
        return formatUnit(value / gb, unit: "GB")
    }

    private func formatUnit(_ value: Double, unit: String) -> String {
        let decimals = value < 10 ? 1 : 0
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = decimals
        formatter.minimumFractionDigits = 0
        let text = formatter.string(from: NSNumber(value: value))
            ?? String(format: decimals == 0 ? "%.0f" : "%.1f", value)
        return "\(text)\(unit)"
    }

    private func fetchPromptObject(id: UUID) -> CDPrompt? {
        let request = CDPrompt.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        return try? context.fetch(request).first
    }

    private func fetchAttachmentObject(id: UUID) -> CDAttachment? {
        let request = CDAttachment.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        return try? context.fetch(request).first
    }

    func deletePrompt(id: UUID) {
        let updated = prompts.filter { $0.id != id }
        if updated.count != prompts.count {
            objectWillChange.send()
            prompts = updated
        }
        sizeCache[id] = nil
        attachmentsByPrompt[id] = nil
        attachmentSizeCache[id] = nil
        markPromptRemoved(id)
    }

    func filteredPrompts(selection: GroupSelection, selectedTags: Set<UUID>, selectedStars: Set<StarColor>, searchText: String, searchMode: SearchMode) -> [Prompt] {
        let tokens = normalizedSearchTokens(searchText)

        return prompts.filter { prompt in
            if !matchesSelection(prompt: prompt, selection: selection) {
                return false
            }
            if !selectedTags.isEmpty {
                let promptTags = Set(prompt.tagIDs)
                if !selectedTags.allSatisfy({ promptTags.contains($0) }) {
                    return false
                }
            }
            if !selectedStars.isEmpty {
                if let star = prompt.starColor {
                    if !selectedStars.contains(star) {
                        return false
                    }
                } else {
                    return false
                }
            }
            if !tokens.isEmpty {
                let haystack = searchIndexText(for: prompt)
                switch searchMode {
                case .and:
                    if !tokens.allSatisfy({ haystack.contains($0) }) {
                        return false
                    }
                case .or:
                    if !tokens.contains(where: { haystack.contains($0) }) {
                        return false
                    }
                }
            }
            return true
        }
        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private func normalizedSearchTokens(_ text: String) -> [String] {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}"))
        let trimmed = text.trimmingCharacters(in: trimSet)
        guard !trimmed.isEmpty else { return [] }
        let parts = trimmed.split { $0.isWhitespace || $0 == "\u{3000}" }
        return parts.compactMap { part in
            var token = String(part)
            if token.hasPrefix("#") || token.hasPrefix("\u{FF03}") {
                token.removeFirst()
            }
            token = token.trimmingCharacters(in: trimSet)
            let normalized = token.lowercased()
            return normalized.isEmpty ? nil : normalized
        }
    }

    private func searchIndexText(for prompt: Prompt) -> String {
        var parts: [String] = [prompt.title, prompt.body]
        let tagList = tagNames(for: prompt)
        if !tagList.isEmpty {
            parts.append(tagList.joined(separator: " "))
            parts.append(tagList.map { "#\($0)" }.joined(separator: " "))
        }
        if let path = prompt.groupPath {
            let groupLabel = label(for: path)
            parts.append(groupLabel)
            let groupNames = path.ids.compactMap { groupName(for: $0) }
            if !groupNames.isEmpty {
                parts.append(groupNames.joined(separator: " "))
            }
        } else {
            parts.append("Ungrouped")
        }
        return parts.joined(separator: " ").lowercased()
    }

    func addRootGroup(name: String) {
        let trimmed = normalizeGroupName(name)
        guard !trimmed.isEmpty else { return }
        groups.append(GroupNode(name: trimmed))
        markMetadataChanged()
    }

    func addChildGroup(parentID: UUID, name: String) {
        let trimmed = normalizeGroupName(name)
        guard !trimmed.isEmpty else { return }
        updateGroup(in: &groups, id: parentID) { group in
            group.children.append(GroupNode(name: trimmed))
        }
        markMetadataChanged()
    }

    func normalizeGroupName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func groupExists(name: String, under parentID: UUID?, excluding excludedID: UUID? = nil) -> Bool {
        let trimmed = normalizeGroupName(name)
        guard !trimmed.isEmpty else { return false }
        let target = trimmed.lowercased()
        if let parentID {
            guard let parent = findGroup(id: parentID, in: groups) else { return false }
            return parent.children.contains {
                $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == target && $0.id != excludedID
            }
        }
        return groups.contains {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == target && $0.id != excludedID
        }
    }

    @discardableResult
    func renameGroup(id: UUID, to newName: String) -> Bool {
        let trimmed = normalizeGroupName(newName)
        guard !trimmed.isEmpty else { return false }
        guard let location = findGroupLocation(id: id, in: groups, parentPath: nil) else { return false }
        let parentID = location.parentPath?.leafID
        guard !groupExists(name: trimmed, under: parentID, excluding: id) else { return false }
        var updated = groups
        guard updateGroup(in: &updated, id: id, update: { group in
            group.name = trimmed
        }) else { return false }
        groups = updated
        notifyUI()
        markMetadataChanged()
        return true
    }

    func tagUsageCount(_ tagID: UUID) -> Int {
        prompts.filter { $0.tagIDs.contains(tagID) }.count
    }

    func renameTag(id: UUID, to newName: String) {
        let trimmed = normalizeTagName(newName)
        guard !trimmed.isEmpty else { return }
        if let existing = tags.first(where: { $0.name.lowercased() == trimmed.lowercased() }), existing.id != id {
            let now = Date()
            for index in prompts.indices {
                if prompts[index].tagIDs.contains(id) {
                    prompts[index].tagIDs = normalizeTagIDs(prompts[index].tagIDs.map { $0 == id ? existing.id : $0 })
                    prompts[index].updatedAt = now
                }
            }
            deleteTag(id)
            notifyUI()
            markMetadataChanged()
            return
        }
        if let index = tags.firstIndex(where: { $0.id == id }) {
            var updated = tags
            updated[index].name = trimmed
            tags = updated
            notifyUI()
            markMetadataChanged()
        }
    }

    func deleteTag(_ id: UUID) {
        let now = Date()
        for index in prompts.indices {
            if prompts[index].tagIDs.contains(id) {
                prompts[index].tagIDs = normalizeTagIDs(prompts[index].tagIDs.filter { $0 != id })
                prompts[index].updatedAt = now
            }
        }
        tags.removeAll { $0.id == id }
        reindexTags()
        notifyUI()
        markMetadataChanged()
    }

    @discardableResult
    func moveTag(id: UUID, relativeTo targetID: UUID, position: GroupInsertPosition) -> Bool {
        guard id != targetID,
              let fromIndex = tags.firstIndex(where: { $0.id == id }),
              let targetIndex = tags.firstIndex(where: { $0.id == targetID }) else {
            debugLog("Tag reorder: invalid move id=\(id) target=\(targetID)")
            return false
        }
        var updated = tags
        var insertIndex = targetIndex + (position == .after ? 1 : 0)
        if fromIndex < insertIndex {
            insertIndex -= 1
        }
        let tag = updated.remove(at: fromIndex)
        updated.insert(tag, at: insertIndex)
        updated = reindexedTags(updated)
        tags = updated
        debugLog("Tag reorder: moved id=\(id) target=\(targetID) position=\(position)")
        return true
    }

    private func reindexTags() {
        tags = reindexedTags(tags)
    }

    private func reindexedTags(_ tags: [Tag]) -> [Tag] {
        var updated = tags
        for index in updated.indices {
            updated[index].order = index
        }
        return updated
    }

    @discardableResult
    func deleteGroup(id: UUID) -> GroupPath? {
        guard let location = findGroupLocation(id: id, in: groups, parentPath: nil) else { return nil }
        guard location.node.children.isEmpty else { return nil }
        let parentPath = location.parentPath
        _ = removeGroup(in: &groups, id: id)
        let oldPrefix = groupPathIDs(location.path)
        let now = Date()
        for index in prompts.indices {
            guard let path = prompts[index].groupPath else { continue }
            let ids = groupPathIDs(path)
            if isPrefix(oldPrefix, ids) {
                prompts[index].groupPath = parentPath
                prompts[index].updatedAt = now
            }
        }
        return parentPath
    }

    func groupHasChildren(id: UUID) -> Bool {
        guard let node = findGroup(id: id, in: groups) else { return false }
        return !node.children.isEmpty
    }

    @discardableResult
    func moveGroup(id: UUID, toParent parentPath: GroupPath?, insertIndex: Int? = nil) -> GroupPath? {
        let allowSameParent = insertIndex != nil
        guard canMoveGroup(id: id, toParent: parentPath, allowSameParent: allowSameParent),
              let location = findGroupLocation(id: id, in: groups, parentPath: nil),
              let node = removeGroup(in: &groups, id: id) else {
            return nil
        }

        insertGroup(node, toParent: parentPath, at: insertIndex)
        let newPath = groupPathForMovedGroup(groupID: id, parentPath: parentPath)
        updatePromptPathsForMove(oldPath: location.path, newParentPath: parentPath, groupID: id)
        commitGroupOrderChange()
        return newPath
    }

    func moveGroupUp(id: UUID) -> Bool {
        guard let location = findGroupLocation(id: id, in: groups, parentPath: nil), location.index > 0 else { return false }
        let newIndex = location.index - 1
        if let parentPath = location.parentPath {
            updateGroup(in: &groups, id: parentPath.leafID) { group in
                moveGroupInArray(&group.children, from: location.index, to: newIndex)
            }
        } else {
            moveGroupInArray(&groups, from: location.index, to: newIndex)
        }
        commitGroupOrderChange()
        return true
    }

    func moveGroupDown(id: UUID) -> Bool {
        guard let location = findGroupLocation(id: id, in: groups, parentPath: nil) else { return false }
        let maxIndex: Int
        if let parentPath = location.parentPath,
           let parent = findGroup(id: parentPath.leafID, in: groups) {
            maxIndex = parent.children.count - 1
        } else {
            maxIndex = groups.count - 1
        }
        guard location.index < maxIndex else { return false }
        let newIndex = location.index + 1
        if let parentPath = location.parentPath {
            updateGroup(in: &groups, id: parentPath.leafID) { group in
                moveGroupInArray(&group.children, from: location.index, to: newIndex)
            }
        } else {
            moveGroupInArray(&groups, from: location.index, to: newIndex)
        }
        commitGroupOrderChange()
        return true
    }

    func canMoveGroupUp(id: UUID) -> Bool {
        guard let location = findGroupLocation(id: id, in: groups, parentPath: nil) else { return false }
        return location.index > 0
    }

    func canMoveGroupDown(id: UUID) -> Bool {
        guard let location = findGroupLocation(id: id, in: groups, parentPath: nil) else { return false }
        let maxIndex: Int
        if let parentPath = location.parentPath,
           let parent = findGroup(id: parentPath.leafID, in: groups) {
            maxIndex = parent.children.count - 1
        } else {
            maxIndex = groups.count - 1
        }
        return location.index < maxIndex
    }

    func canMoveGroup(id: UUID, toParent parentPath: GroupPath?, allowSameParent: Bool = false) -> Bool {
        guard let location = findGroupLocation(id: id, in: groups, parentPath: nil) else { return false }
        if !allowSameParent, location.parentPath == parentPath {
            return false
        }
        let subtreeIDs = groupIDs(in: location.node)
        if let parentPath, subtreeIDs.contains(parentPath.leafID) {
            return false
        }
        return true
    }

    @discardableResult
    func moveGroup(id: UUID, relativeTo targetID: UUID, position: GroupInsertPosition) -> GroupPath? {
        guard id != targetID,
              let targetLocation = findGroupLocation(id: targetID, in: groups, parentPath: nil),
              canMoveGroup(id: id, toParent: targetLocation.parentPath, allowSameParent: true) else {
            return nil
        }

        var insertIndex = targetLocation.index + (position == .after ? 1 : 0)
        if let dragLocation = findGroupLocation(id: id, in: groups, parentPath: nil),
           dragLocation.parentPath == targetLocation.parentPath,
           dragLocation.index < insertIndex {
            insertIndex -= 1
        }

        return moveGroup(id: id, toParent: targetLocation.parentPath, insertIndex: insertIndex)
    }

    private func matchesSelection(prompt: Prompt, selection: GroupSelection) -> Bool {
        switch selection {
        case .all:
            return true
        case .ungrouped:
            return prompt.groupPath == nil
        case .path(let filterPath):
            guard let path = prompt.groupPath else { return false }
            return isPrefix(filterPath.ids, path.ids)
        }
    }

    @discardableResult
    private func updateGroup(in groups: inout [GroupNode], id: UUID, update: (inout GroupNode) -> Void) -> Bool {
        for index in groups.indices {
            if groups[index].id == id {
                update(&groups[index])
                return true
            }
            if updateGroup(in: &groups[index].children, id: id, update: update) {
                return true
            }
        }
        return false
    }

    private func findGroup(id: UUID, in groups: [GroupNode]) -> GroupNode? {
        for group in groups {
            if group.id == id {
                return group
            }
            if let found = findGroup(id: id, in: group.children) {
                return found
            }
        }
        return nil
    }

    private func findGroupLocation(id: UUID, in groups: [GroupNode], parentPath: GroupPath?) -> GroupLocation? {
        for (index, group) in groups.enumerated() {
            let path = GroupPath(ids: (parentPath?.ids ?? []) + [group.id])

            if group.id == id {
                return GroupLocation(path: path, parentPath: parentPath, index: index, node: group)
            }
            if let found = findGroupLocation(id: id, in: group.children, parentPath: path) {
                return found
            }
        }
        return nil
    }

    private func removeGroup(in groups: inout [GroupNode], id: UUID) -> GroupNode? {
        for index in groups.indices {
            if groups[index].id == id {
                return groups.remove(at: index)
            }
            if let removed = removeGroup(in: &groups[index].children, id: id) {
                return removed
            }
        }
        return nil
    }

    private func insertGroup(_ node: GroupNode, toParent parentPath: GroupPath?, at index: Int?) {
        if let parentPath {
            updateGroup(in: &groups, id: parentPath.leafID) { group in
                if let index, group.children.indices.contains(index) {
                    group.children.insert(node, at: index)
                } else {
                    group.children.append(node)
                }
            }
        } else {
            if let index, groups.indices.contains(index) {
                groups.insert(node, at: index)
            } else {
                groups.append(node)
            }
        }
    }

    private func updatePromptPathsForMove(oldPath: GroupPath, newParentPath: GroupPath?, groupID: UUID) {
        let oldPrefix = groupPathIDs(oldPath)
        let parentIDs = newParentPath?.ids ?? []
        let now = Date()
        for index in prompts.indices {
            guard let path = prompts[index].groupPath else { continue }
            let ids = groupPathIDs(path)
            guard isPrefix(oldPrefix, ids) else { continue }
            let tail = Array(ids.dropFirst(oldPrefix.count))
            let newIDs = parentIDs + [groupID] + tail
            prompts[index].groupPath = groupPath(from: newIDs)
            prompts[index].updatedAt = now
            markPromptChanged(prompts[index].id)
        }
    }

    private func groupPathForMovedGroup(groupID: UUID, parentPath: GroupPath?) -> GroupPath {
        return GroupPath(ids: (parentPath?.ids ?? []) + [groupID])
    }

    private func groupIDs(in node: GroupNode) -> Set<UUID> {
        var ids: Set<UUID> = [node.id]
        for child in node.children {
            ids.formUnion(groupIDs(in: child))
        }
        return ids
    }

    private func groupPathIDs(_ path: GroupPath) -> [UUID] {
        path.ids
    }

    private func groupPath(from ids: [UUID]) -> GroupPath? {
        guard !ids.isEmpty else { return nil }
        return GroupPath(ids: ids)
    }

    private func groupPath(from group: CDGroup?) -> GroupPath? {
        guard let group else { return nil }
        var ids: [UUID] = []
        var current: CDGroup? = group
        while let node = current {
            guard let nodeID = node.id else { break }
            ids.append(nodeID)
            current = node.parent
        }
        return GroupPath(ids: ids.reversed())
    }

    private func isPrefix(_ prefix: [UUID], _ ids: [UUID]) -> Bool {
        guard ids.count >= prefix.count else { return false }
        return zip(prefix, ids).allSatisfy { $0 == $1 }
    }

    private func moveGroupInArray(_ array: inout [GroupNode], from: Int, to: Int) {
        guard array.indices.contains(from), array.indices.contains(to) else { return }
        let node = array.remove(at: from)
        array.insert(node, at: to)
    }

    private func groupName(for id: UUID) -> String? {
        findGroup(id: id, in: groups)?.name
    }

    private struct GroupRecord {
        let id: UUID
        let name: String
        let order: Int
        let parentID: UUID?
    }

    private func buildGroupTree(from groups: [CDGroup]) -> [GroupNode] {
        let grouped = Dictionary(grouping: groups) { $0.parent?.id }
        func build(parentID: UUID?) -> [GroupNode] {
            let children = (grouped[parentID] ?? []).sorted { $0.order < $1.order }
            return children.compactMap { group in
                guard let groupID = group.id else { return nil }
                return GroupNode(id: groupID, name: group.name, children: build(parentID: groupID))
            }
        }
        return build(parentID: nil)
    }

    private func flattenGroupNodes(_ nodes: [GroupNode], parentID: UUID? = nil) -> [GroupRecord] {
        var records: [GroupRecord] = []
        for (index, node) in nodes.enumerated() {
            records.append(GroupRecord(id: node.id, name: node.name, order: index, parentID: parentID))
            records.append(contentsOf: flattenGroupNodes(node.children, parentID: node.id))
        }
        return records
    }

    private func save() {
        guard !suppressSave else { return }
        saveTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, !self.suppressSave else { return }
            self.persistToCoreData()
        }
        saveTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: task)
    }

    private func persistToCoreData() {
        let groupRecords = flattenGroupNodes(groups)
        let groupIDs = Set(groupRecords.map(\.id))
        let tagIDs = Set(tags.map(\.id))
        let promptIDs = Set(prompts.map(\.id))

        do {
            let existingGroups = try context.fetch(CDGroup.fetchRequest())
            var groupMap: [UUID: CDGroup] = Dictionary(uniqueKeysWithValues: existingGroups.compactMap { group in
                guard let id = group.id else { return nil }
                return (id, group)
            })

            for group in existingGroups {
                guard let id = group.id else {
                    context.delete(group)
                    continue
                }
                if !groupIDs.contains(id) {
                    context.delete(group)
                }
            }

            for record in groupRecords {
                let group = groupMap[record.id] ?? CDGroup(context: context)
                group.id = record.id
                group.name = record.name
                group.order = Int32(record.order)
                groupMap[record.id] = group
            }

            for record in groupRecords {
                if let parentID = record.parentID {
                    groupMap[record.id]?.parent = groupMap[parentID]
                } else {
                    groupMap[record.id]?.parent = nil
                }
            }

            let existingTags = try context.fetch(CDTag.fetchRequest())
            var tagMap: [UUID: CDTag] = Dictionary(uniqueKeysWithValues: existingTags.compactMap { tag in
                guard let id = tag.id else { return nil }
                return (id, tag)
            })

            for tag in existingTags {
                guard let id = tag.id else {
                    context.delete(tag)
                    continue
                }
                if !tagIDs.contains(id) {
                    context.delete(tag)
                }
            }

            for tag in tags {
                let entry = tagMap[tag.id] ?? CDTag(context: context)
                entry.id = tag.id
                entry.name = tag.name
                entry.order = Int32(tag.order)
                tagMap[tag.id] = entry
            }

            let existingPrompts = try context.fetch(CDPrompt.fetchRequest())
            var promptMap: [UUID: CDPrompt] = Dictionary(uniqueKeysWithValues: existingPrompts.compactMap { prompt in
                guard let id = prompt.id else { return nil }
                return (id, prompt)
            })

            for prompt in existingPrompts {
                guard let id = prompt.id else {
                    context.delete(prompt)
                    continue
                }
                if !promptIDs.contains(id) {
                    context.delete(prompt)
                }
            }

            for prompt in prompts {
                let entry = promptMap[prompt.id] ?? CDPrompt(context: context)
                if entry.createdAt == nil {
                    entry.createdAt = prompt.updatedAt
                }
                entry.updatedAt = prompt.updatedAt
                entry.id = prompt.id
                entry.title = prompt.title
                entry.bodyText = prompt.body
                entry.bodySize = sizeCache[prompt.id] ?? Int64(prompt.body.utf8.count)
                entry.starColorRaw = prompt.starColor?.rawValue
                entry.isProtected = prompt.isProtected
                if let leafID = prompt.groupPath?.leafID {
                    entry.group = groupMap[leafID]
                } else {
                    entry.group = nil
                }
                entry.tags = Set(prompt.tagIDs.compactMap { tagMap[$0] })
                promptMap[prompt.id] = entry
            }

            if context.hasChanges {
                try context.save()
            }
        } catch {
            debugLog("Core Data save failed: \(error)")
        }
    }

    private static func seedGroups() -> [GroupNode] {
        []
    }

    private static func seedPrompts(groups _: [GroupNode]) -> (tags: [Tag], prompts: [Prompt]) {
        ([], [])
    }

    func clearAllData() {
        suppressSave = true
        let requests: [NSFetchRequest<NSFetchRequestResult>] = [
            CDAttachment.fetchRequest(),
            CDPrompt.fetchRequest(),
            CDTag.fetchRequest(),
            CDGroup.fetchRequest(),
        ]
        for request in requests {
            let delete = NSBatchDeleteRequest(fetchRequest: request)
            _ = try? context.execute(delete)
        }
        context.reset()
        groups = []
        prompts = []
        tags = []
        sizeCache = [:]
        attachmentsByPrompt = [:]
        attachmentSizeCache = [:]
        pendingPromptChanges = [:]
        pendingMetadataChangeDate = nil
        lastSyncDate = nil
        syncErrorMessage = nil
        activeSyncEvents.removeAll()
        syncFallbackTask?.cancel()
        updateSyncState()
        suppressSave = false
    }

    private static func migrateLegacy(prompts legacyPrompts: [LegacyPrompt]) -> (tags: [Tag], prompts: [Prompt]) {
        let tagNames = uniqueTagNames(from: legacyPrompts.flatMap(\.tags))
        let tags = tagNames.enumerated().map { Tag(name: $0.element, order: $0.offset) }
        let tagMap = Dictionary(uniqueKeysWithValues: tags.map { ($0.name.lowercased(), $0.id) })

        let prompts = legacyPrompts.map { legacy in
            let ids = legacy.tags.compactMap { tagMap[$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] }
            return Prompt(
                id: legacy.id,
                title: legacy.title,
                body: legacy.body,
                tagIDs: ids,
                starColor: legacy.starColor,
                groupPath: legacy.groupPath,
                updatedAt: Date()
            )
        }
        return (tags, prompts)
    }

    private static func uniqueTagNames(from tags: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for tag in tags {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.lowercased()
            if !key.isEmpty, seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}

struct Theme {
    static var accent: Color {
        Color.accentColor
    }

    static func accentColor(
        scheme: ColorScheme,
        appearance: AppearanceMode,
        darkGlow: DarkGlowColor,
        lightGlow: LightGlowColor
    ) -> Color {
        let resolvedScheme: ColorScheme
        switch appearance {
        case .light:
            resolvedScheme = .light
        case .dark:
            resolvedScheme = .dark
        case .system:
            resolvedScheme = scheme
        }

        return resolvedScheme == .dark ? darkGlow.color : lightGlow.color
    }

    static func backgroundGradient(_ scheme: ColorScheme) -> LinearGradient {
        let start = scheme == .dark
        ? Color(red: 0.08, green: 0.09, blue: 0.12)
        : Color(red: 0.97, green: 0.95, blue: 0.93)
        let end = scheme == .dark
        ? Color(red: 0.14, green: 0.12, blue: 0.10)
        : Color(red: 0.93, green: 0.93, blue: 0.96)
        return LinearGradient(colors: [start, end], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static func glow(_ scheme: ColorScheme, darkGlow: DarkGlowColor, lightGlow: LightGlowColor) -> Color {
        scheme == .dark
        ? darkGlow.color
        : lightGlow.color
    }

    static func panel(_ scheme: ColorScheme) -> Color {
        scheme == .dark
        ? Color(red: 0.15, green: 0.16, blue: 0.20)
        : Color(red: 1.00, green: 0.99, blue: 0.97)
    }

    static func card(_ scheme: ColorScheme) -> Color {
        scheme == .dark
        ? Color(red: 0.17, green: 0.18, blue: 0.22)
        : Color(red: 1.00, green: 1.00, blue: 1.00)
    }

    static func cardBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
        ? Color.white.opacity(0.08)
        : Color.black.opacity(0.06)
    }

    static func textPrimary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white : Color.black
    }

    static func textSecondary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.7) : Color.black.opacity(0.6)
    }

    static func chipBackground(_ scheme: ColorScheme, isSelected: Bool) -> Color {
        if isSelected {
            return accent.opacity(scheme == .dark ? 0.35 : 0.2)
        }
        return scheme == .dark
        ? Color.white.opacity(0.07)
        : Color.black.opacity(0.05)
    }

    static func chipText(_ scheme: ColorScheme, isSelected: Bool) -> Color {
        isSelected ? accent : textSecondary(scheme)
    }

    static func pattern(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)
    }
}

private struct FontScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0
}

extension EnvironmentValues {
    var fontScale: CGFloat {
        get { self[FontScaleKey.self] }
        set { self[FontScaleKey.self] = newValue }
    }
}

struct PrompterFontModifier: ViewModifier {
    @Environment(\.fontScale) private var fontScale
    let size: CGFloat

    func body(content: Content) -> some View {
        content.font(.custom("Avenir Next", size: size * fontScale))
    }
}

extension View {
    func prompterFont(_ size: CGFloat) -> some View {
        modifier(PrompterFontModifier(size: size))
    }
}

struct WindowSizing {
    static let prompt = CGSize(width: 480, height: 400)
    static let editor = CGSize(width: 720, height: 560)
    static let settings = CGSize(width: 360, height: 360)
    static let promptSidebarWidth: CGFloat = 220
}

@MainActor
final class WindowRegistry: ObservableObject {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    weak var promptWindow: NSWindow?
    var openPromptWindow: (() -> Void)?

    func registerPromptWindow(_ window: NSWindow) {
        promptWindow = window
    }

    func clearPromptWindow() {
        promptWindow = nil
    }

    func showPromptWindow() {
        guard let window = promptWindow else {
            openPromptWindow?()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        if !window.isVisible {
            clearPromptWindow()
            openPromptWindow?()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func togglePromptWindow() {
        guard let window = promptWindow else {
            showPromptWindow()
            return
        }
        if window.isVisible {
            hidePromptWindow()
        } else {
            showPromptWindow()
        }
    }

    func hidePromptWindow() {
        promptWindow?.orderOut(nil)
    }
}

final class WindowDockingController: NSObject, NSWindowDelegate {
    var dockSide: DockSide
    var onClose: (() -> Void)?
    private var isSnapping = false

    init(dockSide: DockSide) {
        self.dockSide = dockSide
    }

    func windowDidResize(_ notification: Notification) {
        snap(notification.object as? NSWindow)
    }

    func windowDidMove(_ notification: Notification) {
        snap(notification.object as? NSWindow)
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    func snap(_ window: NSWindow?) {
        guard dockSide != .floating else { return }
        guard let window, let screen = window.screen, !isSnapping else { return }
        let frame = window.frame
        let visible = screen.visibleFrame
        var newFrame = frame
        newFrame.size.height = visible.size.height
        newFrame.origin.y = visible.origin.y
        if dockSide == .left {
            newFrame.origin.x = visible.origin.x
        } else {
            newFrame.origin.x = visible.maxX - frame.size.width
        }
        isSnapping = true
        window.setFrame(newFrame, display: true, animate: false)
        isSnapping = false
    }
}

struct WindowDockingAccessor: NSViewRepresentable {
    var dockSide: DockSide
    @EnvironmentObject private var windowRegistry: WindowRegistry

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            windowRegistry.registerPromptWindow(window)
            configurePromptWindow(window, dockSide: dockSide)
            if context.coordinator.controller == nil {
                let controller = WindowDockingController(dockSide: dockSide)
                controller.onClose = {
                    windowRegistry.clearPromptWindow()
                }
                window.delegate = controller
                context.coordinator.controller = controller
            }
            context.coordinator.controller?.snap(window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            configurePromptWindow(window, dockSide: dockSide)
            context.coordinator.controller?.dockSide = dockSide
            context.coordinator.controller?.snap(window)
        }
    }

    final class Coordinator {
        var controller: WindowDockingController?
    }
}

fileprivate struct HotKeySelection: Equatable, Hashable {
    var keyCode: Int
    var modifiers: Int
}

private enum HotKeyPreferences {
    static let keyCodeKey = "prompter.hotkey.keycode"
    static let modifiersKey = "prompter.hotkey.modifiers"
    static let defaultSelection = HotKeySelection(
        keyCode: Int(kVK_ANSI_K),
        modifiers: Int(cmdKey | optionKey)
    )

    static func load() -> HotKeySelection {
        let defaults = UserDefaults.standard
        let keyCode = defaults.object(forKey: keyCodeKey) as? Int ?? defaultSelection.keyCode
        let modifiers = defaults.object(forKey: modifiersKey) as? Int ?? defaultSelection.modifiers
        return HotKeySelection(keyCode: keyCode, modifiers: modifiers)
    }

    static func save(_ selection: HotKeySelection) {
        let defaults = UserDefaults.standard
        defaults.set(selection.keyCode, forKey: keyCodeKey)
        defaults.set(selection.modifiers, forKey: modifiersKey)
    }
}

private struct HotKeyKeyOption: Identifiable {
    let keyCode: Int
    let label: String

    var id: Int { keyCode }
}

private let hotKeyKeyOptions: [HotKeyKeyOption] = [
    .init(keyCode: Int(kVK_ANSI_A), label: "A"),
    .init(keyCode: Int(kVK_ANSI_B), label: "B"),
    .init(keyCode: Int(kVK_ANSI_C), label: "C"),
    .init(keyCode: Int(kVK_ANSI_D), label: "D"),
    .init(keyCode: Int(kVK_ANSI_E), label: "E"),
    .init(keyCode: Int(kVK_ANSI_F), label: "F"),
    .init(keyCode: Int(kVK_ANSI_G), label: "G"),
    .init(keyCode: Int(kVK_ANSI_H), label: "H"),
    .init(keyCode: Int(kVK_ANSI_I), label: "I"),
    .init(keyCode: Int(kVK_ANSI_J), label: "J"),
    .init(keyCode: Int(kVK_ANSI_K), label: "K"),
    .init(keyCode: Int(kVK_ANSI_L), label: "L"),
    .init(keyCode: Int(kVK_ANSI_M), label: "M"),
    .init(keyCode: Int(kVK_ANSI_N), label: "N"),
    .init(keyCode: Int(kVK_ANSI_O), label: "O"),
    .init(keyCode: Int(kVK_ANSI_P), label: "P"),
    .init(keyCode: Int(kVK_ANSI_Q), label: "Q"),
    .init(keyCode: Int(kVK_ANSI_R), label: "R"),
    .init(keyCode: Int(kVK_ANSI_S), label: "S"),
    .init(keyCode: Int(kVK_ANSI_T), label: "T"),
    .init(keyCode: Int(kVK_ANSI_U), label: "U"),
    .init(keyCode: Int(kVK_ANSI_V), label: "V"),
    .init(keyCode: Int(kVK_ANSI_W), label: "W"),
    .init(keyCode: Int(kVK_ANSI_X), label: "X"),
    .init(keyCode: Int(kVK_ANSI_Y), label: "Y"),
    .init(keyCode: Int(kVK_ANSI_Z), label: "Z")
]

private func hotKeyDisplayString(for selection: HotKeySelection) -> String {
    var parts: [String] = []
    if selection.modifiers & Int(cmdKey) != 0 {
        parts.append("Command")
    }
    if selection.modifiers & Int(optionKey) != 0 {
        parts.append("Option")
    }
    if selection.modifiers & Int(shiftKey) != 0 {
        parts.append("Shift")
    }
    if selection.modifiers & Int(controlKey) != 0 {
        parts.append("Control")
    }
    let keyLabel = hotKeyKeyOptions.first { $0.keyCode == selection.keyCode }?.label ?? "?"
    parts.append(keyLabel)
    return parts.joined(separator: " + ")
}

@MainActor
final class HotKeyCenter: ObservableObject {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private unowned let registry: WindowRegistry

    init(registry: WindowRegistry) {
        self.registry = registry
        register()
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
        }
    }

    private func register() {
        installHandlerIfNeeded()
        _ = apply(selection: HotKeyPreferences.load())
    }

    fileprivate func apply(selection: HotKeySelection) -> OSStatus {
        installHandlerIfNeeded()
        return registerHotKey(keyCode: selection.keyCode, modifiers: selection.modifiers)
    }

    private func registerHotKey(keyCode: Int, modifiers: Int) -> OSStatus {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        let hotKeyID = EventHotKeyID(signature: OSType("PMPT".fourCharCode), id: 1)
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            hotKeyRef = nil
        }
        return status
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let pointer = UnsafeMutableRawPointer(Unmanaged.passUnretained(registry).toOpaque())
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let registry = Unmanaged<WindowRegistry>.fromOpaque(userData).takeUnretainedValue()
                registry.togglePromptWindow()
                return noErr
            },
            1,
            &eventSpec,
            pointer,
            &handlerRef
        )
    }
}

struct BackgroundView: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage("darkGlowColor") private var darkGlowColor: DarkGlowColor = .ember
    @AppStorage("lightGlowColor") private var lightGlowColor: LightGlowColor = .peach
    var opacity: Double = 1.0

    var body: some View {
        ZStack {
            Theme.backgroundGradient(scheme).ignoresSafeArea()
            RadialGradient(
                colors: [Theme.glow(scheme, darkGlow: darkGlowColor, lightGlow: lightGlowColor), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 500
            )
            .blendMode(scheme == .dark ? .screen : .normal)
            .opacity(scheme == .dark ? 0.45 : 0.65)
            PatternView()
                .opacity(0.25)
        }
        .opacity(opacity)
    }
}

struct PatternView: View {
    @Environment(\.colorScheme) private var scheme
    var schemeOverride: ColorScheme? = nil

    private var resolvedScheme: ColorScheme {
        schemeOverride ?? scheme
    }

    var body: some View {
        Canvas { context, size in
            let spacing: CGFloat = 26
            var path = Path()
            for y in stride(from: 0, through: size.height, by: spacing) {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(path, with: .color(Theme.pattern(resolvedScheme)), lineWidth: 0.5)
        }
    }
}

struct GlowOptionButton: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let color: Color
    let previewScheme: ColorScheme
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                GlowPreviewCard(color: color, isSelected: isSelected, scheme: previewScheme)
                Text(label)
                    .prompterFont(11)
                    .foregroundStyle(Theme.textSecondary(scheme))
            }
        }
        .buttonStyle(.plain)
    }
}

struct GlowPreviewCard: View {
    let color: Color
    let isSelected: Bool
    let scheme: ColorScheme

    var body: some View {
        ZStack {
            Theme.backgroundGradient(scheme)
            RadialGradient(
                colors: [color, .clear],
                center: .topTrailing,
                startRadius: 6,
                endRadius: 90
            )
            .blendMode(scheme == .dark ? .screen : .normal)
            .opacity(scheme == .dark ? 0.6 : 0.85)
            PatternView(schemeOverride: scheme)
                .opacity(0.25)
        }
        .frame(width: 70, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(isSelected ? Theme.accent : Theme.cardBorder(scheme), lineWidth: isSelected ? 2 : 1)
        )
    }
}

struct PromptWindowView: View {
    @EnvironmentObject private var store: PromptStore
    @EnvironmentObject private var windowRegistry: WindowRegistry
    @EnvironmentObject private var everywhereStore: EverywhereStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var scheme
    @AppStorage("dockSide") private var dockSide: DockSide = .right
    @AppStorage("appearanceMode") private var appearanceMode: AppearanceMode = .system
    @AppStorage("darkGlowColor") private var darkGlowColor: DarkGlowColor = .ember
    @AppStorage("lightGlowColor") private var lightGlowColor: LightGlowColor = .peach
    @AppStorage("promptBackgroundOpacity") private var promptBackgroundOpacity: Double = 1.0
    @AppStorage("followSpaces") private var followSpaces = false
    @AppStorage("everywhereEnabled") private var everywhereEnabled = true
    @AppStorage("searchMode") private var searchMode: SearchMode = .and
    @State private var groupSelection: GroupSelection = .all
    @State private var selectedTags: Set<UUID> = []
    @State private var selectedStars: Set<StarColor> = []
    @State private var searchText = ""
    @State private var everywhereHeight: CGFloat = 200
    @State private var everywhereDragStart: CGFloat?
    @State private var showsGroups = true
    @State private var sidebarWidth: CGFloat = WindowSizing.promptSidebarWidth
    @State private var sidebarDragStart: CGFloat?
    @State private var showsTagManager = false
    @StateObject private var tagClickHistory = TagClickHistory()

    private var filteredPrompts: [Prompt] {
        store.filteredPrompts(
            selection: groupSelection,
            selectedTags: selectedTags,
            selectedStars: selectedStars,
            searchText: searchText,
            searchMode: searchMode
        )
    }

    var body: some View {
        ZStack {
            BackgroundView(opacity: promptBackgroundOpacity)
            VStack(spacing: 12) {
                header
                filterPanel
                GeometryReader { proxy in
                    let minEverywhereHeight: CGFloat = 160
                    let maxEverywhereHeight = max(minEverywhereHeight, proxy.size.height * 0.6)
                    let dividerHeight: CGFloat = everywhereEnabled ? 12 : 0
                    let gap: CGFloat = everywhereEnabled ? 8 : 0
                    let totalSpacing = everywhereEnabled ? gap * 2 : 0
                    let clampedEverywhere = min(max(everywhereHeight, minEverywhereHeight), maxEverywhereHeight)
                    let topHeight = max(proxy.size.height - clampedEverywhere - dividerHeight - totalSpacing, 160)
                    VStack(spacing: gap) {
                        HStack(alignment: .top, spacing: 0) {
                            if showsGroups {
                                HStack(spacing: 0) {
                                    GroupSidebarView(selection: $groupSelection, showsActions: true)
                                        .frame(width: sidebarWidth, height: topHeight, alignment: .top)
                                    SidebarDivider(
                                        onDrag: { delta in
                                            if sidebarDragStart == nil {
                                                sidebarDragStart = sidebarWidth
                                            }
                                            let baseWidth = sidebarDragStart ?? sidebarWidth
                                            let minWidth = proxy.size.width * 0.2
                                            let maxWidth = proxy.size.width * 0.9
                                            sidebarWidth = min(max(baseWidth + delta, minWidth), maxWidth)
                                        },
                                        onEnd: { sidebarDragStart = nil }
                                    )
                                    .padding(.vertical, 6)
                                }
                                .transition(.move(edge: .leading).combined(with: .opacity))
                            }
                            PromptListView(
                                prompts: filteredPrompts,
                                groupSelection: $groupSelection,
                                selectedTags: $selectedTags,
                                selectedStars: $selectedStars,
                                searchText: $searchText,
                                searchMode: $searchMode,
                                tagClickHistory: tagClickHistory,
                                showsFilterBar: false,
                                onEdit: { prompt in
                                    openWindow(id: WindowID.editor, value: prompt.id)
                                },
                                onCopy: { prompt in
                                    store.copyPromptToClipboard(id: prompt.id)
                                }
                            )
                            .frame(height: topHeight, alignment: .top)
                            .frame(maxWidth: .infinity, alignment: .top)
                        }
                        .animation(.easeInOut(duration: 0.2), value: showsGroups)
                        .onChange(of: proxy.size.width) { _, newWidth in
                            let minWidth = newWidth * 0.2
                            let maxWidth = newWidth * 0.9
                            if sidebarWidth < minWidth {
                                sidebarWidth = minWidth
                            } else if sidebarWidth > maxWidth {
                                sidebarWidth = maxWidth
                            }
                        }

                        if everywhereEnabled {
                            HorizontalDivider(
                                onDrag: { delta in
                                    if everywhereDragStart == nil {
                                        everywhereDragStart = clampedEverywhere
                                    }
                                    let baseHeight = everywhereDragStart ?? clampedEverywhere
                                    let nextHeight = baseHeight - delta
                                    everywhereHeight = min(max(nextHeight, minEverywhereHeight), maxEverywhereHeight)
                                },
                                onEnd: { everywhereDragStart = nil }
                            )
                            .frame(height: dividerHeight)

                            EverywhereSectionView()
                                .frame(height: clampedEverywhere)
                        }
                    }
                    .onChange(of: proxy.size.height) { _, newHeight in
                        guard everywhereEnabled else { return }
                        let maxHeight = max(minEverywhereHeight, newHeight * 0.6)
                        if everywhereHeight > maxHeight {
                            everywhereHeight = maxHeight
                        } else if everywhereHeight < minEverywhereHeight {
                            everywhereHeight = minEverywhereHeight
                        }
                    }
                }
            }
            .padding(EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16))
        }
        .ignoresSafeArea(.container, edges: .top)
        .overlay(WindowDockingAccessor(dockSide: dockSide).frame(width: 0, height: 0))
        .overlay(WindowBehaviorAccessor(followSpaces: followSpaces).frame(width: 0, height: 0))
        .frame(
            minWidth: WindowSizing.prompt.width,
            idealWidth: WindowSizing.prompt.width,
            maxWidth: .infinity,
            minHeight: WindowSizing.prompt.height,
            idealHeight: WindowSizing.prompt.height,
            maxHeight: .infinity
        )
        .tint(accentColor)
        .accentColor(accentColor)
        .foregroundStyle(Theme.textPrimary(scheme))
        .preferredColorScheme(appearanceMode.colorScheme)
        .sheet(isPresented: $showsTagManager) {
            TagManagerView()
                .environmentObject(store)
        }
    }

    private var accentColor: Color {
        Theme.accentColor(
            scheme: scheme,
            appearance: appearanceMode,
            darkGlow: darkGlowColor,
            lightGlow: lightGlowColor
        )
    }

    private var filterPanel: some View {
        GroupFilterBar(
            groupSelection: $groupSelection,
            selectedTags: $selectedTags,
            selectedStars: $selectedStars,
            searchText: $searchText,
            searchMode: $searchMode,
            tagClickHistory: tagClickHistory
        )
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.panel(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Text("Prompter")
                    .prompterFont(20)
                    .fontWeight(.semibold)
                Spacer()
                HStack(spacing: 8) {
                    Button {
                        let newID = UUID()
                        store.prepareNewPrompt(id: newID, groupPath: store.groupPath(from: groupSelection))
                        openWindow(id: WindowID.editor, value: newID)
                    } label: {
                        Label("New Prompt", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button {
                        windowRegistry.hidePromptWindow()
                    } label: {
                        Label("Hide", systemImage: "eye.slash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }

            HStack(alignment: .center, spacing: 12) {
                Text("Find, filter, and paste the right prompt fast.")
                    .prompterFont(12)
                    .foregroundStyle(Theme.textSecondary(scheme))
                Spacer()
                HStack(spacing: 8) {
                    CloudSyncStatusBadge(state: store.syncState, errorMessage: store.syncErrorMessage)
                    HStack(spacing: 6) {
                        HeaderActionButton(
                            title: "Groups",
                            systemImage: "sidebar.leading",
                            isActive: showsGroups
                        ) {
                            showsGroups.toggle()
                        }
                        HeaderActionButton(
                            title: "Tags",
                            systemImage: "tag",
                            isActive: showsTagManager
                        ) {
                            showsTagManager = true
                        }
                    }
                    .padding(4)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Theme.card(scheme))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                            )
                    )
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.panel(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
    }
}

struct HeaderActionButton: View {
    let title: String
    let systemImage: String
    var isActive = false
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .prompterFont(12)
                .foregroundStyle(isActive ? Theme.accent : Theme.textPrimary(scheme))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isActive ? Theme.accent.opacity(scheme == .dark ? 0.2 : 0.15) : Theme.card(scheme))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(isActive ? Theme.accent.opacity(0.6) : Theme.cardBorder(scheme), lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
    }
}

struct GroupSidebarView: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    @Binding var selection: GroupSelection
    var showsActions: Bool = false
    @State private var newGroupName = ""
    @State private var expandedGroupIDs: Set<UUID> = []
    @State private var editingGroupID: UUID?
    @State private var deleteAlert: GroupDeleteAlert?
    @State private var duplicateGroupName: String?
    @State private var draggedGroupID: UUID?

    private var childTargetID: UUID? {
        guard case .path(let path) = selection else { return nil }
        return path.leafID
    }

    private var childButtonLabel: String {
        guard case .path = selection else { return "Add Child" }
        return "Add Child Group"
    }

    private var selectedPath: GroupPath? {
        if case .path(let path) = selection { return path }
        return nil
    }

    private var selectedGroupID: UUID? {
        selectedPath?.leafID
    }

    private var groupPromptCounts: [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for prompt in store.prompts {
            guard let path = prompt.groupPath else { continue }
            for id in path.ids {
                counts[id, default: 0] += 1
            }
        }
        return counts
    }

    private var allPromptCount: Int {
        store.prompts.count
    }

    private var ungroupedPromptCount: Int {
        store.prompts.filter { $0.groupPath == nil }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Groups")
                .prompterFont(14)
                .foregroundStyle(Theme.textSecondary(scheme))
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    GroupRowView(
                        label: "All Prompts",
                        depth: 0,
                        count: allPromptCount,
                        isSelected: selection == .all,
                        promptDropEnabled: false,
                        groupDropEnabled: false,
                        showsDisclosure: false,
                        isExpanded: false,
                        onToggle: nil,
                        onSelect: {
                            editingGroupID = nil
                            selection = .all
                        },
                        onPromptDrop: { _ in },
                        onGroupDrop: { _, _ in },
                        editingGroupID: $editingGroupID,
                        groupID: nil,
                        onDeleteRequest: nil,
                        draggedGroupID: $draggedGroupID
                    )
                    GroupRowView(
                        label: "Ungrouped",
                        depth: 0,
                        count: ungroupedPromptCount,
                        isSelected: selection == .ungrouped,
                        promptDropEnabled: true,
                        groupDropEnabled: false,
                        showsDisclosure: false,
                        isExpanded: false,
                        onToggle: nil,
                        onSelect: {
                            editingGroupID = nil
                            selection = .ungrouped
                        },
                        onPromptDrop: { promptID in
                            store.assignPrompt(id: promptID, to: nil)
                        },
                        onGroupDrop: { _, _ in },
                        editingGroupID: $editingGroupID,
                        groupID: nil,
                        onDeleteRequest: nil,
                        draggedGroupID: $draggedGroupID
                    )
                    ForEach(store.groups) { root in
                        let rootPath = GroupPath(ids: [root.id])
                        GroupTreeView(
                            selection: $selection,
                            expandedGroupIDs: $expandedGroupIDs,
                            editingGroupID: $editingGroupID,
                            draggedGroupID: $draggedGroupID,
                            groupCounts: groupPromptCounts,
                            node: root,
                            path: rootPath,
                            depth: 0,
                            onGroupDrop: handleGroupDrop,
                            onDeleteRequest: { deleteAlert = $0 }
                        )
                    }
                }
            }

            if showsActions {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "plus")
                            .foregroundStyle(Theme.textSecondary(scheme))
                        TextField("New group name", text: $newGroupName)
                            .textFieldStyle(.plain)
                            .prompterFont(13)
                            .onSubmit(addGroupFromInput)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Theme.card(scheme))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                            )
                    )
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.panel(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
        .onAppear {
            if expandedGroupIDs.isEmpty {
                expandedGroupIDs = Set(store.groups.map(\.id))
                expandSelection()
            }
        }
        .onChange(of: selection) { _, _ in
            expandSelection()
        }
        .alert(item: $deleteAlert) { alert in
            switch alert {
            case .blocked:
                return Alert(
                    title: Text("Cannot Delete Group"),
                    message: Text("This group has child groups. Move or delete them first."),
                    dismissButton: .default(Text("OK"))
                )
            case .confirm(let path):
                let message: Text
                if let parentPath = path.parentPath {
                    message = Text("Prompts in this group will move to \(store.label(for: parentPath)).")
                } else {
                    message = Text("Prompts in this group will move to Ungrouped.")
                }
                return Alert(
                    title: Text("Delete Group"),
                    message: message,
                    primaryButton: .destructive(Text("Delete")) {
                        if let newPath = store.deleteGroup(id: path.leafID) {
                            selection = .path(newPath)
                        } else {
                            selection = .all
                        }
                    },
                    secondaryButton: .cancel()
                )
            }
        }
        .alert("Duplicate Group", isPresented: Binding(get: { duplicateGroupName != nil }, set: { if !$0 { duplicateGroupName = nil } })) {
            Button("OK") {
                duplicateGroupName = nil
            }
        } message: {
            Text("Group named \"\(duplicateGroupName ?? "")\" already exists.")
        }
    }

    private func expandSelection() {
        guard case .path(let path) = selection else { return }
        for id in path.ids {
            expandedGroupIDs.insert(id)
        }
    }

    private func handleGroupDrop(groupID: UUID, targetPath: GroupPath, position: GroupDropPosition) {
        switch position {
        case .inside:
            if let newPath = store.moveGroup(id: groupID, toParent: targetPath) {
                selection = .path(newPath)
            }
        case .before:
            if let newPath = store.moveGroup(id: groupID, relativeTo: targetPath.leafID, position: .before) {
                selection = .path(newPath)
            }
        case .after:
            if let newPath = store.moveGroup(id: groupID, relativeTo: targetPath.leafID, position: .after) {
                selection = .path(newPath)
            }
        }
    }

    private func addGroupFromInput() {
        if childTargetID != nil {
            addChildGroup()
        } else {
            addRootGroup()
        }
    }

    private func addRootGroup() {
        let trimmed = store.normalizeGroupName(newGroupName)
        guard !trimmed.isEmpty else { return }
        if store.groupExists(name: trimmed, under: nil) {
            duplicateGroupName = trimmed
            return
        }
        store.addRootGroup(name: trimmed)
        newGroupName = ""
    }

    private func addChildGroup() {
        guard let parentID = childTargetID else { return }
        let trimmed = store.normalizeGroupName(newGroupName)
        guard !trimmed.isEmpty else { return }
        if store.groupExists(name: trimmed, under: parentID) {
            duplicateGroupName = trimmed
            return
        }
        store.addChildGroup(parentID: parentID, name: trimmed)
        newGroupName = ""
    }

}

enum GroupDeleteAlert: Identifiable {
    case confirm(GroupPath)
    case blocked

    var id: String {
        switch self {
        case .confirm(let path):
            return "confirm-\(path.leafID.uuidString)"
        case .blocked:
            return "blocked"
        }
    }
}

struct GroupTreeView: View {
    @EnvironmentObject private var store: PromptStore
    @Binding var selection: GroupSelection
    @Binding var expandedGroupIDs: Set<UUID>
    @Binding var editingGroupID: UUID?
    @Binding var draggedGroupID: UUID?
    let groupCounts: [UUID: Int]
    let node: GroupNode
    let path: GroupPath
    let depth: Int
    let onGroupDrop: (UUID, GroupPath, GroupDropPosition) -> Void
    let onDeleteRequest: ((GroupDeleteAlert) -> Void)?

    var body: some View {
        GroupRowView(
            label: node.name,
            depth: depth,
            count: groupCounts[node.id] ?? 0,
            isSelected: selection == .path(path),
            promptDropEnabled: true,
            groupDropEnabled: true,
            showsDisclosure: !node.children.isEmpty,
            isExpanded: expandedGroupIDs.contains(node.id),
            onToggle: node.children.isEmpty ? nil : { toggleExpanded(node.id) },
            onSelect: {
                if editingGroupID != node.id {
                    editingGroupID = nil
                }
                selection = .path(path)
            },
            onPromptDrop: { promptID in
                store.assignPrompt(id: promptID, to: path)
            },
            onGroupDrop: { groupID, position in
                onGroupDrop(groupID, path, position)
            },
            editingGroupID: $editingGroupID,
            groupID: node.id,
            onDeleteRequest: {
                if store.groupHasChildren(id: node.id) {
                    onDeleteRequest?(.blocked)
                } else {
                    onDeleteRequest?(.confirm(path))
                }
            },
            draggedGroupID: $draggedGroupID
        )

        if expandedGroupIDs.contains(node.id) {
            ForEach(node.children) { child in
                let childPath = GroupPath(ids: path.ids + [child.id])
                GroupTreeView(
                    selection: $selection,
                    expandedGroupIDs: $expandedGroupIDs,
                    editingGroupID: $editingGroupID,
                    draggedGroupID: $draggedGroupID,
                    groupCounts: groupCounts,
                    node: child,
                    path: childPath,
                    depth: depth + 1,
                    onGroupDrop: onGroupDrop,
                    onDeleteRequest: onDeleteRequest
                )
            }
        }
    }

    private func toggleExpanded(_ id: UUID) {
        if expandedGroupIDs.contains(id) {
            expandedGroupIDs.remove(id)
        } else {
            expandedGroupIDs.insert(id)
        }
    }
}

struct GroupRowView: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    let label: String
    let depth: Int
    let count: Int?
    let isSelected: Bool
    let promptDropEnabled: Bool
    let groupDropEnabled: Bool
    let showsDisclosure: Bool
    let isExpanded: Bool
    let onToggle: (() -> Void)?
    let onSelect: () -> Void
    let onPromptDrop: (UUID) -> Void
    let onGroupDrop: (UUID, GroupDropPosition) -> Void
    @Binding var editingGroupID: UUID?
    let groupID: UUID?
    let onDeleteRequest: (() -> Void)?
    @Binding var draggedGroupID: UUID?
    @State private var isEditing = false
    @State private var draft: String
    @State private var committedName: String
    @State private var suppressCommit = false
    @State private var duplicateName: String?
    @State private var isTargeted = false
    @State private var isForbiddenTargeted = false
    @State private var dropPosition: GroupDropPosition?
    @State private var rowHeight: CGFloat = 0
    @FocusState private var isEditingFocused: Bool

    init(
        label: String,
        depth: Int,
        count: Int?,
        isSelected: Bool,
        promptDropEnabled: Bool,
        groupDropEnabled: Bool,
        showsDisclosure: Bool,
        isExpanded: Bool,
        onToggle: (() -> Void)?,
        onSelect: @escaping () -> Void,
        onPromptDrop: @escaping (UUID) -> Void,
        onGroupDrop: @escaping (UUID, GroupDropPosition) -> Void,
        editingGroupID: Binding<UUID?>,
        groupID: UUID?,
        onDeleteRequest: (() -> Void)?,
        draggedGroupID: Binding<UUID?>
    ) {
        self.label = label
        self.depth = depth
        self.count = count
        self.isSelected = isSelected
        self.promptDropEnabled = promptDropEnabled
        self.groupDropEnabled = groupDropEnabled
        self.showsDisclosure = showsDisclosure
        self.isExpanded = isExpanded
        self.onToggle = onToggle
        self.onSelect = onSelect
        self.onPromptDrop = onPromptDrop
        self.onGroupDrop = onGroupDrop
        _editingGroupID = editingGroupID
        self.groupID = groupID
        self.onDeleteRequest = onDeleteRequest
        _draggedGroupID = draggedGroupID
        _draft = State(initialValue: label)
        _committedName = State(initialValue: label.lowercased())
    }

    private var canRename: Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.lowercased() != committedName
    }

    private var showPromptDropHighlight: Bool {
        isTargeted && promptDropEnabled && draggedGroupID == nil
    }

    var body: some View {
        groupRowContent
    }

    private var backgroundColor: Color {
        if isTargeted {
            let isPromptDrop = promptDropEnabled && draggedGroupID == nil
            return Theme.accent.opacity(isPromptDrop ? 0.28 : 0.2)
        }
        if isSelected {
            return Theme.accent.opacity(0.15)
        }
        return Color.clear
    }

    private var groupRowContent: some View {
        let content = HStack(spacing: 8) {
            GroupDisclosureIndicator(
                isVisible: showsDisclosure,
                isExpanded: isExpanded,
                action: onToggle
            )
            Circle()
                .fill(isSelected ? Theme.accent : Theme.cardBorder(scheme))
                .frame(width: 6, height: 6)
            if isEditing {
                TextField("Group", text: $draft, onEditingChanged: { _ in }, onCommit: commitRename)
                    .textFieldStyle(.plain)
                    .prompterFont(13)
                    .focused($isEditingFocused)
            } else {
                Text(label)
                    .prompterFont(13)
            }
            Spacer()
            if let count {
                Text("(\(count))")
                    .prompterFont(11)
                    .foregroundStyle(Theme.textSecondary(scheme))
            }
            if isEditing, canRename {
                Button {
                    applyRename()
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                .help("Update")
            }
            if isEditing {
                Button {
                    cancelEditing()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary(scheme))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(backgroundColor)
        )
        .overlay {
            if showPromptDropHighlight {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Theme.accent.opacity(0.8), lineWidth: 2)
            }
        }
        .overlay(alignment: .trailing) {
            if isForbiddenTargeted {
                HStack(spacing: 4) {
                    Image(systemName: "nosign")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Drop禁止")
                        .prompterFont(10)
                }
                .foregroundStyle(Color.red)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.red.opacity(scheme == .dark ? 0.18 : 0.12))
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(Color.red.opacity(0.7), lineWidth: 1)
                        )
                )
                .padding(.trailing, 6)
            }
        }
        .overlay(alignment: .leading) {
            if showPromptDropHighlight {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Theme.accent.opacity(0.9))
                    .frame(width: 3)
                    .padding(.leading, 4)
            }
        }
        .padding(.leading, CGFloat(depth) * 14)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            beginEditing()
        }
        .onTapGesture(perform: onSelect)
        .overlay(alignment: .top) {
            if dropPosition == .before {
                Rectangle()
                    .fill(Theme.accent)
                    .frame(height: 2)
                    .cornerRadius(1)
                    .padding(.horizontal, 6)
                    .padding(.top, -1)
            }
        }
        .overlay(alignment: .bottom) {
            if dropPosition == .after {
                Rectangle()
                    .fill(Theme.accent)
                    .frame(height: 2)
                    .cornerRadius(1)
                    .padding(.horizontal, 6)
                    .padding(.bottom, -1)
            }
        }
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { rowHeight = proxy.size.height }
                    .onChange(of: proxy.size.height) { _, newValue in
                        rowHeight = newValue
                    }
            }
        )
        .onDrop(
            of: [UTType.promptID, UTType.text, UTType.plainText, UTType.utf8PlainText],
            delegate: GroupRowDropDelegate(
                promptDropEnabled: promptDropEnabled,
                groupDropEnabled: groupDropEnabled,
                rowHeight: rowHeight,
                isTargeted: $isTargeted,
                isForbiddenTargeted: $isForbiddenTargeted,
                dropPosition: $dropPosition,
                draggedGroupID: $draggedGroupID,
                onPromptDrop: onPromptDrop,
                onGroupDrop: onGroupDrop
            )
        )
        .onChange(of: label) { _, newValue in
            if !isEditing {
                draft = newValue
                committedName = newValue.lowercased()
            }
        }
        .alert("Duplicate Group", isPresented: Binding(get: { duplicateName != nil }, set: { if !$0 { duplicateName = nil } })) {
            Button("OK") { duplicateName = nil }
        } message: {
            Text("Group named \"\(duplicateName ?? "")\" already exists.")
        }
        .onChange(of: draggedGroupID) { _, newValue in
            if newValue == nil {
                dropPosition = nil
                isForbiddenTargeted = false
            }
        }
        .onChange(of: editingGroupID) { _, newValue in
            if isEditing, newValue != groupID {
                cancelEditing()
            }
        }

        let allowMenuAndDrag = editingGroupID == nil
        let contentWithMenu: AnyView
        if allowMenuAndDrag, groupID != nil {
            contentWithMenu = AnyView(content.contextMenu {
                Button("Rename") {
                    beginEditing()
                }
                Button(role: .destructive) {
                    onDeleteRequest?()
                } label: {
                    Label("Delete Group", systemImage: "trash")
                }
            })
        } else {
            contentWithMenu = AnyView(content)
        }

        if allowMenuAndDrag, let groupID {
            return AnyView(contentWithMenu.onDrag {
                draggedGroupID = groupID
                return NSItemProvider(object: groupID.uuidString as NSString)
            })
        }
        return contentWithMenu
    }

    private func beginEditing() {
        guard groupID != nil else { return }
        isEditing = true
        editingGroupID = groupID
        suppressCommit = false
        draft = label
        committedName = label.lowercased()
        DispatchQueue.main.async {
            isEditingFocused = true
        }
    }

    private func commitRename() {
        guard !suppressCommit else {
            suppressCommit = false
            return
        }
        applyRename()
    }

    private func applyRename() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let groupID else { return }
        if trimmed.lowercased() == committedName {
            isEditing = false
            editingGroupID = nil
            return
        }
        if store.renameGroup(id: groupID, to: trimmed) {
            committedName = trimmed.lowercased()
            draft = trimmed
            isEditing = false
            editingGroupID = nil
        } else {
            duplicateName = trimmed
        }
    }

    private func cancelEditing() {
        suppressCommit = true
        draft = label
        committedName = label.lowercased()
        isEditing = false
        editingGroupID = nil
        NSApp.keyWindow?.makeFirstResponder(nil)
    }
}

enum GroupDropPosition {
    case before
    case inside
    case after
}

struct GroupRowDropDelegate: DropDelegate {
    let promptDropEnabled: Bool
    let groupDropEnabled: Bool
    let rowHeight: CGFloat
    @Binding var isTargeted: Bool
    @Binding var isForbiddenTargeted: Bool
    @Binding var dropPosition: GroupDropPosition?
    @Binding var draggedGroupID: UUID?
    let onPromptDrop: (UUID) -> Void
    let onGroupDrop: (UUID, GroupDropPosition) -> Void

    func dropEntered(info: DropInfo) {
        let isGroupDrag = draggedGroupID != nil
        let allowsDrop = isGroupDrag ? groupDropEnabled : promptDropEnabled
        if !allowsDrop {
            isForbiddenTargeted = true
            isTargeted = false
            dropPosition = nil
            return
        }
        isForbiddenTargeted = false
        isTargeted = true
        updateDropPosition(info)
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
        isForbiddenTargeted = false
        dropPosition = nil
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let isGroupDrag = draggedGroupID != nil
        let allowsDrop = isGroupDrag ? groupDropEnabled : promptDropEnabled
        guard allowsDrop else {
            isForbiddenTargeted = true
            dropPosition = nil
            return DropProposal(operation: .cancel)
        }
        isForbiddenTargeted = false
        updateDropPosition(info)
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        isForbiddenTargeted = false
        dropPosition = nil
        let providers = info.itemProviders(for: [UTType.groupID, UTType.promptID, UTType.text, UTType.plainText, UTType.utf8PlainText])

        if groupDropEnabled, let draggedID = draggedGroupID {
            let position = dropPosition(info: info)
            onGroupDrop(draggedID, position)
            draggedGroupID = nil
            return true
        }

        if promptDropEnabled {
            if let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) {
                provider.loadObject(ofClass: NSString.self) { object, _ in
                    guard let cString = (object as? NSString)?.utf8String else { return }
                    let string = String(cString: cString)
                    guard let id = UUID(uuidString: string) else { return }
                    DispatchQueue.main.async {
                        onPromptDrop(id)
                    }
                }
                return true
            }
            if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.promptID.identifier) }) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.promptID.identifier) { data, _ in
                    guard let data, let string = String(data: data, encoding: .utf8), let id = UUID(uuidString: string) else { return }
                    DispatchQueue.main.async {
                        onPromptDrop(id)
                    }
                }
                return true
            }
        }

        return false
    }

    private func updateDropPosition(_ info: DropInfo) {
        guard groupDropEnabled, draggedGroupID != nil else {
            dropPosition = nil
            return
        }
        dropPosition = dropPosition(info: info)
    }

    private func dropPosition(info: DropInfo) -> GroupDropPosition {
        guard rowHeight > 0 else { return .inside }
        let y = info.location.y
        if y < rowHeight * 0.25 {
            return .before
        }
        if y > rowHeight * 0.75 {
            return .after
        }
        return .inside
    }
}

struct GroupDisclosureIndicator: View {
    @Environment(\.colorScheme) private var scheme
    let isVisible: Bool
    let isExpanded: Bool
    let action: (() -> Void)?

    var body: some View {
        Button {
            action?()
        } label: {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.textSecondary(scheme))
                .frame(width: 12, height: 12)
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .opacity(isVisible ? 1 : 0)
        .accessibilityHidden(!isVisible)
    }
}

struct PromptListView: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    let prompts: [Prompt]
    @Binding var groupSelection: GroupSelection
    @Binding var selectedTags: Set<UUID>
    @Binding var selectedStars: Set<StarColor>
    @Binding var searchText: String
    @Binding var searchMode: SearchMode
    let tagClickHistory: TagClickHistory
    var showsFilterBar: Bool = true
    let onEdit: (Prompt) -> Void
    let onCopy: (Prompt) -> Void
    @State private var hoveredPrompt: Prompt?
    @State private var cursorLocation: CGPoint = .zero
    @State private var activeSwipePromptID: UUID?
    @State private var toastMessage: String?
    @State private var toastTask: DispatchWorkItem?

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 12) {
                if showsFilterBar {
                    GroupFilterBar(
                        groupSelection: $groupSelection,
                        selectedTags: $selectedTags,
                        selectedStars: $selectedStars,
                        searchText: $searchText,
                        searchMode: $searchMode,
                        tagClickHistory: tagClickHistory
                    )
                }
                if prompts.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(Array(prompts.enumerated()), id: \.element.id) { index, prompt in
                                PromptRowView(
                                    prompt: prompt,
                                    groupLabel: prompt.groupPath.map { store.label(for: $0) },
                                    onEdit: { onEdit(prompt) },
                                    onCopy: { onCopy(prompt) },
                                    onDelete: {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            store.deletePrompt(id: prompt.id)
                                        }
                                        showToast("削除しました")
                                    },
                                    activeSwipePromptID: $activeSwipePromptID
                                )
                                .onHover { isHovering in
                                    if isHovering {
                                        hoveredPrompt = prompt
                                    } else if hoveredPrompt?.id == prompt.id {
                                        hoveredPrompt = nil
                                    }
                                }
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                                .animation(.easeOut(duration: 0.25).delay(Double(index) * 0.02), value: prompts)
                            }
                        }
                        .padding(.bottom, 8)
                        .id(prompts.map(\.id))
                    }
                }
            }

            hoverPreviewLayer
            toastLayer
        }
        .overlay(
            MouseLocationTracker(location: $cursorLocation)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        )
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.panel(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No prompts")
                .prompterFont(16)
                .fontWeight(.semibold)
            Text("Adjust filters or create a new prompt.")
                .prompterFont(13)
                .foregroundStyle(Theme.textSecondary(scheme))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.panel(scheme).opacity(scheme == .dark ? 0.55 : 0.7))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            Theme.cardBorder(scheme).opacity(0.6),
                            style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                        )
                )
        )
    }

    private var hoverPreviewLayer: some View {
        GeometryReader { proxy in
            if let prompt = hoveredPrompt {
                let trimmedText = prompt.body.trimmingCharacters(in: .whitespacesAndNewlines)
                let isLong = trimmedText.count > 500
                let previewWidth = min(max(proxy.size.width * 0.55, 320), proxy.size.width - 16)
                let heightScale: CGFloat = isLong ? 0.82 : 0.7
                let minHeight: CGFloat = isLong ? 320 : 240
                let previewHeight = min(max(proxy.size.height * heightScale, minHeight), proxy.size.height - 16)
                let prefersLeft = cursorLocation.x > proxy.size.width * 0.6
                let prefersAbove = cursorLocation.y > proxy.size.height * 0.6
                let xOffset = prefersLeft ? -(previewWidth + 14) : 14
                let yOffset = prefersAbove ? -(previewHeight + 18) : 18
                let proposedX = cursorLocation.x + xOffset
                let proposedY = cursorLocation.y + yOffset
                let clampedX = min(max(proposedX, 8), proxy.size.width - previewWidth - 8)
                let clampedY = min(max(proposedY, 8), proxy.size.height - previewHeight - 8)

                PromptHoverPreview(
                    prompt: prompt,
                    maxPreviewTextLength: isLong ? 900 : 220,
                    maxTextLines: isLong ? 12 : 6
                )
                    .frame(width: previewWidth, height: previewHeight, alignment: .topLeading)
                    .position(x: clampedX + previewWidth / 2, y: clampedY + previewHeight / 2)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.12), value: hoveredPrompt?.id)
    }

    private var toastLayer: some View {
        Group {
            if let message = toastMessage {
                ActionBadge(text: message)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.2), value: toastMessage)
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        let task = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.2)) {
                toastMessage = nil
            }
        }
        toastTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: task)
    }
}

struct PromptHoverPreview: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    let prompt: Prompt
    let maxPreviewTextLength: Int
    let maxTextLines: Int

    var body: some View {
        let previewText = previewText(from: prompt.body)
        let attachmentNames = store.attachmentBadgeNames(id: prompt.id, limit: 3)
        let showsEmpty = previewText.isEmpty && attachmentNames.isEmpty
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let starColor = prompt.starColor {
                    StarGlyph(color: starColor)
                }
                Text(prompt.title)
                    .prompterFont(13)
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.textPrimary(scheme))
                    .lineLimit(1)
            }
            if prompt.isProtected {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary(scheme))
                    Text("Protected Prompt")
                        .prompterFont(12)
                        .foregroundStyle(Theme.textSecondary(scheme))
                }
            } else if showsEmpty {
                Text("No content.")
                    .prompterFont(12)
                    .foregroundStyle(Theme.textSecondary(scheme))
            } else {
                if !previewText.isEmpty {
                    Text(previewText)
                        .prompterFont(12)
                        .foregroundStyle(Theme.textSecondary(scheme))
                        .lineLimit(maxTextLines)
                }
                if !previewText.isEmpty && !attachmentNames.isEmpty {
                    Rectangle()
                        .fill(Theme.cardBorder(scheme).opacity(0.6))
                        .frame(height: 1)
                        .padding(.vertical, 2)
                }
                if !attachmentNames.isEmpty {
                    Text(attachmentNames.joined(separator: " · "))
                        .prompterFont(11)
                        .foregroundStyle(Theme.textSecondary(scheme))
                        .lineLimit(1)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.card(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Color.black.opacity(scheme == .dark ? 0.35 : 0.18), radius: 16, x: 0, y: 8)
    }

    private func previewText(from text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.count > maxPreviewTextLength {
            let prefix = trimmed.prefix(maxPreviewTextLength)
            return "\(prefix)…"
        }
        return trimmed
    }
}

struct EverywhereSectionView: View {
    @EnvironmentObject private var store: EverywhereStore
    @Environment(\.colorScheme) private var scheme
    @State private var isDropTargeted = false
    @State private var popoverFolderID: UUID?
    @State private var deleteTarget: EverywhereFolder?
    @State private var showsFavorites = false

    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 5)

    private var orderedFolders: [EverywhereFolder] {
        store.folders.sorted { $0.order < $1.order }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Everywhere")
                    .prompterFont(14)
                    .fontWeight(.semibold)
                Button {
                    showsFavorites.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "heart.fill")
                            .foregroundStyle(Color.red)
                        Text("Favorite")
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                    .prompterFont(11)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Theme.card(scheme))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showsFavorites, arrowEdge: .bottom) {
                    FavoriteFilesPopoverView()
                }
                Spacer()
                if isDropTargeted {
                    Text("Drop folders to add")
                        .prompterFont(11)
                        .foregroundStyle(Theme.textSecondary(scheme))
                }
                Button {
                    openFolderPicker()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Theme.card(scheme))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                                )
                        )
                }
                .buttonStyle(.plain)
                .help("Add Folder")
            }

            ScrollView {
                if orderedFolders.isEmpty {
                    Text("No folders yet.")
                        .prompterFont(11)
                        .foregroundStyle(Theme.textSecondary(scheme))
                        .padding(.vertical, 12)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(orderedFolders) { folder in
                            EverywhereFolderTile(
                                folder: folder,
                                isSelected: popoverFolderID == folder.id,
                                onSelect: { popoverFolderID = folder.id },
                                onDelete: { deleteTarget = folder }
                            )
                            .popover(
                                isPresented: Binding(
                                    get: { popoverFolderID == folder.id },
                                    set: { isPresented in
                                        if !isPresented {
                                            popoverFolderID = nil
                                        }
                                    }
                                ),
                                arrowEdge: .bottom
                            ) {
                                FolderPopoverView(rootFolder: folder)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.card(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Theme.cardBorder(scheme).opacity(isDropTargeted ? 0.9 : 0.6),
                                    style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    )
            )
            .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.panel(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
        .confirmationDialog(
            "Remove folder?",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { isPresented in
                    if !isPresented {
                        deleteTarget = nil
                    }
                }
            ),
            presenting: deleteTarget
        ) { target in
            Button("Remove \"\(target.name)\"", role: .destructive) {
                if popoverFolderID == target.id {
                    popoverFolderID = nil
                }
                store.removeFolder(id: target.id)
                deleteTarget = nil
            }
            Button("Cancel", role: .cancel) {
                deleteTarget = nil
            }
        } message: { target in
            Text("This will remove the folder from Everywhere.")
        }
    }

    private func openFolderPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.begin { response in
            if response == .OK {
                store.addFolders(urls: panel.urls)
            }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()

        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                } else if let url = item as? URL {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            store.addFolders(urls: urls)
        }
        return true
    }
}

struct EverywhereFolderTile: View {
    @Environment(\.colorScheme) private var scheme
    let folder: EverywhereFolder
    let isSelected: Bool
    let onSelect: () -> Void
    let onDelete: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.card(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(
                            isSelected ? Theme.accent.opacity(scheme == .dark ? 0.35 : 0.25) : Theme.cardBorder(scheme),
                            lineWidth: 1
                        )
                )

            HStack(spacing: 8) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary(scheme))
                Text(folder.name)
                    .prompterFont(10)
                    .foregroundStyle(Theme.textPrimary(scheme))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)

            HStack(spacing: 6) {
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary(scheme))
                }
                .buttonStyle(.plain)
            }
            .padding(6)
        }
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture {
            onSelect()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct FolderPopoverView: View {
    @EnvironmentObject private var store: EverywhereStore
    @Environment(\.colorScheme) private var scheme
    let rootFolder: EverywhereFolder
    @State private var rootURL: URL?

    var body: some View {
        FolderPopoverPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(Theme.textSecondary(scheme))
                    Text(rootFolder.name)
                        .prompterFont(11)
                        .foregroundStyle(Theme.textPrimary(scheme))
                    Spacer()
                }

                if let rootURL {
                    FolderHoverListView(
                        rootFolder: rootFolder,
                        folderURL: rootURL,
                        popoverHover: .constant(false)
                    )
                } else {
                    Text("No items")
                        .prompterFont(11)
                        .foregroundStyle(Theme.textSecondary(scheme))
                        .frame(maxWidth: .infinity, minHeight: 180)
                }
            }
        }
        .onAppear {
            rootURL = store.resolvedURL(for: rootFolder)
        }
    }
}

struct FolderPopoverPanel<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Theme.card(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                    )
            )
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.35 : 0.18), radius: 16, x: 0, y: 8)
    }
}

enum FavoriteSortMode: CaseIterable {
    case updatedDesc
    case updatedAsc
    case nameAsc
    case nameDesc
    case typeAsc
    case typeDesc

    var label: String {
        switch self {
        case .updatedDesc:
            return "Date ↓"
        case .updatedAsc:
            return "Date ↑"
        case .nameAsc:
            return "Name A→Z"
        case .nameDesc:
            return "Name Z→A"
        case .typeAsc:
            return "Type A→Z"
        case .typeDesc:
            return "Type Z→A"
        }
    }

    var next: FavoriteSortMode {
        let all = FavoriteSortMode.allCases
        guard let index = all.firstIndex(of: self) else { return .updatedDesc }
        let nextIndex = all.index(after: index)
        return all[nextIndex == all.endIndex ? all.startIndex : nextIndex]
    }
}

struct FavoriteFilesPopoverView: View {
    @EnvironmentObject private var store: EverywhereStore
    @Environment(\.colorScheme) private var scheme
    @State private var items: [EverywhereFileItem] = []
    @State private var sortMode: FavoriteSortMode = .updatedDesc

    var body: some View {
        FolderPopoverPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "heart.fill")
                        .foregroundStyle(Color.red)
                    Text("Favorite Files")
                        .prompterFont(12)
                        .foregroundStyle(Theme.textPrimary(scheme))
                    Spacer()
                    Button {
                        sortMode = sortMode.next
                        items = sortItems(items, mode: sortMode)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.system(size: 10, weight: .semibold))
                            Text(sortMode.label)
                                .prompterFont(10)
                        }
                        .foregroundStyle(Theme.textSecondary(scheme))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Theme.card(scheme))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }

                if items.isEmpty {
                    Text("No favorite files.")
                        .prompterFont(11)
                        .foregroundStyle(Theme.textSecondary(scheme))
                        .frame(maxWidth: .infinity, minHeight: 140)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(items) { item in
                                FavoriteFileRow(
                                    item: item,
                                    onOpen: { openItem(item) },
                                    onToggleFavorite: { store.toggleFileFavorite(path: item.url.path) }
                                )
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(minWidth: 220, idealWidth: 280, maxWidth: 360, minHeight: 160, maxHeight: 360)
                }
            }
        }
        .onAppear(perform: loadItems)
        .onChange(of: store.favoriteFilePaths) { _, _ in
            loadItems()
        }
    }

    private func loadItems() {
        let fileManager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .contentModificationDateKey, .typeIdentifierKey]
        let paths = Array(store.favoriteFilePaths)
        let mapped = paths.compactMap { path -> EverywhereFileItem? in
            guard fileManager.fileExists(atPath: path) else { return nil }
            let url = URL(fileURLWithPath: path)
            let values = try? url.resourceValues(forKeys: keys)
            let isDirectory = values?.isDirectory ?? false
            let modifiedAt = values?.contentModificationDate
            let typeIdentifier = values?.typeIdentifier
            let icon = NSWorkspace.shared.icon(forFile: path)
            icon.size = NSSize(width: 16, height: 16)
            return EverywhereFileItem(
                url: url,
                name: url.lastPathComponent,
                isDirectory: isDirectory,
                icon: icon,
                typeIdentifier: typeIdentifier,
                modifiedAt: modifiedAt
            )
        }
        items = sortItems(mapped, mode: sortMode)
    }

    private func openItem(_ item: EverywhereFileItem) {
        if let folder = store.folders.first(where: { folder in
            let folderURL = URL(fileURLWithPath: folder.path)
            return item.url.pathComponents.starts(with: folderURL.pathComponents)
        }) {
            store.withSecurityScope(for: folder) { _ in
                _ = NSWorkspace.shared.open(item.url)
            }
        } else {
            NSWorkspace.shared.open(item.url)
        }
    }

    private func sortItems(_ items: [EverywhereFileItem], mode: FavoriteSortMode) -> [EverywhereFileItem] {
        items.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            switch mode {
            case .updatedDesc:
                return (lhs.modifiedAt ?? .distantPast) > (rhs.modifiedAt ?? .distantPast)
            case .updatedAsc:
                return (lhs.modifiedAt ?? .distantPast) < (rhs.modifiedAt ?? .distantPast)
            case .nameAsc:
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .nameDesc:
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedDescending
            case .typeAsc:
                return fileTypeLabel(lhs).localizedCaseInsensitiveCompare(fileTypeLabel(rhs)) == .orderedAscending
            case .typeDesc:
                return fileTypeLabel(lhs).localizedCaseInsensitiveCompare(fileTypeLabel(rhs)) == .orderedDescending
            }
        }
    }

    private func fileTypeLabel(_ item: EverywhereFileItem) -> String {
        if item.isDirectory {
            return "folder"
        }
        let ext = item.url.pathExtension.lowercased()
        if !ext.isEmpty {
            return ext
        }
        return item.typeIdentifier ?? ""
    }
}

struct FavoriteFileRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: EverywhereFileItem
    let onOpen: () -> Void
    let onToggleFavorite: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleFavorite) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.red)
            }
            .buttonStyle(.plain)
            Button(action: onOpen) {
                Image(nsImage: item.icon)
                    .resizable()
                    .frame(width: 14, height: 14)
                Text(item.name)
                    .prompterFont(11)
                    .foregroundStyle(Theme.textSecondary(scheme))
                    .lineLimit(1)
                Spacer()
                if item.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary(scheme))
                }
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Theme.card(scheme))
        )
    }
}

struct FolderHoverListView: View {
    @EnvironmentObject private var store: EverywhereStore
    @Environment(\.colorScheme) private var scheme
    let rootFolder: EverywhereFolder
    let folderURL: URL
    @Binding var popoverHover: Bool
    @State private var items: [EverywhereFileItem] = []
    @State private var accessDenied = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if accessDenied {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Permission required")
                            .prompterFont(11)
                            .foregroundStyle(Theme.textSecondary(scheme))
                        Button("Grant Access") {
                            requestAccess()
                        }
                        .buttonStyle(.bordered)
                        Text("Choose the \(rootFolder.name) folder.")
                            .prompterFont(10)
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                    .padding(.vertical, 6)
                } else {
                    ForEach(items) { item in
                        FolderPopoverRow(
                            rootFolder: rootFolder,
                            item: item
                        )
                    }
                    if items.isEmpty {
                        Text("Empty")
                            .prompterFont(10)
                            .foregroundStyle(Theme.textSecondary(scheme))
                            .padding(.vertical, 6)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .frame(minWidth: 220, idealWidth: 260, maxWidth: 320, minHeight: 180, idealHeight: 300, maxHeight: 420)
        .onAppear(perform: loadItems)
        .onChange(of: store.favoriteFilePaths) { _, _ in
            items = sortItems(items)
        }
        .onHover { hovering in
            popoverHover = hovering
        }
    }

    private func loadItems() {
        accessDenied = false
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey, .contentModificationDateKey, .typeIdentifierKey]
        var mapped: [EverywhereFileItem] = []
        store.withSecurityScope(for: rootFolder) { _ in
            do {
                let urls = try fileManager.contentsOfDirectory(
                    at: folderURL,
                    includingPropertiesForKeys: keys,
                    options: [.skipsHiddenFiles]
                )
                mapped = urls.compactMap { entry in
                    let values = try? entry.resourceValues(forKeys: Set(keys))
                    let isDirectory = values?.isDirectory ?? false
                    let modifiedAt = values?.contentModificationDate
                    let typeIdentifier = values?.typeIdentifier
                    let icon = NSWorkspace.shared.icon(forFile: entry.path)
                    icon.size = NSSize(width: 16, height: 16)
                    return EverywhereFileItem(
                        url: entry,
                        name: entry.lastPathComponent,
                        isDirectory: isDirectory,
                        icon: icon,
                        typeIdentifier: typeIdentifier,
                        modifiedAt: modifiedAt
                    )
                }
            } catch {
                let nsError = error as NSError
                AppLogStore.shared.log("Everywhere: list failed \(folderURL.path) error=\(nsError.localizedDescription) code=\(nsError.code)")
                if nsError.domain == NSCocoaErrorDomain,
                   nsError.code == CocoaError.fileReadNoPermission.rawValue {
                    accessDenied = true
                }
                mapped = []
            }
        }
        items = sortItems(mapped)
    }

    private func sortItems(_ items: [EverywhereFileItem]) -> [EverywhereFileItem] {
        items.sorted { lhs, rhs in
            let lhsFav = store.isFileFavorite(path: lhs.url.path)
            let rhsFav = store.isFileFavorite(path: rhs.url.path)
            if lhsFav != rhsFav {
                return lhsFav && !rhsFav
            }
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private func requestAccess() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folderURL
        panel.prompt = "Grant Access"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            AppLogStore.shared.log("Everywhere: access granted for \(url.path)")
            store.updateFolderAccess(id: rootFolder.id, url: url)
            DispatchQueue.main.async {
                loadItems()
            }
        }
    }
}

struct FolderPopoverRow: View {
    @EnvironmentObject private var store: EverywhereStore
    let rootFolder: EverywhereFolder
    let item: EverywhereFileItem
    @State private var isHoveringRow = false
    @State private var isHoveringPopover = false
    @State private var showMenu = false

    private var isPopoverPresented: Bool {
        item.isDirectory && (isHoveringRow || isHoveringPopover)
    }

    var body: some View {
        EverywhereFileRow(
            item: item,
            isHighlighted: isHoveringRow || isHoveringPopover,
            isFavorite: store.isFileFavorite(path: item.url.path),
            onToggleFavorite: { store.toggleFileFavorite(path: item.url.path) },
            onOpen: { openIfFile() },
            onQuickLook: { quickLookItem() }
        )
        .background(
            RightClickCatcher {
                showMenu = true
            }
        )
        .onHover { hovering in
            if hovering {
                isHoveringRow = true
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    if !isHoveringPopover {
                        isHoveringRow = false
                    }
                }
            }
        }
        .popover(
            isPresented: Binding(
                get: { isPopoverPresented },
                set: { newValue in
                    if !newValue {
                        isHoveringRow = false
                        isHoveringPopover = false
                    }
                }
            ),
            arrowEdge: .trailing
        ) {
            FolderPopoverPanel {
                FolderHoverListView(
                    rootFolder: rootFolder,
                    folderURL: item.url,
                    popoverHover: $isHoveringPopover
                )
            }
        }
        .popover(isPresented: $showMenu, arrowEdge: .trailing) {
            FileActionPopover(
                onOpen: { openItem() },
                onReveal: { revealInFinder() }
            )
        }
    }

    private func openIfFile() {
        guard !item.isDirectory else { return }
        store.withSecurityScope(for: rootFolder) { _ in
            let success = NSWorkspace.shared.open(item.url)
            if success {
                AppLogStore.shared.log("Everywhere: opened file \(item.url.path)")
            } else {
                AppLogStore.shared.log("Everywhere: failed to open file \(item.url.path)")
            }
        }
    }

    private func openItem() {
        store.withSecurityScope(for: rootFolder) { _ in
            _ = NSWorkspace.shared.open(item.url)
        }
        showMenu = false
    }

    private func quickLookItem() {
        guard !item.isDirectory else { return }
        store.withSecurityScope(for: rootFolder) { _ in
            QuickLookPresenter.shared.show(url: item.url)
        }
    }

    private func revealInFinder() {
        store.withSecurityScope(for: rootFolder) { _ in
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        }
        showMenu = false
    }
}

struct EverywhereFileItem: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let isDirectory: Bool
    let icon: NSImage
    let typeIdentifier: String?
    let modifiedAt: Date?
}

struct FavoriteFolderBadge: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    let isSelected: Bool
    let onSelect: () -> Void
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    Image(systemName: "heart.fill")
                        .foregroundStyle(Theme.accent)
                    Text(name)
                        .foregroundStyle(isSelected ? Theme.textPrimary(scheme) : Theme.textSecondary(scheme))
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            Button(action: onToggle) {
                Image(systemName: "heart.slash")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textSecondary(scheme))
            }
            .buttonStyle(.plain)
        }
        .prompterFont(11)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Theme.accent.opacity(scheme == .dark ? 0.18 : 0.12) : Theme.card(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(isSelected ? Theme.accent.opacity(0.5) : Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
    }
}

struct EverywhereFolderRow: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    let isSelected: Bool
    let onSelect: () -> Void
    let onFavorite: () -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .foregroundStyle(Theme.textSecondary(scheme))
            Button(action: onSelect) {
                Text(name)
                    .prompterFont(12)
                    .foregroundStyle(isSelected ? Theme.textPrimary(scheme) : Theme.textSecondary(scheme))
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            Spacer()
            Button(action: onOpen) {
                Image(systemName: "arrow.up.right.square")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.textSecondary(scheme))
            Button(action: onFavorite) {
                Image(systemName: "heart")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.textSecondary(scheme))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Theme.accent.opacity(scheme == .dark ? 0.18 : 0.12) : Theme.card(scheme))
        )
    }
}

struct EverywhereFileRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: EverywhereFileItem
    let isHighlighted: Bool
    let isFavorite: Bool
    let onToggleFavorite: () -> Void
    let onOpen: () -> Void
    let onQuickLook: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleFavorite) {
                Image(systemName: isFavorite ? "heart.fill" : "heart")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isFavorite ? Theme.accent : Theme.textSecondary(scheme))
            }
            .buttonStyle(.plain)
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    Image(nsImage: item.icon)
                        .resizable()
                        .frame(width: 13, height: 13)
                    Text(item.name)
                        .prompterFont(11)
                        .foregroundStyle(Theme.textSecondary(scheme))
                        .lineLimit(1)
                    Spacer()
                    if item.isDirectory {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !item.isDirectory {
                Button(action: onQuickLook) {
                    Image(systemName: "eye")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary(scheme))
                }
                .buttonStyle(.plain)
                .help("Quick Look")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHighlighted ? Theme.accent.opacity(scheme == .dark ? 0.3 : 0.18) : Theme.card(scheme))
        )
    }
}

struct FileActionPopover: View {
    let onOpen: () -> Void
    let onReveal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Open") {
                onOpen()
            }
            Button("Reveal in Finder") {
                onReveal()
            }
        }
        .prompterFont(12)
        .padding(10)
    }
}

struct RightClickCatcher: NSViewRepresentable {
    let onRightClick: () -> Void

    func makeNSView(context: Context) -> RightClickView {
        let view = RightClickView()
        view.onRightClick = onRightClick
        return view
    }

    func updateNSView(_ nsView: RightClickView, context: Context) {
        nsView.onRightClick = onRightClick
    }
}

final class RightClickView: NSView {
    var onRightClick: (() -> Void)?
    private lazy var recognizer: NSClickGestureRecognizer = {
        let recognizer = NSClickGestureRecognizer(target: self, action: #selector(handleRightClick))
        recognizer.buttonMask = 0x2
        recognizer.numberOfClicksRequired = 1
        return recognizer
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addGestureRecognizer(recognizer)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        addGestureRecognizer(recognizer)
    }

    @objc private func handleRightClick() {
        onRightClick?()
    }
}

final class QuickLookPresenter: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPresenter()
    private var previewURL: URL?

    func show(url: URL) {
        DispatchQueue.main.async {
            self.previewURL = url
            guard let panel = QLPreviewPanel.shared() else { return }
            panel.dataSource = self
            panel.delegate = self
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.level = .floating
            panel.orderFront(nil)
            panel.reloadData()
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem {
        previewURL! as NSURL
    }
}

struct MouseLocationTracker: NSViewRepresentable {
    @Binding var location: CGPoint

    func makeNSView(context: Context) -> MouseTrackingView {
        let view = MouseTrackingView()
        view.onMove = { location = $0 }
        return view
    }

    func updateNSView(_ nsView: MouseTrackingView, context: Context) {
        nsView.onMove = { location = $0 }
    }
}

final class MouseTrackingView: NSView {
    var onMove: ((CGPoint) -> Void)?
    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let options: NSTrackingArea.Options = [.activeInKeyWindow, .mouseMoved, .inVisibleRect]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        window?.acceptsMouseMovedEvents = true
    }

    override func mouseMoved(with event: NSEvent) {
        onMove?(convert(event.locationInWindow, from: nil))
    }
}

struct BlinkingIcon: View {
    let systemName: String
    let size: CGFloat
    let weight: Font.Weight
    let color: Color
    let isBlinking: Bool

    var body: some View {
        if isBlinking {
            TimelineView(.animation) { context in
                let period = 1.6
                let phase = context.date.timeIntervalSinceReferenceDate
                let wave = (sin(phase * 2 * .pi / period) + 1) * 0.5
                let opacity = 0.35 + 0.65 * wave
                Image(systemName: systemName)
                    .font(.system(size: size, weight: weight))
                    .foregroundStyle(color)
                    .opacity(opacity)
            }
        } else {
            Image(systemName: systemName)
                .font(.system(size: size, weight: weight))
                .foregroundStyle(color)
        }
    }
}

struct CloudSyncStatusBadge: View {
    @Environment(\.colorScheme) private var scheme
    let state: CloudSyncState
    let errorMessage: String?

    var body: some View {
        BlinkingIcon(
            systemName: state.iconName,
            size: 12,
            weight: .semibold,
            color: tintColor,
            isBlinking: state == .pending
        )
            .padding(6)
            .help(helpText)
    }

    private var tintColor: Color {
        switch state {
        case .synced:
            return Theme.accent
        case .pending, .syncing:
            return Theme.textSecondary(scheme)
        case .error:
            return Color.red
        }
    }

    private var helpText: String {
        if state == .error, let errorMessage {
            return "\(state.label): \(errorMessage)"
        }
        return state.label
    }
}

struct GroupFilterBar: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    @Binding var groupSelection: GroupSelection
    @Binding var selectedTags: Set<UUID>
    @Binding var selectedStars: Set<StarColor>
    @Binding var searchText: String
    @Binding var searchMode: SearchMode
    @ObservedObject var tagClickHistory: TagClickHistory

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Menu {
                    ForEach(store.groupSelections()) { selection in
                        Button(store.label(for: selection)) {
                            groupSelection = selection
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                        Text(store.label(for: groupSelection))
                            .lineLimit(1)
                    }
                    .prompterFont(13)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Theme.card(scheme))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                            )
                    )
                }
                SearchField(text: $searchText, searchMode: $searchMode)
                Button("Reset") {
                    groupSelection = .all
                    selectedTags.removeAll()
                    selectedStars.removeAll()
                    searchText = ""
                }
                .prompterFont(12)
                .buttonStyle(.bordered)
            }

            HStack(alignment: .center, spacing: 10) {
                Text("Stars")
                    .prompterFont(12)
                    .foregroundStyle(Theme.textSecondary(scheme))
                    .frame(width: 52, alignment: .leading)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(StarColor.allCases) { star in
                            StarChipView(color: star, isSelected: selectedStars.contains(star), showsLabel: false) {
                                if selectedStars.contains(star) {
                                    selectedStars.remove(star)
                                } else {
                                    selectedStars.insert(star)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if !store.allTags.isEmpty {
                HStack(alignment: .center, spacing: 10) {
                    Text("Tags")
                        .prompterFont(12)
                        .foregroundStyle(Theme.textSecondary(scheme))
                        .frame(width: 52, alignment: .leading)
                    let orderedTags = tagClickHistory.sortedTags(store.allTags)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(orderedTags) { tag in
                                TagChipView(tag: tag.name, isSelected: selectedTags.contains(tag.id)) {
                                    tagClickHistory.recordClick(tag.id)
                                    if selectedTags.contains(tag.id) {
                                        selectedTags.remove(tag.id)
                                    } else {
                                        selectedTags.insert(tag.id)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: store.tags) { _, _ in
            let valid = Set(store.tags.map(\.id))
            selectedTags = selectedTags.intersection(valid)
            tagClickHistory.prune(keeping: valid)
        }
    }
}

struct SearchField: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var text: String
    var placeholder: String = "Search prompts or tags"
    var searchMode: Binding<SearchMode>? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.textSecondary(scheme))
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .prompterFont(13)
            if let searchMode {
                Picker("Search Mode", selection: searchMode) {
                    ForEach(SearchMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.mini)
                .labelsHidden()
                .frame(width: 80)
            }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.textSecondary(scheme))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.card(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
    }
}

struct SidebarDivider: View {
    @Environment(\.colorScheme) private var scheme
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void
    @State private var isHovering = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(Theme.cardBorder(scheme).opacity(isHovering ? 0.8 : 0.35))
                .frame(width: 1)
        }
        .frame(width: 12)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    onDrag(value.translation.width)
                }
                .onEnded { _ in
                    onEnd()
                }
        )
    }
}

struct HorizontalDivider: View {
    @Environment(\.colorScheme) private var scheme
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void
    @State private var isHovering = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(Theme.cardBorder(scheme).opacity(isHovering ? 0.8 : 0.35))
                .frame(height: 1)
        }
        .frame(height: 10)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            if hovering {
                NSCursor.resizeUpDown.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    onDrag(value.translation.height)
                }
                .onEnded { _ in
                    onEnd()
                }
        )
    }
}

struct TagChipView: View {
    @Environment(\.colorScheme) private var scheme
    let tag: String
    let isSelected: Bool
    var action: (() -> Void)?

    var body: some View {
        Button(action: { action?() }) {
            Text(tag)
                .prompterFont(12)
                .foregroundStyle(Theme.chipText(scheme, isSelected: isSelected))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Theme.chipBackground(scheme, isSelected: isSelected))
                )
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
    }
}

struct SizeBadge: View {
    @Environment(\.colorScheme) private var scheme
    let text: String

    var body: some View {
        Text(text)
            .prompterFont(11)
            .foregroundStyle(Theme.textSecondary(scheme))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.card(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                    )
            )
    }
}

struct AttachmentBadge: View {
    @Environment(\.colorScheme) private var scheme
    let text: String

    var body: some View {
        Text(text)
            .prompterFont(11)
            .foregroundStyle(Theme.textSecondary(scheme))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.card(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                    )
            )
    }
}

struct TagEditorView: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    @Binding var tagIDs: [UUID]
    @State private var newTag = ""
    @State private var isAddingTag = false
    @FocusState private var isNewTagFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let allTags = store.allTags
            let selectedTags = allTags.filter { tagIDs.contains($0.id) }
            let unselectedTags = allTags.filter { !tagIDs.contains($0.id) }

            HStack(alignment: .center, spacing: 10) {
                Text("Tags")
                    .prompterFont(12)
                    .foregroundStyle(Theme.textSecondary(scheme))
                if allTags.isEmpty {
                    Text("No tags yet.")
                        .prompterFont(12)
                        .foregroundStyle(Theme.textSecondary(scheme))
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            if tagIDs.isEmpty {
                                Text("Select tags.")
                                    .prompterFont(12)
                                    .foregroundStyle(Theme.textSecondary(scheme))
                                    .padding(.horizontal, 4)
                            }
                            ForEach(selectedTags) { tag in
                                TagChipView(tag: tag.name, isSelected: true) {
                                    toggleTag(tag.id)
                                }
                            }
                            ForEach(unselectedTags) { tag in
                                TagChipView(tag: tag.name, isSelected: false) {
                                    toggleTag(tag.id)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button {
                    isAddingTag.toggle()
                    if isAddingTag {
                        isNewTagFocused = true
                    }
                } label: {
                    Text("+Tag")
                }
                .prompterFont(12)
                .buttonStyle(.bordered)
            }

            if isAddingTag {
                HStack(spacing: 8) {
                    Image(systemName: "plus")
                        .foregroundStyle(Theme.textSecondary(scheme))
                    TextField("Add tag", text: $newTag)
                        .textFieldStyle(.plain)
                        .prompterFont(13)
                        .focused($isNewTagFocused)
                        .onSubmit(addTag)
                    Button("Add") {
                        addTag()
                    }
                    .prompterFont(12)
                    .buttonStyle(.bordered)
                    .disabled(newTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Theme.card(scheme))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                        )
                )
            }
        }
    }

    private func addTag() {
        let trimmed = store.normalizeTagName(newTag)
        guard !trimmed.isEmpty else { return }
        if let id = store.tagID(for: trimmed, createIfNeeded: true) {
            addTagID(id)
        }
        newTag = ""
        isAddingTag = false
    }

    private func addTagID(_ id: UUID) {
        guard !tagIDs.contains(id) else { return }
        tagIDs.append(id)
        tagIDs = store.normalizeTagIDs(tagIDs)
    }

    private func toggleTag(_ id: UUID) {
        if tagIDs.contains(id) {
            removeTag(id)
        } else {
            addTagID(id)
        }
    }

    private func removeTag(_ id: UUID) {
        tagIDs.removeAll { $0 == id }
        tagIDs = store.normalizeTagIDs(tagIDs)
    }
}

struct AttachmentEditorView: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    let promptID: UUID
    @Binding var draftAttachments: [AttachmentDraft]
    @Binding var removedAttachmentIDs: Set<UUID>
    @State private var isTargeted = false

    private var existingAttachments: [PromptAttachment] {
        store.attachments(for: promptID).filter { !removedAttachmentIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Text("Attachments")
                    .prompterFont(12)
                    .foregroundStyle(Theme.textSecondary(scheme))
                HStack(spacing: 8) {
                    Image(systemName: "paperclip")
                        .foregroundStyle(Theme.textSecondary(scheme))
                    Text(isTargeted ? "Drop to add files." : "Drop files here.")
                        .prompterFont(12)
                        .foregroundStyle(Theme.textSecondary(scheme))
                    Spacer()
                    Button("Browse") {
                        openPanel()
                    }
                    .prompterFont(12)
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Theme.card(scheme))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(
                                    Theme.cardBorder(scheme).opacity(isTargeted ? 0.9 : 0.6),
                                    style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                                )
                        )
                )
                .frame(maxWidth: .infinity)
                .onDrop(of: [UTType.fileURL], isTargeted: $isTargeted) { providers in
                    return handleDrop(providers)
                }
            }

            if existingAttachments.isEmpty && draftAttachments.isEmpty {
                Text("No attachments.")
                    .prompterFont(12)
                    .foregroundStyle(Theme.textSecondary(scheme))
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(existingAttachments) { attachment in
                        AttachmentRowView(
                            fileName: attachment.fileName,
                            size: attachment.size,
                            onOpen: { store.openAttachment(attachment.id) },
                            onRemove: { removedAttachmentIDs.insert(attachment.id) },
                            onDownload: { exportAttachment(attachment.id) },
                            isRemoveDisabled: false
                        )
                    }
                    ForEach(draftAttachments) { attachment in
                        AttachmentRowView(
                            fileName: attachment.fileName,
                            size: attachment.size,
                            onOpen: { openDraftAttachment(attachment) },
                            onRemove: { removeDraftAttachment(attachment.id) },
                            onDownload: nil,
                            isRemoveDisabled: false
                        )
                    }
                }
            }
        }
    }

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.begin { response in
            if response == .OK {
                addDraftAttachments(urls: panel.urls)
            }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()

        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                } else if let url = item as? URL {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            addDraftAttachments(urls: urls)
        }
        return true
    }

    private func addDraftAttachments(urls: [URL]) {
        let items = urls.compactMap { AttachmentDraft(url: $0) }
        guard !items.isEmpty else { return }
        draftAttachments.append(contentsOf: items)
    }

    private func removeDraftAttachment(_ id: UUID) {
        draftAttachments.removeAll { $0.id == id }
    }

    private func openDraftAttachment(_ attachment: AttachmentDraft) {
        NSWorkspace.shared.open(attachment.url)
    }

    private func exportAttachment(_ id: UUID) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Save"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.begin { response in
            if response == .OK, let url = panel.url {
                store.exportAttachment(id, to: url)
            }
        }
    }
}

struct AttachmentRowView: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    let fileName: String
    let size: Int64
    let onOpen: () -> Void
    let onRemove: () -> Void
    let onDownload: (() -> Void)?
    var isRemoveDisabled: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "paperclip")
                .foregroundStyle(Theme.textSecondary(scheme))
            Button(action: onOpen) {
                Text(fileName)
                    .prompterFont(12)
                    .foregroundStyle(Theme.textPrimary(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.plain)
            Spacer()
            Text(store.sizeLabel(bytes: size))
                .prompterFont(11)
                .foregroundStyle(Theme.textSecondary(scheme))
            if let onDownload {
                Button(action: onDownload) {
                    Image(systemName: "arrow.down.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary(scheme))
            }
            Button(action: onRemove) {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.textSecondary(scheme))
            .disabled(isRemoveDisabled)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.card(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
    }
}

struct TagAttachmentChip: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(name)
                .prompterFont(12)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary(scheme))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Theme.card(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
    }
}

struct TagManagerView: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var newTagName = ""
    @State private var deleteTarget: UUID?
    @State private var deleteCount = 0
    @State private var duplicateTagName: String?
    @State private var draggedTagID: UUID?

    private var filteredTags: [Tag] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tags = store.allTags
        guard !needle.isEmpty else { return tags }
        return tags.filter { $0.name.lowercased().contains(needle) }
    }

    var body: some View {
        ZStack {
            BackgroundView()
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Tag Manager")
                            .prompterFont(18)
                            .fontWeight(.semibold)
                        Text("Rename or delete tags across prompts.")
                            .prompterFont(12)
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                    .buttonStyle(.plain)
                }

                SearchField(text: $searchText, placeholder: "Search tags")

                HStack(spacing: 8) {
                    Image(systemName: "plus")
                        .foregroundStyle(Theme.textSecondary(scheme))
                    TextField("New tag", text: $newTagName)
                        .textFieldStyle(.plain)
                        .prompterFont(13)
                        .onSubmit(addTag)
                    Button("Add") {
                        addTag()
                    }
                    .prompterFont(12)
                    .buttonStyle(.bordered)
                    .disabled(store.normalizeTagName(newTagName).isEmpty)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Theme.card(scheme))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                        )
                )

                if filteredTags.isEmpty {
                    Text("No tags found.")
                        .prompterFont(13)
                        .foregroundStyle(Theme.textSecondary(scheme))
                        .padding(.top, 12)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(filteredTags) { tag in
                                TagManagerRow(
                                    tag: tag,
                                    usageCount: store.tagUsageCount(tag.id),
                                    draggedTagID: $draggedTagID,
                                    onDelete: requestDelete,
                                    onMove: moveTag
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Theme.panel(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                    )
            )
            .padding(16)
        }
        .frame(minWidth: 480, idealWidth: 520, minHeight: 420, idealHeight: 520)
        .alert("Delete Tag", isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })) {
            Button("Delete", role: .destructive) {
                if let tagID = deleteTarget {
                    store.deleteTag(tagID)
                }
                deleteTarget = nil
            }
            Button("Cancel", role: .cancel) {
                deleteTarget = nil
            }
        } message: {
            if deleteCount > 0 {
                Text("This will remove the tag from \(deleteCount) prompts.")
            } else {
                Text("No prompts currently use this tag.")
            }
        }
        .alert("Duplicate Tag", isPresented: Binding(get: { duplicateTagName != nil }, set: { if !$0 { duplicateTagName = nil } })) {
            Button("OK") {
                duplicateTagName = nil
            }
        } message: {
            Text("Tag named \"\(duplicateTagName ?? "")\" already exists.")
        }
    }

    private func requestDelete(_ tag: Tag) {
        deleteCount = store.tagUsageCount(tag.id)
        deleteTarget = tag.id
    }

    private func addTag() {
        let trimmed = store.normalizeTagName(newTagName)
        guard !trimmed.isEmpty else { return }
        if store.tagID(for: trimmed, createIfNeeded: false) != nil {
            duplicateTagName = trimmed
            return
        }
        _ = store.addTag(name: trimmed)
        newTagName = ""
    }

    private func moveTag(_ draggedID: UUID, _ targetID: UUID, _ position: GroupInsertPosition) {
        debugLog("Tag reorder request: dragged=\(draggedID) target=\(targetID) position=\(position)")
        store.objectWillChange.send()
        _ = store.moveTag(id: draggedID, relativeTo: targetID, position: position)
        debugLog("Tag reorder done: tags=\(store.tags.map { "\($0.name):\($0.order)" }.joined(separator: ","))")
    }
}

struct TagManagerRow: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    let tag: Tag
    let usageCount: Int
    @Binding var draggedTagID: UUID?
    let onDelete: (Tag) -> Void
    let onMove: (UUID, UUID, GroupInsertPosition) -> Void
    @State private var isEditing = false
    @State private var draft: String
    @State private var committedName: String
    @State private var suppressCommit = false
    @State private var dropPosition: GroupInsertPosition?
    @State private var rowHeight: CGFloat = 0
    @FocusState private var isEditingFocused: Bool

    init(tag: Tag, usageCount: Int, draggedTagID: Binding<UUID?>, onDelete: @escaping (Tag) -> Void, onMove: @escaping (UUID, UUID, GroupInsertPosition) -> Void) {
        self.tag = tag
        self.usageCount = usageCount
        _draggedTagID = draggedTagID
        self.onDelete = onDelete
        self.onMove = onMove
        _draft = State(initialValue: tag.name)
        _committedName = State(initialValue: tag.name.lowercased())
    }

    private var canRename: Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.lowercased() != committedName
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "tag")
                .foregroundStyle(Theme.textSecondary(scheme))
            if isEditing {
                TextField("Tag", text: $draft, onEditingChanged: { _ in }, onCommit: commitRename)
                    .textFieldStyle(.plain)
                    .prompterFont(13)
                    .focused($isEditingFocused)
            } else {
                Text(tag.name)
                    .prompterFont(13)
            }
            Text("\(usageCount) prompts")
                .prompterFont(11)
                .foregroundStyle(Theme.textSecondary(scheme))
            Spacer()
            if isEditing, canRename {
                Button {
                    applyRename()
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                .help("Update")
            }
            if isEditing {
                Button {
                    cancelEditing()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary(scheme))
            }
            Button {
                onDelete(tag)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.textSecondary(scheme))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            beginEditing()
        }
        .contextMenu {
            Button("Rename") {
                beginEditing()
            }
        }
        .onDrag {
            draggedTagID = tag.id
            debugLog("Tag drag start: id=\(tag.id) name=\(tag.name)")
            return NSItemProvider(object: tag.id.uuidString as NSString)
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.card(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { rowHeight = proxy.size.height }
                    .onChange(of: proxy.size.height) { _, newValue in
                        rowHeight = newValue
                    }
            }
        )
        .overlay(alignment: .top) {
            if dropPosition == .before {
                Rectangle()
                    .fill(Theme.accent)
                    .frame(height: 2)
                    .cornerRadius(1)
                    .padding(.horizontal, 6)
                    .padding(.top, -1)
            }
        }
        .overlay(alignment: .bottom) {
            if dropPosition == .after {
                Rectangle()
                    .fill(Theme.accent)
                    .frame(height: 2)
                    .cornerRadius(1)
                    .padding(.horizontal, 6)
                    .padding(.bottom, -1)
            }
        }
        .onChange(of: tag.name) { _, newValue in
            if !isEditing {
                draft = newValue
                committedName = newValue.lowercased()
            }
        }
        .onChange(of: draggedTagID) { _, newValue in
            if newValue == nil {
                dropPosition = nil
            }
        }
        .onChange(of: isEditing) { _, newValue in
            if newValue {
                DispatchQueue.main.async {
                    isEditingFocused = true
                }
            }
        }
        .onDrop(
            of: [UTType.text, UTType.plainText, UTType.utf8PlainText],
            delegate: TagRowDropDelegate(
                tagID: tag.id,
                rowHeight: rowHeight,
                dropPosition: $dropPosition,
                draggedTagID: $draggedTagID,
                onMove: onMove
            )
        )
    }

    private func beginEditing() {
        isEditing = true
        suppressCommit = false
        draft = tag.name
        committedName = tag.name.lowercased()
        DispatchQueue.main.async {
            isEditingFocused = true
        }
    }

    private func commitRename() {
        guard !suppressCommit else {
            suppressCommit = false
            return
        }
        applyRename()
    }

    private func applyRename() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.renameTag(id: tag.id, to: trimmed)
        committedName = trimmed.lowercased()
        draft = trimmed
        isEditing = false
    }

    private func cancelEditing() {
        suppressCommit = true
        draft = tag.name
        committedName = tag.name.lowercased()
        isEditing = false
        NSApp.keyWindow?.makeFirstResponder(nil)
    }
}

struct TagRowDropDelegate: DropDelegate {
    let tagID: UUID
    let rowHeight: CGFloat
    @Binding var dropPosition: GroupInsertPosition?
    @Binding var draggedTagID: UUID?
    let onMove: (UUID, UUID, GroupInsertPosition) -> Void

    func dropEntered(info: DropInfo) {
        DispatchQueue.main.async {
            guard draggedTagID != nil else {
                dropPosition = nil
                return
            }
            debugLog("Tag drop entered: target=\(tagID) dragged=\(draggedTagID?.uuidString ?? "nil")")
            dropPosition = dropPositionFor(info: info)
        }
    }

    func dropExited(info: DropInfo) {
        DispatchQueue.main.async {
            dropPosition = nil
            debugLog("Tag drop exited: target=\(tagID)")
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DispatchQueue.main.async {
            guard draggedTagID != nil else {
                dropPosition = nil
                return
            }
            dropPosition = dropPositionFor(info: info)
        }
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        let position = dropPositionFor(info: info)
        DispatchQueue.main.async {
            dropPosition = nil
            guard let draggedID = draggedTagID else { return }
            debugLog("Tag drop perform: dragged=\(draggedID) target=\(tagID) position=\(position)")
            onMove(draggedID, tagID, position)
            draggedTagID = nil
        }
        return true
    }

    private func dropPositionFor(info: DropInfo) -> GroupInsertPosition {
        guard rowHeight > 0 else { return .after }
        return info.location.y < rowHeight * 0.5 ? .before : .after
    }
}

struct StarChipView: View {
    @Environment(\.colorScheme) private var scheme
    let color: StarColor
    let isSelected: Bool
    var showsLabel: Bool = false
    var action: (() -> Void)?

    var body: some View {
        Button(action: { action?() }) {
            HStack(spacing: 6) {
                Image(systemName: isSelected ? "star.fill" : "star")
                    .foregroundStyle(color.color)
                if showsLabel {
                    Text(color.label)
                        .foregroundStyle(isSelected ? Theme.textPrimary(scheme) : Theme.textSecondary(scheme))
                }
            }
            .prompterFont(12)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? color.color.opacity(scheme == .dark ? 0.2 : 0.16) : Theme.card(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(isSelected ? color.color.opacity(0.6) : Theme.cardBorder(scheme), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
    }
}

struct StarGlyph: View {
    let color: StarColor

    var body: some View {
        Image(systemName: "star.fill")
            .foregroundStyle(color.color)
            .font(.system(size: 12))
    }
}

struct PromptRowView: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.colorScheme) private var scheme
    let prompt: Prompt
    let groupLabel: String?
    let onEdit: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void
    @Binding var activeSwipePromptID: UUID?
    @State private var dragOffset: CGFloat = 0
    @State private var dragStartOffset: CGFloat = 0
    @State private var feedbackMessage: String?
    @State private var feedbackTask: DispatchWorkItem?

    var body: some View {
        let actionWidth: CGFloat = 72
        let content = VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    if let starColor = prompt.starColor {
                        StarGlyph(color: starColor)
                            .padding(.top, 2)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(prompt.title)
                            .prompterFont(16)
                            .fontWeight(.semibold)
                            .foregroundStyle(Theme.textPrimary(scheme))
                    }
                }
                Spacer()
                HStack(spacing: 6) {
                    Button(action: onEdit) {
                        Image(systemName: "square.and.pencil")
                    }
                    .help("Edit")
                    Button(action: handleCopy) {
                        Image(systemName: "doc.on.doc")
                    }
                    .help("Copy")
                    .disabled(prompt.isProtected)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
            }

            let groupText = groupLabel ?? "Ungrouped"
            HStack(spacing: 6) {
                Text(groupText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Text(store.updatedLabel(for: prompt))
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            .prompterFont(11)
            .foregroundStyle(Theme.textSecondary(scheme))

            if prompt.isProtected {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary(scheme))
                    Text("Protected Prompt")
                        .prompterFont(12)
                        .foregroundStyle(Theme.textSecondary(scheme))
                }
            } else {
                Text(prompt.body)
                    .prompterFont(13)
                    .foregroundStyle(Theme.textSecondary(scheme))
                    .lineLimit(3)
            }

            let tagNames = store.tagNames(for: prompt)
            let sizeText = store.promptSizeString(id: prompt.id, fallbackText: prompt.body)
            let attachmentBadges = store.attachmentBadgeNames(id: prompt.id)
            HStack(alignment: .center, spacing: 8) {
                if !tagNames.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(tagNames, id: \.self) { tag in
                                TagChipView(tag: tag, isSelected: false, action: nil)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: 0)
                }
                if !prompt.isProtected, !attachmentBadges.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(attachmentBadges, id: \.self) { label in
                            AttachmentBadge(text: label)
                        }
                    }
                }
                if !prompt.isProtected {
                    SizeBadge(text: sizeText)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.card(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
        .offset(x: dragOffset)
        .animation(.easeOut(duration: 0.18), value: dragOffset)

        let allowDrag = dragOffset == 0 && activeSwipePromptID == nil
        let row = ZStack {
            HStack {
                Spacer()
                Button(role: .destructive) {
                    onDelete()
                    activeSwipePromptID = nil
                    dragOffset = 0
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(width: actionWidth, height: 36)
                        .background(Color.red.opacity(0.85))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                .opacity(dragOffset == 0 ? 0 : 1)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            content
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if let message = feedbackMessage {
                ActionBadge(text: message)
                    .padding(10)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onEdit()
        }
        .onChange(of: activeSwipePromptID) { _, newValue in
            if newValue != prompt.id {
                dragOffset = 0
                dragStartOffset = 0
            }
        }

        if allowDrag {
            let dragGesture = DragGesture(minimumDistance: 8)
                .onChanged { value in
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    if activeSwipePromptID != prompt.id {
                        activeSwipePromptID = prompt.id
                        dragStartOffset = dragOffset
                    }
                    let proposed = dragStartOffset + value.translation.width
                    dragOffset = max(-actionWidth, min(0, proposed))
                }
                .onEnded { value in
                    let shouldOpen = dragOffset < -actionWidth * 0.4 || value.predictedEndTranslation.width < -actionWidth
                    if shouldOpen {
                        dragOffset = -actionWidth
                        activeSwipePromptID = prompt.id
                    } else {
                        dragOffset = 0
                        activeSwipePromptID = nil
                    }
                    dragStartOffset = dragOffset
                }
            return AnyView(
                row
                    .simultaneousGesture(dragGesture)
                    .onDrag {
                        NSItemProvider(object: prompt.id.uuidString as NSString)
                    }
            )
        }
        return AnyView(row)
    }

    private func handleCopy() {
        guard !prompt.isProtected else {
            showActionFeedback("Protected prompt")
            return
        }
        onCopy()
        showActionFeedback("Copied to clipboard")
    }

    private func showActionFeedback(_ message: String) {
        feedbackTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) {
            feedbackMessage = message
        }
        let task = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.2)) {
                feedbackMessage = nil
            }
        }
        feedbackTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: task)
    }
}

struct ActionBadge: View {
    @Environment(\.colorScheme) private var scheme
    let text: String

    var body: some View {
        Text(text)
            .prompterFont(11)
            .foregroundStyle(Theme.textPrimary(scheme))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.panel(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                    )
            )
    }
}

struct PromptEditorView: View {
    @EnvironmentObject private var store: PromptStore
    @EnvironmentObject private var windowRegistry: WindowRegistry
    @AppStorage("appearanceMode") private var appearanceMode: AppearanceMode = .system
    @AppStorage("darkGlowColor") private var darkGlowColor: DarkGlowColor = .ember
    @AppStorage("lightGlowColor") private var lightGlowColor: LightGlowColor = .peach
    @AppStorage("followSpaces") private var followSpaces = false
    @AppStorage("protectedAuthDurationMinutes") private var protectedAuthDurationMinutes: Int = 5
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    let promptID: UUID?
    @State private var draft = PromptDraft.empty
    @State private var original = PromptDraft.empty
    @State private var hasPrompt = false
    @State private var richText = NSAttributedString(string: "")
    @State private var richTextDirty = false
    @State private var suppressRichTextChange = false
    @State private var draftAttachments: [AttachmentDraft] = []
    @State private var removedAttachmentIDs: Set<UUID> = []
    @State private var isNewPrompt = false
    @State private var hasSessionProtectedAccess = false
    @State private var authErrorMessage: String?
    @State private var isAuthenticating = false
    @State private var showsProtectionConfirm = false
    @State private var pendingProtectionTarget = false
    @State private var pendingSaveCloseAfter = false

    var body: some View {
        ZStack {
            BackgroundView()
            if hasPrompt, let promptID {
                if requiresProtectedAccess {
                    ProtectedPromptGateView(
                        title: draft.title.isEmpty ? "Protected Prompt" : draft.title,
                        isAuthenticating: isAuthenticating,
                        errorMessage: authErrorMessage,
                        onUnlock: { requestProtectedAccess(promptID: promptID) }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    ScrollView {
                        PromptEditorForm(
                            promptID: promptID,
                            draft: $draft,
                            richText: $richText,
                            onRichTextChange: handleRichTextChange,
                            isDirty: isDirty,
                            onSave: { requestSave(closeAfter: true) },
                            isProtected: draft.isProtected,
                            onToggleProtected: { toggleProtected(promptID: promptID) },
                            draftAttachments: $draftAttachments,
                            removedAttachmentIDs: $removedAttachmentIDs,
                            attachmentBytes: attachmentBytes(for: promptID)
                        )
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .overlay(
                        WindowTitleAccessor(title: draft.title.isEmpty ? "Untitled Prompt" : draft.title)
                            .frame(width: 0, height: 0)
                    )
                }
            } else {
                Text("Prompt not found.")
                    .prompterFont(16)
            }
        }
        .overlay(WindowBehaviorAccessor(followSpaces: followSpaces).frame(width: 0, height: 0))
        .overlay(
            WindowCloseConfirmationAccessor(
                shouldConfirm: { isDirty },
                onSave: { requestSave(closeAfter: false) }
            )
            .frame(width: 0, height: 0)
        )
        .overlay(EditorWindowAccessor().frame(width: 0, height: 0))
        .frame(
            minWidth: WindowSizing.editor.width,
            idealWidth: WindowSizing.editor.width,
            maxWidth: .infinity,
            minHeight: WindowSizing.editor.height,
            idealHeight: WindowSizing.editor.height,
            maxHeight: .infinity
        )
        .tint(accentColor)
        .accentColor(accentColor)
        .preferredColorScheme(appearanceMode.colorScheme)
        .alert(pendingProtectionTarget ? "Protectedを有効にしますか？" : "Protectedを解除しますか？", isPresented: $showsProtectionConfirm) {
            Button("キャンセル", role: .cancel) {}
            Button(pendingProtectionTarget ? "有効にする" : "解除する") {
                saveDraft(closeAfter: pendingSaveCloseAfter)
            }
        } message: {
            if pendingProtectionTarget {
                Text("このプロンプトは保護されます。内容は一覧で非表示になり、開くたびに認証が必要です。")
            } else {
                Text("保護が解除されます。内容と添付ファイルが一覧に表示されます。")
            }
        }
        .onAppear(perform: loadDraft)
        .onChange(of: promptID) { _, _ in
            loadDraft()
        }
        .onDisappear {
            windowRegistry.showPromptWindow()
        }
    }

    private var accentColor: Color {
        Theme.accentColor(
            scheme: scheme,
            appearance: appearanceMode,
            darkGlow: darkGlowColor,
            lightGlow: lightGlowColor
        )
    }

    private var requiresProtectedAccess: Bool {
        guard let promptID else { return false }
        guard draft.isProtected, !isNewPrompt else { return false }
        if hasSessionProtectedAccess {
            return false
        }
        return !store.hasProtectedAccess(id: promptID, durationMinutes: protectedAuthDurationMinutes)
    }

    private func loadDraft() {
        guard let promptID else {
            hasPrompt = false
            isNewPrompt = false
            draft = .empty
            original = .empty
            richText = NSAttributedString(string: "")
            richTextDirty = false
            draftAttachments = []
            removedAttachmentIDs = []
            hasSessionProtectedAccess = false
            authErrorMessage = nil
            return
        }
        if let prompt = store.prompts.first(where: { $0.id == promptID }) {
            let loaded = PromptDraft(prompt: prompt)
            suppressRichTextChange = true
            draft = loaded
            original = loaded
            richText = NSAttributedString(string: prompt.body)
            draft.body = prompt.body
            richTextDirty = false
            suppressRichTextChange = false
            hasPrompt = true
            isNewPrompt = false
            draftAttachments = []
            removedAttachmentIDs = []
            hasSessionProtectedAccess = store.hasProtectedAccess(id: promptID, durationMinutes: protectedAuthDurationMinutes)
            authErrorMessage = nil
            if loaded.isProtected, !hasSessionProtectedAccess {
                DispatchQueue.main.async {
                    requestProtectedAccess(promptID: promptID)
                }
            }
        } else {
            suppressRichTextChange = true
            let seedGroup = store.consumeNewPromptSeed(id: promptID)
            let baseDraft = PromptDraft(
                title: "New Prompt",
                body: "",
                tagIDs: [],
                starColor: nil,
                groupPath: seedGroup
            )
            draft = baseDraft
            original = baseDraft
            richText = NSAttributedString(string: "")
            richTextDirty = false
            suppressRichTextChange = false
            hasPrompt = true
            isNewPrompt = true
            draftAttachments = []
            removedAttachmentIDs = []
            hasSessionProtectedAccess = true
            authErrorMessage = nil
        }
    }

    private func saveDraft(closeAfter: Bool = false) {
        guard let promptID else { return }
        draft.body = richText.string
        if isNewPrompt {
            let title = draft.title.isEmpty ? "New Prompt" : draft.title
            if draft.title.isEmpty {
                draft.title = title
            }
            _ = store.createPrompt(
                id: promptID,
                title: title,
                body: draft.body,
                tagIDs: draft.tagIDs,
                groupPath: draft.groupPath,
                starColor: draft.starColor,
                isProtected: draft.isProtected
            )
            store.flushPendingSave()
            if !draftAttachments.isEmpty {
                let urls = draftAttachments.map(\.url)
                store.addAttachments(promptID: promptID, urls: urls)
            }
            store.saveRichText(id: promptID, attributedText: richText)
            original = draft
            richTextDirty = false
            draftAttachments = []
            removedAttachmentIDs = []
            isNewPrompt = false
            if closeAfter {
                dismiss()
            }
            return
        }
        if !removedAttachmentIDs.isEmpty {
            for id in removedAttachmentIDs {
                store.removeAttachment(promptID: promptID, attachmentID: id)
            }
        }
        if !draftAttachments.isEmpty {
            let urls = draftAttachments.map(\.url)
            store.addAttachments(promptID: promptID, urls: urls)
        }
        store.updatePrompt(id: promptID, draft: draft)
        store.flushPendingSave()
        store.saveRichText(id: promptID, attributedText: richText)
        original = draft
        richTextDirty = false
        draftAttachments = []
        removedAttachmentIDs = []
        if closeAfter {
            dismiss()
        }
    }

    private func toggleProtected(promptID: UUID) {
        draft.isProtected.toggle()
        if draft.isProtected {
            hasSessionProtectedAccess = true
        } else {
            store.clearProtectedAccess(id: promptID)
        }
    }

    private func requestProtectedAccess(promptID: UUID) {
        guard !isAuthenticating else { return }
        isAuthenticating = true
        authErrorMessage = nil
        let reason = "Unlock protected prompt"
        requestDeviceOwnerAuthentication(reason: reason) { success in
            isAuthenticating = false
            if success {
                hasSessionProtectedAccess = true
                store.grantProtectedAccess(id: promptID, durationMinutes: protectedAuthDurationMinutes)
            } else {
                authErrorMessage = "Authentication failed."
            }
        }
    }

    private func requestSave(closeAfter: Bool) {
        if draft.isProtected != original.isProtected {
            pendingProtectionTarget = draft.isProtected
            pendingSaveCloseAfter = closeAfter
            showsProtectionConfirm = true
            return
        }
        saveDraft(closeAfter: closeAfter)
    }

    private func handleRichTextChange() {
        guard !suppressRichTextChange else { return }
        draft.body = richText.string
        richTextDirty = draft.body != original.body
    }

    private var isDirty: Bool {
        draft.title != original.title || richTextDirty || draft.isProtected != original.isProtected
    }

    private func attachmentBytes(for promptID: UUID) -> Int64 {
        let existing = store.attachments(for: promptID)
            .filter { !removedAttachmentIDs.contains($0.id) }
            .reduce(Int64(0)) { $0 + $1.size }
        let pending = draftAttachments.reduce(Int64(0)) { $0 + $1.size }
        return existing + pending
    }
}

struct ProtectedPromptGateView: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let isAuthenticating: Bool
    let errorMessage: String?
    let onUnlock: () -> Void

    var body: some View {
        VStack(alignment: .center, spacing: 14) {
            Image(systemName: "touchid")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(Theme.textSecondary(scheme))
            Text(title)
                .prompterFont(18)
                .fontWeight(.semibold)
                .foregroundStyle(Theme.textPrimary(scheme))
                .lineLimit(1)
            Text("This prompt is protected. Authenticate to view.")
                .prompterFont(12)
                .foregroundStyle(Theme.textSecondary(scheme))
            if let errorMessage {
                Text(errorMessage)
                    .prompterFont(11)
                    .foregroundStyle(.red)
            }
            Button(isAuthenticating ? "Authenticating..." : "Unlock") {
                onUnlock()
            }
            .buttonStyle(.borderedProminent)
            .disabled(isAuthenticating)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(24)
    }
}

final class AttachmentScalingTextView: NSTextView {
    private var isScaling = false

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scaleAttachmentsToFit()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        scaleAttachmentsToFit()
    }

    func scaleAttachmentsToFit() {
        guard !isScaling else { return }
        guard let textStorage, textStorage.length > 0 else { return }
        let maxWidth = maxAttachmentWidth()
        guard maxWidth > 0 else { return }

        isScaling = true
        textStorage.beginEditing()
        textStorage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: textStorage.length)) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  let image = attachment.image else { return }
            let size = image.size
            guard size.width > 0, size.height > 0 else { return }
            let targetWidth = min(size.width, maxWidth)
            let scale = targetWidth / size.width
            let targetHeight = size.height * scale
            let desired = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
            let current = attachment.bounds
            if abs(current.width - desired.width) > 0.5 || abs(current.height - desired.height) > 0.5 {
                attachment.bounds = desired
                textStorage.addAttribute(.attachment, value: attachment, range: range)
            }
        }
        textStorage.endEditing()
        isScaling = false
    }

    private func maxAttachmentWidth() -> CGFloat {
        let containerWidth = textContainer?.size.width ?? bounds.width
        let inset = textContainerInset.width * 2
        return max(containerWidth - inset, 120)
    }
}

struct RichTextEditor: NSViewRepresentable {
    @Environment(\.fontScale) private var fontScale
    @Binding var attributedText: NSAttributedString
    var isEditable: Bool = true
    var onChange: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = AttachmentScalingTextView()
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.allowsImageEditing = false
        let baseFontSize = max(10, 14 * fontScale)
        textView.font = NSFont(name: "Avenir Next", size: baseFontSize) ?? NSFont.systemFont(ofSize: baseFontSize)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.textStorage?.setAttributedString(attributedText)
        textView.delegate = context.coordinator
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        applyDefaultAttributes(to: textView, range: fullRange(for: textView))
        textView.scaleAttachmentsToFit()

        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? AttachmentScalingTextView else { return }
        let baseFontSize = max(10, 14 * fontScale)
        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
        }
        if textView.font?.pointSize != baseFontSize {
            textView.font = NSFont(name: "Avenir Next", size: baseFontSize) ?? NSFont.systemFont(ofSize: baseFontSize)
            applyDefaultAttributes(to: textView, range: fullRange(for: textView))
        }
        if !textView.attributedString().isEqual(to: attributedText) {
            textView.textStorage?.setAttributedString(attributedText)
            applyDefaultAttributes(to: textView, range: fullRange(for: textView))
        }
        textView.scaleAttachmentsToFit()
    }

    private func fullRange(for textView: NSTextView) -> NSRange {
        NSRange(location: 0, length: textView.string.utf16.count)
    }

    private func defaultAttributes(for textView: NSTextView) -> [NSAttributedString.Key: Any] {
        let font = textView.font ?? NSFont.systemFont(ofSize: 14)
        return [
            .foregroundColor: NSColor.textColor,
            .font: font,
        ]
    }

    private func applyDefaultAttributes(to textView: NSTextView, range: NSRange) {
        let attributes = defaultAttributes(for: textView)
        textView.textColor = attributes[.foregroundColor] as? NSColor
        textView.insertionPointColor = attributes[.foregroundColor] as? NSColor ?? NSColor.textColor
        textView.typingAttributes = attributes
        guard range.length > 0 else { return }
        textView.textStorage?.addAttributes(attributes, range: range)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        private let parent: RichTextEditor
        private var isApplyingAttributes = false

        init(_ parent: RichTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if !isApplyingAttributes, let storage = textView.textStorage {
                let range = storage.editedRange
                if range.location != NSNotFound && range.length > 0 {
                    isApplyingAttributes = true
                    parent.applyDefaultAttributes(to: textView, range: range)
                    isApplyingAttributes = false
                }
            }
            parent.attributedText = textView.attributedString()
            parent.onChange?()
            if let scalingView = textView as? AttachmentScalingTextView {
                scalingView.scaleAttachmentsToFit()
            }
        }
    }
}

struct PromptEditorForm: View {
    @EnvironmentObject private var store: PromptStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var scheme
    let promptID: UUID
    @Binding var draft: PromptDraft
    @Binding var richText: NSAttributedString
    let onRichTextChange: () -> Void
    let isDirty: Bool
    let onSave: () -> Void
    let isProtected: Bool
    let onToggleProtected: () -> Void
    @Binding var draftAttachments: [AttachmentDraft]
    @Binding var removedAttachmentIDs: Set<UUID>
    let attachmentBytes: Int64

    private var groupLabel: String {
        if let path = draft.groupPath {
            return store.label(for: path)
        }
        return "Ungrouped"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("Edit Prompt")
                            .prompterFont(20)
                            .fontWeight(.semibold)
                        Button(action: onToggleProtected) {
                            HStack(spacing: 4) {
                                Image(systemName: "touchid")
                                    .font(.system(size: 12, weight: .semibold))
                                Text(isProtected ? "Protected" : "Open")
                                    .prompterFont(10)
                            }
                            .foregroundStyle(isProtected ? Color.red : Theme.textSecondary(scheme))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(isProtected ? Color.red.opacity(scheme == .dark ? 0.22 : 0.16) : Theme.card(scheme))
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .stroke(isProtected ? Color.red.opacity(0.7) : Theme.cardBorder(scheme), lineWidth: 1)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    Text("Large editor for fast iteration.")
                        .prompterFont(12)
                        .foregroundStyle(Theme.textSecondary(scheme))
                }
                Spacer()
                let totalSize = Int64(draft.body.utf8.count) + attachmentBytes
                SizeBadge(text: store.sizeLabel(bytes: totalSize))
                Button {
                    onSave()
                } label: {
                    Label("Save", systemImage: "tray.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isDirty)
                Button("Duplicate") {
                    let newID = store.createPrompt(
                        title: draft.title.isEmpty ? "New Prompt" : draft.title,
                        body: draft.body,
                        tagIDs: draft.tagIDs,
                        groupPath: draft.groupPath,
                        starColor: draft.starColor,
                        isProtected: draft.isProtected
                    )
                    store.saveRichText(id: newID, attributedText: richText)
                    openWindow(id: WindowID.editor, value: newID)
                }
                .buttonStyle(.bordered)
            }

            TextField("Title", text: $draft.title)
                .textFieldStyle(.roundedBorder)
                .prompterFont(14)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Menu {
                        Button("Ungrouped") {
                            draft.groupPath = nil
                        }
                        ForEach(store.groupSelections(includeAll: false, includeUngrouped: false)) { selection in
                            if case .path(let path) = selection {
                                Button(store.label(for: selection)) {
                                    draft.groupPath = path
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "tray.2")
                            Text(groupLabel)
                                .lineLimit(1)
                        }
                        .prompterFont(13)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Theme.card(scheme))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                                )
                        )
                    }
                    Spacer()
                    Text(store.updatedLabel(for: promptID) ?? "Not saved")
                        .prompterFont(11)
                        .foregroundStyle(Theme.textSecondary(scheme))
                        .lineLimit(1)
                        .layoutPriority(1)
                }

                TagEditorView(tagIDs: $draft.tagIDs)
            }

            HStack(alignment: .center, spacing: 10) {
                Text("Star")
                    .prompterFont(12)
                    .foregroundStyle(Theme.textSecondary(scheme))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(StarColor.allCases) { star in
                            StarChipView(color: star, isSelected: draft.starColor == star, showsLabel: false) {
                                if draft.starColor == star {
                                    draft.starColor = nil
                                } else {
                                    draft.starColor = star
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            RichTextEditor(attributedText: $richText, isEditable: true, onChange: onRichTextChange)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Theme.card(scheme))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                        )
                )
                .frame(minHeight: 320, maxHeight: .infinity)
                .layoutPriority(1)

            AttachmentEditorView(
                promptID: promptID,
                draftAttachments: $draftAttachments,
                removedAttachmentIDs: $removedAttachmentIDs
            )

        }
        .padding(20)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct SettingsSection<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let actionLabel: String?
    let onAction: (() -> Void)?
    let content: Content

    init(
        title: String,
        actionLabel: String? = nil,
        onAction: (() -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.actionLabel = actionLabel
        self.onAction = onAction
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(title)
                    .prompterFont(13)
                    .foregroundStyle(Theme.textSecondary(scheme))
                Spacer()
            if let actionLabel, let onAction {
                Button(actionLabel) {
                    onAction()
                }
                .buttonStyle(.bordered)
                .prompterFont(11)
            }
        }
        content
            .prompterFont(12)
    }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.card(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                )
        )
    }
}

struct SettingsView: View {
    @EnvironmentObject private var store: PromptStore
    @EnvironmentObject private var everywhereStore: EverywhereStore
    @EnvironmentObject private var logStore: AppLogStore
    @EnvironmentObject private var hotKeyCenter: HotKeyCenter
    @Environment(\.colorScheme) private var scheme
    @AppStorage("dockSide") private var dockSide: DockSide = .right
    @AppStorage("appearanceMode") private var appearanceMode: AppearanceMode = .system
    @AppStorage("followSpaces") private var followSpaces = false
    @AppStorage("darkGlowColor") private var darkGlowColor: DarkGlowColor = .ember
    @AppStorage("lightGlowColor") private var lightGlowColor: LightGlowColor = .peach
    @AppStorage("promptBackgroundOpacity") private var promptBackgroundOpacity: Double = 1.0
    @AppStorage("everywhereEnabled") private var everywhereEnabled = true
    @AppStorage("protectedAuthDurationMinutes") private var protectedAuthDurationMinutes: Int = 5
    @AppStorage("fontScale") private var fontScale: Double = 1.0
    @AppStorage("icloudSyncEnabled") private var icloudSyncEnabled = true
    @State private var isSyncingGlow = false
    @State private var showsResetAlert = false
    @State private var showsSyncRestartAlert = false
    @State private var hotKeyDraft = HotKeyPreferences.load()
    @State private var hotKeyApplied = HotKeyPreferences.load()
    @State private var blockedHotKeys: Set<HotKeySelection> = []
    @State private var showsHotKeyErrorAlert = false
    @State private var hotKeyErrorMessage = ""
    private let iCloudContainerIdentifier = "iCloud.jp.siainc.Prompter"

    private var logText: String {
        logStore.entries.map { logStore.line(for: $0) }.joined(separator: "\n")
    }

    private func resetAllSettings() {
        isSyncingGlow = true
        appearanceMode = .system
        darkGlowColor = .ember
        lightGlowColor = .peach
        isSyncingGlow = false
        dockSide = .right
        followSpaces = false
        promptBackgroundOpacity = 1.0
        fontScale = 1.0
        everywhereEnabled = true
        icloudSyncEnabled = true
        protectedAuthDurationMinutes = 5
        let defaultHotKey = HotKeyPreferences.defaultSelection
        blockedHotKeys.removeAll()
        let previousHotKey = hotKeyApplied
        let status = hotKeyCenter.apply(selection: defaultHotKey)
        if status == noErr {
            hotKeyDraft = defaultHotKey
            hotKeyApplied = defaultHotKey
            HotKeyPreferences.save(defaultHotKey)
        } else {
            blockedHotKeys.insert(defaultHotKey)
            hotKeyErrorMessage = "Failed to register hotkey. It may be used by another app. (error: \(status))"
            showsHotKeyErrorAlert = true
            hotKeyDraft = previousHotKey
            hotKeyApplied = previousHotKey
        }
    }

    private func resetTextSize() {
        fontScale = 1.0
    }

    private func resetPromptBackground() {
        promptBackgroundOpacity = 1.0
    }

    private func refreshHotKeyState() {
        let selection = HotKeyPreferences.load()
        hotKeyDraft = selection
        hotKeyApplied = selection
    }

    private func applyHotKey() {
        let status = hotKeyCenter.apply(selection: hotKeyDraft)
        if status == noErr {
            hotKeyApplied = hotKeyDraft
            HotKeyPreferences.save(hotKeyDraft)
        } else {
            blockedHotKeys.insert(hotKeyDraft)
            hotKeyErrorMessage = "Failed to register hotkey. It may be used by another app. (error: \(status))"
            showsHotKeyErrorAlert = true
            hotKeyDraft = hotKeyApplied
        }
    }

    private func modifierBinding(_ mask: Int) -> Binding<Bool> {
        Binding(
            get: { hotKeyDraft.modifiers & mask != 0 },
            set: { isOn in
                if isOn {
                    hotKeyDraft.modifiers |= mask
                } else {
                    hotKeyDraft.modifiers &= ~mask
                }
            }
        )
    }

    private func isHotKeyBlocked(keyCode: Int, modifiers: Int) -> Bool {
        blockedHotKeys.contains(HotKeySelection(keyCode: keyCode, modifiers: modifiers))
    }

    private func isKeyOptionBlocked(_ keyCode: Int) -> Bool {
        isHotKeyBlocked(keyCode: keyCode, modifiers: hotKeyDraft.modifiers)
    }

    private func isModifierToggleDisabled(_ mask: Int) -> Bool {
        let current = hotKeyDraft.modifiers
        let next = (current & mask == 0) ? (current | mask) : (current & ~mask)
        return isHotKeyBlocked(keyCode: hotKeyDraft.keyCode, modifiers: next)
    }

    private var isICloudSignedIn: Bool {
        FileManager.default.ubiquityIdentityToken != nil
    }

    private var generalTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsSection(title: "Appearance") {
                    Picker("Appearance", selection: $appearanceMode) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if appearanceMode != .dark {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Light Glow")
                                .prompterFont(12)
                                .foregroundStyle(Theme.textSecondary(scheme))
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 10) {
                                    ForEach(LightGlowColor.allCases) { option in
                                        GlowOptionButton(
                                            label: option.label,
                                            color: option.color,
                                            previewScheme: .light,
                                            isSelected: option == lightGlowColor
                                        ) {
                                            lightGlowColor = option
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }

                    if appearanceMode != .light {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Dark Glow")
                                .prompterFont(12)
                                .foregroundStyle(Theme.textSecondary(scheme))
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 10) {
                                    ForEach(DarkGlowColor.allCases) { option in
                                        GlowOptionButton(
                                            label: option.label,
                                            color: option.color,
                                            previewScheme: .dark,
                                            isSelected: option == darkGlowColor
                                        ) {
                                            darkGlowColor = option
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }

                SettingsSection(title: "Layout") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Dock Side")
                            .prompterFont(12)
                            .foregroundStyle(Theme.textSecondary(scheme))
                        Picker("Dock Side", selection: $dockSide) {
                            ForEach(DockSide.allCases) { side in
                                Text(side.label).tag(side)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Spaces")
                            .prompterFont(12)
                            .foregroundStyle(Theme.textSecondary(scheme))
                        Toggle("Follow Spaces", isOn: $followSpaces)
                            .toggleStyle(.switch)
                        Text("Keep Prompter windows visible when switching Spaces.")
                            .prompterFont(11)
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                }

                SettingsSection(title: "Text & Background") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text("Text Size")
                                .prompterFont(12)
                                .foregroundStyle(Theme.textSecondary(scheme))
                            Spacer()
                            Button("Reset") {
                                resetTextSize()
                            }
                            .buttonStyle(.bordered)
                            .prompterFont(11)
                        }
                        HStack(spacing: 12) {
                            Slider(value: $fontScale, in: 0.85...1.3, step: 0.05)
                            Text("\(Int(fontScale * 100))%")
                                .prompterFont(11)
                                .foregroundStyle(Theme.textSecondary(scheme))
                                .frame(width: 44, alignment: .trailing)
                        }
                        Text("Scale all UI text.")
                            .prompterFont(11)
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text("Prompt Background")
                                .prompterFont(12)
                                .foregroundStyle(Theme.textSecondary(scheme))
                            Spacer()
                            Button("Reset") {
                                resetPromptBackground()
                            }
                            .buttonStyle(.bordered)
                            .prompterFont(11)
                        }
                        HStack(spacing: 12) {
                            Slider(value: $promptBackgroundOpacity, in: 0.5...1.0)
                            Text("\(Int(promptBackgroundOpacity * 100))%")
                                .prompterFont(11)
                                .foregroundStyle(Theme.textSecondary(scheme))
                                .frame(width: 44, alignment: .trailing)
                        }
                        Text("Adjust prompt window background transparency.")
                            .prompterFont(11)
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var hotkeyTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsSection(title: "Hotkey", actionLabel: "Apply", onAction: applyHotKey) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Toggle("Command", isOn: modifierBinding(Int(cmdKey)))
                                .disabled(isModifierToggleDisabled(Int(cmdKey)))
                            Toggle("Option", isOn: modifierBinding(Int(optionKey)))
                                .disabled(isModifierToggleDisabled(Int(optionKey)))
                            Toggle("Shift", isOn: modifierBinding(Int(shiftKey)))
                                .disabled(isModifierToggleDisabled(Int(shiftKey)))
                            Toggle("Control", isOn: modifierBinding(Int(controlKey)))
                                .disabled(isModifierToggleDisabled(Int(controlKey)))
                        }
                        .toggleStyle(.switch)

                        HStack(spacing: 8) {
                            Text("Key")
                                .prompterFont(12)
                                .foregroundStyle(Theme.textSecondary(scheme))
                            Picker("Key", selection: $hotKeyDraft.keyCode) {
                                ForEach(hotKeyKeyOptions) { option in
                                    Text(option.label)
                                        .tag(option.keyCode)
                                        .disabled(isKeyOptionBlocked(option.keyCode))
                                }
                            }
                            .pickerStyle(.menu)
                        }

                        Text("Active: \(hotKeyDisplayString(for: hotKeyApplied))")
                            .prompterFont(12)
                            .foregroundStyle(Theme.textSecondary(scheme))
                        if hotKeyDraft != hotKeyApplied {
                            Text("Pending: \(hotKeyDisplayString(for: hotKeyDraft))")
                                .prompterFont(12)
                                .foregroundStyle(Theme.textSecondary(scheme))
                        }
                        Text("Changes apply when you press Apply.")
                            .prompterFont(11)
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var securityTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsSection(title: "Security") {
                    Toggle(
                        "Require authentication every time",
                        isOn: Binding(
                            get: { protectedAuthDurationMinutes == 0 },
                            set: { newValue in
                                protectedAuthDurationMinutes = newValue ? 0 : max(protectedAuthDurationMinutes, 5)
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    if protectedAuthDurationMinutes > 0 {
                        HStack(spacing: 12) {
                            Stepper(value: $protectedAuthDurationMinutes, in: 1...60, step: 1) {
                                Text("Keep unlocked for \(protectedAuthDurationMinutes) min")
                                    .prompterFont(12)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var syncTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsSection(title: "Everywhere") {
                    Toggle("Show Everywhere section", isOn: $everywhereEnabled)
                        .toggleStyle(.switch)
                    HStack(spacing: 8) {
                        Button("Restore Defaults") {
                            everywhereStore.restoreDefaults()
                        }
                        .buttonStyle(.bordered)
                        Text("Not synced with iCloud.")
                            .prompterFont(11)
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                }

                SettingsSection(title: "iCloud Sync") {
                    Toggle("Enable iCloud sync", isOn: $icloudSyncEnabled)
                        .toggleStyle(.switch)
                    Text("Requires app restart to apply.")
                        .prompterFont(11)
                        .foregroundStyle(Theme.textSecondary(scheme))
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Status")
                                .prompterFont(12)
                                .foregroundStyle(Theme.textSecondary(scheme))
                            Spacer()
                            Text(isICloudSignedIn ? "Signed In" : "Not Signed In")
                                .prompterFont(12)
                        }
                        HStack {
                            Text("Apple ID (iCloud)")
                                .prompterFont(12)
                                .foregroundStyle(Theme.textSecondary(scheme))
                            Spacer()
                            Text("Not available")
                                .prompterFont(12)
                        }
                        HStack {
                            Text("Container")
                                .prompterFont(12)
                                .foregroundStyle(Theme.textSecondary(scheme))
                            Spacer()
                            Text(iCloudContainerIdentifier)
                                .prompterFont(11)
                                .foregroundStyle(Theme.textSecondary(scheme))
                        }
                        HStack {
                            Text("Scope")
                                .prompterFont(12)
                                .foregroundStyle(Theme.textSecondary(scheme))
                            Spacer()
                            Text("Private")
                                .prompterFont(12)
                        }
                        Text("Note: Apple ID email is not accessible to apps. Check System Settings > Apple ID.")
                            .prompterFont(11)
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var debugTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsSection(title: "Debug") {
                    Button(role: .destructive) {
                        showsResetAlert = true
                    } label: {
                        Text("Delete All Saved Data")
                    }
                    .buttonStyle(.bordered)
                    Text("Remove all prompts, groups, and tags.")
                        .prompterFont(11)
                        .foregroundStyle(Theme.textSecondary(scheme))
                }

                SettingsSection(title: "Logs", actionLabel: "Clear", onAction: { logStore.clear() }) {
                    ScrollView {
                        Text(logText.isEmpty ? "No logs." : logText)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary(scheme))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(.vertical, 6)
                    }
                    .frame(maxHeight: 220)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var body: some View {
        ZStack {
            BackgroundView()
            VStack(alignment: .leading, spacing: 16) {
                Text("Settings")
                    .prompterFont(20)
                    .fontWeight(.semibold)
                HStack(spacing: 8) {
                    Button("Reset All Settings") {
                        resetAllSettings()
                    }
                    .buttonStyle(.bordered)
                }
                .prompterFont(12)
                TabView {
                    generalTab
                        .tabItem { Text("General") }
                    hotkeyTab
                        .tabItem { Text("Hotkey") }
                    securityTab
                        .tabItem { Text("Security") }
                    syncTab
                        .tabItem { Text("Sync") }
                    debugTab
                        .tabItem { Text("Debug") }
                }
            }
            .padding(20)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Theme.panel(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Theme.cardBorder(scheme), lineWidth: 1)
                    )
            )
            .padding(16)
        }
        .overlay(WindowBehaviorAccessor(followSpaces: followSpaces).frame(width: 0, height: 0))
        .overlay(SettingsWindowAccessor().frame(width: 0, height: 0))
        .onAppear {
            refreshHotKeyState()
        }
        .frame(
            minWidth: WindowSizing.settings.width,
            idealWidth: WindowSizing.settings.width,
            maxWidth: .infinity,
            minHeight: WindowSizing.settings.height,
            idealHeight: WindowSizing.settings.height,
            maxHeight: .infinity
        )
        .preferredColorScheme(appearanceMode.colorScheme)
        .alert("Delete All Data", isPresented: $showsResetAlert) {
            Button("Delete", role: .destructive) {
                store.clearAllData()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will delete all saved prompts, groups, and tags.")
        }
        .alert("Restart Required", isPresented: $showsSyncRestartAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Please restart Prompter to apply iCloud sync changes.")
        }
        .alert("Hotkey Unavailable", isPresented: $showsHotKeyErrorAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(hotKeyErrorMessage)
        }
        .onChange(of: appearanceMode) { oldValue, newValue in
            guard newValue == .system, !isSyncingGlow else { return }
            isSyncingGlow = true
            switch oldValue {
            case .light:
                darkGlowColor = lightGlowColor.darkEquivalent
            case .dark:
                lightGlowColor = darkGlowColor.lightEquivalent
            case .system:
                break
            }
            isSyncingGlow = false
        }
        .onChange(of: icloudSyncEnabled) { _, _ in
            showsSyncRestartAlert = true
        }
    }
}

struct WindowBehaviorAccessor: NSViewRepresentable {
    var followSpaces: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            updateWindow(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            updateWindow(nsView.window)
        }
    }

    private func updateWindow(_ window: NSWindow?) {
        guard let window else { return }
        var behavior = window.collectionBehavior
        if followSpaces {
            behavior.insert(.canJoinAllSpaces)
            behavior.insert(.fullScreenAuxiliary)
        } else {
            behavior.remove(.canJoinAllSpaces)
            behavior.remove(.fullScreenAuxiliary)
        }
        window.collectionBehavior = behavior
    }
}

struct WindowCloseConfirmationAccessor: NSViewRepresentable {
    let shouldConfirm: () -> Bool
    let onSave: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(shouldConfirm: shouldConfirm, onSave: onSave)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                context.coordinator.attach(to: window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(shouldConfirm: shouldConfirm, onSave: onSave)
        DispatchQueue.main.async {
            if let window = nsView.window {
                context.coordinator.attach(to: window)
            }
        }
    }

    final class Coordinator: NSObject, NSWindowDelegate {
        private var shouldConfirm: () -> Bool
        private var onSave: () -> Void
        private weak var window: NSWindow?
        private weak var priorDelegate: NSWindowDelegate?
        private var isHandlingClose = false

        init(shouldConfirm: @escaping () -> Bool, onSave: @escaping () -> Void) {
            self.shouldConfirm = shouldConfirm
            self.onSave = onSave
        }

        func update(shouldConfirm: @escaping () -> Bool, onSave: @escaping () -> Void) {
            self.shouldConfirm = shouldConfirm
            self.onSave = onSave
        }

        func attach(to window: NSWindow) {
            if self.window !== window {
                priorDelegate = window.delegate
                window.delegate = self
                self.window = window
            }
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if let priorDelegate, priorDelegate !== self,
               let prior = priorDelegate.windowShouldClose?(sender), !prior {
                return false
            }
            guard shouldConfirm() else { return true }
            guard !isHandlingClose else { return true }
            isHandlingClose = true
            let alert = NSAlert()
            alert.messageText = "Discard changes?"
            alert.informativeText = "You have unsaved changes. Save before closing?"
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Discard")
            alert.addButton(withTitle: "Cancel")
            let response = alert.runModal()
            isHandlingClose = false
            switch response {
            case .alertFirstButtonReturn:
                onSave()
                return true
            case .alertSecondButtonReturn:
                return true
            default:
                return false
            }
        }

        func windowWillClose(_ notification: Notification) {
            priorDelegate?.windowWillClose?(notification)
        }
    }
}

struct SettingsWindowAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            configureSettingsWindow(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            configureSettingsWindow(nsView.window)
        }
    }
}

struct EditorWindowAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            configureEditorWindow(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            configureEditorWindow(nsView.window)
        }
    }
}

struct WindowTitleAccessor: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            view.window?.title = title
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            nsView.window?.title = title
        }
    }
}

private func configurePromptWindow(_ window: NSWindow, dockSide: DockSide) {
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    if dockSide == .floating {
        window.isMovableByWindowBackground = true
        window.isMovable = true
    } else {
        window.isMovableByWindowBackground = false
        window.isMovable = false
    }
    window.isOpaque = false
    window.backgroundColor = .clear
    window.standardWindowButton(.closeButton)?.isHidden = true
    window.standardWindowButton(.miniaturizeButton)?.isHidden = true
    window.standardWindowButton(.zoomButton)?.isHidden = true
    window.toolbar = nil
    window.styleMask.insert(.fullSizeContentView)
    window.styleMask.remove(.closable)
    window.styleMask.remove(.miniaturizable)
    window.styleMask.remove(.fullScreen)
}

private func configureSettingsWindow(_ window: NSWindow?) {
    guard let window else { return }
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isMovableByWindowBackground = true
    window.styleMask.insert(.titled)
    window.styleMask.insert(.closable)
    window.styleMask.insert(.miniaturizable)
    window.styleMask.insert(.resizable)
}

private func configureEditorWindow(_ window: NSWindow?) {
    guard let window else { return }
    window.minSize = WindowSizing.editor
}

private func debugLog(_ message: String) {
    print("[Prompter] \(message)")
}

private func promptIDProvider(_ id: UUID) -> NSItemProvider {
    let provider = NSItemProvider()
    let data = id.uuidString.data(using: .utf8)
    provider.registerDataRepresentation(forTypeIdentifier: UTType.promptID.identifier, visibility: .all) { completion in
        completion(data, nil)
        return nil
    }
    return provider
}

private func tagIDProvider(_ id: UUID) -> NSItemProvider {
    let provider = NSItemProvider()
    let data = id.uuidString.data(using: .utf8)
    provider.registerDataRepresentation(forTypeIdentifier: UTType.tagID.identifier, visibility: .all) { completion in
        completion(data, nil)
        return nil
    }
    return provider
}

private func groupIDProvider(_ id: UUID) -> NSItemProvider {
    let provider = NSItemProvider()
    let data = id.uuidString.data(using: .utf8)
    provider.registerDataRepresentation(forTypeIdentifier: UTType.groupID.identifier, visibility: .all) { completion in
        completion(data, nil)
        return nil
    }
    return provider
}

private func requestDeviceOwnerAuthentication(reason: String, completion: @escaping (Bool) -> Void) {
    let context = LAContext()
    var error: NSError?
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
        completion(false)
        return
    }
    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
        DispatchQueue.main.async {
            completion(success)
        }
    }
}

extension UTType {
    static let promptID = UTType(exportedAs: "com.siainc.prompter.prompt-id")
    static let groupID = UTType(exportedAs: "com.siainc.prompter.group-id")
    static let tagID = UTType(exportedAs: "com.siainc.prompter.tag-id")
}

extension String {
    var fourCharCode: FourCharCode {
        var result: FourCharCode = 0
        for char in utf8.prefix(4) {
            result = (result << 8) + FourCharCode(char)
        }
        return result
    }
}

#Preview {
    let persistence = PersistenceController(inMemory: true)
    PromptWindowView()
        .environmentObject(PromptStore(context: persistence.container.viewContext))
        .environmentObject(WindowRegistry())
        .environment(\.managedObjectContext, persistence.container.viewContext)
}
