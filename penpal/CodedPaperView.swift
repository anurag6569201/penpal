//
//  CodedPaperView.swift
//  penpal
//
//  A "coded paper": the note is not an ink canvas but a rendered HTML page.
//  Whatever the web can do — CSS, JS, canvas, CDN libraries — can live on
//  this paper. Toggle between the rendered page and its source code.
//

import SwiftUI
import WebKit

// MARK: - Starter template

enum CodedPaper {

    /// Seed content for a freshly created coded paper. Shows that HTML, CSS
    /// and JS all work, styled to still feel like a sheet of paper.
    static let starterHTML = """
    <!-- Coded Paper: this page IS the note.
         Plain HTML + CSS + JS. You can load any library from a CDN,
         e.g. <script src="https://cdn.jsdelivr.net/npm/katex@0.16/dist/katex.min.js"></script> -->
    <style>
      h1 { margin: 0 0 6px; font-size: 28px; }
      .chip {
        display: inline-block; padding: 2px 12px; border-radius: 999px;
        background: rgba(255, 214, 10, 0.28); font-size: 13px; font-weight: 600;
      }
      button {
        font: inherit; padding: 8px 18px; border-radius: 10px;
        border: 1px solid rgba(99, 102, 241, 0.4);
        background: rgba(99, 102, 241, 0.12); color: inherit;
      }
      canvas { width: 100%; height: 120px; display: block; margin-top: 18px; }
    </style>

    <h1>Coded Paper</h1>
    <p><span class="chip">HTML + CSS + JS</span></p>
    <p>This sheet is a live web page. Tap the <strong>&lt;/&gt;</strong> toggle
       in the corner to edit its code — anything the web can do can live here.</p>
    <button id="tap">Tapped 0 times</button>
    <canvas id="wave"></canvas>

    <script>
      let n = 0;
      const b = document.getElementById('tap');
      b.addEventListener('click', () => { b.textContent = `Tapped ${++n} times`; });

      const c = document.getElementById('wave');
      const g = c.getContext('2d');
      c.width  = c.clientWidth  * devicePixelRatio;
      c.height = c.clientHeight * devicePixelRatio;
      g.strokeStyle = '#6366f1';
      g.lineWidth = 2 * devicePixelRatio;
      g.beginPath();
      for (let x = 0; x < c.width; x++) {
        const y = c.height / 2 + Math.sin(x / (18 * devicePixelRatio)) * c.height / 3;
        x === 0 ? g.moveTo(x, y) : g.lineTo(x, y);
      }
      g.stroke();
    </script>
    """

    /// Seed content for a freshly inserted code block on an ink page. A tiny
    /// live graph, no chrome — it should read as "part of the page", something
    /// the user can annotate on top of.
    static let blockStarterHTML = """
    <style>
      html, body { margin: 0; height: 100%; }
      #wrap { height: 100%; }
      canvas { width: 100%; height: 100%; display: block; }
    </style>
    <div id="wrap"><canvas id="c"></canvas></div>
    <script>
      const c = document.getElementById('c');
      const g = c.getContext('2d');
      function draw() {
        const dpr = window.devicePixelRatio || 1;
        c.width = c.clientWidth * dpr;
        c.height = c.clientHeight * dpr;
        const w = c.width, h = c.height;
        g.clearRect(0, 0, w, h);
        // axes
        g.strokeStyle = 'rgba(120,120,140,0.35)';
        g.lineWidth = dpr;
        g.beginPath();
        g.moveTo(0, h / 2); g.lineTo(w, h / 2);
        g.moveTo(w / 2, 0); g.lineTo(w / 2, h);
        g.stroke();
        // y = sin(x)
        g.strokeStyle = '#4A4E9E';
        g.lineWidth = 2.5 * dpr;
        g.beginPath();
        for (let px = 0; px < w; px++) {
          const x = (px - w / 2) / (w / 12);
          const y = Math.sin(x);
          const py = h / 2 - y * (h / 3);
          px === 0 ? g.moveTo(px, py) : g.lineTo(px, py);
        }
        g.stroke();
      }
      draw();
      window.addEventListener('resize', draw);
    </script>
    """

