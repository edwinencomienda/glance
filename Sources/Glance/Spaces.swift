import AppKit

/// Read-only Mission Control Space lookups via SkyLight. Every call returns `nil`
/// when the private symbols are unavailable, so callers can fall back to the
/// current Space only.
enum Spaces {
    private static let allSpacesMask: Int32 = 0x7
    /// Standard Mission Control window-list option: active windows assigned to
    /// the queried Spaces (excludes minimized windows and unmapped helpers).
    private static let spaceWindowsOption: UInt32 = 0x2

    private static let connection: Int32? = SkyLight.mainConnection.map { $0() }

    private static let fullScreenType = 4

    struct Layout {
        /// The Space currently shown on each display.
        var visible: Set<UInt64> = []
        /// Visible Spaces in display order.
        var visibleOrder: [UInt64] = []
        /// Every managed Space across all displays.
        var all: [UInt64] = []
        /// Spaces created by full-screen (or Split View) apps.
        var fullScreen: Set<UInt64> = []
    }

    static func layout() -> Layout? {
        guard let connection, let copy = SkyLight.copyManagedDisplaySpaces,
              let displays = copy(connection)?.takeRetainedValue() as? [[String: Any]] else { return nil }
        var layout = Layout()
        for display in displays {
            if let current = display["Current Space"] as? [String: Any],
               let id = (current["ManagedSpaceID"] as? NSNumber)?.uint64Value {
                if layout.visible.insert(id).inserted {
                    layout.visibleOrder.append(id)
                }
            }
            for space in display["Spaces"] as? [[String: Any]] ?? [] {
                guard let id = (space["ManagedSpaceID"] as? NSNumber)?.uint64Value else { continue }
                layout.all.append(id)
                if (space["type"] as? NSNumber)?.intValue == fullScreenType {
                    layout.fullScreen.insert(id)
                }
            }
        }
        return layout.visible.isEmpty ? nil : layout
    }

    /// Window IDs assigned to `spaceIDs` in front-to-back WindowServer z-order,
    /// or `nil` if the private symbol is unavailable.
    static func windows(on spaceIDs: [UInt64]) -> [CGWindowID]? {
        guard let connection, let copy = SkyLight.copyWindowsWithOptionsAndTags else { return nil }
        guard !spaceIDs.isEmpty else { return [] }
        let spacesCF = spaceIDs.map { NSNumber(value: $0) } as CFArray
        var setTags: Int64 = 0
        var clearTags: Int64 = 0
        guard let raw = copy(connection, 0, spacesCF, spaceWindowsOption, &setTags, &clearTags)?.takeRetainedValue()
        else { return nil }
        let count = CFArrayGetCount(raw)
        var result: [CGWindowID] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            let ptr = CFArrayGetValueAtIndex(raw, i)
            var wid: Int64 = 0
            if CFNumberGetValue(unsafeBitCast(ptr, to: CFNumber.self), .sInt64Type, &wid),
               wid > 0, wid <= Int64(UInt32.max) {
                result.append(CGWindowID(wid))
            }
        }
        return result
    }

    /// Spaces a window belongs to. Empty for helper windows, minimized windows
    /// and inactive native tabs; `nil` if the lookup is unavailable.
    static func of(_ window: CGWindowID) -> [UInt64]? {
        guard let connection, let copy = SkyLight.copySpacesForWindows,
              let spaces = copy(connection, allSpacesMask, [window] as CFArray)?.takeRetainedValue() as? [NSNumber]
        else { return nil }
        return spaces.map(\.uint64Value)
    }
}
