// Standalone tests for PharosApplication and TabGroupAccessibilityWindow:
// one persistent AXWindow per actual Pharos window (NSWindowTabGroup), across
// adding tabs, switching tabs, mutating geometry/actions, closing the first
// tab, tearing off a tab, merging windows, non-MainWindow pass-through, and
// closing the last tab. Compiled by scripts/test-window-accessibility.sh.

import AppKit
import ApplicationServices

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ out: UnsafeMutablePointer<CGWindowID>) -> AXError

private var failures = 0
private func expect(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if condition {
        print("PASS \(name)")
    } else {
        failures += 1
        let d = detail()
        print("FAIL \(name)" + (d.isEmpty ? "" : "\n  \(d)"))
    }
}

private final class ObserverRecorder {
    struct Event {
        let notification: String
        let element: AXUIElement
        let windowID: CGWindowID
        let windowIDError: AXError
    }

    var events: [Event] = []
    private var observer: AXObserver?

    init?(pid: pid_t) {
        var created: AXObserver?
        let err = AXObserverCreate(pid, { _, element, notification, refcon in
            guard let refcon else { return }
            let recorder = Unmanaged<ObserverRecorder>.fromOpaque(refcon).takeUnretainedValue()
            var wid: CGWindowID = 0
            let widErr = _AXUIElementGetWindow(element, &wid)
            recorder.events.append(Event(
                notification: notification as String,
                element: element,
                windowID: wid,
                windowIDError: widErr
            ))
        }, &created)
        guard err == .success, let created else { return nil }
        self.observer = created
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(created), .defaultMode)
    }

    deinit {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
    }

    func observe(_ element: AXUIElement, notifications: [String]) {
        guard let observer else { return }
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        for name in notifications {
            _ = AXObserverAddNotification(observer, element, name as CFString, selfPtr)
        }
    }

    func events(for element: AXUIElement) -> [Event] {
        events.filter { CFEqual($0.element, element) }
    }

    func clear() {
        events.removeAll()
    }
}

private func axAttr(_ el: AXUIElement, _ name: String) -> (AXError, AnyObject?) {
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(el, name as CFString, &value)
    return (err, value)
}

private func axWindows(of axApp: AXUIElement) -> [AXUIElement] {
    let (err, val) = axAttr(axApp, kAXWindowsAttribute)
    guard err == .success, let arr = val as? [AXUIElement] else { return [] }
    return arr
}

private func axWindowID(of el: AXUIElement) -> (AXError, CGWindowID) {
    var wid: CGWindowID = 0
    let err = _AXUIElementGetWindow(el, &wid)
    return (err, wid)
}

private func axPosition(of el: AXUIElement) -> CGPoint? {
    let (err, val) = axAttr(el, kAXPositionAttribute)
    guard err == .success, let val, CFGetTypeID(val) == AXValueGetTypeID() else { return nil }
    var pt = CGPoint.zero
    return AXValueGetValue(val as! AXValue, .cgPoint, &pt) ? pt : nil
}

private func axSize(of el: AXUIElement) -> CGSize? {
    let (err, val) = axAttr(el, kAXSizeAttribute)
    guard err == .success, let val, CFGetTypeID(val) == AXValueGetTypeID() else { return nil }
    var sz = CGSize.zero
    return AXValueGetValue(val as! AXValue, .cgSize, &sz) ? sz : nil
}

private func pump(_ seconds: TimeInterval = 0.12) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

@MainActor
private func makeMainWindow(title: String, identifier: String, rect: NSRect) -> MainWindow {
    let w = MainWindow(
        contentRect: rect,
        styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
        backing: .buffered,
        defer: false
    )
    w.title = title
    w.tabbingMode = .automatic
    w.tabbingIdentifier = "PharosWindowAXTest"
    w.collectionBehavior = [.fullScreenPrimary]
    w.isReleasedWhenClosed = false
    w.setAccessibilityIdentifier(identifier)
    let button = NSButton(title: "Child-\(title)", target: nil, action: nil)
    button.frame = NSRect(x: 20, y: 20, width: 100, height: 28)
    w.contentView?.addSubview(button)
    return w
}

