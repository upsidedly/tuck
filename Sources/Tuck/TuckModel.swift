import AppKit
import ApplicationServices
import Observation
import NativeVisibility
import ServiceManagement
import TuckCore
import UniformTypeIdentifiers

@MainActor @Observable
final class TuckModel {
    static let host = "dev.matthew.tuck"
    private(set) var layout: MenuLayout
    private(set) var apps: [TuckedApp] {
        get { layout.apps }
        set { layout.apps = newValue }
    }
    private(set) var delay: AutoHideDelay
    private(set) var pocketStyle: PocketStyle
    private(set) var isRevealed = false
    private(set) var isApplying = false
    private(set) var isReordering = false
    private(set) var shortcutAvailable = false
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var hasAccessibility = AXIsProcessTrusted()
    private(set) var hasScreenRecording = CGPreflightScreenCaptureAccess()
    private(set) var isCapturingIcons = false
    private(set) var glyphRecords: [MenuGlyphRecord] = []
    private(set) var glyphImages: [String: NSImage] = [:]
    private(set) var detectedApps: [TuckedApp] = []
    private(set) var menuIcons: [MenuIcon] = []
    private(set) var isReadingMenu = false
    private(set) var menuReadFailed = false
    private var runningBundleIDs: Set<String> = []
    private(set) var previousLayout: MenuLayout?
    private var observedVisibleOrder: [String] = []
    private var visibilityError: String?
    private var actionError: String?
    private var iconCaptureError: String?
    private var orderingError: String?
    var settingsOpen = false
    var onChange: (() -> Void)?
    var onRequestSettings: (() -> Void)?
    var isPointerInPocket: (() -> Bool)?

    @ObservationIgnored private let session = TKVisibilitySession()
    @ObservationIgnored private let catalog = MenuCatalog()
    @ObservationIgnored private let glyphStore = MenuGlyphStore()
    @ObservationIgnored private let menuTracker = NativeMenuTracker()
    @ObservationIgnored private let menuDrag = MenuBarDragController()
    @ObservationIgnored private let hotKey = HotKey()
    @ObservationIgnored private let clockBridge = ClockActivationBridge()
    @ObservationIgnored private var clockHandoff = false
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private var activationTask: Task<Void, Never>?
    @ObservationIgnored private var glyphTask: Task<Void, Never>?
    @ObservationIgnored private var cacheTask: Task<Void, Never>?
    @ObservationIgnored private var orderingTask: Task<Void, Never>?
    @ObservationIgnored private var orderGeneration = 0
    @ObservationIgnored private var orderRequested = false
    @ObservationIgnored private var glyphGeneration = 0
    @ObservationIgnored private var glyphRefreshRequested = false
    @ObservationIgnored private var captureRetryAfter: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var actionGeneration = 0
    @ObservationIgnored private var temporaryApp: String?
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private let defaults: UserDefaults

    var pocketApps: [TuckedApp] { VisibilityPolicy.pocketApps(apps, host: Self.host, running: runningBundleIDs) }
    var hiddenCount: Int { pocketApps.count }
    var managedCount: Int { apps.filter { $0.visibility != .show }.count }
    var isSupported: Bool { session.isSupported }
    var errorMessage: String? { visibilityError ?? actionError ?? orderingError ?? iconCaptureError }
    var layoutApps: [TuckedApp] { VisibilityPolicy.normalized(apps + detectedApps, host: Self.host) }
    private var editableLayout: MenuLayout {
        let merged = MenuLayout(apps: layoutApps,
            alwaysShowOrder: layout.alwaysShowOrder.isEmpty ? observedVisibleOrder : layout.alwaysShowOrder,
            host: Self.host)
        return MenuLayout(apps: merged.apps, alwaysShowOrder: merged.row(.show, host: Self.host), host: Self.host)
    }
    func layoutIDs(for rule: IconVisibility) -> [String] { editableLayout.row(rule, host: Self.host) }
    var pocketItems: [PocketItem] {
        pocketApps.flatMap { app -> [PocketItem] in
            let records = hasScreenRecording ? glyphRecords.filter { $0.owner == app.id && glyphImages[$0.key] != nil } : []
            let live = entries(for: app)
            if live.count > records.count {
                let keys = MenuItemIdentity.keys(owner: app.id, identifiers: live.map(\.identifier))
                return zip(keys, live).map { key, icon in
                    PocketItem(app: app, key: key, label: icon.label, image: hasScreenRecording ? glyphImages[key] : nil)
                }
            }
            if records.isEmpty { return [PocketItem(app: app, key: nil, label: nil, image: nil)] }
            return records.map {
                PocketItem(app: app, key: $0.key, label: $0.label, image: glyphImages[$0.key])
            }
        }
    }

