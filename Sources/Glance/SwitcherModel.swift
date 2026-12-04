import AppKit
import Observation

/// State of the corner close / quit button on a hovered tile.
struct TileButtonState: Equatable {
    let hot: Bool
    let quit: Bool
}

/// Per-tile observable state so selection, hover, thumbnail and profile updates
/// invalidate only the 1–2 affected `TileView`s rather than the entire grid.
@MainActor
@Observable
final class TileModel: Identifiable {
    let id: CGWindowID
    var window: WindowInfo
    var image: CGImage?
    var profile: String?
    var frame: CGRect
    var thumbSize: CGSize
    var badgeSize: CGFloat
    var titleHeight: CGFloat
    var iconsOnly: Bool
    var selected: Bool
    var button: TileButtonState?

    init(window: WindowInfo, image: CGImage?, profile: String?, frame: CGRect,
         layout: SwitcherLayout, selected: Bool, button: TileButtonState?) {
        self.id = window.id
        self.window = window
        self.image = image
        self.profile = profile
        self.frame = frame
        self.thumbSize = layout.thumbSize
        self.badgeSize = layout.badgeIconSize
        self.titleHeight = layout.titleHeight
        self.iconsOnly = layout.iconsOnly
        self.selected = selected
        self.button = button
    }
}

@MainActor
@Observable
final class SwitcherModel {
    private(set) var tiles: [TileModel] = []
    private(set) var layout = SwitcherLayout.empty

    @ObservationIgnored private var tileByID: [CGWindowID: TileModel] = [:]
    @ObservationIgnored private(set) var selected = 0
    @ObservationIgnored private(set) var hovered: Int?
    @ObservationIgnored private(set) var buttonHot = false
    @ObservationIgnored private(set) var quitMode = false

    /// Populates the grid for a new panel presentation (replaces any prior tiles).
    func load(windows: [WindowInfo], thumbnails: [CGWindowID: CGImage],
              browserProfiles: [CGWindowID: String], layout: SwitcherLayout,
              selected: Int, quitMode: Bool) {
        self.layout = layout
        self.selected = selected
        self.hovered = nil
        self.buttonHot = false
        self.quitMode = quitMode

        var newTiles: [TileModel] = []
        newTiles.reserveCapacity(windows.count)
        var newByID: [CGWindowID: TileModel] = [:]
        newByID.reserveCapacity(windows.count)

        for (index, window) in windows.enumerated() {
            guard let frame = layout.tileFrame(at: index) else { continue }
            let tile = TileModel(
                window: window,
                image: thumbnails[window.id],
                profile: browserProfiles[window.id],
                frame: frame,
                layout: layout,
                selected: index == selected,
                button: nil
            )
            newTiles.append(tile)
            newByID[window.id] = tile
        }
        self.tiles = newTiles
        self.tileByID = newByID
    }

    /// Updates visible tiles in place (e.g. after closing a window or restoring one),
    /// reusing existing `TileModel` instances so SwiftUI animates positions smoothly.
    func updateTiles(windows: [WindowInfo], thumbnails: [CGWindowID: CGImage],
                     browserProfiles: [CGWindowID: String], layout: SwitcherLayout,
                     selected: Int) {
        self.layout = layout
        self.selected = selected
        self.hovered = nil
        self.buttonHot = false

        var newTiles: [TileModel] = []
        newTiles.reserveCapacity(windows.count)
        var newByID: [CGWindowID: TileModel] = [:]
        newByID.reserveCapacity(windows.count)

        for (index, window) in windows.enumerated() {
            guard let frame = layout.tileFrame(at: index) else { continue }
            let isSelected = index == selected
            if let existing = tileByID[window.id] {
                if existing.window != window { existing.window = window }
                if existing.frame != frame { existing.frame = frame }
                if existing.thumbSize != layout.thumbSize { existing.thumbSize = layout.thumbSize }
                if existing.badgeSize != layout.badgeIconSize { existing.badgeSize = layout.badgeIconSize }
                if existing.titleHeight != layout.titleHeight { existing.titleHeight = layout.titleHeight }
                if existing.iconsOnly != layout.iconsOnly { existing.iconsOnly = layout.iconsOnly }
                if existing.selected != isSelected { existing.selected = isSelected }
                if existing.button != nil { existing.button = nil }
                newTiles.append(existing)
                newByID[window.id] = existing
            } else {
                let tile = TileModel(
                    window: window,
                    image: thumbnails[window.id],
                    profile: browserProfiles[window.id],
                    frame: frame,
                    layout: layout,
                    selected: isSelected,
                    button: nil
                )
                newTiles.append(tile)
                newByID[window.id] = tile
            }
        }
        self.tiles = newTiles
        self.tileByID = newByID
    }

