import ScreenCaptureKit

/// Captures small window thumbnails with ScreenCaptureKit.
/// Thumbnails and `SCContentFilter`s are cached per window so the switcher opens
/// instantly with the previous frame, then refreshes in place without waiting on
/// a full `SCShareableContent` scan (which enumerates thousands of off-screen
/// windows and takes ~2+ seconds when `onScreenWindowsOnly: false`).
@MainActor
final class ThumbnailService {
    /// Limits simultaneous GPU/WindowServer captures so top MRU tiles arrive fast
    /// instead of contending with dozens of parallel screenshots.
    private static let maxConcurrentCaptures = 6

    private var cache: [CGWindowID: CGImage] = [:]
    private var filterCache: [CGWindowID: SCContentFilter] = [:]
    private var task: Task<Void, Never>?

    struct CapturePlan: Equatable {
        /// Windows with a cached `SCContentFilter` (capture immediately, no SCK list call).
        let cached: [CGWindowID]
        /// Uncached windows on visible Spaces (resolved with fast `onScreenWindowsOnly: true`).
        let uncachedOnScreen: [CGWindowID]
        /// Uncached windows on other Spaces (the only case needing `onScreenWindowsOnly: false`).
        let uncachedOffScreen: [CGWindowID]
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func clearCache() {
        cancel()
        cache.removeAll(keepingCapacity: false)
        filterCache.removeAll(keepingCapacity: false)
    }

    func cached(for windows: [WindowInfo]) -> [CGWindowID: CGImage] {
        var out: [CGWindowID: CGImage] = [:]
        out.reserveCapacity(windows.count)
        for w in windows { if let img = cache[w.id] { out[w.id] = img } }
        return out
    }

    /// Captures `windows` (the ones this switcher shows). `live` is every window
    /// that still exists: caches of other windows are dropped, but ones that are
    /// merely filtered out of this switcher (same-app, one display) are kept.
    func refresh(_ windows: [WindowInfo], onScreenIDs: Set<CGWindowID>, live: Set<CGWindowID>,
                 maxSize: CGSize, scale: CGFloat,
                 onImage: @escaping @MainActor (CGWindowID, CGImage) -> Void) {
        task?.cancel()
        cache = Self.pruned(cache, keeping: live)
        filterCache = Self.pruned(filterCache, keeping: live)
        guard !windows.isEmpty else { task = nil; return }

        let plan = Self.plan(windowIDs: windows.map(\.id),
                             cachedFilters: Set(filterCache.keys),
                             onScreenIDs: onScreenIDs)
        var byID: [CGWindowID: WindowInfo] = [:]
        byID.reserveCapacity(windows.count)
        for w in windows { byID[w.id] = w }

        let cachedJobs: [(WindowInfo, SCContentFilter)] = plan.cached.compactMap { id in
            guard let w = byID[id], let filter = filterCache[id] else { return nil }
            return (w, filter)
        }
        let uncachedOnScreen = plan.uncachedOnScreen.compactMap { byID[$0] }
        let uncachedOffScreen = plan.uncachedOffScreen.compactMap { byID[$0] }

        task = Task { [weak self] in
            // Resolve any missing filters in parallel with capturing already-cached windows.
            async let fastFilters: [CGWindowID: SCContentFilter] = uncachedOnScreen.isEmpty
                ? [:]
                : Self.discoverFilters(onScreenOnly: true, keeping: live)
            async let allFilters: [CGWindowID: SCContentFilter] = uncachedOffScreen.isEmpty
                ? [:]
                : Self.discoverFilters(onScreenOnly: false, keeping: live)

            // Phase 1: capture windows whose filter is already cached (0 ms SCK wait).
            if !cachedJobs.isEmpty {
                await Self.captureBatch(cachedJobs, maxSize: maxSize, scale: scale) { id, image in
                    guard let self, !Task.isCancelled else { return }
                    if let image {
                        self.cache[id] = image
                        onImage(id, image)
                    } else {
                        // Filter may have gone stale; evict so the next open re-fetches it.
                        self.filterCache.removeValue(forKey: id)
                    }
                }
            }

            guard !Task.isCancelled else { return }

            // Phase 2a: capture newly seen on-screen windows (fast ~30 ms SCK list).
            if !uncachedOnScreen.isEmpty {
                let discovered = await fastFilters
                guard !Task.isCancelled, let self else { return }
                for (id, filter) in discovered { self.filterCache[id] = filter }
                let jobs = uncachedOnScreen.compactMap { w -> (WindowInfo, SCContentFilter)? in
                    discovered[w.id].map { (w, $0) }
                }
                await Self.captureBatch(jobs, maxSize: maxSize, scale: scale) { id, image in
                    guard !Task.isCancelled, let image else { return }
                    self.cache[id] = image
                    onImage(id, image)
                }
            }

            guard !Task.isCancelled else { return }

            // Phase 2b: capture newly seen off-screen windows (the only path that needs
            // `onScreenWindowsOnly: false`, and once discovered their filters are cached).
            if !uncachedOffScreen.isEmpty {
                let discovered = await allFilters
                guard !Task.isCancelled, let self else { return }
                for (id, filter) in discovered { self.filterCache[id] = filter }
                let jobs = uncachedOffScreen.compactMap { w -> (WindowInfo, SCContentFilter)? in
                    discovered[w.id].map { (w, $0) }
                }
                await Self.captureBatch(jobs, maxSize: maxSize, scale: scale) { id, image in
                    guard !Task.isCancelled, let image else { return }
                    self.cache[id] = image
                    onImage(id, image)
                }
            }
        }
    }

