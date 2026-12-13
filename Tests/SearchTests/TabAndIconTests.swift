import AppKit
import Foundation
import Testing
import WebKit
@testable import Search

@MainActor
struct TabAndIconTests {
    private static func makeTab() -> Tab {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        return Tab(shy: true, configuration: config)
    }

    private static func makePNGData() throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 8,
            pixelsHigh: 8,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 8, height: 8).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @Test func coverCaptureThrottlesAndRecoversFromTimeout() async throws {
        let base = max(1_000, CACurrentMediaTime())
        let first = try #require(Tab.beginCoverCapture(now: base, timeout: 0.05))
        // Overlapping captures are rejected while one is in flight.
        #expect(Tab.beginCoverCapture(now: base + 1, timeout: 0.05) == nil)
        #expect(Tab.finishCoverCapture(first))
        // Cooldown suppresses another capture within 0.25 s.
        #expect(Tab.beginCoverCapture(now: base + 0.1, timeout: 0.05) == nil)

        // Simulate a stalled WebKit snapshot whose completion never runs in time.
        let stalled = try #require(Tab.beginCoverCapture(now: base + 0.3, timeout: 0.05))
        try await Task.sleep(for: .milliseconds(90))

        // After the timeout expires, a new capture can proceed and the late
        // completion from the stalled one must neither apply nor clear the lock.
        let replacement = try #require(Tab.beginCoverCapture(now: base + 1.0, timeout: 5))
        defer { _ = Tab.finishCoverCapture(replacement) }
        #expect(!Tab.finishCoverCapture(stalled))
        #expect(Tab.beginCoverCapture(now: base + 2.0, timeout: 5) == nil)
        #expect(Tab.finishCoverCapture(replacement))
    }

    @Test func siteChangeFiresOnlyOnHostOrSchemeAndClearsOnClose() throws {
        let tab = Self.makeTab()
        var changes = 0
        tab.onSiteChange = { _ in changes += 1 }

        tab.restore(url: try #require(URL(string: "https://example.org/one")), title: "One")
        #expect(changes == 1)

        // Path and query updates on the same host and scheme do not change grouping site.
        tab.restore(url: try #require(URL(string: "https://example.org/two?a=1")), title: "Two")
        #expect(changes == 1)

        tab.restore(url: try #require(URL(string: "http://example.org/two")), title: "HTTP")
        #expect(changes == 2)

        tab.restore(url: try #require(URL(string: "http://docs.example.org/two")), title: "Docs")
        #expect(changes == 3)

        tab.close()
        #expect(tab.onSiteChange == nil)
    }

    @Test func orderedPreservesPlacesAndGroupOrdering() {
        let g1 = TabGroup(site: "alpha.test", name: "Alpha")
        let g2 = TabGroup(site: "beta.test", name: "Beta")

        let free1 = Self.makeTab()
        let g2a = Self.makeTab()
        g2a.group = g2.id
        let kept = Self.makeTab()
        kept.kept = true
        let g1a = Self.makeTab()
        g1a.group = g1.id
        let essential = Self.makeTab()
        essential.pin = "E"
        let orphan = Self.makeTab()
        orphan.group = UUID()
        let g1b = Self.makeTab()
        g1b.group = g1.id

        let row = [free1, g2a, kept, g1a, essential, orphan, g1b]

        let groupedFirst = Browser.ordered(row, groups: [g1, g2], freeFirst: false)
        #expect(groupedFirst.map(\.id) == [essential.id, kept.id, g1a.id, g1b.id, g2a.id, free1.id, orphan.id])

        let freeFirst = Browser.ordered(row, groups: [g1, g2], freeFirst: true)
        #expect(freeFirst.map(\.id) == [essential.id, kept.id, free1.id, orphan.id, g1a.id, g1b.id, g2a.id])
    }

    @Test func faviconsCachePersistsAndReloadsAfterRelease() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("favicons-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let icons = Favicons(folder: dir)
        let host = "example.invalid"
        #expect(icons.cached(host) == nil)

        var arrivedHost: String?
        icons.arrived = { host, _ in arrivedHost = host }

        let png = try Self.makePNGData()
        await icons.adopt(png, for: host)
        #expect(arrivedHost == host)
        #expect(icons.cached(host) != nil)

        // Wait for the background disk write to complete.
        let file = dir.appendingPathComponent(host + ".png")
        for _ in 0..<40 where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(FileManager.default.fileExists(atPath: file.path))

        // Releasing memory + absent caches should allow reloading the saved icon from disk.
        icons.releaseCache()
        #expect(icons.cached(host) != nil)

        // A cached disk miss is cleared once the cache is released.
        let laterHost = "later.invalid"
        #expect(icons.cached(laterHost) == nil)
        try png.write(to: dir.appendingPathComponent(laterHost + ".png"), options: .atomic)
        #expect(icons.cached(laterHost) == nil)
        icons.releaseCache()
        #expect(icons.cached(laterHost) != nil)
    }
}
