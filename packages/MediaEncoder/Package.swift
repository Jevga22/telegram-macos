// swift-tools-version:5.9

import Foundation
import PackageDescription

let ffmpeg = ProcessInfo.processInfo.environment["MEDIA_DECODE_FFMPEG"].flatMap { $0 == "1" ? nil : $0 }
let services = Target.Dependency.product(name: "PlatformServices", package: "PlatformServices")
let headers: [CSetting] = ffmpeg.map { [.unsafeFlags(["-I" + $0 + "/include"])] } ?? []

func libraries(_ names: [String]) -> [LinkerSetting] {
    let own: [LinkerSetting] = ffmpeg.map { [.unsafeFlags(["-L" + $0 + "/lib"])] } ?? []
    let all = names + (ffmpeg == nil ? [] : ["vpx", "opus", "dav1d", "openh264"])
    return own + all.map { .linkedLibrary($0) } + ["bcrypt", "ws2_32"].map { .linkedLibrary($0, .when(platforms: [.windows])) }
}

let package = Package(
    name: "MediaEncoder",
    products: [.library(name: "MediaEncoder", targets: ["MediaEncoder"])],
    dependencies: [.package(name: "PlatformServices", path: "../PlatformServices")],
    targets: [
        .target(name: "MediaEncodeSession", cSettings: headers, linkerSettings: libraries(["avcodec", "swresample", "avutil"])),
        .target(name: "MediaEncoder", dependencies: ["MediaEncodeSession", services]),
        .target(name: "MediaEncodeChecks", path: "Tests/MediaEncodeChecks", cSettings: headers, linkerSettings: libraries(["avformat", "avcodec", "avutil"])),
        .testTarget(name: "MediaEncoderTests", dependencies: ["MediaEncodeChecks", "MediaEncoder", services]),
    ]
)
