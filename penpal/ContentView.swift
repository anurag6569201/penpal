//
//  ContentView.swift
//  penpal
//
//  Apple Notes–style shell. Penpal brain only runs when the Penpal pen
//  is selected in the markup tray.
//

import SwiftUI
import PhotosUI
import PencilKit
import UniformTypeIdentifiers
import UIKit

final class PaperProxy {
    weak var view: MagicPaperView?
}

struct MagicPaper: UIViewRepresentable {
    let proxy: PaperProxy
    var settings: HandwritingSettings
    var penpalEnabled: Bool
    var smartShapesMode: Bool = false
    var pageWidth: CGFloat
    var bottomChromeInset: CGFloat = 0
    var onWritingStateChange: (Bool) -> Void
    var onThinkingChange: (Bool) -> Void
    var onReadingChange: (Bool) -> Void
    var onStatus: (String) -> Void
    var onInteractivePermissionRequest: (
        InteractivePermissionPrompt,
        @escaping (InteractivePermissionDecision) -> Void
    ) -> Void
    var onCloudAIConsentRequest: (@escaping (Bool) -> Void) -> Void
    var onPaywallRequest: (@escaping (Bool) -> Void) -> Void
    var onDrawingChange: (PKDrawing) -> Void
    var onUndoRedoChange: (Bool, Bool) -> Void
    var onGestureFeedback: (MagicPaperView.GestureFeedback) -> Void
    var onPlottableFunctionChange: (String?) -> Void
    var onPendingInkChange: (Bool) -> Void
    var onTypedTextsChange: ([TypedNoteText]) -> Void
    var onReplyInksChange: ([ReplyInk]) -> Void
    var onCodeBlocksChange: ([CodeBlock]) -> Void
    var onRequestEditCodeBlock: (CodeBlock) -> Void
    var onPageEditModeChange: (Bool) -> Void
    var onMarkupOpened: () -> Void

    func makeUIView(context: Context) -> PaperViewport {
        let viewport = PaperViewport()
        viewport.pageWidth = pageWidth
        viewport.bottomChromeInset = bottomChromeInset
        proxy.view = viewport.paperView
        apply(to: viewport.paperView)
        return viewport
    }

    func updateUIView(_ viewport: PaperViewport, context: Context) {
        viewport.pageWidth = pageWidth
        viewport.bottomChromeInset = bottomChromeInset
        apply(to: viewport.paperView)
    }

    static func dismantleUIView(_ viewport: PaperViewport, coordinator: ()) {
        viewport.paperView.teardown()
    }

    private func apply(to view: MagicPaperView) {
        view.settings = settings
        view.penpalEnabled = penpalEnabled
        view.smartShapesMode = smartShapesMode
        view.onWritingStateChange = onWritingStateChange
        view.onThinkingChange = onThinkingChange
        view.onReadingChange = onReadingChange
        view.onStatus = onStatus
        view.onInteractivePermissionRequest = onInteractivePermissionRequest
        view.onCloudAIConsentRequest = onCloudAIConsentRequest
        view.onPaywallRequest = onPaywallRequest
        view.onDrawingChange = onDrawingChange
        view.onUndoRedoChange = onUndoRedoChange
        view.onGestureFeedback = onGestureFeedback
        view.onPlottableFunctionChange = onPlottableFunctionChange
        view.onPendingInkChange = onPendingInkChange
        view.onTypedTextsChange = onTypedTextsChange
        view.onReplyInksChange = onReplyInksChange
        view.onCodeBlocksChange = onCodeBlocksChange
        view.onRequestEditCodeBlock = onRequestEditCodeBlock
        view.onPageEditModeChange = onPageEditModeChange
        view.onMarkupOpened = onMarkupOpened
    }
}

private final class PendingInteractivePermission: Identifiable {
    let prompt: InteractivePermissionPrompt
    private let completion: (InteractivePermissionDecision) -> Void
    private(set) var resolved = false
    var id: UUID { prompt.id }

    init(
        prompt: InteractivePermissionPrompt,
        completion: @escaping (InteractivePermissionDecision) -> Void
    ) {
        self.prompt = prompt
        self.completion = completion
    }

    func resolve(_ decision: InteractivePermissionDecision) {
        guard !resolved else { return }
        resolved = true
        completion(decision)
    }
}

struct ContentView: View {
    @StateObject private var store = NotesStore.shared
    @StateObject private var settings = HandwritingSettings.shared
    @StateObject private var penpalStore = PenpalStore.shared
    @StateObject private var outbox = Outbox.shared
    @StateObject private var onboarding = GestureOnboarding.shared
    @StateObject private var voice = VoiceInput.shared
    @StateObject private var planner = StudyPlanner.shared
    @StateObject private var tour = TourCoordinator.shared
    /// The practice item awaiting a verdict, if one is on the page.
    @State private var practiceInProgress: (id: UUID, item: PenpalAPI.PracticeProblem)?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var pageWidth: CGFloat = 768
    @State private var windowSize: CGSize = CGSize(width: 768, height: 1024)
    @State private var editorToolbarHeight: CGFloat = 56
    @State private var toolbarSection: TourToolbarSection = .pageTools
    @State private var proxy = PaperProxy()
    @State private var navigationDrawerPresented = false
    @State private var toolsVisible = false
    @State private var penpalOn = true
    @State private var stickyHidden = true
    @State private var isWriting = false
    @State private var isThinking = false
    @State private var isReading = false
    @State private var canUndo = false
    @State private var canRedo = false
    @State private var rulerActive = false
    @State private var smartShapesOn = false
    @State private var gestureFeedback: MagicPaperView.GestureFeedback?
    @State private var showPlotSheet = false
    @State private var plotExpressionDraft = ""
    @State private var lastPlottableFunction: String?
    @State private var showQuickRenameNote = false
    @State private var quickRenameDraft = ""
    @State private var showQuickTagNote = false
    @State private var quickTagDraft = ""
    @State private var showQuickMoveNote = false
    @State private var showTraining = false
    @State private var showSettings = false
    @State private var showPrefer = false
    @State private var showMathChips = false
    @State private var hasPendingInk = false
    @State private var statusNotice: (id: UUID, message: String)?
    @State private var activePermission: PendingInteractivePermission?
    @State private var permissionQueue: [PendingInteractivePermission] = []
    @State private var showAIConsent = false
    @State private var pendingAIConsentCompletions: [(Bool) -> Void] = []
    @State private var showPaywall = false
    @State private var paywallReason: PaywallView.Reason = .upgrade
    @State private var pendingPaywallCompletions: [(Bool) -> Void] = []
    @State private var incomingBackupURL: URL?
    @State private var showIncomingBackupConfirm = false
    @State private var incomingGlyphURL: URL?
    @State private var showIncomingGlyphChoices = false
    @State private var showIncomingGlyphReplaceConfirm = false
    @State private var showShare = false
    @State private var shareItems: [Any] = []
    @State private var isPreparingShare = false
    @State private var activeLoadingOperation: (id: UUID, message: String)?
    @State private var workspaceNotice: (id: UUID, message: String)?
    @State private var isGeneratingPractice = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showPhotos = false
    /// PEN-35 — photo import uses its own picker binding, distinct from the
    /// plain photo attachment above: a selection here is READ and rebuilt as
    /// page content (ink + image blocks), not just dropped on as a picture.
    @State private var importPhotoItem: PhotosPickerItem?
    @State private var showImportPhotos = false
    /// PEN-39 — external visual input. Kept separate from PEN-35 because this
    /// asks a capability to respond; it does not rebuild the photo as a page.
    @State private var visionPhotoItem: PhotosPickerItem?
    @State private var showVisionPhotos = false
    @State private var showVisionCamera = false
    @State private var loadedNoteID: UUID?
    @State private var bodyText: String = ""
    @State private var titleText: String = ""
    /// Page edit mode: arrange/edit embedded code blocks (move/resize/edit).
    @State private var pageEditMode = false
    /// The code block currently being edited in the source sheet, if any.
    @State private var editingCodeBlock: CodeBlock?
    /// Whether the Block Studio is expanded to a full-screen cover. Off by
    /// default so editing stays a modal layered over the notes page.
    @State private var studioFullScreen = false

    /// The Studio is presented as a sheet unless the user asks for full view;
    /// these bindings route the same `editingCodeBlock` to whichever container
    /// is active so toggling `studioFullScreen` swaps between them in place.
    private var studioSheetItem: Binding<CodeBlock?> {
        Binding(
            get: { studioFullScreen ? nil : editingCodeBlock },
            set: { if $0 == nil { editingCodeBlock = nil; studioFullScreen = false } }
        )
    }

    private var studioFullScreenItem: Binding<CodeBlock?> {
        Binding(
            get: { studioFullScreen ? editingCodeBlock : nil },
            set: { if $0 == nil { editingCodeBlock = nil; studioFullScreen = false } }
        )
    }

    /// Persist a Studio edit to the page and keep `editingCodeBlock` in sync so
    /// swapping sheet ↔ full view carries the latest content across.
    private func studioSave(_ updated: CodeBlock) {
        proxy.view?.updateCodeBlock(updated)
        if editingCodeBlock?.id == updated.id { editingCodeBlock = updated }
    }
    @FocusState private var titleFocused: Bool
    @FocusState private var bodyFocused: Bool

    // Warm Paper: one accent for the whole app. The previous Notes-yellow
    // chrome made Penpal's indigo presence read as a third-party add-on
    // inside someone else's app; now the shell and the pen are one hand.
    private let accent = Pen.inkAccent
    private let editorToolbarTopInset: CGFloat = 8
    private let toolbarToStickyNoteGap: CGFloat = 16
    @State private var penpalDockHeight: CGFloat = 48
    private var penpalBarClearance: CGFloat { penpalDockHeight + 12 }
    private let stackedOverlayGap: CGFloat = 54