    // The mermaid runtime (in CodeBlockView) renders from this <pre>'s source
    // and loads the library itself, so the template stays script-free and the
    // saved note only ever holds the diagram source, never the rendered SVG.
    static let mermaidBlockHTML = """
    <div id="penpal-content">
    <style>
      html, body { margin: 0; min-height: 100%; font-family: -apple-system, sans-serif; }
    </style>
    <pre class="mermaid" data-penpal-kind="mermaid">flowchart LR
      A[Idea] --> B[Build]
      B --> C[Learn]
      C --> A</pre>
    </div>
    """

    static let textBlockHTML = """
    <div id="penpal-content">
    <style>
      html, body { margin: 0; font-family: -apple-system, sans-serif; color: #252530; }
      #penpal-content .note { padding: 18px; line-height: 1.5; font-size: 16px; }
      #penpal-content .note h1 { font-size: 26px; margin: 0 0 10px; }
      #penpal-content .note h2 { font-size: 21px; margin: 0 0 8px; }
      #penpal-content .note h3 { font-size: 18px; margin: 0 0 8px; }
      #penpal-content .note blockquote { margin: 8px 0; padding-left: 14px;
        border-left: 3px solid rgba(99,102,241,.5); color: #4a4a58; }
      #penpal-content .note pre { background: rgba(120,120,140,.12); padding: 10px 12px;
        border-radius: 8px; overflow: auto; font-family: ui-monospace, monospace; }
      #penpal-content .note a { color: #4A4E9E; }
      /* Callout presets — persisted so they render even without the runtime. */
      #penpal-content .note.callout-note,
      #penpal-content .note.callout-tip,
      #penpal-content .note.callout-warn,
      #penpal-content .note.callout-quote {
        border-left: 4px solid #4A4E9E; border-radius: 10px;
        padding: 14px 16px 14px 16px;
      }
      #penpal-content .note.callout-note { background: rgba(74,78,158,.10); border-color: #4A4E9E; }
      #penpal-content .note.callout-tip { background: rgba(26,127,90,.10); border-color: #1a7f5a; }
      #penpal-content .note.callout-warn { background: rgba(176,83,42,.10); border-color: #b0532a; }
      #penpal-content .note.callout-quote { background: rgba(120,120,140,.10); border-color: #8a8a9a; font-style: italic; }
      @media (prefers-color-scheme: dark) { html, body { color: #ececf0; }
        #penpal-content .note blockquote { color: #c7c7d2; } }
    </style>
    <section class="note" data-penpal-kind="text" data-penpal-editable="true">
      <h3>Text block</h3><p>Enter Arrange mode to format this text — styles, colour, lists, callouts and more.</p>
    </section>
    </div>
    """

    static let tableBlockHTML = """
    <div id="penpal-content">
    <style>
      html, body { margin: 0; font-family: -apple-system, sans-serif; color: #252530; }
      #penpal-content table { width: 100%; border-collapse: collapse; }
      #penpal-content th, #penpal-content td { border: 1px solid rgba(80,80,95,.28); padding: 10px; text-align: left; }
      #penpal-content th { background: rgba(99,102,241,.1); }
      #penpal-content table.pp-striped tbody tr:nth-child(even) td { background: rgba(99,102,241,.06); }
      #penpal-content table.pp-noborder th, #penpal-content table.pp-noborder td { border: none; }
      @media (prefers-color-scheme: dark) { html, body { color: #ececf0; } }
    </style>
    <table data-penpal-kind="table">
      <thead><tr><th>Column 1</th><th>Column 2</th><th>Column 3</th></tr></thead>
      <tbody><tr><td></td><td></td><td></td></tr><tr><td></td><td></td><td></td></tr></tbody>
    </table>
    </div>
    """

    static let checklistBlockHTML = """
    <div id="penpal-content">
    <style>
      html, body { margin: 0; font-family: -apple-system, sans-serif; color: #252530; }
      #penpal-content .list { padding: 12px 16px; border-radius: 14px; background: rgba(99,102,241,.06); --pp-accent: #4A4E9E; }
      #penpal-content .item { display: flex; gap: 10px; align-items: center; padding: 8px 0; font-size: 16px; }
      #penpal-content .penpal-item-text { flex: 1; outline: none; }
      #penpal-content input { width: 20px; height: 20px; flex: none; accent-color: var(--pp-accent, #4A4E9E); }
      @media (prefers-color-scheme: dark) { html, body { color: #ececf0; } }
    </style>
    <div class="list" data-penpal-kind="checklist">
      <div class="item"><input type="checkbox"><span class="penpal-item-text">First item</span></div>
      <div class="item"><input type="checkbox"><span class="penpal-item-text">Second item</span></div>
      <div class="item"><input type="checkbox"><span class="penpal-item-text">Third item</span></div>
    </div>
    </div>
    """

