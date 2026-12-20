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

    /// Mean luminance 0...1 of a rect (global screen points, top-left origin) in the latest frame, sampled on a coarse
    /// grid; nil when no frame is streaming. Used to pick dark or light ink for what G-Pilot writes on the screen.
    func luminance(in rect: CGRect, screenWidth: CGFloat) -> CGFloat? {
        guard let pb = latestBuffer(), screenWidth > 0 else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA, let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let k = CGFloat(w) / screenWidth
        let r = CGRect(x: rect.minX * k, y: rect.minY * k, width: rect.width * k, height: rect.height * k)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard !r.isNull, r.width >= 1, r.height >= 1 else { return nil }
        let px = base.assumingMemoryBound(to: UInt8.self)
        var sum: CGFloat = 0, n: CGFloat = 0
        let sx = max(1, Int(r.width) / 12), sy = max(1, Int(r.height) / 12)
        for y in stride(from: Int(r.minY), to: Int(r.maxY), by: sy) {
            for x in stride(from: Int(r.minX), to: Int(r.maxX), by: sx) {
                let o = y * row + x * 4
                sum += (0.0722 * CGFloat(px[o]) + 0.7152 * CGFloat(px[o + 1]) + 0.2126 * CGFloat(px[o + 2])) / 255
                n += 1
            }
        }
        return n > 0 ? sum / n : nil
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
