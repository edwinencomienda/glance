# Architecture

Glance is a menu bar–only (`LSUIElement`) AppKit app with one SwiftUI view. The
whole design is built around one goal: **⌘⇥ must feel instant.**

## Flow

```
  keyDown ⌘⇥ ──► HotkeyTap (CGEventTap)  ─┐
            └──► GlobalHotkeys (Carbon) ─┴─► SwitcherController.perform (deduped)
                    │
                    ▼
            SwitcherController ─────────────────────────────────────┐
                    │ open()                                         │ step()/commit()/close()
                    ├─► WindowList.current()      Space-scoped IDs + CGWindowListCreateDescriptionFromArray (~1 ms)
                    ├─► WindowMRU.order()         recency across Spaces
                    ├─► SwitcherLayout.make()     pure geometry
                    ├─► WindowFocus.prefetch()    immediate target only (if on another Space)
                    └─► Timer(70 ms) ─► present()
                                         ├─► model.load() (cached thumbnails + profiles)
                                         ├─► SwitcherPanel.show()
                                         ├─► ThumbnailService.refresh (cached SCContentFilters, bounded parallel)
                                         └─► BrowserProfiles.refresh (uncached Chrome/Edge windows only)
                                                                     │
  ⌘ released (flagsChanged, or modifier poll while open) / ↩ / click ─► commit() ─► WindowFocus.focus (background queue)
```

## Components

