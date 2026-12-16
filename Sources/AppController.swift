import Cocoa

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let tracker = HeadTracker()
    private lazy var hardware = XrealHardwareManager(tracker: tracker)
    private let topology = DisplayTopologyManager()
    private let capturer = ContentCapturer()
    private lazy var renderer = SpatialRenderer(tracker: tracker, capturer: capturer)
    private let hotkeys = GlobalHotkeyManager()

    private var statusItem: NSStatusItem!
    private let mainMenu = NSMenu()
    private let windowSubmenu = NSMenu()

    // Live menu items
    private var headerDeviceItem: NSMenuItem!
    private var headerPerfItem: NSMenuItem!
    private var headerPoseItem: NSMenuItem!

    private var modeMainItem: NSMenuItem!
    private var modeExt16Item: NSMenuItem!
    private var modeUltra21Item: NSMenuItem!
    private var modePinWindowItem: NSMenuItem!
    private var mode2DItem: NSMenuItem!

    private var trackAnchorItem: NSMenuItem!
    private var trackFollowItem: NSMenuItem!
    private var trackSideItem: NSMenuItem!
    private var curvedItem: NSMenuItem!
    private var sharpItem: NSMenuItem!
    private var placeAboveItem: NSMenuItem!
    private var placeRightItem: NSMenuItem!

    // Runtime state
    private var workspaceMode: WorkspaceMode = .mainScreen
    private var activeARDisplayID: CGDirectDisplayID?
    private var isUSBConnected = false
    private var deviceStatusText = "未连接眼镜（插入即自动激活）"
    private var hwModeText = ""
    private var fovStatusText = "FOV 23.5°"
    private var isReconfiguring = false
    private var screenReconfigWorkItem: DispatchWorkItem?
    private var menuRefreshTimer: Timer?
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        terminateOlderInstances()
        loadPreferences()
        installSignalHandlers()
        setupStatusBarMenu()
        bindCallbacks()

        hotkeys.registerAll()
        hardware.start()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // Initial check in case glasses are already plugged in at launch
        reconcileDisplayAndCapture(force: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanShutdown()
    }

    private func terminateOlderInstances() {
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let bundleID = Bundle.main.bundleIdentifier {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) where app.processIdentifier != myPID {
                app.terminate()
            }
        }
    }

    private func cleanShutdown() {
        hotkeys.unregisterAll()
        capturer.stop()
        renderer.detachFromARScreen()
        topology.teardownAll()
        hardware.stop()
    }

    private func installSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.cleanShutdown()
            exit(0)
        }
        intSrc.resume()
        sigIntSource = intSrc

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.cleanShutdown()
            exit(0)
        }
        termSrc.resume()
        sigTermSource = termSrc
    }

    // MARK: - Event Wiring

    private func bindCallbacks() {
        hardware.onConnectionChanged = { [weak self] connected, text in
            guard let self = self else { return }
            self.isUSBConnected = connected
            self.deviceStatusText = text
            self.updateStatusBarAppearance()
            self.scheduleScreenReconcile(delay: 0.25)
        }

        hardware.onPhysicalButtonPressed = { [weak self] _ in
            // Pressing the temple button on the glasses immediately recenters the floating screen!
            self?.recenterAction()
        }

        hardware.onHardwareModeUpdated = { [weak self] mode in
            guard let self = self else { return }
            self.hwModeText = " [\(mode.label)]"
            self.scheduleScreenReconcile(delay: 0.45)
        }

        hardware.onFactoryFOVCalibrated = { [weak self] fovDeg in
            guard let self = self else { return }
            self.renderer.fovVerticalDegrees = fovDeg
            self.fovStatusText = String(format: "出厂 FOV %.1f°", fovDeg)
        }

        capturer.onStatusUpdate = { [weak self] msg, _ in
            self?.renderer.statusMessage = msg
        }

        hotkeys.onAction = { [weak self] action in
            guard let self = self else { return }
            switch action {
            case .recenter: self.recenterAction()
            case .modeMainScreen: self.switchWorkspaceMode(.mainScreen)
            case .modeExtended16x9: self.switchWorkspaceMode(.extended16x9)
            case .modeUltrawide21x9: self.switchWorkspaceMode(.ultrawide21x9)
            case .modePassthrough2D: self.switchWorkspaceMode(.passthrough2D)
            case .cycleTrackingMode: self.cycleTrackingMode()
            case .scaleUp: self.adjustScale(delta: 0.10)
            case .scaleDown: self.adjustScale(delta: -0.10)
            case .closer: self.adjustDistance(delta: -0.25)
            case .farther: self.adjustDistance(delta: 0.25)
            }
        }
    }

    @objc private func onScreenParametersChanged() {
        guard !isReconfiguring else { return }
        scheduleScreenReconcile(delay: 0.35)
    }

    private func scheduleScreenReconcile(delay: TimeInterval) {
        screenReconfigWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.reconcileDisplayAndCapture(force: false)
        }
        screenReconfigWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - Core Orchestration (Hotplug, Topology, Capture & 120Hz Renderer)

    private func reconcileDisplayAndCapture(force: Bool) {
        guard !isReconfiguring else { return }
        isReconfiguring = true
        defer { isReconfiguring = false }

        let foundAR = topology.findPhysicalARScreen()
        let newARID = foundAR?.displayID

        // If physical AR display disappeared (unplugged), clean up immediately
        if newARID == nil {
            if activeARDisplayID != nil || force {
                activeARDisplayID = nil
                capturer.stop()
                renderer.detachFromARScreen()
                topology.applyTopology(mode: .passthrough2D, arDisplayID: nil)
                updateStatusBarAppearance()
            }
            return
        }

        guard let arID = newARID else { return }
        let arChanged = (arID != activeARDisplayID)
        activeARDisplayID = arID

        if workspaceMode == .passthrough2D {
            capturer.stop()
            renderer.detachFromARScreen()
            topology.applyTopology(mode: .passthrough2D, arDisplayID: arID)
            updateStatusBarAppearance()
            return
        }

        // 1. Promote physical AR display to its highest 1080p refresh rate (e.g., 120Hz)
        if arChanged || force {
            topology.promoteARDisplayToHighestRefreshRate(displayID: arID)
        }

        // 2. Apply virtual display & `.forAppOnly` corner parking + Mouse Guard
        topology.applyTopology(mode: workspaceMode, arDisplayID: arID)

        // 3. Re-fetch physical AR NSScreen (after origin parking) and attach 120Hz Metal window
        if let updatedAR = topology.findPhysicalARScreen() {
            renderer.modeLabel = workspaceMode.label
            renderer.attachToARScreen(updatedAR.screen)
        }

        // 4. Start zero-copy GPU capture for the chosen workspace mode
        let desiredTarget: CaptureTarget
        switch workspaceMode {
        case .mainScreen:
            let mainScreen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == CGMainDisplayID()
            }) ?? NSScreen.main
            let w = Int((mainScreen?.frame.width ?? 1920) * (mainScreen?.backingScaleFactor ?? 1.0))
            let h = Int((mainScreen?.frame.height ?? 1080) * (mainScreen?.backingScaleFactor ?? 1.0))
            // Cap capture at 2560x1600 for crisp Retina downsampling without wasting bandwidth
            let scaleDown = min(1.0, 2560.0 / Double(max(1, w)))
            desiredTarget = .display(CGMainDisplayID(), width: Int(Double(w) * scaleDown), height: Int(Double(h) * scaleDown))

        case .extended16x9:
            if let vdID = topology.virtualDisplayID {
                desiredTarget = .display(vdID, width: 1920, height: 1080)
            } else {
                desiredTarget = .none
            }

        case .ultrawide21x9:
            if let vdID = topology.virtualDisplayID {
                desiredTarget = .display(vdID, width: 2560, height: 1080)
            } else {
                desiredTarget = .none
            }

        case let .pinnedWindow(winID):
            desiredTarget = .window(winID)

        case .passthrough2D:
            desiredTarget = .none
        }

        if force || arChanged || capturer.currentTarget != desiredTarget {
            capturer.start(target: desiredTarget)
        }

        updateStatusBarAppearance()
        refreshMenuCheckmarks()
    }

    // MARK: - Menu Bar UI Setup

    private func setupStatusBarMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusBarAppearance()

        mainMenu.delegate = self

        headerDeviceItem = NSMenuItem(title: deviceStatusText, action: nil, keyEquivalent: "")
        headerDeviceItem.isEnabled = false
        mainMenu.addItem(headerDeviceItem)

        headerPerfItem = NSMenuItem(title: "渲染: 待机  |  IMU: 待机", action: nil, keyEquivalent: "")
        headerPerfItem.isEnabled = false
        mainMenu.addItem(headerPerfItem)

        headerPoseItem = NSMenuItem(title: "姿态: Yaw +0.0°  Pitch +0.0°  Roll +0.0°", action: nil, keyEquivalent: "")
        headerPoseItem.isEnabled = false
        mainMenu.addItem(headerPoseItem)

        mainMenu.addItem(.separator())

        let recenterItem = NSMenuItem(title: "回正空间画面 (或按镜腿物理键)", action: #selector(recenterAction), keyEquivalent: "r")
        recenterItem.keyEquivalentModifierMask = [.option, .command]
        recenterItem.target = self
        mainMenu.addItem(recenterItem)

        let recalibItem = NSMenuItem(title: "重新校准陀螺仪零偏（静止 1.2 秒）", action: #selector(recalibrateAction), keyEquivalent: "")
        recalibItem.target = self
        mainMenu.addItem(recalibItem)

        mainMenu.addItem(.separator())

        let wsHeader = NSMenuItem(title: "工作台画面模式", action: nil, keyEquivalent: "")
        wsHeader.isEnabled = false
        mainMenu.addItem(wsHeader)

        modeMainItem = makeMenuItem("主屏空间巨幕 (16:9 推荐·零错层)", action: #selector(selectMainMode), key: "1")
        modeExt16Item = makeMenuItem("独立虚拟扩展屏 (1920×1080)", action: #selector(selectExt16Mode), key: "2")
        modeUltra21Item = makeMenuItem("超宽曲面带鱼屏 (2560×1080)", action: #selector(selectUltra21Mode), key: "3")

        modePinWindowItem = NSMenuItem(title: "悬浮单个应用窗口", action: nil, keyEquivalent: "")
        modePinWindowItem.submenu = windowSubmenu
        mainMenu.addItem(modePinWindowItem)

        mode2DItem = makeMenuItem("暂停 3DoF（恢复原始 2D 副屏）", action: #selector(select2DMode), key: "0")

        mainMenu.addItem(.separator())

        let trackHeader = NSMenuItem(title: "视角与光学增强", action: nil, keyEquivalent: "")
        trackHeader.isEnabled = false
        mainMenu.addItem(trackHeader)

        trackAnchorItem = makeMenuItem("空间锚定 (3DoF 锁定空中)", action: #selector(selectAnchorTracking), key: "f")
        trackFollowItem = makeMenuItem("平滑跟随 (带 3.5° 阅读防抖死区)", action: #selector(selectFollowTracking), key: "")
        trackSideItem = makeMenuItem("灵动侧窗 (右上角小窗模式)", action: #selector(selectSideTracking), key: "")

        curvedItem = makeMenuItem("曲面环绕巨幕", action: #selector(toggleCurvedAction), key: "")
        sharpItem = makeMenuItem("文字自适应锐化增强 (CAS)", action: #selector(toggleSharpnessAction), key: "")

        // Screen size, distance & placement submenu
        let tuneSubmenu = NSMenu()
        addSubItem(to: tuneSubmenu, title: "放大画面 (⌥⌘+)", action: #selector(scaleUpAction))
        addSubItem(to: tuneSubmenu, title: "缩小画面 (⌥⌘-)", action: #selector(scaleDownAction))
        addSubItem(to: tuneSubmenu, title: "拉近距离 (⌥⌘[)", action: #selector(closerAction))
        addSubItem(to: tuneSubmenu, title: "推远距离 (⌥⌘])", action: #selector(fartherAction))
        tuneSubmenu.addItem(.separator())
        addSubItem(to: tuneSubmenu, title: "重置默认尺寸与距离", action: #selector(resetGeometryAction))
        tuneSubmenu.addItem(.separator())
        placeAboveItem = addSubItem(to: tuneSubmenu, title: "虚拟扩展屏位置：主屏正上方", action: #selector(placeAboveAction))
        placeRightItem = addSubItem(to: tuneSubmenu, title: "虚拟扩展屏位置：主屏右侧", action: #selector(placeRightAction))

        let tuneItem = NSMenuItem(title: "屏幕尺寸、距离与排列位置", action: nil, keyEquivalent: "")
        tuneItem.submenu = tuneSubmenu
        mainMenu.addItem(tuneItem)

        // Hardware MCU mode submenu (for testing 120Hz vs 60Hz firmware switching!)
        let hwSubmenu = NSMenu()
        addSubItem(to: hwSubmenu, title: "切换眼镜硬件至 2D 120Hz 高刷模式", action: #selector(forceHW120HzAction))
        addSubItem(to: hwSubmenu, title: "切换眼镜硬件至 2D 60Hz 标准模式", action: #selector(forceHW60HzAction))
        let hwItem = NSMenuItem(title: "眼镜硬件刷新率指令 (MCU)", action: nil, keyEquivalent: "")
        hwItem.submenu = hwSubmenu
        mainMenu.addItem(hwItem)

        mainMenu.addItem(.separator())

        let permItem = NSMenuItem(title: "打开「屏幕录制」系统权限设置…", action: #selector(openScreenRecordingPrefs), keyEquivalent: "")
        permItem.target = self
        mainMenu.addItem(permItem)

        let quitItem = NSMenuItem(title: "退出 XREAL 空间巨幕", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        mainMenu.addItem(quitItem)

        statusItem.menu = mainMenu
        refreshMenuCheckmarks()
    }

    @discardableResult
    private func makeMenuItem(_ title: String, action: Selector, key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty {
            item.keyEquivalentModifierMask = [.option, .command]
        }
        item.target = self
        mainMenu.addItem(item)
        return item
    }

    @discardableResult
    private func addSubItem(to menu: NSMenu, title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    private func updateStatusBarAppearance() {
        guard let btn = statusItem?.button else { return }
        if let img = NSImage(systemSymbolName: "eyeglasses", accessibilityDescription: "XREAL") {
            img.isTemplate = true
            btn.image = img
            btn.imagePosition = .imageLeading
        }
        if activeARDisplayID != nil && workspaceMode != .passthrough2D {
            btn.title = " XREAL"
        } else if isUSBConnected {
            btn.title = " XREAL (2D)"
        } else {
            btn.title = " XREAL"
        }
    }

    private func refreshMenuCheckmarks() {
        modeMainItem?.state = (workspaceMode == .mainScreen) ? .on : .off
        modeExt16Item?.state = (workspaceMode == .extended16x9) ? .on : .off
        modeUltra21Item?.state = (workspaceMode == .ultrawide21x9) ? .on : .off
        mode2DItem?.state = (workspaceMode == .passthrough2D) ? .on : .off
        if case .pinnedWindow = workspaceMode {
            modePinWindowItem?.state = .on
        } else {
            modePinWindowItem?.state = .off
        }

        trackAnchorItem?.state = (renderer.trackingMode == .anchor) ? .on : .off
        trackFollowItem?.state = (renderer.trackingMode == .smoothFollow) ? .on : .off
        trackSideItem?.state = (renderer.trackingMode == .sideview) ? .on : .off

        curvedItem?.state = renderer.isCurved ? .on : .off
        sharpItem?.state = (renderer.textSharpness > 0.05) ? .on : .off

        placeAboveItem?.state = (topology.extendedPlacement == .aboveMain) ? .on : .off
        placeRightItem?.state = (topology.extendedPlacement == .rightOfMain) ? .on : .off
    }

    // MARK: - Live Menu Telemetry Updates

    func menuWillOpen(_ menu: NSMenu) {
        updateMenuTelemetryLabels()
        populateWindowSubmenu()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.updateMenuTelemetryLabels()
        }
        RunLoop.main.add(timer, forMode: .common)
        menuRefreshTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        menuRefreshTimer?.invalidate()
        menuRefreshTimer = nil
    }

    private func updateMenuTelemetryLabels() {
        let snap = tracker.snapshot()
        headerDeviceItem.title = deviceStatusText + hwModeText

        if renderer.isPresenting {
            headerPerfItem.title = String(
                format: "渲染: %.0f FPS (%dHz) | IMU %.0fHz | %@",
                renderer.currentFPS, renderer.targetDisplayHz, snap.sampleRateHz, fovStatusText
            )
        } else {
            headerPerfItem.title = String(format: "渲染: 未激活  |  IMU: %.0f Hz", snap.sampleRateHz)
        }

        headerPoseItem.title = String(
            format: "姿态: Yaw %+.1f°   Pitch %+.1f°   Roll %+.1f°",
            snap.eulerDeg.y, snap.eulerDeg.x, snap.eulerDeg.z
        )
    }

    private func populateWindowSubmenu() {
        windowSubmenu.removeAllItems()
        let loading = NSMenuItem(title: "正在扫描打开的窗口…", action: nil, keyEquivalent: "")
        loading.isEnabled = false
        windowSubmenu.addItem(loading)

        Task { @MainActor in
            let wins = await ContentCapturer.listUserWindows()
            self.windowSubmenu.removeAllItems()
            if wins.isEmpty {
                let empty = NSMenuItem(title: "未检测到可捕获窗口（请检查屏幕录制权限）", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                self.windowSubmenu.addItem(empty)
                return
            }
            for info in wins.prefix(18) {
                let item = NSMenuItem(title: info.menuLabel, action: #selector(self.selectPinnedWindowItem(_:)), keyEquivalent: "")
                item.target = self
                item.tag = Int(info.windowID)
                if case let .pinnedWindow(currentID) = self.workspaceMode, currentID == info.windowID {
                    item.state = .on
                }
                self.windowSubmenu.addItem(item)
            }
        }
    }

    // MARK: - User Actions

    @objc private func recenterAction() {
        renderer.recenterNow()
    }

    @objc private func recalibrateAction() {
        tracker.requestRecalibrate()
    }

    private func switchWorkspaceMode(_ mode: WorkspaceMode) {
        workspaceMode = mode
        savePreferences()
        refreshMenuCheckmarks()
        reconcileDisplayAndCapture(force: true)
    }

    @objc private func selectMainMode() { switchWorkspaceMode(.mainScreen) }
    @objc private func selectExt16Mode() { switchWorkspaceMode(.extended16x9) }
    @objc private func selectUltra21Mode() { switchWorkspaceMode(.ultrawide21x9) }
    @objc private func select2DMode() { switchWorkspaceMode(.passthrough2D) }

    @objc private func selectPinnedWindowItem(_ sender: NSMenuItem) {
        let winID = CGWindowID(sender.tag)
        switchWorkspaceMode(.pinnedWindow(winID))
    }

    @objc private func selectAnchorTracking() {
        renderer.trackingMode = .anchor
        renderer.recenterNow()
        savePreferences()
        refreshMenuCheckmarks()
    }

    @objc private func selectFollowTracking() {
        renderer.trackingMode = .smoothFollow
        savePreferences()
        refreshMenuCheckmarks()
    }

    @objc private func selectSideTracking() {
        renderer.trackingMode = .sideview
        savePreferences()
        refreshMenuCheckmarks()
    }

    private func cycleTrackingMode() {
        let all = TrackingMode.allCases
        let nextIdx = ((all.firstIndex(of: renderer.trackingMode) ?? 0) + 1) % all.count
        renderer.trackingMode = all[nextIdx]
        if renderer.trackingMode == .anchor {
            renderer.recenterNow()
        }
        savePreferences()
        refreshMenuCheckmarks()
    }

    @objc private func toggleCurvedAction() {
        renderer.isCurved.toggle()
        savePreferences()
        refreshMenuCheckmarks()
    }

    @objc private func toggleSharpnessAction() {
        renderer.textSharpness = (renderer.textSharpness > 0.05) ? 0.0 : 0.55
        savePreferences()
        refreshMenuCheckmarks()
    }

    private func adjustScale(delta: Float) {
        renderer.screenScale = min(2.2, max(0.5, renderer.screenScale + delta))
        savePreferences()
    }

    private func adjustDistance(delta: Float) {
        renderer.screenDistance = min(5.0, max(1.4, renderer.screenDistance + delta))
        savePreferences()
    }

    @objc private func scaleUpAction() { adjustScale(delta: 0.10) }
    @objc private func scaleDownAction() { adjustScale(delta: -0.10) }
    @objc private func closerAction() { adjustDistance(delta: -0.25) }
    @objc private func fartherAction() { adjustDistance(delta: 0.25) }

    @objc private func resetGeometryAction() {
        renderer.screenScale = 1.05
        renderer.screenDistance = 2.5
        savePreferences()
    }

    @objc private func placeAboveAction() {
        topology.extendedPlacement = .aboveMain
        savePreferences()
        refreshMenuCheckmarks()
        if workspaceMode == .extended16x9 || workspaceMode == .ultrawide21x9 {
            reconcileDisplayAndCapture(force: true)
        }
    }

    @objc private func placeRightAction() {
        topology.extendedPlacement = .rightOfMain
        savePreferences()
        refreshMenuCheckmarks()
        if workspaceMode == .extended16x9 || workspaceMode == .ultrawide21x9 {
            reconcileDisplayAndCapture(force: true)
        }
    }

    @objc private func forceHW120HzAction() {
        hardware.setHardwareDisplayMode(.mirror120Hz)
    }

    @objc private func forceHW60HzAction() {
        hardware.setHardwareDisplayMode(.mirror60Hz)
    }

    @objc private func openScreenRecordingPrefs() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }

    // MARK: - Persistent User Preferences

    private func loadPreferences() {
        let defaults = UserDefaults.standard
        if let wsRaw = defaults.string(forKey: "workspaceMode") {
            switch wsRaw {
            case "ext16": workspaceMode = .extended16x9
            case "ultra21": workspaceMode = .ultrawide21x9
            default: workspaceMode = .mainScreen
            }
        }
        if defaults.object(forKey: "trackingMode") != nil,
           let tm = TrackingMode(rawValue: defaults.integer(forKey: "trackingMode")) {
            renderer.trackingMode = tm
        }
        if defaults.object(forKey: "isCurved") != nil {
            renderer.isCurved = defaults.bool(forKey: "isCurved")
        }
        if defaults.object(forKey: "textSharpness") != nil {
            renderer.textSharpness = defaults.float(forKey: "textSharpness")
        }
        if defaults.object(forKey: "screenScale") != nil {
            renderer.screenScale = min(2.2, max(0.5, defaults.float(forKey: "screenScale")))
        }
        if defaults.object(forKey: "screenDistance") != nil {
            renderer.screenDistance = min(5.0, max(1.4, defaults.float(forKey: "screenDistance")))
        }
        if defaults.object(forKey: "extendedPlacement") != nil,
           let p = ExtendedPlacement(rawValue: defaults.integer(forKey: "extendedPlacement")) {
            topology.extendedPlacement = p
        }
    }

    private func savePreferences() {
        let defaults = UserDefaults.standard
        switch workspaceMode {
        case .extended16x9: defaults.set("ext16", forKey: "workspaceMode")
        case .ultrawide21x9: defaults.set("ultra21", forKey: "workspaceMode")
        case .mainScreen: defaults.set("main", forKey: "workspaceMode")
        default: break
        }
        defaults.set(renderer.trackingMode.rawValue, forKey: "trackingMode")
        defaults.set(renderer.isCurved, forKey: "isCurved")
        defaults.set(renderer.textSharpness, forKey: "textSharpness")
        defaults.set(renderer.screenScale, forKey: "screenScale")
        defaults.set(renderer.screenDistance, forKey: "screenDistance")
        defaults.set(topology.extendedPlacement.rawValue, forKey: "extendedPlacement")
    }
}

// MARK: - Application Entry Point

@main
struct XrealSpatialMain {
    static func main() {
        let app = NSApplication.shared
        let controller = AppController()
        app.delegate = controller
        app.run()
    }
}
