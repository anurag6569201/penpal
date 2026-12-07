//
//  PenpalSettingsView.swift
//  penpal
//
//  Former ContentView settings — now opened from the Notes ⋯ menu.
//

import StoreKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct PenpalSettingsView: View {
    @ObservedObject var settings: HandwritingSettings
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .style
    @State private var health: PenpalAPI.VerificationHealth?
    @State private var isCheckingHealth = true
    #if DEBUG
    @State private var accessToken = PenpalAPI.accessToken
    #endif
    @StateObject private var hands = HandProfiles.shared
    @State private var newHandName = ""
    @State private var showInsights = false
    @State private var shareItems: [Any] = []
    @State private var showShare = false
    @State private var showDemoRecorder = false
    @State private var showImporter = false
    @State private var pendingImportURL: URL?
    @State private var showImportChoices = false
    @State private var showReplaceConfirm = false
    @State private var importError: String?
    @StateObject private var notes = NotesStore.shared
    @StateObject private var penpalStore = PenpalStore.shared
    @State private var showBackupImporter = false
    @State private var pendingBackupURL: URL?
    @State private var showRestoreConfirm = false
    @State private var showAIConsentSheet = false
    @State private var showPaywall = false
    @State private var showManageSubscriptions = false
    @State private var showPrivacyInfo = false
    @State private var showReportIssue = false
    #if DEBUG
    @State private var showAdvancedServer = (HandwritingSettings.bundledAPIBaseURL == nil)
    #endif
    @State private var previewText = "Today is a good day."
    @State private var fontRevision = 0
    var onStatus: (String) -> Void
    var tourMode = false
    var onTourContinue: () -> Void = {}
    var onTourSkip: () -> Void = {}

    enum Tab: String, CaseIterable, Identifiable {
        case style = "Style"
        case page = "Page"
        case behavior = "Behavior"
        var id: String { rawValue }
    }

    static let replyFonts: [(name: String, display: String)] = [
        ("SnellRoundhand", "Snell Roundhand"),
        ("BradleyHandITCTT-Bold", "Bradley Hand"),
        ("Noteworthy-Light", "Noteworthy"),
        ("MarkerFelt-Thin", "Marker Felt"),
        ("Georgia-Italic", "Georgia Italic"),
        ("AmericanTypewriter", "Typewriter"),
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if tourMode {
                    TourSheetBanner(
                        title: "Make Penpal fit you",
                        message: "Style changes the handwriting, Page changes the paper, and Behavior controls how Penpal responds. Backups and connection controls live here too.",
                        onContinue: onTourContinue,
                        onSkip: onTourSkip
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                }

                Picker("", selection: $tab) {
                    ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 10)

                Form {
                    Section {
                        HStack(spacing: 16) {
                            PenBrandMark(size: 64)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Make room for your thoughts.")
                                    .font(.system(.title3, design: .serif))
                                Text("Your notebook, your way.")
                                    .font(Pen.sub).foregroundStyle(Pen.inkFaded)
                            }
                        }
                        .padding(.vertical, 8)
                        .listRowBackground(Pen.paperRaised)
                    }
                    switch tab {
                    case .style: styleSettings
                    case .page: pageSettings
                    case .behavior: behaviorSettings
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .background(Pen.paper.ignoresSafeArea())
            // Sheets don't reliably inherit the app-root .tint() — without
            // this, every native control (segmented picker, sliders,
            // toggles) falls back to a default grey/white selection instead
            // of the app's own teal, which is the "random white patch"
            // the settings sheet was showing.
            .tint(Pen.inkAccent)
            .navigationTitle("Penpal Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Pen.paper, for: .navigationBar)
            .toolbarBackgroundVisibility(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(tourMode ? "Continue Tour" : "Done") {
                        if tourMode {
                            onTourContinue()
                        } else {
                            dismiss()
                        }
                    }
                }
            }
            .sheet(isPresented: $showShare) {
                ActivityView(items: shareItems)
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.json, .data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    do {
                        pendingImportURL = try Self.stagingCopy(of: url)
                        showImportChoices = true
                    } catch {
                        importError = error.localizedDescription
                    }
                case .failure(let error):
                    importError = error.localizedDescription
                }
            }
            .fileImporter(
                isPresented: $showBackupImporter,
                allowedContentTypes: [Self.notebookBackupType, .json, .data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    do {
                        pendingBackupURL = try Self.stagingCopy(of: url)
                        showRestoreConfirm = true
                    } catch {
                        importError = error.localizedDescription
                    }
                case .failure(let error):
                    importError = error.localizedDescription
                }
            }
            .confirmationDialog("Import glyphs", isPresented: $showImportChoices, titleVisibility: .visible) {
                Button("Create new hand") {
                    importAsNewHand()
                }
                if hands.active != nil {
                    Button("Replace “\(hands.active?.name ?? "current")”", role: .destructive) {
                        showReplaceConfirm = true
                    }
                }
                Button("Cancel", role: .cancel) {
                    pendingImportURL = nil
                }
            } message: {
                Text("Save as its own hand, or overwrite the training on the hand you’re using now.")
            }
            .confirmationDialog(
                "Replace “\(hands.active?.name ?? "this hand")”?",
                isPresented: $showReplaceConfirm,
                titleVisibility: .visible
            ) {
                Button("Replace training", role: .destructive) {
                    importReplacingActive()
                }
                Button("Cancel", role: .cancel) {
                    pendingImportURL = nil
                }
            } message: {
                Text("The letters you’ve trained on this hand will be overwritten. Notes are not affected.")
            }
            .confirmationDialog(
                "Restore notebook backup?",
                isPresented: $showRestoreConfirm,
                titleVisibility: .visible
            ) {
                Button("Merge backup") {
                    restoreNotebookBackup()
                }
                Button("Cancel", role: .cancel) {
                    pendingBackupURL = nil
                }
            } message: {
                Text("This adds notes that aren’t already on this device. It never replaces or deletes your current notes.")
            }
            .alert("Couldn’t import", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importError ?? "")
            }
            .fullScreenCover(isPresented: $showDemoRecorder) {
                DemoStrokeRecorder()
            }
            .sheet(isPresented: $showAIConsentSheet) {
                AIConsentView(
                    onAllow: {
                        settings.grantCloudAIConsent()
                        showAIConsentSheet = false
                    },
                    onDecline: {
                        settings.useBrain = false
                        showAIConsentSheet = false
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationBackground(Pen.paper)
            }
            .sheet(isPresented: $showPrivacyInfo) {
                PenpalPrivacyInfoView(settings: settings, onStatus: onStatus)
                    .presentationDetents([.medium, .large])
                    .presentationBackground(Pen.paper)
            }
            .sheet(isPresented: $showReportIssue) {
                PenpalReportIssueView { notice in
                    onStatus(notice)
                }
                .presentationDetents([.medium])
                .presentationBackground(Pen.paper)
            }
            .sheet(isPresented: $showPaywall) {
                PaywallView(
                    store: penpalStore,
                    settings: settings,
                    reason: .upgrade,
                    onUnlocked: {
                        onStatus("Welcome to Penpal Pro — unlimited Ink Illustrations & Studio tools are active.")
                    }
                )
                .presentationDetents([.large])
                .presentationBackground(Pen.paper)
            }
            .manageSubscriptionsSheet(isPresented: $showManageSubscriptions)
            .onReceive(NotificationCenter.default.publisher(for: .personalFontDidChange)) { _ in
                fontRevision += 1
            }
        }
    }

    @ViewBuilder private var styleSettings: some View {
        writingPreview
        replyAppearance
        if settings.replyStyle == "hand" {
            writingLayout
            handwritingFinish
        }
        handwritingLearning
        handwritingProfiles
        handwritingInsights
    }

    private var replyAppearance: some View {
        Section {
            Picker("Reply style", selection: $settings.replyStyle) {
                Text("My handwriting").tag("hand")
                Text("Typeface").tag("font")
            }
            .pickerStyle(.segmented)
            if settings.replyStyle == "font" {
                Picker("Typeface", selection: $settings.replyFontName) {
                    ForEach(Self.replyFonts, id: \.name) { font in
                        Text(font.display).font(.custom(font.name, size: 20)).tag(font.name)
                    }
                }
            }

            Divider().padding(.vertical, 3)

            LabeledContent("Ink color", value: settings.inkColorName == "active"
                           ? "Match my pen" : settings.inkColorName.capitalized)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 12)], spacing: 12) {
                ForEach([("indigo", UIColor.systemIndigo), ("blue", UIColor.systemBlue),
                         ("black", UIColor.black), ("green", UIColor.systemGreen),
                         ("purple", UIColor.systemPurple)], id: \.0) { name, color in
                    inkSwatchButton(name: name, fill: AnyShapeStyle(Color(color)))
                }
            }
            .padding(.vertical, 4)
            Button {
                settings.inkColorName = "active"
            } label: {
                HStack {
                    Label("Match my pen color", systemImage: "applepencil.tip")
                    Spacer()
                    if settings.inkColorName == "active" {
                        Image(systemName: "checkmark").fontWeight(.semibold)
                    }
                }
            }
            ColorPicker("Custom color…", selection: Binding(
                get: { Color(UIColor(hex: settings.customColorHex) ?? .systemIndigo) },
                set: { newColor in
                    settings.customColorHex = UIColor(newColor).hexString
                    settings.inkColorName = "custom"
                }
            ), supportsOpacity: false)
        } header: {
            Label("Reply appearance", systemImage: "paintpalette")
        } footer: {
            Text("Applies to new Penpal replies. Your existing notes and the ink you draw with stay unchanged.")
        }
    }

    private var handwritingLearning: some View {
        let _ = fontRevision
        return Section {
            Toggle("Learn from my notes automatically", isOn: $settings.passiveHandwritingLearning)
            LabeledContent("Trained samples", value: PersonalFontStore.shared.trainingSummary)
        } header: {
            Label("Handwriting learning", systemImage: "sparkles")
        } footer: {
            Text("100% on-device: Penpal learns quietly from your own handwritten notes using Apple's on-device recognition. Nothing leaves this device, and Penpal's own replies, shapes, and gestures are never harvested.")
        }
    }

    private var handwritingProfiles: some View {
        let _ = fontRevision
        return Section {
            ForEach(hands.profiles) { profile in
                Button {
                    hands.activate(profile.id)
                } label: {
                    HStack {
                        Label(profile.name, systemImage: "hand.draw")
                            .foregroundStyle(Pen.inkPrimary)
                        Spacer()
                        if hands.active?.id == profile.id {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                                .fontWeight(.semibold)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            HStack {
                TextField("New hand's name", text: $newHandName)
                    .textInputAutocapitalization(.words)
                Button("Add") {
                    let created = hands.addProfile(named: newHandName)
                    hands.activate(created.id)
                    newHandName = ""
                    onStatus("Switched to a fresh hand — train it from Teach it your hand.")
                }
                .disabled(newHandName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Button {
                exportActiveGlyphs()
            } label: {
                Label("Export glyphs", systemImage: "square.and.arrow.up")
            }
            .disabled(!PersonalFontStore.shared.hasTraining)
            Button {
                showImporter = true
            } label: {
                Label("Import glyphs…", systemImage: "square.and.arrow.down")
            }
        } header: {
            Label("Handwriting profiles", systemImage: "person.2")
        } footer: {
            Text("Each profile keeps its own training. Switch profiles when someone else uses this iPad, or export and import a `.penpalglyphs` file to move handwriting training to another device.")
        }
    }

    private var handwritingInsights: some View {
        let _ = fontRevision
        // Keep observations opt-in: handwriting should be described, never graded.
        return Section {
            DisclosureGroup("About your handwriting", isExpanded: $showInsights) {
                if HandwritingInsights.hasEnoughData {
                    ForEach(HandwritingInsights.current()) { insight in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: insight.systemImage)
                                .foregroundStyle(.tint)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(insight.title)
                                    .font(.subheadline.weight(.medium))
                                Text(insight.detail)
                                    .font(.caption)
                                    .foregroundStyle(Pen.inkFaded)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                } else {
                    Text(HandwritingInsights.notEnoughDataMessage)
                        .font(.caption)
                        .foregroundStyle(Pen.inkFaded)
                }
            }
        } footer: {
            Text("A description of what Penpal has learned from your training, not a score.")
        }
    }

    private var handwritingFinish: some View {
        Section {
            Toggle("Natural handwriting flow", isOn: $settings.naturalHandwritingFlow)
            LabeledContent("Stroke weight", value: settings.penWidthScale < 0.5 ? "Extra fine"
                           : settings.penWidthScale < 0.8 ? "Fine"
                           : settings.penWidthScale > 1.25 ? "Bold" : "Regular")
            Slider(value: $settings.penWidthScale, in: 0.2...1.8, step: 0.05)
                .accessibilityLabel("Reply stroke weight")
            LabeledContent("Curve smoothing", value: settings.smoothness < 0.02 ? "Off"
                           : "\(Int((settings.smoothness * 100).rounded()))%")
            Slider(value: $settings.smoothness, in: 0...1, step: 0.05)
            LabeledContent("Natural variation", value: settings.variation == 0 ? "Steady"
                           : "\(Int(settings.variation)) / 10")
            Slider(value: $settings.variation, in: 0...10, step: 1)
        } header: {
            Label("Handwriting finish", systemImage: "signature")
        } footer: {
            Text("Natural handwriting flow adapts unseen letters, pressure, and subtle joins to match your hand. Smoothing rounds curves. Variation adds gentle movement to generated replies.")
        }
    }

    private var writingPreview: some View {
        let _ = fontRevision
        return Section {
            TextField("Try your own preview text", text: $previewText, axis: .vertical)
                .lineLimit(1...3)
                .onChange(of: previewText) { _, value in
                    if value.count > 120 { previewText = String(value.prefix(120)) }
                }
                .accessibilityLabel("Writing preview text")
            if settings.replyStyle == "hand" {
                GeometryReader { geometry in
                    HandwritingPreview(settings: settings, text: previewText.isEmpty ? "Today is a good day." : previewText, handID: hands.active?.id,
                                       width: geometry.size.width, height: geometry.size.height)
                }
                .frame(height: max(180, settings.resolvedSize(detected: 18) * 7))
            } else {
                Text(previewText.isEmpty ? "Today is a good day." : previewText)
                    .font(Font(ReplyInkStyle.typeface(name: settings.replyFontName,
                                                    xHeight: settings.resolvedSize(detected: 18))))
                    .foregroundStyle(Color(settings.inkColor))
                    .frame(maxWidth: .infinity, minHeight: 100, alignment: .leading)
                    .padding(.horizontal, 12)
            }
        } header: {
            Label("Writing preview", systemImage: "eye")
        } footer: {
            Text(settings.replyStyle == "font"
                 ? "Try different text to preview new replies in your selected typeface and color."
                 : PersonalFontStore.shared.hasTraining
                 ? "Previewing your trained letters and saved words. Missing letters use Penpal’s built-in handwriting."
                 : "Teach Penpal your letters and words to preview your own handwriting here.")
        }
        .listRowBackground(Pen.paper)
    }

    private func inkSwatchButton(name: String, fill: AnyShapeStyle) -> some View {
        Button {
            settings.inkColorName = name
        } label: {
            Circle()
                .fill(fill)
                .frame(width: 30, height: 30)
                .overlay {
                    if settings.inkColorName == name {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                    }
                }
                .overlay {
                    Circle().stroke(
                        settings.inkColorName == name
                            ? Pen.inkAccent : .clear, lineWidth: 2.5)
                        .padding(-4)
                }
        }
        .buttonStyle(.plain)
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel(name.capitalized + " reply ink")
        .accessibilityAddTraits(settings.inkColorName == name ? [.isSelected] : [])
    }

    @ViewBuilder private var pageSettings: some View {
        writingPreview
        Section {
            if UIDevice.current.userInterfaceIdiom != .phone {
                Toggle("Apple Pencil only", isOn: $settings.pencilOnly)
            }
            Toggle("Draw & hold to snap shapes", isOn: $settings.drawAndHoldShapes)
        } header: {
            Label("Drawing input", systemImage: "hand.draw")
        } footer: {
            Text("When Apple Pencil only is on, your finger scrolls and operates page controls. With Draw & hold on, pause at the end of a line, circle, square, triangle, or arrow to snap it clean — or toggle Smart Shapes in the toolbar for instant snapping.")
        }
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 12)],
                      spacing: 12) {
                ForEach([("ruled", "Ruled"), ("grid", "Grid"),
                         ("dots", "Dots"), ("blank", "Blank")], id: \.0) { tag, name in
                    Button {
                        settings.paperStyle = tag
                    } label: {
                        VStack(spacing: 6) {
                            paperPreview(tag)
                                .frame(height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(settings.paperStyle == tag
                                                ? Pen.inkAccent : Pen.inkFaded.opacity(0.25),
                                                lineWidth: settings.paperStyle == tag ? 2.5 : 1)
                                }
                            Text(name)
                                .font(.caption)
                                .foregroundStyle(settings.paperStyle == tag
                                                 ? Pen.inkPrimary : Pen.inkFaded)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Label("Paper", systemImage: "doc.plaintext")
        }

    }

    @ViewBuilder private var writingLayout: some View {
        Section {
            Picker("Size", selection: $settings.sizeMode) {
                Text("Match").tag(HandwritingSizeMode.adaptive)
                Text("Page").tag(HandwritingSizeMode.automatic)
                Text("Fixed").tag(HandwritingSizeMode.manual)
            }
            .pickerStyle(.segmented)
            if settings.sizeMode != .automatic {
                LabeledContent(settings.sizeMode == .adaptive ? "Fallback height" : "Letter height",
                               value: "\(Int(settings.manualSize)) pt")
                Slider(value: $settings.manualSize, in: 10...42, step: 1)
            }
        } header: {
            Label("Letter size", systemImage: "textformat.size")
        } footer: {
            Text(settings.sizeMode == .adaptive
                 ? "Match follows the size, slant and pen weight in the handwriting you send. If there isn’t enough to measure, replies use the fallback height above."
                 : settings.sizeMode == .automatic
                 ? "Page follows the notebook’s writing lines."
                 : "Fixed keeps lowercase letters at your chosen height.")
        }

        if settings.replyStyle == "hand" {
            Section {
                LabeledContent("Letter spacing",
                               value: String(format: "%.1f×", settings.letterSpacingScale))
                Slider(value: $settings.letterSpacingScale, in: 0.7...1.5, step: 0.05)
                LabeledContent("Word spacing",
                               value: String(format: "%.1f×", settings.wordSpacingScale))
                Slider(value: $settings.wordSpacingScale, in: 0.7...1.6, step: 0.05)
                LabeledContent("Line spacing",
                               value: String(format: "%.1f×", settings.lineSpacingScale))
                Slider(value: $settings.lineSpacingScale, in: 0.8...1.8, step: 0.05)
            } header: {
                Label("Spacing", systemImage: "arrow.left.and.right.text.vertical")
            } footer: {
                Text("Adjust the gaps between letters, words and lines in new handwritten replies.")
            }
        }
    }

    private func paperPreview(_ style: String) -> some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .color(Pen.paper))
            let line = Pen.inkFaded.opacity(0.45)
            switch style {
            case "grid":
                var x: CGFloat = 8
                while x < size.width {
                    ctx.stroke(Path { $0.move(to: CGPoint(x: x, y: 4))
                                      $0.addLine(to: CGPoint(x: x, y: size.height - 4)) },
                               with: .color(line.opacity(0.6)), lineWidth: 0.6)
                    x += 12
                }
                var gy: CGFloat = 10
                while gy < size.height {
                    ctx.stroke(Path { $0.move(to: CGPoint(x: 4, y: gy))
                                      $0.addLine(to: CGPoint(x: size.width - 4, y: gy)) },
                               with: .color(line.opacity(0.6)), lineWidth: 0.6)
                    gy += 12
                }
            case "dots":
                var dy: CGFloat = 10
                while dy < size.height {
                    var dx: CGFloat = 10
                    while dx < size.width {
                        ctx.fill(Path(ellipseIn: CGRect(x: dx - 1, y: dy - 1,
                                                        width: 2, height: 2)),
                                 with: .color(line))
                        dx += 12
                    }
                    dy += 12
                }
            case "blank":
                break
            default:
                var ry: CGFloat = 14
                while ry < size.height {
                    ctx.stroke(Path { $0.move(to: CGPoint(x: 4, y: ry))
                                      $0.addLine(to: CGPoint(x: size.width - 4, y: ry)) },
                               with: .color(line), lineWidth: 0.8)
                    ry += 12
                }
            }
        }
    }

    @ViewBuilder private var behaviorSettings: some View {
        Section {
            if penpalStore.isPro {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(Pen.inkPositive)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(penpalStore.activePlanTitle ?? "Penpal Pro")
                            .font(.subheadline.weight(.semibold))
                        Text("Unlimited Ink Illustrations, Photo Tracing, Interactive Blocks & Scans.")
                            .font(.caption)
                            .foregroundStyle(Pen.inkFaded)
                    }
                    Spacer()
                }
                .padding(.vertical, 2)

                Button("Manage Subscription") {
                    showManageSubscriptions = true
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(Pen.inkAccent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Penpal Free")
                            .font(.subheadline.weight(.semibold))
                        Text("\(penpalStore.remainingFreeStudioToday) of \(PenpalStore.freeDailyStudioLimit) free Studio creations left today")
                            .font(.caption)
                            .foregroundStyle(Pen.inkFaded)
                    }
                    Spacer()
                }
                .padding(.vertical, 2)

                Button {
                    showPaywall = true
                } label: {
                    Label("Upgrade to Penpal Pro", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                }
            }

            Button("Restore Purchases") {
                Task {
                    let restored = await penpalStore.restorePurchases()
                    onStatus(
                        restored
                            ? "Penpal Pro restored."
                            : "No active Penpal Pro subscription found for this Apple Account."
                    )
                }
            }

            #if DEBUG
            Toggle("Simulate Penpal Pro (Debug)", isOn: $penpalStore.debugForcePro)
            #endif
        } header: {
            Label("Subscription", systemImage: "creditcard")
        } footer: {
            Text("Penpal writing, math solving, handwriting training, and your notebook stay free. Penpal Pro unlocks unlimited Ink Illustrations, Photo Tracing, Interactive Blocks, Page Arranger, and Photo Page Import.")
        }

        // PEN-04 — verification health, stated plainly. If answers are going
        // out unchecked the user should hear it from us, not discover it.
        Section {
            HStack(spacing: 10) {
                if !settings.isCloudAIAuthorized {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(Pen.inkFaded)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(settings.useBrain ? "Cloud AI waiting for your consent" : "Offline — on-device math active")
                            .font(.subheadline)
                        Text("No cloud requests are sent until Cloud AI is enabled and approved.")
                            .font(.caption)
                            .foregroundStyle(Pen.inkFaded)
                    }
                } else {
                    Image(systemName: health.map { $0.isHealthy ? "checkmark.seal.fill"
                                                                : "exclamationmark.triangle.fill" }
                          ?? "questionmark.circle")
                        .foregroundStyle(health.map { $0.isHealthy ? Pen.inkPositive : Pen.inkCaution }
                                         ?? Pen.inkFaded)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(health?.summary ?? (isCheckingHealth ? "Checking…" : "Couldn't reach brain right now."))
                            .font(.subheadline)
                        if let health, health.solves > 0 {
                            Text("\(health.solves) solved · \(health.cas_hits) computed exactly"
                                 + (health.corrections_applied > 0
                                    ? " · \(health.corrections_applied) rewritten" : ""))
                                .font(.caption)
                                .foregroundStyle(Pen.inkFaded)
                        }
                    }
                }
                Spacer()
            }
            .padding(.vertical, 2)
        } header: {
            Label("Answer checking", systemImage: "checkmark.shield")
        } footer: {
            Text("Every solution is re-derived by a second, independent pass before it's written. Exact results come from a computer-algebra engine where possible.")
        }
        .task(id: "\(settings.apiBaseURL)|\(settings.isCloudAIAuthorized)") {
            guard settings.isCloudAIAuthorized else {
                health = nil
                isCheckingHealth = false
                return
            }
            isCheckingHealth = true
            health = await PenpalAPI.verificationHealth(baseURL: settings.apiBaseURL)
            isCheckingHealth = false
        }

        Section {
            Toggle("Penpal Cloud Brain", isOn: Binding(
                get: { settings.isCloudAIAuthorized },
                set: { wantOn in
                    if wantOn {
                        if settings.aiCloudConsentGranted {
                            settings.useBrain = true
                        } else {
                            showAIConsentSheet = true
                        }
                    } else {
                        settings.useBrain = false
                    }
                }
            ))
            Button("Reset conversation") {
                ConversationStore.shared.reset()
                onStatus("Conversation cleared.")
            }
            #if DEBUG
            DisclosureGroup("Custom server (debug)", isExpanded: $showAdvancedServer) {
                TextField("Worker / API base URL", text: $settings.apiBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("Access token", text: $accessToken)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: accessToken) { _, value in
                        PenpalAPI.accessToken = value
                    }
                if let bundled = HandwritingSettings.bundledAPIBaseURL,
                   settings.apiBaseURL != bundled {
                    Button("Use default Penpal Cloud") {
                        settings.resetAPIBaseURLToDefault()
                        accessToken = PenpalAPI.accessToken
                        onStatus("Reconnected to Penpal Cloud.")
                    }
                }
            }
            #endif
        } header: {
            Label("Brain", systemImage: "brain.head.profile")
        } footer: {
            Text("Penpal reads your handwriting on-device and sends only the prompts or photos you submit to Google Gemini via Penpal's server. When turned off, instant on-device math still works offline.")
        }

        Section {
            Toggle("Confirm before solving", isOn: $settings.confirmBeforeSolving)
        } header: {
            Label("Calculator", systemImage: "equal.circle")
        } footer: {
            Text(settings.confirmBeforeSolving
                 ? "After you write an expression ending in \"=\", Penpal shows how it read your ink with a Solve button. Nothing is calculated until you tap Solve."
                 : "Expressions ending in \"=\" are solved and written immediately.")
        }

        Section {
            Button {
                exportNotebookBackup()
            } label: {
                Label("Export notebook backup", systemImage: "externaldrive.badge.checkmark")
            }
            Button {
                showBackupImporter = true
            } label: {
                Label("Restore notebook backup…", systemImage: "externaldrive.badge.plus")
            }
        } header: {
            Label("Notes & recovery", systemImage: "externaldrive")
        } footer: {
            Text("A backup is one portable `.penpalbackup` file containing your notes and attachments. Keep it in Files, iCloud Drive, Google Drive, or an external disk. Restoring merges safely; it never overwrites this iPad’s library.")
        }

        Section {
            Toggle("In-place action pill", isOn: $settings.showInlinePromptChip)
            Text("Floats a quiet action pill right beside questions, equations, and prompts so you can tap at your pen tip without reaching for the bottom dock. Passive notes stay silent.")
                .font(Pen.caption)
                .foregroundStyle(Pen.inkFaded)
            Toggle("Auto-reply in conversation", isOn: $settings.autoReplyInConversation)
            Text("In Companion, Language Partner, and Debate Partner, replies automatically after a calm pause with a brief countdown beside your ink — keep writing to cancel.")
                .font(Pen.caption)
                .foregroundStyle(Pen.inkFaded)
            Picker("Writing indicator", selection: $settings.writingIndicator) {
                ForEach(PenpalWritingIndicator.allCases) { indicator in
                    Text(indicator.title).tag(indicator)
                }
            }
            Text("A small Penpal nib follows the ink, then lifts away. With Reduce Motion, it rests beside the start of the reply. Instant replies show no indicator.")
                .font(Pen.caption)
                .foregroundStyle(Pen.inkFaded)
            Picker("Writing pace", selection: $settings.writingPace) {
                ForEach(PenpalWritingPace.allCases) { pace in
                    Text(pace.title).tag(pace)
                }
            }
            .pickerStyle(.segmented)

            switch settings.writingPace {
            case .natural:
                LabeledContent("Natural speed", value: "\(Int(settings.speedLevel))")
                Slider(value: $settings.speedLevel, in: 1...10, step: 1)
            case .timed:
                LabeledContent(
                    "Finish within",
                    value: "\(Int(settings.timedWritingSeconds.rounded())) sec"
                )
                Slider(value: $settings.timedWritingSeconds, in: 1...30, step: 1)
            case .instant:
                Text("The complete response appears as ink immediately.")
                    .font(.caption)
                    .foregroundStyle(Pen.inkFaded)
            }
        } header: {
            Label("Replies", systemImage: "arrowshape.turn.up.left")
        } footer: {
            Text("Tap the pill beside your ink, draw a box around any note, or use the dock button. Heavy modes (Illustrator, Interactive, Arranger) always wait for your tap or box.")
        }

        Section {
            #if DEBUG
            Toggle("Diagnostics", isOn: $settings.diagnostics)
            if settings.diagnostics {
                Button {
                    showDemoRecorder = true
                } label: {
                    Label("Record demo strokes (Apple Pencil)", systemImage: "pencil.and.outline")
                }
            }
            #endif
            Button("Show gesture tips again") {
                GestureOnboarding.shared.reset()
                onStatus("Gesture tips will show next time you turn Penpal on.")
            }
        } header: {
            Label("Tips & gestures", systemImage: "hand.point.up.left")
        } footer: {
            Text("Gestures: 2-finger tap or 3-finger swipe left to undo · 3-finger tap or swipe right to redo · draw & hold to snap geometric shapes · scribble over a term or strike through ink to erase · box a problem to send · double-underline your working to have it checked.")
        }

        Section {
            Button {
                showPrivacyInfo = true
            } label: {
                Label("Privacy & AI Data", systemImage: "hand.raised")
            }
            Button {
                showReportIssue = true
            } label: {
                Label("Report an AI Output", systemImage: "flag")
            }
            LabeledContent("Version", value: Self.appVersionLabel)
        } header: {
            Label("Privacy & about", systemImage: "info.circle")
        }
    }

    private static var appVersionLabel: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }

    // MARK: - Glyph bank transfer

    private static let notebookBackupType = UTType(filenameExtension: "penpalbackup") ?? .data

    /// Copies a security-scoped picker URL into tmp so later dialogs don't
    /// race the scope being revoked.
    private static func stagingCopy(of url: URL) throws -> URL {
        try PenpalDocumentImport.stagingCopy(of: url)
    }

    private func exportActiveGlyphs() {
        let name = hands.active?.name ?? "Hand"
        let safe = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = "\(safe.isEmpty ? "Hand" : safe).\(PersonalFontStore.glyphBankExtension)"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do {
            try PersonalFontStore.shared.exportGlyphBank(to: url)
            shareItems = [url]
            showShare = true
            onStatus("Exported \(PersonalFontStore.shared.trainingSummary).")
        } catch {
            importError = error.localizedDescription
        }
    }

    private func exportNotebookBackup() {
        do {
            let url = try notes.exportNotebookBackup()
            shareItems = [url]
            showShare = true
            onStatus("Notebook backup is ready to save.")
        } catch {
            importError = error.localizedDescription
        }
    }

    private func restoreNotebookBackup() {
        guard let url = pendingBackupURL else { return }
        defer {
            try? FileManager.default.removeItem(at: url)
            pendingBackupURL = nil
        }
        do {
            let summary = try notes.restoreNotebookBackup(from: url)
            onStatus(PenpalDocumentImport.formatRestoreSummary(summary))
        } catch {
            importError = error.localizedDescription
        }
    }

    private func withPendingImport(_ body: (URL) throws -> Void) {
        guard let url = pendingImportURL else { return }
        defer {
            try? FileManager.default.removeItem(at: url)
            pendingImportURL = nil
        }
        do {
            try body(url)
        } catch {
            importError = error.localizedDescription
        }
    }

    private func importAsNewHand() {
        withPendingImport { url in
            let profile = try hands.importGlyphBank(from: url, named: "")
            onStatus("Imported “\(profile.name)” — \(PersonalFontStore.shared.trainingSummary).")
        }
    }

    private func importReplacingActive() {
        withPendingImport { url in
            try PersonalFontStore.shared.installGlyphBank(from: url)
            onStatus("Replaced “\(hands.active?.name ?? "hand")” — \(PersonalFontStore.shared.trainingSummary).")
        }
    }
}