| File | Responsibility |
| --- | --- |
| `main.swift` | Boots `NSApplication` with `AppDelegate`. |
| `AppDelegate.swift` | Menu bar item (Settings… / Check for Updates… / Quit, plus a warning item if a permission is missing and an "Available…" item when `UpdateChecker` found a newer release), permission prompts and polling, reopen → Settings, applying eager settings changes, signal handlers that restore native ⌘⇥. |
| `Settings.swift` | `@Observable` preferences persisted in `UserDefaults`. Defaults reproduce the original behaviour. Most values are read when needed (on `open()`); `onChange` applies the shortcut, the menu bar icon and the theme (`NSApp.appearance`) immediately. |
| `SettingsView.swift` | Branded Settings window plus `SettingsWindowController`. A header in the app icon's blue, with its tilted window cards and `GlanceMascot` (the logo as a live character: eyes follow the pointer and it blinks, but not with Reduce Motion), then cards built from small components (`ChoiceTile`, `Keycap`, `AppChip`, …) in the `Brand` colours. The window is created on demand and released on close, so the 1 s permission/login-item refresh and the blink loop only run while it's open. While it's open, Glance switches to the `.regular` activation policy (Dock icon, ⌘⇥, main menu with ⌘W/⌘Q) and back to `.accessory` on close. |
| `UpdateChecker.swift` | `AppVersion` (pure, tested `X.Y.Z` parsing and comparison) and `UpdateChecker`, which reads `tag_name` from GitHub's `releases/latest` API with an ephemeral `URLSession` and compares it with `CFBundleShortVersionString`. No timer: `checkIfDue()` runs at launch and when the menu or Settings opens, and does nothing unless automatic checks are on and the last successful check is a day old. Automatic checks never show UI (a found update appears in the menu and Settings), so nothing can steal focus from the switcher; only Check for Updates… shows an alert. The release page URL is built from the parsed version, not taken from the response, and nothing is downloaded or installed. |
| `GlobalHotkeys.swift` | `RegisterEventHotKey` wrapper. ⌘⇥ / ⌘⇧⇥ are always registered (plus ⌘` / ⌘⇧` when the same-app switcher is on); ⌘+Esc/↩/arrows/W/Q only while the panel is visible. These still fire under Secure Event Input. |
| `MenuBarIcon.swift` | Draws the logo (`Resources/Logo/glance-logo.svg`) as a template `NSImage` for the status item. Paths mirror the SVG's coordinates. |
| `HotkeyTap.swift` | Session event tap for keyDown/keyUp/flagsChanged. Re-enables itself if macOS disables it on timeout. The handler returns `true` to swallow an event. |
| `SwitcherController.swift` | The state machine (inactive ↔ active) and key bindings. Owns the model, panel and thumbnail service. `open(appOnly:)` serves both ⌘⇥ and the optional same-app switcher (modifier + `), which filters the list to `NSWorkspace.frontmostApplication` (a cached value, no IPC) and starts its tiles 30% larger (`appModeTileScale`; the layout still shrinks them to fit), but otherwise behaves the same. It also picks the panel's display and applies the display filter. |
| `WindowList.swift` | Lists layer-0 windows of regular apps on every Space, including Glance's own Settings window while it's open (the switcher panel isn't layer 0). Returns windows on the visible Spaces (z-order) and on other Spaces separately. Drops windows in no Space (helpers, minimized, inactive tabs), undrawn windows on a visible Space, untitled windows under 100×100 and titled ones under 50×50 (so short real windows like progress dialogs stay), full-screen overlays (see below), and popups: an untitled window that overlaps a larger titled window of the same app (browser address-bar suggestions, menus, extension bubbles). Skips hidden apps' windows. With `includeApps` it also returns app tiles: a `WindowInfo` with `isApp` and id `0x8000_0000 | pid` for each regular app (not Glance) with no window on any Space, which covers hidden apps and apps whose windows are all minimized or closed. The window server can't tell minimized windows from helpers, so there's no per-window entry and no AX call. Caches app icons per pid. |
| `Spaces.swift` | Read-only SkyLight lookups: the visible Space per display, all managed Spaces, which Spaces are full-screen (type 4), window IDs per Space (`SLSCopyWindowsWithOptionsAndTags`, returning front-to-back z-order), and the Spaces a window belongs to. Returns `nil` if the symbols are missing, so listing falls back to `CGWindowListCopyWindowInfo`. |
| `Displays.swift` | Pure display geometry (unit-tested in `DisplaysTests`): converts CGWindowList's top-left coordinates to AppKit's and finds the screen that holds most of a window. Used to place the panel on the active window's display and for "Only show windows on that display". |
| `WindowMRU.swift` | Recency stamps per window, updated on app activation and on Glance's own switches, plus a stamp per app (for app tiles) that isn't pruned when the app's tile isn't listed and is dropped when the app quits. Merges the lists into one most-recently-used order, pruning window stamps against the full `live` set so filtered switchers (⌘`) preserve other apps' recency. |
| `BrowserProfiles.swift` | After the panel appears, resolves Chrome and Edge profile labels on a background task using the profile button's accessibility class. Batches attribute reads per node via `AXUIElementCopyMultipleAttributeValues`, caches found labels for the window's lifetime and negative results for 30 s, skips already-fresh windows, and cancels pending work on close. |
| `ThumbnailService.swift` | ScreenCaptureKit screenshots at display pixel size, captured with bounded concurrency (up to 6 at a time in MRU order) and cached per `CGWindowID` alongside reusable `SCContentFilter`s. Starts when the panel appears (never on a quick tap) and cancels on close. Already-cached filters capture immediately with zero `SCShareableContent` wait; newly seen on-screen windows use fast `onScreenWindowsOnly: true`, falling back to `onScreenWindowsOnly: false` only for newly seen other-Space windows. Caches are pruned against every listed window (`live`), and cleared in "App icons" mode. |
| `SwitcherModel.swift` | `@Observable` model with per-tile `TileModel` objects (so selection, hover, quit-modifier, thumbnail and profile updates re-render only the 1–2 affected tiles without re-evaluating the grid), plus `SwitcherLayout`: grid sizing, panel size, tile and close-button frames, hit-testing (`hit(at:)` tells a tile from its button). In icon mode (`iconsOnly`) the "thumb" area is the icon, about 60% of a narrower tile. |
| `SwitcherView.swift` | SwiftUI grid. Tiles are placed at `SwitcherLayout.tileFrame` and keyed by window id, so a closed tile scales and fades out while the rest slide into place. Each `TileView` observes only its own `TileModel`, keeping selection, hover and thumbnail updates O(1). `TileButton` is the white close / quit button on the hovered tile. |
| `SwitcherPanel.swift` | Borderless, non-activating `NSPanel`. The system window shadow is off (it leaves a hard rim on a masked borderless window). Instead the window is `shadowMargin` larger on each side, and `PanelChrome` draws a soft layer shadow into that margin (the margin is derived from the shadow radius and offset, so the blur never gets clipped into a hard edge), then a `.popover` `NSVisualEffectView` clipped to 22 pt continuous corners (set `.inactive` while ordered out), then an appearance-aware hairline. All three use one continuous path (cached per bounds), and everything follows the system light/dark appearance. `resize(to:duration:)` animates the panel around its centre when tiles are closed. It shows at the `.popUpMenu` level; 0.1 s after appearing it checks the window server's on-screen flag once and, if it's off screen (the screen-sharing picker, see below), tells the controller, which hands ⌘⇥ to macOS; with ⌥⇥ the panel drops to `pickerSafeLevel` (23) instead. `MouseCatcher` turns mouse input into hover/click via an always-active tracking area. It's also a drag destination that reports drag hover positions but never accepts a drop. |
| `WindowFocus.swift` | Focuses Glance's own windows directly with `makeKeyAndOrderFront`. For other apps' windows it focuses one exact window: SkyLight `_SLPSSetFrontProcessWithOptions` and the make-key event records, then sets AX main and raises the window, which switches Spaces when needed. Prefetches AX elements for other-Space windows on a separate cancellable queue (so `focus` never waits behind prefetching). `close` presses a window's AX close button on its own queue, and `quit` calls `NSRunningApplication.terminate()`; both let the app ask to save changes. Choosing an app tile calls `restore`: a hidden app is unhidden and activated; otherwise `NSWorkspace.openApplication` sends the running app the Dock's "reopen" event, so it restores a minimized window or opens a new one (public APIs, no AX). Also toggles the native ⌘⇥ symbolic hotkeys, and ⌘` (symbolic hotkey 27) while the same-app switcher replaces it, remembering the wanted state so `NativeSwitcher.reassert()` can undo the system turning them back on. |
| `AXWindowResolver.swift` | Maps a `CGWindowID` to its AX element: tries `kAXWindowsAttribute` first (caching every discovered window of that app in one pass), then falls back to scanning `_AXUIElementCreateWithRemoteToken` element ids, needed for windows on other Spaces. Prefetch batches windows by pid so a single scan resolves every other-Space window of an app, checks cancellation every 32 steps, and caches misses for 15 s (explicit focus/close always retries). Elements are matched to windows with `_AXUIElementGetWindow`; both are loaded with `dlsym`, and if either is missing lookups fail and focusing falls back to `activate()`. Cached behind a lock, so the focus, prefetch and close queues can all use it; 200 ms scan budget; 100 ms per-call timeout. |

## Key decisions

- **Space-scoped window listing over `.optionAll` / Accessibility.** Calling
  `CGWindowListCopyWindowInfo(.optionAll)` enumerates thousands of off-screen
  system and helper windows (~50 ms). Instead, `WindowList` asks SkyLight
  (`SLSCopyWindowsWithOptionsAndTags`) for the window IDs on the managed Spaces
  (visible Spaces in front-to-back z-order, plus other Spaces), then fetches
  metadata for only those ~30–80 windows via public
  `CGWindowListCreateDescriptionFromArray` using zero-bridging `CFDictionary`
  lookups (~1 ms total). If the SkyLight symbol is missing, it falls back cleanly
  to `CGWindowListCopyWindowInfo` (using `.optionOnScreenOnly` alone when only
  the current Space is needed). Building the regular-app table from
  `NSWorkspace.runningApplications` and pruning the icon cache on app quit keeps
  overhead and memory minimal.
- **Full-screen overlays.** A full-screen Space also holds overlay windows that
  aren't switchable. The main one is the toolbar strip that slides down from the
  top edge: full width, about 100 pt tall, untitled, and mostly transparent. It
  showed up as an empty tile that did nothing when chosen. Real windows there
  fill the height, including both halves of Split View, so windows under half the
  tallest window in their full-screen Space are dropped.
- **Switching Spaces = raising the AX element.** Tested on macOS 26 from a
  full-screen Space. Neither `_SLPSSetFrontProcessWithOptions` nor
  `NSRunningApplication.activate()` from a background app switches Spaces. Raising
  the window's AX element does, in both directions. But `kAXWindowsAttribute`
  omits windows on other Spaces for many apps, so those elements
  are rebuilt from remote tokens: pid + `"coco"` + element id, scanned up to 6000
  (one browser window sat at id ~1500, about 50 ms). Elements inside a window map
  to its id as well, and some sit before the window, so a match also has to have
  the `AXWindow` role. To keep a
  switch instant, `open()` prefetches elements for other-Space windows in MRU
  order on the focus queue, and they're cached per window.
- **MRU across Spaces.** The z-order only covers the visible Spaces, so
  `WindowMRU` stamps the front window on every app activation (event-driven, no
  polling) and on each switch. Windows are stable-sorted by stamp. Then the slots
  held by visible-Space windows are refilled in true z-order, which also covers
  focus changes inside one app that never fire an activation. The result: a quick
  ⌘⇥ out of a full-screen video returns to the window you used before it. Logic
  is unit-tested in `WindowMRUTests`.
- **Two input paths.** The event tap gives full keyboard control, but macOS blinds
  it while **Secure Event Input** is on (a focused password field, some terminals).
  Native ⌘⇥ is disabled, so without a second path ⌘⇥ would do nothing there.
  Registered hotkeys are the supported API that keeps working in that case. They
  receive only the exact combos registered, so secure input isn't bypassed. Both
  paths call `perform(_:from:)`, which drops a duplicate of the same action from
  the other source within 50 ms. While the switcher is open, a 60 Hz check of
  `CGEventSource.flagsState` detects ⌘ release, which the tap can't see under
  secure input. It runs only while open, so idle cost stays zero.
- **Re-disabling the native ⌘⇥.** macOS can turn its ⌘⇥ symbolic hotkey back on
  (seen on macOS 27). Normally the tap swallows ⌘⇥ first, so it goes unnoticed,
  but under secure input the native switcher then wins. `NativeSwitcher.reassert()`
  checks `CGSIsSymbolicHotKeyEnabled` and disables it again. It runs on events that
  already happen (app activation, wake, session activation, Dock relaunch) and,
  deferred, after a trigger the tap didn't see first. No timer, nothing on the ⌘⇥ path.
- **Drag mode (spring-loading).** If the left mouse button is held when the switcher
  opens, a drag is assumed. The panel then waits at least `dragTapGrace` (0.25 s)
  to appear, and releasing ⌘ before it does commits like a normal quick tap, so
  "switch, then drop" needs no panel. Once the panel is up, releasing ⌘ no longer
  commits, and a bare ⇥ keeps cycling. A drag hovering a tile selects it. After `springLoadDelay` (0.45 s) the
  tile is *armed*, and it's focused only once ⌘ is released, so the window never
  jumps forward while the shortcut is held. The drag can then continue into it. Mouse-up over a tile
  focuses it; mouse-up anywhere else closes the switcher. Mouse-moved events aren't
  delivered during a drag, so drag hover (and drag end) come from the same
  open-only input poll that watches ⌘: it hit-tests the pointer each tick. That
  works for any drag, whatever its pasteboard types, and a drag that sits still
  doesn't keep overriding a selection made with ⇥. The tile under a drag that
  hasn't moved since the panel appeared isn't selected. The hovered tile is
  tracked by window id, so tiles moving after a close don't arm the wrong window.
  The panel stays a registered drag destination only to refuse drops. AppKit's own spring-loading calls `makeKeyAndOrderFront` on the window
  under a paused drag, which would bring the closed panel back, so
  `SwitcherPanel` ignores that call (the panel is only shown via `show`).
- **Settings without overhead.** Values are read at the moment they're used, so
  there are no observers on the hot path. The only eager changes are the theme
  (`NSApp.appearance`, covering the panel and Settings), the
  shortcut (re-registers the hotkeys and toggles the native ⌘⇥: disabled for
  ⌘⇥, restored for ⌥⇥) and the menu bar icon visibility. Hiding the icon leaves
  `applicationShouldHandleReopen` as the way back into Settings.
- **AX is kept off the open path.** Browser profile labels are resolved in the
  background after the panel is shown; quick switches do not start profile lookups.
  Raising and closing also run in the background: raising after the
  panel has closed, closing when you click ✕ or press W. Both run on background
  queues with a 250 ms messaging timeout.
- **Close and quit are optimistic.** The tile goes away the moment you click, then
  the window list is re-read a few times (0.5 s, 1.5 s, 3 s; up to 4 s for quit).
  Existence alone isn't enough: many apps keep a closed window off screen instead
  of destroying it, so the check uses the same `WindowList.current` filter as
  ⌘⇥. A window still listed at the last check (a cancelled "Save changes?", an
  app that refused to quit) gets its tile back, and a press that found no close
  button restores it at once with a beep. Checks are tied to the session, so they
  never touch a later switcher. The quit modifier is ⌥, or ⌘ with the ⌥⇥
  shortcut, since the shortcut's own modifier is always held.
- **Screen-sharing picker.** Chrome, Meet and others now share a window through
  macOS's own picker (owned by Control Center: bars at level 499 and a highlight
  that follows the pointer). While it's open, the window server keeps other apps'
  windows at the main-menu level (24) and above off screen, so the panel at
  `.popUpMenu` (101) was ordered in but never drawn. Levels up to 23 are allowed.
  The panel still opens at 101, so nothing changes outside the picker. A one-shot
  timer 0.1 s after it's shown (in the run loop's common modes) reads
  `kCGWindowIsOnscreen` for the panel alone (the key is absent when it's off
  screen). Checking straight after ordering in doesn't work: both that flag and
  `occlusionState` still describe the hidden panel (the flag catches up in about
  2 ms, 20 ms on the first show; occlusion takes 16 to 40 ms). If the panel is off
  screen, the picker is open:
  - **⌘⇥: hand off to macOS.** The controller closes the switcher, turns the
    native ⌘⇥, ⌘⇧⇥ and ⌘` hotkeys back on, unregisters its Carbon triggers and
    lets the tap pass every event through. If ⌘ is still held, it posts the ⇥
    again (50 ms later, at the HID level) so the native switcher gets this press.
    Glance's own panel could be dropped to level 23 instead, but the picker treats
    it as a window to share and takes its clicks, even with `sharingType = .none`.
    While handed off, a 0.5 s timer checks
    whether Control Center's "SharedContentPicker" windows are still on screen
    (names need Screen Recording; without it the check says closed, which ends
    the handoff). Once they're gone, `applyShortcut()` takes ⌘⇥ back. The timer
    runs only during a handoff, never at idle.
  - **⌥⇥: drop a level.** The native switcher is already on, so the panel drops
    to level 23, still above the Dock and floating windows, and works from the
    keyboard there.
