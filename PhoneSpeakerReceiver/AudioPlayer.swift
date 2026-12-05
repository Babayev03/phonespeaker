import AVFoundation
import Foundation
import SwiftUI
import os.lock

struct AudioStatistics {
    let bufferedMilliseconds: Double
    let underruns: UInt64
    let droppedMilliseconds: Double
}

private final class StereoRingBuffer {
    private let lock: UnsafeMutablePointer<os_unfair_lock_s>
    private var samples: UnsafeMutablePointer<Float>
    private var capacity = 96_000
    private var rate = 48_000.0
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var priming = true
    private var underruns: UInt64 = 0
    private var droppedMilliseconds = 0.0
    private var volume: Float = 1
    private var targetMilliseconds = 30
    private var ioBufferMilliseconds = 5.0

    init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock_s())
        samples = .allocate(capacity: capacity * 2)
        samples.initialize(repeating: 0, count: capacity * 2)
    }

    deinit {
        samples.deinitialize(count: capacity * 2)
        samples.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func configure(rate newRate: Double) {
        let newCapacity = Int(newRate * 2)
        let newSamples = UnsafeMutablePointer<Float>.allocate(capacity: newCapacity * 2)
        newSamples.initialize(repeating: 0, count: newCapacity * 2)
        os_unfair_lock_lock(lock)
        let oldSamples = samples
        let oldCapacity = capacity
        samples = newSamples
        capacity = newCapacity
        rate = newRate
        resetLocked()
        os_unfair_lock_unlock(lock)
        oldSamples.deinitialize(count: oldCapacity * 2)
        oldSamples.deallocate()
    }

    func clear() {
        os_unfair_lock_lock(lock)
        resetLocked()
        os_unfair_lock_unlock(lock)
    }

    private func resetLocked() {
        readIndex = 0
        writeIndex = 0
        count = 0
        priming = true
    }

    func setControls(volume: Float, targetMilliseconds: Int) {
        os_unfair_lock_lock(lock)
        self.volume = volume
        self.targetMilliseconds = targetMilliseconds
        os_unfair_lock_unlock(lock)
    }

    func setIOBufferDuration(_ duration: TimeInterval) {
        guard duration.isFinite, duration >= 0 else { return }
        os_unfair_lock_lock(lock)
        ioBufferMilliseconds = duration * 1_000
        os_unfair_lock_unlock(lock)
    }

    func write(_ data: Data, channels: Int) {
        let frameBytes = channels * 2
        let incomingFrames = data.count / frameBytes
        guard incomingFrames > 0 else { return }
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            os_unfair_lock_lock(lock)
            let targetFrames = max(1, Int(rate * Double(targetMilliseconds) / 1_000))
            let overflowMilliseconds = Double(targetMilliseconds) + max(80, 2 * ioBufferMilliseconds)
            let overflowThreshold = Int(rate * overflowMilliseconds / 1_000)
            let totalFrames = count + incomingFrames
            // Keep only the newest target frames when a burst exceeds the latency budget.
            let framesToDrop = totalFrames > min(capacity, overflowThreshold) ? totalFrames - targetFrames : 0
            let oldFramesToDrop = min(count, framesToDrop)
            readIndex = (readIndex + oldFramesToDrop) % capacity
            count -= oldFramesToDrop
            let incomingFramesToDrop = framesToDrop - oldFramesToDrop
            droppedMilliseconds += Double(framesToDrop) / rate * 1_000

            for frame in incomingFramesToDrop..<incomingFrames {
                let offset = frame * frameBytes
                let leftBits = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                let left = Float(Int16(bitPattern: leftBits)) / 32_768
                let right: Float
                if channels == 2 {
                    let rightBits = UInt16(bytes[offset + 2]) | (UInt16(bytes[offset + 3]) << 8)
                    right = Float(Int16(bitPattern: rightBits)) / 32_768
                } else {
                    right = left
                }
                samples[writeIndex * 2] = left
                samples[writeIndex * 2 + 1] = right
                writeIndex = (writeIndex + 1) % capacity
                count += 1
            }
            os_unfair_lock_unlock(lock)
        }
    }

    func render(frameCount: Int, buffers: UnsafeMutablePointer<AudioBufferList>) {
        let output = UnsafeMutableAudioBufferListPointer(buffers)
        for buffer in output {
            if let data = buffer.mData {
                memset(data, 0, Int(buffer.mDataByteSize))
            }
        }
        guard output.count >= 2,
              let left = output[0].mData?.assumingMemoryBound(to: Float.self),
              let right = output[1].mData?.assumingMemoryBound(to: Float.self) else { return }

        os_unfair_lock_lock(lock)
        let primingMilliseconds = max(Double(targetMilliseconds), ioBufferMilliseconds + 5)
        let primingFrames = max(1, Int(ceil(rate * primingMilliseconds / 1_000)))
        if priming && count >= primingFrames { priming = false }
        if !priming {
            let available = min(count, frameCount)
            for frame in 0..<available {
                left[frame] = samples[readIndex * 2] * volume
                right[frame] = samples[readIndex * 2 + 1] * volume
                readIndex = (readIndex + 1) % capacity
            }
            count -= available
            if available < frameCount {
                underruns += 1
                priming = true
            }
        }
        os_unfair_lock_unlock(lock)
    }

    func statistics() -> AudioStatistics {
        os_unfair_lock_lock(lock)
        let result = AudioStatistics(
            bufferedMilliseconds: Double(count) / rate * 1_000,
            underruns: underruns,
            droppedMilliseconds: droppedMilliseconds
        )
        os_unfair_lock_unlock(lock)
        return result
    }
}

