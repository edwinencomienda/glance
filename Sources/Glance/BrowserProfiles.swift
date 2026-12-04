import AppKit
import ApplicationServices

/// Resolves browser profile labels only after the switcher is shown. Accessibility
/// calls run off the main thread and never delay a quick switch.
@MainActor
final class BrowserProfiles {
    struct CacheEntry: Equatable {
        let pid: pid_t
        let name: String?
        let timestamp: TimeInterval
    }

    /// Re-check negative (no-badge) windows after this long in case a second
    /// profile is created while the browser stays open. Found profile names stay
    /// cached for the lifetime of the window.
    nonisolated static let negativeCacheTTL: TimeInterval = 30

    private var task: Task<Void, Never>?
    private var generation = 0
    private var cache: [CGWindowID: CacheEntry] = [:]

    func cancel() { task?.cancel(); task = nil; generation += 1 }

    func cached(for windows: [WindowInfo], live: Set<CGWindowID>) -> [CGWindowID: String] {
        cache = cache.filter { live.contains($0.key) }
        var result: [CGWindowID: String] = [:]
        for window in windows {
            if let entry = cache[window.id], entry.pid == window.pid, let name = entry.name {
                result[window.id] = name
            }
        }
        return result
    }

    func refresh(_ windows: [WindowInfo], onProfile: @escaping @MainActor (CGWindowID, String?) -> Void) {
        cancel()
        let supported = Set(NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
            guard let id = app.bundleIdentifier, Self.browserIDs.contains(id) else { return nil }
            return app.processIdentifier
        })
        guard !supported.isEmpty else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let candidates = windows.filter { window in
            guard !window.isApp, supported.contains(window.pid) else { return false }
            if let entry = cache[window.id], Self.isFresh(entry, pid: window.pid, now: now) {
                return false
            }
            return true
        }
        guard !candidates.isEmpty else { return }

        let currentGeneration = generation
        task = Task.detached(priority: .utility) { [weak self] in
            for window in candidates {
                guard !Task.isCancelled else { return }
                let name = Self.profile(for: window)
                guard !Task.isCancelled, let self else { return }
                let timestamp = ProcessInfo.processInfo.systemUptime
                await MainActor.run {
                    guard self.generation == currentGeneration else { return }
                    self.cache[window.id] = CacheEntry(pid: window.pid, name: name, timestamp: timestamp)
                    onProfile(window.id, name)
                }
            }
        }
    }

    nonisolated static func isFresh(_ entry: CacheEntry, pid: pid_t, now: TimeInterval) -> Bool {
        guard entry.pid == pid else { return false }
        if entry.name != nil { return true }
        return now - entry.timestamp < negativeCacheTTL
    }

    private nonisolated static let browserIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary"
    ]
    private nonisolated static let avatarClasses: Set<String> = ["AvatarToolbarButton", "EdgeAvatarToolbarButton"]
    private nonisolated static let skipRoles: Set<String> = [
        "AXWebArea", "AXScrollArea", "AXTabGroup", "AXStaticText", "AXImage", "AXMenuBar", "AXMenu", "AXSheet", "AXDrawer"
    ]
    private nonisolated static let queryAttributes: CFArray = [
        "AXDOMClassList" as CFString,
        kAXRoleAttribute as CFString,
        kAXTitleAttribute as CFString,
        kAXChildrenAttribute as CFString,
    ] as CFArray

    nonisolated static func label(classes: [String], title: String) -> String? {
        guard !avatarClasses.isDisjoint(with: classes) else { return nil }
        var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Edge adds this accessibility suffix to its profile button label.
        if classes.contains("EdgeAvatarToolbarButton"), name.hasSuffix(" Profile") {
            name = String(name.dropLast(" Profile".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return name.isEmpty ? nil : name
    }

    private nonisolated static func profile(for window: WindowInfo) -> String? {
        guard let root = AXWindowResolver.element(for: window) else { return nil }
        let deadline = DispatchTime.now().uptimeNanoseconds &+ 350_000_000 // 350 ms
        var pending: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        while let (element, depth) = pending.popLast(), visited < 250,
              DispatchTime.now().uptimeNanoseconds < deadline, !Task.isCancelled {
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.1)
            // Fetch class list, role, title and children in one Mach IPC instead of 4.
            var rawValues: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(
                element, queryAttributes, AXCopyMultipleAttributeOptions(rawValue: 0), &rawValues
            ) == .success, let values = rawValues as? [Any], values.count == 4 else { continue }

            if let classes = values[0] as? [String], !avatarClasses.isDisjoint(with: classes) {
                return label(classes: classes, title: values[2] as? String ?? "")
            }
            if let role = values[1] as? String, skipRoles.contains(role) { continue }
            if depth < 10, let children = values[3] as? [AXUIElement] {
                for child in children.reversed() { pending.append((child, depth + 1)) }
            }
        }
        return nil
    }
}
