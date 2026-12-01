//
//  PenpalDocumentImport.swift
//  penpal
//
//  Shared routing and safe security-scoped staging for incoming URLs:
//  - `penpal://tour` & `penpal://workspace` deep links
//  - `.penpalbackup` notebook backup archives opened from Files / AirDrop
//  - `.penpalglyphs` trained handwriting banks opened from Files / AirDrop
//

import Foundation

nonisolated enum PenpalIncomingURL: Equatable, Sendable {
    case tour
    case workspace
    case notebookBackup(URL)
    case glyphBank(URL)
    case unsupported
}

nonisolated enum PenpalDocumentImport {

    static let notebookBackupExtension = "penpalbackup"
    static let glyphBankExtension = "penpalglyphs"

    /// Classifies an incoming `onOpenURL` payload so `ContentView` can open
    /// deep links and registered document types consistently.
    static func classify(_ url: URL) -> PenpalIncomingURL {
        if url.scheme?.lowercased() == "penpal" {
            switch url.host?.lowercased() {
            case "tour":      return .tour
            case "workspace": return .workspace
            default:          return .unsupported
            }
        }
        guard url.isFileURL else { return .unsupported }
        let ext = url.pathExtension.lowercased()
        if ext == notebookBackupExtension {
            return .notebookBackup(url)
        }
        if ext == glyphBankExtension {
            return .glyphBank(url)
        }
        return .unsupported
    }

    /// Copies a security-scoped picker or Files URL into temporary storage so
    /// asynchronous confirmation dialogs never race scope revocation.
    static func stagingCopy(of url: URL, defaultExtension: String = glyphBankExtension) throws -> URL {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.isEmpty ? defaultExtension : url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        let safeStem = stem.isEmpty ? "PenpalImport" : stem
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safeStem)-\(UUID().uuidString.prefix(8)).\(ext)")
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: url, to: dest)
        return dest
    }

    /// Human-readable restore summary shared between Settings and Files opening.
    static func formatRestoreSummary(_ summary: NotebookBackupRestoreSummary) -> String {
        var message = "Restored \(summary.importedNotes) note"
            + (summary.importedNotes == 1 ? "" : "s")
        if summary.importedFolders > 0 {
            message += " and \(summary.importedFolders) folder"
                + (summary.importedFolders == 1 ? "" : "s")
        }
        if summary.skippedExistingNotes > 0 {
            message += ". \(summary.skippedExistingNotes) existing note"
                + (summary.skippedExistingNotes == 1 ? " was" : "s were") + " kept"
        }
        if summary.skippedMissingAttachments > 0 {
            message += ". \(summary.skippedMissingAttachments) missing attachment"
                + (summary.skippedMissingAttachments == 1 ? " was" : "s were") + " skipped"
        }
        return message + "."
    }
}
