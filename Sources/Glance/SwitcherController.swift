import AppKit
import SwiftUI
import Carbon.HIToolbox

@MainActor
final class SwitcherController {
    /// How long a dragged item must hover a tile before that window comes forward.
    private static let springLoadDelay: TimeInterval = 0.45
    /// In drag mode the panel waits at least this long before appearing. Releasing ⌘
    /// before then is a quick switch: it commits like a normal ⌘⇥ tap and the drag
    /// carries on into the new window, with no panel flash.
    private static let dragTapGrace: TimeInterval = 0.25
    /// The same-app switcher usually lists only a few windows, so its tiles start
    /// this much larger (the layout still shrinks them to fit the screen).
    private static let appModeTileScale: CGFloat = 1.3

    private enum Key {
        static let tab: Int64 = 48, escape: Int64 = 53, returnKey: Int64 = 36, enter: Int64 = 76
        static let left: Int64 = 123, right: Int64 = 124, down: Int64 = 125, up: Int64 = 126
        static let grave: Int64 = 50
        static let w: Int64 = 13, q: Int64 = 12
    }

    private enum Action: UInt32 {
        case forward = 1, backward, cancel, commit, left, right, up, down
        /// Modifier + ` / ⇧`: only the frontmost app's windows.
        case appForward, appBackward
        /// W closes the selected window, Q quits its app.
        case closeWindow, quitApp
    }

    /// Input arrives from two paths: the event tap (full keyboard, but blind while
    /// Secure Event Input is on) and registered hotkeys (work everywhere, exact
    /// combos only). Both feed `perform`, which drops the duplicate if one press
    /// is ever reported by both.
    private enum Source { case tap, hotkey }

    /// Always registered: the trigger. Combined with the shortcut's modifier.
    private static let triggerHotkeys: [(Action, Int, Int)] = [
        (.forward, kVK_Tab, 0),
        (.backward, kVK_Tab, shiftKey),
    ]
    /// Registered when the same-app switcher is on.
    private static let appHotkeys: [(Action, Int, Int)] = [
        (.appForward, kVK_ANSI_Grave, 0),
        (.appBackward, kVK_ANSI_Grave, shiftKey),
    ]
    /// Registered only while the switcher is open (the modifier is held, so it's
    /// part of the combo).
    private static let sessionHotkeys: [(Action, Int, Int)] = [
        (.cancel, kVK_Escape, 0),
        (.commit, kVK_Return, 0),
        (.left, kVK_LeftArrow, 0),
        (.right, kVK_RightArrow, 0),
        (.up, kVK_UpArrow, 0),
        (.down, kVK_DownArrow, 0),
        (.closeWindow, kVK_ANSI_W, 0),
        (.quitApp, kVK_ANSI_Q, 0),
    ]

    private let settings = Settings.shared
    /// The shortcut currently registered; changes go through `applyShortcut()`.
    private var shortcut = Settings.shared.shortcut
    private var appWindowsShortcut = false

    private let model = SwitcherModel()
    private let thumbnails = ThumbnailService()
    private let browserProfiles = BrowserProfiles()
    private let hotkeys = GlobalHotkeys()
    private let mru = WindowMRU()
    private lazy var panel = SwitcherPanel(
        model: model,
        onHover: { [weak self] in self?.hover(at: $0) },
        onClick: { [weak self] in self?.click(at: $0) },
        onExit: { [weak self] in self?.mouseExited() }
    )
    private lazy var tap = HotkeyTap { type, event in
        MainActor.assumeIsolated { self.handle(type, event) }
    }

