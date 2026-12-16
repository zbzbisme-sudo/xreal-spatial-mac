import Cocoa
import CoreGraphics

enum WorkspaceMode: Equatable {
    case mainScreen                 // 主屏空间巨幕 (默认，最稳零折腾)
    case extended16x9               // 16:9 独立虚拟扩展巨幕 (1920x1080)
    case ultrawide21x9              // 21:9 超宽曲面带鱼屏 (2560x1080)
    case pinnedWindow(CGWindowID)   // 指定单个应用窗口空中悬浮
    case passthrough2D              // 暂停 3DoF，恢复原始 2D 物理副屏

    var label: String {
        switch self {
        case .mainScreen: return "主屏空间巨幕 (16:9)"
        case .extended16x9: return "独立虚拟扩展屏 (16:9)"
        case .ultrawide21x9: return "超宽曲面带鱼屏 (21:9)"
        case .pinnedWindow: return "独立应用窗口悬浮"
        case .passthrough2D: return "原始 2D 直连副屏"
        }
    }
}

enum ExtendedPlacement: Int {
    case aboveMain = 0 // 位于 Mac 主屏正上方
    case rightOfMain = 1 // 位于 Mac 主屏右侧

    var label: String {
        switch self {
        case .aboveMain: return "主屏正上方"
        case .rightOfMain: return "主屏右侧"
        }
    }
}

/// Manages physical AR display detection, 120Hz mode promotion, virtual extended displays (16:9 & 21:9),
/// session-scoped `.forAppOnly` display parking, and zero-permission Mouse Guard so the cursor never
/// enters the physical AR 3D render canvas.
final class DisplayTopologyManager {
    private static let virtualVendorID: UInt32 = 0x5350 // 'SP' - distinct from XREAL 0x3318

    private var virtualDisplay: CGVirtualDisplay?
    private var virtualResolution: (Int, Int) = (0, 0)

    private var savedAROrigins: [CGDirectDisplayID: CGPoint] = [:]
    private var mouseGlobalMonitor: Any?
    private var mouseLocalMonitor: Any?
    private var guardedARDisplayID: CGDirectDisplayID?

    var extendedPlacement: ExtendedPlacement = .aboveMain

    var virtualDisplayID: CGDirectDisplayID? {
        virtualDisplay?.displayID
    }

    init() {
        setupMouseGuardMonitors()
    }

    deinit {
        teardownAll()
    }

    // MARK: - Physical AR Screen Detection & 120Hz Promotion

