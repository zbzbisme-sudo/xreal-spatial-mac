import Foundation
import Darwin.Mach
import simd
import os

/// Requests macOS Mach Real-Time Time-Constraint scheduling for low-jitter XR threads (no root required).
enum RealtimeThreadHelper {
    @discardableResult
    static func promoteCurrentThread(periodMs: Double, computationMs: Double, constraintMs: Double) -> Bool {
        var tb = mach_timebase_info_data_t()
        guard mach_timebase_info(&tb) == KERN_SUCCESS, tb.numer > 0 else { return false }
        let ticksPerMs = 1_000_000.0 * Double(tb.denom) / Double(tb.numer)

        var policy = thread_time_constraint_policy_data_t(
            period: UInt32(max(1.0, periodMs * ticksPerMs)),
            computation: UInt32(max(1.0, computationMs * ticksPerMs)),
            constraint: UInt32(max(1.0, constraintMs * ticksPerMs)),
            preemptible: 1
        )
        let count = mach_msg_type_number_t(
            MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size
        )
        let kr = withUnsafeMutablePointer(to: &policy) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                thread_policy_set(
                    mach_thread_self(),
                    thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY),
                    intPtr,
                    count
                )
            }
        }
        return kr == KERN_SUCCESS
    }
}

enum TrackingMode: Int, CaseIterable {
    case anchor = 0       // 3DoF 空间锚定
    case smoothFollow = 1 // 平滑跟随（带阅读防抖死区）
    case sideview = 2     // 灵动侧窗（右上角悬浮小窗）

    var title: String {
        switch self {
        case .anchor: return "空间锚定 (3DoF 锁定)"
        case .smoothFollow: return "平滑跟随 (Smooth Follow)"
        case .sideview: return "灵动侧窗 (Sideview 小窗)"
        }
    }
}

struct TrackerSnapshot {
    var rawOrientation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    var predictedOrientation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    var eulerDeg: SIMD3<Float> = .zero // (pitch, yaw, roll)
    var sampleRateHz: Double = 0
    var isCalibrating: Bool = true
}

/// High-precision 1000Hz 3DoF Mahony Quaternion Tracker with:
/// 1. Factory bias + motion-safe startup calibration
/// 2. Continuous 0.5s stationary drift elimination
/// 3. On-demand Late-Latching dynamic pose prediction with deceleration damping (zero stop-overshoot)
final class HeadTracker {
    private var lock = os_unfair_lock()
    private var latest = TrackerSnapshot()
    private var latestQuatD = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private var latestOmegaD = SIMD3<Double>.zero
    private var latestSampleHostTime: UInt64 = 0

    // Internal 1000Hz state (accessed on IMU thread)
    private var q = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private var smoothedOmega = SIMD3<Double>.zero
    private var lastTimestampUs: UInt64 = 0
    private var initialGravityAligned = false

    // Startup / manual bias calibration (1.2s = 1200 samples averages out breathing/pulse cycles)
    private var calibrating = true
    private let startupTargetSamples = 1200
    private var startupCount = 0
    private var startupSum = SIMD3<Double>.zero
    private var gyroBias = SIMD3<Double>.zero
    private var accelBias = SIMD3<Double>.zero

    // Human-head-aware 1.5s RMS stationary thermal drift tracker (cancels MEMS warmup yaw drift while worn!)
    private let stationaryWindowSize = 1500 // 1.5s at 1000Hz
    private var stationaryCount = 0
    private var stationarySum = SIMD3<Double>.zero
    private var stationarySumSq = SIMD3<Double>.zero

