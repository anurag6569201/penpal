//
//  BlockStudioView.swift
//  penpal
//
//  The focused, full-screen editor for a single page block — the "expand"
//  half of the two-tier block model. On the page a block shows a compact
//  in-web toolbar (Arrange mode); opening the Studio renders that same block
//  large, in "studio" mode, so its full app chrome (toolbars, colour pickers,
//  inspectors) has room to breathe. Editing is live: the web content commits
//  straight back through the same bridge the on-page block uses, so what you
//  build here is exactly what lands on the paper.
//
//  A Source tab exposes the raw HTML/CSS/JS for power users, mirroring the
//  paper/code toggle of CodedPaperView.
//

import SwiftUI
import WebKit

struct BlockStudioView: View {
    let block: CodeBlock
    let onSave: (CodeBlock) -> Void

    @Environment(\.dismiss) private var dismiss
    /// Drives whether the host presents this as a modal sheet or a full-screen
    /// cover. Toggled by the expand button in the toolbar.
    @Binding var expanded: Bool
    @State private var html: String
    @State private var runtime: InteractiveRuntimeMetadata?
    @State private var mode: Mode
    /// The content as it was when the Studio opened, so Cancel can revert.
    @State private var original: String
    @State private var originalRuntime: InteractiveRuntimeMetadata?
    @State private var autosaveTask: Task<Void, Never>?
    @State private var isReverting = false
    /// Sheet size when presented as a modal (ignored in full-screen). A normal
    /// medium card by default — the toolbar's expand button is there for when
    /// the user wants the roomy full-screen canvas.
    @State private var detent: PresentationDetent = .medium

    private enum Mode: String, CaseIterable { case design, source, runtime }

    init(block: CodeBlock, expanded: Binding<Bool>, onSave: @escaping (CodeBlock) -> Void) {
        self.block = block
        self.onSave = onSave
        _expanded = expanded
        _html = State(initialValue: block.html)
        _runtime = State(initialValue: block.runtime)
        _original = State(initialValue: block.html)
        _originalRuntime = State(initialValue: block.runtime)
        // Kinds without live chrome yet still get a useful design surface
        // (editable content), so default everything to the live editor.
        _mode = State(initialValue:
            block.resolvedKind == .interactive ? .runtime : .design)
    }

    /// Persist the given content back to the block on the page.
    private func persist(_ value: String, allowWhileReverting: Bool = false) {
        guard allowWhileReverting || !isReverting else { return }
        var updated = block
        updated.html = value
        var savedRuntime = runtime
        if value != original {
            savedRuntime?.repairAttempts = 0
            savedRuntime?.lastRepairSummary = nil
        }
        updated.runtime = savedRuntime
        if updated.kind == nil { updated.kind = updated.resolvedKind }
        onSave(updated)
    }

