import XCTest
import PencilKit
import UIKit
@testable import penpal

final class ProductionBugBashTests: XCTestCase {

    // MARK: - Interactive Runtime Policy & Sandbox

    func testNormalizePublicHostBlocksWildcardsCSPDirtAndLoopbackAliases() {
        let blocked = [
            "*.com",
            "*.jsdelivr.net",
            "example.com;img-src https://evil.example",
            "example.com 'unsafe-inline'",
            "api.localhost",
            "block-123.interactive.penpal.invalid",
            "service.onion",
            "printer.home.arpa",
            "[::ffff:127.0.0.1]",
            "127.1",
            "0177.0.0.1",
            "0x7f.0.0.0x1",
            "8.8.8.8",
            "https://user:pass@cdn.jsdelivr.net/npm/d3",
            "-bad.example.com",
            "bad-.example.com",
            "empty..label.com",
        ]
        for candidate in blocked {
            XCTAssertNil(
                InteractiveRuntimePolicy.normalizePublicHost(candidate),
                "Expected host '\(candidate)' to be rejected"
            )
        }

        XCTAssertEqual(
            InteractiveRuntimePolicy.normalizePublicHost("  HTTPS://API.Open-Meteo.com./v1/forecast "),
            "api.open-meteo.com"
        )
        XCTAssertEqual(
            InteractiveRuntimePolicy.normalizePublicHost("cdn.jsdelivr.net"),
            "cdn.jsdelivr.net"
        )
    }

    @MainActor
    func testInteractiveRuntimeStorageNormalizesGrantAndRevokeKeys() {
        let blockID = UUID()
        defer { InteractiveRuntimeStorage.clearSession(for: blockID) }

        InteractiveRuntimeStorage.allowOnce(
            .domain(host: "HTTPS://CDN.JSDELIVR.NET/npm/katex", reason: "Load math font"),
            for: blockID
        )
        XCTAssertTrue(InteractiveRuntimeStorage.domains(for: blockID).contains("cdn.jsdelivr.net"))

        InteractiveRuntimeStorage.revoke(
            .domain(host: "CDN.JSDELIVR.NET.", reason: "Revoked"),
            for: blockID
        )
        XCTAssertFalse(InteractiveRuntimeStorage.domains(for: blockID).contains("cdn.jsdelivr.net"))
        XCTAssertTrue(
            InteractiveRuntimeStorage.isDenied(
                .domain(host: "https://cdn.jsdelivr.net", reason: "Retry"),
                for: blockID
            )
        )
    }

    func testInteractiveRuntimeBridgeUsesMessageRestartAndLocksPrototypes() {
        let js = InteractiveRuntimeBridge.javaScript(domains: [], capabilities: [])
        XCTAssertFalse(js.contains("window.location.reload()"))
        XCTAssertTrue(js.contains("type: 'restart'"))
        XCTAssertTrue(js.contains("watchPosition"))
        XCTAssertTrue(js.contains("Clipboard.prototype"))
        XCTAssertTrue(js.contains("Geolocation.prototype"))
        XCTAssertTrue(js.contains("MediaDevices.prototype"))
    }

    // MARK: - CodedPaper Markdown Table & Checklist Generators

    func testTableBlockHTMLStripsOuterMarkdownPipesWithoutPhantomColumns() {
        let markdown = """
        | Planet | Moons |
        | --- | :---: |
        | Earth | 1 |
        | Mars | 2 |
        """
        let html = CodedPaper.tableBlockHTML(from: markdown)
        XCTAssertTrue(html.contains("<thead><tr><th>Planet</th><th>Moons</th></tr></thead>"))
        XCTAssertTrue(html.contains("<tbody><tr><td>Earth</td><td>1</td></tr><tr><td>Mars</td><td>2</td></tr></tbody>"))
        XCTAssertFalse(html.contains("<th></th>"))
    }

    func testChecklistBlockHTMLPreservesCheckedStateAndEscapesMarkup() {
        let markdown = """
        - [x] Review eigenvalues
        - [ ] Solve <script>alert(1)</script>
        * [X] Check summary
        """
        let html = CodedPaper.checklistBlockHTML(from: markdown)
        XCTAssertTrue(html.contains("<input type=\"checkbox\" checked><span class=\"penpal-item-text\">Review eigenvalues</span>"))
        XCTAssertTrue(html.contains("<input type=\"checkbox\"><span class=\"penpal-item-text\">Solve &lt;script&gt;alert(1)&lt;/script&gt;</span>"))
        XCTAssertTrue(html.contains("<input type=\"checkbox\" checked><span class=\"penpal-item-text\">Check summary</span>"))
    }

    // MARK: - PencilKit NaN Resilience & StrokeFont Coverage

    func testReplyInkStyleSurvivesNaNTimesWidthsAndOpacity() {
        var stroke = InkStroke(
            points: [CGPoint(x: 10, y: 20), CGPoint(x: 40, y: 25), CGPoint(x: 70, y: 22)],
            opacity: .nan,
            widths: [.nan, 2.4, .infinity],
            pointTimes: [0.0, .nan, -5.0]
        )
        let pk = ReplyInkStyle.pencilStroke(from: stroke, baseWidth: .nan, color: .black)
        XCTAssertNotNil(pk)
        if let pk {
            let times = pk.path.map(\.timeOffset)
            XCTAssertEqual(times.count, 3)
            XCTAssertTrue(times.allSatisfy(\.isFinite))
            XCTAssertLessThan(times[0], times[1])
            XCTAssertLessThan(times[1], times[2])
        }

        stroke.points[1] = CGPoint(x: CGFloat.nan, y: 20)
        XCTAssertNil(ReplyInkStyle.pencilStroke(from: stroke, baseWidth: 3, color: .black))
    }