    /// Splits `windowIDs` (preserving order) into immediately capturable cached
    /// filters vs. uncached on-screen vs. uncached off-screen windows.
    nonisolated static func plan(windowIDs: [CGWindowID],
                                 cachedFilters: Set<CGWindowID>,
                                 onScreenIDs: Set<CGWindowID>) -> CapturePlan {
        var cached: [CGWindowID] = []
        var uncachedOnScreen: [CGWindowID] = []
        var uncachedOffScreen: [CGWindowID] = []
        for id in windowIDs {
            if cachedFilters.contains(id) {
                cached.append(id)
            } else if onScreenIDs.contains(id) {
                uncachedOnScreen.append(id)
            } else {
                uncachedOffScreen.append(id)
            }
        }
        return CapturePlan(cached: cached, uncachedOnScreen: uncachedOnScreen, uncachedOffScreen: uncachedOffScreen)
    }

    /// Keeps only the entries of windows in `live`.
    nonisolated static func pruned<Value>(_ cache: [CGWindowID: Value],
                                          keeping live: Set<CGWindowID>) -> [CGWindowID: Value] {
        cache.filter { live.contains($0.key) }
    }

    private nonisolated static func discoverFilters(onScreenOnly: Bool,
                                                    keeping live: Set<CGWindowID>) async -> [CGWindowID: SCContentFilter] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: onScreenOnly),
              !Task.isCancelled else { return [:] }
        var filters: [CGWindowID: SCContentFilter] = [:]
        filters.reserveCapacity(min(content.windows.count, live.count))
        for w in content.windows where live.contains(w.windowID) {
            filters[w.windowID] = SCContentFilter(desktopIndependentWindow: w)
        }
        return filters
    }

    /// Captures `jobs` in order with bounded concurrency so GPU/WindowServer load
    /// stays controlled and the highest-priority (MRU) tiles finish first.
    private static func captureBatch(_ jobs: [(WindowInfo, SCContentFilter)],
                                     maxSize: CGSize, scale: CGFloat,
                                     onResult: @MainActor (CGWindowID, CGImage?) -> Void) async {
        guard !jobs.isEmpty else { return }
        await withTaskGroup(of: (CGWindowID, CGImage?).self) { group in
            var nextIndex = 0
            let limit = min(Self.maxConcurrentCaptures, jobs.count)

            func enqueueNext() {
                guard nextIndex < jobs.count, !Task.isCancelled else { return }
                let (window, filter) = jobs[nextIndex]
                nextIndex += 1
                let config = Self.configuration(for: window.bounds.size, maxSize: maxSize, scale: scale)
                group.addTask {
                    guard !Task.isCancelled else { return (window.id, nil) }
                    let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    return (window.id, image)
                }
            }

            for _ in 0..<limit { enqueueNext() }
            for await (id, image) in group {
                if Task.isCancelled { break }
                onResult(id, image)
                enqueueNext()
            }
        }
    }

    /// Capture at exactly the pixel size we display — no wasted GPU work or memory.
    private nonisolated static func configuration(for size: CGSize, maxSize: CGSize, scale: CGFloat) -> SCStreamConfiguration {
        let fit = min(maxSize.width / max(size.width, 1), maxSize.height / max(size.height, 1), 1)
        let config = SCStreamConfiguration()
        config.width = max(Int(size.width * fit * scale), 1)
        config.height = max(Int(size.height * fit * scale), 1)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.capturesAudio = false
        return config
    }
}
