import Cocoa
import ScreenCaptureKit
import CoreVideo
import os

struct CapturableWindowInfo {
    let windowID: CGWindowID
    let appName: String
    let title: String
    let size: CGSize

    var menuLabel: String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanTitle.isEmpty {
            return appName
        }
        let short = cleanTitle.count > 34 ? String(cleanTitle.prefix(34)) + "…" : cleanTitle
        return "\(appName) — \(short)"
    }
}

enum CaptureTarget: Equatable {
    case none
    case display(CGDirectDisplayID, width: Int, height: Int)
    case window(CGWindowID)
}

/// Zero-copy GPU ScreenCaptureKit engine supporting:
/// - Main Display (16:9 / Retina downsampled cleanly)
/// - Virtual Extended / 21:9 Ultrawide Display
/// - Individual Desktop-Independent App Window (Vision Pro-style floating window)
final class ContentCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "com.antigravity.xreal.capture", qos: .userInteractive)
    private var lock = os_unfair_lock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestAspect: Float = 16.0 / 9.0
    private var capCount: Int = 0
    private var capStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private(set) var captureFPS: Double = 0

    private(set) var currentTarget: CaptureTarget = .none
    private var hasRequestedSystemPrompt = false
    private var retryWorkItem: DispatchWorkItem?
    var onStatusUpdate: ((String, Bool) -> Void)?

    func currentFrame() -> (pixelBuffer: CVPixelBuffer, aspect: Float)? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard let pb = latestPixelBuffer else { return nil }
        return (pb, latestAspect)
    }

    func stop() {
        retryWorkItem?.cancel()
        retryWorkItem = nil
        currentTarget = .none
        let old = stream
        stream = nil
        os_unfair_lock_lock(&lock)
        latestPixelBuffer = nil
        os_unfair_lock_unlock(&lock)
        Task { try? await old?.stopCapture() }
    }

    func start(target: CaptureTarget) {
        retryWorkItem?.cancel()
        retryWorkItem = nil
        currentTarget = target
        if target == .none {
            stop()
            return
        }

        if !CGPreflightScreenCaptureAccess() && !hasRequestedSystemPrompt {
            hasRequestedSystemPrompt = true
            CGRequestScreenCaptureAccess()
        }

        Task {
            if let old = self.stream {
                self.stream = nil
                try? await old.stopCapture()
            }

            do {
                switch target {
                case .none:
                    return

                case let .display(displayID, width, height):
                    // Retry up to 3 times if a newly created CGVirtualDisplay is still registering with WindowServer
                    var matchedDisplay: SCDisplay?
                    for attempt in 0..<4 {
                        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                        if let found = content.displays.first(where: { $0.displayID == displayID }) {
                            matchedDisplay = found
                            break
                        }
                        if attempt < 3 {
                            try? await Task.sleep(nanoseconds: 200_000_000)
                        }
                    }

                    guard let scDisplay = matchedDisplay else {
                        notify("未找到目标显示器 (ID \(displayID))", active: false)
                        return
                    }

                    let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
                    let config = SCStreamConfiguration()
                    config.width = width
                    config.height = height
                    config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
                    config.pixelFormat = kCVPixelFormatType_32BGRA
                    config.showsCursor = true
                    config.queueDepth = 2

                    let newStream = SCStream(filter: filter, configuration: config, delegate: self)
                    try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
                    try await newStream.startCapture()
                    self.stream = newStream
                    notify("零拷贝捕获运行中 (\(width)×\(height))", active: true)

                case let .window(windowID):
                    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                    guard let scWin = content.windows.first(where: { $0.windowID == windowID }) else {
                        notify("目标窗口已关闭或不可捕获", active: false)
                        return
                    }

                    let filter = SCContentFilter(desktopIndependentWindow: scWin)
                    let scale = NSScreen.main?.backingScaleFactor ?? 2.0
                    let w = max(320, min(2560, Int(scWin.frame.width * scale)))
                    let h = max(240, min(1600, Int(scWin.frame.height * scale)))

                    let config = SCStreamConfiguration()
                    config.width = w
                    config.height = h
                    config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
                    config.pixelFormat = kCVPixelFormatType_32BGRA
                    config.showsCursor = true
                    config.queueDepth = 2

                    let newStream = SCStream(filter: filter, configuration: config, delegate: self)
                    try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
                    try await newStream.startCapture()
                    self.stream = newStream
                    let appName = scWin.owningApplication?.applicationName ?? "窗口"
                    notify("正在悬浮窗口: \(appName)", active: true)
                }
            } catch {
                notify("需要开启「屏幕录制」权限（授权后自动重连）", active: false)
                self.schedulePermissionRetry(for: target)
            }
        }
    }

    private func schedulePermissionRetry(for target: CaptureTarget) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.currentTarget == target else { return }
            self.retryWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, self.currentTarget == target else { return }
                self.start(target: target)
            }
            self.retryWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
        }
    }

    static func listUserWindows() async -> [CapturableWindowInfo] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else {
            return []
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        var results: [CapturableWindowInfo] = []
        for w in content.windows {
            guard w.isOnScreen,
                  w.windowLayer == 0,
                  w.frame.width >= 240,
                  w.frame.height >= 160,
                  let app = w.owningApplication,
                  app.processID != myPID,
                  !app.applicationName.isEmpty else { continue }
            results.append(CapturableWindowInfo(
                windowID: w.windowID,
                appName: app.applicationName,
                title: w.title ?? "",
                size: w.frame.size
            ))
        }
        return results
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let w = Float(CVPixelBufferGetWidth(pb))
        let h = Float(max(1, CVPixelBufferGetHeight(pb)))
        capCount += 1
        let now = CFAbsoluteTimeGetCurrent()
        var newFPS = captureFPS
        if now - capStart >= 1.0 {
            newFPS = Double(capCount) / (now - capStart)
            capCount = 0
            capStart = now
        }
        os_unfair_lock_lock(&lock)
        latestPixelBuffer = pb
        latestAspect = w / h
        captureFPS = newFPS
        os_unfair_lock_unlock(&lock)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        notify("画面流已断开: \(error.localizedDescription)", active: false)
    }

    private func notify(_ text: String, active: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.onStatusUpdate?(text, active)
        }
    }
}