    private var isCompactWidth: Bool { windowSize.width < 520 }
    private var isShortWindow: Bool { windowSize.height < 520 }
    private var effectiveBottomChromeInset: CGFloat {
        var inset: CGFloat = 24
        if penpalOn { inset = max(inset, penpalBarClearance + 24) }
        if mathChipsVisible { inset += stackedOverlayGap }
        if toolsVisible { inset = max(inset, 128) }
        return inset
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let isCompact = geometry.size.width < 520
                let isShort = geometry.size.height < 520
                let drawerLeading: CGFloat = isCompact ? 8 : 12
                let drawerWidth = min(380, max(240, geometry.size.width - (isCompact ? 24 : 32)))
                let stickyTop = geometry.safeAreaInsets.top
                    + editorToolbarTopInset
                    + editorToolbarHeight
                    + (isShort ? 8 : toolbarToStickyNoteGap)

                ZStack(alignment: .leading) {
                    editorDetail(
                        stickyNoteTop: stickyTop,
                        availableSize: geometry.size
                    )

                    Color.clear
                        .background(Pen.scrim)
                        .opacity(navigationDrawerPresented ? 1 : 0)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { closeNavigationDrawer() }
                        .allowsHitTesting(navigationDrawerPresented)
                        .accessibilityHidden(true)

                    NavigationDrawerView(
                        store: store,
                        isPresented: navigationDrawerPresented,
                        onSelectNote: { noteID in
                            store.selectNote(noteID)
                            closeNavigationDrawer()
                        },
                        onNewNote: {
                            _ = store.createNote(in: store.selectedFolderID)
                            closeNavigationDrawer()
                        },
                        onClose: closeNavigationDrawer
                    )
                    .frame(width: drawerWidth)
                    .padding(.leading, drawerLeading)
                    .padding(.vertical, isShort ? 6 : 12)
                    .offset(x: navigationDrawerPresented ? 0 : -(drawerWidth + drawerLeading + 16))
                    .opacity(navigationDrawerPresented ? 1 : 0.7)
                    .allowsHitTesting(navigationDrawerPresented)
                    .accessibilityHidden(!navigationDrawerPresented)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear { windowSize = geometry.size }
                .onChange(of: geometry.size) { _, newSize in
                    windowSize = newSize
                }
            }
        }
        .tint(accent)
        .toolbar(.hidden, for: .navigationBar)
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if store.selectedNote != nil && !navigationDrawerPresented {
                    editorFloatingToolbar
                        .onGeometryChange(for: CGFloat.self) { geometry in
                            geometry.size.height
                        } action: { height in
                            editorToolbarHeight = height
                        }
                        .padding(.top, editorToolbarTopInset)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let feedback = gestureFeedback {
                    gestureFeedbackPill(feedback)
                        .id(feedback.id)
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else if let notice = statusNotice {
                    statusNoticePill(notice.message)
                        .id(notice.id)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .zIndex(2)
        }
        // Keep Cmd+Z / Cmd+Shift+Z keyboard shortcuts active even though undo/redo
        // on the canvas is now gesture-based (2-finger tap / 3-finger tap).
        .background {
            Group {
                Button("Undo") { proxy.view?.undo(showFeedback: true) }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(store.selectedNote == nil || selectedIsCoded || !canUndo)
                Button("Redo") { proxy.view?.redo(showFeedback: true) }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(store.selectedNote == nil || selectedIsCoded || !canRedo)
            }
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .overlay(alignment: .bottom) {
            if tour.justCompleted {
                TourCompletionCard {
                    tour.dismissCompletion()
                }
                .padding(.bottom, penpalOn ? penpalBarClearance + 16 : 24)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(5)
            } else if let workspaceNotice {
                workspaceExtensionNotice(workspaceNotice.message)
                    .id(workspaceNotice.id)
                    .padding(.bottom, penpalOn ? penpalBarClearance + 16 : 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(5)
            }
        }
        .animation(reduceMotion ? nil : Pen.spring, value: navigationDrawerPresented)
        .animation(reduceMotion ? nil : Pen.spring, value: tour.justCompleted)
        .animation(reduceMotion ? nil : Pen.spring, value: workspaceNotice?.id)
        .animation(reduceMotion ? nil : Pen.spring, value: showPrefer)
        .animation(reduceMotion ? nil : Pen.spring, value: gestureFeedback?.id)
        .animation(reduceMotion ? nil : Pen.spring, value: statusNotice?.id)
        .onAppear(perform: handleAppear)
        .onOpenURL(perform: handleOpenURL)
        .onChange(of: store.isLoading) { _, loading in
            if !loading {
                syncEditorFromStore(force: true)
            }
        }
        .onChange(of: store.selectedNoteID) { _, _ in
            syncEditorFromStore(force: true)
        }
        .onChange(of: scenePhase) { _, phase in
            handleScenePhaseChange(phase)
        }
        .onChange(of: penpalOn) { _, on in
            handlePenpalOnChange(on)
        }
        .onChange(of: settings.capability) { _, _ in
            handleCapabilityChange()
        }
        .onChange(of: store.selectedNoteID) { _, _ in
            showMathChips = false
        }
        .onChange(of: photoItem) { _, item in
            Task { await importPhoto(item) }
        }
        .onChange(of: importPhotoItem) { _, item in
            Task { await importPageFromPhoto(item) }
        }
        .onChange(of: visionPhotoItem) { _, item in
            Task { await respondToVisionPhoto(item) }
        }
        .onChange(of: voice.errorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            presentStatus(message)
        }
        .sheet(isPresented: $showTraining) {
            CalibrationView(
                tourMode: tour.isActive && tour.currentStep.id == "training",
                onTourContinue: {
                    showTraining = false
                    continueTourAfterSheet(stepID: "training")
                },
                onTourSkip: {
                    tour.skip()
                    showTraining = false
                }
            )
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
                .interactiveDismissDisabled(true)
                .presentationBackground(Pen.paper)
        }
        .sheet(isPresented: $showSettings) {
            PenpalSettingsView(
                settings: settings,
                onStatus: { message in
                    presentStatus(message)
                },
                tourMode: tour.isActive && tour.currentStep.id == "settings",
                onTourContinue: {
                    showSettings = false
                    continueTourAfterSheet(stepID: "settings")
                },
                onTourSkip: {
                    tour.skip()
                    showSettings = false
                }
            )
            .presentationDetents([.medium, .large])
            .presentationBackground(Pen.paper)
            .interactiveDismissDisabled(tour.isActive && tour.currentStep.id == "settings")
        }
        .sheet(isPresented: $showShare) {
            ActivityView(items: shareItems)
        }
        .sheet(item: $activePermission) { pending in
            InteractivePermissionView(prompt: pending.prompt) { decision in
                finishPermission(pending, decision: decision)
            }
            .onDisappear {
                if !pending.resolved {
                    finishPermission(pending, decision: .deny)
                }
            }
        }
        .modifier(ConsentAndImportModifiers(
            settings: settings,
            penpalStore: penpalStore,
            showAIConsent: $showAIConsent,
            hasPendingConsentCallbacks: { !pendingAIConsentCompletions.isEmpty },
            onAllowConsent: {
                settings.grantCloudAIConsent()
                resolveCloudAIConsent(granted: true)
            },
            onDeclineConsent: {
                settings.useBrain = false
                resolveCloudAIConsent(granted: false)
                presentStatus("Offline mode — on-device \"=\" math and notes stay on this device.")
            },
            onConsentDisappear: {
                resolveCloudAIConsent(granted: settings.isCloudAIAuthorized)
            },
            showPaywall: $showPaywall,
            paywallReason: paywallReason,
            hasPendingPaywallCallbacks: { !pendingPaywallCompletions.isEmpty },
            onPaywallUnlocked: {
                resolvePaywall(unlocked: true)
                presentStatus("Welcome to Penpal Pro — unlimited Ink Illustrations & Studio tools are active.")
            },
            onPaywallDismiss: {
                let wasLimit = paywallReason == .dailyLimitReached
                resolvePaywall(unlocked: penpalStore.isPro)
                if wasLimit && !penpalStore.isPro {
                    presentStatus("You’ve used today’s \(PenpalStore.freeDailyStudioLimit) free Studio creations — Penpal writing and math stay free anytime.")
                }
            },
            showIncomingBackupConfirm: $showIncomingBackupConfirm,
            showIncomingGlyphChoices: $showIncomingGlyphChoices,
            showIncomingGlyphReplaceConfirm: $showIncomingGlyphReplaceConfirm,
            onRestoreBackup: restoreIncomingNotebookBackup,
            onCancelBackup: clearIncomingBackupURL,
            onImportGlyphNew: importIncomingGlyphAsNewHand,
            onImportGlyphReplace: importIncomingGlyphReplacingActive,
            onCancelGlyph: clearIncomingGlyphURL
        ))
        .sheet(item: studioSheetItem) { block in
            BlockStudioView(block: block, expanded: $studioFullScreen, onSave: studioSave)
                .presentationBackground(Pen.paper)
        }
        .fullScreenCover(item: studioFullScreenItem) { block in
            BlockStudioView(block: block, expanded: $studioFullScreen, onSave: studioSave)
                .background(Pen.paper.ignoresSafeArea())
        }
        .fullScreenCover(isPresented: $showVisionCamera) {
            CameraCaptureView { image in
                showVisionCamera = false
                if let image {
                    proxy.view?.respondToExternalPhoto(image)
                }
            }
            .ignoresSafeArea()
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItem, matching: .images)
        .photosPicker(isPresented: $showImportPhotos, selection: $importPhotoItem, matching: .images)
        .photosPicker(isPresented: $showVisionPhotos, selection: $visionPhotoItem, matching: .images)
        .modifier(QuickNoteAndMathModifiers(
            store: store,
            proxy: proxy,
            titleText: $titleText,
            showPlotSheet: $showPlotSheet,
            plotExpressionDraft: $plotExpressionDraft,
            showQuickRenameNote: $showQuickRenameNote,
            quickRenameDraft: $quickRenameDraft,
            showQuickTagNote: $showQuickTagNote,
            quickTagDraft: $quickTagDraft,
            showQuickMoveNote: $showQuickMoveNote,
            quickMoveSheet: { quickMoveNoteSheet }
        ))
        .onChange(of: tour.preparation) { _, preparation in
            handleTourPrepare(preparation?.actions ?? [])
        }
        .overlayPreferenceValue(TourAnchorKey.self) { anchors in
            makeSpotlightOverlay(anchors: anchors)
        }
    }

    private func handleTourPrepare(_ actions: [TourPrepare]) {
        for action in actions {
            switch action {
            case .showTools(let show):
                toolsVisible = show
                proxy.view?.setToolsVisible(show)
            case .penpal(let on):
                withAnimation(reduceMotion ? nil : Pen.spring) {
                    penpalOn = on
                }
            case .capability(let cap):
                settings.capability = cap
            case .toolbarSection(let section):
                toolbarSection = section
            case .openSidebar(let open):
                withAnimation(reduceMotion ? nil : Pen.spring) {
                    navigationDrawerPresented = open
                }
            case .showTraining(let show):
                showTraining = show
            case .showSettings(let show):
                showSettings = show
            }
        }
    }

    private func continueTourAfterSheet(stepID: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard tour.isActive, tour.currentStep.id == stepID else { return }
            tour.next()
        }
    }

    @ViewBuilder
    private func makeSpotlightOverlay(anchors: [TourAnchorID: Anchor<CGRect>]) -> some View {
        GeometryReader { geometry in
            SpotlightOverlay(
                coordinator: tour,
                anchors: anchors,
                proxy: geometry,
                drawerPresented: navigationDrawerPresented
            )
        }
        .ignoresSafeArea()
    }

    private func handleAppear() {
        syncEditorFromStore(force: true)
    }

    private func handleOpenURL(_ url: URL) {
        switch PenpalDocumentImport.classify(url) {
        case .tour:
            Task { @MainActor in
                await store.waitUntilLoaded()
                tour.start(fromBeginning: true)
            }

        case .workspace:
            Task { @MainActor in
                await store.waitUntilLoaded()
                store.openWorkspace()
            }

        case .notebookBackup(let fileURL):
            do {
                let staged = try PenpalDocumentImport.stagingCopy(
                    of: fileURL,
                    defaultExtension: PenpalDocumentImport.notebookBackupExtension
                )
                clearIncomingBackupURL()
                incomingBackupURL = staged
                Task { @MainActor in
                    await store.waitUntilLoaded()
                    showIncomingBackupConfirm = true
                }
            } catch {
                presentStatus("Couldn’t open that notebook backup.")
            }

        case .glyphBank(let fileURL):
            do {
                let staged = try PenpalDocumentImport.stagingCopy(
                    of: fileURL,
                    defaultExtension: PenpalDocumentImport.glyphBankExtension
                )
                clearIncomingGlyphURL()
                incomingGlyphURL = staged
                showIncomingGlyphChoices = true
            } catch {
                presentStatus("Couldn’t open that handwriting file.")
            }

        case .unsupported:
            break
        }
    }

    private func requestCloudAIConsent(completion: @escaping (Bool) -> Void) {
        if settings.aiCloudConsentGranted {
            completion(settings.isCloudAIAuthorized)
            return
        }
        pendingAIConsentCompletions.append(completion)
        if !showAIConsent {
            showAIConsent = true
        }
    }

    private func resolveCloudAIConsent(granted: Bool) {
        showAIConsent = false
        let callbacks = pendingAIConsentCompletions
        pendingAIConsentCompletions.removeAll()
        for callback in callbacks {
            callback(granted)
        }
        if granted {
            Outbox.shared.drain(settings: settings)
        }
    }

    private func requestPaywall(reason: PaywallView.Reason = .dailyLimitReached,
                                completion: @escaping (Bool) -> Void) {
        if penpalStore.canUse(.proStudio) && reason == .dailyLimitReached {
            completion(true)
            return
        }
        paywallReason = reason
        pendingPaywallCompletions.append(completion)
        if !showPaywall {
            showPaywall = true
        }
    }

    private func resolvePaywall(unlocked: Bool) {
        showPaywall = false
        let callbacks = pendingPaywallCompletions
        pendingPaywallCompletions.removeAll()
        for callback in callbacks {
            callback(unlocked)
        }
    }

    private func clearIncomingBackupURL() {
        if let url = incomingBackupURL {
            try? FileManager.default.removeItem(at: url)
            incomingBackupURL = nil
        }
    }

    private func clearIncomingGlyphURL() {
        if let url = incomingGlyphURL {
            try? FileManager.default.removeItem(at: url)
            incomingGlyphURL = nil
        }
    }

    private func restoreIncomingNotebookBackup() {
        guard let url = incomingBackupURL else { return }
        defer { clearIncomingBackupURL() }
        do {
            let summary = try store.restoreNotebookBackup(from: url)
            presentStatus(PenpalDocumentImport.formatRestoreSummary(summary))
        } catch {
            presentStatus("Couldn’t restore that notebook backup.")
        }
    }

    private func importIncomingGlyphAsNewHand() {
        guard let url = incomingGlyphURL else { return }
        defer { clearIncomingGlyphURL() }
        do {
            let profile = try HandProfiles.shared.importGlyphBank(from: url, named: "")
            presentStatus("Imported “\(profile.name)” — \(PersonalFontStore.shared.trainingSummary).")
        } catch {
            presentStatus("Couldn’t import that handwriting file.")
        }
    }

    private func importIncomingGlyphReplacingActive() {
        guard let url = incomingGlyphURL else { return }
        defer { clearIncomingGlyphURL() }
        do {
            try PersonalFontStore.shared.installGlyphBank(from: url)
            presentStatus("Replaced “\(HandProfiles.shared.active?.name ?? "hand")” — \(PersonalFontStore.shared.trainingSummary).")
        } catch {
            presentStatus("Couldn’t import that handwriting file.")
        }
    }

    private func handleScenePhaseChange(_ phase: ScenePhase) {
        if phase == .background {
            if voice.isListening {
                voice.stop(commit: false)
            }
            flushEditor()
            store.flushToDisk()
        } else if phase == .inactive {
            flushEditor()
            store.flushToDisk()
        }
    }

    private func handlePenpalOnChange(_ on: Bool) {
        if on {
            proxy.view?.prepareForPenpalActivation()
            onboarding.offerIfAppropriate(
                penpalOn: true,
                usesBoxTrigger: usesBoxTrigger,
                hasInk: !(store.selectedNote?.drawing.strokes.isEmpty ?? true))
        } else {
            showMathChips = false
            proxy.view?.dismissPromptChip(animated: false, snooze: false)
            onboarding.dismiss()
        }
    }

    private func handleCapabilityChange() {
        showMathChips = false
        proxy.view?.dismissPromptChip(animated: true, snooze: false)
        if penpalOn {
            onboarding.offerIfAppropriate(
                penpalOn: true,
                usesBoxTrigger: usesBoxTrigger,
                hasInk: !(store.selectedNote?.drawing.strokes.isEmpty ?? true))
        }
    }

    private func enqueuePermission(
        _ prompt: InteractivePermissionPrompt,
        completion: @escaping (InteractivePermissionDecision) -> Void
    ) {
        let pending = PendingInteractivePermission(
            prompt: prompt,
            completion: completion
        )
        if activePermission == nil {
            activePermission = pending
        } else {
            permissionQueue.append(pending)
        }
    }

    private func finishPermission(
        _ pending: PendingInteractivePermission,
        decision: InteractivePermissionDecision
    ) {
        guard !pending.resolved else { return }
        if activePermission?.id == pending.id {
            activePermission = nil
        } else {
            permissionQueue.removeAll { $0.id == pending.id }
        }
        pending.resolve(decision)
        guard activePermission == nil, !permissionQueue.isEmpty else { return }
        let next = permissionQueue.removeFirst()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            activePermission = next
        }
    }

    // MARK: - Editor detail

    private func editorDetail(stickyNoteTop: CGFloat, availableSize: CGSize) -> some View {
        let shortWindow = availableSize.height < 520
        let veryShortWindow = availableSize.height < 380
        return ZStack(alignment: .bottom) {
            Pen.paper.ignoresSafeArea()

            if store.isLoading {
                notebookLoadingView
            } else if let note = store.selectedNote {
                if note.isCoded {
                    // Coded paper: the note is a rendered HTML page, not a canvas.
                    CodedPaperView(store: store)
                } else {
                    noteSurface(stickyNoteTop: stickyNoteTop, availableSize: availableSize)
                        .tourAnchor(.page)

                    if penpalOn {
                        PenpalControlBar(
                            settings: settings,
                            activityPhase: penpalActivityPhase,
                            statusText: penpalStatusText,
                            hasPendingInk: hasPendingInk,
                            isVoiceListening: voice.isListening,
                            rulerActive: rulerActive,
                            smartShapesActive: smartShapesOn,
                            onAsk: { proxy.view?.replyNow() },
                            onCheckWork: { proxy.view?.checkMyWorking() },
                            onSolveWholePage: { proxy.view?.solveWholePageAsWorksheet() },
                            onPlotGraph: {
                                plotExpressionDraft = lastPlottableFunction ?? ""
                                showPlotSheet = true
                            },
                            onToggleRuler: {
                                rulerActive.toggle()
                                proxy.view?.setRulerActive(rulerActive)
                            },
                            onToggleSmartShapes: toggleSmartShapesMode,
                            onToggleVoice: toggleVoiceInput,
                            onToggleAutoFlow: toggleAutoFlow,
                            onStopVoice: {
                                voice.stop()
                            },
                            onVisionCamera: openVisionCamera,
                            onVisionPhoto: { showVisionPhotos = true },
                            onClose: {
                                withAnimation(reduceMotion ? nil : Pen.spring) { penpalOn = false }
                            }
                        )
                            .onGeometryChange(for: CGFloat.self) { geometry in
                                geometry.size.height
                            } action: { height in
                                penpalDockHeight = height
                            }
                            .padding(.bottom, shortWindow ? 2 : 6)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    if mathChipsVisible {
                        mathFollowUpBar
                            .padding(.bottom, penpalBarClearance)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    // PEN-33 — taught on the page, once, and only when there
                    // is nothing to interrupt (hidden on ultra-short windows so it
                    // never overlaps the top toolbar).
                    if onboarding.isShowing && !tour.isActive && !veryShortWindow {
                        BoxGestureHint(
                            sample: boxHintSample,
                            message: boxHintMessage,
                            accessibilityHint: boxHintAccessibility
                        ) { onboarding.dismiss() }
                            .padding(.bottom, shortWindow
                                     ? penpalBarClearance + 10
                                     : penpalBarClearance + stackedOverlayGap)
                            .transition(.scale(scale: 0.94).combined(with: .opacity))
                    }

                    if showPrefer, settings.replyStyle == "hand", !isWriting, !isThinking, !veryShortWindow {
                        preferenceBar
                            .padding(.bottom,
                                     (penpalOn ? penpalBarClearance : 28)
                                     + (mathChipsVisible ? stackedOverlayGap : 0))
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            } else {
                noNoteSelectedView
            }
        }
        // The editor owns its top controls as a floating overlay so the ruled
        // page can scroll beneath them without reserving a navigation-bar row.
        .ignoresSafeArea(.container, edges: .top)
        .overlay(alignment: .bottom) {
            if let activeLoadingOperation {
                operationProgress(activeLoadingOperation.message)
                    .padding(.bottom, penpalOn ? penpalBarClearance + 12 : 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(4)
            }
        }
        .animation(reduceMotion ? nil : Pen.spring, value: penpalOn)
        .animation(reduceMotion ? nil : Pen.spring, value: mathChipsVisible)
    }

    private var notebookLoadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
                .tint(Pen.inkAccent)
            Text("Opening your notebook…")
                .font(Pen.sub)
                .foregroundStyle(Pen.inkFaded)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Opening your notebook")
    }

    private func operationProgress(_ message: String) -> some View {
        HStack(spacing: 9) {
            ProgressView()
                .controlSize(.small)
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Pen.inkPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Pen.paperRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Pen.inkPrimary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.1), radius: 10, y: 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(message)
        .allowsHitTesting(false)
    }

    private func workspaceExtensionNotice(_ message: String) -> some View {
        Label(message, systemImage: "arrow.down.to.line.compact")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Pen.inkPrimary)
            .padding(.horizontal, 16)
            .frame(minHeight: 42)
            .background(Pen.paperRaised, in: Capsule())
            .overlay(Capsule().strokeBorder(Pen.inkPrimary.opacity(0.08), lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
            .accessibilityElement(children: .combine)
            .allowsHitTesting(false)
    }

    private func beginLoadingOperation(_ message: String) -> UUID {
        let id = UUID()
        withAnimation(reduceMotion ? nil : Pen.spring) {
            activeLoadingOperation = (id, message)
        }
        return id
    }

    private func finishLoadingOperation(_ id: UUID) {
        guard activeLoadingOperation?.id == id else { return }
        withAnimation(reduceMotion ? nil : Pen.spring) {
            activeLoadingOperation = nil
        }
    }

    /// Recovery state only. Normal launch creates and selects the workspace
    /// before this view becomes interactive.
    private var noNoteSelectedView: some View {
        VStack(spacing: 16) {
            PenBrandMark(size: 52)
                .font(.system(size: 42, weight: .regular))
                .foregroundStyle(Pen.inkAccent)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text("Your workspace is almost ready")
                    .font(Pen.titleSerif)
                    .foregroundStyle(Pen.inkPrimary)
                Text("Reopen the single Penpal page and keep writing where you left off.")
                    .font(Pen.sub)
                    .foregroundStyle(Pen.inkFaded)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 10) {
                Button(action: { store.openWorkspace() }) {
                    Label("Open workspace", systemImage: "arrow.right")
                }
                .buttonStyle(PenPrimaryButtonStyle())
            }
        }
        .padding(24)
        .frame(maxWidth: 380)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Ink-only toolbar actions don't apply when the note is a coded paper.
    private var selectedIsCoded: Bool { store.selectedNote?.isCoded == true }

    /// One compact control rail for the one persistent workspace. Narrow
    /// windows keep every full-size control in a horizontal scroller.
    private var editorFloatingToolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                workspaceIdentityPill
                Spacer(minLength: 8)
                pageToolsPill
                historyPill
                documentPill
            }
            .padding(.horizontal, 12)

            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        workspaceIdentityPill
                        pageToolsPill.id(TourToolbarSection.pageTools)
                        historyPill.id(TourToolbarSection.history)
                        documentPill.id(TourToolbarSection.document)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 12)
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
                .onChange(of: toolbarSection) { _, section in
                    withAnimation(reduceMotion ? nil : Pen.spring) {
                        reader.scrollTo(section, anchor: .center)
                    }
                }
            }
        }
        .accessibilityLabel("Workspace tools")
        .frame(height: 56, alignment: .top)
    }

    private var workspaceIdentityPill: some View {
        let activeNote = store.selectedNote
        let activeFolder = activeNote.flatMap { store.folder(for: $0.folderID) }
        let noteHeading = activeNote?.displayTitle ?? "penpal"
        let folderSubtitle = activeFolder?.name ?? "workspace"

        return HStack(spacing: 0) {
            Button {
                if let note = store.selectedNote {
                    store.selectedFolderID = note.folderID
                }
                withAnimation(reduceMotion ? nil : Pen.spring) {
                    navigationDrawerPresented = true
                }
                TourEventBus.shared.emit(.workspaceOpened)
            } label: {
                HStack(spacing: 7) {
                    PenBrandMark(size: 26)
                    VStack(alignment: .leading, spacing: -1) {
                        HStack(spacing: 4) {
                            Text(noteHeading)
                                .font(.system(.subheadline, design: .serif, weight: .semibold))
                                .lineLimit(1)
                                .frame(maxWidth: isCompactWidth ? 92 : 150, alignment: .leading)
                            if activeNote?.pinned == true {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(Pen.inkAccent)
                            }
                        }
                        Text(folderSubtitle)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Pen.inkFaded)
                            .lineLimit(1)
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 8)
                .frame(height: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tourAnchor(.workspace)
            .contextMenu {
                if let note = activeNote {
                    Button("New Note", systemImage: "square.and.pencil") {
                        flushEditor()
                        _ = store.createNote(in: note.folderID)
                    }
                    Divider()
                    Button("Rename Note…", systemImage: "pencil") {
                        quickRenameDraft = note.title.isEmpty ? note.displayTitle : note.title
                        showQuickRenameNote = true
                    }
                    Button("Edit Tags…", systemImage: "tag") {
                        quickTagDraft = note.normalizedTags.joined(separator: ", ")
                        showQuickTagNote = true
                    }
                    Button("Move to Folder…", systemImage: "folder") {
                        showQuickMoveNote = true
                    }
                    Button(note.pinned ? "Unpin Note" : "Pin Note",
                           systemImage: note.pinned ? "pin.slash" : "pin") {
                        store.setPinned(!note.pinned, for: note.id)
                    }
                    Button("Duplicate Note", systemImage: "plus.square.on.square") {
                        flushEditor()
                        if let copy = store.duplicateNote(note.id) {
                            store.selectNote(copy.id)
                        }
                    }
                    let recents = store.recentNotes(limit: 6).filter { $0.id != note.id }
                    if !recents.isEmpty {
                        Divider()
                        Menu("Switch to Recent", systemImage: "clock") {
                            ForEach(recents) { recent in
                                Button {
                                    store.selectNote(recent.id)
                                } label: {
                                    Text(recent.displayTitle)
                                }
                            }
                        }
                    }
                }
            }

            Divider()
                .frame(height: 20)

            Button {
                Pen.tapHaptic()
                flushEditor()
                _ = store.createNote(in: activeNote?.folderID ?? store.selectedFolderID)
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Pen.inkAccent)
                    .frame(width: 40, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Create New Note")
        }
        .foregroundStyle(Pen.inkPrimary)
        .background(Pen.paperRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Pen.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.07), radius: 12, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Open Penpal library, \(noteHeading) in \(folderSubtitle)")
        .accessibilityHint("Tap to open folders and notes, or long-press for quick note actions")
    }

    private var quickMoveNoteSheet: some View {
        let currentFolderID = store.selectedNote?.folderID
        return NavigationStack {
            List {
                ForEach(store.orderedMovableFolders(), id: \.folder.id) { item in
                    Button {
                        if let id = store.selectedNoteID {
                            store.moveNote(id, to: item.folder.id)
                            store.selectedFolderID = item.folder.id
                        }
                        showQuickMoveNote = false
                    } label: {
                        HStack(spacing: 10) {
                            if item.depth > 0 {
                                Spacer().frame(width: CGFloat(item.depth * 16))
                            }
                            Image(systemName: item.folder.resolvedIconName)
                                .foregroundStyle(item.folder.resolvedColor)
                                .frame(width: 22)
                            Text(item.folder.name)
                                .foregroundStyle(Pen.inkPrimary)
                            Spacer()
                            Text("\(store.recursiveNoteCount(for: item.folder))")
                                .font(.caption)
                                .foregroundStyle(Pen.inkFaded)
                            if currentFolderID == item.folder.id {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Pen.inkAccent)
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Pen.paper.ignoresSafeArea())
            .tint(Pen.inkAccent)
            .navigationTitle("Move Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showQuickMoveNote = false }
                }
            }
        }
    }

    private func gestureFeedbackPill(_ feedback: MagicPaperView.GestureFeedback) -> some View {
        Label(feedback.message, systemImage: feedback.icon)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(feedback.didPerform ? Pen.inkPrimary : Pen.inkFaded)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Pen.paperRaised, in: Capsule())
            .overlay(Capsule().strokeBorder(
                (feedback.didPerform ? Pen.inkAccent : Pen.inkPrimary).opacity(0.18),
                lineWidth: 0.75
            ))
            .shadow(color: .black.opacity(0.10), radius: 10, y: 4)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(feedback.message)
    }

    private func showGestureFeedback(_ feedback: MagicPaperView.GestureFeedback) {
        withAnimation(reduceMotion ? nil : Pen.spring) {
            gestureFeedback = feedback
        }
        let id = feedback.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.35) {
            guard gestureFeedback?.id == id else { return }
            withAnimation(reduceMotion ? nil : Pen.spring) {
                gestureFeedback = nil
            }
        }
    }

    private func statusNoticePill(_ message: String) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : Pen.spring) {
                statusNotice = nil
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "sparkle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Pen.inkAccent)
                Text(message)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Pen.inkPrimary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .frame(maxWidth: min(440, max(240, windowSize.width - 32)))
            .background(Pen.paperRaised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Pen.inkAccent.opacity(0.20), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.10), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(message)
        .accessibilityHint("Tap to dismiss")
    }

    /// Shows a calm, non-blocking notice banner that never steals focus from
    /// Apple Pencil (replacing the legacy blocking system alert).
    private func presentStatus(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            withAnimation(reduceMotion ? nil : Pen.spring) {
                statusNotice = nil
            }
            return
        }
        let notice = (id: UUID(), message: trimmed)
        withAnimation(reduceMotion ? nil : Pen.spring) {
            statusNotice = notice
        }
        UIAccessibility.post(notification: .announcement, argument: trimmed)
        let linger = min(5.2, max(2.8, Double(trimmed.count) * 0.055))
        DispatchQueue.main.asyncAfter(deadline: .now() + linger) {
            guard statusNotice?.id == notice.id else { return }
            withAnimation(reduceMotion ? nil : Pen.spring) {
                statusNotice = nil
            }
        }
    }

    private func toggleAutoFlow() {
        Pen.tapHaptic()
        settings.autoReplyInConversation.toggle()
        proxy.view?.dismissPromptChip(animated: true, snooze: false)
        showGestureFeedback(MagicPaperView.GestureFeedback(
            icon: settings.autoReplyInConversation ? "bolt.fill" : "bolt.slash",
            message: settings.autoReplyInConversation
                ? "Auto-reply On · Replies after a calm pause"
                : "Auto-reply Off · Tap beside your ink or Ask",
            didPerform: settings.autoReplyInConversation
        ))
    }

    private func toggleVoiceInput() {
        if voice.isListening {
            voice.stop()
        } else {
            withAnimation(reduceMotion ? nil : Pen.spring) { penpalOn = true }
            voice.start(
                locale: isLanguagePartner ? settings.targetLanguage : nil,
                convertMath: isMathematician
            ) { spoken in
                proxy.view?.sendTextMessage(spoken)
            }
        }
    }

    private func toggleSmartShapesMode() {
        Pen.tapHaptic()
        smartShapesOn.toggle()
        showGestureFeedback(MagicPaperView.GestureFeedback(
            icon: smartShapesOn ? "square.on.circle.fill" : "square.on.circle",
            message: smartShapesOn
                ? "Smart Shapes On · Instant snap"
                : (settings.drawAndHoldShapes
                   ? "Smart Shapes Off · Draw & hold active"
                   : "Smart Shapes Off"),
            didPerform: smartShapesOn
        ))
    }

    private var paperStyleIcon: String {
        switch settings.paperStyle {
        case "grid": "squareshape.split.3x3"
        case "dots": "circle.grid.3x3"
        case "ruled": "line.3.horizontal"
        default: "doc"
        }
    }

    private var historyPill: some View {
        HStack(spacing: 0) {
            Menu {
                ForEach([("grid", "Graph Grid", "squareshape.split.3x3"),
                         ("dots", "Dot Grid", "circle.grid.3x3"),
                         ("ruled", "Ruled", "line.3.horizontal"),
                         ("blank", "Blank", "doc")], id: \.0) { tag, title, icon in
                    Button {
                        settings.paperStyle = tag
                    } label: {
                        Label(title, systemImage: settings.paperStyle == tag ? "checkmark" : icon)
                    }
                }
            } label: {
                Image(systemName: paperStyleIcon)
                    .foregroundStyle(settings.paperStyle == "grid" || settings.paperStyle == "dots"
                                     ? Pen.inkAccent : Pen.inkPrimary)
                    .frame(width: 44, height: 44)
            }
            .disabled(store.selectedNote == nil || selectedIsCoded)
            .menuIndicator(.hidden)
            .accessibilityLabel("Paper Style")
            .accessibilityHint("Switch between graph grid, dot grid, ruled, and blank paper")

            Button {
                rulerActive.toggle()
                proxy.view?.setRulerActive(rulerActive)
            } label: {
                Image(systemName: rulerActive ? "ruler.fill" : "ruler")
                    .foregroundStyle(rulerActive ? Pen.inkAccent : Pen.inkPrimary)
                    .frame(width: 44, height: 44)
            }
            .disabled(store.selectedNote == nil || selectedIsCoded)
            .accessibilityLabel(rulerActive ? "Hide Straightedge Ruler" : "Show Straightedge Ruler")

            Button(action: toggleSmartShapesMode) {
                Image(systemName: smartShapesOn ? "square.on.circle.fill" : "square.on.circle")
                    .foregroundStyle(smartShapesOn ? Pen.inkAccent : Pen.inkPrimary)
                    .frame(width: 44, height: 44)
            }
            .disabled(store.selectedNote == nil || selectedIsCoded)
            .accessibilityLabel(smartShapesOn ? "Turn Off Smart Shapes Mode" : "Turn On Smart Shapes Mode")
            .accessibilityHint("Snaps lines, circles, squares, triangles, and arrows automatically on lift. Draw and hold works even when off.")

            Button {
                withAnimation(reduceMotion ? nil : Pen.spring) { stickyHidden.toggle() }
                if !stickyHidden { flushEditor() }
            } label: {
                Image(systemName: stickyHidden ? "note.text.badge.plus" : "chevron.up.circle")
                    .foregroundStyle(stickyHidden ? Pen.inkPrimary : Pen.inkAccent)
                    .frame(width: 44, height: 44)
            }
            .disabled(store.selectedNote == nil)
            .accessibilityLabel(stickyHidden ? "Show Sticky Note" : "Hide Sticky Note")
        }
        .buttonStyle(.plain)
        .frame(height: 48)
        .background(Pen.paperRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Pen.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.07), radius: 12, y: 4)
        .tourAnchor(.undo)
    }

    private var pageToolsPill: some View {
        HStack(spacing: 0) {
            Menu {
                Button("Import Page", systemImage: "doc.viewfinder") { showImportPhotos = true }
                Button("Add Attachment", systemImage: "paperclip") {
                    insertPageBlock(CodedPaper.attachmentBlockHTML, kind: .attachment, height: 280)
                }
                Divider()
                Button("Add Code Block", systemImage: "chevron.left.forwardslash.chevron.right") {
                    insertPageBlock(CodedPaper.blockStarterHTML, kind: .code, height: 300)
                }
                Button("Add Diagram", systemImage: "point.3.connected.trianglepath.dotted") {
                    insertPageBlock(CodedPaper.mermaidBlockHTML, kind: .mermaid, height: 300)
                }
                Button("Add Text Block", systemImage: "text.quote") {
                    insertPageBlock(CodedPaper.textBlockHTML, kind: .text, height: 180)
                }
                Button("Add Table Block", systemImage: "tablecells") {
                    insertPageBlock(CodedPaper.tableBlockHTML, kind: .table, height: 220)
                }
                Button("Add Checklist Block", systemImage: "checklist") {
                    insertPageBlock(CodedPaper.checklistBlockHTML, kind: .checklist, height: 210)
                }
            } label: {
                Image(systemName: "paperclip").foregroundStyle(Pen.inkPrimary)
                    .frame(width: 44, height: 44)
            }
            .disabled(store.selectedNote == nil || selectedIsCoded)
            .menuIndicator(.hidden)
            .accessibilityLabel("Insert on Page")
            .tourAnchor(.insert)

            Button {
                toolsVisible.toggle()
                proxy.view?.setToolsVisible(toolsVisible)
                if toolsVisible { bodyFocused = false }
            } label: {
                Image(systemName: toolsVisible ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle")
                    .foregroundStyle(toolsVisible ? Pen.inkAccent : Pen.inkPrimary)
                    .frame(width: 44, height: 44)
            }
            .disabled(store.selectedNote == nil || selectedIsCoded)
            .accessibilityLabel(toolsVisible ? "Hide Markup" : "Show Markup")
            .tourAnchor(.markup)

            Button {
                pageEditMode.toggle()
                proxy.view?.setPageEditMode(pageEditMode)
                if pageEditMode {
                    penpalOn = false
                    toolsVisible = false
                    proxy.view?.setToolsVisible(false)
                    bodyFocused = false
                }
            } label: {
                Image(systemName: pageEditMode ? "square.dashed.inset.filled" : "square.dashed")
                    .foregroundStyle(pageEditMode ? Pen.inkAccent : Pen.inkPrimary)
                    .frame(width: 44, height: 44)
            }
            .disabled(store.selectedNote == nil || selectedIsCoded)
            .accessibilityLabel(pageEditMode ? "Stop Arranging" : "Arrange Page")
            .tourAnchor(.arrange)

            Button {
                penpalOn.toggle()
                TourEventBus.shared.emit(.penpalToggled)
                if penpalOn {
                    if !toolsVisible {
                        toolsVisible = true
                        proxy.view?.setToolsVisible(true)
                    }
                    bodyFocused = false
                }
            } label: {
                Image(systemName: "signature")
                    .foregroundStyle(penpalOn ? Pen.inkAccent : Pen.inkPrimary)
                    .frame(width: 44, height: 44)
            }
            .disabled(store.selectedNote == nil || selectedIsCoded)
            .accessibilityLabel(penpalOn ? "Turn Off Penpal Mode" : "Turn On Penpal Mode")
            .tourAnchor(.penpal)
        }
        .buttonStyle(.plain)
        .frame(height: 48)
        .background(Pen.paperRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Pen.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.07), radius: 12, y: 4)
    }

    private var documentPill: some View {
        HStack(spacing: 0) {
            Button(action: shareCurrentNote) {
                Group {
                    if isPreparingShare {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 44, height: 44)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(Pen.inkPrimary)
                            .frame(width: 44, height: 44)
                    }
                }
            }
            .disabled(store.selectedNote == nil || isPreparingShare)
            .accessibilityLabel(isPreparingShare ? "Preparing Note to Share" : "Share Note")
            .tourAnchor(.share)

            if !tour.isCompleted {
                Button {
                    tour.start(fromBeginning: !tour.hasPreviousTake)
                } label: {
                    Image(systemName: "sparkles.rectangle.stack.fill")
                        .foregroundStyle(tour.isActive ? Pen.inkAccent : Pen.inkPrimary)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(tour.hasPreviousTake ? "Resume feature tour" : "Take the feature tour")
                .accessibilityHint("Try Penpal features directly on the workspace")
                .tourAnchor(.tour)
            }

            Menu { moreActions } label: {
                Group {
                    if isGeneratingPractice {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 44, height: 44)
                    } else {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(Pen.inkPrimary)
                            .frame(width: 44, height: 44)
                    }
                }
            }
            .disabled(store.selectedNote == nil || isGeneratingPractice)
            .menuIndicator(.hidden)
            .accessibilityLabel(isGeneratingPractice ? "Preparing Practice Problem" : "More Workspace Actions")
            .tourAnchor(.more)
        }
        .buttonStyle(.plain)
        .frame(height: 48)
        .background(Pen.paperRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Pen.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.07), radius: 12, y: 4)
    }

    private var isMathematician: Bool { settings.capability == "mathematician" }
    /// Boxing a question is an explicit send in every mode, matching Ask.
    private var usesBoxTrigger: Bool { true }
    private var isIllustrator: Bool { settings.capability == "illustrator" }
    private var isLanguagePartner: Bool { settings.capability == "language" }
    private var isDebatePartner: Bool { settings.capability == "debate" }

    private var voiceActionTitle: String {
        if voice.isListening { return "Stop Listening" }
        if isMathematician { return "Speak a Problem" }
        if isLanguagePartner {
            let langTitle = PenpalControlOptions.languages
                .first { $0.tag == settings.targetLanguage }?.title ?? "Language"
            return "Speak in \(langTitle)"
        }
        return "Speak to Penpal"
    }

    private var boxHintSample: String {
        switch settings.capability {
        case "illustrator": "a red bicycle"
        case "interactive": "a bouncing ball"
        case "mathematician": "3x + 5 = 17"
        case "debate": "schools should start later"
        case "arranger": "a DC generator, explained"
        default: "what's on your mind?"
        }
    }

    private var boxHintMessage: String {
        switch settings.capability {
        case "illustrator":
            "Write what to draw — tap Sketch beside it,\nor draw a box around it."
        case "interactive":
            "Write a request — tap Build beside it,\nor draw a box around it."
        case "mathematician":
            "Write a problem — tap Solve beside it,\nor draw a box around it."
        case "debate":
            "Write a claim — tap Counter beside it,\nor turn on Auto for live sparring."
        case "arranger":
            "Write a topic — tap Compose beside it,\nor box it to lay out the page."
        default:
            "Write a question — tap the pill beside it,\nbox any note, or turn on Auto."
        }
    }

    private var boxHintAccessibility: String {
        boxHintMessage.replacingOccurrences(of: "\n", with: " ")
    }

    private var targetLanguageTitle: String {
        PenpalControlOptions.languages.first { $0.tag == settings.targetLanguage }?.title
            ?? "language"
    }

    private var mathChipsVisible: Bool {
        penpalOn && isMathematician && showMathChips
            && !isWriting && !isThinking && !isReading
    }

    /// One-tap follow-ups after a math reply — the words the brain understands.
    private var mathFollowUpBar: some View {
        let row = HStack(spacing: 8) {
            mathChip("Explain", icon: "questionmark.circle", send: "explain")
            mathChip("Another way", icon: "arrow.triangle.branch", send: "another way")
            mathChip("Harder", icon: "flame", send: "harder")
            if let plottable = lastPlottableFunction {
                Button {
                    showMathChips = false
                    _ = proxy.view?.drawGraph(of: plottable)
                } label: {
                    Label("Graph", systemImage: "chart.xyaxis.line")
                        .font(.footnote.weight(.medium))
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(Pen.inkAccent)
                .accessibilityLabel("Graph function")
                .accessibilityHint("Plots \(plottable) onto the page in ink")
            }
            Button {
                showMathChips = false
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Pen.inkFaded)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
        }
        .fixedSize(horizontal: true, vertical: false)

        return ViewThatFits(in: .horizontal) {
            row
            ScrollView(.horizontal, showsIndicators: false) { row }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Pen.paperRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Pen.inkAccent.opacity(0.24), lineWidth: 1))
        .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
        .padding(.horizontal, 12)
    }

    private func mathChip(_ title: String, icon: String, send message: String) -> some View {
        Button {
            showMathChips = false
            proxy.view?.sendTextMessage(message)
        } label: {
            Label(title, systemImage: icon)
                .font(.footnote.weight(.medium))
                // PEN-32: cap growth rather than fixing the size. The chips
                // must scale for low vision, but unbounded growth breaks the
                // capsule row on a phone — accessibility sizes get the
                // ⋯ menu, which reflows properly.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .tint(Pen.inkAccent)
        .accessibilityLabel(title)
        .accessibilityHint("Asks Penpal to \(title.lowercased()) the last answer")
    }

    private var penpalActivityPhase: InkThinkingIndicator.Phase? {
        if isReading { return .reading }
        if isThinking { return .thinking }
        if isWriting { return .writing }
        return nil
    }

    private var penpalStatusText: String? {
        if voice.isListening {
            return voice.transcript.isEmpty ? "Listening…" : voice.transcript
        }
        if isReading { return "Reading expression…" }
        if isThinking {
            if isMathematician { return "Solving & verifying…" }
            if isIllustrator {
                switch settings.illustratorQuality {
                case "quick": return "Planning a quick sketch…"
                case "balanced": return "Rendering the sketch…"
                default: return "Building a detailed sketch…"
                }
            }
            if isLanguagePartner { return "Thinking in \(targetLanguageTitle)…" }
            if isDebatePartner { return "Finding the strongest counterpoint…" }
            return "Penpal is thinking…"
        }
        if isWriting {
            if isIllustrator && settings.illustratorQuality == "detailed" {
                return "Penpal is drawing the details…"
            }
            return isIllustrator ? "Penpal is drawing…" : "Penpal is writing…"
        }
        // PEN-12 — say plainly that work is waiting, so "I'll answer as soon
        // as we're back" is visible state rather than a promise made once.
        if outbox.hasPending {
            let n = outbox.pending.count
            return outbox.isOnline
                ? "Sending \(n) saved \(n == 1 ? "note" : "notes")…"
                : "Offline — \(n) \(n == 1 ? "note" : "notes") saved for later"
        }
        return nil
    }

    private func noteSurface(stickyNoteTop: CGFloat, availableSize: CGSize) -> some View {
        // The page (handwriting canvas) fills everything; the heading/note
        // float on top as a compact, left-aligned sticky note that never
        // blocks writing below it.
        let stickyMaxWidth = min(300, max(200, availableSize.width - 32))
        let stickyMaxHeight = max(110, availableSize.height - stickyNoteTop - effectiveBottomChromeInset - 16)
        return ZStack(alignment: .topLeading) {
            MagicPaper(
                proxy: proxy,
                settings: settings,
                penpalEnabled: penpalOn,
                smartShapesMode: smartShapesOn,
                pageWidth: pageWidth,
                bottomChromeInset: effectiveBottomChromeInset,
                onWritingStateChange: { writing in
                    isWriting = writing
                    if !writing, settings.replyStyle == "hand", penpalOn {
                        showPrefer = StyleRL.shared.hasCritic
                    }
                    // A finished math reply invites a follow-up.
                    if !writing, penpalOn, isMathematician {
                        showMathChips = true
                    }
                },
                onThinkingChange: { isThinking = $0 },
                onReadingChange: { isReading = $0 },
                onStatus: { message in
                    if message.isEmpty {
                        presentStatus("")
                        return
                    }
                    presentStatus(message)
                    isThinking = false
                },
                onInteractivePermissionRequest: { prompt, completion in
                    enqueuePermission(prompt, completion: completion)
                },
                onCloudAIConsentRequest: { completion in
                    requestCloudAIConsent(completion: completion)
                },
                onPaywallRequest: { completion in
                    requestPaywall(reason: .dailyLimitReached, completion: completion)
                },
                onDrawingChange: { drawing in
                    store.updateSelectedDrawing(drawing)
                },
                onUndoRedoChange: { u, r in
                    canUndo = u
                    canRedo = r
                },
                onGestureFeedback: { feedback in
                    showGestureFeedback(feedback)
                },
                onPlottableFunctionChange: { body in
                    lastPlottableFunction = body
                },
                onPendingInkChange: { pending in
                    hasPendingInk = pending
                },
                onTypedTextsChange: { texts in
                    store.updateSelectedTypedTexts(texts)
                },
                onReplyInksChange: { inks in
                    store.updateSelectedReplyInks(inks)
                },
                onCodeBlocksChange: { blocks in
                    store.updateSelectedCodeBlocks(blocks)
                },
                onRequestEditCodeBlock: { block in
                    editingCodeBlock = block
                },
                onPageEditModeChange: { on in
                    pageEditMode = on
                    // Match the Arrange button's side-effects so long-pressing a
                    // block into Arrange also parks writing/markup tools.
                    if on {
                        penpalOn = false
                        toolsVisible = false
                        proxy.view?.setToolsVisible(false)
                        bodyFocused = false
                    }
                },
                onMarkupOpened: {
                    // Photo import opens the markup tray itself so its ink
                    // paints — keep the toolbar button in sync.
                    toolsVisible = true
                    bodyFocused = false
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !stickyHidden {
                stickyNoteCard(maxWidth: stickyMaxWidth, maxHeight: stickyMaxHeight)
                    .padding(.leading, 12)
                    .padding(.trailing, 20)
                    // Measure the floating toolbar and safe area so the card
                    // always starts below them after rotation and resizing.
                    .padding(.top, stickyNoteTop)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : Pen.spring, value: stickyHidden)
    }

    private func stickyNoteCard(maxWidth: CGFloat, maxHeight: CGFloat) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "note.text")
                        .font(.caption2)
                    Text(store.selectedNote?.modifiedAt.formatted(date: .abbreviated, time: .shortened) ?? "")
                        .font(.caption2)
                }
                .foregroundStyle(Pen.inkFaded)
                .padding(.bottom, 4)

                TextField("Title", text: $titleText)
                    .font(.headline.weight(.bold))
                    .textFieldStyle(.plain)
                    .focused($titleFocused)
                    .submitLabel(.done)
                    .onChange(of: titleText) { _, value in
                        store.updateSelectedTitle(value)
                    }

                Divider()
                    .padding(.vertical, 6)

                TextField("Take a note…", text: $bodyText, axis: .vertical)
                    .font(.subheadline)
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1...5)
                    .focused($bodyFocused)
                    .onChange(of: bodyText) { _, value in
                        store.updateSelectedBody(value)
                    }
            }
            .padding(14)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: maxWidth, maxHeight: maxHeight, alignment: .topLeading)
        .background(Pen.paperRaised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 14, x: 0, y: 6)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Pen.hairline, lineWidth: 0.75)
        )
        .foregroundStyle(Pen.inkPrimary)
    }

    // MARK: - Actions

    /// PEN-19 — writes the next due practice problem into the workspace.
    ///
    /// Deliberately lands on real paper rather than in a quiz UI: practice
    /// should be the same act as homework, in the same place, with the same
    /// pen. A separate quiz screen would make it feel like a different app.
    private func startPractice() {
        guard !isGeneratingPractice,
              let targetNoteID = store.selectedNoteID,
              let weakness = planner.due.first else { return }
        guard settings.useBrain else {
            presentStatus("Practice generation needs Penpal Cloud Brain — enable it in Settings → Behavior.")
            return
        }
        if !settings.aiCloudConsentGranted {
            requestCloudAIConsent { granted in
                if granted { startPractice() }
            }
            return
        }
        isGeneratingPractice = true
        let operationID = beginLoadingOperation("Preparing a practice problem…")
        Task { @MainActor in
            defer {
                isGeneratingPractice = false
                finishLoadingOperation(operationID)
            }
            do {
                let item = try await planner.practiceProblem(
                    for: weakness, baseURL: settings.apiBaseURL)
                guard store.selectedNoteID == targetNoteID,
                      let paper = proxy.view else { return }
                // The single workspace is intentionally additive: practice
                // arrives beneath the current work instead of creating a file
                // the user must later find and manage.
                paper.writeReplyText(item.problem, isMath: !weakness.topic.hasPrefix("Language:"))
                practiceInProgress = (weakness.id, item)
                // Closing the loop: when this page gets marked, the verdict
                // updates the schedule instead of logging a fresh weakness.
                paper.onWorkMarked = { [weak paper] wasCorrect in
                    guard store.selectedNoteID == targetNoteID else { return }
                    planner.recordPractice(weakness.id, wasCorrect: wasCorrect)
                    paper?.onWorkMarked = nil
                    practiceInProgress = nil
                    presentStatus(
                        wasCorrect
                            ? "Got it. I'll bring this back in a while to make sure it stuck."
                            : "No problem — I'll show you this one again tomorrow."
                    )
                }
                presentStatus("Work it through, then double-underline or tap Check.")
            } catch {
                presentStatus(PenpalError.message(for: error))
            }
        }
    }

    private func closeNavigationDrawer() {
        withAnimation(reduceMotion ? nil : Pen.spring) {
            navigationDrawerPresented = false
        }
    }

    private func addWritingSpace() {
        guard let paper = proxy.view else {
            presentStatus("The workspace is still opening. Try again in a moment.")
            return
        }

        paper.extendWorkspace()
        let notice = (id: UUID(), message: "A fresh screen of writing space was added")
        workspaceNotice = notice
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            guard workspaceNotice?.id == notice.id else { return }
            withAnimation(reduceMotion ? nil : Pen.spring) {
                workspaceNotice = nil
            }
        }
    }

    private func syncEditorFromStore(force: Bool) {
        guard let note = store.selectedNote else {
            titleText = ""
            bodyText = ""
            loadedNoteID = nil
            practiceInProgress = nil
            return
        }
        if force || loadedNoteID != note.id {
            if loadedNoteID != nil && loadedNoteID != note.id {
                practiceInProgress = nil
            }
            flushEditor()
            titleText = note.title
            bodyText = note.body
            pageWidth = note.resolvedPaperWidth
            // Switching notes always leaves the page's edit mode.
            pageEditMode = false
            if note.isCoded {
                // Coded paper renders in CodedPaperView — no canvas to load,
                // and ink-only modes make no sense here.
                loadedNoteID = note.id
                penpalOn = false
                toolsVisible = false
                return
            }
            if let view = proxy.view {
                loadedNoteID = note.id
                view.loadDrawing(note.drawing,
                                 typedTexts: note.typedTexts ?? [],
                                 replyInks: note.replyInks ?? [],
                                 codeBlocks: note.codeBlocks ?? [])
                if toolsVisible {
                    view.setToolsVisible(true)
                }
            } else {
                // Defer load until the representable mounts its UIView; only
                // stamp `loadedNoteID` once `loadDrawing` actually runs so
                // `flushEditor()` can never save an empty unmounted canvas.
                let targetID = note.id
                DispatchQueue.main.async {
                    guard self.store.selectedNoteID == targetID,
                          let current = self.store.selectedNote,
                          !current.isCoded,
                          let view = self.proxy.view else { return }
                    self.loadedNoteID = targetID
                    view.loadDrawing(current.drawing,
                                     typedTexts: current.typedTexts ?? [],
                                     replyInks: current.replyInks ?? [],
                                     codeBlocks: current.codeBlocks ?? [])
                    if self.toolsVisible {
                        view.setToolsVisible(true)
                    }
                }
            }
        }
    }

    private func flushEditor() {
        if let id = loadedNoteID, var note = store.notes.first(where: { $0.id == id }) {
            note.title = titleText
            note.body = bodyText
            // Coded papers have no canvas — and proxy.view may still hold the
            // previous ink note's content, which must not leak into this one.
            if !note.isCoded, let view = proxy.view {
                // If Penpal is mid-write, bake the reply into the drawing first
                // so it isn't lost when the note is saved/switched.
                view.finalizePendingWriting()
                note.paperWidth = pageWidth
                note.drawing = view.currentDrawing
                note.typedTexts = view.currentTypedTexts
                note.replyInks = view.currentReplyInks
                note.codeBlocks = view.currentCodeBlocks.isEmpty ? nil : view.currentCodeBlocks
            }
            store.updateNote(note)
        }
    }

    private func insertPageBlock(_ html: String, kind: PageBlockKind, height: CGFloat) {
        penpalOn = false
        toolsVisible = false
        proxy.view?.setToolsVisible(false)
        // Attachment blocks open with input fields, so they wake ready to use
        // instead of dropping into Arrange (which would make the fields inert).
        let activate = kind == .attachment
        proxy.view?.insertCodeBlock(html: html, kind: kind,
                                    preferredHeight: height, activateForInput: activate)
        pageEditMode = activate ? false : true
        bodyFocused = false
    }

    @discardableResult
    private func insertImageAttachment(_ data: Data) -> Bool {
        guard proxy.view?.insertImageBlock(imageData: data) == true else { return false }
        penpalOn = false
        toolsVisible = false
        proxy.view?.setToolsVisible(false)
        pageEditMode = true
        bodyFocused = false
        return true
    }

    private func insertTable() {
        bodyFocused = true
        let table = """

| Column 1 | Column 2 | Column 3 |
| --- | --- | --- |
|  |  |  |
|  |  |  |
"""
        bodyText += table
        store.updateSelectedBody(bodyText)
    }

    private func shareCurrentNote() {
        guard !isPreparingShare, let selectedNoteID = store.selectedNoteID else { return }
        isPreparingShare = true
        let operationID = beginLoadingOperation("Preparing share…")
        Task { @MainActor in
            defer {
                isPreparingShare = false
                finishLoadingOperation(operationID)
            }
            // Give SwiftUI a turn to display the spinner before saving the
            // current canvas and preparing potentially large share files.
            await Task.yield()
            guard store.selectedNoteID == selectedNoteID else { return }
            flushEditor()
            guard let note = store.selectedNote, note.id == selectedNoteID else { return }

            let text = [note.displayTitle, note.body]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n")
            let html = note.isCoded ? note.htmlContent : nil
            let drawingData = note.drawingData
            let typedTexts = note.typedTexts ?? []
            let replyInks = note.replyInks ?? []
            let title = note.displayTitle
            let paperStyle = settings.paperStyle
            let attachmentURLs = note.attachments.map { store.attachmentURL($0) }

            let drawingFiles = await Task.detached(priority: .userInitiated) {
                NoteExporter.shareFiles(
                    drawingData: drawingData,
                    typedTexts: typedTexts,
                    replyInks: replyInks,
                    title: title,
                    paperStyle: paperStyle
                )
            }.value

            var items: [Any] = []
            if !text.isEmpty { items.append(text) }
            if let html, !html.isEmpty { items.append(html) }
            if let pdf = drawingFiles.pdf { items.append(pdf) }
            if let image = drawingFiles.image { items.append(image) }
            items.append(contentsOf: attachmentURLs.filter {
                FileManager.default.fileExists(atPath: $0.path)
            })

            isPreparingShare = false
            guard !items.isEmpty else {
                presentStatus(
                    (drawingData.isEmpty && typedTexts.isEmpty && replyInks.isEmpty)
                        ? "Nothing to share yet."
                        : "Couldn't prepare this note to share."
                )
                return
            }
            shareItems = items
            showShare = true
        }
    }

    @MainActor
    private func openVisionCamera() {
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            showVisionCamera = true
        } else {
            // Simulator and camera-less devices still get the same flow.
            showVisionPhotos = true
        }
    }

    @MainActor
    private func respondToVisionPhoto(_ item: PhotosPickerItem?) async {
        guard let item, store.selectedNoteID != nil else { return }
        let operationID = beginLoadingOperation("Loading photo…")
        defer { finishLoadingOperation(operationID) }
        defer { visionPhotoItem = nil }
        let data: Data?
        if let loaded = try? await item.loadTransferable(type: Data.self) {
            data = loaded
        } else {
            data = try? await item.loadTransferable(type: PhotoData.self)?.data
        }
        guard let data, let image = UIImage(data: data) else {
            presentStatus("Couldn't read that photo.")
            return
        }
        proxy.view?.respondToExternalPhoto(image)
    }

    /// PEN-35 — read an existing paper page from a photo and rebuild its
    /// content on the live page, rather than dropping the photo in as a flat
    /// picture (that's `importPhoto`/`insertImageAttachment`, still separate).
    @MainActor
    private func importPageFromPhoto(_ item: PhotosPickerItem?) async {
        guard let item, store.selectedNoteID != nil else { return }
        let operationID = beginLoadingOperation("Reading page…")
        defer { finishLoadingOperation(operationID) }
        defer { importPhotoItem = nil }
        let data: Data?
        if let loaded = try? await item.loadTransferable(type: Data.self) {
            data = loaded
        } else {
            data = try? await item.loadTransferable(type: PhotoData.self)?.data
        }
        guard let data, let image = UIImage(data: data) else {
            presentStatus("Couldn't read that photo.")
            return
        }
        proxy.view?.importPhotoPage(image)
    }

    @MainActor
    private func importPhoto(_ item: PhotosPickerItem?) async {
        guard let item, store.selectedNoteID != nil else { return }
        let operationID = beginLoadingOperation("Adding photo…")
        defer { finishLoadingOperation(operationID) }
        defer { photoItem = nil }
        do {
            if let data = try await item.loadTransferable(type: Data.self) {
                if insertImageAttachment(data) { return }
            }
            presentStatus("Couldn't add photo.")
        } catch {
            // Fallback: try raw image data via Transferable image representation.
            if let data = try? await item.loadTransferable(type: PhotoData.self)?.data {
                if !insertImageAttachment(data) {
                    presentStatus("Couldn't add photo.")
                }
            } else {
                presentStatus("Couldn't add photo.")
            }
        }
    }

    @ViewBuilder
    private var moreActions: some View {
        // PEN-19 — only offered when there's actually something due, so it
        // never nags. The reward is the list getting shorter, not a streak.
        if planner.hasWorkDue {
            Button("Practice (\(planner.due.count) due)", systemImage: "repeat") {
                startPractice()
            }
        }
        if !selectedIsCoded {
            // PEN-16 / PEN-15 / PEN-23 — keep grading, whole-page worksheets, graphing, and
            // accessible undo/redo + voice dictation reachable alongside the drawn/touch gestures.
            Button("Check My Working", systemImage: "checkmark.circle.badge.questionmark") {
                proxy.view?.checkMyWorking()
            }
            Button("Solve Whole Page", systemImage: "list.number") {
                proxy.view?.solveWholePageAsWorksheet()
            }
            Button("Plot a Function…", systemImage: "chart.xyaxis.line") {
                plotExpressionDraft = lastPlottableFunction ?? ""
                showPlotSheet = true
            }
            Button(voiceActionTitle,
                   systemImage: voice.isListening ? "stop.circle" : "mic") {
                toggleVoiceInput()
            }
            Divider()
            Button("Undo (2-Finger Tap)", systemImage: "arrow.uturn.backward") {
                proxy.view?.undo(showFeedback: true)
            }
            .disabled(!canUndo)
            Button("Redo (3-Finger Tap)", systemImage: "arrow.uturn.forward") {
                proxy.view?.redo(showFeedback: true)
            }
            .disabled(!canRedo)
            Divider()
        }
        Button("Add Writing Space", systemImage: "arrow.down.to.line.compact") {
            addWritingSpace()
        }
        Divider()
        if !penpalStore.isPro {
            Button("Upgrade to Penpal Pro", systemImage: "sparkles") {
                paywallReason = .upgrade
                showPaywall = true
            }
        }
        Button("Train Handwriting", systemImage: "signature") { showTraining = true }
        Button("Penpal Settings", systemImage: "slider.horizontal.3") { showSettings = true }
    }

    private var preferenceBar: some View {
        let row = HStack(spacing: 14) {
            Text("Looks like your writing?")
                .font(.footnote.weight(.medium))
            Button {
                StyleRL.shared.prefer(liked: true)
                showPrefer = false
            } label: {
                Image(systemName: "hand.thumbsup.fill")
            }
            .buttonStyle(.borderedProminent)
            Button {
                StyleRL.shared.prefer(liked: false)
                showPrefer = false
                showTraining = true
            } label: {
                Image(systemName: "hand.thumbsdown.fill")
            }
            .buttonStyle(.bordered)
            Button {
                showPrefer = false
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Pen.inkFaded)
        }
        .fixedSize(horizontal: true, vertical: false)

        return ViewThatFits(in: .horizontal) {
            row
            ScrollView(.horizontal, showsIndicators: false) { row }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Pen.paperRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Pen.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        .padding(.horizontal, 12)
    }
}

