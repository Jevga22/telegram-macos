import Foundation
import MediaEncodeSession

struct EncodedPacket {
    let data: Data
    let time: Int64
    let isKeyFrame: Bool
}

final class EncodeSession {
    private let session: OpaquePointer

    init?(_ format: MEVideoFormat) {
        guard let session = withUnsafePointer(to: format, { MESessionOpenVideo($0) }) else { return nil }
        self.session = session
    }

    init?(_ format: MEAudioFormat) {
        guard let session = withUnsafePointer(to: format, { MESessionOpenAudio($0) }) else { return nil }
        self.session = session
    }

    deinit { MESessionClose(session) }

    var header: Data {
        var count: Int32 = 0
        guard let bytes = MESessionHeader(session, &count), count > 0 else { return Data() }
        return Data(bytes: bytes, count: Int(count))
    }

    func write(_ planes: [UInt8], time: Int64) -> Bool {
        planes.withUnsafeBufferPointer { MESessionWritePicture(session, $0.baseAddress, Int64($0.count), time) }
    }

    func write(_ samples: [Float], channels: Int) -> Bool {
        guard let frames = Int32(exactly: samples.count / channels) else { return false }
        return samples.withUnsafeBufferPointer { MESessionWriteSound(session, $0.baseAddress, frames) }
    }

    func finish() -> Bool { MESessionFinish(session) }

    func packets() -> [EncodedPacket]? {
        var result: [EncodedPacket] = [], packet = MEPacket()
        while true {
            switch MESessionRead(session, &packet) {
            case MEReadPacket:
                guard let bytes = packet.bytes, packet.count > 0 else { return nil }
                result.append(EncodedPacket(data: Data(bytes: bytes, count: Int(packet.count)), time: packet.time, isKeyFrame: packet.isKeyFrame))
            case MEReadNothing: return result
            default: return nil
            }
        }
    }
}
