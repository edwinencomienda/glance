import AppKit

struct WindowInfo: Identifiable, Equatable {
    let id: CGWindowID
    let pid: pid_t
    let title: String
    let appName: String
    let bounds: CGRect
    let icon: NSImage?
    /// A running app with nothing to list: it's hidden (⌘H), or all its windows
    /// are minimized or closed. Choosing it brings the app back.
    var isApp = false

    static func == (a: WindowInfo, b: WindowInfo) -> Bool { a.id == b.id && a.title == b.title }

    /// Window ids are small counters, so the top bit keeps app tiles' ids apart.
    static func appID(_ pid: pid_t) -> CGWindowID { 0x8000_0000 | CGWindowID(truncatingIfNeeded: pid) }
}

enum WindowList {
    private static var iconCache: [pid_t: NSImage] = [:]

    // Unretained raw pointers to CoreGraphics global CFString keys (zero bridging).
    private static let keyLayer = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
    private static let keyOwnerPID = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
    private static let keyNumber = Unmanaged.passUnretained(kCGWindowNumber).toOpaque()
    private static let keyAlpha = Unmanaged.passUnretained(kCGWindowAlpha).toOpaque()
    private static let keyBounds = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
    private static let keyName = Unmanaged.passUnretained(kCGWindowName).toOpaque()
    private static let keyOwnerName = Unmanaged.passUnretained(kCGWindowOwnerName).toOpaque()
    private static let keyIsOnscreen = Unmanaged.passUnretained(kCGWindowIsOnscreen).toOpaque()

    /// Switchable windows on every Space, as two lists: windows on the visible
    /// Spaces (front-to-back z-order) and windows on other Spaces, including
    /// full-screen ones.
    ///
    /// Fast path: asks SkyLight for the window IDs on the managed Spaces, then
    /// fetches descriptions for only those windows via public
    /// `CGWindowListCreateDescriptionFromArray` (~0.8 ms instead of ~50 ms for
    /// `.optionAll` over thousands of system/helper windows). Falls back to
    /// `CGWindowListCopyWindowInfo` if SkyLight symbols are missing.
    ///
    /// `apps` (when `includeApps`) has one tile per regular app with no window on
    /// any Space: hidden apps (their windows aren't listed) and apps whose windows
    /// are all minimized or closed, which the window server alone can't tell apart.
    static func current(includeOtherSpaces: Bool = true, includeApps: Bool = false,
                        excluding excluded: Set<String> = []) -> (current: [WindowInfo], others: [WindowInfo], apps: [WindowInfo]) {
        // One lookup table instead of an NSRunningApplication per window owner.
        var apps: [pid_t: NSRunningApplication] = [:]
        let running = NSWorkspace.shared.runningApplications
        apps.reserveCapacity(running.count)
        for app in running where app.activationPolicy == .regular {
            if let bundleID = app.bundleIdentifier, excluded.contains(bundleID) { continue }
            apps[app.processIdentifier] = app
        }
        if iconCache.count > apps.count {
            iconCache = iconCache.filter { apps[$0.key] != nil }
        }

        let spaceLayout = Spaces.layout()
        if let spaceLayout,
           let fast = fastCurrent(spaceLayout: spaceLayout,
                                  includeOtherSpaces: includeOtherSpaces,
                                  includeApps: includeApps,
                                  apps: apps) {
            return fast
        }
        return fallbackCurrent(spaceLayout: spaceLayout,
                               includeOtherSpaces: includeOtherSpaces,
                               includeApps: includeApps,
                               apps: apps)
    }

