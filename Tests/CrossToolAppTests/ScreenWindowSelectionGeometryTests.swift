import CoreGraphics
import Testing
@testable import CrossToolApp

@Suite("Window selection geometry")
struct ScreenWindowSelectionGeometryTests {
    @Test("Quartz top-left rectangles map to AppKit bottom-left rectangles")
    func quartzToAppKit() {
        let rect = ScreenWindowSelectionGeometry.appKitRect(
            fromQuartzRect: CGRect(x: 100, y: 50, width: 400, height: 300),
            primaryScreenHeight: 1_000
        )
        #expect(rect == CGRect(x: 100, y: 650, width: 400, height: 300))

        // A display above the primary one has negative Quartz Y.
        let upper = ScreenWindowSelectionGeometry.appKitRect(
            fromQuartzRect: CGRect(x: 0, y: -800, width: 200, height: 100),
            primaryScreenHeight: 1_000
        )
        #expect(upper == CGRect(x: 0, y: 1_700, width: 200, height: 100))
    }

    @Test("Hit testing picks the front-most window containing the point")
    func frontmostHitTest() {
        let front = candidate(1, CGRect(x: 0, y: 0, width: 100, height: 100))
        let back = candidate(2, CGRect(x: 0, y: 0, width: 300, height: 300))
        let candidates = [front, back]

        #expect(ScreenWindowSelectionGeometry.frontmostCandidate(
            at: CGPoint(x: 50, y: 50), in: candidates
        ) == front)
        #expect(ScreenWindowSelectionGeometry.frontmostCandidate(
            at: CGPoint(x: 200, y: 200), in: candidates
        ) == back)
        #expect(ScreenWindowSelectionGeometry.frontmostCandidate(
            at: CGPoint(x: 500, y: 500), in: candidates
        ) == nil)
    }

    @Test("Windows are ordered by the Quartz front-to-back list")
    func frontToBackOrdering() {
        let ordered = ScreenWindowSelectionGeometry.frontToBack(
            [10, 20, 30, 40],
            quartzOrder: [30, 99, 10, 20]
        )
        #expect(ordered == [30, 10, 20, 40])
    }

    @Test("Labels omit empty or redundant titles")
    func labels() {
        #expect(candidate(1, .zero, app: "Safari", title: "Apple").label == "Safari — Apple")
        #expect(candidate(1, .zero, app: "Finder", title: "  ").label == "Finder")
        #expect(candidate(1, .zero, app: "Notes", title: "Notes").label == "Notes")
    }

    @Test("Multi-window clicks toggle on one display and restart on another")
    func multiWindowToggle() {
        let a = candidate(1, .zero, display: 1)
        let b = candidate(2, .zero, display: 1)
        let c = candidate(3, .zero, display: 2)

        var selection = ScreenWindowSelectionGeometry.toggledSelection([], clicking: a)
        selection = ScreenWindowSelectionGeometry.toggledSelection(selection, clicking: b)
        #expect(selection == [a, b])

        selection = ScreenWindowSelectionGeometry.toggledSelection(selection, clicking: a)
        #expect(selection == [b])

        selection = ScreenWindowSelectionGeometry.toggledSelection(selection, clicking: c)
        #expect(selection == [c])
    }

    @Test("Selected window union becomes a display-local crop rectangle")
    func displayLocalUnion() {
        let display = CGRect(x: 1_000, y: 0, width: 1_000, height: 800)
        let union = ScreenWindowSelectionGeometry.displayLocalUnion(
            of: [
                CGRect(x: 1_100, y: 100, width: 200, height: 100),
                CGRect(x: 1_500, y: 300, width: 600, height: 200)
            ],
            in: display
        )
        // The second window extends past the display's right edge.
        #expect(union == CGRect(x: 100, y: 100, width: 900, height: 400))

        #expect(ScreenWindowSelectionGeometry.displayLocalUnion(
            of: [CGRect(x: 0, y: 0, width: 10, height: 10)],
            in: display
        ) == nil)
    }

    private func candidate(
        _ windowID: CGWindowID,
        _ frame: CGRect,
        display: CGDirectDisplayID
    ) -> ScreenWindowSelectionCandidate {
        ScreenWindowSelectionCandidate(
            windowID: windowID,
            frameInScreen: frame,
            applicationName: "App",
            title: "",
            displayID: display
        )
    }

    private func candidate(
        _ windowID: CGWindowID,
        _ frame: CGRect,
        app: String = "App",
        title: String = ""
    ) -> ScreenWindowSelectionCandidate {
        ScreenWindowSelectionCandidate(
            windowID: windowID,
            frameInScreen: frame,
            applicationName: app,
            title: title
        )
    }
}