// MARK: - AI Consent & Incoming Document Modifiers

private struct ConsentAndImportModifiers: ViewModifier {
    @ObservedObject var settings: HandwritingSettings
    @ObservedObject var penpalStore: PenpalStore
    @Binding var showAIConsent: Bool
    let hasPendingConsentCallbacks: () -> Bool
    let onAllowConsent: () -> Void
    let onDeclineConsent: () -> Void
    let onConsentDisappear: () -> Void
    @Binding var showPaywall: Bool
    let paywallReason: PaywallView.Reason
    let hasPendingPaywallCallbacks: () -> Bool
    let onPaywallUnlocked: () -> Void
    let onPaywallDismiss: () -> Void
    @Binding var showIncomingBackupConfirm: Bool
    @Binding var showIncomingGlyphChoices: Bool
    @Binding var showIncomingGlyphReplaceConfirm: Bool
    let onRestoreBackup: () -> Void
    let onCancelBackup: () -> Void
    let onImportGlyphNew: () -> Void
    let onImportGlyphReplace: () -> Void
    let onCancelGlyph: () -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showAIConsent) {
                AIConsentView(onAllow: onAllowConsent, onDecline: onDeclineConsent)
                    .presentationDetents([.medium, .large])
                    .presentationBackground(Pen.paper)
                    .onDisappear {
                        if hasPendingConsentCallbacks() {
                            onConsentDisappear()
                        }
                    }
            }
            .sheet(isPresented: $showPaywall) {
                PaywallView(
                    store: penpalStore,
                    settings: settings,
                    reason: paywallReason,
                    onUnlocked: onPaywallUnlocked,
                    onDismiss: onPaywallDismiss
                )
                .presentationDetents([.large])
                .presentationBackground(Pen.paper)
                .onDisappear {
                    if hasPendingPaywallCallbacks() {
                        onPaywallDismiss()
                    }
                }
            }
            .confirmationDialog(
                "Restore notebook backup?",
                isPresented: $showIncomingBackupConfirm,
                titleVisibility: .visible
            ) {
                Button("Merge backup", action: onRestoreBackup)
                Button("Cancel", role: .cancel, action: onCancelBackup)
            } message: {
                Text("This adds notes that aren’t already on this device. It never replaces or deletes your current notes.")
            }
            .confirmationDialog(
                "Import handwriting?",
                isPresented: $showIncomingGlyphChoices,
                titleVisibility: .visible
            ) {
                Button("Add as new hand", action: onImportGlyphNew)
                Button("Replace “\(HandProfiles.shared.active?.name ?? "active hand")”", role: .destructive) {
                    showIncomingGlyphReplaceConfirm = true
                }
                Button("Cancel", role: .cancel, action: onCancelGlyph)
            } message: {
                Text("Choose whether to add this handwriting bank as a new profile or replace your active hand.")
            }
            .confirmationDialog(
                "Replace “\(HandProfiles.shared.active?.name ?? "this hand")”?",
                isPresented: $showIncomingGlyphReplaceConfirm,
                titleVisibility: .visible
            ) {
                Button("Replace training", role: .destructive, action: onImportGlyphReplace)
                Button("Cancel", role: .cancel, action: onCancelGlyph)
            } message: {
                Text("The letters trained on this hand will be overwritten. Your notes are not affected.")
            }
    }
}