    // MARK: - Generated block bodies (PEN-40)

    /// Model text is untrusted markup. Everything generated goes through here
    /// before it reaches a web view, so a stray `<script>` in a table cell is
    /// content, not code.
    static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    /// Build a table from pipe-delimited lines, first row treated as the
    /// header. Markdown separator rows (`---|---`) are dropped so a model
    /// that answers in markdown still lands correctly.
    static func tableBlockHTML(from body: String) -> String {
        let rows = body
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { line -> [String] in
                var inner = line
                if inner.hasPrefix("|") { inner.removeFirst() }
                if inner.hasSuffix("|") { inner.removeLast() }
                return inner.split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
            }
            .filter { cells in
                // A markdown rule row carries no information.
                !cells.isEmpty && !cells.allSatisfy {
                    $0.isEmpty || $0.allSatisfy { c in c == "-" || c == ":" }
                }
            }
        guard let header = rows.first else { return tableBlockHTML }

        let headCells = header
            .map { "<th>\(escapeHTML($0))</th>" }
            .joined()
        let bodyRows = rows.dropFirst().map { cells -> String in
            // Ragged rows are padded so the grid stays rectangular.
            let padded = cells + Array(repeating: "",
                                       count: max(0, header.count - cells.count))
            let tds = padded.prefix(header.count)
                .map { "<td>\(escapeHTML($0))</td>" }
                .joined()
            return "<tr>\(tds)</tr>"
        }.joined()

        return tableBlockHTML
            .replacingOccurrences(
                of: "<thead><tr><th>Column 1</th><th>Column 2</th><th>Column 3</th></tr></thead>",
                with: "<thead><tr>\(headCells)</tr></thead>")
            .replacingOccurrences(
                of: "<tbody><tr><td></td><td></td><td></td></tr><tr><td></td><td></td><td></td></tr></tbody>",
                with: "<tbody>\(bodyRows)</tbody>")
    }

    /// Build a checklist from one item per line, tolerating the bullet and
    /// numbering styles a model reaches for unprompted.
    static func checklistBlockHTML(from body: String) -> String {
        let items = body
            .split(separator: "\n")
            .map { line -> (text: String, checked: Bool) in
                var text = line.trimmingCharacters(in: .whitespaces)
                var checked = false
                let checkedMarkers = ["- [x] ", "- [X] ", "* [x] ", "* [X] "]
                let uncheckedMarkers = ["- [ ] ", "* [ ] ", "- ", "* ", "• "]
                if let match = checkedMarkers.first(where: { text.hasPrefix($0) }) {
                    checked = true
                    text = String(text.dropFirst(match.count))
                } else if let match = uncheckedMarkers.first(where: { text.hasPrefix($0) }) {
                    text = String(text.dropFirst(match.count))
                }
                // "1. Step" / "2) Step"
                if let dot = text.firstIndex(where: { $0 == "." || $0 == ")" }),
                   text[text.startIndex..<dot].allSatisfy(\.isNumber),
                   dot > text.startIndex {
                    text = String(text[text.index(after: dot)...])
                        .trimmingCharacters(in: .whitespaces)
                }
                return (text: text, checked: checked)
            }
            .filter { !$0.text.isEmpty }
        guard !items.isEmpty else { return checklistBlockHTML }

        let rendered = items.map { item in
            let checkbox = item.checked
                ? "<input type=\"checkbox\" checked>"
                : "<input type=\"checkbox\">"
            return "<div class=\"item\">\(checkbox)"
                + "<span class=\"penpal-item-text\">\(escapeHTML(item.text))</span></div>"
        }.joined()

        return checklistBlockHTML.replacingOccurrences(
            of: "<div class=\"item\"><input type=\"checkbox\"><span class=\"penpal-item-text\">First item</span></div>\n  <div class=\"item\"><input type=\"checkbox\"><span class=\"penpal-item-text\">Second item</span></div>\n  <div class=\"item\"><input type=\"checkbox\"><span class=\"penpal-item-text\">Third item</span></div>",
            with: rendered)
    }

