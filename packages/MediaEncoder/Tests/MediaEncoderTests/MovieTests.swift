import Foundation
import MediaEncoder
import PlatformServices
import XCTest

final class MovieTests: XCTestCase {
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("encoder-\(UUID().uuidString).mp4")

    override func tearDown() { try? FileManager.default.removeItem(at: url) }

    private func write(_ append: () -> PlatformMovieAnswer) -> Bool {
        while true {
            switch append() {
            case .written: return true
            case .skipped: Thread.sleep(forTimeInterval: 0.001)
            default: return false
            }
        }
    }

    private func bytes(_ samples: [Float]) -> [UInt8] {
        samples.flatMap { sample -> [UInt8] in
            let value = UInt16(bitPattern: Int16(sample * 32767))
            return [UInt8(truncatingIfNeeded: value), UInt8(value >> 8)]
        }
    }

    private func film(_ width: Int, _ height: Int, look: PlatformVideoFrame.Look, ticks: [Int64], sound: (rate: Int, channels: Int)? = nil, kilobits: Int? = nil) throws -> [[UInt8]] {
        let format = PlatformMovieFormat(width: width, height: height, look: look, soundRate: sound?.rate, videoKilobits: kilobits, soundChannels: sound?.channels ?? 1)
        let writer = try XCTUnwrap(PortableMovieWriter(url, format, .ffmpeg)), pictures = ticks.indices.map { Film.planes($0, width: width, height: height) }
        let end = Double(try XCTUnwrap(ticks.last)) / 30_000 + 1.0 / 30
        let samples = sound.map { bytes(Film.tone(440, rate: $0.rate, count: Int(end * Double($0.rate)), channels: $0.channels)) } ?? []
        var sent = 0
        for (index, tick) in ticks.enumerated() {
            let frame = try XCTUnwrap(PlatformVideoFrame(width: width, height: height, look: look, planes: pictures[index]))
            XCTAssertTrue(write { writer.append(frame, at: PlatformVideoTime(ticks: tick, timescale: 30_000)!) })
            guard let sound else { continue }
            let next = index == ticks.count - 1 ? samples.count : Int(Double(tick) / 30_000 * Double(sound.rate)) * sound.channels * 2
            XCTAssertTrue(write { writer.append(sound: Array(samples[sent ..< max(sent, next)])) })
            sent = max(sent, next)
        }
        let done = expectation(description: "written")
        writer.finish(at: try XCTUnwrap(PlatformVideoTime(ticks: Int64(end * 30_000), timescale: 30_000))) {
            XCTAssertTrue($0)
            done.fulfill()
        }
        wait(for: [done], timeout: 60)
        return pictures
    }

    func testAFilmComesBackWithItsPicturesTimesAndColors() throws {
        let looks: [(width: Int, height: Int, look: PlatformVideoFrame.Look, color: [Int32])] = [
            (322, 242, .init(matrix: .bt709), [1, 1, 1]), (322, 242, .init(matrix: .bt601), [6, 6, 6]), (800, 450, .init(matrix: .bt709, isFullRange: true), [1, 1, 1])
        ]
        for (width, height, look, color) in looks {
            let ticks = (0 ..< 75).map { (index: Int) -> Int64 in Int64(index * 1001 + index % 3 * 200) }
            let expected = try film(width, height, look: look, ticks: ticks), track = try Track(url, isVideo: true), pictures = track.pictures()
            XCTAssertEqual([track.info.width, track.info.height, track.info.profile], [Int32(width), Int32(height), 100])
            XCTAssertEqual([track.info.matrix, track.info.primaries, track.info.transfer], color)
            XCTAssertEqual(track.info.isFullRange, look.isFullRange)
            XCTAssertEqual(pictures.count, ticks.count)
            for (index, picture) in pictures.enumerated() {
                XCTAssertEqual(picture.time, Double(ticks[index]) / 30_000, accuracy: 0.0001)
                XCTAssertEqual(picture.isKeyFrame, index % 60 == 0, "\(index)")
                let light = width * height
                XCTAssertGreaterThan(Film.ratio(expected[index][..<light], picture.planes[..<light]), 36, "\(index)")
                XCTAssertGreaterThan(Film.ratio(expected[index][light...], picture.planes[light...]), 36, "\(index)")
            }
        }
    }

    func testAnUprightFilmWithSoundKeepsBothTogether() throws {
        for (rate, channels) in [(48_000, 2), (44_100, 1), (16_000, 1)] {
            let expected = try film(180, 320, look: .init(), ticks: (0 ..< 45).map { Int64($0 * 1000) }, sound: (rate, channels)), output = rate == 16_000 ? 48_000 : rate
            XCTAssertEqual(try Track(url, isVideo: true).pictures().count, expected.count)
            let track = try Track(url, isVideo: false), sound = track.sound()
            XCTAssertEqual([track.info.sampleRate, track.info.channels], [Int32(output), Int32(channels)])
            XCTAssertEqual(track.info.duration, 1.5, accuracy: 0.03)
            for (channel, samples) in sound.channels.enumerated() {
                XCTAssertEqual(Double(samples.count) / Double(output), 1.5, accuracy: 0.03)
                let middle = Array(samples[output / 4 ..< output / 4 + output]), frequency = 440 * Double(channel + 1)
                XCTAssertEqual(Film.power(middle, at: frequency, rate: output), 0.4, accuracy: 0.01)
                XCTAssertLessThan(Film.power(middle, at: 1320, rate: output), 0.005)
            }
        }
    }

    func testTheFileHasAboutTheAskedSize() throws {
        for kilobits in [400, 1500] {
            _ = try film(640, 360, look: .init(), ticks: (0 ..< 150).map { Int64($0 * 1000) }, kilobits: kilobits)
            let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int), header = 80_000
            XCTAssertLessThan(Double((size - header) * 8) / 5000, Double(kilobits) * 1.05)
            try FileManager.default.removeItem(at: url)
        }
    }
}
