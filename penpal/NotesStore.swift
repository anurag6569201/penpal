//
//  NotesStore.swift
//  penpal
//
//  Local Notes-style folders + notes. No iCloud — Documents folder only.
//

import Foundation
import Combine
import PencilKit
import SwiftUI
import UIKit

// MARK: - Models

// The model structs are nonisolated: they're pure value types that get
// JSON-encoded on a background queue (DebouncedSaver), so they must not
// inherit the project's default MainActor isolation.
nonisolated struct NoteFolder: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var parentID: UUID?
    var isExpanded: Bool
    var sortOrder: Int
    var systemKind: SystemFolderKind?
    /// Optional visual icon (SF Symbol name) for custom folders.
    var iconName: String?
    /// Optional color palette key ("teal", "indigo", "blue", "amber", "rose", "forest", "slate").
    var colorName: String?

    enum SystemFolderKind: String, Codable {
        case quickNotes
        case shared
        case allNotes
        case notes
        case recentlyDeleted
    }

    init(id: UUID = UUID(),
         name: String,
         parentID: UUID? = nil,
         isExpanded: Bool = true,
         sortOrder: Int = 0,
         systemKind: SystemFolderKind? = nil,
         iconName: String? = nil,
         colorName: String? = nil) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.isExpanded = isExpanded
        self.sortOrder = sortOrder
        self.systemKind = systemKind
        self.iconName = iconName
        self.colorName = colorName
    }

    static let paletteIcons: [(symbol: String, label: String)] = [
        ("folder", "Folder"),
        ("x.squareroot", "Maths"),
        ("function", "Calculus"),
        ("atom", "Science"),
        ("book.closed", "Study"),
        ("graduationcap", "Course"),
        ("lightbulb", "Ideas"),
        ("pencil.and.outline", "Sketches"),
        ("doc.text", "Notes"),
        ("star", "Favorites"),
        ("bookmark", "Reference"),
        ("checklist", "Tasks"),
    ]

    static let paletteColors: [(key: String, label: String, color: Color)] = [
        ("teal", "Teal", Pen.inkAccent),
        ("indigo", "Indigo", Color(light: Color(red: 0.28, green: 0.30, blue: 0.65),
                                   dark: Color(red: 0.56, green: 0.59, blue: 0.94))),
        ("blue", "Cobalt", Color(light: Color(red: 0.16, green: 0.44, blue: 0.72),
                                 dark: Color(red: 0.46, green: 0.72, blue: 0.96))),
        ("forest", "Forest", Pen.inkPositive),
        ("amber", "Amber", Pen.inkCaution),
        ("rose", "Terracotta", Color(light: Color(red: 0.72, green: 0.31, blue: 0.30),
                                     dark: Color(red: 0.90, green: 0.52, blue: 0.50))),
        ("slate", "Graphite", Color(light: Color(red: 0.34, green: 0.38, blue: 0.42),
                                    dark: Color(red: 0.65, green: 0.69, blue: 0.73))),
    ]

    var resolvedIconName: String {
        if let iconName, !iconName.isEmpty { return iconName }
        switch systemKind {
        case .allNotes: return "tray.full"
        case .recentlyDeleted: return "trash"
        case .notes, .quickNotes, .shared, .none: return "folder"
        }
    }

    var resolvedColor: Color {
        if let colorName,
           let match = Self.paletteColors.first(where: { $0.key == colorName }) {
            return match.color
        }
        return Pen.inkAccent
    }
}

nonisolated struct NoteAttachment: Identifiable, Codable, Hashable {
    var id: UUID
    var filename: String
    var createdAt: Date

    init(id: UUID = UUID(), filename: String, createdAt: Date = .now) {
        self.id = id
        self.filename = filename
        self.createdAt = createdAt
    }
}

/// A typed (font-style) Penpal message placed on the page — the user's typed
/// text or an AI reply rendered as a label. Persisted so chats survive
/// closing/reopening the note.
nonisolated struct TypedNoteText: Identifiable, Codable, Hashable {
    var id: UUID
    var text: String
    var x: CGFloat
    var y: CGFloat
    var xHeight: CGFloat
    var maxX: CGFloat
    var isUserMessage: Bool
    var createdAt: Date
    var fontName: String?
    var colorHex: String?

    init(id: UUID = UUID(),
         text: String,
         x: CGFloat,
         y: CGFloat,
         xHeight: CGFloat,
         maxX: CGFloat,
         isUserMessage: Bool,
         createdAt: Date = .now,
         fontName: String? = nil,
         colorHex: String? = nil) {
        self.id = id
        self.text = text
        self.x = x
        self.y = y
        self.xHeight = xHeight
        self.maxX = maxX
        self.isUserMessage = isUserMessage
        self.createdAt = createdAt
        self.fontName = fontName
        self.colorHex = colorHex
    }
}

/// One stroke of an AI reply, persisted exactly as the renderer drew it —
/// same geometry and pressure widths, so reloading a note reproduces the
/// reply pixel-for-pixel (no conversion to PencilKit ink, which renders
/// differently and would change the look after writing finished).
nonisolated struct PersistedInkStroke: Codable, Hashable {
    /// Interleaved x,y coordinates (CGPoint isn't Hashable).
    var pts: [CGFloat]
    var widths: [CGFloat]?
    var isDot: Bool
    var dotRadius: CGFloat

    init(from stroke: InkStroke) {
        pts = stroke.points.flatMap { [$0.x, $0.y] }
        widths = stroke.widths
        isDot = stroke.isDot
        dotRadius = stroke.dotRadius
    }

    var inkStroke: InkStroke {
        var points: [CGPoint] = []
        points.reserveCapacity(pts.count / 2)
        var i = 0
        while i + 1 < pts.count {
            points.append(CGPoint(x: pts[i], y: pts[i + 1]))
            i += 2
        }
        return InkStroke(points: points, isDot: isDot, dotRadius: dotRadius, widths: widths)
    }
}