    /// Save-as-you-go: every edit is persisted shortly after it happens, so
    /// leaving the Studio — even without tapping Done — never loses work.
    private func scheduleAutosave(_ value: String) {
        guard !isReverting else { return }
        autosaveTask?.cancel()
        autosaveTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { return }
            await MainActor.run { persist(value) }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch mode {
                case .design:
                    LiveBlockEditor(html: $html, block: block, runtime: runtime)
                case .source:
                    TextEditor(text: $html)
                        .scrollContentBackground(.hidden)
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable)
                        .padding(.horizontal, 8)
                case .runtime:
                    runtimePanel
                }
            }
            .background(Pen.paper.ignoresSafeArea())
            .tint(Pen.inkAccent)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Pen.paper, for: .navigationBar)
            .toolbarBackgroundVisibility(.visible, for: .navigationBar)
            .onChange(of: html) { _, value in scheduleAutosave(value) }
            .onDisappear { autosaveTask?.cancel() }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Mode", selection: $mode) {
                        Image(systemName: block.resolvedKind == .interactive ? "eye" : "wand.and.stars")
                            .tag(Mode.design)
                        Image(systemName: "chevron.left.forwardslash.chevron.right").tag(Mode.source)
                        if block.resolvedKind == .interactive {
                            Image(systemName: "lock.shield").tag(Mode.runtime)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: block.resolvedKind == .interactive ? 180 : 120)
                }
                ToolbarItem(placement: .cancellationAction) {
                    // Changes are auto-saved as you go, so Cancel explicitly
                    // reverts to how the block was when the Studio opened.
                    Button("Revert") {
                        isReverting = true
                        autosaveTask?.cancel()
                        runtime = originalRuntime
                        persist(original, allowWhileReverting: true)
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    // Expand into (or collapse out of) full-screen. Flush the
                    // current content first so the swap carries the latest edits.
                    Button {
                        autosaveTask?.cancel()
                        persist(html)
                        expanded.toggle()
                    } label: {
                        Image(systemName: expanded
                              ? "arrow.down.right.and.arrow.up.left"
                              : "arrow.up.left.and.arrow.down.right")
                    }
                    .help(expanded ? "Collapse" : "Full view")

                    Button("Done") {
                        autosaveTask?.cancel()
                        persist(html)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
    }

    private var runtimePanel: some View {
        List {
            Section {
                Toggle("Automatic AI Repair", isOn: Binding(
                    get: { runtime?.isAutoRepairEnabled ?? true },
                    set: { enabled in
                        var next = runtime ?? InteractiveRuntimeMetadata()
                        next.autoRepairEnabled = enabled
                        runtime = next
                        persist(html)
                    }
                ))
                LabeledContent(
                    "Attempts",
                    value: "\(runtime?.completedRepairAttempts ?? 0) of 2"
                )
                if let summary = runtime?.lastRepairSummary, !summary.isEmpty {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(Pen.inkFaded)
                }
                Button("Reset Repair Budget") {
                    var next = runtime ?? InteractiveRuntimeMetadata()
                    next.repairAttempts = 0
                    next.lastRepairSummary = nil
                    runtime = next
                    persist(html)
                }
            } header: {
                Text("Self-Healing")
            } footer: {
                Text("Only generated source and bounded error details are sent for repair—never the DOM, form values, private storage, or Penpal notes.")
            }

            Section("Private Browser Storage") {
                LabeledContent("Isolation", value: "This block only")
                LabeledContent(
                    "Quota",
                    value: ByteCountFormatter.string(
                        fromByteCount: Int64(runtime?.storageQuotaBytes ?? 5 * 1024 * 1024),
                        countStyle: .file
                    )
                )
                Button("Clear Block Data", role: .destructive) {
                    InteractiveRuntimeStorage.clearData(for: block.id)
                }
            }

            Section("Allowed Domains") {
                if (runtime?.allowedDomains ?? []).isEmpty {
                    Text("No domains always allowed")
                        .foregroundStyle(Pen.inkFaded)
                } else {
                    ForEach(runtime?.allowedDomains ?? [], id: \.self) { host in
                        HStack {
                            Label(host, systemImage: "network")
                            Spacer()
                            Button(role: .destructive) {
                                runtime?.allowedDomains.removeAll { $0 == host }
                                InteractiveRuntimeStorage.revoke(
                                    .domain(host: host, reason: "Revoked"),
                                    for: block.id
                                )
                                persist(html)
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Section("Allowed Capabilities") {
                if (runtime?.allowedCapabilities ?? []).isEmpty {
                    Text("No capabilities always allowed")
                        .foregroundStyle(Pen.inkFaded)
                } else {
                    ForEach(runtime?.allowedCapabilities ?? [], id: \.self) { item in
                        HStack {
                            Label(item, systemImage: "checkmark.shield")
                            Spacer()
                            Button(role: .destructive) {
                                runtime?.allowedCapabilities.removeAll { $0 == item }
                                InteractiveRuntimeStorage.revoke(
                                    .capability(id: item, reason: "Revoked"),
                                    for: block.id
                                )
                                persist(html)
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let manifest = runtime?.manifest {
                Section("Requested Dependencies") {
                    if manifest.dependencies.isEmpty {
                        Text("No external libraries")
                            .foregroundStyle(Pen.inkFaded)
                    } else {
                        ForEach(manifest.dependencies) { dependency in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(dependency.kind.capitalized)
                                    .font(.caption.weight(.semibold))
                                Text(dependency.url)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(Pen.inkFaded)
                            }
                        }
                    }
                }
            }

            Section {
                Button("Reset Permissions", role: .destructive) {
                    runtime?.allowedDomains = []
                    runtime?.allowedCapabilities = []
                    InteractiveRuntimeStorage.clearSession(for: block.id)
                    persist(html)
                }
            } footer: {
                Text("Interactive code never receives Penpal notes, credentials, or another block’s storage.")
            }
        }
        .scrollContentBackground(.hidden)
    }

    private var title: String {
        switch block.resolvedKind {
        case .text: "Text Studio"
        case .table: "Table Studio"
        case .checklist: "Checklist Studio"
        case .image: "Image Studio"
        case .mermaid: "Diagram Studio"
        case .web: "Web Studio"
        case .interactive: "Interactive Studio"
        case .code: "Code Studio"
        case .attachment: "Attachment Studio"
        }
    }
}

// MARK: - Live editing web view

/// Renders a block in "studio" mode and streams every content change back
/// into `html`, reusing the exact same runtime and serialization as the
/// on-page `CodeBlockView` so the Studio and the page can never diverge.
private struct LiveBlockEditor: UIViewRepresentable {
    @Binding var html: String
    let block: CodeBlock
    let runtime: InteractiveRuntimeMetadata?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var parent: LiveBlockEditor
        /// The document source we last loaded — compared against the binding so
        /// Source-tab edits reload but live commits from the web do not.
        var lastLoaded = ""
        /// A commit that originated in the web view; skip the next reload.
        var fromWeb = false

        init(_ parent: LiveBlockEditor) { self.parent = parent }

        func userContentController(_ controller: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame,
                  parent.block.resolvedKind != .interactive,
                  message.name == "penpalBlockChanged",
                  let body = message.body as? [String: Any],
                  let html = body["html"] as? String,
                  !html.isEmpty,
                  html != parent.html else { return }
            fromWeb = true
            parent.html = html
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard parent.block.resolvedKind != .interactive else { return }
            webView.evaluateJavaScript(
                "window.penpalSetMode && window.penpalSetMode('studio')",
                completionHandler: nil)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url,
                  let scheme = url.scheme?.lowercased() else {
                decisionHandler(.cancel)
                return
            }
            if scheme == "about" || scheme == "data" || scheme == "blob" {
                decisionHandler(.allow)
                return
            }
            if let allowed = parent.contentBaseURL,
               scheme == allowed.scheme?.lowercased(),
               url.host?.lowercased() == allowed.host?.lowercased() {
                decisionHandler(.allow)
                return
            }
            if parent.block.resolvedKind == .interactive {
                if navigationAction.targetFrame?.isMainFrame == false,
                   scheme == "https",
                   let host = url.host?.lowercased() {
                    let allowedDomains = InteractiveRuntimePolicy.normalizedDomains(
                        persistent: parent.runtime?.allowedDomains ?? [],
                        session: InteractiveRuntimeStorage.domains(for: parent.block.id)
                    )
                    if allowedDomains.contains(host) {
                        decisionHandler(.allow)
                        return
                    }
                }
                decisionHandler(.cancel)
                return
            }
            if navigationAction.targetFrame?.isMainFrame == false,
               (scheme == "https" || scheme == "http"),
               let host = url.host,
               InteractiveRuntimePolicy.normalizePublicHost(host) != nil {
                decisionHandler(.allow)
                return
            }
            if navigationAction.navigationType == .linkActivated,
               (scheme == "https" || scheme == "http") {
                UIApplication.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }

    private final class WeakMessageProxy: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(_ target: WKScriptMessageHandler) { self.target = target }
        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            target?.userContentController(userContentController, didReceive: message)
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let isInteractive = block.resolvedKind == .interactive
        if isInteractive {
            config.websiteDataStore = InteractiveRuntimeStorage.dataStore(for: block.id)
            let domains = InteractiveRuntimePolicy.normalizedDomains(
                persistent: runtime?.allowedDomains ?? [],
                session: InteractiveRuntimeStorage.domains(for: block.id)
            )
            let capabilities = Array(Set(
                (runtime?.allowedCapabilities ?? [])
                + InteractiveRuntimeStorage.capabilities(for: block.id)
            )).sorted()
            config.userContentController.addUserScript(WKUserScript(
                source: InteractiveRuntimeBridge.javaScript(
                    domains: domains,
                    capabilities: capabilities
                ),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        } else {
            config.userContentController.addUserScript(WKUserScript(
                source: CodeBlockView.editingBridgeJavaScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true))
            config.userContentController.add(
                WeakMessageProxy(context.coordinator),
                name: "penpalBlockChanged"
            )
        }

        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        #if DEBUG
        if #available(iOS 16.4, *) { web.isInspectable = true }
        #endif
        context.coordinator.lastLoaded = html
        web.loadHTMLString(document(), baseURL: contentBaseURL)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        // A change that came from the web view must not trigger a reload —
        // that would blow away the caret and the current selection.
        if context.coordinator.fromWeb {
            context.coordinator.fromWeb = false
            context.coordinator.lastLoaded = html
            return
        }
        guard context.coordinator.lastLoaded != html else { return }
        context.coordinator.lastLoaded = html
        web.loadHTMLString(document(), baseURL: contentBaseURL)
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController
            .removeScriptMessageHandler(forName: "penpalBlockChanged")
    }

    private var contentBaseURL: URL? {
        guard block.resolvedKind == .interactive else {
            return CodeBlockView.contentBaseURL
        }
        let host = "block-\(block.id.uuidString.lowercased()).interactive.penpal.invalid"
        return URL(string: "https://\(host)/")
    }

    private func document() -> String {
        guard block.resolvedKind == .interactive else {
            return CodedPaper.blockDocument(from: html)
        }
        let policy = InteractiveRuntimePolicy.contentSecurityPolicy(
            persistentDomains: runtime?.allowedDomains ?? [],
            sessionDomains: InteractiveRuntimeStorage.domains(for: block.id)
        )
        return CodedPaper.interactiveDocument(
            from: html,
            contentSecurityPolicy: policy
        )
    }
}