- **The panel never becomes key.** Keyboard input comes from the event tap, so the
  frontmost app keeps focus until you commit, and dismissing restores nothing.
- **Show delay (70 ms).** A quick tap commits before the panel is ever ordered in.
  You get zero drawing and an instant switch.
- **Cached thumbnails.** The panel opens with the last known frame, and fresh
  captures swap in as they finish (typically a few ms each).
- **Precomputed geometry.** The panel frame is set once (`sizingOptions = []` on the
  hosting view), and hit-testing is arithmetic in `SwitcherLayout.index(at:)`.
- **Private APIs are optional.** They're resolved with `dlsym` at runtime. If one is
  missing, Glance falls back to `NSRunningApplication.activate()` instead of crashing.

## Known limitations

- Minimized windows and hidden apps (⌘H) get one app tile per app, not a tile per
  window: telling a minimized window from a helper would need per-app AX calls or
  observers. Reopening restores whichever window the app chooses (usually the most
  recently minimized one). Inactive native tabs aren't listed.
- Recency within an app on another Space is only as fresh as its last app
  activation (we don't run per-app AX observers, to keep idle cost at zero).
- The shortcut is limited to ⌘⇥ or ⌥⇥; there's no arbitrary shortcut recorder.
- While the screen-sharing picker is open, ⌘⇥ shows the native app switcher
  (apps, not windows), and the first press there takes about 0.1 s longer. With
  ⌥⇥, Glance's switcher works there from the keyboard only (see "Screen-sharing
  picker" above).