/// A complete AI hand-written reply on a note page.
nonisolated struct ReplyInk: Identifiable, Codable, Hashable {
    var id: UUID
    var baseWidth: CGFloat
    var strokes: [PersistedInkStroke]
    var createdAt: Date

    init(id: UUID = UUID(),
         baseWidth: CGFloat,
         strokes: [PersistedInkStroke],
         createdAt: Date = .now) {
        self.id = id
        self.baseWidth = baseWidth
        self.strokes = strokes
        self.createdAt = createdAt
    }

    var bottomY: CGFloat {
        var bottom: CGFloat = 0
        for s in strokes {
            var i = 1
            while i < s.pts.count {
                bottom = max(bottom, s.pts[i])
                i += 2
            }
        }
        return bottom
    }

    /// Bounding box of the whole reply in page coordinates (for hit-testing).
    var boundingRect: CGRect {
        var minX = CGFloat.infinity, minY = CGFloat.infinity
        var maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
        for s in strokes {
            var i = 0
            while i + 1 < s.pts.count {
                minX = min(minX, s.pts[i]); maxX = max(maxX, s.pts[i])
                minY = min(minY, s.pts[i + 1]); maxY = max(maxY, s.pts[i + 1])
                i += 2
            }
        }
        guard minX <= maxX, minY <= maxY else { return .null }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// An embedded "coded" asset placed on an ink page — a live HTML/CSS/JS
/// block (a graph, a widget, anything the web can render). It sits *behind*
/// the ink so handwriting and Penpal replies annotate on top of it. In the
/// page's edit mode it can be moved, resized, edited and deleted; in normal
/// mode it has no border, background or shadow — it's just part of the page.
nonisolated enum PageBlockKind: String, Codable, Hashable {
    case code
    case interactive
    case mermaid
    case text
    case table
    case checklist
    case image
    case web
    /// A flexible media card: an uploaded image/video/audio, or an embedded
    /// URL (YouTube, a live image, a video/audio link, or any web link).
    case attachment
}

nonisolated struct PageBlock: Identifiable, Codable, Hashable {
    var id: UUID
    var html: String
    /// Optional for backward compatibility. Legacy blocks infer their kind
    /// from their HTML and become explicitly typed the next time they change.
    var kind: PageBlockKind?
    /// Geometry in canvas *content* coordinates (same space as ink strokes).
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat
    var createdAt: Date
    /// Browser authority belongs to this block only. Missing metadata means
    /// the legacy offline runtime with no grants.
    var runtime: InteractiveRuntimeMetadata?

    init(id: UUID = UUID(),
         html: String,
         kind: PageBlockKind? = .code,
         x: CGFloat,
         y: CGFloat,
         width: CGFloat,
         height: CGFloat,
         runtime: InteractiveRuntimeMetadata? = nil,
         createdAt: Date = .now) {
        self.id = id
        self.html = html
        self.kind = kind
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.runtime = runtime
        self.createdAt = createdAt
    }

    var frame: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    var resolvedKind: PageBlockKind {
        if let kind { return kind }
        let source = html.lowercased()
        if source.contains("data-penpal-kind=\"interactive\"") {
            return .interactive
        }
        if source.contains("data-penpal-kind=\"attachment\"") {
            return .attachment
        }
        if source.contains("data-penpal-kind=\"table\"") || source.contains("<table") {
            return .table
        }
        if source.contains("data-penpal-kind=\"checklist\"") || source.contains("type=\"checkbox\"") {
            return .checklist
        }
        if source.contains("data-penpal-kind=\"mermaid\"") || source.contains("class=\"mermaid\"") {
            return .mermaid
        }
        if source.contains("data:image/") { return .image }
        if source.contains("data-penpal-kind=\"text\"") { return .text }
        return .code
    }
}

/// Source compatibility while the rest of the editor transitions from the
/// original code-only name to the typed page-block model.
typealias CodeBlock = PageBlock

/// What kind of paper a note is. `.ink` is the classic PencilKit canvas;
/// `.coded` renders the note's HTML in a web view — the page IS the paper.
nonisolated enum NoteKind: String, Codable, Hashable {
    case ink
    case coded
}

nonisolated struct Note: Identifiable, Codable, Hashable {
    var id: UUID
    var folderID: UUID
    var title: String
    var body: String
    var drawingData: Data
    /// Stable canvas width; absent on notes created before proportional layout.
    var paperWidth: CGFloat?
    var attachments: [NoteAttachment]
    /// Typed Penpal chat texts placed on the page (optional for backward
    /// compatibility with notes saved before this existed).
    var typedTexts: [TypedNoteText]?
    /// AI hand-written replies, stored as renderer strokes (optional for
    /// backward compatibility).
    var replyInks: [ReplyInk]?
    /// Embedded coded assets (graphs/widgets) placed on an ink page, behind
    /// the ink (optional for backward compatibility).
    var codeBlocks: [CodeBlock]?
    /// Paper kind (optional for backward compatibility — nil means .ink).
    var kind: NoteKind?
    /// Source of a coded paper (HTML/CSS/JS). Only used when kind == .coded.
    var htmlContent: String?
    var createdAt: Date
    var modifiedAt: Date
    var deletedAt: Date?
    /// Optional for backward compatibility with local libraries written before
    /// PEN-46. Tags are notebook metadata, not hidden text inserted onto paper.
    var tags: [String]?
    /// Optional for the same migration reason. Pinned notes remain in their
    /// folders; pinning changes retrieval, never ownership.
    var isPinned: Bool?
    /// PEN-18 — text of Penpal's written replies, kept for search.
    /// The reply is known as text before it is drawn, so indexing it is free.
    /// Optional for backward compatibility with notes saved before this.
    var replyTranscript: [String]?
    /// A local Vision transcript of the user's ink. This is an index for
    /// search and accessibility, never a replacement for the original strokes.
    /// Optional so pre-existing note libraries migrate without a rewrite.
    var handwritingTranscript: String?

    init(id: UUID = UUID(),
         folderID: UUID,
         title: String = "",
         body: String = "",
         drawingData: Data = Data(),
         paperWidth: CGFloat? = nil,
         attachments: [NoteAttachment] = [],
         typedTexts: [TypedNoteText]? = nil,
         replyInks: [ReplyInk]? = nil,
         codeBlocks: [CodeBlock]? = nil,
         kind: NoteKind? = nil,
         htmlContent: String? = nil,
         createdAt: Date = .now,
         modifiedAt: Date = .now,
         deletedAt: Date? = nil,
         tags: [String]? = nil,
         isPinned: Bool? = nil,
         handwritingTranscript: String? = nil) {
        self.id = id
        self.folderID = folderID
        self.title = title
        self.body = body
        self.drawingData = drawingData
        self.paperWidth = paperWidth
        self.attachments = attachments
        self.typedTexts = typedTexts
        self.replyInks = replyInks
        self.codeBlocks = codeBlocks
        self.kind = kind
        self.htmlContent = htmlContent
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.deletedAt = deletedAt
        self.tags = tags
        self.isPinned = isPinned
        self.handwritingTranscript = handwritingTranscript
    }

    /// Legacy notes have no recorded viewport width. Include every saved
    /// content type when choosing a page wide enough to preserve their layout.
    var resolvedPaperWidth: CGFloat {
        if let paperWidth, paperWidth.isFinite, paperWidth >= 320 {
            return paperWidth
        }
        let ink = drawing
        var rightEdges: [CGFloat] = [768 - 24]
        if !ink.strokes.isEmpty { rightEdges.append(ink.bounds.maxX) }
        rightEdges += (typedTexts ?? []).map(\.maxX)
        rightEdges += (replyInks ?? []).compactMap { ink in
            let rect = ink.boundingRect
            return rect.isNull ? nil : rect.maxX
        }
        rightEdges += (codeBlocks ?? []).map { $0.frame.maxX }
        return (rightEdges.filter { $0.isFinite && $0 >= 0 }.max() ?? 744) + 24
    }

    var isDeleted: Bool { deletedAt != nil }

    var isCoded: Bool { kind == .coded }

    var normalizedTags: [String] { tags ?? [] }
    var pinned: Bool { isPinned == true }

    /// Search each persisted text field directly. Joining all page content
    /// first copies potentially large HTML blocks into a temporary string on
    /// every query, even when the title or body already matches.
    func matchesSearch(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        // Support `#tag` queries cleanly.
        if trimmed.hasPrefix("#") {
            let tagQuery = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            if !tagQuery.isEmpty {
                return normalizedTags.contains { $0.localizedCaseInsensitiveContains(tagQuery) }
            }
        }
        if displayTitle.localizedCaseInsensitiveContains(trimmed)
            || body.localizedCaseInsensitiveContains(trimmed)
            || normalizedTags.contains(where: { $0.localizedCaseInsensitiveContains(trimmed) })
            || (typedTexts ?? []).contains(where: { $0.text.localizedCaseInsensitiveContains(trimmed) })
            || (replyTranscript ?? []).contains(where: { $0.localizedCaseInsensitiveContains(trimmed) })
            || (handwritingTranscript?.localizedCaseInsensitiveContains(trimmed) ?? false)
            || (htmlContent?.localizedCaseInsensitiveContains(trimmed) ?? false)
            || (codeBlocks ?? []).contains(where: { $0.html.localizedCaseInsensitiveContains(trimmed) }) {
            return true
        }
        return false
    }

    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let firstLine = body
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !firstLine.isEmpty { return firstLine }
        if isCoded { return "Coded paper" }
        // Use the first clean line of the local handwriting transcript so handwritten
        // notes are immediately distinguishable instead of all reading "Handwritten note".
        if let transcriptLine = handwritingTranscript?
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { $0.count >= 2 }) {
            return String(transcriptLine.prefix(52))
        }
        if let first = typedTexts?.first?.text.trimmingCharacters(in: .whitespacesAndNewlines),
           !first.isEmpty {
            return String(first.prefix(60))
        }
        if !drawingData.isEmpty || !(replyInks ?? []).isEmpty { return "Handwritten note" }
        return "New Note"
    }

    var preview: String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(120)
                .description
        }
        if isCoded { return "Coded paper — HTML page" }
        if let transcript = handwritingTranscript?.trimmingCharacters(in: .whitespacesAndNewlines),
           !transcript.isEmpty {
            let lines = transcript
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            // If displayTitle already came from line 1, show lines 2+ as preview when available.
            let snippet = (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && lines.count > 1)
                ? lines.dropFirst().joined(separator: " · ")
                : lines.joined(separator: " · ")
            if !snippet.isEmpty {
                return String(snippet.prefix(120))
            }
        }
        if let lastReply = replyTranscript?.last?.trimmingCharacters(in: .whitespacesAndNewlines),
           !lastReply.isEmpty {
            return lastReply
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(120)
                .description
        }
        if let texts = typedTexts, !texts.isEmpty {
            return texts.map(\.text).joined(separator: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(120)
                .description
        }
        if !drawingData.isEmpty || !(replyInks ?? []).isEmpty { return "Handwritten ink" }
        return "Empty page"
    }

    var drawing: PKDrawing {
        get { (try? PKDrawing(data: drawingData)) ?? PKDrawing() }
        set { drawingData = newValue.dataRepresentation() }
    }

    // NSCache is documented thread-safe; safe to share without isolation.
    nonisolated(unsafe) private static let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    nonisolated static func makeThumbnail(
        drawingData: Data,
        cacheKey: String,
        userInterfaceStyle: UIUserInterfaceStyle = .light
    ) -> UIImage? {
        guard !drawingData.isEmpty else { return nil }
        let styleTag = userInterfaceStyle == .dark ? "dark" : "light"
        let key = "\(cacheKey)-\(styleTag)" as NSString
        if let hit = Self.thumbnailCache.object(forKey: key) { return hit }
        let d = (try? PKDrawing(data: drawingData)) ?? PKDrawing()
        guard !d.strokes.isEmpty else { return nil }
        var bounds = d.bounds.insetBy(dx: -20, dy: -20)
        guard bounds.width > 1, bounds.height > 1,
              bounds.width.isFinite, bounds.height.isFinite else { return nil }
        // A note can contain many infinite-paper pages. The sidebar and
        // gallery only need a cover preview, so cap the rasterized region to
        // one page instead of allocating an image as tall as the whole note.
        bounds.size.width = min(bounds.width, 1_024)
        let coverHeight = bounds.width / 0.78
        bounds.size.height = min(bounds.height, coverHeight)
        let maxPixels: CGFloat = 384
        let scale = min(1.5, maxPixels / max(bounds.width, bounds.height))
        var image = UIImage()
        UITraitCollection(userInterfaceStyle: userInterfaceStyle).performAsCurrent {
            image = d.image(from: bounds, scale: scale)
        }
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        Self.thumbnailCache.setObject(image, forKey: key, cost: cost)
        return image
    }
}

