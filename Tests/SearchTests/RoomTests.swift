import AppKit
import Testing
import WebKit
@testable import Search

@MainActor
struct RoomTests {
    /// Until WebKit says so, or two seconds are up.
    private static func eventually(_ holds: () async throws -> Bool) async rethrows -> Bool {
        for _ in 0..<100 {
            if try await holds() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// A page Claude left at a sign-in kept macOS's Secure Input on, and with
    /// it every other app's ⌥ shortcuts off, for as long as its room said it
    /// was key.
    @Test func passwordFieldInRoomLetsGoOfSecureInput() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let page = PageView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
        // Without the name it is asked by, the room can't know, and the rest
        // of this would pass on nothing.
        try #require(page.responds(to: NSSelectorFromString("_secureEventInputEnabledForTesting")))
        let room = Backstage.makeRoom(size: page.frame.size)
        defer { room.close() }
        room.contentView?.addSubview(page)
        room.makeFirstResponder(page)
        room.claimsKey = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: room)

        page.loadHTMLString("<input id=p type=password>", baseURL: nil)
        #expect(await Self.eventually { !page.isLoading })
        _ = try await page.evaluateJavaScript("p.focus(); true")
        // The page is told it is in use, as before.
        #expect(try await Self.eventually { try await page.evaluateJavaScript("document.hasFocus()") as? Bool == true })
        #expect(await Self.eventually { !Room.secures(page) })
        // And stays so once WebKit has caught up with the field.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!Room.secures(page))
        #expect(room.isKeyWindow)
        #expect(try await page.evaluateJavaScript("document.hasFocus()") as? Bool == true)
        #expect(try await page.evaluateJavaScript("document.activeElement.id") as? String == "p")
    }
}
