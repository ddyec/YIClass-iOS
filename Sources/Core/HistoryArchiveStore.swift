import Foundation

public protocol ArchiveSummaryItem: Codable, Identifiable, Equatable, Sendable where ID == UUID {
    var id: UUID { get }
    var title: String { get }
    var date: Date { get }
}

public protocol ArchiveRecordItem: Codable, Identifiable, Sendable where ID == UUID {
    associatedtype Summary: ArchiveSummaryItem
    var id: UUID { get }
    var summary: Summary { get }
}

public protocol ArchiveIndexContainer: Codable, Equatable, Sendable {
    associatedtype ConversationSummaryType: ArchiveSummaryItem
    associatedtype RevisionSummaryType: ArchiveSummaryItem
    var conversations: [ConversationSummaryType] { get set }
    var revisions: [RevisionSummaryType] { get set }
    init(conversations: [ConversationSummaryType], revisions: [RevisionSummaryType])
}

public protocol LegacyArchiveContainer: Codable, Sendable {
    associatedtype ConversationType: ArchiveRecordItem
    associatedtype RevisionType: ArchiveRecordItem
    var conversations: [ConversationType] { get }
    var revisions: [RevisionType] { get }
}

public struct ArchiveFileIO: Sendable {
    public var fileExists: @Sendable (URL) -> Bool
    public var read: @Sendable (URL) throws -> Data
    public var write: @Sendable (Data, URL) throws -> Void
    public var copy: @Sendable (URL, URL) throws -> Void
    public var remove: @Sendable (URL) throws -> Void
    public var createDirectory: @Sendable (URL) throws -> Void

    public init(
        fileExists: @escaping @Sendable (URL) -> Bool,
        read: @escaping @Sendable (URL) throws -> Data,
        write: @escaping @Sendable (Data, URL) throws -> Void,
        copy: @escaping @Sendable (URL, URL) throws -> Void,
        remove: @escaping @Sendable (URL) throws -> Void,
        createDirectory: @escaping @Sendable (URL) throws -> Void
    ) {
        self.fileExists = fileExists
        self.read = read
        self.write = write
        self.copy = copy
        self.remove = remove
        self.createDirectory = createDirectory
    }

    public static let live = ArchiveFileIO(
        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
        read: { try Data(contentsOf: $0) },
        write: { data, url in
            #if os(Linux)
            try data.write(to: url, options: [.atomic])
            #else
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            #endif
        },
        copy: { try FileManager.default.copyItem(at: $0, to: $1) },
        remove: { try FileManager.default.removeItem(at: $0) },
        createDirectory: { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true) }
    )
}

public struct ArchiveIndexLoadResult<Index: ArchiveIndexContainer>: Sendable {
    public var index: Index
    public var issue: String?
    public var didLoad: Bool

    public init(index: Index, issue: String? = nil, didLoad: Bool = true) {
        self.index = index
        self.issue = issue
        self.didLoad = didLoad
    }
}

public actor HistoryArchiveStore<
    Index: ArchiveIndexContainer,
    Legacy: LegacyArchiveContainer,
    Conversation: ArchiveRecordItem,
    Revision: ArchiveRecordItem
