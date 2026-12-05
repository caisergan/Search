import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers
import WebKit

// Claude, in Search: what an assistant needs to use the browser the way a
// person does — read a page, point at what is on it, click, type, press keys,
// look — spoken over the bench's socket (see Bench.swift) by the MCP server
// in mcp/search_mcp.py. The verbs all start with "a.".
//
// Built for an assistant that pays for every round trip: a page is read once
// into a short list of what can be used on it, each thing with a ref that
// stays the same for the same element across reads; an action names a ref,
// not a selector that has to be guessed; a click or a key is a real event
// handed to the page's view, which a page can't tell from a hand's, where
// element.click() is ignored by half the sign-in forms around; a screenshot
// is a JPEG the size of the page's own CSS pixels, so a point on it is a
// point on the page; a click that loads a page answers once it has; and
// `a.batch` runs several steps in one request.
//
// And for building web pages with it: Claude's own tabs, and any page served
// from this Mac (localhost, *.local, *.test), keep their console, their
// errors and their requests from the first line of the page; a tab of
// Claude's can be any size, a phone's included; and nothing a page does can
// stop it — an alert, a confirm, a login prompt or a file chooser in a tab of
// Claude's is answered here instead of on a window nobody sees, where it
// would hold the page for good, and a pop-up it opens is Claude's too.
//
// The refs and the reading live in Search's own world (Web.world): the page
// sees none of it. Only what has to happen in the page's world does — its
// own JavaScript, and the console and requests, listened to there.
//
// How far it reaches is one setting, Settings › General › "Let Claude use
// Search" (see ClaudeAccess): off, and the socket is closed; "Its own tabs",
// the ones Claude opened (with the flask), in a store of their own signed in
// to nothing of yours and with no extension in them; "Signed in as you", the
// same tabs sharing your sign-ins; "Your tabs too", yours as well — the one
// in front by default — and the clipboard, but never a private tab, nor an
// extension's page (a password manager's vault is one), nor a file. Claude
// opens and goes to web pages only. What it is told on a page is a page's to
// say: nothing here lets a page reach Search's own world, where its handlers
// are.

@MainActor
extension Bench {
    /// How long a verb may take before the bench answers for it.
    static func agentPatience(_ verb: String, _ request: [String: Any]) -> Double? {
        switch verb {
        case "a.wait", "a.navigate", "a.open": return max(0, Agent.double(request["seconds"]) ?? 20) + 5
        case "a.sleep":
            let s = Agent.int(request["ms"]).map { Double($0) / 1000 } ?? Agent.double(request["seconds"]) ?? 1
            return min(30, max(0, s)) + 5
        case "a.gif": return 120
        case "a.batch": return 180
        default: return verb.hasPrefix("a.") ? 30 : nil
        }
    }

    /// Whether Claude may see and use a tab at all: one of its own, or at
    /// "Your tabs too" one of yours that isn't private — and only while it
    /// shows a web page.
    func visible(_ tab: Tab, in browser: Browser) -> Bool {
        guard tab.bench || (browser.prefs.claude >= .yours && !tab.shy) else { return false }
        return tab.address.map(Bench.web) ?? true
    }

    /// Only web pages: never an extension's page or a file.
    static func web(_ url: URL) -> Bool {
        ["http", "https", "about", "data", "blob"].contains(url.scheme?.lowercased() ?? "")
    }

    /// The tab a request is for. Named by the first characters of its id;
    /// unnamed, the one in front.
    private func agentTab(_ request: [String: Any], in browser: Browser) -> Tab? {
        guard let ref = (request["id"] as? String)?.lowercased(), !ref.isEmpty else {
            return browser.active.flatMap { visible($0, in: browser) ? $0 : nil }
        }
        return browser.tabs.first { $0.id.uuidString.lowercased().hasPrefix(ref) && visible($0, in: browser) }
    }

    /// Ready to be read or used: housed in a window before waking so layout
    /// never starts at 0×0, and engaged as a foreground page.
    @discardableResult
    private func ready(_ tab: Tab) -> Bool {
        let wasAsleep = tab.asleep
        if tab.web.window == nil || Backstage.holds(tab.web) { house(tab, any: true) }
        let woke = tab.wake()
        engage(tab)
        return wasAsleep || woke
    }

    /// Ensures a sleeping tab finishes loading before inspecting or acting on it.
    private func prepareReady(_ tab: Tab, ticket: Ticket, _ then: @escaping @MainActor () -> Void) {
        let woke = ready(tab)
        guard woke, tab.loading || tab.hollow else { then(); return }
        wait(for: tab, until: Date().addingTimeInterval(10)) { _ in
            guard !ticket.cancelled else { return }
            then()
        }
    }