    // Sample rate measurement
    private var rateCount = 0
    private var rateStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private let timebaseSecPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return (Double(tb.numer) / Double(max(1, tb.denom))) * 1e-9
    }()

    func resetForNewDevice(factoryGyroBias: SIMD3<Double>? = nil, factoryAccelBias: SIMD3<Double>? = nil) {
        os_unfair_lock_lock(&lock)
        q = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        latestQuatD = q
        smoothedOmega = .zero
        latestOmegaD = .zero
        latestSampleHostTime = 0
        lastTimestampUs = 0
        initialGravityAligned = false
        startupCount = 0
        startupSum = .zero
        gyroBias = factoryGyroBias ?? .zero
        accelBias = factoryAccelBias ?? .zero
        calibrating = (factoryGyroBias == nil)
        resetStationaryWindow()
        latest = TrackerSnapshot()
        latest.isCalibrating = calibrating
        os_unfair_lock_unlock(&lock)
    }

    func requestRecalibrate() {
        os_unfair_lock_lock(&lock)
        calibrating = true
        startupCount = 0
        startupSum = .zero
        resetStationaryWindow()
        latest.isCalibrating = true
        os_unfair_lock_unlock(&lock)
    }

    func markDisconnected() {
        os_unfair_lock_lock(&lock)
        latest.sampleRateHz = 0
        latest.isCalibrating = false
        os_unfair_lock_unlock(&lock)
    }

    func snapshot() -> TrackerSnapshot {
        os_unfair_lock_lock(&lock)
        let s = latest
        os_unfair_lock_unlock(&lock)
        return s
    }

    /// Software Late-Latching snapshot: called right after `CAMetalLayer.nextDrawable()` returns.
    /// Uses continuous low-pass filtered angular velocity with conservative, smooth scanout prediction (4–10ms)
    /// to avoid overshoot or noise amplification during fast head shakes.
    func snapshotLateLatched(targetScanoutHostTime: UInt64, panelDelaySeconds: Double = 0.005) -> TrackerSnapshot {
        os_unfair_lock_lock(&lock)
        var s = latest
        let baseQ = latestQuatD
        let omega = latestOmegaD
        let sampleHT = latestSampleHostTime
        os_unfair_lock_unlock(&lock)

        let speed = simd_length(omega)
        guard speed > 0.03 else {
            s.predictedOrientation = s.rawOrientation
            return s
        }

        let nowHT = mach_absolute_time()
        let refHT = (sampleHT > 0 && nowHT >= sampleHT) ? sampleHT : nowHT
        let deltaTicks = (targetScanoutHostTime > refHT) ? (targetScanoutHostTime - refHT) : 0
        // Smooth, conservative prediction window [4ms, 10ms] — prevents phase overshoot on rapid head shakes
        let dtScanout = Double(deltaTicks) * timebaseSecPerTick
        let leadSec = min(0.010, max(0.004, dtScanout * 0.5 + panelDelaySeconds))

        let predAngle = speed * leadSec
        let predAxis = omega / speed
        let qPred = simd_normalize(baseQ * simd_quatd(angle: predAngle, axis: predAxis))
        s.predictedOrientation = simd_quatf(
            ix: Float(qPred.imag.x),
            iy: Float(qPred.imag.y),
            iz: Float(qPred.imag.z),
            r: Float(qPred.real)
        )
        return s
    }

    /// Called at 1000Hz on the dedicated real-time XREAL HID thread.
    func processSample(timestampUs: UInt64, rawGyro: SIMD3<Double>, rawAcc: SIMD3<Double>) {
        let acc = rawAcc - accelBias
        let accNorm = simd_length(acc)
        guard accNorm > 0.5 else { return }

        os_unfair_lock_lock(&lock)
        let isCalib = calibrating
        os_unfair_lock_unlock(&lock)

        if !initialGravityAligned {
            alignInitialGravity(accUnit: acc / accNorm)
            initialGravityAligned = true
        }

        if isCalib {
            if simd_length(rawGyro) < 0.18 {
                startupSum += rawGyro
                startupCount += 1
                if startupCount >= startupTargetSamples {
                    gyroBias = startupSum / Double(startupCount)
                    os_unfair_lock_lock(&lock)
                    calibrating = false
                    latest.isCalibrating = false
                    os_unfair_lock_unlock(&lock)
                }
            }
        } else {
            updateStationaryBiasTracker(rawGyro: rawGyro)
        }

        var dt: Double = 0.001
        if lastTimestampUs > 0 && timestampUs > lastTimestampUs {
            let delta = Double(timestampUs - lastTimestampUs) * 1e-6
            if delta > 0.0001 && delta < 0.05 { dt = delta }
        }
        lastTimestampUs = timestampUs

        let unbiasedGyro = rawGyro - gyroBias

        // Continuous ~32Hz low-pass filter on angular velocity for prediction (kills 1000Hz MEMS vibration noise
        // without adding noticeable lag on 1-4Hz human head motion)
        let speed = simd_length(unbiasedGyro)
        let predAlpha = 0.18
        smoothedOmega = smoothedOmega * (1.0 - predAlpha) + unbiasedGyro * predAlpha

        var omega = unbiasedGyro
        // True C1-smooth zero-velocity deadzone: eliminates silent residual bias drift (<0.26 deg/s -> exact 0)
        // while ramping smoothly between 0.26 deg/s and 0.86 deg/s so slow intentional head turns feel seamless.
        let deadLow = 0.0045
        let deadHigh = 0.015
        if speed <= deadLow {
            omega = .zero
        } else if speed < deadHigh {
            let t = (speed - deadLow) / (deadHigh - deadLow)
            let smooth = t * t * (3.0 - 2.0 * t)
            omega *= smooth
        }

        // Mahony gravity feedback (locks pitch & roll to true real-world horizon)
        if accNorm > 7.8 && accNorm < 11.8 {
            let aUnit = acc / accNorm
            let estUp = q.inverse.act(SIMD3<Double>(0, 1, 0))
            let err = simd_cross(aUnit, estUp)
            let kp: Double = isCalib ? 4.5 : 1.15
            omega += err * kp
        }

        let angle = simd_length(omega) * dt
        if angle > 1e-9 {
            let axis = omega / simd_length(omega)
            q = simd_normalize(q * simd_quatd(angle: angle, axis: axis))
        }

        rateCount += 1
        let now = CFAbsoluteTimeGetCurrent()
        var hz = latest.sampleRateHz
        if now - rateStart >= 0.5 {
            hz = Double(rateCount) / (now - rateStart)
            rateCount = 0
            rateStart = now
        }

        let euler = Self.quatToYXZEulerDeg(q)
        let rawQuatF = simd_quatf(ix: Float(q.imag.x), iy: Float(q.imag.y), iz: Float(q.imag.z), r: Float(q.real))
        let arrivalHT = mach_absolute_time()

        os_unfair_lock_lock(&lock)
        latestQuatD = q
        latestOmegaD = smoothedOmega
        latestSampleHostTime = arrivalHT
        latest.rawOrientation = rawQuatF
        latest.predictedOrientation = rawQuatF
        latest.eulerDeg = euler
        latest.sampleRateHz = hz
        os_unfair_lock_unlock(&lock)
    }

    private func updateStationaryBiasTracker(rawGyro: SIMD3<Double>) {
        let diff = rawGyro - gyroBias
        // Instantaneous cap rejects active head turns while tolerating human pulse/breathing/typing micro-sway
        if abs(diff.x) < 0.07 && abs(diff.y) < 0.07 && abs(diff.z) < 0.07 {
            stationarySum += rawGyro
            stationarySumSq += rawGyro * rawGyro
            stationaryCount += 1

            if stationaryCount >= stationaryWindowSize {
                let n = Double(stationaryCount)
                let mean = stationarySum / n
                let meanDiff = simd_abs(mean - gyroBias)
                let variance = simd_max(.zero, (stationarySumSq / n) - (mean * mean))
                let stdDev = SIMD3<Double>(sqrt(variance.x), sqrt(variance.y), sqrt(variance.z))

                // If 1.5s mean is within 2.0 deg/s (0.035 rad/s) of current bias AND RMS stdDev < 1.4 deg/s (0.025 rad/s),
                // the user is reading/watching steadily — gently absorb thermal MEMS gyro drift!
                if meanDiff.x < 0.035 && meanDiff.y < 0.035 && meanDiff.z < 0.035 &&
                   stdDev.x < 0.025 && stdDev.y < 0.025 && stdDev.z < 0.025 {
                    gyroBias = gyroBias * 0.85 + mean * 0.15
                }
                resetStationaryWindow()
            }
        } else {
            resetStationaryWindow()
        }
    }

    private func resetStationaryWindow() {
        stationaryCount = 0
        stationarySum = .zero
        stationarySumSq = .zero
    }

    private func alignInitialGravity(accUnit: SIMD3<Double>) {
        let up = SIMD3<Double>(0, 1, 0)
        let d = max(-1.0, min(1.0, simd_dot(accUnit, up)))
        let c = simd_cross(accUnit, up)
        let len = simd_length(c)
        if len > 1e-6 {
            q = simd_normalize(simd_quatd(angle: acos(d), axis: c / len))
        }
    }

    static func quatToYXZEulerDeg(_ q: simd_quatd) -> SIMD3<Float> {
        let m = simd_matrix3x3(q)
        let fwd = -m.columns.2
        let yaw = atan2(-fwd.x, -fwd.z) * 180.0 / .pi
        let pitch = asin(max(-1.0, min(1.0, fwd.y))) * 180.0 / .pi
        let right = m.columns.0
        let roll = atan2(right.y, m.columns.1.y) * 180.0 / .pi
        return SIMD3<Float>(Float(pitch), Float(yaw), Float(roll))
    }

    static func uprightOrientationFacing(_ cameraOrientation: simd_quatf) -> simd_quatf {
        let fwd = cameraOrientation.act(SIMD3<Float>(0, 0, -1))
        let yaw = atan2(-fwd.x, -fwd.z)
        let pitch = asin(max(-0.85, min(0.85, fwd.y)))
        let qYaw = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        let qPitch = simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
        return simd_normalize(qYaw * qPitch)
    }
}
