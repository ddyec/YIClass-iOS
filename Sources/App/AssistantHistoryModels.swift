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