final class AudioPlayer: ObservableObject {
    @Published private(set) var issue: String?

    private let controlQueue = DispatchQueue(label: "com.phonespeaker.audio-control")
    private var engine = AVAudioEngine()
    private let ring = StereoRingBuffer()
    private var source: AVAudioSourceNode?
    private var streamRate = 48_000.0
    private var streamChannels = 2
    private var needsRebuild = true
    private var sessionNeedsConfiguration = true
    private var retryScheduled = false
    private var observers: [NSObjectProtocol] = []

    init() {
        let defaults = UserDefaults.standard
        let volume = defaults.object(forKey: "volume") as? Double ?? 1
        let delay = defaults.object(forKey: "bufferMilliseconds") as? Double ?? 30
        setControls(volume: volume, bufferMilliseconds: delay)
        controlQueue.sync { ensureRunning() }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
        ) { [weak self] notification in
            guard let value = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: value) == .ended else { return }
            self?.scheduleEnsureRunning()
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.scheduleEnsureRunning()
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.scheduleEnsureRunning()
        })
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { [weak self] notification in
            guard let changedEngine = notification.object as? AVAudioEngine else { return }
            self?.controlQueue.async { [weak self] in
                guard let self, self.engine === changedEngine else { return }
                self.ensureRunning()
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.controlQueue.async { [weak self] in
                guard let self else { return }
                self.engine.stop()
                self.source = nil
                self.engine = AVAudioEngine()
                self.needsRebuild = true
                self.sessionNeedsConfiguration = true
                self.ring.clear()
                self.ensureRunning()
            }
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        engine.stop()
    }

    func configure(rate: Double, channels: Int) {
        controlQueue.sync {
            guard rate != streamRate || channels != streamChannels else { return }
            streamRate = rate
            streamChannels = channels
            needsRebuild = true
            engine.stop()
            ring.clear()
            ensureRunning()
        }
    }

    func connectionStarted() {
        scheduleEnsureRunning()
    }

    func appendPCM(_ data: Data, channels: Int) {
        ring.write(data, channels: channels)
    }

    func clear() {
        ring.clear()
    }

    func setControls(volume: Double, bufferMilliseconds: Double) {
        ring.setControls(
            volume: Float(min(1, max(0, volume))),
            targetMilliseconds: Int(min(200, max(10, bufferMilliseconds)))
        )
    }

    func statistics() -> AudioStatistics {
        ring.statistics()
    }

    private func scheduleEnsureRunning() {
        controlQueue.async { [weak self] in self?.ensureRunning() }
    }

    private func ensureRunning() {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        let session = AVAudioSession.sharedInstance()
        ring.setIOBufferDuration(session.ioBufferDuration)
        do {
            if sessionNeedsConfiguration {
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setPreferredIOBufferDuration(0.005)
                sessionNeedsConfiguration = false
            }
            if !engine.isRunning {
                try session.setActive(true)
                ring.setIOBufferDuration(session.ioBufferDuration)
                if needsRebuild || source == nil { try rebuildSource() }
                engine.prepare()
                try engine.start()
            }
            ring.setIOBufferDuration(session.ioBufferDuration)
            DispatchQueue.main.async { [weak self] in self?.issue = nil }
        } catch {
            let message = error.localizedDescription
            DispatchQueue.main.async { [weak self] in self?.issue = message }
            if !retryScheduled {
                retryScheduled = true
                controlQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                    guard let self else { return }
                    self.retryScheduled = false
                    self.ensureRunning()
                }
            }
        }
    }

    private func rebuildSource() throws {
        if let source { engine.detach(source) }
        source = nil
        ring.configure(rate: streamRate)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: streamRate,
            channels: 2, interleaved: false
        ) else {
            throw NSError(domain: "com.phonespeaker.audio", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Unsupported audio format."
            ])
        }
        let buffer = ring
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, buffers in
            buffer.render(frameCount: Int(frameCount), buffers: buffers)
            return noErr
        }
        source = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        needsRebuild = false
    }
}