    func menuImage(for app: TuckedApp) -> NSImage? {
        guard hasScreenRecording, let record = glyphRecords.first(where: { $0.owner == app.id && glyphImages[$0.key] != nil }) else { return nil }
        return glyphImages[record.key]
    }

    func menuLabel(for app: TuckedApp) -> String {
        if app.systemItem != nil { return app.name }
        let liveLabels = entries(for: app).map(\.label)
        let labels = liveLabels.isEmpty ? glyphRecords.filter { $0.owner == app.id }.map(\.label) : liveLabels
        let names = Set(labels.filter { !$0.isEmpty && $0 != "Menu icon" && !$0.hasPrefix("com.") })
        return labels.count == 1 && names.count == 1 ? names.first ?? app.name : app.name
    }

    func menuHelp(for app: TuckedApp) -> String {
        let label = menuLabel(for: app)
        return label == app.name ? label : "\(label) · \(app.name)"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let decoded = defaults.data(forKey: "layout").flatMap { try? JSONDecoder().decode(MenuLayout.self, from: $0) }
        let legacy = defaults.data(forKey: "apps").flatMap { try? JSONDecoder().decode([TuckedApp].self, from: $0) } ?? []
        layout = MenuLayout(apps: decoded?.apps ?? legacy, alwaysShowOrder: decoded?.alwaysShowOrder ?? [], host: Self.host)
        delay = AutoHideDelay(rawValue: defaults.integer(forKey: "autoHideDelay")) ?? .off
        pocketStyle = defaults.string(forKey: "pocketStyle").flatMap(PocketStyle.init(rawValue:)) ?? .black
        defaults.removeObject(forKey: "menuPositionBookmark")
    }

