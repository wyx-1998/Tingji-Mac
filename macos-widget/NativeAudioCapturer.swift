import Foundation
import AVFoundation
import CoreMedia
import ScreenCaptureKit
import Cocoa

enum CaptureMode: String {
    case both = "both"       // 系统声音（腾讯会议对方）+ 麦克风（自己）
    case system = "system"   // 仅系统声音
    case mic = "mic"         // 仅麦克风
}

/// 线程安全的 Float32 单声道音频队列（固定 16kHz）
final class AudioRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private let maxSamples: Int

    init(maxSeconds: Int = 4, sampleRate: Int = 16000) {
        self.maxSamples = maxSeconds * sampleRate
    }

    func append(_ newSamples: [Float]) {
        guard !newSamples.isEmpty else { return }
        lock.lock()
        samples.append(contentsOf: newSamples)
        if samples.count > maxSamples {
            samples.removeFirst(samples.count - maxSamples)
        }
        lock.unlock()
    }

    func pop(count: Int) -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        if samples.isEmpty { return [] }
        let n = min(count, samples.count)
        let out = Array(samples.prefix(n))
        samples.removeFirst(n)
        return out
    }

    func clear() {
        lock.lock()
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}

/// 线性重采样为目标 16kHz 单声道 Float32
func resampleTo16k(_ input: [Float], fromRate: Double, toRate: Double = 16000.0) -> [Float] {
    guard !input.isEmpty else { return [] }
    if abs(fromRate - toRate) < 1.0 { return input }
    let ratio = fromRate / toRate
    let outLen = max(1, Int(Double(input.count) / ratio))
    var out = [Float](repeating: 0, count: outLen)
    let lastIdx = input.count - 1
    for i in 0..<outLen {
        let pos = Double(i) * ratio
        let idx = Int(pos)
        let frac = Float(pos - Double(idx))
        let s0 = input[min(idx, lastIdx)]
        let s1 = input[min(idx + 1, lastIdx)]
        out[i] = s0 + (s1 - s0) * frac
    }
    return out
}