    static func imageBlockHTML(base64JPEG: String) -> String {
        """
        <div id="penpal-content">
        <style>
          html, body { margin: 0; width: 100%; height: 100%; }
          #penpal-content { overflow: hidden; }
          #penpal-content img { width: 100%; height: 100%; display: block; object-fit: contain; }
        </style>
        <img data-penpal-kind="image"
             src="data:image/jpeg;base64,\(base64JPEG)" alt="Note attachment">
        </div>
        """
    }

    /// A flexible media card. Starts empty (showing input fields) and, once the
    /// user drops in a file or a URL, embeds an image, video, audio player,
    /// YouTube frame, or a link card. The interactive fields are injected by
    /// the block runtime and never persisted; only the chosen media is saved.
    static let attachmentBlockHTML = """
    <div id="penpal-content">
    <style>
      html, body { margin: 0; height: 100%; font-family: -apple-system, sans-serif; color: #252530; }
      #penpal-content { height: 100%; }
      .pp-attach { height: 100%; box-sizing: border-box; display: flex; }
      .pp-attach figure { margin: 0; flex: 1; min-width: 0; display: flex; flex-direction: column; }
      .pp-attach img, .pp-attach video, .pp-attach iframe {
        width: 100%; height: 100%; flex: 1; display: block; object-fit: contain;
        border: 0; background: #000; border-radius: 10px; min-height: 0;
      }
      .pp-attach.pp-fill img, .pp-attach.pp-fill video { object-fit: cover; }
      .pp-attach audio { width: 100%; margin: auto; }
      .pp-attach a.pp-link {
        display: flex; gap: 12px; align-items: center; width: 100%; padding: 16px;
        text-decoration: none; color: inherit; box-sizing: border-box;
        background: rgba(99,102,241,.06); border-radius: 12px;
      }
      .pp-attach a.pp-link .pp-link-ic { font-size: 22px; }
      .pp-attach a.pp-link .pp-link-t { font-weight: 600; word-break: break-all; }
      @media (prefers-color-scheme: dark) { html, body { color: #ececf0; } }
    </style>
    <div class="pp-attach" data-penpal-kind="attachment"></div>
    </div>
    """

    /// Generated fragments receive browser power through a per-block policy.
    /// The CSP is rebuilt from consented domains on every load; native
    /// navigation policy remains the second boundary.
    static func interactiveDocument(
        from source: String,
        contentSecurityPolicy: String = InteractiveRuntimePolicy
            .contentSecurityPolicy(persistentDomains: [])
    ) -> String {
        """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">
        <style>
          :root { color-scheme: light dark; }
          html, body { margin: 0; height: 100%; background: transparent; }
          body {
            overflow: hidden;
            font: 15px/1.5 -apple-system, "SF Pro Text", "Helvetica Neue", sans-serif;
            color: #1c1c1e;
            -webkit-text-size-adjust: 100%;
            -webkit-user-select: none;
            user-select: none;
            -webkit-touch-callout: none;
            touch-action: manipulation;
          }
          button, input, select { font: inherit; }
          @media (prefers-color-scheme: dark) { body { color: #ececf0; } }
        </style>
        </head>
        <body data-penpal-kind="interactive">
        \(source)
        </body>
        </html>
        """
    }

