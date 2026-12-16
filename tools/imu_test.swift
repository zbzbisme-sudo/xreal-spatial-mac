import Foundation
import IOKit.hid

// Standard IEEE CRC32
func crc32(_ data: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for b in data {
        crc ^= UInt32(b)
        for _ in 0..<8 {
            if (crc & 1) != 0 {
                crc = (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >>= 1
            }
        }
    }
    return crc ^ 0xFFFF_FFFF
}

func makeImuCommand(cmdId: UInt8, payload: [UInt8]) -> [UInt8] {
    var buf = [UInt8](repeating: 0, count: 64)
    buf[0] = 0xAA
    let length = UInt16(payload.count + 3)
    buf[5] = UInt8(length & 0xFF)
    buf[6] = UInt8((length >> 8) & 0xFF)
    buf[7] = cmdId
    for (i, b) in payload.enumerated() {
        buf[8 + i] = b
    }
    let crcInput = Array(buf[5..<(5 + Int(length))])
    let c = crc32(crcInput)
    buf[1] = UInt8(c & 0xFF)
    buf[2] = UInt8((c >> 8) & 0xFF)
    buf[3] = UInt8((c >> 16) & 0xFF)
    buf[4] = UInt8((c >> 24) & 0xFF)
    return buf
}

func readU16LE(_ data: UnsafePointer<UInt8>, _ offset: Int) -> UInt16 {
    return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
}

func readU32LE(_ data: UnsafePointer<UInt8>, _ offset: Int) -> UInt32 {
    return UInt32(data[offset])
        | (UInt32(data[offset + 1]) << 8)
        | (UInt32(data[offset + 2]) << 16)
        | (UInt32(data[offset + 3]) << 24)
}

func readU64LE(_ data: UnsafePointer<UInt8>, _ offset: Int) -> UInt64 {
    let lo = UInt64(readU32LE(data, offset))
    let hi = UInt64(readU32LE(data, offset + 4))
    return lo | (hi << 32)
}

func readI24LE(_ data: UnsafePointer<UInt8>, _ offset: Int) -> Int32 {
    let b0 = Int32(data[offset])
    let b1 = Int32(data[offset + 1])
    let b2 = Int32(data[offset + 2])
    var v = b0 | (b1 << 8) | (b2 << 16)
    if (v & 0x800000) != 0 {
        v |= ~0xFFFFFF
    }
    return v
}

func getInterfaceNumber(_ device: IOHIDDevice) -> Int? {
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

class ImuTester {
    var reportBuffer = [UInt8](repeating: 0, count: 64)
    var sampleCount = 0
    var targetDevice: IOHIDDevice?

    func run() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDVendorIDKey as String: 0x3318,
            kIOHIDProductIDKey as String: 0x0432
        ]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        let openRes = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openRes == kIOReturnSuccess else {
            print("Failed to open HID manager: \(openRes)")
            exit(1)
        }

        guard let deviceSet = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
            print("No XREAL Air 2 Pro HID devices found.")
            exit(1)
        }

        print("Found \(deviceSet.count) HID interfaces on XREAL Air 2 Pro:")
        for dev in deviceSet {
            let iface = getInterfaceNumber(dev) ?? -1
            let usagePage = IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? -1
            let maxIn = IOHIDDeviceGetProperty(dev, kIOHIDMaxInputReportSizeKey as CFString) as? Int ?? -1
            print("  interface=\(iface) usagePage=\(usagePage) maxIn=\(maxIn)")
            if iface == 3 {
                targetDevice = dev
            }
        }

        guard let imuDev = targetDevice else {
            print("IMU interface (interface 3) not found!")
            exit(1)
        }

        let devOpen = IOHIDDeviceOpen(imuDev, IOOptionBits(kIOHIDOptionsTypeNone))
        guard devOpen == kIOReturnSuccess else {
            print("Failed to open IMU device: \(devOpen)")
            exit(1)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            imuDev,
            &reportBuffer,
            reportBuffer.count,
            { context, result, sender, type, reportID, report, reportLength in
                guard let ctx = context else { return }
                let tester = Unmanaged<ImuTester>.fromOpaque(ctx).takeUnretainedValue()
                tester.handleReport(report, length: reportLength)
            },
            selfPtr
        )
        IOHIDDeviceScheduleWithRunLoop(imuDev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

        // Send Enable IMU stream command (0x19, [0x01])
        var cmd = makeImuCommand(cmdId: 0x19, payload: [0x01])
        let sendRes = IOHIDDeviceSetReport(imuDev, kIOHIDReportTypeOutput, 0, &cmd, cmd.count)
        print("Sent Enable IMU command (0x19 -> 1), result=\(sendRes)")

        // Run for up to 3 seconds or until 10 samples received
        CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 3.0, false)
        print("Total IMU samples received: \(sampleCount)")
        IOHIDDeviceClose(imuDev, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    func handleReport(_ report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        if length >= 52 && report[0] == 1 && report[1] == 2 {
            sampleCount += 1
            if sampleCount <= 5 || sampleCount % 200 == 0 {
                let ts = readU64LE(report, 4) / 1000
                let gyroMul = Double(readU16LE(report, 12))
                let gyroDiv = Double(readU32LE(report, 14))
                let gx = Double(readI24LE(report, 18)) * gyroMul / gyroDiv
                let gy = Double(readI24LE(report, 21)) * gyroMul / gyroDiv
                let gz = Double(readI24LE(report, 24)) * gyroMul / gyroDiv

                let accMul = Double(readU16LE(report, 27))
                let accDiv = Double(readU32LE(report, 29))
                let ax = Double(readI24LE(report, 33)) * accMul / accDiv * 9.81
                let ay = Double(readI24LE(report, 36)) * accMul / accDiv * 9.81
                let az = Double(readI24LE(report, 39)) * accMul / accDiv * 9.81

                print(String(format: "[#%d ts=%llu us] Gyro(deg/s): X=%7.2f Y=%7.2f Z=%7.2f | Acc(m/s2): X=%6.2f Y=%6.2f Z=%6.2f",
                             sampleCount, ts, gx, gy, gz, ax, ay, az))
            }
            if sampleCount >= 600 {
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
        }
    }
}

ImuTester().run()