/// 原生双路采集器：ScreenCaptureKit（系统音频） + AVAudioEngine（麦克风） -> 16kHz Int16 PCM
final class NativeAudioCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let targetRate: Double = 16000.0
    private let chunkSamples = 1600 // 100ms @ 16kHz

    private var mode: CaptureMode = .both
    private var scStream: SCStream?
    private var audioEngine: AVAudioEngine?
    private var mixTimer: DispatchSourceTimer?

    private let sysRing = AudioRingBuffer()
    private let micRing = AudioRingBuffer()
    private let captureQueue = DispatchQueue(label: "local.tingji.capture", qos: .userInteractive)
    private let mixQueue = DispatchQueue(label: "local.tingji.mix", qos: .userInteractive)

    private var isRunning = false
    private var generation: Int = 0
    private var startTask: Task<Void, Never>?
    private var onChunk: ((Data, Float, Float) -> Void)?
    private var onError: ((String, Bool) -> Void)? // (message, needsScreenPermission)

    func start(
        mode: CaptureMode,
        onChunk: @escaping (Data, Float, Float) -> Void,
        onError: @escaping (String, Bool) -> Void,
        onStarted: @escaping () -> Void
    ) {
        stop()
        generation += 1
        let gen = generation
        self.mode = mode
        self.onChunk = onChunk
        self.onError = onError
        self.sysRing.clear()
        self.micRing.clear()

        startTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                if mode == .both || mode == .mic {
                    let granted = await self.requestMicPermission()
                    guard !Task.isCancelled, self.generation == gen else { return }
                    guard granted else {
                        onError("未获得麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」勾选「伢记」", false)
                        return
                    }
                }

                if mode == .both || mode == .system {
                    try await self.startSystemAudioCapture(expectedGen: gen)
                    guard !Task.isCancelled, self.generation == gen else {
                        self.stop()
                        return
                    }
                }

                if mode == .both || mode == .mic {
                    try self.startMicCapture()
                    guard !Task.isCancelled, self.generation == gen else {
                        self.stop()
                        return
                    }
                }

                self.isRunning = true
                self.startMixTimer()
                onStarted()
            } catch {
                guard !Task.isCancelled, self.generation == gen else { return }
                self.stop()
                let msg = error.localizedDescription
                let needPerm = (mode == .both || mode == .system) &&
                    (msg.lowercased().contains("declined") ||
                     msg.lowercased().contains("permission") ||
                     msg.lowercased().contains("tcc") ||
                     msg.contains("拒绝") ||
                     (error as NSError).code == -3801)
                if needPerm {
                    onError("需要授予「屏幕与系统音频录制」权限才能录制腾讯会议对方声音（点击右侧按钮前往系统设置勾选「伢记」后重试）", true)
                } else {
                    onError("音频采集启动失败：\(msg)", false)
                }
            }
        }
    }

    func stop() {
        generation += 1
        startTask?.cancel()
        startTask = nil
        isRunning = false
        onChunk = nil
        onError = nil
        mixTimer?.cancel()
        mixTimer = nil

        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            audioEngine = nil
        }

        if let stream = scStream {
            scStream = nil
            Task {
                try? await stream.stopCapture()
            }
        }

        sysRing.clear()
        micRing.clear()
    }

    // MARK: - Permissions

    private func requestMicPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    cont.resume(returning: ok)
                }
            }
        default:
            return false
        }
    }

    // MARK: - System Audio (ScreenCaptureKit)

    private func startSystemAudioCapture(expectedGen: Int) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard !Task.isCancelled, self.generation == expectedGen else { return }
        guard let display = content.displays.first else {
            throw NSError(domain: "TingjiAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "未检测到显示器，无法捕获系统音频"])
        }

        // 排除自身应用，防止回声自激
        let selfBundleId = Bundle.main.bundleIdentifier
        let excludedApps = content.applications.filter { app in
            if let bid = selfBundleId, app.bundleIdentifier == bid { return true }
            return false
        }

        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Int(targetRate)
        config.channelCount = 1
        // 最小化视频帧开销（ScreenCaptureKit 仅需音频流）
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.queueDepth = 3

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: captureQueue)
        try await stream.startCapture()
        if Task.isCancelled || self.generation != expectedGen {
            try? await stream.stopCapture()
            return
        }
        self.scStream = stream
    }

    // MARK: - Microphone (AVAudioEngine)

    private func startMicCapture() throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        let inRate = hwFormat.sampleRate
        let channels = Int(hwFormat.channelCount)

        guard inRate > 0, channels > 0 else {
            throw NSError(domain: "TingjiAudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "未检测到可用麦克风输入"])
        }

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
            guard let self = self, self.isRunning else { return }
            let frameLen = Int(buffer.frameLength)
            guard frameLen > 0, let floatData = buffer.floatChannelData else { return }

            var mono = [Float](repeating: 0, count: frameLen)
            if channels == 1 {
                let ptr = floatData[0]
                for i in 0..<frameLen { mono[i] = ptr[i] }
            } else {
                let scale = 1.0 / Float(channels)
                for ch in 0..<channels {
                    let ptr = floatData[ch]
                    for i in 0..<frameLen { mono[i] += ptr[i] * scale }
                }
            }

            let resampled = resampleTo16k(mono, fromRate: inRate, toRate: self.targetRate)
            self.micRing.append(resampled)
        }

        engine.prepare()
        try engine.start()
        self.audioEngine = engine
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard isRunning, type == .audio else { return }
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return }

        let asbd = asbdPtr.pointee
        let srcRate = asbd.mSampleRate
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        var neededSize: Int = 0
        let probeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard probeStatus == noErr, neededSize > 0 else { return }

        let rawMem = UnsafeMutableRawPointer.allocate(byteCount: neededSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawMem.deallocate() }
        let ablPtr = rawMem.bindMemory(to: AudioBufferList.self, capacity: 1)
        var blockBuffer: CMBlockBuffer?

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard let firstBuf = abl.first, let basePtr = firstBuf.mData, firstBuf.mDataByteSize > 0 else { return }

        var mono: [Float] = []

        if isFloat {
            if isNonInterleaved {
                let frameCount = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
                mono = [Float](repeating: 0, count: frameCount)
                let bufCount = max(1, abl.count)
                let scale = 1.0 / Float(bufCount)
                for b in abl {
                    guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let n = min(frameCount, Int(b.mDataByteSize) / MemoryLayout<Float>.size)
                    for i in 0..<n { mono[i] += p[i] * scale }
                }
            } else {
                let totalFloats = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
                let frameCount = totalFloats / channels
                mono = [Float](repeating: 0, count: frameCount)
                let p = basePtr.assumingMemoryBound(to: Float.self)
                if channels == 1 {
                    for i in 0..<frameCount { mono[i] = p[i] }
                } else {
                    let scale = 1.0 / Float(channels)
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        for ch in 0..<channels { sum += p[i * channels + ch] }
                        mono[i] = sum * scale
                    }
                }
            }
        } else if asbd.mBitsPerChannel == 16 {
            let totalSamples = Int(firstBuf.mDataByteSize) / MemoryLayout<Int16>.size
            let frameCount = totalSamples / channels
            mono = [Float](repeating: 0, count: frameCount)
            let p = basePtr.assumingMemoryBound(to: Int16.self)
            let scale: Float = 1.0 / (32768.0 * Float(channels))
            for i in 0..<frameCount {
                var sum: Float = 0
                for ch in 0..<channels { sum += Float(p[i * channels + ch]) }
                mono[i] = sum * scale
            }
        }

        guard !mono.isEmpty else { return }
        let resampled = resampleTo16k(mono, fromRate: srcRate, toRate: targetRate)
        sysRing.append(resampled)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if isRunning && self.scStream === stream {
            onError?("系统音频捕获中断：\(error.localizedDescription)", false)
        }
    }

    // MARK: - 100ms Mixer Loop

    private func startMixTimer() {
        let timer = DispatchSource.makeTimerSource(queue: mixQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.emitMixedChunk()
        }
        timer.resume()
        mixTimer = timer
    }

    private func emitMixedChunk() {
        guard isRunning else { return }

        let sysSamples = (mode == .both || mode == .system) ? sysRing.pop(count: chunkSamples) : []
        let micSamples = (mode == .both || mode == .mic) ? micRing.pop(count: chunkSamples) : []

        let outCount = chunkSamples
        var mixed = [Int16](repeating: 0, count: outCount)
        var sysPeak: Float = 0
        var micPeak: Float = 0

        for i in 0..<outCount {
            let s: Float = i < sysSamples.count ? sysSamples[i] : 0
            let m: Float = i < micSamples.count ? micSamples[i] : 0
            let absS = abs(s)
            let absM = abs(m)
            if absS > sysPeak { sysPeak = absS }
            if absM > micPeak { micPeak = absM }

            let combined: Float
            switch mode {
            case .both:
                // 软限幅防双路叠加破音
                let raw = s * 0.92 + m * 0.92
                combined = tanh(raw)
            case .system:
                combined = max(-1.0, min(1.0, s))
            case .mic:
                combined = max(-1.0, min(1.0, m))
            }

            let intVal = Int(round(combined * 32767.0))
            mixed[i] = Int16(max(-32768, min(32767, intVal)))
        }

        let data = mixed.withUnsafeBufferPointer { Data(buffer: $0) }
        onChunk?(data, min(1.0, sysPeak), min(1.0, micPeak))
    }
}
