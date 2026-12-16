import AppKit

/// One persistent Accessibility window (`AXWindow`) standing in for a single
/// Pharos window (`NSWindowTabGroup` of one or more `MainWindow` tabs).
///
/// Pharos hosts each query tab in its own `MainWindow` and joins tabs into an
/// `NSWindowTabGroup`. AppKit's default `NSApplication` accessibility
/// implementation returns whichever tab happens to be selected at that moment,
/// so opening or switching tabs swaps in a different `NSWindow` instance with a
/// different `CGWindowID`. Tiled and tabbed window managers (such as WinMux and
/// AeroSpace) track windows via `AXUIElement` identity and
/// `_AXUIElementGetWindow`, so each tab looks like a brand-new window.
///
/// This proxy binds to the `NSWindowTabGroup` rather than to any individual tab:
/// it keeps a stable `AXUIElement` identity, a stable `accessibilityIdentifier`,
/// and a stable `accessibilityWindowNumber` across tab additions, tab switches,
/// and closing the original first tab, while dynamically forwarding attributes
/// and actions to whichever `MainWindow` is currently active in the group.
@MainActor
final class TabGroupAccessibilityWindow: NSAccessibilityElement {
    /// `NSAccessibilityElement` adopts `@protocol NSAccessibility` in AppKit,
    /// not `@protocol NSAccessibilityElement` (`NSAccessibilityElementProtocol`),
    /// whose Swift optionality on `accessibilityIdentifier()` prevents direct
    /// protocol conformance on subclasses. Registering the ObjC protocol once
    /// keeps Swift's `[any NSAccessibilityElementProtocol]` bridge safe when
    /// `accessibilityChildrenInNavigationOrder()` returns this proxy.
    private static let registerElementProtocol: Void = {
        _ = class_addProtocol(TabGroupAccessibilityWindow.self, NSAccessibilityElementProtocol.self)
    }()

    private weak var tabGroup: NSWindowTabGroup?
    private var stableWindowNumber: Int
    private let stableIdentifier: String
    private var isInvalidated = false

    weak var lastReportedActiveWindow: MainWindow?
    var hasPostedCreated = false

    init(group: NSWindowTabGroup, initialWindow: MainWindow) {
        _ = Self.registerElementProtocol
        self.tabGroup = group
        self.stableWindowNumber = group.windows.first(where: { $0.windowNumber > 0 })?.windowNumber
            ?? initialWindow.windowNumber
        self.stableIdentifier = initialWindow.accessibilityIdentifier()
        self.lastReportedActiveWindow = initialWindow
        super.init()
    }

    /// The currently visible tab in this group, or the first remaining
    /// `MainWindow` if `selectedWindow` has not settled yet. Nil once the group
    /// has closed or been dissolved.
    var activeWindow: MainWindow? {
        guard !isInvalidated, let group = tabGroup else { return nil }
        if let selected = group.selectedWindow as? MainWindow {
            return selected
        }
        return group.windows.first { $0 is MainWindow } as? MainWindow
    }

    /// Mark this proxy dead when its tab group closes or merges into another.
    func invalidate() {
        isInvalidated = true
        tabGroup = nil
        lastReportedActiveWindow = nil
    }

    private var resolvedIdentifier: String {
        if !stableIdentifier.isEmpty { return stableIdentifier }
        return activeWindow?.accessibilityIdentifier() ?? ""
    }

    /// Invoked by AppKit's accessibility bridge to answer
    /// `_AXUIElementGetWindow`. Returning `-1` after invalidation causes
    /// `_AXUIElementGetWindow` to fail with `kAXErrorIllegalArgument` (-25201),
    /// matching a closed `NSWindow` (whereas `0` would report success with ID 0).
    @objc func accessibilityWindowNumber() -> Int {
        guard !isInvalidated, let active = activeWindow else { return -1 }
        if stableWindowNumber <= 0, active.windowNumber > 0 {
            stableWindowNumber = active.windowNumber
        }
        return stableWindowNumber > 0 ? stableWindowNumber : -1
    }