    private var isActive = false
    private var showTimer: Timer?
    private var modifierTimer: Timer?
    private var springTimer: Timer?
    /// The window whose tile the drag is over (by id, so it survives tiles moving).
    private var springWindow: CGWindowID?
    /// The drag has hovered `springWindow` long enough; it switches once ⌘ is up.
    private var springArmed = false
    /// Where the pointer was when the drag-mode panel appeared. A drag that hasn't
    /// moved since doesn't select the tile that happened to open under it.
    private var dragStart: CGPoint?
    /// Opened while the mouse button was held (dragging a file, text, …). The panel
    /// then stays open after ⌘ is released so you can hover the drag over a tile.
    private var isDragMode = false
    /// The panel has been ordered in (the show delay has passed).
    private var isShown = false
    /// Opened with modifier + `: only the frontmost app's windows are listed.
    private var isAppMode = false
    private var screen: NSScreen?
    /// What `open` built the layout from, so it can be rebuilt when tiles go away.
    private var tileWidth: CGFloat = 0
    /// Current layout and selection (tracked here so quick taps never mutate `model`
    /// or trigger SwiftUI work when the panel is never shown).
    private var activeLayout = SwitcherLayout.empty
    private var selectedIndex = 0
    /// Every window this switcher listed, in order, those currently shown, and those
    /// whose tiles were closed but aren't confirmed gone yet.
    private var sessionWindows: [WindowInfo] = []
    private var visibleWindows: [WindowInfo] = []
    private var hiddenIDs: Set<CGWindowID> = []
    private var sessionLiveIDs: Set<CGWindowID> = []
    private var sessionOnScreenIDs: Set<CGWindowID> = []
    private var sessionOtherSpaceIDs: Set<CGWindowID> = []
    /// Bumped on every open, so late close checks can't touch a newer switcher.
    private var sessionID = 0
    private var lastAction: (action: Action, source: Source, time: TimeInterval)?
    private var nativeObservers: [NSObjectProtocol] = []
    /// While macOS's screen-sharing picker is open, ⌘⇥ is handed to the native
    /// switcher: our triggers are off and the tap lets everything through.
    private var pickerHandoff = false
    /// Checks whether the picker has closed; runs only during a handoff.
    private var pickerWatch: Timer?
    private static let pickerWatchInterval: TimeInterval = 0.5

    func start() -> Bool {
        _ = panel // build the view hierarchy now, not on first ⌘⇥
        panel.onHiddenByPicker = { [weak self] in self?.handOffToNative() ?? false }
        guard tap.start() else { return false }
        hotkeys.onPress = { [weak self] id in
            MainActor.assumeIsolated {
                if let action = Action(rawValue: id) { self?.perform(action, from: .hotkey) }
            }
        }
        applyShortcut()
        watchNativeSwitcher()
        return true
    }

