import AppKit
import Foundation

enum AppKind: String, CaseIterable, Hashable {
    case antigravity
    case claude

    var displayName: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .claude: return "Claude"
        }
    }

    var port: Int {
        switch self {
        case .antigravity: return 9301
        case .claude: return 9302
        }
    }

    var bundleID: String {
        switch self {
        case .antigravity: return "com.google.antigravity"
        case .claude: return "com.anthropic.claudefordesktop"
        }
    }

    var appBundleName: String {
        switch self {
        case .antigravity: return "Antigravity.app"
        case .claude: return "Claude.app"
        }
    }

    var fallbackSymbol: String {
        switch self {
        case .antigravity: return "sparkles"
        case .claude: return "bubble.left.and.text.bubble.right"
        }
    }
}

struct TargetApp: Identifiable, Hashable {
    let kind: AppKind
    let bundleID: String
    let name: String
    let path: String?
    let port: Int

    var id: String { kind.rawValue }
    var isInstalled: Bool { path != nil }
}

struct FontOption: Identifiable, Hashable {
    let file: String
    let label: String
    var id: String { file }
}

enum Engine {
    static let fontOptions: [FontOption] = [
        FontOption(file: "Vazirmatn", label: "وزیرمتن"),
        FontOption(file: "Sahel", label: "ساحل"),
        FontOption(file: "Samim", label: "صمیم"),
        FontOption(file: "Shabnam", label: "شبنم"),
        FontOption(file: "Gandom", label: "گندم"),
    ]

    // MARK: - App Discovery & Lifecycle