    // MARK: - NSAccessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { activeWindow?.accessibilityRole() ?? .window }
    override func accessibilityRoleDescription() -> String? { activeWindow?.accessibilityRoleDescription() }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { activeWindow?.accessibilitySubrole() ?? .standardWindow }
    override func accessibilityTitle() -> String? { activeWindow?.accessibilityTitle() }
    override func accessibilityIdentifier() -> String { resolvedIdentifier }
    override func accessibilityParent() -> Any? { NSApp }
    override func accessibilityWindow() -> Any? { nil }
    override func accessibilityTopLevelUIElement() -> Any? { nil }

    override func accessibilityFrame() -> NSRect { activeWindow?.accessibilityFrame() ?? .zero }
    override func setAccessibilityFrame(_ frame: NSRect) { activeWindow?.setAccessibilityFrame(frame) }

    override func isAccessibilityMain() -> Bool { activeWindow?.isAccessibilityMain() ?? false }
    override func setAccessibilityMain(_ main: Bool) { activeWindow?.setAccessibilityMain(main) }
    override func isAccessibilityFocused() -> Bool { activeWindow?.isAccessibilityFocused() ?? false }
    override func isAccessibilityMinimized() -> Bool { activeWindow?.isAccessibilityMinimized() ?? false }
    override func setAccessibilityMinimized(_ minimized: Bool) { activeWindow?.setAccessibilityMinimized(minimized) }
    override func isAccessibilityModal() -> Bool { activeWindow?.isAccessibilityModal() ?? false }

    override func accessibilityCloseButton() -> Any? { activeWindow?.accessibilityCloseButton() }
    override func accessibilityMinimizeButton() -> Any? { activeWindow?.accessibilityMinimizeButton() }
    override func accessibilityZoomButton() -> Any? { activeWindow?.accessibilityZoomButton() }
    override func accessibilityFullScreenButton() -> Any? { activeWindow?.accessibilityFullScreenButton() }
    override func accessibilityToolbarButton() -> Any? { activeWindow?.accessibilityToolbarButton() }
    override func accessibilityProxy() -> Any? { activeWindow?.accessibilityProxy() }
    override func accessibilityTitleUIElement() -> Any? { activeWindow?.accessibilityTitleUIElement() }
    override func accessibilityGrowArea() -> Any? { activeWindow?.accessibilityGrowArea() }
    override func accessibilityDefaultButton() -> Any? { activeWindow?.accessibilityDefaultButton() }
    override func accessibilityCancelButton() -> Any? { activeWindow?.accessibilityCancelButton() }
    override func accessibilityDocument() -> String? { activeWindow?.accessibilityDocument() }
    override func accessibilityActivationPoint() -> NSPoint { activeWindow?.accessibilityActivationPoint() ?? .zero }

    override func accessibilityChildren() -> [Any]? { activeWindow?.accessibilityChildren() }
    override func accessibilityChildrenInNavigationOrder() -> [any NSAccessibilityElementProtocol]? {
        activeWindow?.accessibilityChildrenInNavigationOrder()
    }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { activeWindow?.accessibilityHitTest(point) }
    override func accessibilityPerformRaise() -> Bool { activeWindow?.accessibilityPerformRaise() ?? false }

    // MARK: - Legacy attribute / action bridge

    // AppKit exposes attributes such as `AXFullScreen` and `AXSections` only
    // through the attribute-dictionary API, and once a subclass overrides
    // `accessibilitySetValue(_:forAttribute:)`, AppKit routes `AXPosition` and
    // `AXSize` writes through it too rather than `setAccessibilityFrame(_:)`.
    // Everything except identity/parentage therefore forwards directly to
    // `activeWindow` (never to `super`).

    @available(*, deprecated)
    override func accessibilityAttributeNames() -> [NSAccessibility.Attribute] {
        guard let active = activeWindow else { return [.role, .parent] }
        var names = active.accessibilityAttributeNames()
        if !resolvedIdentifier.isEmpty, !names.contains(.identifier) {
            names.append(.identifier)
        }
        return names
    }