    /// A page an agent works in, behaving as the one in front of you does.
    /// Deduplicated per tab window; resets its 60 s rest timer on each use.
    private func engage(_ tab: Tab) {
        let web = tab.web
        let windowID = web.window.map(ObjectIdentifier.init)
        if windowID == nil || Agent.engaged[tab.id] != windowID {
            Agent.visible(web, true)
            if let room = web.window as? Room, rooms[tab.id] === room {
                if room.firstResponder !== web { room.makeFirstResponder(web) }
                if !room.claimsKey {
                    room.claimsKey = true
                    // WebKit asks the window again on its word that it became key.
                    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: room)
                }
            }
            Agent.engaged[tab.id] = windowID
        }
        Agent.resting[tab.id]?.cancel()
        let rest = DispatchWorkItem { [weak self, weak tab] in
            guard let tab else { return }
            self?.disengage(tab)
        }
        Agent.resting[tab.id] = rest
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: rest)
    }

    private func disengage(_ tab: Tab) {
        Agent.resting[tab.id] = nil
        Agent.engaged[tab.id] = nil
        guard let web = tab.built else { return }
        if let room = rooms[tab.id], room.claimsKey {
            room.claimsKey = false
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: room)
        }
        // A page back on the stage is judged by what covers the window again.
        Agent.visible(web, false)
    }

    /// In the page's world or Search's, with what comes back as a dictionary.
    private func run(_ body: String, _ arguments: [String: Any], on tab: Tab, in world: WKContentWorld, _ then: @escaping (Result<[String: Any], Agent.Failure>) -> Void) {
        tab.web.callAsyncJavaScript(body, arguments: arguments, in: nil, in: world) { result in
            MainActor.assumeIsolated {
                switch result {
                case .success(let value): then(.success((value as? [String: Any]) ?? ["value": Bench.plain(value)]))
                case .failure(let error): then(.failure(Agent.Failure(said: Agent.said(error))))
                }
            }
        }
    }

    /// Search's side of the page (Agent.page) asked one thing.
    private func page(_ verb: String, _ request: [String: Any], on tab: Tab, _ then: @escaping (Result<[String: Any], Agent.Failure>) -> Void) {
        var arguments: [String: Any] = ["verb": verb]
        for key in ["filter", "ref", "query", "value", "dx", "dy", "x", "y", "max", "selector", "files",
                    "toRef", "toX", "toY", "match", "role", "nth", "exact", "norm",
                    "viewportOnly", "coords", "compact", "includeRects", "mode"] {
            if let value = request[key] { arguments[key] = value }
        }
        // A ref from a frame of another site — f2.r7 — is that frame's r7:
        // the verb runs in the frame, and a place it answers with is turned
        // into the page's own coordinates, where the pointer goes.
        guard let ref = arguments["ref"] as? String, let far = Agent.far(ref) else {
            run(Agent.page, ["args": arguments], on: tab, in: Web.world, then)
            return
        }
        arguments["ref"] = far.ref
        if let to = arguments["toRef"] as? String, let farTo = Agent.far(to), farTo.alias == far.alias { arguments["toRef"] = farTo.ref }
        Agent.frame(far.alias, of: tab) { info in
            guard let info else { then(.failure(Agent.Failure(said: "frame \(far.alias) is gone — read the page again"))); return }
            tab.web.callAsyncJavaScript(Agent.page, arguments: ["args": arguments], in: info, in: Web.world) { result in
                MainActor.assumeIsolated {
                    switch result {
                    case .failure(let error): then(.failure(Agent.Failure(said: Agent.said(error))))
                    case .success(let value):
                        var out = (value as? [String: Any]) ?? ["value": Bench.plain(value)]
                        guard let x = out["x"] as? Double, let y = out["y"] as? Double else { then(.success(out)); return }
                        let size = CGSize(width: out["width"] as? Double ?? 0, height: out["height"] as? Double ?? 0)
                        Agent.onPage(CGRect(origin: CGPoint(x: x, y: y), size: size), from: info, in: tab.web) { place in
                            out["x"] = Double(place.minX)
                            out["y"] = Double(place.minY)
                            if size.width > 0 || size.height > 0 { out["width"] = Double(place.width); out["height"] = Double(place.height) }
                            then(.success(out))
                        }
                    }
                }
            }
        }
    }

    /// Like `page`, retrying element lookups every 80 ms up to `waitMs` (0...10_000).
    private func pageWithWait(_ verb: String, _ request: [String: Any], on tab: Tab, ticket: Ticket, _ then: @escaping (Result<[String: Any], Agent.Failure>) -> Void) {
        let waitMs = max(0, min(10_000, Agent.int(request["waitMs"]) ?? 0))
        guard waitMs > 0, Agent.hasLocator(request) else {
            page(verb, request, on: tab, then)
            return
        }
        let deadline = Date().addingTimeInterval(Double(waitMs) / 1000.0)
        @MainActor func attempt() {
            guard !ticket.cancelled else { return }
            page(verb, request, on: tab) { result in
                guard !ticket.cancelled else { return }
                switch result {
                case .success:
                    then(result)
                case .failure(let error):
                    let msg = error.said
                    let miss = msg.contains("nothing matches") || msg.contains("is gone") || msg.contains("match(es)") || msg.contains("has no size")
                    guard miss, !msg.contains("SyntaxError"), Date() < deadline else {
                        then(result)
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { attempt() }
                }
            }
        }
        attempt()
    }

    /// read and find, over the page and every frame from another site in
    /// it: each frame's lines follow the page's, their refs named after the
    /// frame (f2.r7) and their places in the page's coordinates.
    private func everywhere(_ verb: String, _ request: [String: Any], on tab: Tab, _ then: @escaping (Result<[String: Any], Agent.Failure>) -> Void) {
        page(verb, request, on: tab) { main in
            guard case .success(var out) = main else { then(main); return }
            let hasFrames = (out.removeValue(forKey: "hasFrames") as? Bool) ?? true
            guard hasFrames, request["ref"] == nil, request["selector"] == nil else { then(.success(out)); return }
            Agent.farFrames(of: tab) { frames in
                guard !frames.isEmpty else { then(.success(out)); return }
                var arguments: [String: Any] = ["verb": verb]
                for key in ["filter", "query", "max", "viewportOnly", "coords", "compact", "includeRects"] where request[key] != nil { arguments[key] = request[key] }
                let wantRects = request["includeRects"] as? Bool == true, viewportOnly = request["viewportOnly"] as? Bool == true
                var parts = Array(repeating: [String](), count: frames.count), extraRects = Array(repeating: [[Any]](), count: frames.count), left = frames.count
                @MainActor func finishFrame() {
                    left -= 1
                    guard left == 0 else { return }
                    if verb == "a.find" {
                        out["found"] = Array(((out["found"] as? [String] ?? []) + parts.flatMap { $0 }).prefix(request["max"] as? Int ?? 20))
                    } else {
                        var text = out["page"] as? String ?? ""
                        for (n, frame) in frames.enumerated() where !parts[n].isEmpty {
                            text += "\n— in frame \(frame.alias) (\(frame.info.request.url?.absoluteString.prefix(80) ?? "")):\n" + parts[n].joined(separator: "\n")
                        }
                        out["page"] = text
                        if wantRects { out["rects"] = (out["rects"] as? [[Any]] ?? []) + extraRects.flatMap { $0 } }
                    }
                    then(.success(out))
                }
                for (index, frame) in frames.enumerated() {
                    tab.web.callAsyncJavaScript(Agent.page, arguments: ["args": arguments], in: frame.info, in: Web.world) { result in
                        MainActor.assumeIsolated {
                            let got = (try? result.get()) as? [String: Any]
                            let lines = verb == "a.find" ? (got?["found"] as? [String] ?? []) : (got?["page"] as? String ?? "").split(separator: "\n").dropFirst(2).map(String.init)
                            let rawRects = wantRects ? (got?["rects"] as? [[Any]] ?? []) : []
                            guard !lines.isEmpty || !rawRects.isEmpty else { finishFrame(); return }
                            Agent.onPage(.zero, from: frame.info, in: tab.web) { origin in
                                let scale = max(0.01, tab.web.pageZoom * tab.web.magnification)
                                let viewport = CGSize(width: tab.web.bounds.width / scale, height: tab.web.bounds.height / scale)
                                let moved = lines.map { Agent.moved($0, to: frame.alias, by: origin.origin, within: viewport) }
                                parts[index] = viewportOnly ? moved.filter { !$0.hasSuffix(" (offscreen)") } : moved
                                extraRects[index] = rawRects.compactMap { item in
                                    guard item.count >= 5, let r = item[0] as? String, let x = Agent.double(item[1]), let y = Agent.double(item[2]), let w = Agent.double(item[3]), let h = Agent.double(item[4]) else { return nil }
                                    let px = x + Double(origin.origin.x), py = y + Double(origin.origin.y)
                                    return px + w > 0 && py + h > 0 && px < Double(viewport.width) && py < Double(viewport.height) ? ["\(frame.alias).\(r)", px, py, w, h] : nil
                                }
                                finishFrame()
                            }
                        }
                    }
                }
            }
        }
    }

    func agent(_ verb: String, _ request: [String: Any], browser: Browser, ticket: Ticket, _ answer: @escaping ([String: Any]) -> Void) {
        let yours = browser.prefs.claude >= .yours
        let noTab: [String: Any] = ["error": yours
            ? "no tab “\(request["id"] as? String ?? "")” AI agents can use — see a.tabs (private tabs and extensions' pages are never accessible)"
            : "no tab — AI agents can use only the tabs they opened; set access in Settings › General to “Your tabs too” to use yours"]
        let reply: (Result<[String: Any], Agent.Failure>) -> Void = { result in
            switch result {
            case .success(let out): answer(out)
            case .failure(let error): answer(["error": error.said])
            }
        }

        switch verb {
        case "a.tabs":
            // Only what Claude may use: below “Your tabs too”, your tabs'
            // addresses and titles are not its to see either.
            let seen = browser.tabs.filter { visible($0, in: browser) }
            answer(["tabs": seen.map(describe), "yours": yours, "level": browser.prefs.claude.title,
                    "others": browser.tabs.count - seen.count, "keysStopped": Agent.stopped])

        case "a.open":
            guard let url = (request["url"] as? String).flatMap(Address.url(from:)), Bench.web(url) else {
                answer(["error": "a.open needs a web address"])
                return
            }
            // As a phone from the first request: a site picks its markup by
            // the user agent it is sent. Private, in a store of its own that
            // starts empty and goes with the tab (see benchOpen).
            let tab = browser.benchOpen(url, userAgent: request["mobile"] as? Bool == true ? Agent.phone : nil,
                                        privately: request["private"] as? Bool == true)
            if let size = Agent.size(request) { Agent.sizes[tab.id] = size }
            if request["show"] as? Bool == true, yours { browser.select(tab) } else { house(tab) }
            if request["wait"] as? Bool == false { answer(describe(tab)); return }
            var finishedOpen = false
            ticket.onCancel { [weak self, weak browser, weak tab] in
                guard !finishedOpen, let self, let browser, let tab, tab.bench else { return }
                finishedOpen = true
                browser.close(tab)
                self.forget(tab)
            }
            wait(for: tab, until: Date().addingTimeInterval(max(0, Agent.double(request["seconds"]) ?? 20))) { [weak self] out in
                guard !finishedOpen, !ticket.cancelled else {
                    if !finishedOpen, tab.bench { finishedOpen = true; browser.close(tab); self?.forget(tab) }
                    return
                }
                finishedOpen = true
                answer(self?.decorated(out, tab) ?? out)
            }

        case "a.show":
            guard yours else {
                answer(["error": "showing a tab takes your window — only when access is set to “Your tabs too”"])
                return
            }
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            // In your window: at its size, or at the size Claude gave the
            // tab, in the middle of it (see StageView).
            browser.select(tab)
            answer(describe(tab))

        case "a.close":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard tab.bench else { answer(["error": "AI agents can close only the tabs they opened"]); return }
            browser.close(tab)
            forget(tab)
            answer(["closed": Bench.short(tab)])

        case "a.resize":
            // A tab of Claude's at any size: a phone's, a tablet's, a wide
            // screen's — in its room, or in front of you, where the stage
            // shows it at that size in the middle of the page's place, as a
            // browser's responsive design mode does (see StageView). A tab
            // in front used to be refused, and a sized one brought there took
            // your window's size: a click on Claude's tab, to watch its phone
            // layout, was the end of the phone layout. Yours take the size of
            // your window.
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard tab.bench else {
                answer(["error": "only agent-opened tabs can be resized — yours follow your window; open a new tab at any size, or as a phone with mobile"])
                return
            }
            guard let size = Agent.size(request) else { answer(["error": "a.resize needs width and height, 200 to 4000"]); return }
            Agent.sizes[tab.id] = size
            // A phone's user agent, or the Mac's again. A page reads it as it
            // loads — the server picks its markup by it, scripts decide once
            // — so a change of it loads the page again, as Safari's Develop ›
            // User Agent does: without that, the page was the one served to a
            // Mac, at a phone's width.
            var reload = false
            let asPhone = !(tab.web.customUserAgent ?? "").isEmpty
            if let mobile = request["mobile"] as? Bool, mobile != asPhone {
                tab.web.customUserAgent = mobile ? Agent.phone : nil
                reload = tab.address != nil && !tab.isBlank
            }
            if tab.id == browser.activeID, let stage = tab.web.superview {
                stage.needsLayout = true
                stage.layoutSubtreeIfNeeded()
            } else {
                tab.web.removeFromSuperview()
            }
            ready(tab)
            let front = tab.id == browser.activeID
            // Answered once the page has laid itself out at its new size: the
            // answer used to come before the page had heard of it, and what
            // Claude read or pictured next could still be the old layout.
            let told: () -> Void = {
                tab.web.callAsyncJavaScript(Agent.laidOut, arguments: [:], in: nil, in: Web.world) { result in
                    MainActor.assumeIsolated {
                        let seen = ((try? result.get()) as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
                        var out: [String: Any] = ["ok": true, "width": Int(size.width), "height": Int(size.height),
                                                  "mobile": !(tab.web.customUserAgent ?? "").isEmpty, "front": front, "reloaded": reload]
                        if seen.count == 2 { out["page"] = seen }
                        answer(out)
                    }
                }
            }
            guard reload else { return told() }
            let limit = Date().addingTimeInterval(request["seconds"] as? Double ?? 20)
            let mark = UUID().uuidString
            tab.web.evaluateJavaScript("window.__claudeOld = '\(mark)'", in: nil, in: Web.world) { [weak self] _ in
                MainActor.assumeIsolated {
                    tab.reload()
                    self?.arrived(tab, unmarked: mark, within: 1.5) {
                        self?.wait(for: tab, until: limit) { _ in told() }
                    }
                }
            }

        case "a.navigate":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            let to = request["url"] as? String ?? ""
            var url: URL?
            if !["back", "forward", "reload", "hard", "empty"].contains(to) {
                guard let web = Address.url(from: to), Bench.web(web) else { answer(["error": "a.navigate needs a web address, back, forward, reload, hard or empty"]); return }
                url = web
            }
            let start: @MainActor () -> Void = { [weak self] in
                guard let self, !ticket.cancelled else { return }
                if (to == "back" && !tab.web.canGoBack) || (to == "forward" && !tab.web.canGoForward) {
                    answer(self.decorated(["id": Bench.short(tab), "tab": Bench.short(tab), "url": tab.address?.absoluteString ?? "", "title": tab.title, "noop": true], tab))
                    return
                }
                let trigger = {
                    switch to {
                    case "back": tab.back()
                    case "forward": tab.forward()
                    case "reload": tab.reload()
                    case "hard": tab.hardReload()
                    case "empty": tab.reloadEmptied()
                    default: if let url { tab.go(to: url) }
                    }
                }
                if request["wait"] as? Bool == false {
                    trigger()
                    answer(self.decorated(["id": Bench.short(tab), "tab": Bench.short(tab), "url": url?.absoluteString ?? tab.address?.absoluteString ?? "", "title": tab.title, "loading": tab.loading], tab))
                    return
                }
                let limit = Date().addingTimeInterval(Agent.double(request["seconds"]) ?? 20)
                if let target = url, target.fragment != nil, let current = tab.web.url,
                   Agent.stripFragment(target) == Agent.stripFragment(current) {
                    tab.go(to: target)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        guard let self, !ticket.cancelled else { return }
                        if tab.loading {
                            self.wait(for: tab, until: limit) { out in answer(self.decorated(out, tab)) }
                        } else {
                            var out = self.describe(tab)
                            out["url"] = tab.web.url?.absoluteString ?? target.absoluteString
                            out["tab"] = Bench.short(tab)
                            answer(self.decorated(out, tab))
                        }
                    }
                    return
                }
                let mark = UUID().uuidString
                tab.web.evaluateJavaScript("window.__claudeOld = '\(mark)'", in: nil, in: Web.world) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, !ticket.cancelled else { return }
                        trigger()
                        self.arrived(tab, unmarked: mark, within: to == "empty" ? 5 : to == "hard" ? 3 : 1.5) {
                            self.wait(for: tab, until: limit) { out in answer(self.decorated(out, tab)) }
                        }
                    }
                }
            }
            if (to == "back" || to == "forward") && tab.asleep {
                prepareReady(tab, ticket: ticket, start)
            } else {
                ready(tab)
                start()
            }

        case "a.wait", "a.read", "a.find", "a.text", "a.fill", "a.scroll", "a.focus", "a.upload",
             "a.click", "a.hover", "a.drag", "a.type", "a.key", "a.shot", "a.capture", "a.js", "a.console", "a.network":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                self.agentOnTab(verb, request, tab: tab, yours: yours, ticket: ticket, reply: reply, answer: answer)
            }

        case "a.sleep":
            let ms = Agent.int(request["ms"]).map { max(0, min(30_000, $0)) }
                ?? Agent.double(request["seconds"]).map { max(0, min(30_000, Int(($0 * 1000).rounded()))) } ?? 0
            guard ms > 0 else { answer(["slept": 0]); return }
            let deadline = Date().addingTimeInterval(Double(ms) / 1000.0)
            @MainActor func tick() {
                guard !ticket.cancelled else { return }
                let left = deadline.timeIntervalSinceNow
                if left <= 0 { answer(["slept": ms]); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + min(0.05, left)) { tick() }
            }
            tick()

        case "a.gif":
            // A recording, as Claude in Chrome's gif_creator makes one: the
            // frames the MCP server kept, each with what was done drawn on it,
            // written into the Downloads folder.
            guard let frames = request["frames"] as? [[String: Any]], !frames.isEmpty else { answer(["error": "a.gif needs frames"]); return }
            let options = request["options"] as? [String: Any] ?? [:]
            var name = ((request["name"] as? String).map { ($0 as NSString).lastPathComponent } ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || name.hasPrefix(".") { name = "recording-\(Int(Date().timeIntervalSince1970)).gif" }
            if !name.lowercased().hasSuffix(".gif") { name += ".gif" }
            // Never over a file already there: "recording 2.gif" beside it.
            let folder = browser.prefs.downloads
            var file = folder.appendingPathComponent(name)
            let stem = (name as NSString).deletingPathExtension
            var n = 2
            while FileManager.default.fileExists(atPath: file.path) {
                file = folder.appendingPathComponent("\(stem) \(n).gif")
                n += 1
            }
            do {
                let size = try Agent.gif(frames, options: options, to: file)
                answer(["path": file.path, "frames": frames.count, "bytes": size])
            } catch {
                answer(["error": "the GIF couldn't be written: \(error.localizedDescription)"])
            }

        case "a.dialog":
            // How the next confirm, prompt or login in this tab of Claude's is
            // answered. Until told, a confirm is OK, a prompt takes what it
            // offers, a login is cancelled.
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard tab.bench else { answer(["error": "a dialog in your tab is yours to answer, on your screen"]); return }
            Agent.next[tab.id] = Agent.Answer(accept: request["accept"] as? Bool ?? true, text: request["text"] as? String)
            answer(["ok": true])

        case "a.dialogs":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            answer(["dialogs": Agent.asked.removeValue(forKey: tab.id) ?? []])

        case "a.batch":
            guard let steps = request["steps"] as? [[String: Any]], !steps.isEmpty else { answer(["error": "a.batch needs steps"]); return }
            let stopOnError = (request["stopOnError"] as? Bool) ?? !(request["keepGoing"] as? Bool ?? false)
            let autoClose = request["autoClose"] as? Bool == true
            let observeMode = (request["observe"] as? String)?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            var defaultId = (request["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            var openedInBatch: [String] = [], results: [[String: Any]] = []
            func closeOpened() {
                guard autoClose, !openedInBatch.isEmpty else { return }
                let toClose = openedInBatch
                openedInBatch.removeAll()
                for id in toClose { if let tab = agentTab(["id": id], in: browser), tab.bench { browser.close(tab); forget(tab) } }
            }
            if autoClose { ticket.onCancel { closeOpened() } }
            func finish(stopped: Int?) {
                var replyOut: [String: Any] = ["results": results]
                if let stopped { replyOut["stopped"] = stopped }
                if let defaultId { replyOut["tab"] = defaultId }
                let obsMap: [String: (String, [String: Any])] = [
                    "read": ("a.read", [:]), "page": ("a.read", [:]), "viewport": ("a.read", ["viewportOnly": true]),
                    "text": ("a.text", [:]), "reader": ("a.text", ["mode": "reader"]), "shot": ("a.shot", [:]), "capture": ("a.capture", [:]),
                ]
                guard stopped == nil, !ticket.cancelled, let (obsVerb, extra) = obsMap[observeMode] else {
                    closeOpened(); answer(replyOut); return
                }
                var obsReq = extra
                if let defaultId { obsReq["id"] = defaultId }
                agent(obsVerb, obsReq, browser: browser, ticket: ticket) { obsOut in
                    defer { closeOpened() }
                    replyOut["observation"] = obsOut
                    answer(replyOut)
                }
            }
            func next(_ index: Int) {
                guard !ticket.cancelled else { closeOpened(); return }
                guard index < steps.count else { finish(stopped: nil); return }
                var step = steps[index]
                if step["id"] == nil, let id = defaultId { step["id"] = id }
                let rawVerb = (step["do"] as? String) ?? (step["cmd"] as? String) ?? ""
                let name = rawVerb.hasPrefix("a.") ? rawVerb : (rawVerb.isEmpty ? "" : "a.\(rawVerb)")
                let optional = step["optional"] as? Bool == true
                guard name.hasPrefix("a."), name != "a.batch" else {
                    if optional { results.append(["do": rawVerb, "optional": true, "skipped": true, "skippedError": "not a step: \(rawVerb)"]); next(index + 1) }
                    else { results.append(["error": "not a step: \(rawVerb)"]); if stopOnError { finish(stopped: index) } else { next(index + 1) } }
                    return
                }
                agent(name, step, browser: browser, ticket: ticket) { out in
                    if let err = out["error"] {
                        if optional { results.append(["do": name, "optional": true, "skipped": true, "skippedError": err]); next(index + 1); return }
                        results.append(out)
                        if stopOnError { finish(stopped: index) } else { next(index + 1) }
                        return
                    }
                    results.append(out)
                    if name == "a.open", let openedId = out["id"] as? String, !openedId.isEmpty { defaultId = openedId; openedInBatch.append(openedId) }
                    else if let popups = out["opened"] as? [String], let first = popups.first, !first.isEmpty { defaultId = first; openedInBatch.append(contentsOf: popups) }
                    else if let stepTab = (out["id"] as? String) ?? (out["tab"] as? String), !stepTab.isEmpty { defaultId = stepTab }
                    if name == "a.close", let closedId = out["closed"] as? String {
                        openedInBatch.removeAll { $0.lowercased() == closedId.lowercased() }
                        if defaultId?.lowercased() == closedId.lowercased() { defaultId = nil }
                    }
                    next(index + 1)
                }
            }
            next(0)

        default:
            answer(["error": "unknown command “\(verb)”", "commands": [
                "a.tabs", "a.open", "a.show", "a.close", "a.resize", "a.navigate", "a.wait", "a.sleep", "a.read", "a.find", "a.text", "a.click",
                "a.hover", "a.drag", "a.type", "a.key", "a.fill", "a.upload", "a.scroll", "a.focus", "a.shot", "a.capture", "a.js", "a.gif", "a.console",
                "a.network", "a.dialog", "a.dialogs", "a.batch",
            ]])
        }
    }

    private func agentOnTab(
        _ verb: String, _ request: [String: Any], tab: Tab, yours: Bool, ticket: Ticket,
        reply: @escaping (Result<[String: Any], Agent.Failure>) -> Void,
        answer: @escaping ([String: Any]) -> Void
    ) {
        let settle = request["settle"] as? Bool ?? true
        switch verb {
        case "a.wait":
            let limit = Date().addingTimeInterval(Agent.double(request["seconds"]) ?? 10)
            let selector = (request["selector"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let text = (request["text"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let urlPattern = (request["url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let idle = request["idle"] as? Bool == true, gone = request["gone"] as? Bool == true
            guard selector != nil || text != nil || idle || urlPattern != nil else {
                wait(for: tab, until: limit) { [weak self] out in answer(self?.decorated(out, tab) ?? out) }
                return
            }
            var quiet: Date?
            @MainActor func poll() {
                guard !ticket.cancelled else { return }
                if let urlPattern {
                    let current = tab.web.url?.absoluteString ?? tab.address?.absoluteString ?? ""
                    if gone == Agent.urlMatches(current, pattern: urlPattern) {
                        quiet = nil
                        guard Date() < limit else { answer(["error": gone ? "URL still matched after the wait" : "URL did not match after the wait", "timeout": true]); return }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() }
                        return
                    }
                    if selector == nil && text == nil && !idle { answer(["ok": true, "url": current]); return }
                }
                tab.web.callAsyncJavaScript(idle ? Agent.idle : Agent.present, arguments: ["selector": selector ?? "", "text": text ?? ""], in: nil, in: idle ? .page : Web.world) { result in
                    MainActor.assumeIsolated {
                        guard !ticket.cancelled else { return }
                        switch result {
                        case .success(let value) where idle && (value as? [String: Any])?["idle"] as? Bool == true:
                            if let since = quiet, Date().timeIntervalSince(since) >= 0.5 {
                                var out: [String: Any] = ["ok": true, "idle": true]
                                if let long = (value as? [String: Any])?["long"] as? Int, long > 0 { out["longRequests"] = long }
                                answer(out); return
                            }
                            if quiet == nil { quiet = Date() }
                        case .success(let value) where !idle:
                            if gone != ((value as? Bool) == true) { answer(["ok": true]); return }
                        case .failure(let error) where Agent.said(error).contains("SyntaxError"):
                            answer(["error": Agent.said(error)]); return
                        default: quiet = nil
                        }
                        guard Date() < limit else {
                            answer(["error": idle ? "the page kept loading or fetching for the whole wait" : gone ? "still there after the wait" : "not there after the wait", "timeout": true])
                            return
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() }
                    }
                }
            }
            poll()

        case "a.read", "a.find", "a.text", "a.fill", "a.scroll", "a.focus", "a.upload":
            let done: (Result<[String: Any], Agent.Failure>) -> Void = { result in
                guard !ticket.cancelled else { return }
                if case .success(var out) = result, verb == "a.read" || verb == "a.text" { out["tab"] = Bench.short(tab); answer(out); return }
                reply(result)
            }
            if verb == "a.read" || verb == "a.find" { everywhere(verb, request, on: tab, done) }
            else { pageWithWait(verb, request, on: tab, ticket: ticket, done) }

        case "a.click", "a.hover":
            point(on: tab, request, ticket: ticket) { [weak self] spot, found in
                guard let self, !ticket.cancelled else { return }
                guard let spot else { answer(["error": found["error"] as? String ?? "nowhere to click"]); return }
                if verb == "a.hover" {
                    self.mouse(tab.web, at: spot, kinds: [.mouseMoved], clicks: 1, mods: [])
                    Agent.afterMouse(tab.web) {
                        guard !ticket.cancelled else { return }
                        guard settle else { answer(self.decorated(["ok": true, "at": found["at"] ?? []], tab)); return }
                        self.run(Agent.hoverCheck, ["x": found["x"] ?? 0, "y": found["y"] ?? 0], on: tab, in: .page) { result in
                            var out: [String: Any] = ["ok": true, "at": found["at"] ?? []]
                            if case .success(let seen) = result, seen["hovered"] as? Bool == false {
                                out["note"] = "Search's window isn't in front, so this page of yours can't be given CSS :hover — it heard the pointer's events; a menu that opens with CSS alone may stay shut (an agent-opened tab has no such limit)"
                            }
                            answer(out)
                        }
                    }
                    return
                }
                if let options = found["select"] as? [String] {
                    answer(["error": "that is a select — choose with form_input (ref \(found["selectRef"] ?? "?")) and one of: " + options.joined(separator: " | ")])
                    return
                }
                let button = request["button"] as? String ?? "left", mods = Agent.flags(request["mods"])
                if button == "right" {
                    self.run(Agent.contextMenu, ["x": found["x"] ?? 0, "y": found["y"] ?? 0], on: tab, in: .page) { _ in answer(["ok": true, "at": found["at"] ?? []]) }
                    return
                }
                let count = button == "double" ? 2 : button == "triple" ? 3 : 1
                let press: @MainActor (NSPoint, [String: Any]) -> Void = { at, found in
                    for n in 1...count { self.mouse(tab.web, at: at, kinds: [.leftMouseDown, .leftMouseUp], clicks: n, mods: mods) }
                    var out: [String: Any] = ["ok": true, "at": found["at"] ?? []]
                    if let note = found["note"] as? String { out["note"] = note }
                    self.finishAction(tab, out, settle: settle, flushMouse: true, answer)
                }
                self.mouse(tab.web, at: spot, kinds: [.mouseMoved], clicks: 1, mods: mods)
                guard Agent.hasLocator(request) else { press(spot, found); return }
                var relookup = request; relookup.removeValue(forKey: "waitMs")
                Agent.afterMouse(tab.web) {
                    guard !ticket.cancelled else { return }
                    self.point(on: tab, relookup, ticket: ticket) { again, refound in
                        guard !ticket.cancelled else { return }
                        guard let again else { press(spot, found); return }
                        if hypot(again.x - spot.x, again.y - spot.y) > 1 { self.mouse(tab.web, at: again, kinds: [.mouseMoved], clicks: 1, mods: mods) }
                        press(again, refound)
                    }
                }
            }

        case "a.drag":
            var to: [String: Any] = [:]
            for (src, dst) in [("toRef", "ref"), ("toSelector", "selector"), ("toMatch", "match"), ("toRole", "role"), ("toNorm", "norm")] { if let v = request[src] { to[dst] = v } }
            if let x = request["toX"], let y = request["toY"] { to["x"] = x; to["y"] = y }
            if let waitMs = request["waitMs"] { to["waitMs"] = waitMs }
            guard !to.isEmpty else { answer(["error": "a.drag needs where to: toRef, toNorm, or toX and toY"]); return }
            point(on: tab, request, ticket: ticket) { [weak self] start, from in
                guard let self, !ticket.cancelled else { return }
                guard let start else { answer(["error": from["error"] as? String ?? "nowhere to start"]); return }
                self.point(on: tab, to, ticket: ticket) { end, onto in
                    guard !ticket.cancelled else { return }
                    guard let end else { answer(["error": onto["error"] as? String ?? "nowhere to drop"]); return }
                    if from["draggable"] as? Bool == true {
                        self.page("a.dnd", ["x": from["x"] ?? 0, "y": from["y"] ?? 0, "toX": onto["x"] ?? 0, "toY": onto["y"] ?? 0], on: tab) { result in
                            if case .success(let out) = result { self.finishAction(tab, out, settle: settle, answer) } else { reply(result) }
                        }
                        return
                    }
                    self.mouse(tab.web, at: start, kinds: [.mouseMoved, .leftMouseDown], clicks: 1, mods: [])
                    for n in 1...12 {
                        let t = CGFloat(n) / 12
                        self.mouse(tab.web, at: NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t), kinds: [.leftMouseDragged], clicks: 1, mods: [])
                    }
                    self.mouse(tab.web, at: end, kinds: [.leftMouseUp], clicks: 1, mods: [])
                    self.finishAction(tab, ["ok": true, "from": from["at"] ?? [], "to": onto["at"] ?? []], settle: settle, flushMouse: true, answer)
                }
            }

        case "a.type":
            guard let text = request["text"] as? String else { answer(["error": "a.type needs text"]); return }
            let keys = request["keys"] as? Bool == true
            let go: @MainActor (Any?) -> Void = { [weak self] note in
                guard let self, !ticket.cancelled else { return }
                self.typeText(text, into: tab.web, keys: keys) {
                    var out: [String: Any] = ["ok": true, "typed": text.count]
                    if let note { out["note"] = note }
                    self.finishAction(tab, out, settle: settle, answer)
                }
            }
            guard Agent.hasLocator(request) || request["x"] != nil || request["norm"] != nil else { go(nil); return }
            point(on: tab, request, ticket: ticket) { [weak self] spot, found in
                guard let self, !ticket.cancelled else { return }
                guard let spot else { answer(["error": found["error"] as? String ?? "no field"]); return }
                if found["select"] != nil { answer(["error": "that is a select — choose with form_input"]); return }
                self.mouse(tab.web, at: spot, kinds: [.leftMouseDown, .leftMouseUp], clicks: 1, mods: [])
                let note = found["note"] as? String
                Agent.afterMouse(tab.web) { go(note) }
            }

        case "a.key":
            guard let keys = request["keys"] as? String, !keys.isEmpty else { answer(["error": "a.key needs keys, like “Enter” or “cmd+a Backspace”"]); return }
            let chords = keys.split(separator: " ").map(String.init).filter { !$0.isEmpty }
            let unknown = chords.filter { Agent.chord($0) == nil }
            guard unknown.isEmpty else { answer(["error": "unknown keys: " + unknown.joined(separator: ", ")]); return }
            let clipboard = chords.compactMap(Agent.chord).filter { $0.mods.contains(.command) && Agent.clipboard($0.ignoring) }
            guard clipboard.isEmpty || yours else {
                answer(["error": "⌘C, ⌘X and ⌘V use your clipboard — only when access is set to “Your tabs too”; type the text instead"])
                return
            }
            let times = max(1, min(100, request["repeat"] as? Int ?? 1))
            page("a.active", [:], on: tab) { [weak self] focused in
                guard let self, !ticket.cancelled else { return }
                if case .success(let out) = focused, out["select"] as? Bool == true,
                   chords.contains(where: { ["space", "enter", "return", "arrowup", "arrowdown", "up", "down"].contains($0.lowercased()) }) {
                    answer(["error": "a select has the focus — choose with form_input (ref \(out["ref"] ?? "?"))"])
                    return
                }
                self.pressAll(Array(repeating: chords, count: times).flatMap { $0 }, on: tab.web) { self.finishAction(tab, ["ok": true], settle: settle, answer) }
            }

        case "a.shot":
            let quality = Agent.double(request["quality"]) ?? 0.78, scale = max(0.1, min(1, Agent.double(request["scale"]) ?? 1))
            let maxDim = Agent.int(request["maxDim"]), annotate = request["annotate"] as? Bool == true
            let shoot: @MainActor (CGRect?, Double) -> Void = { rect, density in
                let take: @MainActor ([Agent.Mark]) -> Void = { marks in
                    self.picture(tab.web, of: rect, quality: quality, density: density, maxDim: maxDim, marks: marks, ticket: ticket) { result in
                        switch result {
                        case .success(let s):
                            var out: [String: Any] = ["jpeg": s.base64, "mediaType": "image/jpeg", "width": s.width, "height": s.height, "left": s.left, "top": s.top, "pageWidth": s.pageWidth, "pageHeight": s.pageHeight, "density": s.density]
                            if !marks.isEmpty { out["annotated"] = true }
                            answer(out)
                        case .failure(let error): answer(["error": error.said])
                        }
                    }
                }
                guard annotate else { take([]); return }
                self.everywhere("a.read", ["viewportOnly": true, "coords": false, "includeRects": true], on: tab) { result in
                    guard !ticket.cancelled else { return }
                    take((try? result.get()).map { Agent.parseMarks($0["rects"]) } ?? [])
                }
            }
            if let rn = Agent.doubles(request["regionNorm"]), rn.count == 4 {
                let zoom = max(0.01, Double(tab.web.pageZoom * tab.web.magnification))
                let vw = Double(tab.web.bounds.width) / zoom, vh = Double(tab.web.bounds.height) / zoom
                shoot(CGRect(x: max(0, min(1000, rn[0])) / 1000 * vw, y: max(0, min(1000, rn[1])) / 1000 * vh, width: max(0, min(1000, rn[2])) / 1000 * vw, height: max(0, min(1000, rn[3])) / 1000 * vh), 2 * scale)
                return
            }
            if let x = Agent.double(request["x"]), let y = Agent.double(request["y"]), let w = Agent.double(request["w"]), let h = Agent.double(request["h"]) {
                shoot(CGRect(x: x, y: y, width: w, height: h), 2 * scale); return
            }
            guard Agent.hasLocator(request) else { shoot(nil, scale); return }
            pageWithWait("a.rect", request, on: tab, ticket: ticket) { result in
                guard !ticket.cancelled else { return }
                switch result {
                case .success(let out):
                    guard let x = Agent.double(out["x"]), let y = Agent.double(out["y"]), let w = Agent.double(out["width"]), let h = Agent.double(out["height"]) else { answer(["error": "no picture of that"]); return }
                    shoot(CGRect(x: x, y: y, width: w, height: h), scale)
                case .failure(let error): answer(["error": error.said])
                }
            }

        case "a.capture":
            let annotate = request["annotate"] as? Bool ?? true, quality = Agent.double(request["quality"]) ?? 0.78
            let scale = max(0.1, min(1, Agent.double(request["scale"]) ?? 1)), maxDim = Agent.int(request["maxDim"]) ?? 1280
            var readReq: [String: Any] = ["viewportOnly": request["viewportOnly"] as? Bool ?? true, "coords": request["coords"] as? Bool ?? false, "includeRects": annotate]
            for key in ["filter", "selector", "ref", "max", "compact"] where request[key] != nil { readReq[key] = request[key] }
            everywhere("a.read", readReq, on: tab) { [weak self] result in
                guard let self, !ticket.cancelled else { return }
                guard case .success(let readOut) = result else { reply(result); return }
                let marks = annotate ? Agent.parseMarks(readOut["rects"]) : []
                self.picture(tab.web, of: nil, quality: quality, density: scale, maxDim: maxDim, marks: marks, ticket: ticket) { shotResult in
                    guard !ticket.cancelled else { return }
                    switch shotResult {
                    case .failure(let error): answer(["error": error.said])
                    case .success(let s):
                        var out: [String: Any] = [
                            "image": s.base64, "mediaType": "image/jpeg", "scale": s.density, "page": readOut["page"] ?? "",
                            "title": (readOut["title"] as? String) ?? tab.title, "url": (readOut["url"] as? String) ?? tab.address?.absoluteString ?? "",
                            "tab": Bench.short(tab), "width": s.width, "height": s.height, "pageWidth": s.pageWidth, "pageHeight": s.pageHeight,
                        ]
                        if !marks.isEmpty { out["annotated"] = true }
                        answer(self.decorated(out, tab))
                    }
                }
            }

        case "a.js":
            guard let code = request["code"] as? String else { answer(["error": "a.js needs code"]); return }
            let caught = "} catch (e) { return { \(Agent.threw): String(e && e.stack ? e.name + ': ' + e.message : e) }; }"
            var ways = ["try { return await (\n" + code + "\n);\n" + caught]
            for (head, last) in Agent.lastStatements(of: code) { ways.append("try {\n" + head + "\nreturn await (\n" + last + "\n);\n" + caught) }
            ways.append(code)
            @MainActor func attempt(_ index: Int) {
                tab.web.callAsyncJavaScript(ways[index], arguments: [:], in: nil, in: .page) { [weak self] result in
                    MainActor.assumeIsolated {
                        guard !ticket.cancelled else { return }
                        switch result {
                        case .success(let value):
                            if let thrown = (value as? [String: Any])?[Agent.threw] { answer(["error": thrown]); return }
                            answer(self?.decorated(["value": Bench.plain(value)], tab) ?? [:])
                        case .failure(let error):
                            guard index + 1 < ways.count else { answer(["error": Agent.said(error)]); return }
                            if (error as? WKError)?.code == .javaScriptResultTypeIsUnsupported {
                                answer(["error": "the code ran, but its value can't be returned (a DOM node, a function, a window…) — return something plain, e.g. el.outerHTML or el.textContent"])
                                return
                            }
                            attempt(index + 1)
                        }
                    }
                }
            }
            attempt(0)

        case "a.console":
            run(Agent.console, ["clear": request["clear"] as? Bool ?? false], on: tab, in: .page, reply)

        case "a.network":
            run(Agent.network, ["clear": request["clear"] as? Bool ?? false], on: tab, in: .page, reply)

        default: break
        }
    }

    /// What happened in the tab meanwhile, told with the answer: a dialog a
    /// page put up, a tab it opened.
    private func decorated(_ out: [String: Any], _ tab: Tab) -> [String: Any] {
        var out = out
        if let asked = Agent.asked.removeValue(forKey: tab.id), !asked.isEmpty { out["dialogs"] = asked }
        let opened = Agent.popups.filter { $0.from == tab.id }
        if !opened.isEmpty {
            Agent.popups.removeAll { $0.from == tab.id }
            out["opened"] = opened.map { String($0.to.uuidString.prefix(8)).lowercased() }
        }
        return out
    }

    private func finishAction(_ tab: Tab, _ out: [String: Any], settle: Bool, flushMouse: Bool = false, _ answer: @escaping ([String: Any]) -> Void) {
        if settle {
            settled(tab, out, answer)
        } else if flushMouse {
            Agent.afterMouse(tab.web) { [weak self] in
                answer(self?.decorated(out, tab) ?? out)
            }
        } else {
            answer(decorated(out, tab))
        }
    }

    /// After a click or a key: a beat for what it set off, and if that was a
    /// page loading, until it has — so the next read is of the new page.
    private func settled(_ tab: Tab, _ out: [String: Any], _ answer: @escaping ([String: Any]) -> Void) {
        let before = tab.address
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            var out = out
            guard tab.loading else {
                if tab.address != before { out["url"] = tab.address?.absoluteString ?? "" }
                answer(decorated(out, tab))
                return
            }
            wait(for: tab, until: Date().addingTimeInterval(15)) { page in
                out["navigated"] = ["url": page["url"] ?? "", "title": page["title"] ?? "", "timeout": page["timeout"] ?? false]
                answer(self.decorated(out, tab))
            }
        }
    }

    /// Once a new page has begun in the tab — it is loading, or it is a
    /// document without the mark a.navigate left — or the time is up, for a
    /// move within the page, which starts nothing.
    private func arrived(_ tab: Tab, unmarked mark: String, within seconds: Double, _ then: @escaping () -> Void) {
        let started = Date()
        func look() {
            guard !tab.loading, Date().timeIntervalSince(started) < seconds else { then(); return }
            tab.web.evaluateJavaScript("window.__claudeOld !== '\(mark)'", in: nil, in: Web.world) { result in
                MainActor.assumeIsolated {
                    if case .success(let fresh) = result, fresh as? Bool == true { then(); return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { look() }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { look() }
    }

    func forget(_ tab: Tab) {
        Agent.resting.removeValue(forKey: tab.id)?.cancel()
        Agent.engaged[tab.id] = nil
        Agent.aliases[tab.id] = nil
        Agent.sizes[tab.id] = nil
        Agent.next[tab.id] = nil
        Agent.asked[tab.id] = nil
        rooms.removeValue(forKey: tab.id)?.close()
    }

    // MARK: - pointing

    /// Where to act, in the view's own points: a ref, selector or semantic
    /// match's middle (scrolled into view first), or x/y or 0..1000 norm coords.
    private func point(on tab: Tab, _ request: [String: Any], ticket: Ticket, _ then: @escaping (NSPoint?, [String: Any]) -> Void) {
        let web = tab.web
        let scale = web.pageZoom * web.magnification
        let at = !Agent.hasLocator(request)
        guard !at || (request["x"] != nil && request["y"] != nil) || request["norm"] != nil else {
            then(nil, ["error": "needs a ref, selector, match/role, norm, or x and y"])
            return
        }
        pageWithWait(at ? "a.at" : "a.point", request, on: tab, ticket: ticket) { result in
            switch result {
            case .success(var out):
                guard let x = out["x"] as? Double, let y = out["y"] as? Double else { then(nil, ["error": "no place"]); return }
                out["at"] = [Int(x.rounded()), Int(y.rounded())]
                let local = NSPoint(x: x * scale, y: y * scale)
                then(web.isFlipped ? local : NSPoint(x: local.x, y: web.bounds.height - local.y), out)
            case .failure(let error): then(nil, ["error": error.said])
            }
        }
    }

    private func mouse(_ web: WKWebView, at spot: NSPoint, kinds: [NSEvent.EventType], clicks: Int, mods: NSEvent.ModifierFlags) {
        guard let window = web.window else { return }
        let location = web.convert(spot, to: nil)
        for type in kinds {
            guard let event = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseUp || type == .mouseMoved ? 0 : 1
            ) else { continue }
            switch type {
            case .leftMouseDown:
                window.makeFirstResponder(web)
                web.mouseDown(with: event)
            case .leftMouseUp: web.mouseUp(with: event)
            case .leftMouseDragged: web.mouseDragged(with: event)
            // A move goes where the pointer's own do: WebKit's tracking
            // observer. Handed to the view, it is passed on and lost, and
            // the page never hears the pointer arrive.
            default: (Agent.tracker(of: web) ?? web).perform(#selector(NSResponder.mouseMoved(with:)), with: event)
            }
        }
    }

    // MARK: - keys

    /// Text into the focused field, as Chrome's Input.insertText puts it:
    /// one edit, beforeinput and input fired, any character — ş and emoji
    /// included — and in order with whatever comes after it. With `keys`,
    /// a key press per character instead, for a page that listens to keys.
    private func typeText(_ text: String, into web: WKWebView, keys: Bool, _ done: @escaping () -> Void) {
        web.window?.makeFirstResponder(web)
        guard keys else {
            // Lines as Enter, so a form or a chat sees them as a hand's.
            let lines = text.components(separatedBy: "\n")
            var steps: [Step] = []
            for (n, line) in lines.enumerated() {
                if n > 0 { steps.append { next in self.send(Agent.chord("Enter")!, to: web, next) } }
                if !line.isEmpty { steps.append { next in web.insertText(line); next() } }
            }
            settle(steps, on: web, done)
            return
        }
        let chords: [Agent.Chord] = text.map { character in
            if character == "\n" { return Agent.chord("Enter")! }
            if character == "\t" { return Agent.chord("Tab")! }
            let chars = String(character)
            return Agent.Chord(name: chars, code: Agent.code(for: character), chars: chars, ignoring: chars.lowercased(), mods: character.isUppercase ? [.shift] : [])
        }
        settle(chords.map { chord in { next in self.send(chord, to: web, next) } }, on: web, done)
    }

    /// Chords — "Enter", "cmd+a", "shift+Tab" — pressed one after another.
    private func pressAll(_ chords: [String], on web: WKWebView, _ done: @escaping () -> Void) {
        web.window?.makeFirstResponder(web)
        settle(chords.compactMap(Agent.chord).map { chord in { next in self.send(chord, to: web, next) } }, on: web, done)
    }

    typealias Step = (@escaping () -> Void) -> Void

    /// Steps that each hand the page something, run one at a time: the next
    /// only once the page has done with the last. WebKit queues key events
    /// and sends each after the one before is handled, while an edit command
    /// or a script goes at once — ⌘A after typing selected the half typed so
    /// far. A script's round trip behind each step keeps them in order.
    private func settle(_ steps: [Step], on web: WKWebView, _ done: @escaping () -> Void) {
        guard let first = steps.first else { done(); return }
        first { [weak self] in
            guard self != nil else { return }
            web.evaluateJavaScript("0") { [weak self] _, _ in
                MainActor.assumeIsolated { self?.settle(Array(steps.dropFirst()), on: web, done) }
            }
        }
    }

    /// One chord, pressed on the page.
    ///
    /// Never a key with ⌘ as a real key event: WebKit takes those as the
    /// app's key equivalents, and whatever the page doesn't use runs the
    /// app's menu — ⌘W sent to a tab of Claude's closed the tab you were
    /// looking at. The page is told the key as its own event instead, and
    /// the edit menu's ones — ⌘A, ⌘C, ⌘V, ⌘X, ⌘Z — are done as the
    /// commands, on this view only, unless the page took the key itself.
    private func send(_ chord: Agent.Chord, to web: WKWebView, _ done: @escaping () -> Void) {
        if chord.mods.contains(.command) {
            let dom = Agent.dom(chord)
            web.callAsyncJavaScript(Agent.synthetic, arguments: dom, in: nil, in: .page) { result in
                MainActor.assumeIsolated {
                    let taken = (try? result.get()) as? Bool == false
                    if !taken, let command = Agent.editing(chord.ignoring, shift: chord.mods.contains(.shift)),
                       !Agent.clipboard(chord.ignoring) || (self.browser?.prefs.claude ?? .off) >= .yours {
                        web.tryToPerform(command, with: nil)
                    }
                    done()
                }
            }
            return
        }
        let number = web.window?.windowNumber ?? 0
        Agent.guardKeys()
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: chord.mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: number, context: nil,
                characters: chord.chars, charactersIgnoringModifiers: chord.ignoring,
                isARepeat: false, keyCode: chord.code
            ) else { continue }
            Agent.sent.append(event)
            if Agent.sent.count > 64 { Agent.sent.removeFirst(Agent.sent.count - 64) }
            if type == .keyDown { web.keyDown(with: event) } else { web.keyUp(with: event) }
        }
        done()
    }

    // MARK: - looking

    /// Captures the page (or a CSS-pixel `rect`) on `@MainActor`, then draws
    /// optional Set-of-Mark overlays and encodes JPEG off-`@MainActor` in memory.
    private func picture(_ web: WKWebView, of rect: CGRect?, quality: Double = 0.78, density: Double = 1, maxDim: Int? = nil, marks: [Agent.Mark] = [], ticket: Ticket, _ then: @escaping (Result<Agent.Snapshot, Agent.Failure>) -> Void) {
        let scale = web.pageZoom * web.magnification
        let whole = CGRect(x: 0, y: 0, width: web.bounds.width / scale, height: web.bounds.height / scale)
        let area = (rect ?? whole).intersection(whole)
        guard !area.isNull, area.width >= 1, area.height >= 1 else { then(.failure(Agent.Failure(said: "that is not on screen — scroll to it first"))); return }
        let ceiling = Double(max(64, min(2400, maxDim ?? 2400)))
        let effectiveDensity = min(density, ceiling / max(area.width, area.height))
        let targetW = max(1, Int((area.width * effectiveDensity).rounded())), targetH = max(1, Int((area.height * effectiveDensity).rounded()))
        let shot = WKSnapshotConfiguration()
        shot.afterScreenUpdates = true
        if rect != nil {
            let y = web.isFlipped ? area.minY * scale : web.bounds.height - area.maxY * scale
            shot.rect = CGRect(x: area.minX * scale, y: y, width: area.width * scale, height: area.height * scale)
        }
        shot.snapshotWidth = NSNumber(value: Double(targetW))
        web.takeSnapshot(with: shot) { image, error in
            MainActor.assumeIsolated {
                guard !ticket.cancelled else { return }
                var imageRect = NSRect(origin: .zero, size: image?.size ?? .zero)
                guard let image, let cgImage = image.cgImage(forProposedRect: &imageRect, context: nil, hints: nil) else {
                    then(.failure(Agent.Failure(said: error?.localizedDescription ?? "no picture"))); return
                }
                let q = max(0.1, min(1.0, quality)), origin = area.origin
                let left = Int(area.minX), top = Int(area.minY), pageW = Int(area.width.rounded()), pageH = Int(area.height.rounded())
                Task { @MainActor in
                    let encoded = await Task.detached(priority: .userInitiated) {
                        Agent.encodeSnapshot(cgImage, width: targetW, height: targetH, quality: q, marks: marks, cropOrigin: origin, density: effectiveDensity)
                    }.value
                    guard !ticket.cancelled else { return }
                    guard let base64 = encoded else { then(.failure(Agent.Failure(said: "no picture"))); return }
                    then(.success(Agent.Snapshot(base64: base64, width: targetW, height: targetH, left: left, top: top, pageWidth: pageW, pageHeight: pageH, density: effectiveDensity)))
                }
            }
        }
    }
}

// MARK: - the level changing

extension Bench {
    /// Claude's access set to another level while it is on. Its tabs that
    /// don't fit the new one close: down to "Its own tabs", every tab it had
    /// signed in as you; up from it, the ones in its own store, which would
    /// say signed in as nobody under a setting that says otherwise. A private
    /// one is signed in to nothing at every level, and stays. Your tabs it
    /// worked in are let go to rest at once, so a page is judged by what
    /// covers it again.
    func access(changed level: ClaudeAccess, browser: Browser) {
        for tab in browser.tabs where tab.bench && !tab.shy && Agent.inOwnStore(tab) != (level == .own) {
            browser.close(tab)
            forget(tab)
        }
        guard level < .yours else { return }
        for tab in browser.tabs where !tab.bench {
            guard let rest = Agent.resting[tab.id] else { continue }
            rest.perform()
            rest.cancel()
        }
    }

    /// Everything Claude signed in to in its own store, gone — its tabs
    /// there closed first.
    func forgetClaudeSignIns(browser: Browser) {
        for tab in browser.tabs where tab.bench && Agent.inOwnStore(tab) {
            browser.close(tab)
            forget(tab)
        }
        let store = Agent.ownStore
        let everything = WKWebsiteDataStore.allWebsiteDataTypes()
        store.removeData(ofTypes: everything, modifiedSince: .distantPast) {}
        // And again, for what its closing tabs were still writing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            store.removeData(ofTypes: everything, modifiedSince: .distantPast) {}
        }
    }
}

extension Agent {
    /// The store Claude's tabs use at "Its own tabs": cookies, sign-ins and
    /// storage of its own, kept between launches, nothing of yours in it. A
    /// fixed name, and a test world's own (see Store.probeStore).
    static let ownStore: WKWebsiteDataStore = {
        let id = Store.testing ? Store.probeStore(3) : UUID(uuidString: "C1A0DE00-5EA2-4C40-8000-000000000001")!
        return WKWebsiteDataStore(forIdentifier: id)
    }()

    /// Whether a tab's pages keep their cookies in Claude's own store.
    static func inOwnStore(_ tab: Tab) -> Bool {
        tab.configuration.websiteDataStore.identifier == ownStore.identifier
    }
}

// MARK: - what a page in Claude's tab asks

extension Browser {
    /// A page in one of Claude's tabs asked something — an alert, a confirm,
    /// a prompt, a login, a file. Answered here, and told to Claude with its
    /// next answer: a sheet on a window nobody sees would hold the page for
    /// good. Nil for your own tabs, which ask you as they always did.
    func claudeAnswers(_ webView: WKWebView, _ kind: String, _ message: String) -> Agent.Answer? {
        guard let tab = tab(for: webView), tab.bench else { return nil }
        let answer = Agent.next.removeValue(forKey: tab.id) ?? Agent.Answer(accept: kind != "login" && kind != "certificate", text: nil)
        var entry: [String: Any] = ["kind": kind, "message": message, "accepted": answer.accept]
        if let text = answer.text, kind == "prompt" { entry["answered"] = text }
        Agent.asked[tab.id, default: []].append(entry)
        return answer
    }
}

/// The page-side half, and the names of keys.
@MainActor
enum Agent {
    struct Answer {
        let accept: Bool
        let text: String?
    }

    struct Failure: Error {
        let said: String
    }

    /// How the next dialog in a tab of Claude's is answered, when told.
    static var next: [Tab.ID: Answer] = [:]
    /// What pages in Claude's tabs asked, until Claude has been told.
    static var asked: [Tab.ID: [[String: Any]]] = [:]
    /// Tabs Claude's tabs opened, until Claude has been told.
    static var popups: [(from: Tab.ID, to: Tab.ID)] = []
    /// The size a tab of Claude's was given, when not the usual.
    static var sizes: [Tab.ID: NSSize] = [:]

    /// The size Claude gave the tab a page belongs to, wherever the page is
    /// laid out: in its room, waiting backstage, and in front of you, where
    /// the stage shows it at that size (see StageView). Found by the page:
    /// the stage and the backstage hold pages, not tabs.
    static func fixedSize(of page: NSView) -> NSSize? {
        guard !sizes.isEmpty, let tab = Bench.shared.browser?.tabs.first(where: { $0.built === page }) else { return nil }
        return sizes[tab.id]
    }

    /// Two frames at the page's new size — its resize handlers, its media
    /// query listeners and whatever they set off have run by then — or a
    /// second, for a page that draws none. The size the page itself says
    /// it has, which a site's zoom can make other than the one it was given.
    static let laidOut = """
    await new Promise(function (done) {
      var over = false, end = function () { if (!over) { over = true; done(); } };
      requestAnimationFrame(function () { requestAnimationFrame(end); });
      setTimeout(end, 1000);
    });
    return [innerWidth, innerHeight];
    """

    /// The keys Claude pressed, lately. A key a page doesn't use, WebKit
    /// sends on through the app — NSApp.sendEvent — which hands it to the
    /// window in front, whatever window the page is in: a key Claude pressed
    /// in a tab of its own was typed into your address field, and ⌘W would
    /// have closed your tab. So none of them goes past the page: seen coming
    /// back through the app, it stops there.
    static var sent: [NSEvent] = []
    /// How many were stopped on their way back, for the bench.
    static var stopped = 0
    private static var watching: Any?

    static func guardKeys() {
        guard watching == nil else { return }
        watching = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            // A local monitor runs on the main thread, as the app's events do.
            nonisolated(unsafe) let seen = event
            let ours = MainActor.assumeIsolated { () -> Bool in
                guard let at = sent.firstIndex(where: { PageView.same($0, seen) }) else { return false }
                sent.remove(at: at)
                stopped += 1
                return true
            }
            return ours ? nil : event
        }
    }

    static let phone = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    static func size(_ request: [String: Any]) -> NSSize? {
        guard let w = request["width"] as? Double, let h = request["height"] as? Double,
              (200...4000).contains(w), (200...4000).contains(h) else { return nil }
        return NSSize(width: w.rounded(), height: h.rounded())
    }

    /// The key an expression's error comes back under.
    static let threw = "__searchThrew"

    static func said(_ error: Error) -> String {
        let info = (error as NSError).userInfo
        return (info["WKJavaScriptExceptionMessage"] as? String) ?? error.localizedDescription
    }

    static func flags(_ value: Any?) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        for name in value as? [String] ?? (value as? String).map({ $0.split(separator: "+").map(String.init) }) ?? [] {
            switch name.lowercased() {
            case "cmd", "command", "meta": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "ctrl", "control": flags.insert(.control)
            case "alt", "opt", "option": flags.insert(.option)
            default: break
            }
        }
        return flags
    }

    /// Whether a ⌘ key's command goes through the clipboard.
    static func clipboard(_ key: String) -> Bool {
        ["c", "x", "v"].contains(key.lowercased())
    }

    /// The edit menu's command a ⌘ key stands for.
    static func editing(_ key: String, shift: Bool) -> Selector? {
        switch key.lowercased() {
        case "a": return #selector(NSResponder.selectAll(_:))
        case "c": return #selector(NSText.copy(_:))
        case "v": return #selector(NSText.paste(_:))
        case "x": return #selector(NSText.cut(_:))
        case "z": return shift ? Selector(("redo:")) : Selector(("undo:"))
        default: return nil
        }
    }

    struct Chord {
        let name: String
        let code: UInt16
        let chars: String
        let ignoring: String
        let mods: NSEvent.ModifierFlags
    }

    /// "cmd+shift+z", "Enter", "a" as a key and the keys held with it.
    static func chord(_ text: String) -> Chord? {
        var parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "+" and "cmd++": the plus is the key.
        if parts.count >= 2, parts[parts.count - 1].isEmpty, parts[parts.count - 2].isEmpty {
            parts.removeLast(2)
            parts.append("+")
        }
        guard let name = parts.last, !name.isEmpty else { return nil }
        var mods: NSEvent.ModifierFlags = []
        for part in parts.dropLast() {
            switch part.lowercased() {
            case "cmd", "command", "meta", "super": mods.insert(.command)
            case "shift": mods.insert(.shift)
            case "ctrl", "control": mods.insert(.control)
            case "alt", "opt", "option": mods.insert(.option)
            default: return nil
            }
        }
        guard let (code, chars) = key(name) else { return nil }
        // A character typed with shift on a US keyboard says so, as a hand's does.
        if chars.count == 1, let c = chars.first, c.isUppercase || "!@#$%^&*()_+{}|:\"<>?~".contains(c) { mods.insert(.shift) }
        return Chord(name: name, code: code, chars: chars, ignoring: mods.contains(.shift) ? chars.uppercased() : chars.lowercased(), mods: mods)
    }

    /// A key's code on a US keyboard and the characters it sends.
    static func key(_ name: String) -> (UInt16, String)? {
        func fn(_ value: Int) -> String { String(UnicodeScalar(UInt32(value)).map(Character.init) ?? " ") }
        switch name.lowercased() {
        case "enter", "return": return (36, "\r")
        case "tab": return (48, "\t")
        case "space": return (49, " ")
        case "backspace": return (51, "\u{7F}")
        case "escape", "esc": return (53, "\u{1B}")
        case "delete": return (117, fn(NSDeleteFunctionKey))
        case "arrowleft", "left": return (123, fn(NSLeftArrowFunctionKey))
        case "arrowright", "right": return (124, fn(NSRightArrowFunctionKey))
        case "arrowdown", "down": return (125, fn(NSDownArrowFunctionKey))
        case "arrowup", "up": return (126, fn(NSUpArrowFunctionKey))
        case "home": return (115, fn(NSHomeFunctionKey))
        case "end": return (119, fn(NSEndFunctionKey))
        case "pageup": return (116, fn(NSPageUpFunctionKey))
        case "pagedown": return (121, fn(NSPageDownFunctionKey))
        case "f1": return (122, fn(NSF1FunctionKey))
        case "f2": return (120, fn(NSF2FunctionKey))
        case "f3": return (99, fn(NSF3FunctionKey))
        case "f4": return (118, fn(NSF4FunctionKey))
        case "f5": return (96, fn(NSF5FunctionKey))
        case "f6": return (97, fn(NSF6FunctionKey))
        case "f7": return (98, fn(NSF7FunctionKey))
        case "f8": return (100, fn(NSF8FunctionKey))
        case "f9": return (101, fn(NSF9FunctionKey))
        case "f10": return (109, fn(NSF10FunctionKey))
        case "f11": return (103, fn(NSF11FunctionKey))
        case "f12": return (111, fn(NSF12FunctionKey))
        case "+": return (24, "+")
        default:
            guard name.count == 1, let character = name.first else { return nil }
            return (code(for: character), name)
        }
    }

    /// The key that types a character on a US keyboard, shifted or not —
    /// letters, digits and punctuation; any other character goes as a key
    /// no keyboard has, so a page never takes ş for the space bar.
    static func code(for character: Character) -> UInt16 {
        let row = "asdfhgzxcv\u{0}bqweryt123465=97-80]ou[ip\u{0}lj'k;\\,/nm."
        let lower = Character(character.lowercased())
        let shifted: [Character: Character] = ["!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
                                               "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`"]
        let key = shifted[lower] ?? lower
        if key == "`" { return 50 }
        if key == " " { return 49 }
        if let at = row.firstIndex(of: key), key != "\u{0}" { return UInt16(row.distance(from: row.startIndex, to: at)) }
        return 0xFF
    }

    /// A chord as the page's KeyboardEvent names it.
    static func dom(_ chord: Chord) -> [String: Any] {
        let named: [String: String] = ["enter": "Enter", "return": "Enter", "tab": "Tab", "space": " ", "backspace": "Backspace",
                                       "escape": "Escape", "esc": "Escape", "delete": "Delete", "arrowleft": "ArrowLeft", "left": "ArrowLeft",
                                       "arrowright": "ArrowRight", "right": "ArrowRight", "arrowdown": "ArrowDown", "down": "ArrowDown",
                                       "arrowup": "ArrowUp", "up": "ArrowUp", "home": "Home", "end": "End", "pageup": "PageUp", "pagedown": "PageDown"]
        let lower = chord.name.lowercased()
        var key = named[lower] ?? (lower.hasPrefix("f") && lower.count > 1 && Int(lower.dropFirst()) != nil ? lower.uppercased() : chord.name)
        var code = key == " " ? "Space" : key
        if chord.name.count == 1, let c = chord.name.first {
            key = chord.mods.contains(.shift) ? chord.name.uppercased() : chord.name.lowercased()
            if c.isLetter, c.isASCII { code = "Key" + chord.name.uppercased() }
            else if c.isNumber, c.isASCII { code = "Digit" + chord.name }
            else { code = "" }
        }
        return ["key": key, "code": code, "meta": chord.mods.contains(.command), "ctrl": chord.mods.contains(.control),
                "alt": chord.mods.contains(.option), "shift": chord.mods.contains(.shift)]
    }

    /// A key told to the page as its own events, on what has the focus —
    /// through frames from the same site. False when the page took it.
    static let synthetic = #"""
    var t = document.activeElement;
    while (t && (t.tagName === 'IFRAME' || t.tagName === 'FRAME')) { try { t = t.contentDocument.activeElement; } catch (e) { break; } }
    t = t || document.body || document.documentElement;
    var o = { key: key, code: code, bubbles: true, cancelable: true, composed: true, metaKey: meta, ctrlKey: ctrl, altKey: alt, shiftKey: shift };
    var kept = t.dispatchEvent(new KeyboardEvent('keydown', o));
    t.dispatchEvent(new KeyboardEvent('keyup', o));
    return kept;
    """#

    /// True once the selector matches and/or the text is on the page.
    static let present = #"""
    var hasSel = !selector || !!document.querySelector(selector);
    var hasTxt = !text || !!(document.body && document.body.innerText.indexOf(text) >= 0);
    return hasSel && hasTxt;
    """#

    /// Idle once the page has loaded and has no request of its own open —
    /// leaving out the ones open for ten seconds or more, a stream or a long
    /// poll that may never end, which are counted instead.
    static let idle = #"""
    var box = window[Symbol.for('search.claude')];
    if (document.readyState !== 'complete') return { idle: false };
    if (!box || typeof box.open !== 'function') return { idle: true };
    var open = box.open(10000);
    return { idle: open.recent <= 0, long: open.long };
    """#

    /// After a hover: whether what is under the point took it. If not, the
    /// pointer's events are told to it and every element it is inside, as
    /// they would have been.
    static let hoverCheck = #"""
    var el = document.elementFromPoint(x, y);
    if (!el) return { hovered: false };
    if (el.matches(':hover')) return { hovered: true };
    var o = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view: window, pointerType: 'mouse', isPrimary: true };
    el.dispatchEvent(new PointerEvent('pointerover', o));
    el.dispatchEvent(new MouseEvent('mouseover', o));
    for (var n = el; n && n.nodeType === 1; n = n.parentElement) {
      n.dispatchEvent(new PointerEvent('pointerenter', Object.assign({}, o, { bubbles: false })));
      n.dispatchEvent(new MouseEvent('mouseenter', Object.assign({}, o, { bubbles: false })));
    }
    el.dispatchEvent(new PointerEvent('pointermove', o));
    el.dispatchEvent(new MouseEvent('mousemove', o));
    return { hovered: false };
    """#

    /// A right-click, told to the page as its events.
    static let contextMenu = #"""
    var el = document.elementFromPoint(x, y);
    if (!el) return false;
    var o = { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 2, buttons: 2, view: window };
    el.dispatchEvent(new PointerEvent('pointerdown', o));
    el.dispatchEvent(new MouseEvent('mousedown', o));
    el.dispatchEvent(new PointerEvent('pointerup', o));
    el.dispatchEvent(new MouseEvent('mouseup', o));
    el.dispatchEvent(new MouseEvent('contextmenu', o));
    return true;
    """#

    /// What listens, in the page's own world, to what a page says and asks
    /// for: the console, uncaught errors and rejections, files that fail to
    /// load, blocked content, and every fetch and XMLHttpRequest with its
    /// status and time. Put in at the start of each page in Claude's tabs,
    /// and of each page from this Mac (`always` false: it checks the host);
    /// in any other page the first time it is asked for. Under a symbol
    /// nothing of the page's names, once per page.
    static let hook = #"""
    function (always, since) {
      var K = Symbol.for('search.claude');
      if (window[K]) return window[K];
      if (!always) {
        var h = location.hostname;
        if (!(h === 'localhost' || h === '0.0.0.0' || h === '[::1]' || /^127\./.test(h) || /\.(localhost|local|test)$/.test(h))) return null;
      }
      // What is heard stays in here: the page can ask for a copy, as it
      // could read its own console anyway, but can't change what was heard
      // or what is open — a.wait's idle and a.console go by these.
      var log = [], net = [], open = new Map(), serial = 0;
      function keep(list, item, max) { list.push(item); if (list.length > max) list.shift(); }
      function show(x) {
        if (typeof x === 'string') return x;
        if (x instanceof Error) return x.stack && x.stack.indexOf(x.message) >= 0 ? x.name + ': ' + x.message + '\n' + x.stack : x.name + ': ' + x.message + (x.stack ? '\n' + x.stack : '');
        try { var s = JSON.stringify(x); return s === undefined ? String(x) : s; } catch (e) { return String(x); }
      }
      function say(level, parts) {
        keep(log, { level: level, time: Date.now(), text: Array.prototype.map.call(parts, show).join(' ').slice(0, 4000) }, 1000);
      }
      function copy(list) { return list.map(function (e) { return Object.assign({}, e); }); }
      var box = Object.freeze({
        since: since,
        read: function (which, clear) {
          var list = which === 'net' ? net : log;
          var out = copy(list);
          if (clear) list.length = 0;
          return out;
        },
        // How many requests are open, split by whether they have been for
        // `longer` milliseconds or more.
        open: function (longer) {
          var now = performance.now(), recent = 0, long = 0;
          open.forEach(function (t0) { if (now - t0 >= longer) long++; else recent++; });
          return { recent: recent, long: long };
        }
      });
      Object.defineProperty(window, K, { value: box });
      ['log', 'info', 'warn', 'error', 'debug', 'trace'].forEach(function (level) {
        var original = console[level];
        if (typeof original !== 'function') return;
        console[level] = function () { try { say(level, arguments); } catch (e) {} return original.apply(this, arguments); };
      });
      addEventListener('error', function (e) {
        var t = e.target;
        if (t && t !== window && t.tagName) {
          var src = t.currentSrc || t.src || t.href || '';
          keep(net, { method: 'GET', url: String(src), type: t.tagName.toLowerCase(), failed: 'did not load', time: Date.now() }, 500);
          say('error', ['Failed to load ' + t.tagName.toLowerCase() + ': ' + src]);
          return;
        }
        say('exception', [e.error ? show(e.error) : (e.message || 'error') + ' @ ' + (e.filename || '') + ':' + (e.lineno || 0) + ':' + (e.colno || 0)]);
      }, true);
      addEventListener('unhandledrejection', function (e) { say('exception', ['Unhandled rejection: ' + show(e.reason)]); });
      addEventListener('securitypolicyviolation', function (e) { say('error', ['Content Security Policy blocked ' + (e.blockedURI || 'inline') + ' (' + e.violatedDirective + ')']); });
      function where(url) { try { return new URL(url, location.href).href; } catch (e) { return String(url); } }
      var fetch0 = window.fetch;
      if (typeof fetch0 === 'function') {
        window.fetch = function (input, init) {
          var entry = { method: String((init && init.method) || (input && input.method) || 'GET').toUpperCase(),
                        url: where(typeof input === 'string' || input instanceof URL ? input : input && input.url), type: 'fetch', time: Date.now() };
          var t0 = performance.now();
          var p;
          try { p = fetch0.apply(this, arguments); } catch (e) { entry.failed = String(e); keep(net, entry, 500); throw e; }
          var id = ++serial;
          open.set(id, t0);
          return p.then(function (r) {
            entry.status = r.status; entry.ms = Math.round(performance.now() - t0); open.delete(id); keep(net, entry, 500); return r;
          }, function (err) {
            entry.failed = String(err && err.message || err); entry.ms = Math.round(performance.now() - t0); open.delete(id); keep(net, entry, 500); throw err;
          });
        };
      }
      var X = window.XMLHttpRequest && XMLHttpRequest.prototype;
      if (X) {
        var open0 = X.open, send0 = X.send, calls = new WeakMap();
        X.open = function (method, url) { calls.set(this, { method: String(method).toUpperCase(), url: where(url), type: 'xhr' }); return open0.apply(this, arguments); };
        X.send = function () {
          var entry = calls.get(this), xhr = this;
          if (entry) {
            entry.time = Date.now();
            var t0 = performance.now(), id = ++serial;
            open.set(id, t0);
            xhr.addEventListener('loadend', function () {
              entry.status = xhr.status;
              if (!xhr.status) entry.failed = 'network error, blocked or aborted';
              entry.ms = Math.round(performance.now() - t0);
              open.delete(id);
              keep(net, entry, 500);
            });
          }
          return send0.apply(this, arguments);
        };
      }
      return box;
    }
    """#

    /// The hook put in at the start of a page.
    static func hookAtStart(always: Bool) -> String { "(" + hook + ")(\(always), 'start');" }

    /// The console, as `hook` heard it.
    static let console = "var box = (" + hook + ")(true, 'now');\n" + #"""
    if (!box || typeof box.read !== 'function') return { since: 'now', messages: [] };
    return { since: box.since, messages: box.read('log', clear) };
    """#

    /// What the page asked for, as `hook` heard it, and what it loaded, as
    /// its own timing records it.
    static let network = "var box = (" + hook + ")(true, 'now');\n" + #"""
    var seen = {};
    var out = (box && typeof box.read === 'function' ? box.read('net', clear) : []).map(function (e) { seen[e.url] = true; return e; });
    performance.getEntriesByType('navigation').concat(performance.getEntriesByType('resource')).forEach(function (e) {
      if (seen[e.name] && (e.initiatorType === 'fetch' || e.initiatorType === 'xmlhttprequest')) return;
      var r = { method: 'GET', url: e.name, type: e.initiatorType || e.entryType, ms: Math.round(e.duration), time: Math.round(performance.timeOrigin + e.startTime) };
      if (e.responseStatus) r.status = e.responseStatus;
      if (e.transferSize) r.bytes = e.transferSize;
      out.push(r);
    });
    out.sort(function (a, b) { return (a.time || 0) - (b.time || 0); });
    if (clear) performance.clearResourceTimings();
    return { since: box ? box.since : 'now', requests: out.slice(-400) };
    """#

    /// Reading, finding, filling, scrolling and pointing, in Search's world.
    /// Refs are kept here, per element, for as long as the element lives.
    /// Frames from the same site are read as part of the page; a frame from
    /// another site is run through this on its own (see Bench.everywhere),
    /// its refs named after it.
    static let page = #"""
    var S = window.__claude || (window.__claude = { byId: new Map(), ids: new WeakMap(), next: 1 });
    if (S.byId.size > 5000) S.byId.forEach(function (w, id) { if (!w.deref()) S.byId.delete(id); });
    function refOf(el) {
      var id = S.ids.get(el);
      if (!id) { id = 'r' + (S.next++); S.ids.set(el, id); S.byId.set(id, new WeakRef(el)); }
      return id;
    }
    function byRef(ref) {
      var w = S.byId.get(String(ref).replace(/^\[|\]$/g, ''));
      var el = w && w.deref();
      if (!el || !el.isConnected) throw new Error('ref ' + ref + ' is gone — read the page again');
      return el;
    }
    function hasLocator() { return !!(args.ref || args.selector || args.match || args.role); }
    function normXY(n) {
      if (!Array.isArray(n) || n.length < 2) return null;
      var nx = Math.max(0, Math.min(1000, Number(n[0]))), ny = Math.max(0, Math.min(1000, Number(n[1])));
      return isFinite(nx) && isFinite(ny) ? [nx / 1000 * innerWidth, ny / 1000 * innerHeight] : null;
    }
    function bySemantic() {
      var wantText = args.match != null ? clean(String(args.match), 300) : '';
      var wantLow = wantText.toLowerCase();
      var wantRole = args.role ? String(args.role).trim().toLowerCase() : '';
      var exact = !!args.exact, nth = Math.max(0, Number(args.nth || 0) | 0), hits = [];
      walk(document.documentElement, function (el) {
        var t = el.tagName;
        if (SKIP[t] || el.getAttribute('aria-hidden') === 'true') return false;
        var rl = role(el), eff = rl ? rl.toLowerCase() : (t === 'IMG' ? 'img' : '');
        if (wantRole && eff !== wantRole && !(wantRole === 'textbox' && eff === 'searchbox')) return;
        var r = box(el);
        if (!visible(el, r) && rl !== 'file') return;
        var score = 0;
        if (wantText) {
          var cands = [name(el), clean(el.getAttribute('aria-label') || '', 200), clean(el.getAttribute('placeholder') || '', 200),
                       clean(el.getAttribute('title') || '', 200), clean(el.getAttribute('alt') || '', 200), clean(el.innerText || '', 200)];
          var best = 0;
          for (var i = 0; i < cands.length; i++) {
            var c = cands[i];
            if (!c) continue;
            var cl = c.toLowerCase();
            if (cl === wantLow) { best = 100; break; }
            if (!exact && cl.indexOf(wantLow) >= 0) best = Math.max(best, 50 + Math.min(40, wantLow.length / Math.max(1, cl.length) * 40));
          }
          if (!best) return;
          score += best;
        } else { score = 50; }
        if (ACTIVE[rl]) score += 20;
        if (t === 'INPUT' || t === 'TEXTAREA' || t === 'SELECT' || el.isContentEditable) score += 10;
        if (!rl && el.children && el.children.length > 0) score -= 15;
        if (inView(r)) score += 5;
        hits.push({ el: el, score: score, order: hits.length });
      });
      if (!hits.length) throw new Error('nothing matches ' + (wantText || wantRole));
      hits.sort(function (a, b) { return b.score - a.score || a.order - b.order; });
      if (nth >= hits.length) throw new Error('only ' + hits.length + ' match(es) for ' + (wantText || wantRole) + ' (nth=' + nth + ')');
      return hits[nth].el;
    }
    function target() {
      if (args.ref) return byRef(args.ref);
      if (args.selector) {
        var el = document.querySelector(args.selector);
        if (!el) throw new Error('nothing matches ' + args.selector);
        return el;
      }
      if (args.match || args.role) return bySemantic();
      throw new Error('needs a ref, selector, or match/role');
    }
    function clean(s, n) { s = (s || '').replace(/\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n - 1) + '…' : s; }
    function win(el) { return (el.ownerDocument && el.ownerDocument.defaultView) || window; }
    function frameDoc(f) { try { var d = f.contentDocument; return d && d.documentElement ? d : null; } catch (e) { return null; } }
    // Where an element of a frame from the same site is on the top page.
    function box(el) {
      var r = el.getBoundingClientRect(), x = 0, y = 0, w = win(el);
      try {
        while (w && w !== window && w.frameElement) {
          var f = w.frameElement, fr = f.getBoundingClientRect();
          x += fr.left + f.clientLeft; y += fr.top + f.clientTop;
          w = win(f);
        }
      } catch (e) {}
      return { left: r.left + x, top: r.top + y, right: r.right + x, bottom: r.bottom + y, width: r.width, height: r.height };
    }
    function visible(el, r) {
      if (!r.width && !r.height) return false;
      var st = win(el).getComputedStyle(el);
      return st.visibility !== 'hidden' && st.display !== 'none' && st.opacity !== '0';
    }
    // What is under a point of the top page, through frames from the same site.
    function hitAt(x, y) {
      var h = document.elementFromPoint(x, y), ox = 0, oy = 0;
      while (h && (h.tagName === 'IFRAME' || h.tagName === 'FRAME')) {
        var d = frameDoc(h);
        if (!d) break;
        var r = h.getBoundingClientRect();
        ox += r.left + h.clientLeft; oy += r.top + h.clientTop;
        var inner = d.elementFromPoint(x - ox, y - oy);
        if (!inner) break;
        h = inner;
      }
      return h;
    }
    function deepActive() {
      var a = document.activeElement;
      while (a && (a.tagName === 'IFRAME' || a.tagName === 'FRAME')) { var d = frameDoc(a); if (!d) break; a = d.activeElement; }
      return a;
    }
    function selectOf(el) { return el ? (el.tagName === 'SELECT' ? el : (el.closest && el.closest('select'))) : null; }
    function draggableOf(el) {
      for (var n = el; n && n.nodeType === 1; n = n.parentElement) {
        var d = n.getAttribute('draggable');
        if (d === 'true') return n;
        if (d === 'false') return null;
        if ((n.tagName === 'A' && n.hasAttribute('href')) || n.tagName === 'IMG') return n;
      }
      return null;
    }
    var INPUT_ROLE = { checkbox: 'checkbox', radio: 'radio', range: 'slider', button: 'button', submit: 'button', reset: 'button', image: 'button', file: 'file', color: 'button' };
    function role(el) {
      var r = el.getAttribute('role');
      if (r) return r.split(' ')[0];
      var t = el.tagName;
      if (t === 'A') return el.hasAttribute('href') ? 'link' : null;
      if (t === 'BUTTON' || t === 'SUMMARY') return 'button';
      if (t === 'INPUT') { var ty = (el.type || 'text').toLowerCase(); return ty === 'hidden' ? null : (INPUT_ROLE[ty] || (ty === 'search' ? 'searchbox' : 'textbox')); }
      if (t === 'SELECT') return 'combobox';
      if (t === 'OPTION') return 'option';
      if (t === 'TEXTAREA') return 'textbox';
      if (/^H[1-6]$/.test(t)) return 'heading';
      if (t === 'IMG') return el.alt ? 'img' : null;
      if (t === 'DIALOG') return 'dialog';
      if (el.isContentEditable && (!el.parentElement || !el.parentElement.isContentEditable)) return 'textbox';
      if (el.hasAttribute('onclick') || (el.hasAttribute('tabindex') && el.getAttribute('tabindex') !== '-1')) return 'clickable';
      return null;
    }
    var ACTIVE = { link: 1, button: 1, textbox: 1, searchbox: 1, checkbox: 1, radio: 1, slider: 1, combobox: 1, clickable: 1, tab: 1, menuitem: 1, option: 1, switch: 1, menuitemcheckbox: 1, menuitemradio: 1, spinbutton: 1, treeitem: 1, listbox: 1, file: 1 };
    function name(el) {
      var l = el.getAttribute('aria-label');
      if (l) return clean(l, 100);
      var by = el.getAttribute('aria-labelledby');
      if (by) { var t = by.split(' ').map(function (i) { var n = el.ownerDocument.getElementById(i); return n ? n.innerText : ''; }).join(' '); if (t.trim()) return clean(t, 100); }
      if (el.labels && el.labels.length) return clean(Array.prototype.map.call(el.labels, function (x) { return x.innerText; }).join(' '), 100);
      if (el.tagName === 'IMG') return clean(el.alt, 100);
      if (el.tagName === 'INPUT' && /^(submit|button|reset)$/i.test(el.type)) return clean(el.value, 100);
      var text = clean(el.innerText || el.textContent, 100);
      if (text) return text;
      var img = el.querySelector && el.querySelector('img[alt]');
      return clean(el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('name') || (img ? img.alt : ''), 100);
    }
    function inView(r) { return r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth; }
    function place(r, showCoords) {
      if (inView(r)) return showCoords === false ? '' : ' @' + Math.round(r.left + r.width / 2) + ',' + Math.round(r.top + r.height / 2);
      return ' (offscreen)';
    }
    function line(el, r, rl, showCoords, compact) {
      var s = '[' + refOf(el) + '] ' + rl;
      if (rl === 'heading') s += ' h' + el.tagName.slice(1);
      var n = name(el);
      if (compact && n.length > 60) n = n.slice(0, 59) + '…';
      if (n) s += ' "' + n.replace(/"/g, '\\"') + '"';
      if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA' || el.tagName === 'SELECT') {
        var ty = el.type;
        if (ty === 'password') s += el.value ? ' value=•••' : '';
        else if (ty === 'checkbox' || ty === 'radio') s += el.checked ? ' checked' : '';
        else if (ty === 'file') s += el.files && el.files.length ? ' files=' + Array.prototype.map.call(el.files, function (f) { return f.name; }).join(',') : '';
        else if (el.tagName === 'SELECT') s += ' value="' + clean(el.options[el.selectedIndex] ? el.options[el.selectedIndex].text : '', 60) + '"';
        else if (el.value && clean(el.value, 100) !== n) s += ' value="' + clean(el.value, 80) + '"';
        if (el.placeholder && n !== clean(el.placeholder, 100)) s += ' placeholder="' + clean(el.placeholder, 60) + '"';
        if (ty && el.tagName === 'INPUT' && ['text', 'checkbox', 'radio', 'file'].indexOf(ty) < 0) s += ' type=' + ty;
        if (el.required) s += ' required';
        if (el.validity && !el.validity.valid && (el.value || el.checked)) s += ' invalid';
      }
      if (el.getAttribute('aria-expanded')) s += ' expanded=' + el.getAttribute('aria-expanded');
      if (el.getAttribute('aria-selected') === 'true' || el.getAttribute('aria-current')) s += ' current';
      if (el.getAttribute('aria-invalid') === 'true') s += ' invalid';
      if (el.disabled || el.getAttribute('aria-disabled') === 'true') s += ' disabled';
      if (el.ownerDocument.activeElement === el) s += ' focused';
      if (rl === 'link' && !compact) { var h = el.getAttribute('href') || ''; if (h && h.indexOf('javascript:') !== 0) s += ' → ' + clean(h, 80); }
      if (!compact && win(el) !== window) s += ' (in a frame)';
      return s + place(r, showCoords);
    }
    function hiddenFile(el, r, compact) {
      var base = line(el, r, 'file', false, compact).replace(/ \(offscreen\)$/, '');
      return base + (compact ? ' (hidden)' : ' (hidden: upload_file and upload_image still put files in it)');
    }
    var sawFrame = !!document.querySelector('iframe, frame');
    // Every element under root, into shadow roots and frames from the same
    // site; each() returning false skips what is under that element.
    function walk(root, each) {
      var stack = [root];
      while (stack.length) {
        var node = stack.pop();
        if (node.tagName === 'IFRAME' || node.tagName === 'FRAME') sawFrame = true;
        if (node !== root && each(node) === false) continue;
        if (node.tagName === 'IFRAME' || node.tagName === 'FRAME') {
          var d = frameDoc(node);
          if (d) stack.push(d.documentElement);
          continue;
        }
        var kids = node.children;
        if (kids) for (var j = kids.length - 1; j >= 0; j--) stack.push(kids[j]);
        if (node.shadowRoot) for (var i = node.shadowRoot.children.length - 1; i >= 0; i--) stack.push(node.shadowRoot.children[i]);
      }
    }
    function header() {
      return document.title + ' — ' + location.href + '\nviewport ' + innerWidth + '×' + innerHeight + ', scrolled ' + Math.round(scrollY) + ' of ' + Math.max(0, document.documentElement.scrollHeight - innerHeight);
    }
    var SKIP = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, SVG: 1, svg: 1, HEAD: 1 };

    var verb = args.verb;
    if (verb === 'a.read') {
      var all = args.filter === 'all';
      var max = args.max || (all ? 600 : 400);
      var compact = !!args.compact;
      var viewportOnly = !!args.viewportOnly;
      var showCoords = args.coords != null ? !!args.coords : !compact;
      var wantRects = !!args.includeRects;
      var root = document.documentElement;
      if (args.ref) root = byRef(args.ref);
      else if (args.selector) {
        root = document.querySelector(args.selector);
        if (!root) throw new Error('nothing matches ' + args.selector);
      }
      var out = [], rects = [], count = 0, cut = false;
      walk(root, function (el) {
        var t = el.tagName;
        if (SKIP[t]) return false;
        if (el.getAttribute('aria-hidden') === 'true') return false;
        if (t === 'IFRAME' || t === 'FRAME') {
          var fr = box(el);
          if (!visible(el, fr)) return false;
          if (frameDoc(el)) return;
          if (viewportOnly && !inView(fr)) return false;
          if (count >= max) { cut = true; return false; }
          out.push('[' + refOf(el) + '] frame from another site ' + clean(el.src, 80) + ' — read on its own, below' + place(fr, showCoords));
          count++;
          return false;
        }
        var rl = role(el);
        if (!rl) return;
        if (!all && !ACTIVE[rl] && rl !== 'heading' && rl !== 'dialog' && rl !== 'alert') return;
        var r = box(el);
        if (!visible(el, r)) return false;
        if (viewportOnly && !inView(r)) return;
        if (count >= max) { cut = true; return false; }
        out.push(line(el, r, rl, showCoords, compact));
        if (wantRects && inView(r) && r.width >= 2 && r.height >= 2) {
          rects.push([refOf(el), Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)]);
        }
        count++;
        if (rl === 'link' || rl === 'button') return false;
      });
      if (!viewportOnly) {
        Array.prototype.forEach.call(root.querySelectorAll ? root.querySelectorAll('input[type=file]') : [], function (el) {
          var r = box(el);
          if (visible(el, r)) return;
          if (count >= max) { cut = true; return; }
          out.push(hiddenFile(el, r, compact));
          count++;
        });
      }
      var text = header() + '\n' + out.join('\n');
      if (cut) text += '\n… more than ' + max + ' — read a part with ref, or use find';
      var res = { page: text, count: count, title: document.title, url: location.href, hasFrames: sawFrame };
      if (wantRects) res.rects = rects;
      return res;
    }
    if (verb === 'a.find') {
      var q = String(args.query || '').toLowerCase().split(/\s+/).filter(Boolean);
      if (!q.length) throw new Error('find needs a query');
      var hits = [];
      walk(document.documentElement, function (el) {
        var t = el.tagName;
        if (SKIP[t]) return false;
        var rl = role(el);
        var own = rl ? (name(el) + ' ' + (el.getAttribute('placeholder') || '') + ' ' + (el.getAttribute('title') || '') + ' ' + rl + ' ' + (el.id || '') + ' ' + (el.getAttribute('name') || '')) : '';
        if (!own) {
          var direct = Array.prototype.filter.call(el.childNodes, function (n) { return n.nodeType === 3; }).map(function (n) { return n.textContent; }).join(' ').trim();
          if (!direct) return;
          own = direct;
          rl = 'text';
        }
        var low = own.toLowerCase();
        var score = q.reduce(function (s, w) { return s + (low.indexOf(w) >= 0 ? 1 : 0); }, 0);
        if (!score) return;
        var r = box(el);
        var shown = visible(el, r);
        if (!shown && rl !== 'file') return;
        hits.push({ score: score + (ACTIVE[rl] ? 0.5 : 0), line: !shown ? hiddenFile(el, r, false) : rl === 'text' ? '[' + refOf(el) + '] text "' + clean(own, 120) + '"' + place(r, true) : line(el, r, rl, true, false) });
      });
      hits.sort(function (a, b) { return b.score - a.score; });
      return { found: hits.slice(0, args.max || 20).map(function (h) { return h.line; }), total: hits.length, hasFrames: sawFrame };
    }
    if (verb === 'a.text') {
      var node = null, mode = args.mode;
      if (args.ref) node = byRef(args.ref);
      else if (args.selector) {
        node = document.querySelector(args.selector);
        if (!node) throw new Error('nothing matches ' + args.selector);
      } else if (mode === 'reader') {
        var cands = document.querySelectorAll('article, main, [role="main"], .post, .entry, .article, .content, #content');
        var best = null, bestScore = 0;
        for (var ci = 0; ci < cands.length; ci++) {
          var cand = cands[ci], ps = cand.querySelectorAll('p');
          if (ps.length < 2) continue;
          var letters = 0;
          for (var pi = 0; pi < ps.length; pi++) letters += (ps[pi].innerText || '').length;
          if (letters < 400) continue;
          var sc = letters / (1 + cand.querySelectorAll('a').length * 14);
          if (sc > bestScore) { bestScore = sc; best = cand; }
        }
        node = best;
      }
      var txt = '';
      if (mode === 'reader' && node) {
        var h1 = node.querySelector('h1') || document.querySelector('h1');
        var parts = h1 && clean(h1.innerText, 300) ? [clean(h1.innerText, 300)] : [];
        var blocks = node.querySelectorAll('h1, h2, h3, h4, p, li, pre, blockquote');
        for (var bi = 0; bi < blocks.length; bi++) {
          var b = blocks[bi];
          if (b === h1 || b.closest('nav, aside, footer, [role="navigation"]')) continue;
          if (b.parentElement && b.parentElement.closest('p, li, pre, blockquote')) continue;
          var bt = (b.innerText || '').trim();
          if (bt && (!parts.length || parts[parts.length - 1] !== bt)) parts.push(bt);
        }
        txt = parts.join('\n\n') || (node.innerText || '');
      } else {
        node = node || document.querySelector('article, main, [role=main]') || document.body;
        txt = (node && node.innerText) || '';
      }
      var limit = args.max || 60000;
      return { title: document.title, url: location.href, text: txt.length > limit ? txt.slice(0, limit) : txt, truncated: txt.length > limit };
    }
    if (verb === 'a.active') {
      var a = deepActive();
      var sel = selectOf(a);
      return { select: !!sel, ref: sel ? refOf(sel) : (a && a !== document.body ? refOf(a) : null) };
    }
    if (verb === 'a.point' || verb === 'a.focus' || verb === 'a.at' || verb === 'a.rect') {
      var el = null, x, y;
      if (verb === 'a.at') {
        var nxy = normXY(args.norm);
        x = nxy ? nxy[0] : Number(args.x); y = nxy ? nxy[1] : Number(args.y);
        if (!(x >= 0 && y >= 0 && x <= innerWidth && y <= innerHeight)) throw new Error('(' + x + ', ' + y + ') is outside the page\'s ' + innerWidth + '×' + innerHeight + ' — scroll first');
      } else {
        el = target();
        el.scrollIntoView({ block: verb === 'a.rect' ? 'nearest' : 'center', inline: 'nearest', behavior: 'instant' });
        if (verb === 'a.focus') { el.focus(); return { ok: true }; }
        var r = box(el);
        if (!r.width && !r.height) throw new Error((args.ref || args.selector || args.match || args.role) + ' has no size — hidden?');
        if (verb === 'a.rect') return { x: r.left, y: r.top, width: r.width, height: r.height };
        x = r.left + r.width / 2; y = r.top + r.height / 2;
      }
      var hit = hitAt(x, y), note = null;
      if (el && hit && hit !== el && !el.contains(hit) && !hit.contains(el)) {
        note = 'covered by ' + hit.tagName.toLowerCase() + (hit.id ? '#' + hit.id : '') + ' "' + clean(hit.innerText, 40) + '" — clicked there anyway';
      }
      var at = el || hit;
      var sel = selectOf(at);
      var drag = at ? draggableOf(at) : null;
      var out = { x: x, y: y, note: note, draggable: !!drag, tag: at ? at.tagName.toLowerCase() : null };
      if (sel) { out.select = Array.prototype.map.call(sel.options, function (o) { return clean(o.text, 40); }).slice(0, 40); out.selectRef = refOf(sel); }
      return out;
    }
    if (verb === 'a.dnd') {
      // A drag the HTML way, told to the page: dragstart on what is dragged,
      // dragenter, dragover and drop on what is under the end, dragend.
      var from = hitAt(Number(args.x), Number(args.y)), onto = hitAt(Number(args.toX), Number(args.toY));
      if (!from || !onto) throw new Error('nothing there to drag or drop on');
      var source = draggableOf(from) || from;
      var dt = new DataTransfer();
      function fire(el, type, px, py) {
        var ev = new DragEvent(type, { bubbles: true, cancelable: true, clientX: px, clientY: py, dataTransfer: dt });
        return el.dispatchEvent(ev);
      }
      fire(source, 'dragstart', args.x, args.y);
      fire(onto, 'dragenter', args.toX, args.toY);
      var over = fire(onto, 'dragover', args.toX, args.toY);
      var dropped = !over;
      if (dropped) fire(onto, 'drop', args.toX, args.toY);
      fire(source, 'dragend', args.toX, args.toY);
      return { ok: true, dropped: dropped, note: dropped ? null : 'the target did not take the drop (no dragover handler called preventDefault)' };
    }
    if (verb === 'a.fill') {
      var el = target();
      el.scrollIntoView({ block: 'center', behavior: 'instant' });
      el.focus();
      var v = args.value;
      if (el.tagName === 'SELECT') {
        var want = [].concat(v).map(String);
        var found = 0;
        Array.prototype.forEach.call(el.options, function (o) {
          var hit = want.indexOf(o.value) >= 0 || want.indexOf(o.text.trim()) >= 0;
          if (el.multiple) o.selected = hit; else if (hit && !found) el.value = o.value;
          if (hit) found++;
        });
        if (!found) throw new Error('no option ' + v + ' — there are: ' + Array.prototype.map.call(el.options, function (o) { return o.text.trim(); }).slice(0, 30).join(' | '));
      } else if (el.type === 'checkbox' || el.type === 'radio') {
        var on = v === true || v === 'true' || v === 'on' || v === 1;
        if (el.checked !== on) el.click();
        return { ok: true, checked: el.checked };
      } else if (el.type === 'file') {
        throw new Error('a file field: use upload');
      } else if (el.isContentEditable) {
        el.textContent = String(v);
        el.dispatchEvent(new InputEvent('input', { bubbles: true, data: String(v), inputType: 'insertText' }));
        return { ok: true };
      } else {
        var proto = el.tagName === 'TEXTAREA' ? win(el).HTMLTextAreaElement.prototype : win(el).HTMLInputElement.prototype;
        var d = Object.getOwnPropertyDescriptor(proto, 'value');
        if (d && d.set) d.set.call(el, String(v)); else el.value = String(v);
        el.dispatchEvent(new Event('input', { bubbles: true }));
      }
      el.dispatchEvent(new Event('change', { bubbles: true }));
      return { ok: true };
    }
    if (verb === 'a.upload') {
      // Files into a file field, or dropped on a drop zone, as the page would
      // get them from the chooser or from a drag.
      var nxy = normXY(args.norm);
      var at = !hasLocator() && (nxy || (args.x != null && args.y != null));
      var px0 = nxy ? nxy[0] : Number(args.x), py0 = nxy ? nxy[1] : Number(args.y);
      var el = at ? hitAt(px0, py0) : target();
      if (!el) throw new Error('nothing at that point');
      var input = el.tagName === 'INPUT' && el.type === 'file' ? el : (el.querySelector && el.querySelector('input[type=file]'));
      var dt = new DataTransfer();
      (args.files || []).forEach(function (f) {
        var bin = atob(f.data), bytes = new Uint8Array(bin.length);
        for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
        dt.items.add(new File([bytes], f.name, { type: f.type || '', lastModified: Date.now() }));
      });
      if (!dt.files.length) throw new Error('upload needs files');
      if (input) {
        input.files = dt.files;
        input.dispatchEvent(new Event('input', { bubbles: true }));
        input.dispatchEvent(new Event('change', { bubbles: true }));
        return { ok: true, files: input.files.length, into: 'field' };
      }
      var r = box(el), px = at ? px0 : r.left + r.width / 2, py = at ? py0 : r.top + r.height / 2;
      ['dragenter', 'dragover', 'drop'].forEach(function (type) {
        el.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, clientX: px, clientY: py, dataTransfer: dt }));
      });
      return { ok: true, files: dt.files.length, into: 'drop' };
    }
    if (verb === 'a.scroll') {
      var dx = Number(args.dx || 0), dy = Number(args.dy || 0);
      function scroller(n) {
        while (n && n !== document.body && n !== document.documentElement) {
          var st = win(n).getComputedStyle(n);
          if ((n.scrollHeight > n.clientHeight + 1 && /(auto|scroll|overlay)/.test(st.overflowY)) || (n.scrollWidth > n.clientWidth + 1 && /(auto|scroll|overlay)/.test(st.overflowX))) return n;
          n = n.parentElement || (win(n).frameElement);
        }
        return null;
      }
      var nxy = normXY(args.norm);
      var at = hasLocator() ? target() : (nxy ? hitAt(nxy[0], nxy[1]) : (args.x != null && args.y != null ? hitAt(Number(args.x), Number(args.y)) : null));
      if (at && !dx && !dy) { at.scrollIntoView({ block: 'center', behavior: 'instant' }); return { ok: true, scrolled: 'into view' }; }
      var s = at ? scroller(at) : null;
      (s || (at ? win(at) : window)).scrollBy({ left: dx, top: dy, behavior: 'instant' });
      return s ? { ok: true, scrolled: 'inside ' + s.tagName.toLowerCase(), top: Math.round(s.scrollTop), of: s.scrollHeight - s.clientHeight }
               : { ok: true, scrollY: Math.round(scrollY), of: Math.max(0, document.documentElement.scrollHeight - innerHeight) };
    }
    throw new Error('unknown verb ' + verb);
    """#
}

extension Agent {
    /// When each tab an agent works in is left to rest (see Bench.engage).
    static var resting: [Tab.ID: DispatchWorkItem] = [:]
    /// Window currently engaged for each tab so repeated `engage` calls skip redundant notifications.
    static var engaged: [Tab.ID: ObjectIdentifier] = [:]

    struct Mark: Sendable { let ref: String; let rect: CGRect }
    struct Snapshot: Sendable { let base64: String; let width, height, left, top, pageWidth, pageHeight: Int; let density: Double }

    static func double(_ v: Any?) -> Double? { guard !(v is Bool), let d = (v as? NSNumber)?.doubleValue, d.isFinite else { return nil }; return d }
    static func int(_ v: Any?) -> Int? { guard !(v is Bool), let n = v as? NSNumber else { return nil }; return n.intValue }
    static func doubles(_ v: Any?) -> [Double]? { guard let a = v as? [Any] else { return nil }; let d = a.compactMap(double); return d.count == a.count ? d : nil }
    static func hasLocator(_ r: [String: Any]) -> Bool { r["ref"] != nil || r["selector"] != nil || r["match"] != nil || r["role"] != nil }
    static func stripFragment(_ u: URL) -> String { var c = URLComponents(url: u, resolvingAgainstBaseURL: true); c?.fragment = nil; return c?.string ?? u.absoluteString }
    static func urlMatches(_ current: String, pattern: String) -> Bool {
        guard pattern.contains("*") else { return current.contains(pattern) }
        return current.range(of: NSRegularExpression.escapedPattern(for: pattern).replacingOccurrences(of: "\\*", with: ".*"), options: .regularExpression) != nil
    }
    static func parseMarks(_ raw: Any?) -> [Mark] {
        (raw as? [[Any]] ?? []).compactMap { i in
            guard i.count >= 5, let r = i[0] as? String, let x = double(i[1]), let y = double(i[2]), let w = double(i[3]), let h = double(i[4]) else { return nil }
            return Mark(ref: r, rect: CGRect(x: x, y: y, width: w, height: h))
        }
    }

    /// Draws optional Set-of-Mark `[rN]` boxes + corner badges and encodes JPEG off-`@MainActor`.
    nonisolated static func encodeSnapshot(_ image: CGImage, width: Int, height: Int, quality: Double, marks: [Mark], cropOrigin: CGPoint, density: Double) -> String? {
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(bounds)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: bounds)
        if !marks.isEmpty {
            let colors = [
                CGColor(red: 0.90, green: 0.22, blue: 0.14, alpha: 1), CGColor(red: 0.08, green: 0.45, blue: 0.92, alpha: 1),
                CGColor(red: 0.07, green: 0.58, blue: 0.30, alpha: 1), CGColor(red: 0.78, green: 0.34, blue: 0.04, alpha: 1),
                CGColor(red: 0.55, green: 0.16, blue: 0.78, alpha: 1), CGColor(red: 0.04, green: 0.54, blue: 0.62, alpha: 1),
            ]
            let attrs: [CFString: Any] = [kCTFontAttributeName: CTFontCreateWithName("Helvetica-Bold" as CFString, 10.5, nil), kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)]
            let scale = CGFloat(density)
            for (i, mark) in marks.prefix(200).enumerated() {
                let mw = mark.rect.width * scale, mh = mark.rect.height * scale
                guard mw >= 2, mh >= 2 else { continue }
                let box = CGRect(x: (mark.rect.minX - cropOrigin.x) * scale, y: CGFloat(height) - (mark.rect.minY - cropOrigin.y) * scale - mh, width: mw, height: mh)
                guard box.intersects(bounds) else { continue }
                let color = colors[i % colors.count]
                ctx.setStrokeColor(color); ctx.setLineWidth(1.5); ctx.stroke(box)
                let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, "[\(mark.ref)]" as CFString, attrs as CFDictionary)!)
                var ascent: CGFloat = 0, descent: CGFloat = 0
                let pw = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil)) + 6, ph = ascent + descent + 3
                let pill = CGRect(x: max(0, min(CGFloat(width) - pw, box.minX)), y: max(0, min(CGFloat(height) - ph, box.maxY - ph)), width: pw, height: ph)
                ctx.setFillColor(color); ctx.fill(pill)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: pill.minX + 3, y: pill.minY + 1.5 + descent)
                CTLineDraw(line, ctx)
            }
        }
        guard let rendered = ctx.makeImage(), let data = CFDataCreateMutable(nil, 0),
              let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, rendered, [kCGImageDestinationLossyCompressionQuality: max(0.1, min(1.0, quality))] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? (data as Data).base64EncodedString() : nil
    }

    /// WebKit told to take the page for visible whenever its window is up,
    /// whatever covers the window — or to go by that again. It looks again
    /// at the next word about the window, so one is given.
    static func visible(_ web: WKWebView, _ on: Bool) {
        let set = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard web.responds(to: set) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(web.method(for: set), to: Setter.self)(web, set, !on)
        if let window = web.window {
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
    }

    /// The places code could end with a statement whose value is the
    /// answer: split after each `;` or line from the end, the part after it
    /// taken as an expression — `const a = 1; a + 1` answers 2. Only splits
    /// whose last part could be an expression at all; whether it is, WebKit
    /// says by refusing the ones that aren't (see a.js).
    static func lastStatements(of code: String) -> [(String, String)] {
        let words: Set<String> = ["const", "let", "var", "if", "for", "while", "do", "switch", "try",
                                  "return", "throw", "function", "class", "import", "export", "break", "continue"]
        var found: [(String, String)] = []
        var text = code
        while let end = text.last, end == ";" || end.isWhitespace { text.removeLast() }
        var cut = text.endIndex
        while found.count < 24, let split = text[..<cut].lastIndex(where: { $0 == ";" || $0 == "\n" }) {
            cut = split
            let last = text[text.index(after: split)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !last.isEmpty, !last.hasPrefix("}"), !last.hasPrefix("//") else { continue }
            let first = last.prefix { $0.isLetter }
            guard !words.contains(String(first)) else { break }
            found.append((String(text[...split]), last))
        }
        return found
    }

    /// navigator.mediaDevices gone from the pages these preferences make.
    static func withoutCapture(_ preferences: WKPreferences) {
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        for name in ["_setMediaDevicesEnabled:", "_setMediaStreamEnabled:"] {
            let set = NSSelectorFromString(name)
            guard preferences.responds(to: set) else { continue }
            unsafeBitCast(preferences.method(for: set), to: Setter.self)(preferences, set, false)
        }
    }

    /// Frame aliases per tab — f1, f2 … by WebKit's frame id — so a ref read
    /// in a frame stays good for the frame's life.
    static var aliases: [Tab.ID: [UInt64: String]] = [:]

    /// f2.r7 → ("f2", "r7").
    static func far(_ ref: String) -> (alias: String, ref: String)? {
        let clean = ref.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        guard let dot = clean.firstIndex(of: "."), clean.hasPrefix("f") else { return nil }
        let alias = String(clean[..<dot]), local = String(clean[clean.index(after: dot)...])
        guard alias.dropFirst().allSatisfy(\.isNumber), local.hasPrefix("r") else { return nil }
        return (alias, local)
    }

    /// A property of WebKit's own, by name — asked first: a name a later
    /// WebKit dropped would otherwise throw where Swift can't catch it, and
    /// every read of every page would take the browser down with it.
    private static func kvc(_ object: Any?, _ key: String) -> Any? {
        guard let object = object as? NSObject, object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key)
    }

    private static func frameID(_ info: WKFrameInfo) -> UInt64? {
        (kvc(kvc(info, "_handle"), "frameID") as? NSNumber)?.uint64Value
    }

    /// The frames of the page from another site than the one they are in —
    /// what the page's own reading can't look into — with their aliases.
    static func farFrames(of tab: Tab, _ then: @escaping ([(alias: String, info: WKFrameInfo)]) -> Void) {
        let web = tab.web
        let list = NSSelectorFromString("_frames:")
        guard web.responds(to: list) else { then([]); return }
        let done: @convention(block) (AnyObject?) -> Void = { root in
            MainActor.assumeIsolated {
                var found: [(alias: String, info: WKFrameInfo)] = []
                @MainActor func origin(_ o: WKSecurityOrigin) -> String { "\(o.`protocol`)://\(o.host):\(o.port)" }
                @MainActor func walk(_ node: NSObject?, parent: String?) {
                    guard let info = kvc(node, "info") as? WKFrameInfo else { return }
                    let here = origin(info.securityOrigin)
                    if let parent, here != parent || here.hasPrefix("://"), let id = frameID(info) {
                        var known = aliases[tab.id] ?? [:]
                        let alias = known[id] ?? "f\(known.count + 1)"
                        known[id] = alias
                        aliases[tab.id] = known
                        found.append((alias, info))
                    }
                    for child in (kvc(node, "childFrames") as? [NSObject]) ?? [] { walk(child, parent: here) }
                }
                walk(root as? NSObject, parent: nil)
                then(found)
            }
        }
        web.perform(list, with: done)
    }

    /// The frame an alias names, if it is still in the page.
    static func frame(_ alias: String, of tab: Tab, _ then: @escaping (WKFrameInfo?) -> Void) {
        farFrames(of: tab) { frames in then(frames.first { $0.alias == alias }?.info) }
    }

    /// A rect in a frame's own coordinates, in the page's.
    static func onPage(_ rect: CGRect, from frame: WKFrameInfo, in web: WKWebView, _ then: @escaping (CGRect) -> Void) {
        let convert = NSSelectorFromString("_convertRect:fromFrame:toMainFrameCoordinates:")
        guard web.responds(to: convert) else { then(rect); return }
        typealias Convert = @convention(c) (AnyObject, Selector, CGRect, WKFrameInfo, @convention(block) (CGRect, NSError?) -> Void) -> Void
        let done: @convention(block) (CGRect, NSError?) -> Void = { place, _ in
            MainActor.assumeIsolated { then(place) }
        }
        unsafeBitCast(web.method(for: convert), to: Convert.self)(web, convert, rect, frame, done)
    }

    /// A line a frame read, with the frame's alias on its refs and its place
    /// moved into the page — off the page's screen, it says so.
    static func moved(_ line: String, to alias: String, by offset: CGPoint, within viewport: CGSize) -> String {
        var line = line.replacingOccurrences(of: #"\[(r\d+)\]"#, with: "[\(alias).$1]", options: .regularExpression)
        if let at = line.range(of: #" @(-?\d+),(-?\d+)$"#, options: .regularExpression) {
            let numbers = line[at].dropFirst(2).split(separator: ",").compactMap { Double($0) }
            if numbers.count == 2 {
                let x = numbers[0] + offset.x, y = numbers[1] + offset.y
                let inside = x >= 0 && y >= 0 && x <= viewport.width && y <= viewport.height
                line.replaceSubrange(at, with: inside ? " @\(Int(x.rounded())),\(Int(y.rounded()))" : " (offscreen)")
            }
        }
        return line
    }

    /// Once WebKit has handed the page every mouse event sent so far.
    static func afterMouse(_ web: WKWebView, _ then: @escaping @MainActor () -> Void) {
        let wait = NSSelectorFromString("_doAfterProcessingAllPendingMouseEvents:")
        guard web.responds(to: wait) else { then(); return }
        let done: @convention(block) () -> Void = { MainActor.assumeIsolated { then() } }
        web.perform(wait, with: done)
    }

    /// The object WebKit has the pointer's moves go to: the owner of one of
    /// the view's tracking areas that isn't the view.
    static func tracker(of web: WKWebView) -> NSObject? {
        web.trackingAreas.lazy.compactMap { $0.owner as? NSObject }.first {
            $0 !== web && $0.responds(to: #selector(NSResponder.mouseMoved(with:)))
        }
    }
}

// MARK: - a recording

extension Agent {
    struct GIFFailure: LocalizedError {
        let errorDescription: String?
    }

    /// Frames — a JPEG each, with what was done: a label, a click, a drag —
    /// into one looping GIF, no wider than 960 points. Returns its size.
    static func gif(_ frames: [[String: Any]], options: [String: Any], to file: URL) throws -> Int {
        let flag = { (key: String) in options[key] as? Bool ?? true }
        let pictures: [(CGImage, [String: Any])] = frames.compactMap { frame in
            guard let text = frame["jpeg"] as? String, let data = Data(base64Encoded: text),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return (image, frame)
        }
        guard let first = pictures.first?.0 else { throw GIFFailure(errorDescription: "no frame could be read") }
        let fit = min(1, 960 / CGFloat(first.width))
        let width = Int(CGFloat(first.width) * fit), height = Int(CGFloat(first.height) * fit)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let out = CGImageDestinationCreateWithURL(file as CFURL, UTType.gif.identifier as CFString, pictures.count, nil)
        else { throw GIFFailure(errorDescription: "no GIF writer") }
        CGImageDestinationSetProperties(out, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for (index, (image, frame)) in pictures.enumerated() {
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { continue }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            // The frame's own pixels to the page's: a frame may be smaller.
            let across = CGFloat(width) / CGFloat(frame["pageWidth"] as? Double ?? Double(image.width))
            let point = { (x: Double, y: Double) in CGPoint(x: CGFloat(x) * across, y: CGFloat(height) - CGFloat(y) * across) }
            let orange = CGColor(red: 0.96, green: 0.45, blue: 0.1, alpha: 1)
            if flag("showClickIndicators"), let click = frame["click"] as? [Double], click.count == 2 {
                let at = point(click[0], click[1])
                context.setFillColor(orange.copy(alpha: 0.3)!)
                context.fillEllipse(in: CGRect(x: at.x - 16, y: at.y - 16, width: 32, height: 32))
                context.setStrokeColor(orange)
                context.setLineWidth(3)
                context.strokeEllipse(in: CGRect(x: at.x - 16, y: at.y - 16, width: 32, height: 32))
            }
            if flag("showDragPaths"), let drag = frame["drag"] as? [Double], drag.count == 4 {
                let from = point(drag[0], drag[1]), to = point(drag[2], drag[3])
                context.setStrokeColor(CGColor(red: 0.9, green: 0.15, blue: 0.15, alpha: 1))
                context.setLineWidth(3)
                context.move(to: from); context.addLine(to: to); context.strokePath()
                let angle = atan2(to.y - from.y, to.x - from.x)
                for turn in [CGFloat.pi * 0.8, -CGFloat.pi * 0.8] {
                    context.move(to: to)
                    context.addLine(to: CGPoint(x: to.x + 14 * cos(angle + turn), y: to.y + 14 * sin(angle + turn)))
                }
                context.strokePath()
            }
            if flag("showActionLabels"), let label = frame["label"] as? String, !label.isEmpty {
                let text = NSAttributedString(string: String(label.prefix(80)), attributes: [
                    .font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white,
                ])
                let bounds = text.size()
                let plate = CGRect(x: 12, y: CGFloat(height) - 12 - bounds.height - 12, width: bounds.width + 20, height: bounds.height + 12)
                context.setFillColor(CGColor(gray: 0, alpha: 0.78))
                context.addPath(CGPath(roundedRect: plate, cornerWidth: 7, cornerHeight: 7, transform: nil))
                context.fillPath()
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                text.draw(at: NSPoint(x: plate.minX + 10, y: plate.minY + 6))
                NSGraphicsContext.restoreGraphicsState()
            }
            if flag("showProgressBar") {
                context.setFillColor(orange)
                context.fill(CGRect(x: 0, y: 0, width: CGFloat(width) * CGFloat(index + 1) / CGFloat(pictures.count), height: 5))
            }
            guard let drawn = context.makeImage() else { continue }
            let delay = index == pictures.count - 1 ? 1.6 : 0.9
            CGImageDestinationAddImage(out, drawn, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(out) else { throw GIFFailure(errorDescription: "the GIF writer failed") }
        return (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
    }
}
