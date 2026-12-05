import Foundation
import Network
import SwiftUI

final class AudioServer: ObservableObject {
    static let listenPort: UInt16 = 8766

    @Published private(set) var isConnected = false
    @Published private(set) var streamRate: Double?
    @Published private(set) var streamChannels: Int?
    @Published private(set) var isPlaying = false

    private let audio: AudioPlayer
    private let queue = DispatchQueue(label: "com.phonespeaker.network")
    private var listener: NWListener?
    private var connection: NWConnection?
    private var accumulator = Data()
    private var readOffset = 0
    private var rate = 48_000.0
    private var channels = 2
    private var publishedRate: Double?
    private var publishedChannels: Int?
    private let activityLock = NSLock()
    private var lastPCMAt: UInt64?

    init(audio: AudioPlayer) {
        self.audio = audio
        queue.async { [weak self] in self?.startListener() }
    }

    func refreshPlaybackStatus() {
        activityLock.lock()
        let lastPCMAt = lastPCMAt
        activityLock.unlock()
        let now = DispatchTime.now().uptimeNanoseconds
        let recent = lastPCMAt.map { now >= $0 && now - $0 < 500_000_000 } ?? false
        isPlaying = isConnected && recent
    }

    private func recordPCM(at time: UInt64?) {
        activityLock.lock()
        lastPCMAt = time
        activityLock.unlock()
    }

    private func startListener() {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        parameters.allowLocalEndpointReuse = true
        do {
            guard let port = NWEndpoint.Port(rawValue: Self.listenPort) else { return }
            let newListener = try NWListener(using: parameters, on: port)
            listener = newListener
            newListener.newConnectionHandler = { [weak self] incoming in
                self?.accept(incoming)
            }
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self, let newListener, self.listener === newListener else { return }
                if case .failed = state {
                    self.listener = nil
                    newListener.cancel()
                    self.retryListener()
                }
            }
            newListener.start(queue: queue)
        } catch {
            retryListener()
        }
    }

    private func retryListener() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.startListener() }
    }

    private func accept(_ incoming: NWConnection) {
        if let old = connection { end(old) }
        connection = incoming
        accumulator = Data()
        readOffset = 0
        rate = 48_000
        channels = 2
        publishedRate = nil
        publishedChannels = nil
        recordPCM(at: nil)
        audio.clear()
        audio.configure(rate: rate, channels: channels)
        audio.connectionStarted()
        incoming.stateUpdateHandler = { [weak self, weak incoming] state in
            guard let self, let incoming, self.connection === incoming else { return }
            switch state {
            case .ready:
                DispatchQueue.main.async { [weak self] in
                    self?.isConnected = true
                    self?.isPlaying = false
                }
            case .failed, .cancelled:
                self.end(incoming)
            default:
                break
            }
        }
        incoming.start(queue: queue)
        receive(incoming)
    }

    private func end(_ ended: NWConnection) {
        guard connection === ended else { return }
        connection = nil
        ended.cancel()
        accumulator = Data()
        readOffset = 0
        recordPCM(at: nil)
        audio.clear()
        DispatchQueue.main.async { [weak self] in
            self?.isConnected = false
            self?.streamRate = nil
            self?.streamChannels = nil
            self?.isPlaying = false
        }
    }

    private func receive(_ current: NWConnection) {
        current.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
            [weak self, weak current] data, _, isComplete, error in
            guard let self, let current, self.connection === current else { return }
            if let data, !data.isEmpty {
                self.accumulator.append(data)
                guard self.parseMessages(from: current) else { return }
            }
            if isComplete || error != nil {
                self.end(current)
            } else {
                self.receive(current)
            }
        }
    }

    private func parseMessages(from current: NWConnection) -> Bool {
        while accumulator.count - readOffset >= 4 {
            let start = accumulator.startIndex + readOffset
            let length = Int(accumulator[start]) << 24
                | Int(accumulator[start + 1]) << 16
                | Int(accumulator[start + 2]) << 8
                | Int(accumulator[start + 3])
            guard length > 0, length <= 1_048_576 else {
                end(current)
                return false
            }
            guard accumulator.count - readOffset - 4 >= length else { break }
            let type = accumulator[start + 4]
            let payload = accumulator.subdata(in: (start + 5)..<(start + 4 + length))
            readOffset += 4 + length
            switch type {
            case 1:
                handleFormat(payload)
            case 2:
                audio.appendPCM(payload, channels: channels)
                recordPCM(at: DispatchTime.now().uptimeNanoseconds)
                if publishedRate == nil { publishFormat() }
            default:
                break
            }
        }
        if readOffset > 65_536 {
            accumulator = accumulator.subdata(in: (accumulator.startIndex + readOffset)..<accumulator.endIndex)
            readOffset = 0
        }
        return true
    }

    private func handleFormat(_ payload: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: payload),
              let json = object as? [String: Any],
              let newRate = number(json["rate"]),
              newRate.isFinite, (8_000...192_000).contains(newRate) else { return }
        let newChannels: Double
        if let value = json["ch"] {
            guard let parsed = number(value) else { return }
            newChannels = parsed
        } else {
            newChannels = 2
        }
        guard newChannels == 1 || newChannels == 2 else { return }
        rate = newRate
        channels = Int(newChannels)
        audio.configure(rate: rate, channels: channels)
        publishFormat()
    }

    private func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber,
              CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return value.doubleValue
    }

    private func publishFormat() {
        guard publishedRate != rate || publishedChannels != channels else { return }
        let currentRate = rate
        let currentChannels = channels
        publishedRate = currentRate
        publishedChannels = currentChannels
        DispatchQueue.main.async { [weak self] in
            self?.streamRate = currentRate
            self?.streamChannels = currentChannels
        }
    }
}
