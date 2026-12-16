import Foundation
import IOKit.hid
import simd

enum XrealModel: UInt16 {
    case air = 0x0424
    case air2 = 0x0428
    case air2Pro = 0x0432
    case air2Ultra = 0x0426

    var displayName: String {
        switch self {
        case .air: return "XREAL Air"
        case .air2: return "XREAL Air 2"
        case .air2Pro: return "XREAL Air 2 Pro"
        case .air2Ultra: return "XREAL Air 2 Ultra"
        }
    }

    var imuInterface: Int { self == .air2Ultra ? 2 : 3 }
    var mcuInterface: Int { self == .air2Ultra ? 0 : 4 }
}

enum XrealHardwareDisplayMode: UInt8 {
    case mirror60Hz = 1
    case stereoSBS60Hz = 3
    case mirror72Hz = 5
    case stereoSBS90Hz = 9
    case mirror90Hz = 10
    case mirror120Hz = 11

    var label: String {
        switch self {
        case .mirror60Hz: return "2D 60Hz"
        case .mirror72Hz: return "2D 72Hz"
        case .mirror90Hz: return "2D 90Hz"
        case .mirror120Hz: return "2D 120Hz"
        case .stereoSBS60Hz: return "3D SBS 60Hz"
        case .stereoSBS90Hz: return "3D SBS 90Hz"
        }
    }
}

/// Manages hotplug USB HID connection to XREAL glasses (IMU Interface + MCU Interface).
final class XrealHardwareManager {
    static let vendorID: Int = 0x3318

    let tracker: HeadTracker

    // Callbacks dispatched on MainQueue
    var onConnectionChanged: ((Bool, String) -> Void)?
    var onPhysicalButtonPressed: ((UInt8) -> Void)?
    var onHardwareModeUpdated: ((XrealHardwareDisplayMode) -> Void)?
    var onFactoryFOVCalibrated: ((Float) -> Void)?

    private var hidThread: Thread?
    private var hidRunLoop: CFRunLoop?
    private var manager: IOHIDManager?

    private var imuDevice: IOHIDDevice?
    private var mcuDevice: IOHIDDevice?
    private var connectedModel: XrealModel?

    private var imuReportBuf = [UInt8](repeating: 0, count: 64)
    private var mcuReportBuf = [UInt8](repeating: 0, count: 64)

    // Synchronous command response capture on HID thread
    private var pendingImuCmdId: UInt8?
    private var pendingImuResponse: [UInt8]?
    private var pendingMcuCmdId: UInt16?
    private var pendingMcuResponse: [UInt8]?

    init(tracker: HeadTracker) {
        self.tracker = tracker
    }

    func start() {
        let t = Thread { [weak self] in
            self?.runLoopMain()
        }
        t.name = "XrealHardwareHIDThread"
        t.qualityOfService = .userInteractive
        hidThread = t
        t.start()
    }

    func stop() {
        guard let rl = hidRunLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            self?.teardownDevices()
            if let mgr = self?.manager {
                IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        CFRunLoopWakeUp(rl)
    }

    /// Sends an MCU command (e.g., switching between 2D 120Hz and 2D 60Hz) on Interface 4.
    func setHardwareDisplayMode(_ mode: XrealHardwareDisplayMode) {
        guard let rl = hidRunLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            guard let self = self, let mcu = self.mcuDevice else { return }
            var pkt = Self.makeMcuCommand(cmdId: 0x08, payload: [mode.rawValue])
            let kr = IOHIDDeviceSetReport(mcu, kIOHIDReportTypeOutput, 0, &pkt, pkt.count)
            if kr == kIOReturnSuccess {
                DispatchQueue.main.async {
                    self.onHardwareModeUpdated?(mode)
                }
            }
        }
        CFRunLoopWakeUp(rl)
    }

    // MARK: - HID RunLoop & Hotplug