nonisolated struct NotebookBackupRestoreSummary: Equatable {
    var importedNotes: Int
    var importedFolders: Int
    var skippedExistingNotes: Int
    var skippedMissingAttachments: Int
}

// MARK: - Store

@MainActor
final class NotesStore: ObservableObject {
    static let shared = NotesStore()

    /// Stable identity for the single surface users work on. Legacy notebook
    /// pages stay on disk for backwards-compatible backup/restore, but the app
    /// no longer asks people to manage files before they can use Penpal.
    static let workspaceNoteID = UUID(uuidString: "5E1C0A00-0000-4000-8000-000000000100")!

    enum NoteSortOption: String, CaseIterable, Identifiable {
        case dateModified = "Recently Edited"
        case dateCreated = "Date Created"
        case titleAsc = "Title (A–Z)"
        var id: String { rawValue }
    }

    @Published var folders: [NoteFolder] = []
    @Published var notes: [Note] = []
    @Published var selectedFolderID: UUID?
    @Published var selectedNoteID: UUID?
    @Published var isEditingFolders = false
    @Published var searchQuery = ""
    @Published var selectedTagFilter: String? = nil
    @Published var showPinnedOnly = false
    @Published var searchAllFolders = false
    @Published var noteSortOption: NoteSortOption = {
        let raw = UserDefaults.standard.string(forKey: "penpal.notes.sortOption") ?? ""
        return NoteSortOption(rawValue: raw) ?? .dateModified
    }() {
        didSet {
            UserDefaults.standard.set(noteSortOption.rawValue, forKey: "penpal.notes.sortOption")
        }
    }
    @Published private(set) var isLoading = true

    private let saveURL: URL
    private let attachmentsDir: URL
    // The notebook snapshot is large. Serialize its writes on DebouncedSaver's
    // utility queue so two saves cannot race and an older snapshot cannot win.
    private let diskSaver = DebouncedSaver(delay: 0)
    private var saveTask: Task<Void, Never>?
    private var loadingContinuations: [CheckedContinuation<Void, Never>] = []

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        saveURL = docs.appendingPathComponent("notes_store.json")
        attachmentsDir = docs.appendingPathComponent("NoteAttachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)

        let url = saveURL
        Task { [weak self] in
            // Reading and decoding a notebook with many PencilKit drawings can
            // take long enough to freeze the welcome screen. Keep disk work
            // off the main actor, then publish the decoded value in one step.
            let snapshot = await Task.detached(priority: .userInitiated) {
                Self.readSnapshot(from: url)
            }.value
            guard let self else { return }
            if let snapshot {
                self.apply(snapshot)
            } else {
                self.seed()
            }
            self.finishLoading()
        }
    }

    func waitUntilLoaded() async {
        guard isLoading else { return }
        await withCheckedContinuation { continuation in
            loadingContinuations.append(continuation)
        }
    }

    private func finishLoading() {
        isLoading = false
        let continuations = loadingContinuations
        loadingContinuations.removeAll()
        continuations.forEach { $0.resume() }
    }

    // MARK: Derived

    var selectedFolder: NoteFolder? {
        folders.first { $0.id == selectedFolderID }
    }

    var selectedNote: Note? {
        notes.first { $0.id == selectedNoteID }
    }

    var selectedNoteBinding: Binding<Note>? {
        guard let id = selectedNoteID,
              notes.contains(where: { $0.id == id }) else { return nil }
        return Binding(
            get: {
                self.notes.first(where: { $0.id == id })
                    ?? Note(id: id, folderID: self.selectedFolderID ?? UUID())
            },
            set: { updated in
                guard let idx = self.notes.firstIndex(where: { $0.id == id }) else { return }
                self.notes[idx] = updated
                self.scheduleSave()
            }
        )
    }

    func noteCount(for folder: NoteFolder) -> Int {
        switch folder.systemKind {
        case .allNotes:
            return notes.filter { !$0.isDeleted }.count
        case .recentlyDeleted:
            return notes.filter(\.isDeleted).count
        case .notes, .none, .quickNotes, .shared:
            return notes.filter { !$0.isDeleted && $0.folderID == folder.id }.count
        }
    }

    /// Counts active notes inside `folder` plus all nested descendant subfolders.
    func recursiveNoteCount(for folder: NoteFolder) -> Int {
        guard folder.systemKind == nil else { return noteCount(for: folder) }
        var ids: Set<UUID> = [folder.id]
        var queue = [folder.id]
        while let current = queue.popLast() {
            for child in folders where child.parentID == current && child.systemKind == nil {
                if ids.insert(child.id).inserted {
                    queue.append(child.id)
                }
            }
        }
        return notes.filter { !$0.isDeleted && ids.contains($0.folderID) }.count
    }

    var pinnedNotesCount: Int {
        notes.filter { !$0.isDeleted && $0.pinned }.count
    }

    var recentlyDeletedSelected: Bool {
        selectedFolder?.systemKind == .recentlyDeleted
    }

    func folderName(for folderID: UUID) -> String? {
        folders.first { $0.id == folderID }?.name
    }

    func folder(for folderID: UUID) -> NoteFolder? {
        folders.first { $0.id == folderID }
    }

    func recentNotes(limit: Int = 6) -> [Note] {
        Array(
            notes
                .filter { !$0.isDeleted }
                .sorted { $0.modifiedAt > $1.modifiedAt }
                .prefix(limit)
        )
    }

