import Foundation
import MediaEncodeSession
import PlatformServices

public final class FFmpegAACEncoder: PlatformAACEncoder {
    private enum State {
        case idle, finished, failed
        case running(EncodeSession, rate: Int, channels: Int)
    }

    private static let sampleRates = [32_000, 44_100, 48_000]
    private static let loudest: Float = 4

    public let primingFrames: Int64 = 1024
    private let configuration: PlatformAACEncoderConfiguration
    private var state = State.idle

    public init?(configuration: PlatformAACEncoderConfiguration) {
        guard Self.sampleRates.contains(configuration.outputSampleRate), (1 ... 2).contains(configuration.outputChannels), configuration.bitRate > 0 else { return nil }
        self.configuration = configuration
    }

    public func prepareBuffer(from sampleBuffer: AnyObject) -> PlatformAudioBuffer? { PlatformAudioSampleBuffer(sampleBuffer) }

    public func encode(_ buffer: PlatformAudioBuffer) -> [Data]? {
        guard let buffer = buffer as? PlatformAudioSampleBuffer else { return nil }
        if case .idle = state { state = open(buffer).map { .running($0, rate: buffer.rate, channels: buffer.channels) } ?? .failed }
        guard case let .running(session, rate, channels) = state else { return nil }
        guard rate == buffer.rate, channels == buffer.channels,
              session.write(buffer.samples.map { min(max($0, -Self.loudest), Self.loudest) }, channels: channels), let packets = session.packets() else {
            state = .failed
            return nil
        }
        return packets.map(\.data)
    }

    public func finish() -> [Data]? {
        switch state {
        case .failed: return nil
        case .idle, .finished:
            state = .finished
            return []
        case let .running(session, _, _):
            let packets = session.finish() ? session.packets() : nil
            state = packets == nil ? .failed : .finished
            return packets?.map(\.data)
        }
    }

    private func open(_ buffer: PlatformAudioSampleBuffer) -> EncodeSession? {
        EncodeSession(MEAudioFormat(
            inputSampleRate: Int32(buffer.rate), inputChannels: Int32(buffer.channels),
            sampleRate: Int32(configuration.outputSampleRate), channels: Int32(configuration.outputChannels), bitRate: Int64(configuration.bitRate)
        ))
    }
}

extension PlatformMovieEncoders {
    public static let ffmpeg = PlatformMovieEncoders(
        picture: { FFmpegH264Encoder(configuration: $0) },
        sound: { FFmpegAACEncoder(configuration: $0) },
        sample: { FFmpegVideoSample(frame: $0, time: $1) }
    )
}