    /// Space-scoped fast path: fetches descriptions ONLY for windows assigned to
    /// managed Spaces, preserving front-to-back z-order for visible Spaces.
    private static func fastCurrent(
        spaceLayout: Spaces.Layout,
        includeOtherSpaces: Bool,
        includeApps: Bool,
        apps: [pid_t: NSRunningApplication]
    ) -> (current: [WindowInfo], others: [WindowInfo], apps: [WindowInfo])? {
        guard let visibleIDs = Spaces.windows(on: spaceLayout.visibleOrder) else { return nil }

        var orderedIDs: [CGWindowID] = []
        orderedIDs.reserveCapacity(visibleIDs.count * 2)
        var seen: Set<CGWindowID> = []
        seen.reserveCapacity(visibleIDs.count * 2)
        var zIndex: [CGWindowID: Int] = [:]
        zIndex.reserveCapacity(visibleIDs.count)

        for id in visibleIDs where seen.insert(id).inserted {
            zIndex[id] = orderedIDs.count
            orderedIDs.append(id)
        }

        var fullScreenSpaceOf: [CGWindowID: UInt64] = [:]
        // Only query individual visible full-screen Spaces if a display is currently full-screen.
        if !spaceLayout.visible.isDisjoint(with: spaceLayout.fullScreen) {
            for sid in spaceLayout.visibleOrder where spaceLayout.fullScreen.contains(sid) {
                if let ids = Spaces.windows(on: [sid]) {
                    for id in ids where fullScreenSpaceOf[id] == nil { fullScreenSpaceOf[id] = sid }
                }
            }
        }

        if includeOtherSpaces || includeApps {
            var otherNormal: [UInt64] = []
            var otherFullScreen: [UInt64] = []
            for sid in spaceLayout.all where !spaceLayout.visible.contains(sid) {
                if spaceLayout.fullScreen.contains(sid) {
                    otherFullScreen.append(sid)
                } else {
                    otherNormal.append(sid)
                }
            }
            if !otherNormal.isEmpty {
                guard let ids = Spaces.windows(on: otherNormal) else { return nil }
                for id in ids where seen.insert(id).inserted { orderedIDs.append(id) }
            }
            for sid in otherFullScreen {
                guard let ids = Spaces.windows(on: [sid]) else { return nil }
                for id in ids {
                    if fullScreenSpaceOf[id] == nil { fullScreenSpaceOf[id] = sid }
                    if seen.insert(id).inserted { orderedIDs.append(id) }
                }
            }
        }

        guard !orderedIDs.isEmpty else {
            return finalize(current: [], others: [], fullScreenSpaceOf: [:],
                            titledFrames: [:], untitled: [], zIndex: [:],
                            withWindows: [], apps: apps, includeApps: includeApps)
        }

        var idPointers = orderedIDs.map { UnsafeRawPointer(bitPattern: Int($0)) }
        let cfIDs: CFArray? = idPointers.withUnsafeMutableBufferPointer { buf in
            CFArrayCreate(kCFAllocatorDefault, buf.baseAddress, buf.count, nil)
        }
        guard let cfIDs, let raw = CGWindowListCreateDescriptionFromArray(cfIDs) else { return nil }

        var current: [WindowInfo] = [], others: [WindowInfo] = []
        var titledFrames: [pid_t: [CGRect]] = [:]
        var untitled: Set<CGWindowID> = []
        var withWindows: Set<pid_t> = []

        let count = CFArrayGetCount(raw)
        for i in 0..<count {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(raw, i), to: CFDictionary.self)
            guard cfInt(dict, keyLayer) == 0,
                  let pid = cfPID(dict, keyOwnerPID),
                  let app = apps[pid],
                  !app.isHidden,
                  let id = cfWindowID(dict, keyNumber),
                  (cfDouble(dict, keyAlpha) ?? 1) > 0.01,
                  let bounds = cfBounds(dict, keyBounds)
            else { continue }

            let windowName = cfNonEmptyString(dict, keyName)
            guard Self.isSwitchableSize(bounds.size, titled: windowName != nil) else { continue }

            let onScreen = cfBool(dict, keyIsOnscreen) ?? false
            let isCurrent = zIndex[id] != nil
            if !isCurrent || onScreen { withWindows.insert(pid) }
            if !isCurrent && !includeOtherSpaces { continue }
            if isCurrent && !onScreen { continue }

            let appName = app.localizedName ?? cfString(dict, keyOwnerName) ?? ""
            if windowName == nil { untitled.insert(id) } else { titledFrames[pid, default: []].append(bounds) }
            let window = WindowInfo(id: id, pid: pid, title: windowName ?? appName, appName: appName,
                                    bounds: bounds, icon: icon(for: app))
            if isCurrent { current.append(window) } else { others.append(window) }
        }

