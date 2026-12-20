// G-Pilot: live stream of the main display (without Pilot's own windows), latest frame as JPEG and settle detection.
import AppKit
import CoreMedia
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox

final class ScreenStream: NSObject, SCStreamOutput, SCStreamDelegate {
    let frameWidth = 1280
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "pilot.frames")
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var changed = Date.distantPast
    private var starting = false

    var isRunning: Bool { stream != nil }

    var lastChange: Date {
        lock.lock(); defer { lock.unlock() }
        return changed
    }

    nonisolated(unsafe) static var verified = false
    static var allowed: Bool { verified || CGPreflightScreenCaptureAccess() }

    static func probe() async -> Bool {
        if allowed { return true }
        verified = (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)) != nil
        return verified
    }

    func start() async throws {
        if stream != nil || starting { return }
        starting = true
        defer { starting = false }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw PilotError.message("Nie widzę ekranu.")
        }
        let me = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = frameWidth
        cfg.height = Int((Double(frameWidth) * Double(display.height) / Double(display.width)).rounded())
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 10)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        cfg.queueDepth = 4
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        for _ in 0..<40 where latestBuffer() == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func stop() {
        guard let s = stream else { return }
        stream = nil
        Task { try? await s.stopCapture() }
        lock.lock(); latest = nil; lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.stream = nil }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = sampleBuffer.imageBuffer else { return }
        lock.lock()
        latest = pb
        changed = Date()
        lock.unlock()
    }

    private func latestBuffer() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    /// A smaller frame for Gemini Live (it downsizes video frames anyway) with the user's ink painted on top,
    /// so the agent sees what the user drew while G-Pilot's own windows stay out of the picture.
    func liveJPEG(width: Int = 1024, ink: [[CGPoint]], screenWidth: CGFloat, quality: Double = 0.6) -> Data? {
        guard let pb = latestBuffer() else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &image)
        guard let image else { return nil }
        let w = min(width, image.width)
        let h = Int((Double(image.height) * Double(w) / Double(image.width)).rounded())
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        if !ink.isEmpty {
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            Board.paintInk(ink, in: ctx, scale: CGFloat(w) / screenWidth)
        }
        guard let out = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    func jpeg(quality: Double = 0.78) -> Data? {
        guard let pb = latestBuffer() else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &image)
        guard let image else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    func settle(since start: Date, expect: TimeInterval) async -> Bool {
        let first = start.addingTimeInterval(expect)
        while lastChange <= start && Date() < first {
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        // The next step looks at the screen again anyway, so a busy screen (a streaming chat, a video) caps the wait.
        let last = Date().addingTimeInterval(0.8)
        while Date() < last && Date().timeIntervalSince(lastChange) < 0.25 {
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return lastChange > start
    }
}
