import XCTest
@testable import Glance

final class SwitcherLayoutTests: XCTestCase {
    private let screen = CGSize(width: 1728, height: 1080)

    func testSingleWindowIsOneTile() {
        let layout = SwitcherLayout.make(count: 1, in: screen)
        XCTAssertEqual(layout.columns, 1)
        XCTAssertEqual(layout.rows, 1)
    }

    func testFewWindowsFitOnOneRow() {
        let layout = SwitcherLayout.make(count: 4, in: screen)
        XCTAssertEqual(layout.rows, 1)
        XCTAssertEqual(layout.columns, 4)
    }

    func testPanelAlwaysFitsScreen() {
        for count in 1...60 {
            let layout = SwitcherLayout.make(count: count, in: screen)
            XCTAssertGreaterThanOrEqual(layout.columns * layout.rows, count, "count \(count)")
            XCTAssertLessThanOrEqual(layout.panelSize.width, screen.width * 0.9, "count \(count)")
        }
    }

    func testRowsAreBalanced() {
        // 7 windows that wrap should not leave a single orphan on the last row.
        let layout = SwitcherLayout.make(count: 7, in: CGSize(width: 1280, height: 800))
        XCTAssertGreaterThan(layout.itemsInRow(layout.rows - 1), 1)
    }

    func testSettingsAffectTileSize() {
        let withTitles = SwitcherLayout.make(count: 3, in: screen, thumbWidth: 176, showTitles: true)
        let noTitles = SwitcherLayout.make(count: 3, in: screen, thumbWidth: 176, showTitles: false)
        XCTAssertEqual(withTitles.thumbSize.width, 176)
        XCTAssertEqual(noTitles.titleHeight, 0)
        XCTAssertEqual(withTitles.itemSize.height - noTitles.itemSize.height, SwitcherLayout.defaultTitleHeight)
    }

    func testIconModeUsesCompactTiles() {
        let icons = SwitcherLayout.make(count: 6, in: screen, thumbWidth: 104, iconsOnly: true)
        let thumbs = SwitcherLayout.make(count: 6, in: screen)
        XCTAssertTrue(icons.iconsOnly)
        XCTAssertEqual(icons.thumbSize.height, 62, "icon is 60% of the tile width")
        XCTAssertLessThan(icons.itemSize.width, thumbs.itemSize.width)
        XCTAssertGreaterThanOrEqual(icons.columns, thumbs.columns, "more icons fit per row")
    }

    func testHitTestingMatchesTiles() {
        let layout = SwitcherLayout.make(count: 5, in: screen)
        let item = layout.itemSize
        let p = SwitcherLayout.padding, s = SwitcherLayout.spacing
        let rowWidth = CGFloat(layout.itemsInRow(0)) * item.width + CGFloat(layout.itemsInRow(0) - 1) * s
        let startX = (layout.panelSize.width - rowWidth) / 2

        XCTAssertEqual(layout.index(at: CGPoint(x: startX + item.width / 2, y: p + item.height / 2)), 0)
        XCTAssertEqual(layout.index(at: CGPoint(x: startX + item.width * 1.5 + s, y: p + 10)), 1)
        XCTAssertNil(layout.index(at: CGPoint(x: 2, y: 2)), "padding is not a tile")
        XCTAssertNil(layout.index(at: CGPoint(x: startX + item.width + s / 2, y: p + 10)), "gap is not a tile")
    }

    func testTileFramesMatchHitTesting() {
        let layout = SwitcherLayout.make(count: 7, in: CGSize(width: 1280, height: 800))
        for i in 0..<layout.count {
            let frame = try! XCTUnwrap(layout.tileFrame(at: i))
            XCTAssertEqual(layout.index(at: CGPoint(x: frame.midX, y: frame.midY)), i, "tile \(i)")
        }
        XCTAssertNil(layout.tileFrame(at: layout.count))
    }

