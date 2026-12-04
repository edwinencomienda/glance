import ApplicationServices
import Foundation
import os

/// Finds the Accessibility element for a `CGWindowID`.
///
/// `kAXWindowsAttribute` only lists an app's windows on the current Space, so a
/// window on another Space (including a full-screen one) has no reachable
/// element, and without one we can't raise it, which is what switches Spaces.
/// For those, rebuild the element from a remote token (pid + "coco" + element
/// id) and scan element ids until one maps to the window.
/// Results are cached. Safe to call from any background queue (never the main
/// thread: a lookup is Accessibility IPC).
enum AXWindowResolver {
    private struct State {
        var cache: [CGWindowID: AXUIElement] = [:]
        /// Windows a recent prefetch remote-token scan couldn't find, keyed by
        /// monotonic uptime (seconds). Prevents burning 200 ms per open re-scanning
        /// the same unfindable window; explicit `element(for:)` always retries.
        var prefetchMisses: [CGWindowID: TimeInterval] = [:]
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    private static let maxElementID: UInt64 = 6000
    private static let scanBudgetNs: UInt64 = 200_000_000 // 200 ms
    private static let prefetchMissTTL: TimeInterval = 15
    private static let messagingTimeout: Float = 0.1

    private static let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)

    private typealias RemoteTokenFn = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private static let createWithRemoteToken: RemoteTokenFn? = {
        guard let handle, let p = dlsym(handle, "_AXUIElementCreateWithRemoteToken") else { return nil }
        return unsafeBitCast(p, to: RemoteTokenFn.self)
    }()

    /// Without it no element can be matched to a window, so lookups return nil
    /// and focusing falls back to activating the app.
    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindow: GetWindowFn? = {
        guard let handle, let p = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(p, to: GetWindowFn.self)
    }()

    /// Returns a cached element if it is still valid for `window.id`.
    static func cachedElement(for id: CGWindowID) -> AXUIElement? {
        guard let cached = state.withLock({ $0.cache[id] }) else { return nil }
        if windowID(of: cached) == id { return cached }
        state.withLock { $0.cache[id] = nil }
        return nil
    }

    static func element(for window: WindowInfo) -> AXUIElement? {
        if let cached = cachedElement(for: window.id) { return cached }
        if let element = fromWindowList(pid: window.pid)[window.id] { return element }
        let found = fromRemoteTokens(pid: window.pid, targets: [window.id], recordMisses: false) { true }
        return found[window.id]
    }

    /// Resolves `windows` in MRU order, batching windows of the same app so
    /// `kAXWindowsAttribute` and any remote-token scan run at most once per app.
    static func prefetch(_ windows: [WindowInfo], shouldContinue: () -> Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        // Group uncached, non-recently-missed windows by pid, preserving first-seen MRU order.
        let (pidOrder, byPID): ([pid_t], [pid_t: Set<CGWindowID>]) = state.withLock { s in
            var order: [pid_t] = []
            var grouped: [pid_t: Set<CGWindowID>] = [:]
            for w in windows {
                if s.cache[w.id] != nil { continue }
                if let missed = s.prefetchMisses[w.id], now - missed < prefetchMissTTL { continue }
                if grouped[w.pid] == nil { order.append(w.pid) }
                grouped[w.pid, default: []].insert(w.id)
            }
            return (order, grouped)
        }
        for pid in pidOrder {
            guard shouldContinue(), var targets = byPID[pid], !targets.isEmpty else { return }
            let listed = fromWindowList(pid: pid)
            targets.subtract(listed.keys)
            guard !targets.isEmpty, shouldContinue() else { continue }
            _ = fromRemoteTokens(pid: pid, targets: targets, recordMisses: true, shouldContinue: shouldContinue)
        }
    }

    /// Drops cached elements for windows that no longer exist.
    static func prune(keeping ids: Set<CGWindowID>) {
        state.withLock { s in
            s.cache = s.cache.filter { ids.contains($0.key) }
            s.prefetchMisses = s.prefetchMisses.filter { ids.contains($0.key) }
        }
    }

    private static func windowID(of element: AXUIElement) -> CGWindowID? {
        guard let getWindow else { return nil }
        var id: CGWindowID = 0
        return getWindow(element, &id) == .success ? id : nil
    }

    private static func isWindow(_ element: AXUIElement) -> Bool {
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success
            && role as? String == kAXWindowRole
    }

    /// Fetches all AX windows of `pid` on the current Space and caches every
    /// discovered `(windowID, element)` pair in one pass.
    private static func fromWindowList(pid: pid_t) -> [CGWindowID: AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return [:] }
        var discovered: [CGWindowID: AXUIElement] = [:]
        discovered.reserveCapacity(windows.count)
        for element in windows {
            if let id = windowID(of: element) { discovered[id] = element }
        }
        if !discovered.isEmpty {
            let snapshot = discovered
            state.withLock { s in
                for (id, element) in snapshot {
                    s.cache[id] = element
                    s.prefetchMisses[id] = nil
                }
            }
        }
        return discovered
    }

    /// Scans remote tokens for `pid` once to resolve all `targets` in a single pass.
    private static func fromRemoteTokens(pid: pid_t, targets: Set<CGWindowID>,
                                         recordMisses: Bool,
                                         shouldContinue: () -> Bool) -> [CGWindowID: AXUIElement] {
        guard let create = createWithRemoteToken, !targets.isEmpty else { return [:] }
        let deadline = DispatchTime.now().uptimeNanoseconds &+ scanBudgetNs
        var remaining = targets
        var found: [CGWindowID: AXUIElement] = [:]

        // 20-byte remote token layout: pid (4) + 0 (4) + "coco" (4) + elementID (8).
        // Stored as five UInt32s to guarantee 20 packed bytes with no alignment padding.
        var buffer: (UInt32, UInt32, UInt32, UInt32, UInt32) = (
            UInt32(bitPattern: pid), 0, 0x636f_636f, 0, 0
        )
        var cancelled = false
        for elementID in 0..<maxElementID {
            if elementID & 31 == 0 {
                if !shouldContinue() { cancelled = true; break }
                if DispatchTime.now().uptimeNanoseconds > deadline { break }
            }
            buffer.3 = UInt32(truncatingIfNeeded: elementID)
            buffer.4 = UInt32(truncatingIfNeeded: elementID >> 32)
            let cfData: CFData? = withUnsafeBytes(of: &buffer) { raw in
                CFDataCreate(kCFAllocatorDefault, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), 20)
            }
            guard let cfData, let element = create(cfData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(element, messagingTimeout)
            // Every element inside a window maps to its id too, and some come
            // before the window itself; raising one of those does nothing.
            if let wid = windowID(of: element), remaining.contains(wid), isWindow(element) {
                found[wid] = element
                remaining.remove(wid)
                if remaining.isEmpty { break }
            }
        }

        if !found.isEmpty || (recordMisses && !cancelled && !remaining.isEmpty) {
            let now = ProcessInfo.processInfo.systemUptime
            let foundSnapshot = found
            let missedSnapshot = (recordMisses && !cancelled) ? remaining : []
            state.withLock { s in
                for (id, element) in foundSnapshot {
                    s.cache[id] = element
                    s.prefetchMisses[id] = nil
                }
                for id in missedSnapshot { s.prefetchMisses[id] = now }
            }
        }
        return found
    }
}
