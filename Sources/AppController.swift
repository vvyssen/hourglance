import Cocoa
import SwiftUI
import os

private let log = Logger(subsystem: "io.github.vvyssen.hourglance", category: "panel")

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static private(set) var shared: AppController!

    var panels: [NSScreen: ClockPanel] = [:]
    var statusItem: NSStatusItem!
    let format = ClockFormat()
    var systemPrefs = SystemClockPrefs.read()
    var styleVersion = 0
    var tickTimer: Timer?
    var nearTimer: Timer?
    var watchTimer: Timer?
    var watchUntil = Date.distantPast
    var lastStates: [NSScreen: MenuBar.State] = [:]
    /// Screens where the pointer touched the top edge while the menu bar was hidden (fullscreen or
    /// auto-hide), since the last Space change. A visible bar there is only revealed for a moment.
    /// (Not taken from the window list: Space animations show bars hidden for an instant.)
    var hidesHere: Set<NSScreen> = []
    var revealedSince: [NSScreen: Date] = [:]
    /// Screens with a notch that haven't shown a menu bar cover since the last Space change. After a
    /// switch to a fullscreen Space there, the cover comes on screen up to a second later than the
    /// menu bar window it covers.
    var awaitingCover: Set<NSScreen> = []
    var pointerZone = PointerZone.below
    var mouseMonitor: Any?
    var prefsWatcher: PrefsWatcher?
    var monitors: [Any] = []
    var appearanceObservation: NSKeyValueObservation?
    var settingsWindow: NSWindow?

    // Temporary hide
    var hiddenUntil: Date?
    var hiddenIndefinitely = false
    var isTemporarilyHidden: Bool {
        if hiddenIndefinitely { return true }
        if let t = hiddenUntil, t > Date() { return true }
        return false
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        AppController.shared = self
        NSApp.mainMenu = makeMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "clock", accessibilityDescription: "Hourglance")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        let nc = NotificationCenter.default, wnc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(prefsChanged), name: UserDefaults.didChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        nc.addObserver(self, selector: #selector(systemFormatChanged), name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(systemFormatChanged), name: .NSSystemTimeZoneDidChange, object: nil)
        nc.addObserver(self, selector: #selector(systemFormatChanged), name: .NSSystemClockDidChange, object: nil)
        wnc.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        wnc.addObserver(self, selector: #selector(appActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        wnc.addObserver(self, selector: #selector(systemFormatChanged), name: NSWorkspace.didWakeNotification, object: nil)

        scheduleTick()

        // The menu bar clock options and the global domain (24-hour time, menu bar auto-hide).
        prefsWatcher = PrefsWatcher(files: ["com.apple.menuextra.clock.plist", ".GlobalPreferences.plist"]) { [weak self] in
            self?.checkSystemPrefs(); self?.watch()
        }
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .flagsChanged]) { [weak self] e in
            self?.pointerMoved(); return e
        } as Any)

        HotKey.shared.handler = { [weak self] in self?.toggleHidden() }
        applyPrefs()
        watch()

        AppIcon.apply()
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async {
                AppIcon.apply()
                self?.styleVersion += 1      // light/dark colors may differ
                self?.refresh(checkBars: false)
            }
        }
    }

    /// Opening the app again (Finder, Spotlight, `open`) shows the settings — the way back in
    /// when the menu bar icon is turned off.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings(); return true
    }

    // MARK: Preferences

    @objc func prefsChanged() { DispatchQueue.main.async { self.applyPrefs() } }

    func applyPrefs() {
        format.rebuild(system: systemPrefs)
        styleVersion += 1
        statusItem.isVisible = Prefs.showStatusItem
        if Prefs.hotKeyEnabled { HotKey.shared.register(keyCode: Prefs.hotKeyCode, modifiers: Prefs.hotKeyMods) }
        else { HotKey.shared.unregister() }
        scheduleTick()
        watch()
    }

    @objc func systemFormatChanged() {
        NSTimeZone.resetSystemTimeZone()
        systemPrefs = SystemClockPrefs.read()
        format.rebuild(system: systemPrefs)
        styleVersion += 1
        scheduleTick()
        watch()
    }

    func checkSystemPrefs() {
        let now = SystemClockPrefs.read()
        if now != systemPrefs { systemFormatChanged() }
    }

    @objc func screensChanged() {
        MenuBar.invalidateHeights(); hidesHere = []; awaitingCover = []
        watch()
    }

    // MARK: Watching the menu bar
    //
    // There is no notification for a menu bar sliding in or out, so the Window Server's window list
    // is read only around the moments it can change, then left alone:
    //  - Space changes (an app entering/leaving fullscreen, Split View): this is what puts the clock
    //    into a new fullscreen Space. Also app switches, display changes, wake. Check for a moment,
    //    through the animation.
    //  - A hidden bar only slides in when the pointer touches the top edge of its screen: check while
    //    the pointer is there.
    //  - A bar the pointer revealed that way is only out for a moment: check until it hides again.
    //  - The system's clock / auto-hide settings change: a file event on their preference files.
    //  - Once a minute as a fallback, with the clock tick.

    enum PointerZone { case edge, bar, below }

    @objc func spaceChanged() {
        hidesHere = []; revealedSince = [:]
        awaitingCover = Set(NSScreen.screens.filter { $0.safeAreaInsets.top > 0 })
        watch()
    }

    @objc func appActivated(_ n: Notification) {
        // Some apps hide the menu bar while active (presentation modes) without changing Space.
        prefsWatcher?.rearmMissing()
        watch()
    }

    /// Checks now, then several times a second until `seconds` have passed and nothing else needs it.
    func watch(for seconds: TimeInterval = 1.5) {
        refresh()
        watchUntil = max(watchUntil, Date().addingTimeInterval(seconds))
        guard watchTimer == nil, needsWatching() else { return }
        watchTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] t in
            guard let self else { return }
            self.refresh()
            if !self.needsWatching() { t.invalidate(); self.watchTimer = nil }
        }
        watchTimer?.tolerance = 0.03
    }

    func needsWatching() -> Bool {
        if Date() < watchUntil || pointerZone == .edge { return true }
        // Revealed for a moment. Give up after 20 s (someone browsing a menu, or a bar that only looked
        // hidden mid-animation); leaving the bar with the pointer or the minute tick catches the rest.
        let now = Date()
        for s in hidesHere {
            guard lastStates[s]?.visible == true else { revealedSince[s] = nil; continue }
            let since = revealedSince[s] ?? now
            revealedSince[s] = since
            if now.timeIntervalSince(since) < 20 { return true }
        }
        return false
    }

    func pointerMoved() {
        updateInteraction()
        let p = NSEvent.mouseLocation
        var zone = PointerZone.below
        if let s = NSScreen.screens.first(where: { p.x >= $0.frame.minX && p.x <= $0.frame.maxX && p.y >= $0.frame.minY && p.y <= $0.frame.maxY }) {
            let fromTop = s.frame.maxY - p.y
            let bar = lastStates[s]?.height ?? max(s.safeAreaInsets.top, NSStatusBar.system.thickness)
            if fromTop <= 3 && lastStates[s]?.visible == false { zone = .edge; hidesHere.insert(s) }
            else if fromTop <= bar + 2 { zone = .bar }
        }
        guard zone != pointerZone else { return }
        pointerZone = zone
        watch()
    }

    // MARK: Clock

    /// Fires on the next second boundary when seconds are shown, otherwise on the next minute, so the
    /// digits are never late and the app sleeps in between. The minute tick also re-checks the menu bars.
    func scheduleTick() {
        tickTimer?.invalidate()
        let now = Date().timeIntervalSince1970
        let step: Double = format.hasSeconds ? 1 : 60
        let next = Date(timeIntervalSince1970: (floor(now / step) + 1) * step + 0.0005)
        tickTimer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            let minute = Int(Date().timeIntervalSince1970) % 60 == 0
            self.refresh(checkBars: minute && self.watchTimer == nil)
            self.scheduleTick()
        }
        tickTimer?.tolerance = 0.002
        RunLoop.main.add(tickTimer!, forMode: .common)
    }

    @objc func refresh() { refresh(checkBars: true) }

    /// `checkBars: false` only redraws the text, reusing the last menu bar states.
    func refresh(checkBars: Bool) {
        if let t = hiddenUntil, t <= Date() { hiddenUntil = nil }
        let screens = NSScreen.screens
        let checkBars = checkBars || screens.contains { lastStates[$0] == nil }
        if checkBars {
            lastStates = MenuBar.states(for: screens)
            for s in awaitingCover {
                guard let state = lastStates[s] else { continue }
                if state.covered {
                    awaitingCover.remove(s)
                } else if state.visible, state.fullscreen, !hidesHere.contains(s) {
                    // Just arrived in a fullscreen Space and the cover isn't there yet: the bar is
                    // hidden, unless the pointer is at the top edge revealing it.
                    lastStates[s]?.visible = false
                }
            }
        }
        let states = lastStates
        let text = format.string(from: Date())
        let disabled = Prefs.disabledScreens, always = Prefs.showMode == .always, hidden = isTemporarilyHidden

        for (screen, panel) in panels where !screens.contains(screen) {
            panel.close(); panels[screen] = nil
        }
        for screen in screens {
            let state = states[screen] ?? .init(visible: false, height: nil)
            let show = !hidden && !disabled.contains(screen.localizedName) && (always || !state.visible)
            let barHeight = state.height ?? max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
            guard show else {
                // A hidden panel stays ordered in, so it has to follow its screen when that moves or resizes.
                if let panel = panels[screen] {
                    panel.hide()
                    if panel.screenFrame != screen.frame {
                        panel.layout(text: text, on: screen, menuBarHeight: barHeight, styleVersion: styleVersion)
                    }
                }
                continue
            }

            var panel = panels[screen] ?? makePanel()
            if panel.isVisible, !panel.isOnActiveSpace {
                // Dropped from this Space by the system (see ClockPanel): it never gets back in, but
                // a new window joins every Space at once.
                log.info("Panel \(panel.windowNumber) is not in the current Space on \(screen.localizedName, privacy: .public); replacing it")
                panel.close()
                panel = makePanel()
            }
            panels[screen] = panel
            panel.layout(text: text, on: screen, menuBarHeight: barHeight, styleVersion: styleVersion)
            panel.show(alpha: targetAlpha(panel))
        }
        updateMouseMonitor()
        updateInteraction()
    }

    /// Follows the pointer only while something depends on it: a clock is showing (hover fade,
    /// modifier-click), or a menu bar is hidden or only revealed for a moment (top-edge reveal). On a
    /// plain desktop with every menu bar visible, mouse movement doesn't wake the app at all.
    func updateMouseMonitor() {
        let needed = panels.values.contains { $0.isShown } || lastStates.values.contains { !$0.visible } || !hidesHere.isEmpty
        if needed, mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
                self?.pointerMoved()
            }
        } else if !needed, let m = mouseMonitor {
            NSEvent.removeMonitor(m); mouseMonitor = nil
            pointerZone = .below
        }
    }

    func makePanel() -> ClockPanel {
        let p = ClockPanel()
        p.box.onClick = { [weak self] event, view in
            guard let self else { return }
            NSMenu.popUpContextMenu(self.makeQuickMenu(), with: event, for: view)
        }
        return p
    }

    // MARK: Hover fade + modifier-click

    func modifierHeld() -> Bool { NSEvent.modifierFlags.contains(Prefs.clickModifier.flag) }

    func targetAlpha(_ p: ClockPanel) -> CGFloat {
        let near = p.frame.insetBy(dx: -24, dy: -24).contains(NSEvent.mouseLocation)
        if near && modifierHeld() { return 1 }               // about to be clicked: show it fully
        guard Prefs.fade else { return 1 }
        return near ? 0.12 : 1
    }

    func updateInteraction() {
        let mouse = NSEvent.mouseLocation
        var anyNear = false
        for p in panels.values where p.isShown {
            let near = p.frame.insetBy(dx: -24, dy: -24).contains(mouse)
            anyNear = anyNear || near
            let clickable = near && modifierHeld()
            if p.ignoresMouseEvents == clickable { p.ignoresMouseEvents = !clickable }
            let a = targetAlpha(p)
            if abs(p.alphaValue - a) > 0.01 {
                NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.15; p.animator().alphaValue = a }
            }
        }
        // Modifier keys can't be observed globally without Accessibility permission, so while the
        // pointer is near a clock, poll them quickly.
        if anyNear && nearTimer == nil {
            nearTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.updateInteraction() }
        } else if !anyNear, let t = nearTimer {
            t.invalidate(); nearTimer = nil
        }
    }

    // MARK: Hide / show

    func hide(for minutes: Double?) {
        if let m = minutes {
            hiddenUntil = Date().addingTimeInterval(m * 60); hiddenIndefinitely = false
            Timer.scheduledTimer(withTimeInterval: m * 60 + 0.05, repeats: false) { [weak self] _ in self?.refresh() }
        }
        else { hiddenIndefinitely = true; hiddenUntil = nil }
        refresh(checkBars: false)
    }

    func showAgain() { hiddenIndefinitely = false; hiddenUntil = nil; refresh() }

    func toggleHidden() { isTemporarilyHidden ? showAgain() : hide(for: nil) }

    // MARK: Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for item in makeQuickMenu().items { item.menu?.removeItem(item); menu.addItem(item) }
    }

    func makeQuickMenu() -> NSMenu {
        let menu = NSMenu()
        let hk = Prefs.hotKeyEnabled ? "  \(Prefs.hotKeyDisplay)" : ""
        if isTemporarilyHidden {
            var title = "Show Clock"
            if let t = hiddenUntil {
                let f = DateFormatter(); f.timeStyle = .short
                title += " (hidden until \(f.string(from: t)))"
            }
            menu.addItem(ClosureMenuItem(title: title + hk) { [weak self] in self?.showAgain() })
        } else {
            let hideItem = NSMenuItem(title: "Hide Clock", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for (t, m) in [("For 5 Minutes", 5.0), ("For 30 Minutes", 30), ("For 1 Hour", 60)] {
                sub.addItem(ClosureMenuItem(title: t) { [weak self] in self?.hide(for: m) })
            }
            sub.addItem(ClosureMenuItem(title: "Until I Show It Again" + hk) { [weak self] in self?.hide(for: nil) })
            hideItem.submenu = sub
            menu.addItem(hideItem)
        }
        menu.addItem(.separator())
        let onlyHidden = ClosureMenuItem(title: "Only When Menu Bar Is Hidden") {
            Prefs.d.set((Prefs.showMode == .always ? ShowMode.menuBarHidden : .always).rawValue, forKey: Key.showMode)
        }
        onlyHidden.state = Prefs.showMode == .menuBarHidden ? .on : .off
        menu.addItem(onlyHidden)
        menu.addItem(.separator())
        let settings = ClosureMenuItem(title: "Settings…") { [weak self] in self?.openSettings() }
        settings.keyEquivalent = ","
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: "Quit Hourglance", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    /// Needed so ⌘C/⌘V/⌘W work in the settings window of an accessory app.
    func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem(); appItem.submenu = NSMenu()
        appItem.submenu?.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        appItem.submenu?.addItem(NSMenuItem(title: "Quit Hourglance", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        main.addItem(appItem)
        let editItem = NSMenuItem(); editItem.submenu = NSMenu(title: "Edit")
        for (t, sel, k) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                            ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            editItem.submenu?.addItem(NSMenuItem(title: t, action: Selector(sel), keyEquivalent: k))
        }
        main.addItem(editItem)
        return main
    }

    // MARK: Settings window

    func openSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            w.title = "Hourglance Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, action: @escaping () -> Void) {
        handler = action
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}