    /// All tags across active notes, sorted by usage count then alphabetically.
    func allTags() -> [(tag: String, count: Int)] {
        tagCounts(in: notes.filter { !$0.isDeleted })
    }

    /// Tags present in the currently selected folder (ignoring the active tag filter itself).
    func tagsInCurrentFolder() -> [(tag: String, count: Int)] {
        tagCounts(in: notesInSelectedFolder())
    }

    private func tagCounts(in list: [Note]) -> [(tag: String, count: Int)] {
        var displayByKey: [String: String] = [:]
        var countsByKey: [String: Int] = [:]
        for note in list {
            for tag in note.normalizedTags {
                let key = tag.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                if displayByKey[key] == nil { displayByKey[key] = tag }
                countsByKey[key, default: 0] += 1
            }
        }
        return countsByKey.map { key, count in
            (tag: displayByKey[key] ?? key, count: count)
        }.sorted { a, b in
            if a.count != b.count { return a.count > b.count }
            return a.tag.localizedCaseInsensitiveCompare(b.tag) == .orderedAscending
        }
    }

    private func notesInSelectedFolder() -> [Note] {
        guard let folder = selectedFolder else {
            return notes.filter { !$0.isDeleted }
        }
        switch folder.systemKind {
        case .allNotes:
            return notes.filter { !$0.isDeleted }
        case .recentlyDeleted:
            return notes.filter(\.isDeleted)
        case .notes, .none, .quickNotes, .shared:
            return notes.filter { !$0.isDeleted && $0.folderID == folder.id }
        }
    }