        return finalize(current: current, others: others, fullScreenSpaceOf: fullScreenSpaceOf,
                        titledFrames: titledFrames, untitled: untitled, zIndex: zIndex,
                        withWindows: withWindows, apps: apps, includeApps: includeApps)
    }

    /// Public fallback when SkyLight Space-window listing is unavailable.
    private static func fallbackCurrent(
        spaceLayout: Spaces.Layout?,
        includeOtherSpaces: Bool,
        includeApps: Bool,
        apps: [pid_t: NSRunningApplication]
    ) -> (current: [WindowInfo], others: [WindowInfo], apps: [WindowInfo]) {
        // When we only need the current Space and don't need cross-Space app detection,
        // a single `.optionOnScreenOnly` call suffices (~0.4 ms instead of ~50 ms).
        let needAll = spaceLayout != nil && (includeOtherSpaces || includeApps)
        let options: CGWindowListOption = needAll
            ? [.optionAll, .excludeDesktopElements]
            : [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) else { return ([], [], []) }

        var zIndex: [CGWindowID: Int] = [:]
        if needAll {
            if let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) {
                let n = CFArrayGetCount(onScreen)
                zIndex.reserveCapacity(n)
                for index in 0..<n {
                    let dict = unsafeBitCast(CFArrayGetValueAtIndex(onScreen, index), to: CFDictionary.self)
                    if let id = cfWindowID(dict, keyNumber) { zIndex[id] = index }
                }
            }
        }

        var current: [WindowInfo] = [], others: [WindowInfo] = []
        var fullScreenSpaceOf: [CGWindowID: UInt64] = [:]
        var titledFrames: [pid_t: [CGRect]] = [:]
        var untitled: Set<CGWindowID> = []
        var withWindows: Set<pid_t> = []

        let count = CFArrayGetCount(raw)
        for i in 0..<count {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(raw, i), to: CFDictionary.self)
            guard cfInt(dict, keyLayer) == 0,
                  let pid = cfPID(dict, keyOwnerPID),
                  let app = apps[pid],
                  !app.isHidden,
                  let id = cfWindowID(dict, keyNumber),
                  (cfDouble(dict, keyAlpha) ?? 1) > 0.01,
                  let bounds = cfBounds(dict, keyBounds)
            else { continue }

            let windowName = cfNonEmptyString(dict, keyName)
            guard Self.isSwitchableSize(bounds.size, titled: windowName != nil) else { continue }

            let onScreen = cfBool(dict, keyIsOnscreen) ?? false
            let isCurrent: Bool
            if let spaceLayout, let spaces = Spaces.of(id) {
                // No Space: helper, minimized or inactive-tab window.
                guard !spaces.isEmpty else { continue }
                isCurrent = !spaceLayout.visible.isDisjoint(with: spaces)
                if !isCurrent || onScreen { withWindows.insert(pid) }
                if !isCurrent && !includeOtherSpaces { continue }
                if let fullScreen = spaces.first(where: spaceLayout.fullScreen.contains) {
                    fullScreenSpaceOf[id] = fullScreen
                }
                // On a visible Space but not drawn: hidden helper window.
                if isCurrent && !onScreen { continue }
            } else {
                // Space lookup unavailable: current Space only.
                guard onScreen else { continue }
                isCurrent = true
                withWindows.insert(pid)
            }

            if !needAll { zIndex[id] = i }
            let appName = app.localizedName ?? cfString(dict, keyOwnerName) ?? ""
            if windowName == nil { untitled.insert(id) } else { titledFrames[pid, default: []].append(bounds) }
            let window = WindowInfo(id: id, pid: pid, title: windowName ?? appName, appName: appName,
                                    bounds: bounds, icon: icon(for: app))
            if isCurrent { current.append(window) } else { others.append(window) }
        }

        return finalize(current: current, others: others, fullScreenSpaceOf: fullScreenSpaceOf,
                        titledFrames: titledFrames, untitled: untitled, zIndex: zIndex,
                        withWindows: withWindows, apps: apps, includeApps: includeApps)
    }

    private static func finalize(
        current: [WindowInfo],
        others: [WindowInfo],
        fullScreenSpaceOf: [CGWindowID: UInt64],
        titledFrames: [pid_t: [CGRect]],
        untitled: Set<CGWindowID>,
        zIndex: [CGWindowID: Int],
        withWindows: Set<pid_t>,
        apps: [pid_t: NSRunningApplication],
        includeApps: Bool
    ) -> (current: [WindowInfo], others: [WindowInfo], apps: [WindowInfo]) {
        var current = current, others = others

        // A full-screen Space holds the app's window(s) plus overlays such as the
        // toolbar strip that slides down from the top edge (a full-width, ~100 pt
        // tall, untitled window). Real windows there fill the height (also in
        // Split View), so drop anything under half the tallest one.
        if !fullScreenSpaceOf.isEmpty {
            var tallest: [UInt64: CGFloat] = [:]
            for w in current {
                if let space = fullScreenSpaceOf[w.id] { tallest[space] = max(tallest[space] ?? 0, w.bounds.height) }
            }
            for w in others {
                if let space = fullScreenSpaceOf[w.id] { tallest[space] = max(tallest[space] ?? 0, w.bounds.height) }
            }
            let isOverlay = { (w: WindowInfo) -> Bool in
                guard let space = fullScreenSpaceOf[w.id], let top = tallest[space] else { return false }
                return w.bounds.height < top * 0.5
            }
            current.removeAll(where: isOverlay)
            others.removeAll(where: isOverlay)
        }

        // Browser popups (address-bar suggestions, menus, extension bubbles) are
        // untitled layer-0 windows drawn over the browser window.
        if !untitled.isEmpty {
            let isPopup = { (w: WindowInfo) -> Bool in
                untitled.contains(w.id) && Self.isPopup(w.bounds, over: titledFrames[w.pid] ?? [])
            }
            current.removeAll(where: isPopup)
            others.removeAll(where: isPopup)
        }

        if current.count > 1 {
            current.sort { (zIndex[$0.id] ?? .max) < (zIndex[$1.id] ?? .max) }
        }

        var appTiles: [WindowInfo] = []
        if includeApps {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            for (pid, app) in apps where pid != ownPID && !withWindows.contains(pid) {
                let name = app.localizedName ?? ""
                var tile = WindowInfo(id: WindowInfo.appID(pid), pid: pid, title: name, appName: name,
                                      bounds: .zero, icon: icon(for: app))
                tile.isApp = true
                appTiles.append(tile)
            }
            // `apps` is a dictionary: give the tiles a stable base order.
            appTiles.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        return (current, others, appTiles)
    }

    /// Untitled windows under 100×100 are helpers and strips. A title marks a real
    /// window, so short ones such as Finder's progress window (404×88) stay.
    static func isSwitchableSize(_ size: CGSize, titled: Bool) -> Bool {
        let minSide: CGFloat = titled ? 50 : 100
        return size.width >= minSide && size.height >= minSide
    }

    /// Whether an untitled window at `frame` is a popup of one of the app's titled
    /// windows: it overlaps one that is larger than itself. Untitled windows that
    /// stand alone, or are the app's main window, stay in the list.
    static func isPopup(_ frame: CGRect, over titledFrames: [CGRect]) -> Bool {
        titledFrames.contains { parent in
            parent.intersects(frame) && parent.width * parent.height > frame.width * frame.height
        }
    }

    /// Whether macOS's screen-sharing window picker is on screen (Control Center's
    /// "SharedContentPicker" windows). Window names need Screen Recording access;
    /// without it this reports `false`.
    static var isSharingPickerOpen: Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return false }
        return list.contains { ($0[kCGWindowName as String] as? String)?.hasPrefix("SharedContentPicker") == true }
    }

    /// The front-most on-screen window of an app, if any.
    static func frontmostWindow(of pid: pid_t) -> CGWindowID? {
        guard let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) else { return nil }
        let count = CFArrayGetCount(raw)
        for i in 0..<count {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(raw, i), to: CFDictionary.self)
            guard cfInt(dict, keyLayer) == 0, cfPID(dict, keyOwnerPID) == pid else { continue }
            if let id = cfWindowID(dict, keyNumber) { return id }
        }
        return nil
    }

    static func dropIcon(for pid: pid_t) {
        iconCache.removeValue(forKey: pid)
    }

    private static func icon(for app: NSRunningApplication) -> NSImage? {
        if let cached = iconCache[app.processIdentifier] { return cached }
        let icon = app.icon
        iconCache[app.processIdentifier] = icon
        return icon
    }

    // MARK: - Zero-bridging CFDictionary readers

    private static func cfInt(_ dict: CFDictionary, _ key: UnsafeRawPointer) -> Int? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        var value = 0
        return CFNumberGetValue(unsafeBitCast(raw, to: CFNumber.self), .intType, &value) ? value : nil
    }

    private static func cfPID(_ dict: CFDictionary, _ key: UnsafeRawPointer) -> pid_t? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        var value: Int32 = 0
        return CFNumberGetValue(unsafeBitCast(raw, to: CFNumber.self), .sInt32Type, &value) ? value : nil
    }

    private static func cfWindowID(_ dict: CFDictionary, _ key: UnsafeRawPointer) -> CGWindowID? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        var value: Int64 = 0
        guard CFNumberGetValue(unsafeBitCast(raw, to: CFNumber.self), .sInt64Type, &value),
              value >= 0, value <= Int64(UInt32.max) else { return nil }
        return CGWindowID(value)
    }

    private static func cfDouble(_ dict: CFDictionary, _ key: UnsafeRawPointer) -> Double? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        var value: Double = 0
        return CFNumberGetValue(unsafeBitCast(raw, to: CFNumber.self), .doubleType, &value) ? value : nil
    }

    private static func cfBool(_ dict: CFDictionary, _ key: UnsafeRawPointer) -> Bool? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        let cf = Unmanaged<CFTypeRef>.fromOpaque(raw).takeUnretainedValue()
        if CFGetTypeID(cf) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((cf as! CFBoolean))
        }
        var value = 0
        return CFNumberGetValue(unsafeBitCast(raw, to: CFNumber.self), .intType, &value) ? (value != 0) : nil
    }

    private static func cfString(_ dict: CFDictionary, _ key: UnsafeRawPointer) -> String? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        return unsafeBitCast(raw, to: CFString.self) as String
    }

    private static func cfNonEmptyString(_ dict: CFDictionary, _ key: UnsafeRawPointer) -> String? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        let cf = unsafeBitCast(raw, to: CFString.self)
        guard CFStringGetLength(cf) > 0 else { return nil }
        return cf as String
    }

    private static func cfBounds(_ dict: CFDictionary, _ key: UnsafeRawPointer) -> CGRect? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        return CGRect(dictionaryRepresentation: unsafeBitCast(raw, to: CFDictionary.self))
    }
}
