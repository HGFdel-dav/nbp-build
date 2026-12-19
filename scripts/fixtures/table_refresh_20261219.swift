import Foundation

struct WidthState {
    /* ACTUAL_WIDTH_CHANGE */

    var last: CGFloat = 0

    mutating func consume(_ width: CGFloat, built: CGFloat = -1, views: Bool = false) -> Bool {
        Self.consumeAttachmentWidthChange(width, lastWidth: &last,
                                          attachmentWidth: built,
                                          hasAttachmentViews: views)
    }
}

@main
struct TableRefreshFixture {
    static func main() {
        var checks = 0
        func expect(_ condition: Bool, _ label: String) {
            guard condition else { fatalError("FAIL \(label)") }
            checks += 1
        }

        var alreadyBuilt = WidthState()
        expect(!alreadyBuilt.consume(358, built: 358, views: true), "first layout reuses UAV geometry")
        expect(alreadyBuilt.last == 358, "skipped refresh still consumes initial width")
        var redundant = 0
        for _ in 0..<159 {
            if alreadyBuilt.consume(358, built: 358, views: true) { redundant += 1 }
        }
        expect(redundant == 0, "159 unchanged layout passes do not dirty attachment caches")

        var independentView = WidthState()
        expect(!independentView.consume(358, built: 358, views: true), "new view uses its own successful UAV")
        expect(independentView.last == 358 && alreadyBuilt.last == 358, "state is instance-local")

        var missing = WidthState()
        expect(missing.consume(358, built: 358, views: false), "matching stale UAV never hides missing views")
        expect(missing.last == 358, "missing-view recovery consumes width before reentry")
        expect(!missing.consume(358), "reentrant same width is consumed once")

        var unavailable = WidthState()
        expect(!unavailable.consume(0), "zero width waits for layout")
        expect(unavailable.last == 0, "zero does not commit baseline")
        expect(unavailable.consume(358), "first usable width still performs recovery")

        var different = WidthState()
        expect(different.consume(358, built: 320, views: true), "initial UAV at different width rebuilds")
        expect(!different.consume(358, built: 358, views: true), "completed initial rebuild converges")
        expect(different.consume(748, built: 358, views: true), "portrait to landscape invalidates")
        expect(!different.consume(748, built: 748, views: true), "landscape reentry converges")
        expect(different.consume(358, built: 748, views: true), "rotation back invalidates stale portrait cache")
        expect(!different.consume(358, built: 358, views: true), "rotation back converges")
        expect(different.consume(748, built: 748, views: true), "later width change preserves original invalidation even after UAV")

        var narrow = WidthState()
        expect(narrow.consume(32), "no invented 100pt minimum")
        expect(narrow.consume(64), "narrow resize stays live")
        var wide = WidthState()
        expect(wide.consume(2500), "no invented 2000pt maximum")
        expect(wide.consume(3000), "large resize stays live")
        expect(wide.consume(2500), "large resize back invalidates")

        var jitter = WidthState()
        expect(!jitter.consume(358, built: 358.5, views: true), "existing half-point tolerance includes boundary")
        expect(!jitter.consume(358.49, built: 358, views: true), "subpoint jitter is ignored")
        expect(jitter.last == 358, "jitter does not move baseline each pass")
        expect(jitter.consume(358.51, built: 358, views: true), "accumulated real delta crosses tolerance")
        expect(!jitter.consume(358.6, built: 358.51, views: true), "new baseline converges")

        var invalid = WidthState()
        for width in [CGFloat.nan, .infinity, -.infinity, 0, -1] {
            expect(!invalid.consume(width), "nonfinite or nonpositive width rejected")
            expect(invalid.last == 0, "bad width does not poison baseline")
        }
        expect(invalid.consume(358), "usable width after invalid probes is accepted")
        for previous in [CGFloat.nan, .infinity, -.infinity, -1] {
            var recovering = WidthState(last: previous)
            expect(!recovering.consume(358, built: 358, views: true), "invalid previous width is uninitialized")
            expect(recovering.last == 358, "invalid previous width is replaced")
        }
        for built in [CGFloat.nan, .infinity, -.infinity, 0, -1] {
            var unknownUAV = WidthState()
            expect(unknownUAV.consume(358, built: built, views: true), "unknown UAV width cannot suppress refresh")
        }
        guard checks == 52 else { fatalError("FAIL fixture count: \(checks)") }
        print("TABLE_REFRESH_NATIVE_PASS checks=\(checks)")
    }
}
