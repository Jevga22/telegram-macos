import Foundation
import MediaEncodeSession
import PlatformServices

public final class FFmpegVideoSample: PlatformVideoBuffer {
    public let frame: PlatformVideoFrame
    public let time: PlatformVideoTime
    public var presentationTime: Double { time.seconds }

    public init(frame: PlatformVideoFrame, time: PlatformVideoTime) { (self.frame, self.time) = (frame, time) }
}

private extension PlatformVideoTime {
    func count(at scale: Int32) -> Int64? {
        let from = Int64(timescale), to = Int64(scale), whole = (ticks / from).multipliedReportingOverflow(by: to)
        let sum = whole.partialValue.addingReportingOverflow((ticks % from * to + from / 2) / from)
        return whole.overflow || sum.overflow ? nil : sum.partialValue
    }
}

public final class FFmpegH264Encoder: PlatformH264Encoder {
    private enum State { case open, finished, failed, invalidated }

    private static let shortEdges = 16 ... 2160
    private static let longestEdge = 3840
    private static let frameRates = 1.0 ... 240.0
    private static let usualFrameRate = 30.0
    private static let maximumPending = 4

    private let configuration: PlatformH264EncoderConfiguration
    private let queue = DispatchQueue(label: "MediaEncoder.h264", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let lock = NSCondition()
    private var state = State.open
    private var pending = 0
    private var lastTime: Int64?
    private var look = PlatformVideoFrame.Look()
    private var session: EncodeSession?
    private var decoderConfiguration: Data?

    public init?(configuration: PlatformH264EncoderConfiguration) {
        let edges = [configuration.width, configuration.height]
        guard edges.allSatisfy({ $0.isMultiple(of: 2) && $0 <= Self.longestEdge }), Self.shortEdges.contains(min(configuration.width, configuration.height)),
              configuration.timescale > 0, configuration.bitRate > 0, Int32(exactly: configuration.keyFrameInterval).map({ $0 > 0 }) == true else { return nil }
        self.configuration = configuration
        queue.setSpecific(key: queueKey, value: true)
        guard open(look) else { return nil }
    }

    public func prepareBuffer(from sampleBuffer: AnyObject) -> PlatformVideoBuffer? {
        guard let sample = sampleBuffer as? FFmpegVideoSample, sample.frame.look.turn == .none, sample.time.count(at: configuration.timescale) != nil,
              sample.frame.width == configuration.width, sample.frame.height == configuration.height else { return nil }
        return sample
    }

    public func encode(_ buffer: PlatformVideoBuffer, completion: @escaping (PlatformH264Output) -> Void) -> Bool {
        guard let sample = prepareBuffer(from: buffer) as? FFmpegVideoSample, let time = sample.time.count(at: configuration.timescale) else { return false }
        return lock.withLock {
            while pending >= Self.maximumPending, state == .open {
                guard DispatchQueue.getSpecific(key: queueKey) == nil else { return false }
                lock.wait()
            }
            guard state == .open, lastTime.map({ time > $0 && look == sample.frame.look }) ?? true else { return false }
            if lastTime == nil, look != sample.frame.look {
                look = sample.frame.look
                queue.async { [look] in if !self.open(look) { self.fail() } }
            }
            lastTime = time
            pending += 1
            queue.async {
                let output = self.write(sample.frame, at: time)
                self.lock.withLock {
                    self.pending -= 1
                    self.lock.broadcast()
                }
                completion(output)
            }
            return true
        }
    }

    public func finish() { end(.finished, waits: true) }

    public func invalidate() { end(.invalidated, waits: false) }

    private func end(_ last: State, waits: Bool) {
        lock.withLock {
            if state == .open || last == .invalidated { state = last }
            lock.broadcast()
        }
        guard waits, DispatchQueue.getSpecific(key: queueKey) == nil else { return queue.async { self.session = nil } }
        queue.sync { self.session = nil }
    }

    private func fail() {
        lock.withLock {
            if state != .invalidated { state = .failed }
            lock.broadcast()
        }
    }

    private func open(_ look: PlatformVideoFrame.Look) -> Bool {
        let rate = configuration.frameRate.isFinite && configuration.frameRate > 0 ? configuration.frameRate : Self.usualFrameRate, base = 1000.0
        session = EncodeSession(MEVideoFormat(
            width: Int32(configuration.width), height: Int32(configuration.height),
            frameRate: Int32((min(max(rate, Self.frameRates.lowerBound), Self.frameRates.upperBound) * base).rounded()), frameRateBase: Int32(base),
            keyFrameInterval: Int32(configuration.keyFrameInterval), timescale: configuration.timescale, bitRate: Int64(configuration.bitRate),
            isBT601: look.matrix == .bt601, isFullRange: look.isFullRange
        ))
        decoderConfiguration = session.flatMap { H264Units($0.header).decoderConfiguration }
        return decoderConfiguration != nil
    }

    private func write(_ frame: PlatformVideoFrame, at time: Int64) -> PlatformH264Output {
        switch lock.withLock({ state }) {
        case .open, .finished: break
        case .failed: return .failed
        case .invalidated: return .dropped
        }
        guard let session, session.write(frame.planes, time: time), let packets = session.packets(), packets.count <= 1, packets.allSatisfy({ $0.time == time }) else {
            fail()
            return .failed
        }
        guard let packet = packets.first else { return .dropped }
        let sample = H264Units(packet.data).sample
        guard !sample.isEmpty, lock.withLock({ state }) != .invalidated else { return .dropped }
        return .frame(PlatformH264Frame(data: sample, decoderConfiguration: decoderConfiguration, presentationTime: time, duration: nil, isKeyFrame: packet.isKeyFrame))
    }
}