    @available(*, deprecated)
    override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
        switch attribute {
        case .parent:
            return NSApp
        case .role:
            return activeWindow?.accessibilityAttributeValue(attribute) ?? NSAccessibility.Role.window
        case .identifier:
            let id = resolvedIdentifier
            return id.isEmpty ? nil : id
        case .window, .topLevelUIElement:
            return nil
        default:
            return activeWindow?.accessibilityAttributeValue(attribute)
        }
    }

    @available(*, deprecated)
    override func accessibilityIsAttributeSettable(_ attribute: NSAccessibility.Attribute) -> Bool {
        switch attribute {
        case .parent, .identifier, .window, .topLevelUIElement:
            return false
        default:
            return activeWindow?.accessibilityIsAttributeSettable(attribute) ?? false
        }
    }

    @available(*, deprecated)
    override func accessibilitySetValue(_ value: Any?, forAttribute attribute: NSAccessibility.Attribute) {
        switch attribute {
        case .parent, .identifier, .window, .topLevelUIElement:
            return
        default:
            activeWindow?.accessibilitySetValue(value, forAttribute: attribute)
        }
    }

    @available(*, deprecated)
    override func accessibilityActionNames() -> [NSAccessibility.Action] {
        activeWindow?.accessibilityActionNames() ?? []
    }

    @available(*, deprecated)
    override func accessibilityActionDescription(_ action: NSAccessibility.Action) -> String? {
        activeWindow?.accessibilityActionDescription(action)
    }

    @available(*, deprecated)
    override func accessibilityPerformAction(_ action: NSAccessibility.Action) {
        activeWindow?.accessibilityPerformAction(action)
    }
}

/// Application subclass that exposes one persistent accessibility window per
/// Pharos tab group (`NSWindowTabGroup` of `MainWindow`s) while passing all
/// utility, settings, and sheet windows through unchanged.
@MainActor
@objc(PharosApplication)
final class PharosApplication: NSApplication {
    private final class GroupEntry {
        weak var group: NSWindowTabGroup?
        let proxy: TabGroupAccessibilityWindow
        var selectedWindowObservation: NSKeyValueObservation?
        var windowsObservation: NSKeyValueObservation?

        init(group: NSWindowTabGroup, proxy: TabGroupAccessibilityWindow) {
            self.group = group
            self.proxy = proxy
        }

        func invalidateObservations() {
            selectedWindowObservation?.invalidate()
            selectedWindowObservation = nil
            windowsObservation?.invalidate()
            windowsObservation = nil
        }

        deinit {
            invalidateObservations()
        }
    }

    private var groupEntries: [ObjectIdentifier: GroupEntry] = [:]
    private weak var lastMainProxy: TabGroupAccessibilityWindow?
    private weak var lastFocusedProxy: TabGroupAccessibilityWindow?