    /// Wraps a code block's source in a tight, transparent document (no page
    /// padding), so the asset fills its frame and blends into the paper.
    static func blockDocument(from source: String) -> String {
        let lowered = source.lowercased()
        if lowered.contains("<html") || lowered.contains("<!doctype") {
            return source
        }
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <style>
          :root { color-scheme: light dark; }
          html, body { margin: 0; height: 100%; background: transparent; }
          body {
            font: 15px/1.5 -apple-system, "SF Pro Text", "Helvetica Neue", sans-serif;
            color: #1c1c1e;
            -webkit-text-size-adjust: 100%;
            /* A block is operated by finger on a page that is also being
               written on: suppress the selection magnifier, the long-press
               callout and double-tap zoom so a tap on a control reads as a
               control press. Authors can override in their own <style>,
               which lands later in the document. */
            -webkit-user-select: none;
            user-select: none;
            -webkit-touch-callout: none;
            touch-action: manipulation;
          }
          @media (prefers-color-scheme: dark) { body { color: #ececf0; } }
        </style>
        </head>
        <body>
        \(source)
        </body>
        </html>
        """
    }

    /// Wraps a fragment in a minimal paper-styled document. If the source is
    /// already a full document (<html> / <!doctype>), it is used untouched.
    static func fullDocument(from source: String) -> String {
        let lowered = source.lowercased()
        if lowered.contains("<html") || lowered.contains("<!doctype") {
            return source
        }
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <style>
          :root { color-scheme: light dark; }
          html, body { margin: 0; background: transparent; }
          body {
            padding: 28px 32px 60px;
            font: 17px/1.65 -apple-system, "SF Pro Text", "Helvetica Neue", sans-serif;
            color: #1c1c1e;
            -webkit-text-size-adjust: 100%;
          }
          @media (prefers-color-scheme: dark) { body { color: #ececf0; } }
        </style>
        </head>
        <body>
        \(source)
        </body>
        </html>
        """
    }
}

// MARK: - View

struct CodedPaperView: View {
    @ObservedObject var store: NotesStore

    private enum Mode: String, CaseIterable {
        case paper
        case code
    }

    @State private var mode: Mode = .paper
    @State private var html: String = ""
    @State private var baselineHTML: String = ""
    @State private var renderedHTML: String = ""
    @State private var loadedNoteID: UUID?
    @State private var saveTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Pen.paper.ignoresSafeArea()

            switch mode {
            case .paper:
                WebPaper(html: renderedHTML)
                    .ignoresSafeArea(edges: .bottom)
            case .code:
                codeEditor
            }

            modeToggle
                .padding(.trailing, 16)
                .padding(.top, 10)
        }
        .onAppear { syncFromStore() }
        .onChange(of: store.selectedNoteID) { _, _ in syncFromStore() }
        .onChange(of: html) { _, value in scheduleSave(value) }
        .onChange(of: mode) { _, newMode in
            if newMode == .paper {
                commitNow()
                renderedHTML = CodedPaper.fullDocument(from: html)
            }
        }
        .onDisappear { commitNow() }
    }

    // MARK: Subviews

    private var modeToggle: some View {
        Picker("Mode", selection: $mode) {
            Image(systemName: "doc.richtext").tag(Mode.paper)
            Image(systemName: "chevron.left.forwardslash.chevron.right").tag(Mode.code)
        }
        .pickerStyle(.segmented)
        .frame(width: 130)
        .padding(4)
        .background(Pen.paperRaised, in: Capsule())
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
    }

    private var codeEditor: some View {
        TextEditor(text: $html)
            .font(.system(.footnote, design: .monospaced))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 12)
            .padding(.top, 52)   // clear the floating toggle
            .background(Pen.paperRaised.ignoresSafeArea())
    }

    // MARK: Sync

    private func syncFromStore() {
        guard let note = store.selectedNote, note.isCoded else { return }
        guard loadedNoteID != note.id else { return }
        commitNow()   // don't lose pending edits of the previous coded paper
        loadedNoteID = note.id
        let initial = note.htmlContent ?? CodedPaper.starterHTML
        baselineHTML = initial
        html = initial
        renderedHTML = CodedPaper.fullDocument(from: initial)
        mode = .paper
    }

    private func scheduleSave(_ value: String) {
        guard let id = loadedNoteID, value != baselineHTML else { return }
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard loadedNoteID == id, value != baselineHTML else { return }
                baselineHTML = value
                store.updateHTML(value, for: id)
            }
        }
    }

    private func commitNow() {
        saveTask?.cancel()
        guard let id = loadedNoteID, html != baselineHTML else { return }
        baselineHTML = html
        store.updateHTML(html, for: id)
    }
}

// MARK: - WKWebView wrapper

private struct WebPaper: UIViewRepresentable {
    let html: String

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastHTML = ""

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
            if let base = CodeBlockView.contentBaseURL,
               scheme == base.scheme?.lowercased(),
               url.host?.lowercased() == base.host?.lowercased() {
                decisionHandler(.allow)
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

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        // Transparent so the page sits on the app's paper background —
        // the web content should feel like part of the note, not a browser.
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        #if DEBUG
        if #available(iOS 16.4, *) { web.isInspectable = true }
        #endif
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        guard context.coordinator.lastHTML != html else { return }
        context.coordinator.lastHTML = html
        // Real origin, not a null one — see CodeBlockView.contentBaseURL.
        web.loadHTMLString(html, baseURL: CodeBlockView.contentBaseURL)
    }
}
