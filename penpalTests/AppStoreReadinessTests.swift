//
//  AppStoreReadinessTests.swift
//  penpalTests
//
//  Verifies App Store submission invariants:
//  - Third-party AI consent gating (`isCloudAIAuthorized`, grant & revoke)
//  - Registered document-type URL routing (`.penpalbackup`, `.penpalglyphs`, deep links)
//  - Safe temp staging copies and restore summary copy
//  - Bundled `PrivacyInfo.xcprivacy` declarations
//

import XCTest
@testable import penpal

final class AppStoreReadinessTests: XCTestCase {

    // MARK: - AI Cloud Consent Lifecycle

    @MainActor
    func testCloudAIRequiresExplicitConsentAndHonorsRevocation() {
        let settings = HandwritingSettings.shared
        let priorBrain = settings.useBrain
        let priorConsent = settings.aiCloudConsentGranted
        defer {
            settings.useBrain = priorBrain
            settings.aiCloudConsentGranted = priorConsent
        }

        settings.useBrain = true
        settings.aiCloudConsentGranted = false
        XCTAssertFalse(
            settings.isCloudAIAuthorized,
            "Cloud AI must NOT be authorized before explicit user consent even when useBrain is true"
        )

        settings.grantCloudAIConsent()
        XCTAssertTrue(settings.aiCloudConsentGranted)
        XCTAssertTrue(settings.useBrain)
        XCTAssertTrue(settings.isCloudAIAuthorized)

        settings.revokeCloudAIConsent()
        XCTAssertFalse(settings.aiCloudConsentGranted)
        XCTAssertFalse(settings.useBrain)
        XCTAssertFalse(settings.isCloudAIAuthorized)
    }

    // MARK: - Incoming URL & Document Type Classification

    func testIncomingURLClassificationCoversDeepLinksAndRegisteredDocuments() throws {
        XCTAssertEqual(
            PenpalDocumentImport.classify(try XCTUnwrap(URL(string: "penpal://tour"))),
            .tour
        )
        XCTAssertEqual(
            PenpalDocumentImport.classify(try XCTUnwrap(URL(string: "penpal://workspace"))),
            .workspace
        )

        let backupURL = URL(fileURLWithPath: "/tmp/My-Backup.PENPALBACKUP")
        XCTAssertEqual(PenpalDocumentImport.classify(backupURL), .notebookBackup(backupURL))

        let glyphURL = URL(fileURLWithPath: "/tmp/Alex.penpalglyphs")
        XCTAssertEqual(PenpalDocumentImport.classify(glyphURL), .glyphBank(glyphURL))

        XCTAssertEqual(
            PenpalDocumentImport.classify(try XCTUnwrap(URL(string: "https://example.com/foo.penpalbackup"))),
            .unsupported
        )
        XCTAssertEqual(
            PenpalDocumentImport.classify(URL(fileURLWithPath: "/tmp/readme.txt")),
            .unsupported
        )
    }

    func testStagingCopyPreservesContentsAndExtension() throws {
        let src = FileManager.default.temporaryDirectory
            .appendingPathComponent("TestArchive-\(UUID().uuidString).penpalbackup")
        let payload = Data("{\"hello\":\"world\"}".utf8)
        try payload.write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let staged = try PenpalDocumentImport.stagingCopy(
            of: src,
            defaultExtension: PenpalDocumentImport.notebookBackupExtension
        )
        defer { try? FileManager.default.removeItem(at: staged) }

        XCTAssertNotEqual(staged, src)
        XCTAssertEqual(staged.pathExtension, "penpalbackup")
        XCTAssertEqual(try Data(contentsOf: staged), payload)
    }

    func testFormatRestoreSummaryHandlesCountsCleanly() {
        let summary = NotebookBackupRestoreSummary(
            importedNotes: 3,
            importedFolders: 1,
            skippedExistingNotes: 2,
            skippedMissingAttachments: 1
        )
        XCTAssertEqual(
            PenpalDocumentImport.formatRestoreSummary(summary),
            "Restored 3 notes and 1 folder. 2 existing notes were kept. 1 missing attachment was skipped."
        )
    }

    // MARK: - Privacy Manifest Integrity

    func testPrivacyManifestDeclaresPhotosAndUserContentWithoutTracking() throws {
        let appBundle = Bundle(for: MagicPaperView.self)
        let manifestURL = try XCTUnwrap(
            appBundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"),
            "PrivacyInfo.xcprivacy must be bundled in penpal.app"
        )
        let data = try Data(contentsOf: manifestURL)
        let plist = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)

        let collected = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let types = Set(collected.compactMap { $0["NSPrivacyCollectedDataType"] as? String })
        XCTAssertTrue(types.contains("NSPrivacyCollectedDataTypeDeviceID"))
        XCTAssertTrue(types.contains("NSPrivacyCollectedDataTypeOtherUserContent"))
        XCTAssertTrue(types.contains("NSPrivacyCollectedDataTypePhotosorVideos"))
    }
}