    /// macOS can re-enable the native ⌘⇥ (seen on macOS 27), which only shows
    /// under Secure Event Input, when our tap can't swallow the press. Re-check
    /// on events that already happen, typically just before you focus a password
    /// field: app activation, wake, a new login session and a Dock relaunch.
    private func watchNativeSwitcher() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
            NSWorkspace.didLaunchApplicationNotification,
        ]
        for name in names {
            nativeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                if note.name == NSWorkspace.didLaunchApplicationNotification {
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    guard app?.bundleIdentifier == "com.apple.dock" else { return }
                }
                MainActor.assumeIsolated { NativeSwitcher.reassert() }
            })
        }
    }

    /// Registers the trigger for the chosen shortcut. ⌘⇥ replaces the native
    /// switcher, so that's disabled; ⌥⇥ leaves the native one alone.
    func applyShortcut() {
        close()
        pickerWatch?.invalidate()
        pickerWatch = nil
        pickerHandoff = false
        for (action, _, _) in Self.triggerHotkeys + Self.appHotkeys { hotkeys.unregister(id: action.rawValue) }
        shortcut = settings.shortcut
        appWindowsShortcut = settings.appWindowsShortcut
        let triggers = Self.triggerHotkeys + (appWindowsShortcut ? Self.appHotkeys : [])
        for (action, key, mods) in triggers {
            hotkeys.register(id: action.rawValue, keyCode: key, modifiers: mods | shortcut.carbonModifier)
        }
        NativeSwitcher.setEnabled(shortcut != .commandTab)
        NativeSwitcher.setWindowCyclingEnabled(!(appWindowsShortcut && shortcut == .commandTab))
    }

    func stop() {
        NativeSwitcher.setEnabled(true)
        NativeSwitcher.setWindowCyclingEnabled(true)
    }

    // MARK: - Screen-sharing picker

    /// The picker hid the panel: close it and let macOS handle ⌘⇥ until the picker
    /// closes. If ⌘ is still held, the ⇥ is replayed so the native switcher gets
    /// this press too. Only for ⌘⇥; with ⌥⇥ the native switcher is already on.
    private func handOffToNative() -> Bool {
        guard shortcut == .commandTab, isActive, !pickerHandoff else { return false }
        close()
        pickerHandoff = true
        for (action, _, _) in Self.triggerHotkeys + Self.appHotkeys { hotkeys.unregister(id: action.rawValue) }
        NativeSwitcher.setEnabled(true)
        NativeSwitcher.setWindowCyclingEnabled(true)

        let timer = Timer(timeInterval: Self.pickerWatchInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pickerHandoff, !WindowList.isSharingPickerOpen else { return }
                self.applyShortcut() // ends the handoff
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pickerWatch = timer

        let flags = CGEventSource.flagsState(.combinedSessionState)
        if flags.contains(.maskCommand) {
            let reverse = flags.contains(.maskShift)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                Self.postTab(flags: reverse ? [.maskCommand, .maskShift] : .maskCommand)
            }
        }
        return true
    }

    private static func postTab(flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(Key.tab), keyDown: down)
            else { return }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Keyboard

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if pickerHandoff { return false }
        let flags = event.flags
        switch type {
        case .flagsChanged:
            if isActive {
                if isShown { model.setQuitMode(flags.contains(shortcut.quitFlag)) }
                if !flags.contains(shortcut.eventFlag) && (!isDragMode || !isShown) { commit() }
            }
            return false

        case .keyDown:
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            // In drag mode the modifier may already be released, so a bare ⇥ keeps cycling.
            if key == Key.tab && (flags.contains(shortcut.eventFlag) || isActive) {
                perform(flags.contains(.maskShift) ? .backward : .forward, from: .tap)
                return true
            }
            if key == Key.grave && appWindowsShortcut && flags.contains(shortcut.eventFlag)
                && (!isActive || isAppMode) {
                perform(flags.contains(.maskShift) ? .appBackward : .appForward, from: .tap)
                return true
            }
            guard isActive else { return false }
            switch key {
            case Key.escape: perform(.cancel, from: .tap)
            case Key.returnKey, Key.enter: perform(.commit, from: .tap)
            case Key.left, Key.grave: perform(.left, from: .tap)
            case Key.right: perform(.right, from: .tap)
            case Key.up: perform(.up, from: .tap)
            case Key.down: perform(.down, from: .tap)
            case Key.w: perform(.closeWindow, from: .tap)
            case Key.q: perform(.quitApp, from: .tap)
            default: break
            }
            return true // swallow everything while the switcher is up

        case .keyUp:
            return isActive

        default:
            return false
        }
    }

    private func perform(_ action: Action, from source: Source) {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastAction, last.action == action, last.source != source, now - last.time < 0.05 {
            return
        }
        lastAction = (action, source, now)
        // A trigger the tap didn't see first means Secure Event Input is likely
        // on, exactly when a re-enabled native switcher would also fire. Deferred
        // so the check never delays opening the switcher.
        if source == .hotkey, !isActive { DispatchQueue.main.async { NativeSwitcher.reassert() } }

        switch action {
        case .forward: isActive ? step(1) : open(reverse: false)
        case .backward: isActive ? step(-1) : open(reverse: true)
        case .appForward: isActive ? step(1) : open(reverse: false, appOnly: true)
        case .appBackward: isActive ? step(-1) : open(reverse: true, appOnly: true)
        case .cancel: close()
        case .commit: commit()
        case .left: step(-1)
        case .right: step(1)
        case .up: step(-activeLayout.columns)
        case .down: step(activeLayout.columns)
        case .closeWindow: if isActive && isShown { closeOrQuit(selectedIndex, quit: false) }
        case .quitApp: if isActive && isShown { closeOrQuit(selectedIndex, quit: true) }
        }
    }

    // MARK: - Lifecycle

    private func open(reverse: Bool, appOnly: Bool = false) {
        var listed = WindowList.current(includeOtherSpaces: settings.spacesScope == .all,
                                        includeApps: settings.showWindowlessApps,
                                        excluding: settings.excludedBundleIDSet)
        // NSWorkspace keeps this up to date itself; reading it is no IPC.
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // Every window that still exists, taken before the same-app and display
        // filters. Caches (thumbnails, AX, MRU) are pruned against this, so a
        // filtered switcher doesn't evict state of the windows it hides.
        var onScreenIDs = Set<CGWindowID>(minimumCapacity: listed.current.count)
        for w in listed.current { onScreenIDs.insert(w.id) }
        var otherIDs = Set<CGWindowID>(minimumCapacity: listed.others.count)
        for w in listed.others { otherIDs.insert(w.id) }
        var live = onScreenIDs
        live.formUnion(otherIDs)

        if appOnly {
            guard let frontPID else { return }
            listed.current.removeAll { $0.pid != frontPID }
            listed.others.removeAll { $0.pid != frontPID }
            listed.apps.removeAll { $0.pid != frontPID }
        }
        var windows = mru.order(current: listed.current, others: listed.others, apps: listed.apps, live: live)

        let screens = NSScreen.screens
        let frames = screens.map(\.frame)
        let screen = panelScreen(screens: screens, frames: frames, current: listed.current, frontPID: frontPID)
        if settings.currentDisplayOnly, screens.count > 1, let index = screens.firstIndex(of: screen) {
            // App tiles have no frame, so they show on every display.
            windows.removeAll { !$0.isApp && Displays.screenIndex(for: $0.bounds, in: frames) != index }
        }
        guard !windows.isEmpty else { return }
        isActive = true
        isAppMode = appOnly
        isDragMode = NSEvent.pressedMouseButtons & 1 != 0
        self.screen = screen
        let iconsOnly = settings.displayStyle == .icons
        let baseWidth = iconsOnly ? settings.thumbnailSize.iconTileWidth : settings.thumbnailSize.width
        tileWidth = (baseWidth * (appOnly ? Self.appModeTileScale : 1)).rounded()
        activeLayout = makeLayout(count: windows.count, on: screen)

        sessionID += 1
        sessionWindows = windows
        visibleWindows = windows
        hiddenIDs = []
        sessionLiveIDs = live
        sessionOnScreenIDs = onScreenIDs
        sessionOtherSpaceIDs = otherIDs
        selectedIndex = windows.count > 1 ? (reverse ? windows.count - 1 : 1) : 0

        // Quick-tap fast path: only warm the single immediate target if it's on
        // another Space (plus prune stale AX entries). All remaining other-Space
        // windows, SwiftUI model population and thumbnail captures wait until
        // `present()`, so a quick ⌘⇥ tap does zero UI or capture work.
        let target = windows[selectedIndex]
        if otherIDs.contains(target.id) {
            WindowFocus.prefetch([target], live: live)
        } else {
            WindowFocus.prefetch([], live: live)
        }

        // A drag gets a longer grace so a quick ⌘⇥ switches instead of opening the panel.
        var showDelay = settings.showDelayMs / 1000
        if isDragMode { showDelay = max(showDelay, Self.dragTapGrace) }
        if showDelay <= 0 {
            present()
        } else {
            showTimer = Timer.scheduledTimer(withTimeInterval: showDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.present() }
            }
        }

        // Under Secure Event Input (where the tap is blind to flagsChanged) or
        // in drag mode, start the 60 Hz input poll immediately. Otherwise the
        // event tap delivers modifier changes with zero delay, and `present()`
        // starts the safety poll only if the panel actually appears.
        if isDragMode || IsSecureEventInputEnabled() {
            startModifierPoll()
        }
    }

    private func startModifierPoll() {
        guard modifierTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollInputState() }
        }
        if !isDragMode { timer.tolerance = 0.005 }
        RunLoop.main.add(timer, forMode: .common)
        modifierTimer = timer
    }

    private func makeLayout(count: Int, on screen: NSScreen) -> SwitcherLayout {
        var layout = SwitcherLayout.make(count: count, in: screen.visibleFrame.size, thumbWidth: tileWidth,
                                         showTitles: settings.showTitles, iconsOnly: settings.displayStyle == .icons)
        layout.badgeScale = settings.appIconSize.scale
        return layout
    }

    private func pollInputState() {
        guard isActive else { return }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let commandHeld = flags.contains(shortcut.eventFlag)
        if isShown {
            model.setQuitMode(flags.contains(shortcut.quitFlag))
        }
        if isDragMode && !isShown {
            // Still in the quick-tap window: behave like a normal ⌘⇥.
            if !commandHeld {
                commit()
            } else if NSEvent.pressedMouseButtons & 1 == 0 {
                isDragMode = false // the drag ended first; carry on as a normal switcher
            }
        } else if isDragMode {
            if NSEvent.pressedMouseButtons & 1 == 0 {
                dragEnded()
                return
            }
            trackDrag()
            if springArmed && !commandHeld { commit() }
        } else if !commandHeld {
            commit()
        }
    }

    private func present() {
        guard isActive, let screen else { return }
        isShown = true
        if isDragMode { dragStart = NSEvent.mouseLocation }
        let iconsOnly = settings.displayStyle == .icons
        if iconsOnly { thumbnails.clearCache() }
        let quitMode = CGEventSource.flagsState(.combinedSessionState).contains(shortcut.quitFlag)
        model.load(
            windows: visibleWindows,
            thumbnails: iconsOnly ? [:] : thumbnails.cached(for: visibleWindows),
            browserProfiles: browserProfiles.cached(for: visibleWindows, live: sessionLiveIDs),
            layout: activeLayout,
            selected: selectedIndex,
            quitMode: quitMode
        )
        panel.show(size: activeLayout.panelSize, on: screen)

        let session = sessionID
        if !iconsOnly {
            let capturable = visibleWindows.filter { !$0.isApp }
            thumbnails.refresh(capturable, onScreenIDs: sessionOnScreenIDs, live: sessionLiveIDs,
                               maxSize: activeLayout.thumbSize, scale: screen.backingScaleFactor) { [weak self] id, image in
                guard let self, self.isActive, self.isShown, self.sessionID == session else { return }
                self.model.setThumbnail(image, for: id)
            }
        }

        // Prefetch AX elements for all remaining other-Space windows in MRU order.
        if !sessionOtherSpaceIDs.isEmpty {
            let others = visibleWindows.filter { sessionOtherSpaceIDs.contains($0.id) }
            if !others.isEmpty { WindowFocus.prefetch(others) }
        }

        browserProfiles.refresh(visibleWindows) { [weak self] id, name in
            guard let self, self.isActive, self.isShown, self.sessionID == session else { return }
            self.model.setProfile(name, for: id)
        }
        // Registered here rather than in open() so a quick tap never pays for them.
        for (action, key, mods) in Self.sessionHotkeys {
            hotkeys.register(id: action.rawValue, keyCode: key, modifiers: mods | shortcut.carbonModifier)
        }
        startModifierPoll()
    }

    private func step(_ delta: Int) {
        let n = visibleWindows.count
        guard n > 0 else { return }
        selectedIndex = ((selectedIndex + delta) % n + n) % n
        if isShown {
            model.setSelected(selectedIndex)
            // The keyboard took over: drop the hover (and its close button) until the
            // pointer moves again.
            model.clearHover()
        }
        // Same for a drag: the keyboard's pick wins over the tile the drag sits on,
        // until the drag moves to another tile.
        disarmSpring()
    }

    private func commit() {
        guard isActive else { return }
        let target = visibleWindows.indices.contains(selectedIndex) ? visibleWindows[selectedIndex] : nil
        close()
        if let target {
            mru.touch(target)
            WindowFocus.focus(target)
        }
    }

    private func close() {
        isActive = false
        thumbnails.cancel()
        browserProfiles.cancel()
        WindowFocus.cancelPrefetch()
        showTimer?.invalidate()
        showTimer = nil
        modifierTimer?.invalidate()
        modifierTimer = nil
        disarmSpring()
        springWindow = nil
        dragStart = nil
        isDragMode = false
        isShown = false
        isAppMode = false
        model.reset()
        sessionWindows = []
        visibleWindows = []
        hiddenIDs = []
        sessionLiveIDs = []
        sessionOnScreenIDs = []
        sessionOtherSpaceIDs = []
        for (action, _, _) in Self.sessionHotkeys { hotkeys.unregister(id: action.rawValue) }
        panel.orderOut(nil)
    }

    // MARK: - Mouse

    private func hover(at point: CGPoint) {
        guard isActive, !isDragMode else { return }
        let hit = activeLayout.hit(at: point)
        let hovered = hit?.index, hot = hit.map { if case .button = $0 { true } else { false } } ?? false
        model.setHover(hovered, buttonHot: hot)
        if let hovered, selectedIndex != hovered {
            selectedIndex = hovered
            model.setSelected(hovered)
        }
    }

    private func mouseExited() {
        model.clearHover()
    }

    private func click(at point: CGPoint) {
        guard isActive, let hit = activeLayout.hit(at: point) else { return }
        selectedIndex = hit.index
        model.setSelected(hit.index)
        if case .button(let index) = hit {
            closeOrQuit(index, quit: model.quitMode || visibleWindows[index].isApp)
        } else {
            commit()
        }
    }

    // MARK: - Close & quit

    private static let closeAnimation = 0.2

    /// Closes the window at `index`, or quits its app. The tile goes away straight
    /// away and the switcher stays open, so you can close several in a row. If the
    /// window turns out to still be open (no close button, a cancelled "Save
    /// changes?", an app that refused to quit), its tile comes back.
    private func closeOrQuit(_ index: Int, quit: Bool) {
        guard visibleWindows.indices.contains(index) else { return }
        let window = visibleWindows[index]
        let session = sessionID
        // An app tile has no window to close; only quitting applies.
        if window.isApp && !quit { NSSound.beep(); return }
        if quit {
            guard WindowFocus.quit(pid: window.pid) else { NSSound.beep(); return }
            let ids = Set(visibleWindows.filter { $0.pid == window.pid }.map(\.id))
            hide(ids)
            confirmGone(ids, session: session, checks: [0.5, 1.5, 4])
        } else {
            hide([window.id])
            WindowFocus.close(window) { [weak self] pressed in
                guard let self, self.isActive, self.sessionID == session else { return }
                if pressed {
                    self.confirmGone([window.id], session: session, checks: [0.5, 1.5, 3])
                } else {
                    NSSound.beep()
                    self.unhide([window.id])
                }
            }
        }
    }

    /// Re-lists windows after each delay. Uses the switcher's own window list, not
    /// mere existence: many apps keep a closed window around off screen instead of
    /// destroying it. Windows still listed at the last check get their tiles back.
    private func confirmGone(_ ids: Set<CGWindowID>, session: Int, checks: [TimeInterval]) {
        for (n, delay) in checks.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.isActive, self.sessionID == session else { return }
                let pending = ids.intersection(self.hiddenIDs)
                guard !pending.isEmpty else { return }
                let listed = WindowList.current(includeOtherSpaces: self.settings.spacesScope == .all,
                                                includeApps: self.settings.showWindowlessApps,
                                                excluding: self.settings.excludedBundleIDSet)
                var still = Set<CGWindowID>()
                for w in listed.current where pending.contains(w.id) { still.insert(w.id) }
                for w in listed.others where pending.contains(w.id) { still.insert(w.id) }
                for w in listed.apps where pending.contains(w.id) { still.insert(w.id) }
                let gone = pending.subtracting(still)
                // Gone for good: forget them, so a later restore can't bring them back.
                if !gone.isEmpty {
                    self.sessionWindows.removeAll { gone.contains($0.id) }
                    self.hiddenIDs.subtract(gone)
                }
                if n == checks.count - 1, !still.isEmpty { self.unhide(still) }
            }
        }
    }

    private func hide(_ ids: Set<CGWindowID>) {
        hiddenIDs.formUnion(ids)
        updateTiles()
    }

    private func unhide(_ ids: Set<CGWindowID>) {
        hiddenIDs.subtract(ids)
        updateTiles()
    }

    /// Shows `sessionWindows` minus the hidden ones, animating tiles out (or back
    /// in) and the panel to its new size.
    private func updateTiles() {
        let visible = sessionWindows.filter { !hiddenIDs.contains($0.id) }
        guard visible.map(\.id) != visibleWindows.map(\.id) else { return }
        guard !visible.isEmpty, let screen else { close(); return }
        let selectedID = visibleWindows.indices.contains(selectedIndex) ? visibleWindows[selectedIndex].id : nil
        let layout = makeLayout(count: visible.count, on: screen)
        visibleWindows = visible
        activeLayout = layout
        selectedIndex = visible.firstIndex { $0.id == selectedID } ?? min(selectedIndex, visible.count - 1)

        if isShown {
            let iconsOnly = settings.displayStyle == .icons
            withAnimation(.easeOut(duration: Self.closeAnimation)) {
                model.updateTiles(
                    windows: visible,
                    thumbnails: iconsOnly ? [:] : thumbnails.cached(for: visible),
                    browserProfiles: browserProfiles.cached(for: visible, live: sessionLiveIDs),
                    layout: layout,
                    selected: selectedIndex
                )
            }
            panel.resize(to: layout.panelSize, duration: Self.closeAnimation)
        }
    }

    // MARK: - Drag & drop (spring-loading)

    /// Follows the drag over the tiles. Read from the pointer by the input poll
    /// rather than from `NSDraggingDestination` callbacks: those only arrive for
    /// drags carrying one of the panel's registered pasteboard types, and they
    /// keep coming while the drag sits still, which undid keyboard selection.
    private func trackDrag() {
        let location = NSEvent.mouseLocation
        if let start = dragStart {
            guard location != start else { return }
            dragStart = nil
        }
        let index = panel.contentPoint(fromScreen: location)
            .flatMap { activeLayout.index(at: $0) }
            .flatMap { visibleWindows.indices.contains($0) ? $0 : nil }
        let id = index.map { visibleWindows[$0].id }
        guard id != springWindow else { return }

        springWindow = id
        disarmSpring()
        guard let index else { return }
        selectedIndex = index
        model.setSelected(index)
        // Arm only; the input poll switches once ⌘ is released, so the window never
        // jumps forward while you're still holding the shortcut.
        springTimer = Timer.scheduledTimer(withTimeInterval: Self.springLoadDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.springArmed = true }
        }
    }

    private func disarmSpring() {
        springTimer?.invalidate()
        springTimer = nil
        springArmed = false
    }

    /// The drag finished: dropped on a tile focuses that window; anywhere else cancels.
    private func dragEnded() {
        if let point = panel.contentPoint(fromScreen: NSEvent.mouseLocation),
           let index = activeLayout.index(at: point) {
            selectedIndex = index
            commit()
        } else {
            close()
        }
    }

    /// The display the panel appears on: under the pointer, or the one holding the
    /// active window (the frontmost app's front window), falling back to the pointer.
    private func panelScreen(screens: [NSScreen], frames: [CGRect],
                             current: [WindowInfo], frontPID: pid_t?) -> NSScreen {
        if settings.panelDisplay == .activeWindow, screens.count > 1,
           let active = current.first(where: { $0.pid == frontPID }) ?? current.first,
           let index = Displays.screenIndex(for: active.bounds, in: frames) {
            return screens[index]
        }
        return Self.screenUnderMouse(in: screens)
    }

    private static func screenUnderMouse(in screens: [NSScreen]) -> NSScreen {
        let p = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main ?? screens[0]
    }
}
