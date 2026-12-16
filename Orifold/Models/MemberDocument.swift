import Foundation

struct MemberDocument: Codable, Identifiable {
    var id: UUID = UUID()
    var displayName: String
    var sourcePDFRef: String
    var pageRefs: [UUID] = []
    // Keep only the format when page removal invalidates the original bytes.
    // Older workspaces decode this field as nil.
    var discardedSourceFormat: SourceDocumentFormat?
}