    func setSelected(_ newIndex: Int) {
        guard newIndex != selected else { return }
        if tiles.indices.contains(selected) { tiles[selected].selected = false }
        selected = newIndex
        if tiles.indices.contains(newIndex) { tiles[newIndex].selected = true }
    }

    func setHover(_ newHovered: Int?, buttonHot newHot: Bool) {
        guard hovered != newHovered || buttonHot != newHot else { return }
        let oldHovered = hovered
        hovered = newHovered
        buttonHot = newHot
        if let oldHovered, oldHovered != newHovered, tiles.indices.contains(oldHovered) {
            tiles[oldHovered].button = nil
        }
        if let newHovered, tiles.indices.contains(newHovered) {
            let tile = tiles[newHovered]
            let state = TileButtonState(hot: newHot, quit: quitMode || tile.window.isApp)
            if tile.button != state { tile.button = state }
        }
    }

    func setQuitMode(_ newQuitMode: Bool) {
        guard quitMode != newQuitMode else { return }
        quitMode = newQuitMode
        if let hovered, tiles.indices.contains(hovered) {
            let tile = tiles[hovered]
            let state = TileButtonState(hot: buttonHot, quit: newQuitMode || tile.window.isApp)
            if tile.button != state { tile.button = state }
        }
    }

    func setThumbnail(_ image: CGImage, for id: CGWindowID) {
        guard let tile = tileByID[id] else { return }
        tile.image = image
    }

    func setProfile(_ name: String?, for id: CGWindowID) {
        guard let tile = tileByID[id], tile.profile != name else { return }
        tile.profile = name
    }

    func clearHover() {
        setHover(nil, buttonHot: false)
    }

    func reset() {
        clearHover()
        quitMode = false
    }
}

/// What the pointer is over.
enum SwitcherHit: Equatable {
    case tile(Int)
    /// The close / quit button in the tile's top-right corner.
    case button(Int)

    var index: Int {
        switch self { case .tile(let i), .button(let i): i }
    }
}

/// All geometry is computed up front so the panel can be sized and placed in one
/// shot (no SwiftUI layout round-trips), and mouse hit-testing is plain math.
struct SwitcherLayout: Equatable {
    static let padding: CGFloat = 14
    static let spacing: CGFloat = 6
    static let tileInset: CGFloat = 10
    static let defaultTitleHeight: CGFloat = 26

    var thumbSize: CGSize
    /// Height of the title row under each thumbnail; 0 when titles are hidden.
    var titleHeight: CGFloat = defaultTitleHeight
    /// App icons instead of window thumbnails; `thumbSize.height` is the icon size.
    var iconsOnly = false
    /// Multiplier for the app icon badge on thumbnails (`Settings.AppIconSize.scale`).
    var badgeScale: CGFloat = 1
    var columns: Int
    var rows: Int
    var count: Int

    static let empty = SwitcherLayout(thumbSize: .zero, columns: 1, rows: 0, count: 0)

    var itemSize: CGSize {
        CGSize(width: thumbSize.width + Self.tileInset * 2,
               height: thumbSize.height + Self.tileInset * 2 + titleHeight)
    }

    var panelSize: CGSize {
        let item = itemSize
        return CGSize(
            width: CGFloat(columns) * item.width + CGFloat(columns - 1) * Self.spacing + Self.padding * 2,
            height: CGFloat(rows) * item.height + CGFloat(max(rows - 1, 0)) * Self.spacing + Self.padding * 2
        )
    }

    func itemsInRow(_ row: Int) -> Int { min(columns, count - row * columns) }

