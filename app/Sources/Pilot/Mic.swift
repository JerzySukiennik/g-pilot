// G-Pilot: microphone to 16 kHz mono PCM16 chunks of 100 ms, the input format of Gemini Live.
import AVFoundation

final class Mic {
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let out = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var pending = Data()
    private let lock = NSLock()
    /// Called on the audio thread with 100 ms of PCM16 (3200 bytes) and its RMS level 0...1.
    var onChunk: ((Data, Float) -> Void)?

    static func permission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    private(set) var running = false

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { throw PilotError.message("Nie widzę mikrofonu.") }
        converter = AVAudioConverter(from: format, to: out)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 20), format: format) { [weak self] buf, _ in
            self?.convert(buf)
        }
        engine.prepare()
        try engine.start()
        running = true
    }

    func stop() {
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock(); pending = Data(); lock.unlock()
    }

    private func convert(_ buf: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = out.sampleRate / buf.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 32
        guard let dst = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: capacity) else { return }
        var fed = false
        var err: NSError?
        converter.convert(to: dst, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard err == nil, dst.frameLength > 0, let p = dst.int16ChannelData?[0] else { return }
        let n = Int(dst.frameLength)
        lock.lock()
        pending.append(UnsafeBufferPointer(start: p, count: n))
        var chunks: [Data] = []
        while pending.count >= 3200 {
            chunks.append(pending.prefix(3200))
            pending.removeFirst(3200)
        }
        lock.unlock()
        for c in chunks {
            let level: Float = c.withUnsafeBytes { raw in
                let s = raw.bindMemory(to: Int16.self)
                var sum: Float = 0
                for v in s { let f = Float(v) / 32768; sum += f * f }
                return min(1, sqrt(sum / Float(max(1, s.count))) * 4)
            }
            onChunk?(Data(c), level)
        }
    }
}
