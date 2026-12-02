// swift-tools-version: 6.0
// GENERATED from matching FFmpeg release artifacts; do not hand-edit checksums.
import PackageDescription

let package = Package(
    name: "FFmpegApple",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "FFmpegApple", targets: [
            "Libavutil", "Libswresample", "Libswscale", "Libavcodec", "Libavformat", "Libavfilter", "Libavdevice"
        ])
    ],
    targets: [
        .binaryTarget(name: "Libavutil", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v9.1.0-r1/Libavutil.xcframework.zip", checksum: "e6fde41b0479ff0eb57f4c46cb19e43bff054f1d654a5d15f2ce967fec805f82"),
        .binaryTarget(name: "Libswresample", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v9.1.0-r1/Libswresample.xcframework.zip", checksum: "10966a8f01c15a26210f45bf15b120633f6d11bfa07ecd25cb054aa422ee3283"),
        .binaryTarget(name: "Libswscale", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v9.1.0-r1/Libswscale.xcframework.zip", checksum: "b4513abe864a3f45c5658ea043831d8e5fc17b8866609898c80b4d2099dea553"),
        .binaryTarget(name: "Libavcodec", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v9.1.0-r1/Libavcodec.xcframework.zip", checksum: "02c1f7662e43ae7203d8a0a7cc22b09b2446addd1f0638e0a01b68a86762183c"),
        .binaryTarget(name: "Libavformat", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v9.1.0-r1/Libavformat.xcframework.zip", checksum: "98bef647794a19024ac9a4c119b2a5ec2571c904da16b8d4707301986223959c"),
        .binaryTarget(name: "Libavfilter", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v9.1.0-r1/Libavfilter.xcframework.zip", checksum: "11c6782fd403c948cbcf78c1d0952b4bd2d3535ee87cb65b29a9cb1792ccefb6"),
        .binaryTarget(name: "Libavdevice", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v9.1.0-r1/Libavdevice.xcframework.zip", checksum: "4fef300cafd2d57fde012e2eebec6d61bdd44b7c92eba76386e724c130460e0a")
    ]
)
