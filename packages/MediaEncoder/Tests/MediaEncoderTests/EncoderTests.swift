import Foundation
import MediaEncoder
import PlatformServices
import XCTest

final class EncoderTests: XCTestCase {
    private let lock = NSLock()
    private var outputs: [PlatformH264Output] = []
    private var received: [PlatformH264Output] { lock.withLock { outputs } }

    private func configuration(width: Int = 64, height: Int = 48, interval: Int = 5, bitRate: Int = 200_000, timescale: Int32 = 90_000) -> PlatformH264EncoderConfiguration {
        PlatformH264EncoderConfiguration(width: width, height: height, frameRate: 30, keyFrameInterval: interval, bitRate: bitRate, timescale: timescale)
    }

    private func sample(_ index: Int, width: Int = 64, height: Int = 48, look: PlatformVideoFrame.Look = .init()) throws -> FFmpegVideoSample {
        FFmpegVideoSample(frame: try XCTUnwrap(PlatformVideoFrame(width: width, height: height, look: look, planes: Film.planes(index, width: width, height: height))),
                          time: try XCTUnwrap(PlatformVideoTime(ticks: Int64(index * 1001), timescale: 30_000)))
    }

    private func encode(_ sample: PlatformVideoBuffer, with encoder: FFmpegH264Encoder) -> Bool {
        encoder.encode(sample) { output in self.lock.withLock { self.outputs.append(output) } }
    }

    func testEveryPictureGivesOneFrameInOrder() throws {
        let encoder = try XCTUnwrap(FFmpegH264Encoder(configuration: configuration()))
        for index in 0 ..< 23 { XCTAssertTrue(encode(try sample(index), with: encoder)) }
        encoder.finish()
        let frames = received.compactMap { output -> PlatformH264Frame? in if case let .frame(frame) = output { return frame } else { return nil } }
        XCTAssertEqual(frames.map(\.presentationTime), (0 ..< 23).map { Int64($0 * 3003) })
        XCTAssertEqual(frames.map(\.isKeyFrame), (0 ..< 23).map { $0 % 5 == 0 })
        let header = try XCTUnwrap(frames.first?.decoderConfiguration)
        XCTAssertEqual([header[0], header[1], header[4], header[5]], [1, 100, 0xFF, 0xE1])
        XCTAssertEqual(Array(header.suffix(4)), [0xFD, 0xF8, 0xF8, 0])
        for frame in frames {
            XCTAssertEqual(frame.decoderConfiguration, header)
            var bytes = [UInt8](frame.data)[...], kinds: [UInt8] = []
            while bytes.count > 4 {
                let count = bytes.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                kinds.append(bytes[bytes.startIndex + 4] & 0x1F)
                bytes = bytes.dropFirst(4 + count)
            }
            XCTAssertTrue(bytes.isEmpty)
            XCTAssertEqual(kinds.filter { $0 != 6 }, [frame.isKeyFrame ? 5 : 1])
        }
        XCTAssertFalse(encode(try sample(30), with: encoder))
    }

    func testOnlyPicturesThatFitAreTaken() throws {
        let encoder = try XCTUnwrap(FFmpegH264Encoder(configuration: configuration()))
        XCTAssertNil(encoder.prepareBuffer(from: NSObject()))
        XCTAssertNil(encoder.prepareBuffer(from: try sample(0, width: 48)))
        XCTAssertNil(encoder.prepareBuffer(from: try sample(0, look: .init(turn: .quarter))))
        XCTAssertTrue(encode(try sample(3, look: .init(matrix: .bt601)), with: encoder))
        XCTAssertFalse(encode(try sample(3, look: .init(matrix: .bt601)), with: encoder))
        XCTAssertFalse(encode(try sample(2, look: .init(matrix: .bt601)), with: encoder))
        XCTAssertFalse(encode(try sample(4), with: encoder))
        XCTAssertTrue(encode(try sample(4, look: .init(matrix: .bt601)), with: encoder))
        encoder.finish()
        encoder.finish()
        XCTAssertEqual(received.count, 2)
        for output in received { if case .frame = output {} else { XCTFail("\(output)") } }
    }