// MARK: - Quick Note & Math Alerts

private struct QuickNoteAndMathModifiers<MoveContent: View>: ViewModifier {
    @ObservedObject var store: NotesStore
    let proxy: PaperProxy
    @Binding var titleText: String
    @Binding var showPlotSheet: Bool
    @Binding var plotExpressionDraft: String
    @Binding var showQuickRenameNote: Bool
    @Binding var quickRenameDraft: String
    @Binding var showQuickTagNote: Bool
    @Binding var quickTagDraft: String
    @Binding var showQuickMoveNote: Bool
    @ViewBuilder let quickMoveSheet: () -> MoveContent

    func body(content: Content) -> some View {
        content
            .alert("Plot a Function", isPresented: $showPlotSheet) {
                TextField("e.g. x^2 - 4, sin(x), 1/x", text: $plotExpressionDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Plot") {
                    let raw = plotExpressionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let body = GraphPlotter.plottableExpression(from: raw)
                        ?? GraphPlotter.functionBody(in: raw)
                        ?? raw
                    guard !body.isEmpty else { return }
                    plotExpressionDraft = ""
                    _ = proxy.view?.drawGraph(of: body)
                }
                .disabled(plotExpressionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                Text("Drawn onto your page in hand-drawn ink with axes, ticks, and intercepts.")
            }
            .alert("Rename Note", isPresented: $showQuickRenameNote) {
                TextField("Note title", text: $quickRenameDraft)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    if let id = store.selectedNoteID {
                        let trimmed = quickRenameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.renameNote(id, to: trimmed)
                        titleText = trimmed
                    }
                }
            }
            .alert("Edit Tags", isPresented: $showQuickTagNote) {
                TextField("Calculus, Exam, Revision", text: $quickTagDraft)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    if let id = store.selectedNoteID {
                        store.updateTags(quickTagDraft.split(separator: ",").map(String.init), for: id)
                    }
                }
            } message: {
                Text("Separate tags with commas.")
            }
            .sheet(isPresented: $showQuickMoveNote) {
                quickMoveSheet()
                    .presentationDetents([.medium, .large])
                    .presentationBackground(Pen.paper)
            }
    }
}

// MARK: - Share sheet

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct PhotoData: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .jpeg) { data in
            PhotoData(data: data)
        }
        DataRepresentation(importedContentType: .png) { data in
            PhotoData(data: data)
        }
        DataRepresentation(importedContentType: .heic) { data in
            PhotoData(data: data)
        }
        DataRepresentation(importedContentType: .image) { data in
            PhotoData(data: data)
        }
    }
}

private struct CameraCaptureView: UIViewControllerRepresentable {
    let completion: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(completion: completion)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIImagePickerController,
        context: Context
    ) {}

    final class Coordinator: NSObject,
                             UIImagePickerControllerDelegate,
                             UINavigationControllerDelegate {
        let completion: (UIImage?) -> Void

        init(completion: @escaping (UIImage?) -> Void) {
            self.completion = completion
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [
                UIImagePickerController.InfoKey: Any
            ]
        ) {
            completion(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            completion(nil)
        }
    }
}

#Preview {
    ContentView()
}