> where
    Legacy.ConversationType == Conversation,
    Legacy.RevisionType == Revision,
    Index.ConversationSummaryType == Conversation.Summary,
    Index.RevisionSummaryType == Revision.Summary
{
    public static var maxConversations: Int { 20 }
    public static var maxRevisions: Int { 30 }

    public let libraryFile: URL
    public let historyDirectory: URL
    public let indexFile: URL
    public let conversationsDirectory: URL
    public let revisionsDirectory: URL
    public let legacyHistoryFile: URL

    private let io: ArchiveFileIO
    private var loaded = false
    private var index = Index(conversations: [], revisions: [])
    private var issue: String?
    private var legacyDamagedPendingRemoval = false

    public init(libraryFile: URL, io: ArchiveFileIO = .live) {
        self.libraryFile = libraryFile
        let root = libraryFile.deletingLastPathComponent()
        self.historyDirectory = root.appendingPathComponent("\(libraryFile.lastPathComponent).history", isDirectory: true)
        self.indexFile = historyDirectory.appendingPathComponent("index.json", isDirectory: false)
        self.conversationsDirectory = historyDirectory.appendingPathComponent("conversations", isDirectory: true)
        self.revisionsDirectory = historyDirectory.appendingPathComponent("revisions", isDirectory: true)
        self.legacyHistoryFile = libraryFile.appendingPathExtension("history.json")
        self.io = io
    }

    public func conversationFile(for id: UUID) -> URL {
        conversationsDirectory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    public func revisionFile(for id: UUID) -> URL {
        revisionsDirectory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    public func acknowledgeIssue() {
        issue = nil
    }

    public func loadIndexIfNeeded() -> ArchiveIndexLoadResult<Index> {
        switch loadIndexInternal() {
        case .success(let result):
            return result
        case .failure(let failure):
            return ArchiveIndexLoadResult(
                index: Index(conversations: [], revisions: []),
                issue: failure.userMessage,
                didLoad: false
            )
        }
    }

    public func saveRevision(_ revision: Revision) throws -> ArchiveIndexLoadResult<Index> {
        try ensureLoaded()
        try io.createDirectory(revisionsDirectory)
        let recordData = try JSONCoding.compactEncoder().encode(revision)
        try io.write(recordData, revisionFile(for: revision.id))

        var updated = index
        updated.revisions.removeAll { $0.id == revision.id }
        updated.revisions.insert(revision.summary, at: 0)
        let evicted = updated.revisions.count > Self.maxRevisions ? Array(updated.revisions.dropFirst(Self.maxRevisions)) : []
        updated.revisions = Array(updated.revisions.prefix(Self.maxRevisions))

        try writeIndex(updated)
        for old in evicted {
            try? io.remove(revisionFile(for: old.id))
        }
        index = updated
        return ArchiveIndexLoadResult(index: updated, issue: issue, didLoad: true)
    }

    public func saveConversation(_ conversation: Conversation) throws -> ArchiveIndexLoadResult<Index> {
        try ensureLoaded()
        try io.createDirectory(conversationsDirectory)
        let recordData = try JSONCoding.compactEncoder().encode(conversation)
        try io.write(recordData, conversationFile(for: conversation.id))

        var updated = index
        updated.conversations.removeAll { $0.id == conversation.id }
        updated.conversations.insert(conversation.summary, at: 0)
        let evicted = updated.conversations.count > Self.maxConversations ? Array(updated.conversations.dropFirst(Self.maxConversations)) : []
        updated.conversations = Array(updated.conversations.prefix(Self.maxConversations))

        try writeIndex(updated)
        for old in evicted {
            try? io.remove(conversationFile(for: old.id))
        }
        index = updated
        return ArchiveIndexLoadResult(index: updated, issue: issue, didLoad: true)
    }

    public func loadConversation(id: UUID) throws -> Conversation {
        try ensureLoaded()
        let url = conversationFile(for: id)
        guard io.fileExists(url) else {
            throw AppFailure("历史对话文件缺失，无法读取。")
        }
        let bytes: Data
        do {
            bytes = try io.read(url)
        } catch {
            throw AppFailure("历史对话文件暂时无法读取：\(error.localizedDescription)")
        }
        do {
            return try JSONCoding.decoder().decode(Conversation.self, from: bytes)
        } catch {
            throw AppFailure("历史对话文件已损坏，无法读取。")
        }
    }

    public func loadRevision(id: UUID) throws -> Revision {
        try ensureLoaded()
        let url = revisionFile(for: id)
        guard io.fileExists(url) else {
            throw AppFailure("恢复记录文件缺失，无法读取。")
        }
        let bytes: Data
        do {
            bytes = try io.read(url)
        } catch {
            throw AppFailure("恢复记录文件暂时无法读取：\(error.localizedDescription)")
        }
        do {
            return try JSONCoding.decoder().decode(Revision.self, from: bytes)
        } catch {
            throw AppFailure("恢复记录文件已损坏，无法读取。")
        }
    }

    private struct TransientLoadFailure: Error {
        let userMessage: String
    }

    private func ensureLoaded() throws {
        if case .failure(let failure) = loadIndexInternal() {
            throw AppFailure(failure.userMessage)
        }
    }

    private func loadIndexInternal() -> Result<ArchiveIndexLoadResult<Index>, TransientLoadFailure> {
        if loaded {
            return .success(ArchiveIndexLoadResult(index: index, issue: issue, didLoad: true))
        }

        if io.fileExists(indexFile) {
            let bytes: Data
            do {
                bytes = try io.read(indexFile)
            } catch {
                return .failure(TransientLoadFailure(userMessage: "历史记录暂时无法读取，原文件已保留：\(error.localizedDescription)"))
            }
            do {
                index = try JSONCoding.decoder().decode(Index.self, from: bytes)
                issue = nil
                loaded = true
                if io.fileExists(legacyHistoryFile) {
                    try? io.remove(legacyHistoryFile)
                }
                return .success(ArchiveIndexLoadResult(index: index, issue: nil, didLoad: true))
            } catch {
                guard preserveDamagedFileIfPresent(indexFile) else {
                    return .failure(TransientLoadFailure(userMessage: "历史记录已损坏且备份失败，原文件已保留。"))
                }
                index = Index(conversations: [], revisions: [])
                issue = "历史记录读取失败，原文件已保留备份。"
                loaded = true
                return .success(ArchiveIndexLoadResult(index: index, issue: issue, didLoad: true))
            }
        }

        if io.fileExists(legacyHistoryFile) {
            let legacyBytes: Data
            do {
                legacyBytes = try io.read(legacyHistoryFile)
            } catch {
                return .failure(TransientLoadFailure(userMessage: "历史记录暂时无法读取，原文件已保留：\(error.localizedDescription)"))
            }
            let legacy: Legacy
            do {
                legacy = try JSONCoding.decoder().decode(Legacy.self, from: legacyBytes)
            } catch {
                guard preserveDamagedFileIfPresent(legacyHistoryFile) else {
                    return .failure(TransientLoadFailure(userMessage: "历史记录已损坏且备份失败，原文件已保留。"))
                }
                legacyDamagedPendingRemoval = true
                index = Index(conversations: [], revisions: [])
                issue = "历史记录读取失败，原文件已保留备份。"
                loaded = true
                return .success(ArchiveIndexLoadResult(index: index, issue: issue, didLoad: true))
            }
            do {
                let migrated = try migrateLegacyArchive(legacy)
                index = migrated
                issue = nil
                loaded = true
                return .success(ArchiveIndexLoadResult(index: index, issue: nil, didLoad: true))
            } catch {
                return .failure(TransientLoadFailure(userMessage: "历史记录迁移失败，原文件已保留：\(error.localizedDescription)"))
            }
        }

        index = Index(conversations: [], revisions: [])
        issue = nil
        loaded = true
        return .success(ArchiveIndexLoadResult(index: index, issue: nil, didLoad: true))
    }

    private func migrateLegacyArchive(_ legacy: Legacy) throws -> Index {
        let conversations = Array(legacy.conversations.prefix(Self.maxConversations))
        let revisions = Array(legacy.revisions.prefix(Self.maxRevisions))

        try io.createDirectory(conversationsDirectory)
        try io.createDirectory(revisionsDirectory)

        let encoder = JSONCoding.compactEncoder()
        for conversation in conversations {
            let bytes = try encoder.encode(conversation)
            try io.write(bytes, conversationFile(for: conversation.id))
        }
        for revision in revisions {
            let bytes = try encoder.encode(revision)
            try io.write(bytes, revisionFile(for: revision.id))
        }

        let migratedIndex = Index(
            conversations: conversations.map(\.summary),
            revisions: revisions.map(\.summary)
        )
        try writeIndex(migratedIndex)
        // Remove the legacy monolithic archive only after all per-record files and index.json are safely written.
        try? io.remove(legacyHistoryFile)
        return migratedIndex
    }

    private func writeIndex(_ next: Index) throws {
        try io.createDirectory(historyDirectory)
        let bytes = try JSONCoding.compactEncoder().encode(next)
        try io.write(bytes, indexFile)
        if legacyDamagedPendingRemoval {
            if !io.fileExists(legacyHistoryFile) {
                legacyDamagedPendingRemoval = false
            } else if (try? io.remove(legacyHistoryFile)) != nil {
                legacyDamagedPendingRemoval = false
            }
        }
    }

    private func preserveDamagedFileIfPresent(_ source: URL) -> Bool {
        guard io.fileExists(source) else { return true }
        let preserved = source.appendingPathExtension("damaged-\(UUID().uuidString)")
        do {
            try io.copy(source, preserved)
            return io.fileExists(preserved)
        } catch {
            return false
        }
    }
}

public struct ConversationSnapshotKey: Equatable, Sendable {
    private struct MessageSignature: Equatable, Sendable {
        let id: UUID
        let role: String
        let content: String
        let hasImages: Bool
        let hasFiles: Bool
        let toolCalls: [ChatToolCall]?
        let toolCallID: String?
    }

    public let id: UUID
    private let messages: [MessageSignature]
    private let modelHistory: [MessageSignature]
    private let importing: Bool
    private let importTable: Timetable?

    public init(
        id: UUID,
        messages: [ChatMessage],
        modelHistory: [ChatMessage],
        importing: Bool,
        importTable: Timetable?
    ) {
        self.id = id
        self.messages = messages.map {
            MessageSignature(id: $0.id, role: $0.role, content: $0.content, hasImages: !$0.images.isEmpty, hasFiles: !$0.files.isEmpty, toolCalls: $0.tool_calls, toolCallID: $0.tool_call_id)
        }
        self.modelHistory = modelHistory.map {
            MessageSignature(id: $0.id, role: $0.role, content: $0.content, hasImages: !$0.images.isEmpty, hasFiles: !$0.files.isEmpty, toolCalls: $0.tool_calls, toolCallID: $0.tool_call_id)
        }
        self.importing = importing
        self.importTable = importTable
    }
}