    func testBadSizesAndRatesAreRefused() {
        let bad = [configuration(width: 65), configuration(height: 0), configuration(width: 14), configuration(width: 3842), configuration(width: 2162, height: 2162), configuration(interval: 0),
                   configuration(bitRate: 0), configuration(bitRate: -1), configuration(timescale: 0), configuration(interval: Int.max)]
        for configuration in bad { XCTAssertNil(FFmpegH264Encoder(configuration: configuration), "\(configuration)") }
        for (width, height) in [(16, 16), (3840, 2160), (2160, 3840), (1920, 1080)] { XCTAssertNotNil(FFmpegH264Encoder(configuration: configuration(width: width, height: height))) }
    }

    func testNothingComesAfterItIsInvalidated() throws {
        let encoder = try XCTUnwrap(FFmpegH264Encoder(configuration: configuration(width: 1280, height: 720))), pictures = try (0 ..< 4).map { try sample($0, width: 1280, height: 720) }
        for picture in pictures { XCTAssertTrue(encode(picture, with: encoder)) }
        encoder.invalidate()
        XCTAssertFalse(encode(try sample(9, width: 1280, height: 720), with: encoder))
        encoder.finish()
        XCTAssertEqual(received.count, 4)
        XCTAssertEqual(received.last, .dropped)
    }

    func testASoundKeepsItsLength() throws {
        for (input, output, inputChannels, channels) in [(48_000, 48_000, 2, 2), (44_100, 48_000, 1, 2), (96_000, 44_100, 2, 1), (8_000, 32_000, 1, 1)] {
            let encoder = try XCTUnwrap(FFmpegAACEncoder(configuration: PlatformAACEncoderConfiguration(outputSampleRate: output, outputChannels: channels, bitRate: 96_000)))
            let samples = Film.tone(500, rate: input, count: input, channels: inputChannels), piece = 700 * inputChannels
            var packets = 0
            for start in stride(from: 0, to: samples.count, by: piece) {
                let part = PlatformAudioSample(samples: Array(samples[start ..< min(start + piece, samples.count)]), channels: inputChannels, sampleRate: input, time: try XCTUnwrap(PlatformVideoTime(ticks: 0, timescale: 1)))
                packets += try XCTUnwrap(encoder.encode(try XCTUnwrap(encoder.prepareBuffer(from: part)))).count
            }
            packets += try XCTUnwrap(encoder.finish()).count
            XCTAssertEqual(encoder.primingFrames, 1024)
            XCTAssertEqual(Double(packets), (Double(output + 1024) / 1024).rounded(.up), accuracy: 1, "\(input) to \(output)")
            XCTAssertEqual(encoder.finish(), [])
        }
    }

    func testASoundThatChangesItsFormatFails() throws {
        for (rate, channels, bitRate) in [(0, 2, 96_000), (22_050, 1, 96_000), (48_000, 3, 96_000), (48_000, 0, 96_000), (48_000, 2, 0)] {
            XCTAssertNil(FFmpegAACEncoder(configuration: PlatformAACEncoderConfiguration(outputSampleRate: rate, outputChannels: channels, bitRate: bitRate)))
        }
        let encoder = try XCTUnwrap(FFmpegAACEncoder(configuration: PlatformAACEncoderConfiguration(outputSampleRate: 48_000, outputChannels: 2, bitRate: 96_000)))
        func buffer(_ rate: Int) throws -> PlatformAudioBuffer {
            try XCTUnwrap(encoder.prepareBuffer(from: PlatformAudioSample(samples: [0, 0.5], channels: 1, sampleRate: rate, time: try XCTUnwrap(PlatformVideoTime(ticks: 0, timescale: 1)))))
        }
        XCTAssertEqual(encoder.encode(try buffer(48_000)), [])
        XCTAssertNil(encoder.encode(try buffer(44_100)))
        XCTAssertNil(encoder.finish())
    }
}