    override init() {
        super.init()
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleWindowDidMove(_:)),
                           name: NSWindow.didMoveNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWindowDidResize(_:)),
                           name: NSWindow.didResizeNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWindowDidMiniaturize(_:)),
                           name: NSWindow.didMiniaturizeNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWindowDidDeminiaturize(_:)),
                           name: NSWindow.didDeminiaturizeNotification, object: nil)
        center.addObserver(self, selector: #selector(handleMainWindowTitleDidChange(_:)),
                           name: MainWindow.titleDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(handleMainWindowDidOrderFront(_:)),
                           name: MainWindow.didOrderFrontNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWindowDidBecomeMain(_:)),
                           name: NSWindow.didBecomeMainNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWindowDidBecomeKey(_:)),
                           name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWindowWillClose(_:)),
                           name: NSWindow.willCloseNotification, object: nil)
    }

    // MARK: - NSApplication Accessibility

    override func accessibilityWindows() -> [Any]? {
        pruneEmptyGroups(postSynchronously: false)
        return collapseMainWindows(super.accessibilityWindows())
    }

    override func accessibilityMainWindow() -> Any? {
        pruneEmptyGroups(postSynchronously: false)
        return mapAccessibilityWindow(super.accessibilityMainWindow())
    }

    override func accessibilityFocusedWindow() -> Any? {
        pruneEmptyGroups(postSynchronously: false)
        return mapAccessibilityWindow(super.accessibilityFocusedWindow())
    }

    override func accessibilityChildren() -> [Any]? {
        pruneEmptyGroups(postSynchronously: false)
        return collapseMainWindows(super.accessibilityChildren())
    }

    override func accessibilityChildrenInNavigationOrder() -> [any NSAccessibilityElementProtocol]? {
        pruneEmptyGroups(postSynchronously: false)
        return collapseMainWindows(super.accessibilityChildrenInNavigationOrder())
    }

    // MARK: - Proxy Mapping & Lifecycle

    private func mapAccessibilityWindow(_ element: Any?) -> Any? {
        guard let mainWindow = element as? MainWindow else { return element }
        return proxy(for: mainWindow, postSynchronously: false) ?? mainWindow
    }

    private func collapseMainWindows<T>(_ elements: [T]?) -> [T]? {
        guard let elements else { return nil }
        var seenProxies = Set<ObjectIdentifier>()
        var result: [T] = []
        result.reserveCapacity(elements.count)
        for element in elements {
            if let mainWindow = element as? MainWindow,
               let proxy = proxy(for: mainWindow, postSynchronously: false) {
                let id = ObjectIdentifier(proxy)
                if seenProxies.insert(id).inserted, let typed = proxy as? T {
                    result.append(typed)
                }
            } else {
                result.append(element)
            }
        }
        return result
    }

    private func existingProxy(for window: MainWindow) -> TabGroupAccessibilityWindow? {
        guard let group = window.tabGroup else { return nil }
        let key = ObjectIdentifier(group)
        guard let entry = groupEntries[key], entry.group === group else { return nil }
        return entry.proxy
    }

    private func proxy(for window: MainWindow, postSynchronously: Bool) -> TabGroupAccessibilityWindow? {
        guard let group = window.tabGroup else { return nil }
        let key = ObjectIdentifier(group)
        if let entry = groupEntries[key] {
            if entry.group === group {
                return entry.proxy
            }
            // Defensive cleanup in case an address was reused before pruning.
            retire(forKey: key, postSynchronously: postSynchronously)
        }
        let proxy = TabGroupAccessibilityWindow(group: group, initialWindow: window)
        let entry = GroupEntry(group: group, proxy: proxy)
        entry.selectedWindowObservation = group.observe(\.selectedWindow, options: [.new]) { [weak self] group, _ in
            MainActor.assumeIsolated {
                guard let self,
                      let entry = self.groupEntries[key],
                      entry.group === group,
                      let selected = group.selectedWindow as? MainWindow,
                      entry.proxy.lastReportedActiveWindow !== selected else { return }
                entry.proxy.lastReportedActiveWindow = selected
                NSAccessibility.post(element: entry.proxy, notification: .titleChanged)
            }
        }
        entry.windowsObservation = group.observe(\.windows, options: [.new]) { [weak self] group, _ in
            MainActor.assumeIsolated {
                guard let self,
                      let entry = self.groupEntries[key],
                      entry.group === group,
                      !group.windows.contains(where: { $0 is MainWindow }) else { return }
                self.retire(forKey: key, postSynchronously: true)
            }
        }
        groupEntries[key] = entry
        return proxy
    }

    /// Remove proxies whose `NSWindowTabGroup` has been deallocated or no
    /// longer holds any `MainWindow` (other than `closing`, because AppKit
    /// detaches a closing window from its original `NSWindowTabGroup` before
    /// posting `NSWindow.willCloseNotification`).
    private func pruneEmptyGroups(closing: MainWindow? = nil, postSynchronously: Bool) {
        var deadKeys: [ObjectIdentifier] = []
        for (key, entry) in groupEntries {
            guard let group = entry.group else {
                deadKeys.append(key)
                continue
            }
            let hasRemainingMainWindow = group.windows.contains { win in
                win is MainWindow && win !== closing
            }
            if !hasRemainingMainWindow {
                deadKeys.append(key)
            }
        }
        for key in deadKeys {
            retire(forKey: key, postSynchronously: postSynchronously)
        }
    }

    private func retire(forKey key: ObjectIdentifier, postSynchronously: Bool) {
        guard let entry = groupEntries.removeValue(forKey: key) else { return }
        entry.invalidateObservations()
        if lastMainProxy === entry.proxy { lastMainProxy = nil }
        if lastFocusedProxy === entry.proxy { lastFocusedProxy = nil }
        entry.proxy.invalidate()
        if postSynchronously {
            NSAccessibility.post(element: entry.proxy, notification: .uiElementDestroyed)
        } else {
            let proxy = entry.proxy
            DispatchQueue.main.async {
                NSAccessibility.post(element: proxy, notification: .uiElementDestroyed)
            }
        }
    }

    // MARK: - Notification Observers

    @objc private func handleWindowDidMove(_ note: Notification) {
        guard let window = note.object as? MainWindow,
              let proxy = existingProxy(for: window),
              proxy.activeWindow === window else { return }
        NSAccessibility.post(element: proxy, notification: .moved)
    }

    @objc private func handleWindowDidResize(_ note: Notification) {
        guard let window = note.object as? MainWindow,
              let proxy = existingProxy(for: window),
              proxy.activeWindow === window else { return }
        NSAccessibility.post(element: proxy, notification: .resized)
    }

    @objc private func handleWindowDidMiniaturize(_ note: Notification) {
        guard let window = note.object as? MainWindow,
              let proxy = existingProxy(for: window),
              proxy.activeWindow === window else { return }
        NSAccessibility.post(element: proxy, notification: .windowMiniaturized)
    }

    @objc private func handleWindowDidDeminiaturize(_ note: Notification) {
        guard let window = note.object as? MainWindow,
              let proxy = existingProxy(for: window),
              proxy.activeWindow === window else { return }
        NSAccessibility.post(element: proxy, notification: .windowDeminiaturized)
    }

    @objc private func handleMainWindowTitleDidChange(_ note: Notification) {
        guard let window = note.object as? MainWindow,
              let proxy = existingProxy(for: window),
              proxy.activeWindow === window else { return }
        NSAccessibility.post(element: proxy, notification: .titleChanged)
    }

    private func notifyGroupActivity(proxy: TabGroupAccessibilityWindow, activeWindow: MainWindow) {
        if !proxy.hasPostedCreated {
            proxy.hasPostedCreated = true
            proxy.lastReportedActiveWindow = activeWindow
            NSAccessibility.post(element: proxy, notification: .windowCreated)
        } else if proxy.lastReportedActiveWindow !== activeWindow {
            proxy.lastReportedActiveWindow = activeWindow
            NSAccessibility.post(element: proxy, notification: .titleChanged)
        }
    }

    @objc private func handleMainWindowDidOrderFront(_ note: Notification) {
        guard let mainWindow = note.object as? MainWindow else { return }
        pruneEmptyGroups(postSynchronously: true)
        guard let proxy = proxy(for: mainWindow, postSynchronously: true) else { return }
        notifyGroupActivity(proxy: proxy, activeWindow: mainWindow)
    }

    @objc private func handleWindowDidBecomeMain(_ note: Notification) {
        guard let mainWindow = note.object as? MainWindow else {
            lastMainProxy = nil
            return
        }
        pruneEmptyGroups(postSynchronously: true)
        guard let proxy = proxy(for: mainWindow, postSynchronously: true) else { return }
        notifyGroupActivity(proxy: proxy, activeWindow: mainWindow)
        if lastMainProxy !== proxy {
            lastMainProxy = proxy
            NSAccessibility.post(element: proxy, notification: .mainWindowChanged)
        }
    }

    @objc private func handleWindowDidBecomeKey(_ note: Notification) {
        guard let mainWindow = note.object as? MainWindow else {
            lastFocusedProxy = nil
            return
        }
        pruneEmptyGroups(postSynchronously: true)
        guard let proxy = proxy(for: mainWindow, postSynchronously: true) else { return }
        notifyGroupActivity(proxy: proxy, activeWindow: mainWindow)
        if lastFocusedProxy !== proxy {
            lastFocusedProxy = proxy
            NSAccessibility.post(element: proxy, notification: .focusedWindowChanged)
        }
    }

    @objc private func handleWindowWillClose(_ note: Notification) {
        guard let mainWindow = note.object as? MainWindow else { return }
        pruneEmptyGroups(closing: mainWindow, postSynchronously: true)
    }
}