    func findPhysicalARScreen() -> (screen: NSScreen, displayID: CGDirectDisplayID)? {
        let vdID = virtualDisplay?.displayID ?? 0
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            if id == vdID || id == CGMainDisplayID() { continue }
            if CGDisplayVendorNumber(id) == Self.virtualVendorID { continue }

            let name = screen.localizedName.lowercased()
            if name.contains("air") || name.contains("xreal") || name.contains("nreal") || name.contains("one") {
                return (screen, id)
            }
        }
        // Fallback: if there is a secondary non-builtin, non-virtual 1080p display, Check vendor or return nil
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            if id == vdID || id == CGMainDisplayID() || CGDisplayIsBuiltin(id) != 0 { continue }
            if CGDisplayVendorNumber(id) == Self.virtualVendorID { continue }
            if CGDisplayVendorNumber(id) == 0x3318 {
                return (screen, id)
            }
        }
        return nil
    }

    /// Promotes the physical AR display to its highest supported 1080p refresh rate (e.g. 120Hz) if available in EDID.
    @discardableResult
    func promoteARDisplayToHighestRefreshRate(displayID: CGDirectDisplayID) -> Double {
        let opts: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] else {
            return CGDisplayCopyDisplayMode(displayID)?.refreshRate ?? 60.0
        }

        let candidates = modes.filter { $0.width == 1920 && $0.height == 1080 }
        guard let best = candidates.max(by: { $0.refreshRate < $1.refreshRate }) else {
            return CGDisplayCopyDisplayMode(displayID)?.refreshRate ?? 60.0
        }

        let currentRate = CGDisplayCopyDisplayMode(displayID)?.refreshRate ?? 0
        if best.refreshRate > currentRate + 1.0 {
            CGDisplaySetDisplayMode(displayID, best, nil)
            return best.refreshRate
        }
        return max(currentRate, best.refreshRate)
    }

    // MARK: - Workspace Topology Application

    /// Configures virtual displays, parks/restores the physical AR display using `.forAppOnly`,
    /// and updates the Mouse Guard fence.
    func applyTopology(mode: WorkspaceMode, arDisplayID: CGDirectDisplayID?) {
        switch mode {
        case .mainScreen, .pinnedWindow:
            destroyVirtualDisplay()
            if let arID = arDisplayID {
                parkPhysicalARDisplay(arDisplayID: arID, virtualDisplayID: nil)
                guardedARDisplayID = arID
            } else {
                guardedARDisplayID = nil
            }

        case .extended16x9:
            let vdID = ensureVirtualDisplay(width: 1920, height: 1080, name: "Spatial 扩展屏")
            if let arID = arDisplayID {
                parkPhysicalARDisplay(arDisplayID: arID, virtualDisplayID: vdID)
                guardedARDisplayID = arID
            } else {
                arrangeVirtualDisplayOnly(virtualDisplayID: vdID)
                guardedARDisplayID = nil
            }

        case .ultrawide21x9:
            let vdID = ensureVirtualDisplay(width: 2560, height: 1080, name: "Spatial 带鱼屏")
            if let arID = arDisplayID {
                parkPhysicalARDisplay(arDisplayID: arID, virtualDisplayID: vdID)
                guardedARDisplayID = arID
            } else {
                arrangeVirtualDisplayOnly(virtualDisplayID: vdID)
                guardedARDisplayID = nil
            }

        case .passthrough2D:
            guardedARDisplayID = nil
            destroyVirtualDisplay()
            if let arID = arDisplayID {
                restorePhysicalARDisplay(arDisplayID: arID)
            }
        }
    }

    func teardownAll() {
        guardedARDisplayID = nil
        if let mon = mouseGlobalMonitor { NSEvent.removeMonitor(mon); mouseGlobalMonitor = nil }
        if let mon = mouseLocalMonitor { NSEvent.removeMonitor(mon); mouseLocalMonitor = nil }
        for (arID, _) in savedAROrigins {
            restorePhysicalARDisplay(arDisplayID: arID)
        }
        destroyVirtualDisplay()
    }

    // MARK: - Virtual Display Creation (16:9 & 21:9)

    private func ensureVirtualDisplay(width: Int, height: Int, name: String) -> CGDirectDisplayID? {
        if let vd = virtualDisplay, virtualResolution == (width, height) {
            return vd.displayID
        }
        destroyVirtualDisplay()

        let desc = CGVirtualDisplayDescriptor()
        desc.name = name
        desc.maxPixelsWide = UInt32(width)
        desc.maxPixelsHigh = UInt32(height)
        let mmWidth: CGFloat = (width > 2000) ? 790 : 600
        desc.sizeInMillimeters = CGSize(width: mmWidth, height: 340)
        desc.vendorID = Self.virtualVendorID
        desc.productID = UInt32(width)
        desc.serialNum = 1
        desc.redPrimary = CGPoint(x: 0.64, y: 0.33)
        desc.greenPrimary = CGPoint(x: 0.30, y: 0.60)
        desc.bluePrimary = CGPoint(x: 0.15, y: 0.06)
        desc.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        desc.queue = DispatchQueue.main

        guard let vd = CGVirtualDisplay(descriptor: desc) else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [
            CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: 120.0),
            CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: 60.0)
        ]
        _ = vd.apply(settings)
        self.virtualDisplay = vd
        self.virtualResolution = (width, height)
        return vd.displayID
    }

    func destroyVirtualDisplay() {
        virtualDisplay = nil
        virtualResolution = (0, 0)
    }

    // MARK: - Session-Scoped (.forAppOnly) Display Layout & Corner Parking

    private func parkPhysicalARDisplay(arDisplayID: CGDirectDisplayID, virtualDisplayID: CGDirectDisplayID?) {
        let mainID = CGMainDisplayID()
        let mainBounds = CGDisplayBounds(mainID)

        if savedAROrigins[arDisplayID] == nil {
            savedAROrigins[arDisplayID] = CGDisplayBounds(arDisplayID).origin
        }

        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let cfg = configRef else { return }

        var parkX = Int32(mainBounds.maxX)
        let parkY = Int32(mainBounds.maxY)

        if let vdID = virtualDisplayID {
            let vdWidth = Int32(virtualResolution.0)
            let vdHeight = Int32(virtualResolution.1)
            switch extendedPlacement {
            case .aboveMain:
                let vdX = Int32(mainBounds.midX) - (vdWidth / 2)
                let vdY = Int32(mainBounds.minY) - vdHeight
                CGConfigureDisplayOrigin(cfg, vdID, vdX, vdY)
            case .rightOfMain:
                let vdX = Int32(mainBounds.maxX)
                let vdY = Int32(mainBounds.minY)
                CGConfigureDisplayOrigin(cfg, vdID, vdX, vdY)
                // Park physical AR screen at bottom-left diagonal corner instead so it doesn't touch virtual display!
                parkX = Int32(mainBounds.minX) - 1920
            }
        }

        // Park physical AR display touching ONLY a 0px diagonal corner, scoped strictly to `.forAppOnly`!
        CGConfigureDisplayOrigin(cfg, arDisplayID, parkX, parkY)
        CGCompleteDisplayConfiguration(cfg, .forAppOnly)
    }

    private func arrangeVirtualDisplayOnly(virtualDisplayID: CGDirectDisplayID?) {
        guard let vdID = virtualDisplayID else { return }
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let cfg = configRef else { return }

        let vdWidth = Int32(virtualResolution.0)
        let vdHeight = Int32(virtualResolution.1)
        switch extendedPlacement {
        case .aboveMain:
            CGConfigureDisplayOrigin(cfg, vdID, Int32(mainBounds.midX) - vdWidth / 2, Int32(mainBounds.minY) - vdHeight)
        case .rightOfMain:
            CGConfigureDisplayOrigin(cfg, vdID, Int32(mainBounds.maxX), Int32(mainBounds.minY))
        }
        CGCompleteDisplayConfiguration(cfg, .forAppOnly)
    }

    private func restorePhysicalARDisplay(arDisplayID: CGDirectDisplayID) {
        guard let orig = savedAROrigins[arDisplayID] else { return }
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let cfg = configRef else { return }
        CGConfigureDisplayOrigin(cfg, arDisplayID, Int32(orig.x), Int32(orig.y))
        CGCompleteDisplayConfiguration(cfg, .forAppOnly)
        savedAROrigins.removeValue(forKey: arDisplayID)
    }

    // MARK: - Zero-Permission Mouse Guard (Prevents Cursor Entering Physical AR Display)

    private func setupMouseGuardMonitors() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        mouseGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.enforceMouseFence()
        }
        mouseLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.enforceMouseFence()
            return event
        }
    }

    private func enforceMouseFence() {
        guard let arID = guardedARDisplayID,
              let mousePt = CGEvent(source: nil)?.location else { return }

        let arBounds = CGDisplayBounds(arID)
        guard arBounds.contains(mousePt) else { return }

        // Bounce cursor back onto the nearest valid pixel of the Main Display
        let mainBounds = CGDisplayBounds(CGMainDisplayID()).insetBy(dx: 2, dy: 2)
        let clamped = CGPoint(
            x: min(mainBounds.maxX, max(mainBounds.minX, mousePt.x)),
            y: min(mainBounds.maxY, max(mainBounds.minY, mousePt.y))
        )
        CGWarpMouseCursorPosition(clamped)
        CGAssociateMouseAndMouseCursorPosition(1)
    }
}