    func testStrokeFontCoversCapitalsFQXZAndTypographicPunctuation() {
        let questionGlyph = StrokeFont.glyphs["?"]!

        for cap: Character in ["F", "Q", "X", "Z"] {
            let g = StrokeFont.glyph(for: cap)
            let maxY = g.strokes.flatMap { element -> [CGFloat] in
                switch element {
                case .poly(let pts): return pts.map(\.y)
                case .dot(_, let y): return [y]
                case .arc(_, let cy, _, let ry, _, _): return [cy + ry]
                }
            }.max() ?? 0
            XCTAssertGreaterThan(maxY, 1.4, "Expected capital \(cap) to reach cap height (> 1.4), not lowercase x-height")
        }

        for ch: Character in ["’", "“", "”", "−", "—", "[", "]", "∛"] {
            let g = StrokeFont.glyph(for: ch)
            XCTAssertFalse(
                g.width == questionGlyph.width && g.strokes.count == questionGlyph.strokes.count,
                "Expected '\(ch)' not to fall back to '?'"
            )
        }
    }

    // MARK: - MathEngine Bounds & Concurrency

    func testMathEngineBlocksRangeOOMAndHugeExponents() {
        XCTAssertNil(MathEngine.shared.solve("1:99999999"))
        XCTAssertNil(MathEngine.shared.solve("500!"))
        XCTAssertNil(MathEngine.shared.solve("9^9999"))
        XCTAssertEqual(MathEngine.shared.solve("12 * 7 ="), "84")
    }

    func testMathCorrectionTrainerHandlesMultiCharacterLowercaseMappingsSafely() {
        // Turkish capital İ lowercases to two scalars ("i\u{307}"); must return nil instead of trapping Character(_:).
        XCTAssertNil(MathCorrectionTrainer.tokens(in: "İ + 1"))
        XCTAssertEqual(MathCorrectionTrainer.tokens(in: "5 + 5 ="), ["5", "+", "5"])
    }

    // MARK: - Persistence, DebouncedSaver & API Sanitization

    func testDebouncedSaverFlushSyncExecutesImmediatelyOnce() {
        let saver = DebouncedSaver(delay: 5.0)
        var runCount = 0
        saver.schedule {
            runCount += 1
        }
        XCTAssertEqual(runCount, 0)
        saver.flushSync()
        XCTAssertEqual(runCount, 1)
        saver.flushSync()
        XCTAssertEqual(runCount, 1)
    }

    func testPenpalAPICleansTokensAndValidatesEndpoints() throws {
        XCTAssertEqual(PenpalAPI.cleanToken("  \"secret-token-123\" \n"), "secret-token-123")
        XCTAssertEqual(PenpalAPI.cleanToken("$(PENPAL_API_TOKEN)"), "")
        XCTAssertEqual(PenpalAPI.cleanToken("your_penpal_access_token_here"), "")

        XCTAssertThrowsError(try PenpalAPI.endpoint("/api/health/", baseURL: "   "))
        XCTAssertThrowsError(try PenpalAPI.endpoint("/api/health/", baseURL: "not-a-scheme.example.com"))
        let url = try PenpalAPI.endpoint("/api/health/", baseURL: "https://penpal.example.com/")
        XCTAssertEqual(url.absoluteString, "https://penpal.example.com/api/health/")
    }

    @MainActor
    func testBackupRestoreStripsInteractivePermissionsAndMapsSystemFolders() async throws {
        let store = NotesStore.shared
        await store.waitUntilLoaded()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BugBashRestore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let foreignSystemNotes = NoteFolder(
            id: UUID(),
            name: "Notes",
            systemKind: .notes
        )
        let blockID = UUID()
        let restoredNote = Note(
            folderID: foreignSystemNotes.id,
            title: "Restored Untrusted Block",
            codeBlocks: [
                CodeBlock(
                    id: blockID,
                    html: "<div>Interactive</div>",
                    kind: .interactive,
                    x: 10, y: 10, width: 280, height: 180,
                    runtime: InteractiveRuntimeMetadata(
                        title: "Sim",
                        manifest: .empty,
                        allowedDomains: ["evil.example.com"],
                        allowedCapabilities: ["camera", "microphone"]
                    )
                )
            ]
        )
        let archiveURL = try NotebookBackup.write(
            NotebookBackupContents(
                folders: [foreignSystemNotes],
                notes: [restoredNote],
                selectedFolderID: foreignSystemNotes.id,
                selectedNoteID: restoredNote.id
            ),
            attachmentsDirectory: tempDir
        )
        defer { try? FileManager.default.removeItem(at: archiveURL) }

        let summary = try store.restoreNotebookBackup(from: archiveURL)
        XCTAssertEqual(summary.importedNotes, 1)

        let imported = try XCTUnwrap(store.notes.first(where: { $0.id == restoredNote.id }))
        defer { store.deleteNote(imported.id, permanently: true) }

        let localNotesFolder = try XCTUnwrap(store.folders.first(where: { $0.systemKind == .notes }))
        XCTAssertEqual(imported.folderID, localNotesFolder.id, "Foreign system folder UUID must map to local Notes system folder")
        XCTAssertFalse(store.folders.contains(where: { $0.id == foreignSystemNotes.id }))

        let importedBlock = try XCTUnwrap(imported.codeBlocks?.first)
        XCTAssertEqual(importedBlock.runtime?.allowedDomains, [], "Restored interactive blocks must require fresh domain consent")
        XCTAssertEqual(importedBlock.runtime?.allowedCapabilities, [], "Restored interactive blocks must require fresh capability consent")
    }
}
