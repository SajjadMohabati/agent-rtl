import AppKit
import CommonCrypto
import Darwin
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

    /// Dedicated single serial queue for all loopback CDP socket I/O.
    /// Keeps thread count flat (1 utility thread max) and never blocks MainActor.
    private static let ioQueue = DispatchQueue(label: "dev.agentrtl.cdp", qos: .utility)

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

    static func runningApplications(_ app: TargetApp) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == app.bundleID && !$0.isTerminated
        }
    }

    static func running(_ app: TargetApp) -> NSRunningApplication? {
        runningApplications(app).first
    }

    static func isRunning(_ app: TargetApp) -> Bool { running(app) != nil }

    @discardableResult
    static func launch(_ app: TargetApp) async -> Bool {
        guard let path = app.path else { return false }
        let url = URL(fileURLWithPath: path)
        for attempt in 0..<2 {
            let config = NSWorkspace.OpenConfiguration()
            config.arguments = ["--remote-debugging-port=\(app.port)"]
            config.createsNewApplicationInstance = !isRunning(app)
            config.activates = true
            let ok = await withCheckedContinuation { continuation in
                NSWorkspace.shared.openApplication(at: url, configuration: config) { runningApp, error in
                    continuation.resume(returning: runningApp != nil && error == nil)
                }
            }
            if ok { return true }
            if attempt == 0 {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        return false
    }

    /// Gracefully quits all running instances of the app so it saves state, waits for Electron locks
    /// to release, then relaunches it with the debug port and waits until a page target responds.
    static func restart(_ app: TargetApp) async -> Bool {
        guard app.isInstalled else { return false }
        let instances = runningApplications(app)
        if !instances.isEmpty {
            for instance in instances {
                instance.terminate()
            }
            for _ in 0..<40 where isRunning(app) {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if isRunning(app) { return false }
            // Allow LaunchServices & Electron SingletonLock cleanup before spawning a fresh instance.
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        guard await launch(app) else { return false }
        for _ in 0..<60 {
            if !(await targets(port: app.port).isEmpty) { return true }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }

    // MARK: - Chrome DevTools Protocol (Zero-Leak POSIX Loopback)

    struct Target: Hashable {
        let ws: String
    }

    static func targets(port: Int) async -> [Target] {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: targetsSync(port: port))
            }
        }
    }

    private static func targetsSync(port: Int) -> [Target] {
        guard let data = LoopbackHTTP.get(port: port, path: "/json/list", timeoutMs: 1500),
            let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }

        let allowedTypes: Set<String> = ["page", "webview", "iframe"]
        return list.compactMap { item in
            guard let type = item["type"] as? String,
                allowedTypes.contains(type),
                let ws = item["webSocketDebuggerUrl"] as? String,
                !ws.isEmpty,
                let pageURL = item["url"] as? String,
                !pageURL.hasPrefix("devtools://"),
                pageURL != "about:blank"
            else { return nil }
            return Target(ws: ws)
        }
    }

    /// Injects the full RTL script + CSS into a target and returns the number of marked blocks.
    static func inject(ws: String, source: String) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    let count = try CDP.evaluate(wsURL: ws, expression: source, timeoutMs: 6000)
                    continuation.resume(returning: count)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Ultra-lightweight health probe for an already-injected target.
    /// Returns >= 0 (block count) if still active with matching hash and stylesheet, -1 if reloaded or missing.
    static func probe(ws: String, hash: String) async throws -> Int {
        let expr =
            "(function(){var a=window.__agentRtl;if(!a||a.h!==\(jsonString(hash))||!document.getElementById('agent-rtl'))return -1;var c=a.count();return c>0?c:(typeof a.scan==='function'?a.scan():0);})()"
        return try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    let count = try CDP.evaluate(wsURL: ws, expression: expr, timeoutMs: 2500)
                    continuation.resume(returning: count)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - CSS & Script Generation

    static func configHash(for app: AppKind, font: String, size: Double, rtl: Bool) -> String {
        "\(app.rawValue):\(font):\(Int(size)):\(rtl ? 1 : 0)"
    }

    static func source(for app: AppKind, font: String, size: Double, rtl: Bool) -> String {
        let cssText = css(for: app, font: font, size: size, rtl: rtl)
        let hash = configHash(for: app, font: font, size: size, rtl: rtl)
        let options =
            "{\"app\":\(jsonString(app.rawValue)),\"rtl\":\(rtl),\"hash\":\(jsonString(hash)),\"css\":\(jsonString(cssText))}"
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

    /// Releases cached base64 font strings for fonts that are no longer selected.
    static func pruneFontCache(keeping activeFonts: Set<String>) {
        fontFaces = fontFaces.filter { activeFonts.contains($0.key) }
    }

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

    // MARK: - Optimized Page Injector Script

    static let injectorScript = #"""
    (function (options) {
      if (window.__agentRtl && typeof window.__agentRtl.update === 'function') {
        return window.__agentRtl.update(options);
      }

      var css = options.css;
      var currentHash = options.hash || '';
      var currentRtl = !!options.rtl;

      var PROSE_SEL = 'p,li,h1,h2,h3,h4,h5,h6,blockquote,td,th,dd,dt,figcaption,summary,textarea,input[type="text"],input[type="search"],[contenteditable="true"]';
      var LEAF_SEL = 'span,a,button,div,label';
      var SKIP_ANCESTOR = 'pre,code,kbd,samp,.monaco-editor,.cm-editor,.xterm,svg,script,style,noscript';
      var BLOCK_CHILD_SEL = 'p,div,ul,ol,li,h1,h2,h3,h4,h5,h6,blockquote,pre,table,section,article,nav,aside,header,footer,main,form';

      var SKIP_TAGS = {
        PRE: 1, CODE: 1, KBD: 1, SAMP: 1, SVG: 1, SCRIPT: 1, STYLE: 1, NOSCRIPT: 1
      };

      var RTL_RE = /[\u0590-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF]/;
      var LTR_RE = /[A-Za-z\u00C0-\u02AF\u0370-\u058F]/;
      var TOKEN_STRIP_RE = /\b(?:https?:\/\/\S+|[A-Za-z0-9_.-]+\/[A-Za-z0-9_./-]+|[A-Za-z0-9_-]+\.[A-Za-z0-9]{1,8}|[a-z]+[A-Z][A-Za-z0-9]*|[A-Z]{2,}[A-Z0-9_=-]*|[A-Za-z0-9]+_[A-Za-z0-9_]+)\b/g;

      var trackedRoots = [];
      var pendingAdded = new Set();
      var pendingText = new Set();
      var flushTimer = 0;

      function trackRoot(root) {
        if (!root) return;
        for (var i = 0; i < trackedRoots.length; i++) {
          if (trackedRoots[i] === root) return;
        }
        trackedRoots.push(root);
      }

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
        if (!RTL_RE.test(text)) {
          return LTR_RE.test(text) ? 'ltr' : null;
        }
        var prose = text.replace(TOKEN_STRIP_RE, ' ');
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

      function isSkippedChild(child) {
        if (SKIP_TAGS[child.tagName]) return true;
        var cls = child.className;
        if (typeof cls === 'string' && cls.length > 0) {
          if (cls.indexOf('monaco-editor') !== -1 || cls.indexOf('cm-editor') !== -1 || cls.indexOf('xterm') !== -1) {
            return true;
          }
        }
        return false;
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
            var nt = child.nodeType;
            if (nt === 3) {
              out += child.textContent;
            } else if (nt === 1) {
              if (isSkippedChild(child)) continue;
              if (isListItem && (child.tagName === 'UL' || child.tagName === 'OL')) continue;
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

      function markRoot(root, scanShadowAll) {
        if (!root) return;
        if (root.nodeType === 9 || root.nodeType === 11) {
          trackRoot(root);
          ensureStyle(root);
        }
        var scope = root.nodeType === 9 ? root.documentElement : root;
        if (!scope || !scope.querySelectorAll) return;

        if (scope.nodeType === 1) {
          if (SKIP_TAGS[scope.tagName]) return;
          if (scope.closest && scope.closest(SKIP_ANCESTOR)) return;
          if (scope.shadowRoot) {
            markRoot(scope.shadowRoot, true);
            observeRoot(scope.shadowRoot);
          }
          if (scope.matches && scope.matches(PROSE_SEL)) {
            labelProse(scope);
          } else if (scope.matches && scope.matches(LEAF_SEL)) {
            labelLeafRTL(scope);
          }
        }

        if (scope.childElementCount > 0 || root.nodeType === 9 || root.nodeType === 11) {
          var prose = scope.querySelectorAll(PROSE_SEL);
          for (var i = 0; i < prose.length; i++) labelProse(prose[i]);

          var leaves = scope.querySelectorAll(LEAF_SEL);
          for (var j = 0; j < leaves.length; j++) labelLeafRTL(leaves[j]);

          if (scanShadowAll) {
            var all = scope.querySelectorAll('*');
            for (var k = 0; k < all.length; k++) {
              if (all[k].shadowRoot) {
                markRoot(all[k].shadowRoot, true);
                observeRoot(all[k].shadowRoot);
              }
            }
          }

          var iframes = scope.querySelectorAll('iframe');
          for (var f = 0; f < iframes.length; f++) {
            try {
              var idoc = iframes[f].contentDocument;
              if (idoc && idoc.documentElement) {
                markRoot(idoc, true);
                observeRoot(idoc);
              }
            } catch (e) {}
          }
        }
      }

      function handleTextChange(node) {
        if (!node) return;
        var el = node.nodeType === 3 ? node.parentElement : node;
        if (!el || el.nodeType !== 1 || !el.isConnected) return;
        if (el.closest && el.closest(SKIP_ANCESTOR)) return;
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

      function flushMutations() {
        flushTimer = 0;
        if (pendingAdded.size > 0) {
          pendingAdded.forEach(function (el) {
            if (el.isConnected) markRoot(el, true);
          });
          pendingAdded.clear();
        }
        if (pendingText.size > 0) {
          pendingText.forEach(function (node) {
            handleTextChange(node);
          });
          pendingText.clear();
        }
      }

      function scheduleFlush() {
        if (flushTimer) return;
        flushTimer = setTimeout(flushMutations, 40);
      }

      function observeRoot(root) {
        if (!root || root.__agentRtlObserved) return;
        root.__agentRtlObserved = true;
        trackRoot(root);

        var target = root.nodeType === 9 ? root.documentElement : root;
        if (!target) return;

        var obs = new MutationObserver(function (records) {
          var queued = false;
          for (var i = 0; i < records.length; i++) {
            var rec = records[i];
            if (rec.type === 'characterData') {
              pendingText.add(rec.target);
              queued = true;
            } else if (rec.addedNodes && rec.addedNodes.length) {
              for (var j = 0; j < rec.addedNodes.length; j++) {
                var added = rec.addedNodes[j];
                if (added.nodeType === 1) {
                  if (!SKIP_TAGS[added.tagName]) {
                    pendingAdded.add(added);
                    queued = true;
                  }
                } else if (added.nodeType === 3) {
                  pendingText.add(added);
                  queued = true;
                }
              }
            }
          }
          if (queued) scheduleFlush();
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

      function countMarked() {
        var total = 0;
        var alive = [];
        for (var i = 0; i < trackedRoots.length; i++) {
          var r = trackedRoots[i];
          try {
            var connected = r.nodeType === 9 ? !!r.documentElement : r.isConnected;
            if (!connected) continue;
            alive.push(r);
            var scope = r.nodeType === 9 ? r.documentElement : r;
            if (scope && scope.querySelectorAll) {
              total += scope.querySelectorAll('[data-agent-rtl]').length;
            }
          } catch (e) {}
        }
        trackedRoots = alive;
        return total;
      }

      function scan() {
        markRoot(document, true);
        return countMarked();
      }

      function update(newOptions) {
        var nextHash = newOptions.hash || '';
        var nextRtl = !!newOptions.rtl;
        css = newOptions.css;
        currentHash = nextHash;
        window.__agentRtl.h = nextHash;

        for (var i = 0; i < trackedRoots.length; i++) {
          try {
            ensureStyle(trackedRoots[i]);
          } catch (e) {}
        }

        currentRtl = nextRtl;
        return scan();
      }

      window.__agentRtl = {
        h: currentHash,
        update: update,
        count: countMarked,
        scan: scan
      };

      markRoot(document, true);
      observeRoot(document);
      return countMarked();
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

// MARK: - Zero-Leak Loopback TCP Socket

private enum SocketError: Error {
    case createFailed
    case connectFailed
    case timeout
    case closed
    case protocolError(String)
}

private final class LoopbackSocket {
    private var fd: Int32

    init(port: Int, timeoutMs: Int32) throws {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { throw SocketError.createFailed }

        var one: Int32 = 1
        Darwin.setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        Darwin.setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

        let flags = Darwin.fcntl(sock, F_GETFL, 0)
        _ = Darwin.fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian) // 127.0.0.1

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if res != 0 {
            if errno != EINPROGRESS {
                Darwin.close(sock)
                throw SocketError.connectFailed
            }
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, timeoutMs)
            if pr <= 0 {
                Darwin.close(sock)
                throw pr == 0 ? SocketError.timeout : SocketError.connectFailed
            }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            Darwin.getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len)
            if soError != 0 {
                Darwin.close(sock)
                throw SocketError.connectFailed
            }
        }

        self.fd = sock
    }

    deinit {
        close()
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private func wait(events: Int16, deadline: UInt64) throws {
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline > now else { throw SocketError.timeout }
        let remainingMs = Int32(min(UInt64(Int32.max), (deadline - now) / 1_000_000 + 1))
        var pfd = pollfd(fd: fd, events: events, revents: 0)
        let pr = Darwin.poll(&pfd, 1, remainingMs)
        if pr == 0 { throw SocketError.timeout }
        if pr < 0 { throw SocketError.closed }
    }

    func sendAll(_ bytes: [UInt8], deadline: UInt64) throws {
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if n > 0 {
                    offset += n
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    try wait(events: Int16(POLLOUT), deadline: deadline)
                } else {
                    throw SocketError.closed
                }
            }
        }
    }

    func sendAll(_ data: Data, deadline: UInt64) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if n > 0 {
                    offset += n
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    try wait(events: Int16(POLLOUT), deadline: deadline)
                } else {
                    throw SocketError.closed
                }
            }
        }
    }

    func recvChunk(maxBytes: Int, deadline: UInt64) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        while true {
            let n = Darwin.recv(fd, &buffer, maxBytes, 0)
            if n > 0 {
                if n < maxBytes { buffer.removeSubrange(n..<maxBytes) }
                return buffer
            } else if n == 0 {
                return []
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                try wait(events: Int16(POLLIN), deadline: deadline)
            } else {
                throw SocketError.closed
            }
        }
    }
}

// MARK: - Minimal Loopback HTTP Client (for /json/list)

private enum LoopbackHTTP {
    static func get(port: Int, path: String, timeoutMs: Int32) -> Data? {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
        guard let sock = try? LoopbackSocket(port: port, timeoutMs: timeoutMs) else { return nil }
        defer { sock.close() }

        let req = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
        guard (try? sock.sendAll(Array(req.utf8), deadline: deadline)) != nil else { return nil }

        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        var raw = Data()

        // 1. Read until HTTP response headers are complete.
        var headerRange: Range<Data.Index>?
        while headerRange == nil {
            guard let chunk = try? sock.recvChunk(maxBytes: 8192, deadline: deadline) else { return nil }
            if chunk.isEmpty { return nil }
            raw.append(contentsOf: chunk)
            if raw.count > 65536 { return nil }
            headerRange = raw.range(of: separator)
        }

        guard let range = headerRange else { return nil }
        let headerText = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
        guard headerText.hasPrefix("HTTP/1.1 200") || headerText.hasPrefix("HTTP/1.0 200") else {
            return nil
        }

        var contentLength: Int?
        var isChunked = false
        for line in headerText.split(separator: "\r\n").dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                contentLength = Int(value)
            } else if lower.hasPrefix("transfer-encoding:") && lower.contains("chunked") {
                isChunked = true
            }
        }

        var body = Data(raw[range.upperBound...])

        // 2. Read body according to Content-Length (Chromium DevTools keeps HTTP/1.1 connections alive!).
        if let expected = contentLength {
            guard expected >= 0 && expected <= 4 * 1024 * 1024 else { return nil }
            while body.count < expected {
                let remaining = expected - body.count
                guard let chunk = try? sock.recvChunk(maxBytes: min(16384, remaining), deadline: deadline) else {
                    return nil
                }
                if chunk.isEmpty { break }
                body.append(contentsOf: chunk)
            }
            return body.count >= expected ? Data(body.prefix(expected)) : nil
        }

        // 3. Chunked transfer encoding or EOF-terminated fallback.
        let chunkEndMarker = Data([0x30, 0x0D, 0x0A, 0x0D, 0x0A]) // 0\r\n\r\n
        while true {
            if isChunked && body.range(of: chunkEndMarker) != nil { break }
            guard let chunk = try? sock.recvChunk(maxBytes: 8192, deadline: deadline) else { return nil }
            if chunk.isEmpty { break }
            body.append(contentsOf: chunk)
            if body.count > 4 * 1024 * 1024 { return nil }
        }

        return isChunked ? decodeChunked(body) : body
    }

    private static func decodeChunked(_ data: Data) -> Data? {
        var out = Data()
        var idx = data.startIndex
        let crlf = Data([0x0D, 0x0A])
        while idx < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: idx..<data.endIndex) else { break }
            let sizeStr = String(decoding: data[idx..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(sizeStr, radix: 16) else { return nil }
            idx = lineEnd.upperBound
            if chunkSize == 0 { break }
            guard idx + chunkSize <= data.endIndex else { return nil }
            out.append(data[idx..<(idx + chunkSize)])
            idx += chunkSize + 2
        }
        return out
    }
}

// MARK: - Minimal RFC 6455 WebSocket CDP Client (Zero URLSession / Zero Leaks)

private enum CDP {
    static func evaluate(wsURL: String, expression: String, timeoutMs: Int32) throws -> Int {
        guard let url = URL(string: wsURL), let port = url.port else {
            throw SocketError.protocolError("Invalid WebSocket URL")
        }
        let host = url.host ?? "127.0.0.1"
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            path += "?\(query)"
        }

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
        let sock = try LoopbackSocket(port: port, timeoutMs: timeoutMs)
        defer { sock.close() }

        var buf = Data()
        try handshake(sock: sock, host: host, port: port, path: path, buf: &buf, deadline: deadline)

        let reqID = 1
        let body: [String: Any] = [
            "id": reqID,
            "method": "Runtime.evaluate",
            "params": ["expression": expression, "returnByValue": true],
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        try sendFrame(sock: sock, opcode: 0x1, payload: payload, deadline: deadline)

        defer {
            _ = try? sendFrame(sock: sock, opcode: 0x8, payload: Data(), deadline: deadline)
        }

        while true {
            guard let text = try recvMessage(sock: sock, buf: &buf, deadline: deadline) else {
                throw SocketError.closed
            }
            if text.isEmpty { continue }
            guard
                let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                (obj["id"] as? Int) == reqID
            else { continue }

            if let error = obj["error"] as? [String: Any] {
                throw SocketError.protocolError(error["message"] as? String ?? "DevTools error")
            }
            let result = obj["result"] as? [String: Any]
            if let exc = result?["exceptionDetails"] as? [String: Any] {
                throw SocketError.protocolError(exc["text"] as? String ?? "JavaScript exception")
            }
            return (result?["result"] as? [String: Any])?["value"] as? Int ?? 0
        }
    }

    private static func handshake(
        sock: LoopbackSocket,
        host: String,
        port: Int,
        path: String,
        buf: inout Data,
        deadline: UInt64
    ) throws {
        var keyBytes = [UInt8](repeating: 0, count: 16)
        arc4random_buf(&keyBytes, keyBytes.count)
        let key = Data(keyBytes).base64EncodedString()

        let req =
            "GET \(path) HTTP/1.1\r\n"
            + "Host: \(host):\(port)\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(key)\r\n"
            + "Sec-WebSocket-Version: 13\r\n\r\n"

        try sock.sendAll(Array(req.utf8), deadline: deadline)

        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        while buf.range(of: separator) == nil {
            let chunk = try sock.recvChunk(maxBytes: 4096, deadline: deadline)
            if chunk.isEmpty { throw SocketError.closed }
            buf.append(contentsOf: chunk)
            if buf.count > 65536 { throw SocketError.protocolError("Oversized handshake") }
        }

        guard let range = buf.range(of: separator) else { throw SocketError.closed }
        let headerText = String(decoding: buf[..<range.lowerBound], as: UTF8.self)
        buf.removeSubrange(buf.startIndex..<range.upperBound)

        let firstLine = headerText.split(separator: "\r\n", maxSplits: 1).first ?? ""
        guard firstLine.contains(" 101 ") else {
            throw SocketError.protocolError("WebSocket handshake failed")
        }

        let acceptInput = Array((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        CC_SHA1(acceptInput, CC_LONG(acceptInput.count), &digest)
        let expectedAccept = Data(digest).base64EncodedString()
        guard headerText.contains(expectedAccept) else {
            throw SocketError.protocolError("Invalid Sec-WebSocket-Accept")
        }
    }

    private static func recvExact(
        sock: LoopbackSocket,
        count: Int,
        buf: inout Data,
        deadline: UInt64
    ) throws -> Data {
        while buf.count < count {
            let chunk = try sock.recvChunk(maxBytes: max(4096, count - buf.count), deadline: deadline)
            if chunk.isEmpty { throw SocketError.closed }
            buf.append(contentsOf: chunk)
        }
        let out = Data(buf.prefix(count))
        buf.removeFirst(count)
        return out
    }

    private static func sendFrame(
        sock: LoopbackSocket,
        opcode: UInt8,
        payload: Data,
        deadline: UInt64
    ) throws {
        var mask = [UInt8](repeating: 0, count: 4)
        arc4random_buf(&mask, 4)

        let length = payload.count
        var frame = Data()
        frame.reserveCapacity(14 + length)
        frame.append(0x80 | opcode)

        if length < 126 {
            frame.append(0x80 | UInt8(length))
        } else if length < 65536 {
            frame.append(0x80 | 126)
            var len16 = UInt16(length).bigEndian
            withUnsafeBytes(of: &len16) { frame.append(contentsOf: $0) }
        } else {
            frame.append(0x80 | 127)
            var len64 = UInt64(length).bigEndian
            withUnsafeBytes(of: &len64) { frame.append(contentsOf: $0) }
        }
        frame.append(contentsOf: mask)

        let m0 = mask[0], m1 = mask[1], m2 = mask[2], m3 = mask[3]
        var masked = [UInt8](payload)
        let count = masked.count
        var i = 0
        while i + 3 < count {
            masked[i] ^= m0
            masked[i + 1] ^= m1
            masked[i + 2] ^= m2
            masked[i + 3] ^= m3
            i += 4
        }
        while i < count {
            masked[i] ^= mask[i & 3]
            i += 1
        }
        frame.append(contentsOf: masked)

        try sock.sendAll(frame, deadline: deadline)
    }

    private static func recvMessage(
        sock: LoopbackSocket,
        buf: inout Data,
        deadline: UInt64
    ) throws -> String? {
        var fragments = Data()
        var messageOpcode: UInt8 = 0

        while true {
            let hdr = try recvExact(sock: sock, count: 2, buf: &buf, deadline: deadline)
            let b1 = hdr[0]
            let b2 = hdr[1]
            let fin = (b1 & 0x80) != 0
            let opcode = b1 & 0x0F
            let masked = (b2 & 0x80) != 0
            var length = UInt64(b2 & 0x7F)

            if length == 126 {
                let ext = try recvExact(sock: sock, count: 2, buf: &buf, deadline: deadline)
                length = UInt64(ext[0]) << 8 | UInt64(ext[1])
            } else if length == 127 {
                let ext = try recvExact(sock: sock, count: 8, buf: &buf, deadline: deadline)
                var v: UInt64 = 0
                for b in ext { v = (v << 8) | UInt64(b) }
                length = v
            }

            let maskKey = masked ? try recvExact(sock: sock, count: 4, buf: &buf, deadline: deadline) : Data()
            var payload = length > 0
                ? try recvExact(sock: sock, count: Int(length), buf: &buf, deadline: deadline)
                : Data()

            if masked && !payload.isEmpty {
                var bytes = [UInt8](payload)
                for i in 0..<bytes.count {
                    bytes[i] ^= maskKey[i & 3]
                }
                payload = Data(bytes)
            }

            if opcode == 0x8 { return nil }
            if opcode == 0x9 {
                try sendFrame(sock: sock, opcode: 0xA, payload: payload, deadline: deadline)
                continue
            }
            if opcode == 0xA { continue }

            if opcode != 0x0 { messageOpcode = opcode }
            fragments.append(payload)

            if fin {
                if messageOpcode == 0x1 {
                    return String(decoding: fragments, as: UTF8.self)
                }
                return ""
            }
        }
    }
}
