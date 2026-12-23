import Foundation
import YIClassCore

struct ConversationSummary: ArchiveSummaryItem {
    var id: UUID
    var title: String
    var date: Date
}

struct RevisionSummary: ArchiveSummaryItem {
    var id: UUID
    var title: String
    var date: Date
}

struct AssistantArchiveIndex: ArchiveIndexContainer {
    var conversations: [ConversationSummary] = []
    var revisions: [RevisionSummary] = []

    init(conversations: [ConversationSummary] = [], revisions: [RevisionSummary] = []) {
        self.conversations = conversations
        self.revisions = revisions
    }
}

struct ConversationRecord: ArchiveRecordItem {
    var id: UUID
    var title: String
    var date: Date
    var messages: [ChatMessage]
    var modelHistory: [ChatMessage]
    var importing: Bool
    var importTable: Timetable?

    var summary: ConversationSummary {
        ConversationSummary(id: id, title: title, date: date)
    }
}

struct LibraryRevision: ArchiveRecordItem {
    var id = UUID()
    var date = Date()
    var title: String
    var data: AppData

    var summary: RevisionSummary {
        RevisionSummary(id: id, title: title, date: date)
    }
}

struct AssistantArchive: LegacyArchiveContainer {
    var conversations: [ConversationRecord] = []
    var revisions: [LibraryRevision] = []
}