@MainActor
private func runWindowAccessibilitySuite() {
    let app = PharosApplication.shared as! PharosApplication
    app.setActivationPolicy(.regular)
    app.finishLaunching()

    let axApp = AXUIElementCreateApplication(getpid())
    guard let recorder = ObserverRecorder(pid: getpid()) else {
        expect(false, "AXObserverCreate succeeds")
        return
    }
    recorder.observe(axApp, notifications: [
        kAXWindowCreatedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXUIElementDestroyedNotification,
        kAXTitleChangedNotification,
    ])

    let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1200, height: 800)
    let baseRect = NSRect(
        x: visible.minX + 60,
        y: visible.minY + 120,
        width: 520,
        height: 360
    )

    // 1. Single window + adding tabs
    let w1 = makeMainWindow(title: "Tab 1", identifier: "window.main.1", rect: baseRect)
    w1.makeKeyAndOrderFront(nil)
    pump()

    let appWins1 = app.accessibilityWindows() ?? []
    expect(appWins1.count == 1, "single MainWindow yields 1 accessibilityWindow", "count=\(appWins1.count)")
    let proxy1 = appWins1.first as? TabGroupAccessibilityWindow
    expect(proxy1 != nil, "window is wrapped in TabGroupAccessibilityWindow")
    expect(app.accessibilityMainWindow() as AnyObject === proxy1, "accessibilityMainWindow returns proxy")
    expect(app.accessibilityFocusedWindow() as AnyObject === proxy1, "accessibilityFocusedWindow returns proxy")
    let children1 = app.accessibilityChildren() ?? []
    expect(children1.contains { ($0 as AnyObject) === proxy1 } && !children1.contains { $0 is MainWindow },
           "accessibilityChildren exposes proxy instead of MainWindow")
    let navChildren1 = app.accessibilityChildrenInNavigationOrder() ?? []
    expect(navChildren1.contains { ($0 as AnyObject) === proxy1 } && !navChildren1.contains { $0 is MainWindow },
           "accessibilityChildrenInNavigationOrder exposes proxy instead of MainWindow")

    let axWins1 = axWindows(of: axApp)
    expect(axWins1.count == 1, "AXWindows has 1 element for 1 tab", "count=\(axWins1.count)")
    let axProxy1 = axWins1[0]
    let (widErr1, wid1) = axWindowID(of: axProxy1)
    expect(widErr1 == .success && wid1 == CGWindowID(w1.windowNumber),
           "_AXUIElementGetWindow matches first tab windowNumber",
           "err=\(widErr1.rawValue) wid=\(wid1) expected=\(w1.windowNumber)")
    expect((axAttr(axProxy1, kAXIdentifierAttribute).1 as? String) == "window.main.1",
           "AXIdentifier matches initial window")
    expect((axAttr(axProxy1, kAXTitleAttribute).1 as? String) == "Tab 1",
           "AXTitle reflects active Tab 1")
    expect(axAttr(axApp, kAXMainWindowAttribute).1.map { CFEqual(axProxy1, $0 as! AXUIElement) } == true,
           "AXMainWindow equals proxy")
    expect(axAttr(axApp, kAXFocusedWindowAttribute).1.map { CFEqual(axProxy1, $0 as! AXUIElement) } == true,
           "AXFocusedWindow equals proxy")
    expect(recorder.events(for: axProxy1).contains { $0.notification == kAXWindowCreatedNotification },
           "AXWindowCreated posted on proxy for first tab")

    if let proxy1 {
        recorder.observe(axProxy1, notifications: [
            kAXTitleChangedNotification,
            kAXMovedNotification,
            kAXResizedNotification,
            kAXUIElementDestroyedNotification,
        ])
        _ = proxy1
    }
    recorder.clear()

    let w2 = makeMainWindow(title: "Tab 2", identifier: "window.main.2", rect: baseRect)
    w1.addTabbedWindow(w2, ordered: .above)
    w2.makeKeyAndOrderFront(nil)
    pump()

    let w3 = makeMainWindow(title: "Tab 3", identifier: "window.main.3", rect: baseRect)
    w2.addTabbedWindow(w3, ordered: .above)
    w3.makeKeyAndOrderFront(nil)
    pump()

    let appWinsAfterTabs = app.accessibilityWindows() ?? []
    expect(appWinsAfterTabs.count == 1 && (appWinsAfterTabs.first as AnyObject) === proxy1,
           "adding tabs keeps the single identical TabGroupAccessibilityWindow")
    let axWinsAfterTabs = axWindows(of: axApp)
    expect(axWinsAfterTabs.count == 1 && CFEqual(axWinsAfterTabs[0], axProxy1),
           "AXWindows still has 1 CFEqual AXUIElement across 3 tabs")
    expect(axWindowID(of: axWinsAfterTabs[0]).1 == wid1,
           "_AXUIElementGetWindow stays equal to initial windowNumber across 3 tabs")
    expect((axAttr(axProxy1, kAXIdentifierAttribute).1 as? String) == "window.main.1",
           "AXIdentifier stays window.main.1 across 3 tabs")
    expect((axAttr(axProxy1, kAXTitleAttribute).1 as? String) == "Tab 3",
           "AXTitle dynamically tracks Tab 3")
    expect(!recorder.events(for: axProxy1).contains { $0.notification == kAXWindowCreatedNotification },
           "no AXWindowCreated posted on proxy when adding tabs")

    // 2. Switching tabs + title/subtitle notifications
    recorder.clear()
    w1.tabGroup?.selectedWindow = w1
    w1.makeKeyAndOrderFront(nil)
    pump()
    expect((axAttr(axProxy1, kAXTitleAttribute).1 as? String) == "Tab 1",
           "switching to Tab 1 updates AXTitle")
    expect(recorder.events(for: axProxy1).contains { $0.notification == kAXTitleChangedNotification },
           "switching tabs posts AXTitleChanged on proxy")

    recorder.clear()
    w2.tabGroup?.selectedWindow = w2
    w2.makeKeyAndOrderFront(nil)
    pump()
    expect((axAttr(axProxy1, kAXTitleAttribute).1 as? String) == "Tab 2",
           "switching to Tab 2 updates AXTitle")
    expect(recorder.events(for: axProxy1).contains { $0.notification == kAXTitleChangedNotification },
           "switching to Tab 2 posts AXTitleChanged on proxy")

    recorder.clear()
    w2.title = "Tab 2 Edited"
    pump(0.05)
    expect((axAttr(axProxy1, kAXTitleAttribute).1 as? String) == "Tab 2 Edited",
           "active tab title edit updates AXTitle")
    expect(recorder.events(for: axProxy1).contains { $0.notification == kAXTitleChangedNotification },
           "active tab title edit posts AXTitleChanged on proxy")

    recorder.clear()
    w2.subtitle = "db · public"
    pump(0.05)
    expect(recorder.events(for: axProxy1).contains { $0.notification == kAXTitleChangedNotification },
           "active tab subtitle edit posts AXTitleChanged on proxy")

    recorder.clear()
    w1.title = "Background Edited"
    pump(0.05)
    expect(!recorder.events(for: axProxy1).contains { $0.notification == kAXTitleChangedNotification },
           "background tab title edit does NOT post AXTitleChanged on proxy")
    w1.title = "Tab 1"

    // 3. Mutating geometry & actions through AX while non-first tab (w2) is selected
    let sizeBeforeMove = axSize(of: axProxy1)
    var targetPos = CGPoint(
        x: visible.minX + 140,
        y: (NSScreen.main?.frame.maxY ?? 900) - visible.maxY + 80
    )
    let posErr = AXUIElementSetAttributeValue(axProxy1, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &targetPos)!)
    pump()
    let posAfterMove = axPosition(of: axProxy1)
    let sizeAfterMove = axSize(of: axProxy1)
    expect(posErr == .success && posAfterMove == targetPos && sizeAfterMove == sizeBeforeMove,
           "AXPosition moves active tab and preserves size",
           "err=\(posErr.rawValue) target=\(targetPos) got=\(String(describing: posAfterMove)) sizeBefore=\(String(describing: sizeBeforeMove)) sizeAfter=\(String(describing: sizeAfterMove))")

    var targetSize = CGSize(width: 640, height: 440)
    let sizeErr = AXUIElementSetAttributeValue(axProxy1, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &targetSize)!)
    pump()
    let posAfterResize = axPosition(of: axProxy1)
    let sizeAfterResize = axSize(of: axProxy1)
    expect(sizeErr == .success && sizeAfterResize == targetSize && posAfterResize == posAfterMove,
           "AXSize resizes active tab and preserves top-left AXPosition",
           "err=\(sizeErr.rawValue) target=\(targetSize) gotSize=\(String(describing: sizeAfterResize)) posBefore=\(String(describing: posAfterMove)) posAfter=\(String(describing: posAfterResize))")

    let raiseErr = AXUIElementPerformAction(axProxy1, kAXRaiseAction as CFString)
    pump()
    expect(raiseErr == .success && w2.tabGroup?.selectedWindow === w2,
           "AXRaise succeeds and keeps Tab 2 selected",
           "err=\(raiseErr.rawValue) selected=\(w2.tabGroup?.selectedWindow?.title ?? "nil")")

    let (fsErr, fsVal) = axAttr(axProxy1, "AXFullScreen")
    var fsSettable: DarwinBoolean = false
    let fsSettableErr = AXUIElementIsAttributeSettable(axProxy1, "AXFullScreen" as CFString, &fsSettable)
    expect(fsErr == .success && (fsVal as? Bool) == false && fsSettableErr == .success && fsSettable.boolValue,
           "AXFullScreen is present, readable, and settable")

    let minSetErr = AXUIElementSetAttributeValue(axProxy1, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
    pump(0.2)
    expect(minSetErr == .success && (axAttr(axProxy1, kAXMinimizedAttribute).1 as? Bool) == true && w2.isMiniaturized,
           "AXMinimized=true miniaturizes active tab")
    let deminSetErr = AXUIElementSetAttributeValue(axProxy1, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    pump(0.2)
    expect(deminSetErr == .success && (axAttr(axProxy1, kAXMinimizedAttribute).1 as? Bool) == false && !w2.isMiniaturized,
           "AXMinimized=false deminiaturizes active tab")

    let (kidsErr, kidsVal) = axAttr(axProxy1, kAXChildrenAttribute)
    let kids = kidsVal as? [AXUIElement] ?? []
    expect(kidsErr == .success && !kids.isEmpty,
           "AXChildren forwards to active tab's children", "count=\(kids.count)")

    // 4. Closing first tab (w1) while w2 and w3 remain open
    recorder.clear()
    w1.close()
    pump()
    let appWinsAfterCloseFirst = app.accessibilityWindows() ?? []
    expect(appWinsAfterCloseFirst.count == 1 && (appWinsAfterCloseFirst.first as AnyObject) === proxy1,
           "closing first tab keeps the exact same TabGroupAccessibilityWindow")
    let axWinsAfterCloseFirst = axWindows(of: axApp)
    expect(axWinsAfterCloseFirst.count == 1 && CFEqual(axWinsAfterCloseFirst[0], axProxy1),
           "closing first tab keeps the exact same CFEqual AXUIElement")
    expect(axWindowID(of: axWinsAfterCloseFirst[0]) == (.success, wid1),
           "closing first tab keeps original CGWindowID")
    expect(!recorder.events(for: axProxy1).contains { $0.notification == kAXUIElementDestroyedNotification },
           "closing first tab does NOT post AXUIElementDestroyed on proxy")

    // 5. Tearing off a tab (moveTabToNewWindow) produces 2 distinct persistent proxies
    w3.moveTabToNewWindow(nil)
    w3.makeKeyAndOrderFront(nil)
    pump(0.2)

    let appWinsSplit = app.accessibilityWindows() ?? []
    expect(appWinsSplit.count == 2, "moveTabToNewWindow produces 2 accessibilityWindows", "count=\(appWinsSplit.count)")
    let axWinsSplit = axWindows(of: axApp)
    expect(axWinsSplit.count == 2, "AXWindows has 2 elements after tear-off", "count=\(axWinsSplit.count)")
    let hasOriginal = axWinsSplit.contains { CFEqual($0, axProxy1) }
    let axProxy2 = axWinsSplit.first { !CFEqual($0, axProxy1) }
    expect(hasOriginal && axProxy2 != nil, "original proxy survives alongside a distinct new proxy")
    if let axProxy2 {
        let (wid2Err, wid2) = axWindowID(of: axProxy2)
        expect(wid2Err == .success && wid2 != wid1 && wid2 != 0,
               "torn-off window has distinct CGWindowID", "wid1=\(wid1) wid2=\(wid2)")
        expect((axAttr(axProxy2, kAXIdentifierAttribute).1 as? String) == "window.main.3",
               "torn-off window carries its own AXIdentifier")
    }

    // 6. Merging windows (mergeAllWindows) collapses back to 1 proxy & destroys dissolved proxy
    if let axProxy2 {
        recorder.observe(axProxy2, notifications: [kAXUIElementDestroyedNotification])
    }
    recorder.clear()
    w2.makeKeyAndOrderFront(nil)
    pump(0.1)
    w2.mergeAllWindows(nil)
    pump(0.2)

    let axWinsMerged = axWindows(of: axApp)
    expect(axWinsMerged.count == 1, "mergeAllWindows collapses back to 1 AXWindow", "count=\(axWinsMerged.count)")
    expect(CFEqual(axWinsMerged[0], axProxy1), "surviving proxy is the target group's proxy")
    if let axProxy2 {
        let (deadErr, deadWid) = axWindowID(of: axProxy2)
        expect(deadErr != .success && deadWid == 0,
               "dissolved proxy is invalidated (_AXUIElementGetWindow fails)",
               "err=\(deadErr.rawValue) wid=\(deadWid)")
        expect(recorder.events(for: axProxy2).contains { $0.notification == kAXUIElementDestroyedNotification },
               "dissolved proxy posts AXUIElementDestroyed")
    }

    // 7. Non-MainWindow windows & sheets pass through unchanged
    let utility = NSWindow(
        contentRect: NSRect(x: visible.minX + 100, y: visible.minY + 100, width: 320, height: 220),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: false
    )
    utility.title = "Utility"
    utility.tabbingMode = .disallowed
    utility.isReleasedWhenClosed = false
    utility.makeKeyAndOrderFront(nil)
    pump()

    let appWinsWithUtility = app.accessibilityWindows() ?? []
    expect(appWinsWithUtility.count == 2, "MainWindow group + plain NSWindow = 2 windows")
    expect(appWinsWithUtility.contains { ($0 as AnyObject) === utility }
           && appWinsWithUtility.contains { ($0 as AnyObject) === proxy1 },
           "plain NSWindow passes through unwrapped alongside proxy")
    expect(app.accessibilityMainWindow() as AnyObject === utility,
           "accessibilityMainWindow passes utility NSWindow through")
    expect(app.accessibilityFocusedWindow() as AnyObject === utility,
           "accessibilityFocusedWindow passes utility NSWindow through")
    utility.close()
    pump()

    // Sheet attached to active MainWindow
    w2.makeKeyAndOrderFront(nil)
    pump()
    let sheet = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    sheet.title = "Sheet"
    w2.beginSheet(sheet) { _ in }
    pump(0.2)
    expect(app.accessibilityFocusedWindow() as AnyObject === sheet,
           "accessibilityFocusedWindow returns attached sheet directly")
    expect(app.accessibilityMainWindow() as AnyObject === proxy1,
           "accessibilityMainWindow still returns parent group proxy while sheet is open")
    w2.endSheet(sheet)
    pump()

    // 8. Closing the last tab invalidates proxy and posts AXUIElementDestroyed
    recorder.clear()
    w2.close()
    w3.close()
    pump(0.2)

    let appWinsFinal = app.accessibilityWindows() ?? []
    expect(appWinsFinal.isEmpty, "all MainWindows closed leaves 0 accessibilityWindows", "count=\(appWinsFinal.count)")
    let axWinsFinal = axWindows(of: axApp)
    expect(axWinsFinal.isEmpty, "AXWindows is empty after closing last tab", "count=\(axWinsFinal.count)")
    let (finalErr, finalWid) = axWindowID(of: axProxy1)
    expect(finalErr != .success && finalWid == 0,
           "closed group proxy returns error from _AXUIElementGetWindow",
           "err=\(finalErr.rawValue) wid=\(finalWid)")
    expect(recorder.events(for: axProxy1).contains { $0.notification == kAXUIElementDestroyedNotification },
           "closing last tab posts AXUIElementDestroyed on proxy")
}

func runTests() {
    MainActor.assumeIsolated { runWindowAccessibilitySuite() }
    if failures == 0 {
        print("\nAll window accessibility tests passed.")
    } else {
        print("\n\(failures) failure(s).")
        exit(1)
    }
}