    func visibleNotes() -> [Note] {
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var base: [Note]
        if isSearching && searchAllFolders && !recentlyDeletedSelected {
            base = notes.filter { !$0.isDeleted }
        } else {
            base = notesInSelectedFolder()
        }
        if showPinnedOnly && !recentlyDeletedSelected {
            base = base.filter(\.pinned)
        }
        if let activeTag = selectedTagFilter, !activeTag.isEmpty, !recentlyDeletedSelected {
            let targetKey = activeTag.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            base = base.filter { note in
                note.normalizedTags.contains {
                    $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) == targetKey
                }
            }
        }
        return filterSearch(base).sorted(by: sortComparator)
    }

    private func sortComparator(_ a: Note, _ b: Note) -> Bool {
        switch noteSortOption {
        case .dateModified:
            if a.modifiedAt != b.modifiedAt { return a.modifiedAt > b.modifiedAt }
            return a.id.uuidString > b.id.uuidString
        case .dateCreated:
            if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
            return a.id.uuidString > b.id.uuidString
        case .titleAsc:
            let cmp = a.displayTitle.localizedCaseInsensitiveCompare(b.displayTitle)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.modifiedAt > b.modifiedAt
        }
    }

    /// Folders a note can be moved into (real, writable folders only).
    func movableFolders() -> [NoteFolder] {
        let systems = folders.filter { $0.systemKind == .notes }
        let customs = folders.filter { $0.systemKind == nil }.sorted { $0.sortOrder < $1.sortOrder }
        return systems + customs
    }

    /// Depth-ordered writable folders for hierarchical Move pickers.
    func orderedMovableFolders() -> [(folder: NoteFolder, depth: Int)] {
        var result: [(NoteFolder, Int)] = []
        if let notesFolder = folders.first(where: { $0.systemKind == .notes }) {
            result.append((notesFolder, 0))
        }
        func walk(_ parentID: UUID?, depth: Int) {
            for child in childFolders(of: parentID) {
                result.append((child, depth))
                walk(child.id, depth: depth + 1)
            }
        }
        walk(nil, depth: 0)
        return result
    }

    /// Valid destination parents when re-parenting `folderID` (excludes self & descendants).
    func validParentFolders(for folderID: UUID) -> [(folder: NoteFolder, depth: Int)] {
        var result: [(NoteFolder, Int)] = []
        func walk(_ parentID: UUID?, depth: Int) {
            for child in childFolders(of: parentID) {
                guard child.id != folderID && !isDescendant(folderID: child.id, of: folderID) else {
                    continue
                }
                result.append((child, depth))
                walk(child.id, depth: depth + 1)
            }
        }
        walk(nil, depth: 0)
        return result
    }

    /// PEN-18 — search across what's actually ON the page, not just the
    /// title and the sticky note.
    ///
    /// Search covers typed page content, Penpal replies, tags and the local
    /// handwriting transcript generated after a quiet pause. The transcript
    /// is stored separately from the original ink and remains best-effort.
    private func filterSearch(_ notes: [Note]) -> [Note] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return notes }
        return notes.filter { $0.matchesSearch(q) }
    }

    func childFolders(of parentID: UUID?) -> [NoteFolder] {
        folders
            .filter { $0.parentID == parentID && $0.systemKind == nil }
            .sorted { $0.sortOrder < $1.sortOrder }
    }

    func rootCustomFolders() -> [NoteFolder] {
        folders
            .filter { $0.parentID == nil && $0.systemKind == nil }
            .sorted { $0.sortOrder < $1.sortOrder }
    }

    // MARK: Mutations

    func selectFolder(_ id: UUID,
                      clearFilters: Bool = true) {
        selectedFolderID = id
        if clearFilters {
            selectedTagFilter = nil
            showPinnedOnly = false
        }
        let visible = visibleNotes()
        if let current = selectedNoteID, visible.contains(where: { $0.id == current }) {
            return
        }
        selectedNoteID = visible.first?.id
    }

    /// Jumps to All Notes filtered to pinned notes.
    func selectPinnedSmartView() {
        if let allID = folders.first(where: { $0.systemKind == .allNotes })?.id {
            selectedFolderID = allID
        }
        selectedTagFilter = nil
        showPinnedOnly = true
    }

    /// Jumps to All Notes filtered to a specific tag.
    func selectTagSmartView(_ tag: String) {
        if let allID = folders.first(where: { $0.systemKind == .allNotes })?.id {
            selectedFolderID = allID
        }
        showPinnedOnly = false
        selectedTagFilter = tag
    }

    func selectNote(_ id: UUID?) {
        selectedNoteID = id
    }

    /// Selects (or creates) the one persistent Penpal workspace.
    ///
    /// This is intentionally idempotent so launch, recovery, and an empty-state
    /// action can all call it without creating duplicate pages.
    func openWorkspace() {
        if let index = notes.firstIndex(where: { $0.id == Self.workspaceNoteID }) {
            if notes[index].isDeleted {
                notes[index].deletedAt = nil
                notes[index].modifiedAt = .now
                scheduleSave()
            }
            let workspace = notes[index]
            selectedFolderID = workspace.folderID
            selectedNoteID = workspace.id
            return
        }

        let folderID = resolveWritableFolderID(
            folders.first(where: { $0.systemKind == .notes })?.id
        )
        let workspace = Note(
            id: Self.workspaceNoteID,
            folderID: folderID,
            title: "My workspace",
            body: ""
        )
        notes.insert(workspace, at: 0)
        selectedFolderID = folderID
        selectedNoteID = workspace.id
        scheduleSave()
    }

    @discardableResult
    func createNote(in folderID: UUID? = nil, kind: NoteKind = .ink) -> Note {
        let targetFolder = resolveWritableFolderID(folderID)
        var note = Note(folderID: targetFolder)
        note.title = ""
        if kind == .coded {
            note.kind = .coded
            note.htmlContent = CodedPaper.starterHTML
        }
        notes.insert(note, at: 0)
        selectedFolderID = targetFolder
        selectedNoteID = note.id
        // Prefer the concrete folder, not All Notes / Deleted.
        if let f = folders.first(where: { $0.id == targetFolder }) {
            selectedFolderID = f.id
        }
        scheduleSave()
        return note
    }

    private func resolveWritableFolderID(_ preferred: UUID?) -> UUID {
        if let preferred,
           let f = folders.first(where: { $0.id == preferred }),
           f.systemKind == nil || f.systemKind == .notes {
            return preferred
        }
        if let notesFolder = folders.first(where: { $0.systemKind == .notes }) {
            return notesFolder.id
        }
        return folders.first(where: { $0.systemKind == nil })?.id ?? folders.first?.id ?? UUID()
    }

    func updateNote(_ note: Note) {
        // flushEditor passes the full note including its current drawing —
        // any pending live-ink commit for it is superseded.
        if pendingDrawing?.id == note.id {
            pendingDrawing = nil
            drawingCommitTask?.cancel()
        }
        guard let idx = notes.firstIndex(where: { $0.id == note.id }) else { return }
        // Opening and closing a note used to bump modifiedAt even when
        // nothing changed. Only touch the note if content actually differs.
        let existing = notes[idx]
        if existing.title == note.title,
           existing.body == note.body,
           existing.drawingData == note.drawingData,
           existing.attachments == note.attachments,
           (existing.typedTexts ?? []) == (note.typedTexts ?? []),
           (existing.replyInks ?? []) == (note.replyInks ?? []),
           (existing.codeBlocks ?? []) == (note.codeBlocks ?? []),
           existing.kind == note.kind,
           existing.htmlContent == note.htmlContent,
           existing.normalizedTags == note.normalizedTags,
           existing.pinned == note.pinned,
           existing.folderID == note.folderID {
            // Layout migration should survive reopening without moving an
            // otherwise untouched note to the top of the recents list.
            if existing.paperWidth != note.paperWidth {
                notes[idx].paperWidth = note.paperWidth
                scheduleSave()
            }
            return
        }
        var updated = note
        // The editor does not own OCR. Preserve a completed index when it is
        // saving the same drawing, and invalidate/rebuild only when the ink
        // actually changed.
        if existing.drawingData == note.drawingData {
            updated.handwritingTranscript = existing.handwritingTranscript
        } else {
            updated.handwritingTranscript = nil
            scheduleHandwritingIndex(for: note.id, drawing: note.drawing)
        }
        updated.modifiedAt = .now
        notes[idx] = updated
        scheduleSave()
    }

    // Live ink updates arrive on every stroke. Serializing the PKDrawing and
    // publishing `notes` (which re-renders the whole list + thumbnails) per
    // stroke makes writing stutter — coalesce into one commit per pause.
    private var pendingDrawing: (id: UUID, drawing: PKDrawing, revision: UUID)?
    private var drawingCommitTask: Task<Void, Never>?
    private var handwritingIndexTasks: [UUID: Task<Void, Never>] = [:]
    private var handwritingIndexRevisions: [UUID: UUID] = [:]

    func updateSelectedDrawing(_ drawing: PKDrawing) {
        guard let id = selectedNoteID else { return }
        invalidateHandwritingIndex(for: id)
        let revision = UUID()
        pendingDrawing = (id, drawing, revision)
        drawingCommitTask?.cancel()
        drawingCommitTask = Task { [weak self] in
            // Coalesce pauses between strokes so an active writing session
            // does not repeatedly publish the full notes collection.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self,
                  let pending = self.pendingDrawing,
                  pending.revision == revision else { return }
            // PencilKit's archive grows with the page. Keep that work off the
            // main actor; the revision check below discards stale snapshots.
            let data = await Task.detached(priority: .utility) {
                pending.drawing.dataRepresentation()
            }.value
            guard !Task.isCancelled,
                  self.pendingDrawing?.revision == revision else { return }
            self.commitPendingDrawing(pending, data: data)
        }
    }

    private func commitPendingDrawing() {
        guard let pending = pendingDrawing else { return }
        commitPendingDrawing(pending, data: pending.drawing.dataRepresentation())
    }

    private func commitPendingDrawing(
        _ pending: (id: UUID, drawing: PKDrawing, revision: UUID),
        data: Data
    ) {
        guard pendingDrawing?.revision == pending.revision else { return }
        pendingDrawing = nil
        guard let idx = notes.firstIndex(where: { $0.id == pending.id }) else { return }
        guard notes[idx].drawingData != data else {
            if notes[idx].handwritingTranscript == nil {
                scheduleHandwritingIndex(for: pending.id, drawing: pending.drawing)
            }
            return
        }
        notes[idx].drawingData = data
        notes[idx].handwritingTranscript = nil
        notes[idx].modifiedAt = .now
        scheduleSave()
        scheduleHandwritingIndex(for: pending.id, drawing: pending.drawing)
    }

    /// OCR runs only after a quiet pause, locally, and on the exact drawing
    /// revision it saw. A later stroke cancels the older index task, so search
    /// can never show words from ink the user has subsequently erased.
    private func scheduleHandwritingIndex(for id: UUID, drawing: PKDrawing) {
        let revision = UUID()
        handwritingIndexRevisions[id] = revision
        handwritingIndexTasks[id]?.cancel()
        handwritingIndexTasks[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            let transcript = await InkRecognizer.recognize(strokes: drawing.strokes)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Task.isCancelled,
                  let self,
                  let idx = self.notes.firstIndex(where: { $0.id == id }),
                  self.handwritingIndexRevisions[id] == revision else { return }
            self.handwritingIndexTasks[id] = nil
            self.handwritingIndexRevisions[id] = nil
            guard self.notes[idx].handwritingTranscript != transcript else { return }
            self.notes[idx].handwritingTranscript = transcript.isEmpty ? nil : transcript
            self.scheduleSave()
        }
    }

    private func invalidateHandwritingIndex(for id: UUID) {
        handwritingIndexTasks[id]?.cancel()
        handwritingIndexTasks[id] = nil
        // This also invalidates OCR that's already running and cannot be
        // cancelled by Vision while the user is adding another stroke.
        handwritingIndexRevisions[id] = UUID()
    }

    /// AI hand-written replies for the selected note (persisted with it).
    /// PEN-18 — records a written reply's text so the page can be found later.
    /// Called as the reply is rendered, where the text is still known.
    func recordReplyText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let id = selectedNoteID,
              let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        var transcript = notes[idx].replyTranscript ?? []
        guard transcript.last != trimmed else { return }   // avoid re-renders
        transcript.append(trimmed)
        // Bounded: a long session shouldn't grow the note file without limit.
        if transcript.count > 100 { transcript.removeFirst(transcript.count - 100) }
        notes[idx].replyTranscript = transcript
        scheduleSave()
    }

    func updateSelectedReplyInks(_ inks: [ReplyInk]) {
        guard let id = selectedNoteID,
              let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        guard (notes[idx].replyInks ?? []) != inks else { return }
        notes[idx].replyInks = inks
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    /// Embedded coded assets (graphs/widgets) for the selected note.
    func updateSelectedCodeBlocks(_ blocks: [CodeBlock]) {
        guard let id = selectedNoteID,
              let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        guard (notes[idx].codeBlocks ?? []) != blocks else { return }
        notes[idx].codeBlocks = blocks.isEmpty ? nil : blocks
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    /// Typed Penpal chat texts for the selected note (persisted with it).
    func updateSelectedTypedTexts(_ texts: [TypedNoteText]) {
        guard let id = selectedNoteID,
              let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        guard (notes[idx].typedTexts ?? []) != texts else { return }
        notes[idx].typedTexts = texts
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    /// HTML source for a coded paper (persisted with it). Targets an explicit
    /// note ID — the selection may already have moved on when a debounced
    /// save from the editor lands.
    func updateHTML(_ html: String, for id: UUID) {
        guard let idx = notes.firstIndex(where: { $0.id == id }),
              notes[idx].isCoded else { return }
        guard notes[idx].htmlContent != html else { return }
        notes[idx].htmlContent = html
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    func updateSelectedBody(_ body: String) {
        guard let id = selectedNoteID,
              let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        guard notes[idx].body != body else { return }
        notes[idx].body = body
        if notes[idx].title.isEmpty {
            let first = body.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
            if first.count <= 60 { notes[idx].title = first }
        }
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    func updateSelectedTitle(_ title: String) {
        guard let id = selectedNoteID,
              let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        guard notes[idx].title != title else { return }
        notes[idx].title = title
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    func deleteNote(_ id: UUID, permanently: Bool = false) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        if permanently || notes[idx].isDeleted {
            let runtimeIDs = (notes[idx].codeBlocks ?? [])
                .filter { $0.resolvedKind == .interactive }
                .map(\.id)
            for att in notes[idx].attachments {
                try? FileManager.default.removeItem(at: attachmentsDir.appendingPathComponent(att.filename))
            }
            notes.remove(at: idx)
            InteractiveRuntimeStorage.remove(blockIDs: runtimeIDs)
        } else {
            notes[idx].deletedAt = .now
            notes[idx].modifiedAt = .now
        }
        if selectedNoteID == id {
            selectedNoteID = visibleNotes().first?.id
        }
        scheduleSave()
    }

    func restoreNote(_ id: UUID) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[idx].deletedAt = nil
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    func moveNote(_ id: UUID, to folderID: UUID) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[idx].folderID = folderID
        notes[idx].deletedAt = nil
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    func renameNote(_ id: UUID, to title: String) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[idx].title = title
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    /// Tags are deliberately normalized at the storage boundary so search and
    /// future smart folders do not need to guess whether `Math`, `math`, and
    /// ` math ` are three different courses.
    func updateTags(_ rawTags: [String], for id: UUID) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        var seen = Set<String>()
        let cleaned = rawTags.compactMap { raw -> String? in
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { return nil }
            let key = tag.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            guard seen.insert(key).inserted else { return nil }
            return String(tag.prefix(40))
        }
        guard notes[idx].normalizedTags != cleaned else { return }
        notes[idx].tags = cleaned.isEmpty ? nil : cleaned
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    func setPinned(_ pinned: Bool, for id: UUID) {
        guard let idx = notes.firstIndex(where: { $0.id == id }),
              notes[idx].pinned != pinned else { return }
        notes[idx].isPinned = pinned ? true : nil
        notes[idx].modifiedAt = .now
        scheduleSave()
    }

    /// Creates an independent deep copy of a note's attachments and page blocks
    /// so deleting or editing the copy never affects the original note's files
    /// or isolated interactive block storage.
    private func cloneNoteContent(_ original: Note,
                                  intoFolder folderID: UUID,
                                  title: String) -> Note {
        var copy = original
        copy.id = UUID()
        copy.folderID = folderID
        copy.deletedAt = nil
        copy.isPinned = nil
        copy.title = title
        copy.createdAt = .now
        copy.modifiedAt = .now

        var copiedAttachments: [NoteAttachment] = []
        for att in original.attachments {
            let src = attachmentsDir.appendingPathComponent(att.filename)
            let ext = URL(fileURLWithPath: att.filename).pathExtension
            let newName = UUID().uuidString + (ext.isEmpty ? "" : ".\(ext)")
            let dst = attachmentsDir.appendingPathComponent(newName)
            if (try? FileManager.default.copyItem(at: src, to: dst)) != nil {
                copiedAttachments.append(NoteAttachment(filename: newName))
            }
        }
        copy.attachments = copiedAttachments
        if let blocks = original.codeBlocks {
            copy.codeBlocks = blocks.map { block in
                var b = block
                b.id = UUID()
                b.runtime?.allowedDomains = []
                b.runtime?.allowedCapabilities = []
                b.runtime?.repairAttempts = 0
                b.runtime?.lastRepairSummary = nil
                return b
            }
        }
        return copy
    }

    /// Creates an independent copy of a note (including drawings, blocks, tags,
    /// and copied attachment files so deleting one never affects the other).
    @discardableResult
    func duplicateNote(_ id: UUID) -> Note? {
        drawingCommitTask?.cancel()
        commitPendingDrawing()
        guard let original = notes.first(where: { $0.id == id }) else { return nil }
        let baseTitle = original.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let copyTitle = baseTitle.isEmpty ? "\(original.displayTitle) Copy" : "\(baseTitle) Copy"
        let copy = cloneNoteContent(original, intoFolder: original.folderID, title: copyTitle)
        notes.insert(copy, at: 0)
        scheduleSave()
        return copy
    }

    // MARK: Batch operations (multi-select)

    func deleteNotes(_ ids: Set<UUID>, permanently: Bool = false) {
        for id in ids { deleteNote(id, permanently: permanently) }
    }

    func restoreNotes(_ ids: Set<UUID>) {
        for id in ids { restoreNote(id) }
    }

    func moveNotes(_ ids: Set<UUID>, to folderID: UUID) {
        for id in ids { moveNote(id, to: folderID) }
    }

    func setPinned(_ pinned: Bool, for ids: Set<UUID>) {
        for id in ids { setPinned(pinned, for: id) }
    }

    func duplicateNotes(_ ids: Set<UUID>) {
        for id in ids { _ = duplicateNote(id) }
    }

    func addTags(_ rawTags: [String], to ids: Set<UUID>) {
        for id in ids {
            guard let existing = notes.first(where: { $0.id == id }) else { continue }
            updateTags(existing.normalizedTags + rawTags, for: id)
        }
    }

    // MARK: Recently Deleted management

    func emptyRecentlyDeleted() {
        let deleted = notes.filter(\.isDeleted)
        let runtimeIDs = deleted.flatMap { note in
            (note.codeBlocks ?? [])
                .filter { $0.resolvedKind == .interactive }
                .map(\.id)
        }
        for note in deleted {
            for att in note.attachments {
                try? FileManager.default.removeItem(at: attachmentsDir.appendingPathComponent(att.filename))
            }
        }
        notes.removeAll { $0.isDeleted }
        InteractiveRuntimeStorage.remove(blockIDs: runtimeIDs)
        if let sel = selectedNoteID, !notes.contains(where: { $0.id == sel }) {
            selectedNoteID = visibleNotes().first?.id
        }
        scheduleSave()
    }

    func recoverAllDeleted() {
        for i in notes.indices where notes[i].isDeleted {
            notes[i].deletedAt = nil
            notes[i].modifiedAt = .now
        }
        scheduleSave()
    }

    var customFoldersCount: Int {
        folders.filter { $0.systemKind == nil }.count
    }

    var totalActiveNotesCount: Int {
        notes.filter { !$0.isDeleted }.count
    }

    @discardableResult
    func createFolder(named name: String,
                      parentID: UUID? = nil,
                      iconName: String? = nil,
                      colorName: String? = nil) -> NoteFolder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "New Folder" : trimmed
        let order = (folders.map(\.sortOrder).max() ?? 0) + 1
        let folder = NoteFolder(name: finalName,
                                parentID: parentID,
                                isExpanded: true,
                                sortOrder: order,
                                iconName: iconName,
                                colorName: colorName)
        folders.append(folder)
        // Ensure parent is expanded so newly created child is immediately visible
        if let parentID, let idx = folders.firstIndex(where: { $0.id == parentID }) {
            folders[idx].isExpanded = true
        }
        scheduleSave()
        return folder
    }

    func updateFolderAppearance(_ id: UUID, iconName: String?, colorName: String?) {
        guard let idx = folders.firstIndex(where: { $0.id == id }),
              folders[idx].systemKind == nil else { return }
        folders[idx].iconName = iconName
        folders[idx].colorName = colorName
        scheduleSave()
    }

    @discardableResult
    func duplicateFolder(_ id: UUID) -> NoteFolder? {
        drawingCommitTask?.cancel()
        commitPendingDrawing()
        guard let original = folders.first(where: { $0.id == id && $0.systemKind == nil }) else { return nil }

        func cloneSubtree(_ folder: NoteFolder, parentID: UUID?, isRoot: Bool) -> NoteFolder {
            let folderName = isRoot ? "\(folder.name) Copy" : folder.name
            let created = createFolder(named: folderName,
                                       parentID: parentID,
                                       iconName: folder.iconName,
                                       colorName: folder.colorName)
            let folderNotes = notes.filter { $0.folderID == folder.id && !$0.isDeleted }
            for note in folderNotes {
                let newTitle = isRoot ? (note.title.isEmpty ? "" : "\(note.title) Copy") : note.title
                let newNote = cloneNoteContent(note, intoFolder: created.id, title: newTitle)
                notes.insert(newNote, at: 0)
            }
            for child in childFolders(of: folder.id) {
                _ = cloneSubtree(child, parentID: created.id, isRoot: false)
            }
            return created
        }

        let copy = cloneSubtree(original, parentID: original.parentID, isRoot: true)
        scheduleSave()
        return copy
    }

    func renameFolder(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let idx = folders.firstIndex(where: { $0.id == id }) else { return }
        guard folders[idx].systemKind == nil else { return }
        folders[idx].name = trimmed
        scheduleSave()
    }

    func deleteFolder(_ id: UUID) {
        guard let folder = folders.first(where: { $0.id == id }),
              folder.systemKind == nil else { return }
        let fallback = resolveWritableFolderID(nil)
        for i in notes.indices where notes[i].folderID == id {
            notes[i].folderID = fallback
        }
        // Re-parent children to root
        for i in folders.indices where folders[i].parentID == id {
            folders[i].parentID = folder.parentID
        }
        folders.removeAll { $0.id == id }
        if selectedFolderID == id {
            selectFolder(fallback)
        }
        scheduleSave()
    }

    func moveCustomFolders(fromOffsets source: IndexSet, toOffset destination: Int, parentID: UUID?) {
        var siblings = childFolders(of: parentID)
        siblings.move(fromOffsets: source, toOffset: destination)
        for (index, folder) in siblings.enumerated() {
            if let idx = folders.firstIndex(where: { $0.id == folder.id }) {
                folders[idx].sortOrder = index
            }
        }
        scheduleSave()
    }

    func moveFolder(_ id: UUID, toParentID newParentID: UUID?) {
        guard let idx = folders.firstIndex(where: { $0.id == id && $0.systemKind == nil }) else { return }
        if let newParentID {
            guard newParentID != id && !isDescendant(folderID: newParentID, of: id) else { return }
        }
        folders[idx].parentID = newParentID
        scheduleSave()
    }

    func isDescendant(folderID: UUID, of candidateAncestorID: UUID) -> Bool {
        var current: UUID? = folderID
        var visited = Set<UUID>()
        while let p = current {
            if p == candidateAncestorID { return true }
            guard visited.insert(p).inserted else { return true }
            current = folders.first(where: { $0.id == p })?.parentID
        }
        return false
    }

    func setAllCustomFoldersExpanded(_ expanded: Bool) {
        for i in folders.indices where folders[i].systemKind == nil {
            folders[i].isExpanded = expanded
        }
        scheduleSave()
    }

    enum FolderSortOption: String, CaseIterable, Identifiable {
        case name = "Name (A–Z)"
        case noteCount = "Note Count"
        case defaultOrder = "Manual"
        var id: String { rawValue }
    }

    func sortCustomFolders(by option: FolderSortOption) {
        let roots = rootCustomFolders()
        let sorted: [NoteFolder]
        switch option {
        case .name:
            sorted = roots.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .noteCount:
            sorted = roots.sorted { recursiveNoteCount(for: $0) > recursiveNoteCount(for: $1) }
        case .defaultOrder:
            return
        }
        for (index, folder) in sorted.enumerated() {
            if let idx = folders.firstIndex(where: { $0.id == folder.id }) {
                folders[idx].sortOrder = index
            }
        }
        scheduleSave()
    }

    func toggleExpanded(_ id: UUID) {
        guard let idx = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[idx].isExpanded.toggle()
        scheduleSave()
    }

    func addAttachment(imageData: Data, to noteID: UUID) -> NoteAttachment? {
        guard let idx = notes.firstIndex(where: { $0.id == noteID }) else { return nil }
        let filename = "\(UUID().uuidString).jpg"
        let url = attachmentsDir.appendingPathComponent(filename)
        do {
            try imageData.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        let att = NoteAttachment(filename: filename)
        notes[idx].attachments.append(att)
        notes[idx].modifiedAt = .now
        scheduleSave()
        return att
    }

    func attachmentURL(_ attachment: NoteAttachment) -> URL {
        attachmentsDir.appendingPathComponent(attachment.filename)
    }

    func removeAttachment(_ attachmentID: UUID, from noteID: UUID) {
        guard let nIdx = notes.firstIndex(where: { $0.id == noteID }) else { return }
        guard let aIdx = notes[nIdx].attachments.firstIndex(where: { $0.id == attachmentID }) else { return }
        let filename = notes[nIdx].attachments[aIdx].filename
        try? FileManager.default.removeItem(at: attachmentsDir.appendingPathComponent(filename))
        notes[nIdx].attachments.remove(at: aIdx)
        notes[nIdx].modifiedAt = .now
        scheduleSave()
    }

    // MARK: Portable backup and recovery

    /// Creates a self-contained `.penpalbackup` archive. The archive includes
    /// the notebook metadata, PencilKit drawings and attachments; it is safe
    /// to keep in Files, iCloud Drive, Google Drive or an external disk.
    func exportNotebookBackup() throws -> URL {
        flushToDisk()
        let contents = NotebookBackupContents(
            folders: folders,
            notes: notes,
            selectedFolderID: selectedFolderID,
            selectedNoteID: selectedNoteID
        )
        return try NotebookBackup.write(contents, attachmentsDirectory: attachmentsDir)
    }

    private static func isUntouchedEmptyWorkspace(_ note: Note) -> Bool {
        note.drawingData.isEmpty
            && note.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (note.typedTexts ?? []).isEmpty
            && (note.replyInks ?? []).isEmpty
            && (note.codeBlocks ?? []).isEmpty
            && note.attachments.isEmpty
            && (note.htmlContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Merges a backup rather than replacing the live library. This is the
    /// only safe default for recovery: an import must never erase a semester
    /// of newer local work. Existing note IDs win unless the local note is a
    /// freshly seeded empty workspace on a clean reinstall.
    @discardableResult
    func restoreNotebookBackup(from archive: URL) throws -> NotebookBackupRestoreSummary {
        flushToDisk()
        let restore = try NotebookBackup.read(from: archive)
        ensureSystemFolders()

        // Map incoming system folders (.allNotes, .notes, .recentlyDeleted) to
        // this device's existing system folders so we never duplicate system
        // folders or orphan restored notes in an unreachable system folder UUID.
        var systemFolderMap: [UUID: UUID] = [:]
        for incoming in restore.contents.folders {
            if let kind = incoming.systemKind,
               let localSystem = folders.first(where: { $0.systemKind == kind }) {
                systemFolderMap[incoming.id] = localSystem.id
            }
        }

        let customFolders = restore.contents.folders.filter { $0.systemKind == nil }
        let importedFolderIDs = Set(customFolders.map(\.id))
        let fallbackFolderID = resolveWritableFolderID(nil)
        var skippedExistingNotes = 0
        var skippedMissingAttachments = 0
        var copiedAttachmentURLs: [URL] = []
        var stagedNotes: [Note] = []
        var replacedEmptyWorkspace = false

        do {
            for original in restore.contents.notes {
                if let existingIdx = notes.firstIndex(where: { $0.id == original.id }) {
                    if original.id == Self.workspaceNoteID,
                       Self.isUntouchedEmptyWorkspace(notes[existingIdx]),
                       !Self.isUntouchedEmptyWorkspace(original) {
                        replacedEmptyWorkspace = true
                    } else {
                        skippedExistingNotes += 1
                        continue
                    }
                }
                var note = original
                if let mappedSystemID = systemFolderMap[note.folderID] {
                    note.folderID = mappedSystemID
                } else if !importedFolderIDs.contains(note.folderID)
                            && !folders.contains(where: { $0.id == note.folderID }) {
                    note.folderID = fallbackFolderID
                }

                // Never carry pre-approved external domains or device capabilities
                // across a backup boundary without fresh consent on this device.
                if let blocks = note.codeBlocks {
                    note.codeBlocks = blocks.map { block in
                        var sanitized = block
                        sanitized.runtime?.allowedDomains = []
                        sanitized.runtime?.allowedCapabilities = []
                        sanitized.runtime?.repairAttempts = 0
                        sanitized.runtime?.lastRepairSummary = nil
                        return sanitized
                    }
                }

                var restoredAttachments: [NoteAttachment] = []
                for attachment in note.attachments {
                    guard let data = restore.attachmentData[attachment.filename] else {
                        skippedMissingAttachments += 1
                        continue
                    }
                    let ext = URL(fileURLWithPath: attachment.filename).pathExtension
                    let filename = UUID().uuidString + (ext.isEmpty ? "" : ".\(ext)")
                    let destination = attachmentsDir.appendingPathComponent(filename)
                    try data.write(to: destination, options: .atomic)
                    copiedAttachmentURLs.append(destination)
                    restoredAttachments.append(NoteAttachment(id: attachment.id,
                                                              filename: filename,
                                                              createdAt: attachment.createdAt))
                }
                note.attachments = restoredAttachments
                stagedNotes.append(note)
            }
        } catch {
            for url in copiedAttachmentURLs { try? FileManager.default.removeItem(at: url) }
            throw error
        }

        var importedFolders = 0
        for var folder in customFolders where !folders.contains(where: { $0.id == folder.id }) {
            if let pid = folder.parentID, let mappedParent = systemFolderMap[pid] {
                folder.parentID = mappedParent
            }
            folders.append(folder)
            importedFolders += 1
        }
        ensureSystemFolders()
        if replacedEmptyWorkspace {
            notes.removeAll { $0.id == Self.workspaceNoteID }
        }
        notes.append(contentsOf: stagedNotes)

        if selectedFolderID == nil {
            if let restoredFolder = restore.contents.selectedFolderID {
                selectedFolderID = systemFolderMap[restoredFolder] ?? restoredFolder
            }
        }
        if selectedNoteID == nil { selectedNoteID = restore.contents.selectedNoteID }
        if selectedFolder == nil { selectedFolderID = fallbackFolderID }
        if selectedNote == nil { selectedNoteID = visibleNotes().first?.id }
        scheduleSave()
        return NotebookBackupRestoreSummary(
            importedNotes: stagedNotes.count,
            importedFolders: importedFolders,
            skippedExistingNotes: skippedExistingNotes,
            skippedMissingAttachments: skippedMissingAttachments
        )
    }

    // MARK: Persistence

    // nonisolated: encoded + written on a background queue by DebouncedSaver.
    nonisolated private struct Snapshot: Codable, @unchecked Sendable {
        var folders: [NoteFolder]
        var notes: [Note]
        var selectedFolderID: UUID?
        var selectedNoteID: UUID?
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    /// Commit any debounced work and write to disk synchronously. Called when
    /// the app is backgrounded so nothing is lost if iOS suspends or kills it
    /// before background utility queues wake up.
    func flushToDisk() {
        guard !isLoading else { return }
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "PenpalFlush")
        defer {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
            }
        }
        drawingCommitTask?.cancel()
        commitPendingDrawing()
        saveTask?.cancel()
        saveNow()
        diskSaver.flushSync()
        ConversationStore.shared.flush()
        PersonalFontStore.shared.flushAllStores()
    }

    private func saveNow() {
        // Snapshot is a value type — encode + write on a background queue so
        // big drawings never block the pen.
        let snap = Snapshot(folders: folders, notes: notes,
                            selectedFolderID: selectedFolderID,
                            selectedNoteID: selectedNoteID)
        let url = saveURL
        diskSaver.schedule {
            DebouncedSaver.write(snap, to: url, label: "NotesStore")
        }
    }

    nonisolated private static func readSnapshot(from url: URL) -> Snapshot? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return nil
        }
        if let data = try? Data(contentsOf: url),
           let snap = try? JSONDecoder().decode(Snapshot.self, from: data),
           !snap.folders.isEmpty {
            return snap
        }
        // Quarantine unreadable/corrupt store file before `seed()` writes a
        // fresh workspace so user data is never destroyed without a backup copy.
        let stamp = Int(Date().timeIntervalSince1970)
        let quarantine = url.deletingLastPathComponent()
            .appendingPathComponent("notes_store.corrupt-\(stamp).json")
        try? fm.copyItem(at: url, to: quarantine)
        return nil
    }

    private func apply(_ snap: Snapshot) {
        folders = snap.folders
        notes = snap.notes
        migrateRemovingDeprecatedSystemFolders()
        ensureSystemFolders()
        purgeGuidePagesIfPresent()
        selectedFolderID = snap.selectedFolderID ?? folders.first(where: { $0.systemKind == .notes })?.id
        selectedNoteID = snap.selectedNoteID
        if selectedFolder == nil {
            selectedFolderID = folders.first(where: { $0.systemKind == .notes })?.id
        }
        if selectedNoteID == nil {
            selectedNoteID = visibleNotes().first?.id
        }
    }

    /// Quick Notes + Shared are no longer used — strip them and rehome any notes.
    private func migrateRemovingDeprecatedSystemFolders() {
        let deprecated = folders.filter { $0.systemKind == .quickNotes || $0.systemKind == .shared }
        guard !deprecated.isEmpty else { return }
        let fallback = folders.first(where: { $0.systemKind == .notes })?.id
        let ids = Set(deprecated.map(\.id))
        if let fallback {
            for i in notes.indices where ids.contains(notes[i].folderID) {
                notes[i].folderID = fallback
            }
        }
        folders.removeAll { ids.contains($0.id) }
    }

    private func ensureSystemFolders() {
        let kinds: [NoteFolder.SystemFolderKind] = [.allNotes, .notes, .recentlyDeleted]
        for kind in kinds {
            if !folders.contains(where: { $0.systemKind == kind }) {
                folders.append(systemFolder(kind))
            }
        }
    }

    private func systemFolder(_ kind: NoteFolder.SystemFolderKind) -> NoteFolder {
        switch kind {
        case .allNotes:
            return NoteFolder(name: "All Notes", sortOrder: -30, systemKind: .allNotes)
        case .notes:
            return NoteFolder(name: "Notes", sortOrder: -20, systemKind: .notes)
        case .recentlyDeleted:
            return NoteFolder(name: "Recently Deleted", sortOrder: 9_999, systemKind: .recentlyDeleted)
        case .quickNotes, .shared:
            return NoteFolder(name: "", sortOrder: 0)
        }
    }

    /// Automatically clears any legacy "Penpal Guide" folder and guiding chapter notes
    /// so the library remains clean and personal.
    private func purgeGuidePagesIfPresent() {
        let guideFolderID = UUID(uuidString: "5E1C0A00-0000-4000-8000-000000000000")!
        let guideNoteIDs: Set<UUID> = Set((1...12).compactMap {
            UUID(uuidString: String(format: "5E1C0A00-0000-4000-8000-%012d", $0))
        })

        let hasGuideFolder = folders.contains { $0.id == guideFolderID }
        let hasGuideNotes = notes.contains {
            guideNoteIDs.contains($0.id) || $0.folderID == guideFolderID
        }

        if hasGuideFolder || hasGuideNotes {
            folders.removeAll { $0.id == guideFolderID }
            notes.removeAll {
                guideNoteIDs.contains($0.id) || $0.folderID == guideFolderID
            }
            if let selF = selectedFolderID, selF == guideFolderID || !folders.contains(where: { $0.id == selF }) {
                selectedFolderID = folders.first(where: { $0.systemKind == .notes })?.id
            }
            if let selN = selectedNoteID, guideNoteIDs.contains(selN) || !notes.contains(where: { $0.id == selN }) {
                selectedNoteID = visibleNotes().first?.id ?? notes.first?.id
            }
            scheduleSave()
        }
    }

    private func seed() {
        let all = systemFolder(.allNotes)
        let notesFolder = systemFolder(.notes)
        let deleted = systemFolder(.recentlyDeleted)

        folders = [all, notesFolder, deleted]
        let workspace = Note(
            id: Self.workspaceNoteID,
            folderID: notesFolder.id,
            title: "My workspace",
            body: ""
        )
        notes = [workspace]
        selectedFolderID = notesFolder.id
        selectedNoteID = workspace.id
        saveNow()
    }
}