    static func discover() -> [TargetApp] {
        let fm = FileManager.default
        let ws = NSWorkspace.shared
        let searchRoots = [
            URL(fileURLWithPath: "/Applications"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]

        return AppKind.allCases.map { kind in
            var resolvedURL: URL?

            if let url = ws.urlForApplication(withBundleIdentifier: kind.bundleID),
                fm.fileExists(atPath: url.path)
            {
                resolvedURL = url
            } else {
                for root in searchRoots {
                    let candidate = root.appendingPathComponent(kind.appBundleName)
                    if fm.fileExists(atPath: candidate.path) {
                        resolvedURL = candidate
                        break
                    }
                }
            }

            return TargetApp(
                kind: kind,
                bundleID: kind.bundleID,
                name: kind.displayName,
                path: resolvedURL?.path,
                port: kind.port
            )
        }
    }

    static func icon(for app: TargetApp) -> NSImage? {
        guard let path = app.path else { return nil }
        let image = NSWorkspace.shared.icon(forFile: path)
        image.size = NSSize(width: 32, height: 32)
        return image
    }

    static func running(_ app: TargetApp) -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == app.bundleID }
    }

    static func isRunning(_ app: TargetApp) -> Bool { running(app) != nil }

    static func launch(_ app: TargetApp) {
        guard let path = app.path else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = ["--remote-debugging-port=\(app.port)"]
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config)
    }

    /// Gracefully quits the running app so it saves state, then relaunches it with the debug port.
    static func restart(_ app: TargetApp) async -> Bool {
        guard app.isInstalled else { return false }
        if let instance = running(app) {
            instance.terminate()
            for _ in 0..<25 where isRunning(app) {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if isRunning(app) { return false }
        }
        launch(app)
        for _ in 0..<25 {
            if !(await targets(port: app.port).isEmpty) { return true }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }

    // MARK: - Chrome DevTools Protocol

    struct Target { let ws: String }

    static func targets(port: Int) async -> [Target] {
        guard let url = URL(string: "http://127.0.0.1:\(port)/json/list") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        guard let (data, _) = try? await URLSession.shared.data(for: request),
            let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }

        let allowedTypes: Set<String> = ["page", "webview", "iframe"]
        return list.compactMap { item in
            guard let type = item["type"] as? String,
                allowedTypes.contains(type),
                let ws = item["webSocketDebuggerUrl"] as? String,
                let pageURL = item["url"] as? String,
                !pageURL.hasPrefix("devtools://"),
                pageURL != "about:blank"
            else { return nil }
            return Target(ws: ws)
        }
    }

    static func inject(ws: String, source: String) async throws -> Int {
        guard let cdp = CDP(ws) else { return 0 }
        defer { cdp.close() }
        return try await cdp.evaluate(source)
    }

    // MARK: - CSS & Script Generation

    static func source(for app: AppKind, font: String, size: Double, rtl: Bool) -> String {
        let cssText = css(for: app, font: font, size: size, rtl: rtl)
        let options = "{\"app\":\(jsonString(app.rawValue)),\"rtl\":\(rtl),\"css\":\(jsonString(cssText))}"
        return "(" + injectorScript + ")(" + options + ")"
    }

    static func css(for app: AppKind, font: String, size: Double, rtl: Bool) -> String {
        var css = fontFace(font) ?? ""

        // Keep code blocks, inline code, and embedded code editors LTR and isolated.
        css += """
        pre, code, kbd, samp, .monaco-editor, .cm-editor, .xterm {
          direction: ltr !important;
          unicode-bidi: isolate !important;
          text-align: left !important;
        }
        pre *, .monaco-editor *, .cm-editor *, .xterm * {
          direction: ltr !important;
        }

        """

        if rtl {
            css += """
            [data-agent-rtl="rtl"] {
              direction: rtl !important;
              text-align: right !important;
              unicode-bidi: isolate !important;
            }
            [data-agent-rtl="ltr"] {
              direction: ltr !important;
              text-align: left !important;
              unicode-bidi: isolate !important;
            }
            [data-agent-rtl="rtl"] a,
            [data-agent-rtl="rtl"] strong,
            [data-agent-rtl="rtl"] b {
              unicode-bidi: isolate !important;
            }
            [data-agent-rtl-chip="ltr"] {
              direction: ltr !important;
              unicode-bidi: isolate !important;
            }

            /* Editable inputs: use unicode-bidi: normal to avoid Chromium caret bugs */
            [contenteditable="true"][data-agent-rtl="rtl"],
            [contenteditable="true"] [data-agent-rtl="rtl"],
            textarea[data-agent-rtl="rtl"],
            input[data-agent-rtl="rtl"] {
              direction: rtl !important;
              text-align: right !important;
              unicode-bidi: normal !important;
            }
            [contenteditable="true"][data-agent-rtl="ltr"],
            [contenteditable="true"] [data-agent-rtl="ltr"],
            textarea[data-agent-rtl="ltr"],
            input[data-agent-rtl="ltr"] {
              direction: ltr !important;
              text-align: left !important;
              unicode-bidi: normal !important;
            }

            /* RTL lists & blockquotes */
            ul[data-agent-rtl="rtl"], ol[data-agent-rtl="rtl"],
            ul:has(> li[data-agent-rtl="rtl"]), ol:has(> li[data-agent-rtl="rtl"]) {
              direction: rtl !important;
              text-align: right !important;
              padding-left: 0 !important;
              padding-right: 1.5em !important;
              padding-inline-start: 1.5em !important;
              padding-inline-end: 0 !important;
            }
            blockquote[data-agent-rtl="rtl"] {
              border-left: none !important;
              border-right: 3px solid currentColor !important;
              padding-left: 0 !important;
              padding-right: 1em !important;
            }

            /* Sidebar & navigation items */
            nav [data-agent-rtl="rtl"],
            aside [data-agent-rtl="rtl"],
            [role="navigation"] [data-agent-rtl="rtl"],
            [role="tree"] [data-agent-rtl="rtl"],
            [role="listbox"] [data-agent-rtl="rtl"],
            [class*="sidebar" i] [data-agent-rtl="rtl"],
            [class*="Sidebar"] [data-agent-rtl="rtl"] {
              direction: rtl !important;
              text-align: right !important;
            }
            nav span[data-agent-rtl="rtl"],
            aside span[data-agent-rtl="rtl"],
            [role="navigation"] span[data-agent-rtl="rtl"],
            [class*="sidebar" i] span[data-agent-rtl="rtl"],
            [class*="Sidebar"] span[data-agent-rtl="rtl"] {
              display: block !important;
              flex: 1 1 auto !important;
              min-width: 0 !important;
              width: 100% !important;
              text-align: right !important;
            }

            """

            switch app {
            case .antigravity:
                css += """
                a:has(> span[data-agent-rtl="rtl"]),
                button:has(> span[data-agent-rtl="rtl"]) {
                  text-align: right !important;
                }

                """
            case .claude:
                css += """
                nav a[data-agent-rtl="rtl"],
                nav li a:has([data-agent-rtl="rtl"]) {
                  text-align: right !important;
                }

                """
            }
        }

        if !font.isEmpty {
            let family = "\"AgentRTL \(font)\", system-ui, sans-serif"
            css += """
            [data-agent-rtl="rtl"]:not(pre, pre *, code, code *, kbd, samp),
            p[data-agent-rtl]:not(pre, pre *, code, code *),
            li[data-agent-rtl]:not(pre, pre *, code, code *),
            h1[data-agent-rtl], h2[data-agent-rtl], h3[data-agent-rtl],
            h4[data-agent-rtl], h5[data-agent-rtl], h6[data-agent-rtl],
            blockquote[data-agent-rtl], td[data-agent-rtl], th[data-agent-rtl],
            textarea[data-agent-rtl], [contenteditable="true"] [data-agent-rtl] {
              font-family: \(family) !important;
            }
            p[data-agent-rtl]:not(nav *, aside *),
            li[data-agent-rtl]:not(nav *, aside *),
            blockquote[data-agent-rtl],
            td[data-agent-rtl],
            textarea[data-agent-rtl],
            [contenteditable="true"] [data-agent-rtl] {
              font-size: \(Int(size))px !important;
            }

            """
        }

        return css
    }

    private static var fontFaces: [String: String] = [:]

    /// Bundles the selected .woff2 font as a base64 data URL so pages need no network or installed fonts.
    private static func fontFace(_ name: String) -> String? {
        guard !name.isEmpty else { return nil }
        if let cached = fontFaces[name] { return cached }
        guard
            let url = Bundle.main.resourceURL?.appendingPathComponent("fonts/\(name).woff2"),
            let data = try? Data(contentsOf: url)
        else { return nil }
        let face = """
        @font-face { font-family: "AgentRTL \(name)"; font-weight: 100 900; font-display: swap; src: url(data:font/woff2;base64,\(data.base64EncodedString())) format("woff2"); }

        """
        fontFaces[name] = face
        return face
    }

    // MARK: - Page Injector Script

    static let injectorScript = #"""
    (function (options) {
      var css = options.css;

      var PROSE_SEL = 'p,li,h1,h2,h3,h4,h5,h6,blockquote,td,th,dd,dt,figcaption,summary,textarea,input[type="text"],input[type="search"],[contenteditable="true"]';
      var LEAF_SEL = 'span,a,button,div,label';
      var SKIP_ANCESTOR = 'pre,code,kbd,samp,.monaco-editor,.cm-editor,.xterm,svg,script,style,noscript';
      var BLOCK_CHILD_SEL = 'p,div,ul,ol,li,h1,h2,h3,h4,h5,h6,blockquote,pre,table,section,article,nav,aside,header,footer,main,form';

      var RTL_RE = /[\u0590-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF]/;
      var LTR_RE = /[A-Za-z\u00C0-\u02AF\u0370-\u058F]/;

      function ensureStyle(root) {
        if (!root) return;
        var container = root.nodeType === 9 ? root.documentElement : root;
        if (!container) return;
        var style = root.getElementById ? root.getElementById('agent-rtl') : container.querySelector('#agent-rtl');
        if (!style) {
          style = (root.ownerDocument || document).createElement('style');
          style.id = 'agent-rtl';
          container.appendChild(style);
        }
        if (style.textContent !== css) style.textContent = css;
      }

      function dirOf(text) {
        if (!text) return null;
        var prose = text.replace(
          /\b(?:https?:\/\/\S+|[A-Za-z0-9_.-]+\/[A-Za-z0-9_./-]+|[A-Za-z0-9_-]+\.[A-Za-z0-9]{1,8}|[a-z]+[A-Z][A-Za-z0-9]*|[A-Z]{2,}[A-Z0-9_=-]*|[A-Za-z0-9]+_[A-Za-z0-9_]+)\b/g,
          ' '
        );
        var rtlCount = 0;
        var ltrCount = 0;
        var firstStrong = null;
        for (var i = 0; i < prose.length; i++) {
          var ch = prose[i];
          if (RTL_RE.test(ch)) {
            rtlCount++;
            if (!firstStrong) firstStrong = 'rtl';
          } else if (LTR_RE.test(ch)) {
            ltrCount++;
            if (!firstStrong) firstStrong = 'ltr';
          }
        }
        if (rtlCount === 0) return LTR_RE.test(text) ? 'ltr' : null;
        if (ltrCount === 0) return 'rtl';
        if (firstStrong === 'rtl') return 'rtl';
        return rtlCount >= ltrCount * 0.3 ? 'rtl' : 'ltr';
      }

      function extractText(el) {
        var tag = el.tagName;
        if (tag === 'TEXTAREA' || tag === 'INPUT') {
          return el.value || '';
        }
        var out = '';
        var isListItem = tag === 'LI';
        function walk(node) {
          var children = node.childNodes;
          for (var i = 0; i < children.length; i++) {
            var child = children[i];
            if (child.nodeType === 3) {
              out += child.textContent;
            } else if (child.nodeType === 1) {
              if (child.matches && child.matches('pre,code,kbd,samp,svg,script,style,.monaco-editor,.cm-editor,.xterm')) {
                continue;
              }
              if (isListItem && (child.tagName === 'UL' || child.tagName === 'OL')) {
                continue;
              }
              walk(child);
            }
          }
        }
        walk(el);
        return out;
      }

      function setAttr(el, dir) {
        if (!dir) {
          if (el.hasAttribute('data-agent-rtl')) el.removeAttribute('data-agent-rtl');
          return;
        }
        if (el.getAttribute('data-agent-rtl') !== dir) {
          el.setAttribute('data-agent-rtl', dir);
        }
      }

      function labelProse(el) {
        if (!el || el.nodeType !== 1) return;
        if (el.closest && el.closest(SKIP_ANCESTOR)) return;

        if (el.getAttribute && el.getAttribute('contenteditable') === 'true') {
          var blocks = el.querySelectorAll('p, div, li');
          if (blocks.length > 0) {
            setAttr(el, null);
            for (var b = 0; b < blocks.length; b++) {
              var blk = blocks[b];
              if (!blk.querySelector('p, div, li')) {
                setAttr(blk, dirOf(extractText(blk)));
              }
            }
            return;
          }
        }

        if (el.closest && el.closest('[contenteditable="true"]') && el.getAttribute('contenteditable') !== 'true') {
          if (el.querySelector && el.querySelector('p, div, li')) return;
        }

        var dir = dirOf(extractText(el));
        setAttr(el, dir);
        if (dir === 'rtl' && el.querySelectorAll) {
          var chips = el.querySelectorAll('a, span');
          for (var c = 0; c < chips.length; c++) {
            var ch = chips[c];
            if (ch.tagName === 'SPAN' && !ch.querySelector('svg')) continue;
            var ct = ch.textContent || '';
            if (!RTL_RE.test(ct) && LTR_RE.test(ct)) {
              if (ch.getAttribute('data-agent-rtl-chip') !== 'ltr') {
                ch.setAttribute('data-agent-rtl-chip', 'ltr');
              }
            }
          }
        }
      }

      function labelLeafRTL(el) {
        if (!el || el.nodeType !== 1) return;
        if (el.closest && el.closest(SKIP_ANCESTOR)) return;
        if (el.getAttribute && el.getAttribute('contenteditable') === 'true') return;
        if (el.closest && el.closest(PROSE_SEL)) {
          if (el.hasAttribute('data-agent-rtl')) el.removeAttribute('data-agent-rtl');
          return;
        }
        if (el.querySelector && el.querySelector(BLOCK_CHILD_SEL)) return;

        var txt = extractText(el);
        if (!RTL_RE.test(txt)) {
          if (el.getAttribute('data-agent-rtl') === 'rtl') el.removeAttribute('data-agent-rtl');
          return;
        }
        if (dirOf(txt) === 'rtl') {
          setAttr(el, 'rtl');
        }
      }

      function markRoot(root) {
        if (!root) return;
        if (root.nodeType === 9 || root.nodeType === 11) {
          ensureStyle(root);
        }
        var scope = root.nodeType === 9 ? root.documentElement : root;
        if (!scope || !scope.querySelectorAll) return;

        if (scope.nodeType === 1) {
          if (scope.matches && scope.matches(PROSE_SEL)) {
            labelProse(scope);
          } else if (scope.matches && scope.matches(LEAF_SEL)) {
            labelLeafRTL(scope);
          }
        }

        var prose = scope.querySelectorAll(PROSE_SEL);
        for (var i = 0; i < prose.length; i++) labelProse(prose[i]);

        var leaves = scope.querySelectorAll(LEAF_SEL);
        for (var j = 0; j < leaves.length; j++) labelLeafRTL(leaves[j]);

        var all = scope.querySelectorAll('*');
        for (var k = 0; k < all.length; k++) {
          if (all[k].shadowRoot) {
            markRoot(all[k].shadowRoot);
            observeRoot(all[k].shadowRoot);
          }
        }

        var iframes = scope.querySelectorAll('iframe');
        for (var f = 0; f < iframes.length; f++) {
          try {
            var idoc = iframes[f].contentDocument;
            if (idoc && idoc.documentElement) {
              markRoot(idoc);
              observeRoot(idoc);
            }
          } catch (e) {}
        }
      }

      function handleTextChange(node) {
        if (!node) return;
        var el = node.nodeType === 3 ? node.parentElement : node;
        if (!el || el.nodeType !== 1) return;
        var editable = el.closest && el.closest('[contenteditable="true"]');
        if (editable) {
          var block = el.closest('p, div, li');
          if (block && editable.contains(block) && block !== editable && !block.querySelector('p, div, li')) {
            setAttr(block, dirOf(extractText(block)));
          } else {
            labelProse(editable);
          }
          return;
        }
        var target = el.closest && el.closest(PROSE_SEL);
        if (target) {
          labelProse(target);
        } else if (el.matches && el.matches(LEAF_SEL)) {
          labelLeafRTL(el);
        }
      }

      function observeRoot(root) {
        if (!root || root.__agentRtlObserved) return;
        root.__agentRtlObserved = true;

        var target = root.nodeType === 9 ? root.documentElement : root;
        if (!target) return;

        var obs = new MutationObserver(function (records) {
          for (var i = 0; i < records.length; i++) {
            var rec = records[i];
            if (rec.type === 'characterData') {
              handleTextChange(rec.target);
            } else if (rec.addedNodes && rec.addedNodes.length) {
              for (var j = 0; j < rec.addedNodes.length; j++) {
                var added = rec.addedNodes[j];
                if (added.nodeType === 1) {
                  markRoot(added);
                } else if (added.nodeType === 3) {
                  handleTextChange(added);
                }
              }
            }
          }
        });
        obs.observe(target, { childList: true, subtree: true, characterData: true });

        root.addEventListener('input', function (ev) {
          var t = ev.target;
          if (!t || t.nodeType !== 1) return;
          if (t.tagName === 'TEXTAREA' || t.tagName === 'INPUT') {
            labelProse(t);
            return;
          }
          var doc = t.ownerDocument || document;
          var sel = doc.getSelection && doc.getSelection();
          if (sel && sel.anchorNode) {
            handleTextChange(sel.anchorNode);
          } else {
            labelProse(t);
          }
        }, true);
      }

      markRoot(document);
      observeRoot(document);

      var count = document.querySelectorAll('[data-agent-rtl]').length;
      var iframes = document.querySelectorAll('iframe');
      for (var f = 0; f < iframes.length; f++) {
        try {
          if (iframes[f].contentDocument) {
            count += iframes[f].contentDocument.querySelectorAll('[data-agent-rtl]').length;
          }
        } catch (e) {}
      }
      return count;
    })
    """#

    private static func jsonString(_ value: String) -> String {
        let data = (try? JSONEncoder().encode([value])) ?? Data("[\"\"]".utf8)
        var text = String(decoding: data, as: UTF8.self)
        text.removeFirst()
        text.removeLast()
        return text
    }
}

/// Minimal single-request Chrome DevTools Protocol client over URLSessionWebSocketTask.
final class CDP {
    private let task: URLSessionWebSocketTask
    private var nextID = 1

    init?(_ ws: String) {
        guard let url = URL(string: ws) else { return nil }
        task = URLSession.shared.webSocketTask(with: url)
        task.resume()
    }

    func close() { task.cancel(with: .goingAway, reason: nil) }

    func evaluate(_ expression: String) async throws -> Int {
        let id = nextID
        nextID += 1
        let body: [String: Any] = [
            "id": id,
            "method": "Runtime.evaluate",
            "params": ["expression": expression, "returnByValue": true],
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        try await task.send(.string(String(decoding: payload, as: UTF8.self)))

        return try await withThrowingTaskGroup(of: Int.self) { group in
            group.addTask { [task, id] in
                while true {
                    guard case .string(let text) = try await task.receive() else { continue }
                    guard
                        let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
                            as? [String: Any],
                        (object["id"] as? Int) == id
                    else { continue }
                    if let error = object["error"] as? [String: Any] {
                        throw NSError(
                            domain: "AgentRTL", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: error["message"] as? String ?? "DevTools error"])
                    }
                    let result = object["result"] as? [String: Any]
                    return (result?["result"] as? [String: Any])?["value"] as? Int ?? 0
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                throw NSError(
                    domain: "AgentRTL", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "DevTools timed out"])
            }
            defer { group.cancelAll() }
            return try await group.next() ?? 0
        }
    }
}
