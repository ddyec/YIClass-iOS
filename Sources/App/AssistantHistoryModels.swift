import Foundation
import YIClassCore

struct ConversationRecord: Codable, Identifiable, Sendable {
    var id: UUID
    var title: String
    var date: Date
    var messages: [ChatMessage]
    var modelHistory: [ChatMessage]
    var importing: Bool
    var importTable: Timetable?
    var hasUntrustedAttachment: Bool

    init(
        id: UUID,
        title: String,
        date: Date,
        messages: [ChatMessage],
        modelHistory: [ChatMessage],
        importing: Bool,
        importTable: Timetable?,
        hasUntrustedAttachment: Bool = false
    ) {
        self.id = id
        self.title = title
        self.date = date
        self.messages = messages
        self.modelHistory = modelHistory
        self.importing = importing
        self.importTable = importTable
        self.hasUntrustedAttachment = hasUntrustedAttachment
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, date, messages, modelHistory, importing, importTable, hasUntrustedAttachment
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        date = try container.decode(Date.self, forKey: .date)
        messages = try container.decode([ChatMessage].self, forKey: .messages)
        modelHistory = try container.decode([ChatMessage].self, forKey: .modelHistory)
        importing = try container.decode(Bool.self, forKey: .importing)
        importTable = try container.decodeIfPresent(Timetable.self, forKey: .importTable)
        hasUntrustedAttachment = try container.decodeIfPresent(Bool.self, forKey: .hasUntrustedAttachment) ?? false
    }
}
struct LibraryRevision: Codable, Identifiable, Sendable {
    var id = UUID()
    var date = Date()
    var title: String
    var data: AppData
}
struct AssistantArchive: Codable, Sendable {
    var conversations: [ConversationRecord] = []
    var revisions: [LibraryRevision] = []
}