    private func runLoopMain() {
        // Promote 1000Hz IMU HID thread to Mach Real-Time Time-Constraint scheduling for sub-ms jitter
        RealtimeThreadHelper.promoteCurrentThread(periodMs: 1.0, computationMs: 0.25, constraintMs: 0.75)

        let rl = CFRunLoopGetCurrent()!
        self.hidRunLoop = rl

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = mgr

        let matches: [[String: Any]] = [
            [kIOHIDVendorIDKey as String: Self.vendorID, kIOHIDProductIDKey as String: Int(XrealModel.air.rawValue)],
            [kIOHIDVendorIDKey as String: Self.vendorID, kIOHIDProductIDKey as String: Int(XrealModel.air2.rawValue)],
            [kIOHIDVendorIDKey as String: Self.vendorID, kIOHIDProductIDKey as String: Int(XrealModel.air2Pro.rawValue)],
            [kIOHIDVendorIDKey as String: Self.vendorID, kIOHIDProductIDKey as String: Int(XrealModel.air2Ultra.rawValue)]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(mgr, matches as CFArray)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { ctx, _, _, device in
            guard let ctx = ctx else { return }
            let hw = Unmanaged<XrealHardwareManager>.fromOpaque(ctx).takeUnretainedValue()
            hw.handleDeviceAttached(device)
        }, selfPtr)

        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { ctx, _, _, device in
            guard let ctx = ctx else { return }
            let hw = Unmanaged<XrealHardwareManager>.fromOpaque(ctx).takeUnretainedValue()
            hw.handleDeviceRemoved(device)
        }, selfPtr)

