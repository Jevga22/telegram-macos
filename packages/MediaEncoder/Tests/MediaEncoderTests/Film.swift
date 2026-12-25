import Foundation
import MediaEncodeChecks
import PlatformServices
import XCTest

enum Film {
    static func planes(_ index: Int, width: Int, height: Int) -> [UInt8] {
        let phase = Double(index) * 2.5
        func shade(_ x: Int, _ y: Int, _ across: Double, _ down: Double, _ depth: Double) -> UInt8 {
            UInt8(128 + depth * sin((Double(x) + phase) * across) * cos((Double(y) - phase) * down))
        }
        var result: [UInt8] = []
        result.reserveCapacity(PlatformVideoFrame.bytes(width: width, height: height))
        for y in 0 ..< height { for x in 0 ..< width { result.append(shade(x, y, 0.04, 0.05, 90)) } }
        for depth in [60.0, -45.0] { for y in 0 ..< height / 2 { for x in 0 ..< width / 2 { result.append(shade(x * 2, y * 2, 0.02, 0.03, depth)) } } }
        return result
    }

    static func ratio(_ first: ArraySlice<UInt8>, _ second: ArraySlice<UInt8>) -> Double {
        let error = zip(first, second).reduce(0) { $0 + (Int($1.0) - Int($1.1)) * (Int($1.0) - Int($1.1)) }
        return 10 * log10(255 * 255 * Double(first.count) / Double(max(error, 1)))
    }

    static func tone(_ frequency: Double, amplitude: Double = 0.4, rate: Int, count: Int, channels: Int = 1) -> [Float] {
        (0 ..< count).flatMap { index in
            (0 ..< channels).map { channel in Float(amplitude * sin(2 * Double.pi * frequency * Double(channel + 1) * Double(index) / Double(rate))) }
        }
    }

    static func power(_ samples: [Float], at frequency: Double, rate: Int) -> Double {
        let angle = 2 * Double.pi * frequency / Double(rate)
        let sums = samples.enumerated().reduce(into: (0.0, 0.0)) { sum, sample in
            sum.0 += Double(sample.element) * cos(angle * Double(sample.offset))
            sum.1 += Double(sample.element) * sin(angle * Double(sample.offset))
        }
        return 2 * (sums.0 * sums.0 + sums.1 * sums.1).squareRoot() / Double(samples.count)
    }
}

final class Track {
    private(set) var info = MCTrackInfo()
    private let track: OpaquePointer

    init(_ url: URL, isVideo: Bool) throws { track = try XCTUnwrap(MCTrackOpen(url.path, isVideo, &info)) }

    deinit { MCTrackClose(track) }

    func pictures() -> [(planes: [UInt8], time: Double, isKeyFrame: Bool)] {
        var result: [([UInt8], Double, Bool)] = [], time = 0.0, isKeyFrame = false
        var planes = [UInt8](repeating: 0, count: PlatformVideoFrame.bytes(width: Int(info.width), height: Int(info.height)))
        while MCTrackNextPicture(track, &planes, Int64(planes.count), &time, &isKeyFrame) { result.append((planes, time, isKeyFrame)) }
        return result
    }

    func sound() -> (channels: [[Float]], start: Double) {
        let count = Int(info.channels)
        var channels = [[Float]](repeating: [], count: count), start: Double?, time = 0.0, samples = [Float](repeating: 0, count: 8192 * count)
        while true {
            let frames = Int(MCTrackNextSound(track, &samples, 8192, &time))
            guard frames > 0 else { return (channels, start ?? 0) }
            if start == nil { start = time }
            for index in 0 ..< frames * count { channels[index % count].append(samples[index]) }
        }
    }
}