    /// Fits `count` tiles into `bounds`, shrinking thumbnails only when needed.
    static func make(count: Int, in bounds: CGSize,
                     thumbWidth: CGFloat = 232, showTitles: Bool = true,
                     iconsOnly: Bool = false) -> SwitcherLayout {
        let maxW = bounds.width * 0.9, maxH = bounds.height * 0.85
        // Thumbnails are 16:10; in icon mode the "thumb" is a square-ish icon area.
        let aspect: CGFloat = iconsOnly ? 0.6 : 0.625
        let minWidth: CGFloat = iconsOnly ? 56 : 96
        var thumbW = thumbWidth
        while true {
            let thumb = CGSize(width: thumbW, height: (thumbW * aspect).rounded())
            var layout = SwitcherLayout(thumbSize: thumb, titleHeight: showTitles ? defaultTitleHeight : 0,
                                        iconsOnly: iconsOnly, columns: 1, rows: 1, count: count)
            let item = layout.itemSize
            let fitCols = Int((maxW - padding * 2 + spacing) / (item.width + spacing))
            let cols = max(1, min(count, fitCols))
            let rows = Int((Double(count) / Double(cols)).rounded(.up))
            // Rebalance so the last row isn't nearly empty.
            layout.columns = Int((Double(count) / Double(rows)).rounded(.up))
            layout.rows = rows
            if layout.panelSize.height <= maxH || thumbW <= minWidth { return layout }
            thumbW = (thumbW * 0.88).rounded()
        }
    }

    /// Side of the app icon badge on a thumbnail: about 14% of its width, kept
    /// within 22–32 pt, then scaled by the user's icon size choice.
    var badgeIconSize: CGFloat {
        (max(22, min(32, thumbSize.width * 0.14)) * badgeScale).rounded()
    }

    static let buttonSize: CGFloat = 20
    /// Distance from the tile's top and right edges to the button.
    static let buttonInset: CGFloat = 4

    /// The tile's rectangle in panel coordinates (top-left origin).
    func tileFrame(at index: Int) -> CGRect? {
        guard index >= 0, index < count else { return nil }
        let item = itemSize
        let row = index / columns, col = index % columns
        let n = itemsInRow(row)
        let rowWidth = CGFloat(n) * item.width + CGFloat(n - 1) * Self.spacing
        let x = (panelSize.width - rowWidth) / 2 + CGFloat(col) * (item.width + Self.spacing)
        let y = Self.padding + CGFloat(row) * (item.height + Self.spacing)
        return CGRect(x: x, y: y, width: item.width, height: item.height)
    }

    /// The close / quit button's rectangle: the tile's top-right corner.
    func buttonFrame(at index: Int) -> CGRect? {
        guard let tile = tileFrame(at: index) else { return nil }
        return CGRect(x: tile.maxX - Self.buttonInset - Self.buttonSize, y: tile.minY + Self.buttonInset,
                      width: Self.buttonSize, height: Self.buttonSize)
    }

    /// The tile, or its button, under `point` (top-left origin). The button's hit
    /// area is a little larger than it looks, so it's easy to hit.
    func hit(at point: CGPoint) -> SwitcherHit? {
        guard let index = index(at: point) else { return nil }
        if let button = buttonFrame(at: index), button.insetBy(dx: -3, dy: -3).contains(point) {
            return .button(index)
        }
        return .tile(index)
    }

    /// Index of the tile under `point` (top-left origin), if any.
    func index(at point: CGPoint) -> Int? {
        let item = itemSize
        let y = point.y - Self.padding
        guard y >= 0 else { return nil }
        let row = Int(y / (item.height + Self.spacing))
        guard row < rows, y - CGFloat(row) * (item.height + Self.spacing) <= item.height else { return nil }
        let n = itemsInRow(row)
        let rowWidth = CGFloat(n) * item.width + CGFloat(n - 1) * Self.spacing
        let x = point.x - (panelSize.width - rowWidth) / 2
        guard x >= 0 else { return nil }
        let col = Int(x / (item.width + Self.spacing))
        guard col < n, x - CGFloat(col) * (item.width + Self.spacing) <= item.width else { return nil }
        return row * columns + col
    }
}