        IOHIDManagerScheduleWithRunLoop(mgr, rl, CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))

        // Keep RunLoop alive even when no HID devices are attached
        var timerCtx = CFRunLoopTimerContext()
        if let keepAlive = CFRunLoopTimerCreate(
            kCFAllocatorDefault,
            CFAbsoluteTimeGetCurrent() + 3600,
            3600,
            0,
            0,
            { _, _ in },
            &timerCtx
        ) {
            CFRunLoopAddTimer(rl, keepAlive, .defaultMode)
        }

        CFRunLoopRun()
    }

    private func handleDeviceAttached(_ device: IOHIDDevice) {
        let pid = UInt16(IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0)
        guard let model = XrealModel(rawValue: pid),
              let iface = Self.getInterfaceNumber(device) else { return }

        if iface == model.imuInterface && imuDevice == nil {
            if IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess {
                imuDevice = device
                connectedModel = model
                if let rl = hidRunLoop {
                    CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
                        self?.setupImuInterface(device, model: model)
                    }
                    CFRunLoopWakeUp(rl)
                }
            }
        } else if iface == model.mcuInterface && mcuDevice == nil {
            if IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess {
                mcuDevice = device
                setupMcuInterface(device)
            }
        }
    }

    private func handleDeviceRemoved(_ device: IOHIDDevice) {
        if let imu = imuDevice, CFEqual(imu, device) {
            imuDevice = nil
            connectedModel = nil
            tracker.markDisconnected()
            DispatchQueue.main.async { [weak self] in
                self?.onConnectionChanged?(false, "未连接眼镜（等待插入 USB-C）")
            }
        } else if let mcu = mcuDevice, CFEqual(mcu, device) {
            mcuDevice = nil
        }
    }

    private func teardownDevices() {
        if let imu = imuDevice {
            var stopCmd = Self.makeImuCommand(cmdId: 0x19, payload: [0x00])
            IOHIDDeviceSetReport(imu, kIOHIDReportTypeOutput, 0, &stopCmd, stopCmd.count)
            IOHIDDeviceClose(imu, IOOptionBits(kIOHIDOptionsTypeNone))
            imuDevice = nil
        }
        if let mcu = mcuDevice {
            IOHIDDeviceClose(mcu, IOOptionBits(kIOHIDOptionsTypeNone))
            mcuDevice = nil
        }
    }

    // MARK: - IMU Setup & Factory Calibration Reader

    private func setupImuInterface(_ device: IOHIDDevice, model: XrealModel) {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            device,
            &imuReportBuf,
            imuReportBuf.count,
            { ctx, _, _, _, _, report, length in
                guard let ctx = ctx else { return }
                let hw = Unmanaged<XrealHardwareManager>.fromOpaque(ctx).takeUnretainedValue()
                hw.onImuReport(report, length: length)
            },
            selfPtr
        )
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

        // Attempt fast factory calibration JSON read (<350ms), extracting IMU biases AND exact optical FOV
        let cal = readFactoryCalibration(device: device)
        tracker.resetForNewDevice(factoryGyroBias: cal?.gyro, factoryAccelBias: cal?.accel)
        if let fovDeg = cal?.verticalFovDeg {
            DispatchQueue.main.async { [weak self] in
                self?.onFactoryFOVCalibrated?(fovDeg)
            }
        }

        var startCmd = Self.makeImuCommand(cmdId: 0x19, payload: [0x01])
        IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, &startCmd, startCmd.count)

        let modelName = model.displayName
        DispatchQueue.main.async { [weak self] in
            self?.onConnectionChanged?(true, "已连接 \(modelName) (1000Hz IMU)")
        }
    }

    private func readFactoryCalibration(device: IOHIDDevice) -> (gyro: SIMD3<Double>?, accel: SIMD3<Double>?, verticalFovDeg: Float?)? {
        _ = sendImuCommandSync(device: device, cmdId: 0x19, payload: [0x00], timeout: 0.08)
        guard let lenBytes = sendImuCommandSync(device: device, cmdId: 0x14, payload: [], timeout: 0.10),
              lenBytes.count >= 4 else { return nil }

        let totalLen = Int(lenBytes[0]) | (Int(lenBytes[1]) << 8) | (Int(lenBytes[2]) << 16) | (Int(lenBytes[3]) << 24)
        guard totalLen > 10 && totalLen < 16384 else { return nil }

        var jsonBytes: [UInt8] = []
        jsonBytes.reserveCapacity(totalLen)
        let deadline = CFAbsoluteTimeGetCurrent() + 0.35
        while jsonBytes.count < totalLen && CFAbsoluteTimeGetCurrent() < deadline {
            guard let chunk = sendImuCommandSync(device: device, cmdId: 0x15, payload: [], timeout: 0.05),
                  !chunk.isEmpty else { break }
            jsonBytes.append(contentsOf: chunk)
        }
        guard jsonBytes.count >= totalLen,
              let obj = try? JSONSerialization.jsonObject(with: Data(jsonBytes.prefix(totalLen))) as? [String: Any] else {
            return nil
        }

        var gyroBias: SIMD3<Double>?
        var accelBias: SIMD3<Double>?
        if let imuDict = obj["IMU"] as? [String: Any],
           let dev1 = imuDict["device_1"] as? [String: Any],
           let gb = dev1["gyro_bias"] as? [Double], gb.count == 3,
           let ab = dev1["accel_bias"] as? [Double], ab.count == 3 {
            gyroBias = SIMD3<Double>(gb[0], -gb[1], -gb[2])
            accelBias = SIMD3<Double>(ab[0], -ab[1], -ab[2])
        }

        // Extract exact factory vertical FOV from display intrinsic matrices k_left_display / k_right_display
        // Matrix is 3x3 row-major: [fx, 0, cx,  0, fy, cy,  0, 0, 1] -> fy is index 4
        var verticalFovDeg: Float?
        if let disp = obj["display"] as? [String: Any] {
            var resH: Double = 1080.0
            if let res = disp["resolution"] as? [Double], res.count >= 2, res[1] > 100 {
                resH = res[1]
            }
            var fySum = 0.0
            var fyCount = 0.0
            for key in ["k_left_display", "k_right_display"] {
                if let k = disp[key] as? [Double], k.count >= 9, k[4] > 200 {
                    fySum += k[4]
                    fyCount += 1.0
                }
            }
            if fyCount > 0 {
                let fyAvg = fySum / fyCount
                let fovRad = 2.0 * atan(resH / (2.0 * fyAvg))
                let fovDeg = Float(fovRad * 180.0 / .pi)
                if fovDeg >= 15.0 && fovDeg <= 36.0 {
                    verticalFovDeg = fovDeg
                }
            }
        }

        return (gyroBias, accelBias, verticalFovDeg)
    }

    private func sendImuCommandSync(device: IOHIDDevice, cmdId: UInt8, payload: [UInt8], timeout: TimeInterval) -> [UInt8]? {
        pendingImuCmdId = cmdId
        pendingImuResponse = nil
        var pkt = Self.makeImuCommand(cmdId: cmdId, payload: payload)
        guard IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, &pkt, pkt.count) == kIOReturnSuccess else {
            pendingImuCmdId = nil
            return nil
        }
        let end = CFAbsoluteTimeGetCurrent() + timeout
        while pendingImuResponse == nil && CFAbsoluteTimeGetCurrent() < end {
            CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.004, true)
        }
        let resp = pendingImuResponse
        pendingImuCmdId = nil
        pendingImuResponse = nil
        return resp
    }

    private func onImuReport(_ report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        guard length >= 8 else { return }

        // Check if this is a command acknowledgement packet (head == 0xAA)
        if report[0] == 0xAA {
            let pktLen = Int(Self.readU16LE(report, 5))
            let cmdId = report[7]
            if cmdId == pendingImuCmdId {
                let dataLen = max(0, min(length - 8, pktLen - 3))
                var bytes = [UInt8](repeating: 0, count: dataLen)
                for i in 0..<dataLen { bytes[i] = report[8 + i] }
                pendingImuResponse = bytes
            }
            return
        }

        // Standard 1000Hz IMU telemetry report (0x01, 0x02)
        guard length >= 42, report[0] == 0x01, report[1] == 0x02 else { return }

        let tsUs = Self.readU64LE(report, 4) / 1000
        let gyroMul = Double(Self.readU16LE(report, 12))
        let gyroDiv = Double(Self.readU32LE(report, 14))
        let accMul = Double(Self.readU16LE(report, 27))
        let accDiv = Double(Self.readU32LE(report, 29))
        guard gyroDiv > 0, accDiv > 0 else { return }

        let gx = Double(Self.readI24LE(report, 18)) * gyroMul / gyroDiv * (.pi / 180.0)
        let gy = Double(Self.readI24LE(report, 21)) * gyroMul / gyroDiv * (.pi / 180.0)
        let gz = Double(Self.readI24LE(report, 24)) * gyroMul / gyroDiv * (.pi / 180.0)

        let ax = Double(Self.readI24LE(report, 33)) * accMul / accDiv * 9.81
        let ay = Double(Self.readI24LE(report, 36)) * accMul / accDiv * 9.81
        let az = Double(Self.readI24LE(report, 39)) * accMul / accDiv * 9.81

        // Map to right-handed camera frame (+X Right, +Y Up, +Z Back)
        let mappedGyro = SIMD3<Double>(-gx, gz, gy)
        let mappedAcc = SIMD3<Double>(-ax, az, ay)

        tracker.processSample(timestampUs: tsUs, rawGyro: mappedGyro, rawAcc: mappedAcc)
    }

    // MARK: - MCU Interface (Physical Buttons & Hardware Refresh Mode)

    private func setupMcuInterface(_ device: IOHIDDevice) {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            device,
            &mcuReportBuf,
            mcuReportBuf.count,
            { ctx, _, _, _, _, report, length in
                guard let ctx = ctx else { return }
                let hw = Unmanaged<XrealHardwareManager>.fromOpaque(ctx).takeUnretainedValue()
                hw.onMcuReport(report, length: length)
            },
            selfPtr
        )
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

        // Query current hardware display mode passively
        var query = Self.makeMcuCommand(cmdId: 0x07, payload: [])
        IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, &query, query.count)
    }

    private func onMcuReport(_ report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        guard length >= 23, report[0] == 0xFD else { return }
        let pktLen = Int(Self.readU16LE(report, 5))
        let cmdId = Self.readU16LE(report, 15)
        let dataCount = max(0, min(length - 22, pktLen - 17))

        if cmdId == 0x6C05 && dataCount >= 1 {
            // Glasses physical button press!
            let btn = report[22]
            DispatchQueue.main.async { [weak self] in
                self?.onPhysicalButtonPressed?(btn)
            }
        } else if cmdId == 0x0007 && dataCount >= 2 {
            let modeByte = report[23]
            if let mode = XrealHardwareDisplayMode(rawValue: modeByte) {
                DispatchQueue.main.async { [weak self] in
                    self?.onHardwareModeUpdated?(mode)
                }
            }
        }
    }

    // MARK: - Packet Encoding & Byte Helpers

    static func crc32(_ data: ArraySlice<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data {
            crc ^= UInt32(b)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? ((crc >> 1) ^ 0xEDB8_8320) : (crc >> 1)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    static func makeImuCommand(cmdId: UInt8, payload: [UInt8]) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 64)
        buf[0] = 0xAA
        let len = UInt16(payload.count + 3)
        buf[5] = UInt8(len & 0xFF)
        buf[6] = UInt8((len >> 8) & 0xFF)
        buf[7] = cmdId
        for (i, b) in payload.prefix(56).enumerated() { buf[8 + i] = b }
        let c = crc32(buf[5..<(5 + Int(len))])
        buf[1] = UInt8(c & 0xFF)
        buf[2] = UInt8((c >> 8) & 0xFF)
        buf[3] = UInt8((c >> 16) & 0xFF)
        buf[4] = UInt8((c >> 24) & 0xFF)
        return buf
    }

    static func makeMcuCommand(cmdId: UInt16, payload: [UInt8]) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 64)
        buf[0] = 0xFD
        let len = UInt16(payload.count + 17)
        buf[5] = UInt8(len & 0xFF)
        buf[6] = UInt8((len >> 8) & 0xFF)
        // request_id = 0x1337
        buf[7] = 0x37; buf[8] = 0x13; buf[9] = 0; buf[10] = 0
        // cmd_id
        buf[15] = UInt8(cmdId & 0xFF)
        buf[16] = UInt8((cmdId >> 8) & 0xFF)
        for (i, b) in payload.prefix(42).enumerated() { buf[22 + i] = b }
        let c = crc32(buf[5..<(5 + Int(len))])
        buf[1] = UInt8(c & 0xFF)
        buf[2] = UInt8((c >> 8) & 0xFF)
        buf[3] = UInt8((c >> 16) & 0xFF)
        buf[4] = UInt8((c >> 24) & 0xFF)
        return buf
    }

    @inline(__always) static func readU16LE(_ p: UnsafePointer<UInt8>, _ o: Int) -> UInt16 {
        UInt16(p[o]) | (UInt16(p[o + 1]) << 8)
    }

    @inline(__always) static func readU32LE(_ p: UnsafePointer<UInt8>, _ o: Int) -> UInt32 {
        UInt32(p[o]) | (UInt32(p[o + 1]) << 8) | (UInt32(p[o + 2]) << 16) | (UInt32(p[o + 3]) << 24)
    }

    @inline(__always) static func readU64LE(_ p: UnsafePointer<UInt8>, _ o: Int) -> UInt64 {
        UInt64(readU32LE(p, o)) | (UInt64(readU32LE(p, o + 4)) << 32)
    }

    @inline(__always) static func readI24LE(_ p: UnsafePointer<UInt8>, _ o: Int) -> Int32 {
        var v = Int32(p[o]) | (Int32(p[o + 1]) << 8) | (Int32(p[o + 2]) << 16)
        if (v & 0x800000) != 0 { v |= ~0xFFFFFF }
        return v
    }

    static func getInterfaceNumber(_ device: IOHIDDevice) -> Int? {
        let service = IOHIDDeviceGetService(device)
        if service == 0 { return nil }
        var current = service
        IOObjectRetain(current)
        for _ in 0..<6 {
            if let prop = IORegistryEntryCreateCFProperty(current, "bInterfaceNumber" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber {
                IOObjectRelease(current)
                return prop.intValue
            }
            var parent: io_registry_entry_t = 0
            let kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            IOObjectRelease(current)
            if kr != KERN_SUCCESS { return nil }
            current = parent
        }
        IOObjectRelease(current)
        return nil
    }
}