    func testButtonSitsInTileTopRightCorner() {
        let layout = SwitcherLayout.make(count: 3, in: screen)
        let tile = try! XCTUnwrap(layout.tileFrame(at: 1))
        let button = try! XCTUnwrap(layout.buttonFrame(at: 1))
        XCTAssertTrue(tile.contains(button))
        XCTAssertEqual(tile.maxX - button.maxX, SwitcherLayout.buttonInset)
        XCTAssertEqual(button.minY - tile.minY, SwitcherLayout.buttonInset)
    }

    func testHitDistinguishesButtonFromTile() {
        let layout = SwitcherLayout.make(count: 3, in: screen)
        let tile = try! XCTUnwrap(layout.tileFrame(at: 2))
        let button = try! XCTUnwrap(layout.buttonFrame(at: 2))
        XCTAssertEqual(layout.hit(at: CGPoint(x: button.midX, y: button.midY)), .button(2))
        XCTAssertEqual(layout.hit(at: CGPoint(x: button.minX - 2, y: button.midY)), .button(2), "slightly forgiving")
        XCTAssertEqual(layout.hit(at: CGPoint(x: tile.midX, y: tile.midY)), .tile(2))
        XCTAssertEqual(layout.hit(at: CGPoint(x: tile.minX + 5, y: tile.minY + 5)), .tile(2), "top-left is the tile")
        XCTAssertNil(layout.hit(at: CGPoint(x: 1, y: 1)))
    }

    func testBadgeIconSizeScalesAndKeepsMediumDefault() {
        var layout = SwitcherLayout.make(count: 3, in: CGSize(width: 1920, height: 1080))
        let medium = layout.badgeIconSize
        XCTAssertEqual(medium, 32)  // 232 * 0.14 clamps to 32, as before the setting
        layout.badgeScale = 0.75
        XCTAssertLessThan(layout.badgeIconSize, medium)
        layout.badgeScale = 1.4
        XCTAssertGreaterThan(layout.badgeIconSize, medium)
    }

    @MainActor
    func testSwitcherModelUpdatesTilesInPlaceAndPreservesIdentity() {
        let windows = [
            WindowInfo(id: 1, pid: 10, title: "One", appName: "A", bounds: .zero, icon: nil),
            WindowInfo(id: 2, pid: 10, title: "Two", appName: "A", bounds: .zero, icon: nil),
            WindowInfo(id: 3, pid: 20, title: "Three", appName: "B", bounds: .zero, icon: nil),
        ]
        let layout = SwitcherLayout.make(count: 3, in: screen)
        let model = SwitcherModel()
        model.load(windows: windows, thumbnails: [:], browserProfiles: [2: "Work"],
                   layout: layout, selected: 1, quitMode: false)

        XCTAssertEqual(model.tiles.map(\.selected), [false, true, false])
        XCTAssertEqual(model.tiles[1].profile, "Work")

        model.setSelected(2)
        XCTAssertEqual(model.tiles.map(\.selected), [false, false, true])

        model.setHover(0, buttonHot: true)
        XCTAssertEqual(model.tiles[0].button, TileButtonState(hot: true, quit: false))
        XCTAssertNil(model.tiles[1].button)

        model.setQuitMode(true)
        XCTAssertEqual(model.tiles[0].button, TileButtonState(hot: true, quit: true))

        let survivingTile = model.tiles[2]
        let reduced = [windows[0], windows[2]]
        let reducedLayout = SwitcherLayout.make(count: 2, in: screen)
        model.updateTiles(windows: reduced, thumbnails: [:], browserProfiles: [:],
                          layout: reducedLayout, selected: 1)
        XCTAssertEqual(model.tiles.map(\.id), [1, 3])
        XCTAssertTrue(model.tiles[1] === survivingTile, "surviving tiles keep identity for smooth position animation")
        XCTAssertEqual(model.tiles.map(\.selected), [false, true])
        XCTAssertNil(model.tiles[0].button)
    }
}