    func start() {
        clockBridge.shouldBridge = { [weak self] in self?.hasAccessibility == true && (self?.managedCount ?? 0) > 0 }
        clockBridge.clockFrame = { [weak self] in self?.menuIcons.first(where: { $0.identifier == "com.apple.menuextra.clock" })?.frame }
        clockBridge.pressClock = { [weak self] in
            guard let self, let clock = self.menuIcons.first(where: { $0.identifier == "com.apple.menuextra.clock" }) else { return false }
            return await self.catalog.press(id: clock.id) == AXError.success.rawValue
        }
        clockBridge.prepareHandoff = { [weak self] in
            guard let self else { return }
            let wasTemporary = self.temporaryApp != nil
            self.cancelGlyphCapture(); self.cancelNativeMenu(); self.cancelMenuOrder()
            self.hide()
            self.actionError = nil
            if wasTemporary { self.applyNativeVisibility() }
        }
        clockBridge.releaseRestriction = { [weak self] in
            guard let self else { return }
            self.clockHandoff = true
            self.applyNativeVisibility()
        }
        clockBridge.restoreRestriction = { [weak self] in
            guard let self else { return }
            self.clockHandoff = false
            self.applyNativeVisibility()
        }
        clockBridge.waitForRestoration = { [weak self] in
            for _ in 0..<100 {
                guard let self, !Task.isCancelled else { return false }
                if !self.isApplying { return self.visibilityError == nil }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            }
            return false
        }
        clockBridge.reportError = { [weak self] error in self?.actionError = error; self?.onChange?() }
        hotKey.onPress = { [weak self] in self?.toggle() }
        shortcutAvailable = hotKey.register()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didWakeNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshMenuApps(restoreVisibility: name == NSWorkspace.didWakeNotification) }
            })
        }
        refreshMenuApps(restoreVisibility: true)
        discoveryTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = self?.settingsOpen == true || self?.isRevealed == true ? 2 : 5
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                guard let self else { return }
                // A read must not replace the AX action cache during a native
                // menu activation, capture, reorder, or an unfinished read.
                if !self.isReadingMenu {
                    self.refreshMenuApps()
                }
            }
        }
        cacheTask = Task { [weak self] in
            guard let self else { return }
            let cached = await self.glyphStore.load()
            guard !Task.isCancelled else { return }
            self.installGlyphs(cached)
            self.onChange?()
            if self.hasScreenRecording { self.refreshMenuGlyphs() }
        }
    }

    func stop() {
        clockBridge.stop()
        clockHandoff = false
        generation += 1; actionGeneration += 1; refreshGeneration += 1; glyphGeneration += 1
        deadline?.cancel(); timer?.cancel(); refreshTask?.cancel(); activationTask?.cancel()
        discoveryTask?.cancel(); discoveryTask = nil
        glyphTask?.cancel(); cacheTask?.cancel()
        cancelMenuOrder()
        menuTracker.stop()
        session.showAll()
        hotKey.unregister()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
    }

    func toggle() { isRevealed ? hide() : show() }

    func openNotificationCenter() { clockBridge.activate() }

    func show() {
        refreshMenuApps()
        guard hiddenCount > 0, hasAccessibility else { onRequestSettings?(); return }
        if isReordering {
            cancelMenuOrder()
            orderRequested = true
        }
        isRevealed = true
        onChange?()
        scheduleAutoHide()
    }

    func hide() {
        timer?.cancel(); timer = nil
        isRevealed = false
        onChange?()
        applyMenuOrderIfNeeded()
    }

    func retry() {
        actionError = nil
        orderRequested = !layout.alwaysShowOrder.isEmpty
        applyNativeVisibility()
        refreshMenuApps()
        refreshMenuGlyphs(force: true)
    }

    // Pocket is a separate bar. Only a menu action or a missing-icon capture
    // temporarily exposes one Show-in-Bar owner in the native bar.
    private func applyNativeVisibility() {
        deadline?.cancel(); deadline = nil
        generation += 1
        let revision = generation
        visibilityError = nil
        if clockHandoff {
            session.showAll()
            isApplying = false
            onChange?()
            return
        }
        let rules = VisibilityPolicy.nativeRules(apps, hasAccessibility: hasAccessibility)
        if VisibilityPolicy.suppressedItems(apps: rules, host: Self.host, temporarilyVisible: temporaryApp).isEmpty {
            session.showAll()
            isApplying = false
            onChange?()
            applyMenuOrderIfNeeded()
            return
        }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let allowed = VisibilityPolicy.allowedBundles(running: running, apps: rules, host: Self.host, temporarilyVisible: temporaryApp)
        let systemItems = VisibilityPolicy.allowedSystemItems(apps: rules, host: Self.host, temporarilyVisible: temporaryApp).map { NSNumber(value: $0) }
        isApplying = true
        onChange?()
        session.showOnlyBundleIdentifiers(allowed, allowedSystemItems: systemItems) { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, self.generation == revision else { return }
                self.deadline?.cancel(); self.deadline = nil
                self.isApplying = false
                self.visibilityError = error?.localizedDescription
                self.onChange?()
                if error == nil { self.applyMenuOrderIfNeeded() }
            }
        }
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, self.generation == revision, self.isApplying else { return }
            self.generation += 1
            self.session.cancelPendingChange()
            self.isApplying = false
            self.visibilityError = "The menu bar did not respond. Try again."
            self.onChange?()
        }
    }

    func entries(for app: TuckedApp) -> [MenuIcon] {
        menuIcons.filter { matches($0, app: app) }
    }

    func isRunning(_ app: TuckedApp) -> Bool {
        owner(for: app) != nil
    }

    private func owner(for app: TuckedApp) -> NSRunningApplication? {
        if let system = app.systemItem {
            if let item = menuIcons.first(where: { $0.systemItem == system }),
               let owner = NSRunningApplication(processIdentifier: item.pid) { return owner }
            return app.ownerBundleID.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
        }
        return NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first
    }

    private func matches(_ icon: MenuIcon, app: TuckedApp) -> Bool {
        if let system = app.systemItem { return icon.systemItem == system }
        return icon.ownerBundleID == app.id
    }

    private func readMenuIcons(for app: TuckedApp? = nil) async -> [MenuIcon] {
        let running = NSWorkspace.shared.runningApplications
        let agent = running.first(where: { $0.bundleIdentifier == "com.apple.MenuBarAgent" })?.processIdentifier
        let clients = app.flatMap { owner(for: $0).map { [$0.processIdentifier] } } ?? running.map(\.processIdentifier)
        let owners = Dictionary(uniqueKeysWithValues: running.compactMap { app in app.bundleIdentifier.map { (app.processIdentifier, $0) } })
        return await catalog.read(agentPID: agent, clientPIDs: clients, owners: owners)
    }

    private func relatedMenuOwners(for app: TuckedApp) -> Set<pid_t> {
        let bundles: Set<String>
        switch app.systemItem {
        case .battery, .bluetooth, .displays, .sound, .wifi, .screenMirroring:
            bundles = ["com.apple.controlcenter"]
        case .siri: bundles = ["com.apple.Siri", "com.apple.campo"]
        case .spotlight: bundles = ["com.apple.campo", "com.apple.Spotlight"]
        case .inputSource: bundles = ["com.apple.TextInputMenuAgent"]
        case nil: bundles = []
        }
        return Set(NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier.map { bundles.contains($0) } == true }.map(\.processIdentifier))
    }

    func openMenu(for item: PocketItem) {
        let app = item.app
        guard apps.contains(where: { $0.id == app.id && $0.visibility == .hide }), hasAccessibility,
              let pid = owner(for: app)?.processIdentifier else { return }
        cancelGlyphCapture()
        cancelDiscoveryRead()
        cancelNativeMenu()
        let revision = actionGeneration
        actionError = nil
        temporaryApp = app.id
        applyNativeVisibility()
        activationTask = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<100 where self.isApplying {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard !Task.isCancelled, self.actionGeneration == revision else { return }
            guard self.visibilityError == nil, !self.isApplying else { self.finishNativeMenu(); return }
            let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first?.processIdentifier
            var selected: MenuIcon?
            // Native placement can settle after its assertion callback.
            for _ in 0..<6 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                let icons = await self.readMenuIcons(for: app)
                guard !Task.isCancelled, self.actionGeneration == revision else { return }
                let owned = icons.filter { self.matches($0, app: app) }
                let keys = MenuItemIdentity.keys(owner: app.id, identifiers: owned.map(\.identifier))
                selected = MenuItemIdentity.selection(keys: keys, labels: owned.map(\.label),
                    key: item.key, label: item.label).map { owned[$0] }
                if let frame = selected?.frame, Self.isOnMenuBar(frame) { break }
            }
            guard let selected else {
                self.finishNativeMenu()
                self.actionError = "\(app.name)’s menu icon is unavailable. Refresh the layout and try again."
                return
            }
            let related = self.relatedMenuOwners(for: app)
            let baseline = NativeMenuTracker.windows(pid: pid, agentPID: agent, relatedPIDs: related)
            let result = await self.catalog.press(id: selected.id)
            guard !Task.isCancelled, self.actionGeneration == revision else { return }
            // Never press twice after an ambiguous AX result: it could execute
            // a capture or toggle action twice.
            if result != AXError.success.rawValue {
                self.actionError = "Couldn’t open \(app.name)’s menu (\(result))."
            }
            self.hide()
            self.menuTracker.start(pid: pid, agentPID: agent, relatedPIDs: related, baseline: baseline) { [weak self] in
                guard let self, self.actionGeneration == revision else { return }
                self.finishNativeMenu()
            }
        }
    }

    private func cancelNativeMenu() {
        actionGeneration += 1
        activationTask?.cancel(); activationTask = nil
        menuTracker.stop()
        temporaryApp = nil
    }

    private func finishNativeMenu() {
        cancelNativeMenu()
        applyNativeVisibility()
    }

    func move(_ app: TuckedApp, to rule: IconVisibility, before target: String? = nil) {
        guard VisibilityPolicy.canHide(app.id, host: Self.host) else { return }
        let current = editableLayout
        let next = current.moving(id: app.id, to: rule, before: target, host: Self.host)
        guard next != current else { return }
        previousLayout = current
        layout = next
        layoutChanged()
    }

    func canShift(id: String, by offset: Int) -> Bool {
        guard offset == -1 || offset == 1, let app = layoutApps.first(where: { $0.id == id }),
              let index = layoutIDs(for: app.visibility).firstIndex(of: id) else { return false }
        return layoutIDs(for: app.visibility).indices.contains(index + offset)
    }

    func shift(id: String, by offset: Int) {
        let current = editableLayout
        let next = current.shifting(id: id, by: offset, host: Self.host)
        guard next != current else { return }
        previousLayout = current
        layout = next
        layoutChanged()
    }

    func undoLayoutChange() {
        guard let previousLayout else { return }
        layout = previousLayout
        self.previousLayout = nil
        layoutChanged()
    }

    @discardableResult
    func move(id: String, to rule: IconVisibility, before target: String? = nil) -> Bool {
        guard let app = layoutApps.first(where: { $0.id == id }) else { return false }
        move(app, to: rule, before: target)
        return true
    }

    func remove(id: String) {
        guard VisibilityPolicy.canHide(id, host: Self.host) else { return }
        previousLayout = layout
        layout = layout.removing(id: id, host: Self.host)
        layoutChanged()
    }

    private func layoutChanged() {
        cancelMenuOrder()
        orderingError = nil
        orderRequested = !layout.alwaysShowOrder.isEmpty
        cancelGlyphCapture()
        cancelNativeMenu()
        if hiddenCount == 0 { isRevealed = false }
        persist()
        applyNativeVisibility()
        scheduleAutoHide()
        if hasScreenRecording { refreshMenuGlyphs() }
    }

    private func cancelMenuOrder() {
        orderGeneration += 1
        orderingTask?.cancel(); orderingTask = nil
        menuDrag.cancel()
        isReordering = false
    }

    private func applyMenuOrderIfNeeded() {
        guard orderRequested, !isRevealed, !isApplying, !isCapturingIcons, temporaryApp == nil,
              !clockBridge.isActive, !clockBridge.panelVisible,
              hasAccessibility, let screen = NSScreen.main else { return }
        cancelMenuOrder()
        orderRequested = false
        isReordering = true; orderingError = nil
        let revision = orderGeneration
        let order = layoutIDs(for: .show)
        let running = NSWorkspace.shared.runningApplications
        let agent = running.first(where: { $0.bundleIdentifier == "com.apple.MenuBarAgent" })?.processIdentifier
        let bundles = Set(apps.filter { $0.visibility == .show }.flatMap { [$0.id, $0.ownerBundleID ?? $0.id] }).union([Self.host])
        let clients = running.filter { $0.bundleIdentifier.map { bundles.contains($0) } == true }.map(\.processIdentifier)
        let owners = Dictionary(uniqueKeysWithValues: running.compactMap { app in app.bundleIdentifier.map { (app.processIdentifier, $0) } })
        let bar = CGRect(x: screen.frame.minX,
            y: NSScreen.screens.first.map { $0.frame.maxY - screen.frame.maxY } ?? 0,
            width: screen.frame.width, height: max(NSStatusBar.system.thickness, screen.safeAreaInsets.top))
        onChange?()
        orderingTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(350))
                let confirmed = try await self.catalog.arrange(order: order, host: Self.host, agentPID: agent,
                    clientPIDs: clients, owners: owners, bar: bar, drag: self.menuDrag)
                guard !Task.isCancelled, self.orderGeneration == revision else { return }
                self.observedVisibleOrder = confirmed
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, self.orderGeneration == revision else { return }
                switch error {
                case MenuOrderError.unavailable(let id):
                    let name = self.layoutApps.first(where: { $0.id == id })?.name ?? "Tuck"
                    self.orderingError = "Couldn’t read \(name)’s menu position. Refresh and try again."
                case MenuOrderError.didNotMove:
                    self.orderingError = "The menu bar did not accept the new order. Try again."
                case MenuOrderError.inputBusy:
                    self.orderingError = "Finish dragging, then try again."
                case MenuOrderError.accessibility:
                    self.orderingError = "Allow Accessibility to arrange menu icons."
                default: self.orderingError = error.localizedDescription
                }
            }
            guard self.orderGeneration == revision else { return }
            self.isReordering = false; self.orderingTask = nil
            self.onChange?()
            if self.hasScreenRecording { self.refreshMenuGlyphs() }
        }
    }

    func add(url: URL) {
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              VisibilityPolicy.canHide(id, host: Self.host) else {
            actionError = "Choose an app. Tuck and system icons stay visible."
            return
        }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        previousLayout = layout
        apps.removeAll { $0.id == id }
        apps.append(TuckedApp(id: id, name: name, path: url.path, visibility: .show))
        layoutChanged()
    }

    func chooseApp() {
        let panel = NSOpenPanel()
        panel.title = "Choose an App"
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Add"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.add(url: url)
        }
    }

    var runningApps: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            guard let id = $0.bundleIdentifier, $0.bundleURL != nil else { return false }
            return VisibilityPolicy.canHide(id, host: Self.host) &&
                !apps.contains(where: { $0.id == id }) && $0.activationPolicy != .prohibited &&
                !($0.bundleURL?.path.contains("/Contents/") ?? false)
        }.sorted { ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending }
    }

    func requestAccessibility() {
        _ = TKRequestAccessibility()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestMenuImages() {
        hasScreenRecording = CGRequestScreenCaptureAccess()
        if hasScreenRecording { refreshMenuGlyphs(force: true) }
        else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func installGlyphs(_ values: [MenuGlyphData]) {
        let owners = Set(values.map { $0.record.owner })
        for obsolete in glyphRecords where owners.contains(obsolete.owner) { glyphImages.removeValue(forKey: obsolete.key) }
        glyphRecords.removeAll { owners.contains($0.owner) }
        for value in values {
            guard let image = NSImage(data: value.png) else { continue }
            image.size = NSSize(width: value.record.width, height: value.record.height)
            image.isTemplate = value.record.isTemplate
            glyphImages[value.record.key] = image
            glyphRecords.append(value.record)
        }
    }

    private func cancelGlyphCapture() {
        glyphGeneration += 1
        glyphTask?.cancel(); glyphTask = nil
        if isCapturingIcons { temporaryApp = nil }
        isCapturingIcons = false
    }

    func refreshMenuGlyphs(force: Bool = false) {
        if force { glyphRefreshRequested = true }
        guard hasAccessibility, hasScreenRecording, !isReadingMenu, !isCapturingIcons, !isReordering,
              !orderRequested, (!isRevealed || glyphRefreshRequested), temporaryApp == nil, !clockBridge.isActive else { return }
        let visibleItems = layoutApps.filter { $0.visibility == .show && !entries(for: $0).isEmpty }
        let candidates = VisibilityPolicy.normalized(pocketApps + visibleItems, host: Self.host)
        let pending = candidates.filter { app in
            if glyphRefreshRequested { return true }
            if let retry = captureRetryAfter[app.id], retry > .now { return false }
            let count = glyphRecords.filter { $0.owner == app.id && glyphImages[$0.key] != nil }.count
            return count < max(1, entries(for: app).count)
        }
        guard !pending.isEmpty, let screen = NSScreen.main else { return }
        glyphRefreshRequested = false
        let scale = screen.backingScaleFactor
        let screenRect = CGRect(x: screen.frame.minX, y: NSScreen.screens.first.map { $0.frame.maxY - screen.frame.maxY } ?? 0,
                                width: screen.frame.width, height: screen.frame.height)
        let barHeight = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)
        glyphGeneration += 1
        let revision = glyphGeneration
        isCapturingIcons = true
        iconCaptureError = nil
        onChange?()
        glyphTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.glyphGeneration == revision {
                    self.temporaryApp = nil
                    self.isCapturingIcons = false
                    self.applyNativeVisibility()
                }
            }
            for app in pending {
                guard !Task.isCancelled, self.glyphGeneration == revision,
                      let current = self.layoutApps.first(where: { $0.id == app.id }),
                      current.visibility != .neverShow,
                      self.owner(for: app) != nil else { continue }
                let reveal = current.visibility == .hide ? current.id : nil
                if reveal != self.temporaryApp {
                    self.temporaryApp = reveal
                    self.applyNativeVisibility()
                }
                do {
                    for _ in 0..<100 where self.isApplying { try await Task.sleep(for: .milliseconds(50)) }
                    try Task.checkCancellation()
                    guard self.glyphGeneration == revision, self.visibilityError == nil, !self.isApplying else { return }
                    var owned: [MenuIcon] = []
                    for _ in 0..<3 {
                        try await Task.sleep(for: .milliseconds(300))
                        let icons = await self.readMenuIcons(for: app)
                        try Task.checkCancellation()
                        guard self.glyphGeneration == revision else { return }
                        owned = icons.filter { self.matches($0, app: app) }
                        if !owned.isEmpty && owned.allSatisfy({ icon in
                            guard let frame = icon.frame else { return false }
                            return !frame.isEmpty && screenRect.contains(frame) && frame.maxY <= screenRect.minY + barHeight
                        }) { break }
                    }
                    guard !owned.isEmpty else { throw MenuGlyphError.unavailable }
                    let images = try await self.glyphStore.capture(owner: app.id, items: owned,
                        screen: screenRect, barHeight: barHeight, scale: scale)
                    try Task.checkCancellation()
                    guard self.glyphGeneration == revision else { return }
                    self.menuIcons.removeAll { self.matches($0, app: app) }
                    self.menuIcons.append(contentsOf: owned)
                    self.installGlyphs(images)
                    self.captureRetryAfter[app.id] = nil
                    self.onChange?()
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled, self.glyphGeneration == revision else { return }
                    self.captureRetryAfter[app.id] = .now.advanced(by: .seconds(60))
                    self.iconCaptureError = "\(app.name): \(error.localizedDescription)"
                }
            }
        }
    }

    private static func isOnMenuBar(_ frame: CGRect) -> Bool {
        guard !frame.isEmpty, let primary = NSScreen.screens.first else { return false }
        return NSScreen.screens.contains { screen in
            CGRect(x: screen.frame.minX, y: primary.frame.maxY - screen.frame.maxY,
                   width: screen.frame.width, height: max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)).contains(frame)
        }
    }

    private func cancelDiscoveryRead() {
        refreshGeneration += 1
        refreshTask?.cancel(); refreshTask = nil
        isReadingMenu = false
    }

    func refreshMenuApps(restoreVisibility: Bool = false) {
        let running = Set(NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }.compactMap(\.bundleIdentifier))
        let changed = running.symmetricDifference(runningBundleIDs)
        runningBundleIDs = running
        let wasTrusted = hasAccessibility
        hasAccessibility = AXIsProcessTrusted()
        hasScreenRecording = CGPreflightScreenCaptureAccess()
        clockBridge.synchronize(hasAccessibility: hasAccessibility)
        var needsApply = restoreVisibility || wasTrusted != hasAccessibility
        if !changed.isEmpty {
            // Accessory apps can launch without a workspace notification.
            // Reconcile the allow list even when the saved layout is unchanged.
            needsApply = needsApply || managedCount > 0
            if isRevealed && hiddenCount == 0 { hide() }
            if let temporaryApp, let app = apps.first(where: { $0.id == temporaryApp }), !isRunning(app) {
                cancelGlyphCapture()
                cancelNativeMenu()
            }
            onChange?()
        }
        if restoreVisibility || !wasTrusted || apps.contains(where: {
            $0.visibility == .show && changed.contains($0.ownerBundleID ?? $0.id)
        }) {
            orderRequested = !layout.alwaysShowOrder.isEmpty
        }
        if isCapturingIcons && (!hasAccessibility || !hasScreenRecording) {
            cancelGlyphCapture()
            needsApply = true
        }
        guard hasAccessibility else {
            cancelDiscoveryRead()
            cancelMenuOrder()
            cancelNativeMenu()
            menuReadFailed = false
            menuIcons = []
            if isRevealed { hide() }
            if needsApply { applyNativeVisibility() }
            onChange?()
            return
        }
        if needsApply { applyNativeVisibility() }
        guard !isReadingMenu, !isApplying, !isReordering, !isCapturingIcons, temporaryApp == nil, !clockBridge.isActive else { return }
        refreshGeneration += 1
        let revision = refreshGeneration
        refreshTask?.cancel()
        isReadingMenu = true
        menuReadFailed = false
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let icons = await self.readMenuIcons()
            guard !Task.isCancelled, self.refreshGeneration == revision else { return }
            let livePIDs = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
            let savedHidden = self.apps.filter { $0.visibility != .show }
            self.menuIcons = icons + self.menuIcons.filter { icon in
                livePIDs.contains(icon.pid) && savedHidden.contains { app in
                    self.matches(icon, app: app) && !icons.contains { self.matches($0, app: app) }
                }
            }
            let positioned = icons.filter { icon in
                guard let frame = icon.frame else { return false }
                return Self.isOnMenuBar(frame)
            }.sorted { ($0.frame?.minX ?? 0) < ($1.frame?.minX ?? 0) }
            let visibleIDs = positioned.map { icon in
                icon.identifier == "tuck-menu-bar" ? Self.host : icon.systemItem?.id ?? icon.ownerBundleID
            }
            if visibleIDs.contains(Self.host) { self.observedVisibleOrder = visibleIDs }
            let owners = Set(icons.map(\.pid))
            let systemEntries = icons.compactMap { icon -> TuckedApp? in
                guard let system = icon.systemItem else { return nil }
                return TuckedApp(id: system.id, name: system.title, path: "", visibility: .show, ownerBundleID: icon.ownerBundleID)
            }
            let appEntries = NSWorkspace.shared.runningApplications.compactMap { app -> TuckedApp? in
                guard owners.contains(app.processIdentifier), let id = app.bundleIdentifier,
                      VisibilityPolicy.canHide(id, host: Self.host) else { return nil }
                let path = app.bundleURL?.path ?? app.executableURL?.path ?? ""
                return TuckedApp(id: id, name: app.localizedName ?? id, path: path, visibility: .show)
            }
            self.detectedApps = VisibilityPolicy.normalized(systemEntries + appEntries, host: Self.host)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            let updated = self.layout.discovering(self.detectedApps, host: Self.host)
            if updated != self.layout {
                self.layout = updated
                self.persist()
                self.applyNativeVisibility()
            }
            self.isReadingMenu = false
            self.menuReadFailed = self.detectedApps.isEmpty
            self.onChange?()
            self.applyMenuOrderIfNeeded()
            if self.hasScreenRecording { self.refreshMenuGlyphs() }
        }
        onChange?()
    }

    func setPocketStyle(_ value: PocketStyle) {
        pocketStyle = value
        defaults.set(value.rawValue, forKey: "pocketStyle")
        onChange?()
    }

    func setDelay(_ value: AutoHideDelay) {
        delay = value
        defaults.set(value.rawValue, forKey: "autoHideDelay")
        scheduleAutoHide()
    }

    func setLaunchAtLogin(_ value: Bool) {
        do {
            if value { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            if value && !launchAtLogin { actionError = "Allow Tuck in System Settings → General → Login Items." }
        } catch { actionError = error.localizedDescription }
    }

    func scheduleAutoHide() {
        timer?.cancel(); timer = nil
        guard isRevealed, hiddenCount > 0, delay != .off else { return }
        timer = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: .seconds(self.delay.rawValue)) } catch { return }
            guard !Task.isCancelled, self.isRevealed else { return }
            if self.settingsOpen || Self.pointerInMenuBar || self.isPointerInPocket?() == true {
                self.scheduleAutoHide()
            } else { self.hide() }
        }
    }

    private static var pointerInMenuBar: Bool {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.contains { screen in
            let height = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)
            return NSRect(x: screen.frame.minX, y: screen.frame.maxY - height,
                          width: screen.frame.width, height: height).contains(location)
        }
    }

    private func persist() {
        do {
            defaults.set(try JSONEncoder().encode(layout), forKey: "layout")
            // Keep the rule list readable by an earlier local build.
            defaults.set(try JSONEncoder().encode(apps), forKey: "apps")
        }
        catch { actionError = "Could not save your app list. \(error.localizedDescription)" }
    }
}
