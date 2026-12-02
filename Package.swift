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
        .binaryTarget(name: "Libavutil", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v8.1.3-r6/Libavutil.xcframework.zip", checksum: "9748fc5eb5dafc50e80de3acfd254897d9625a694030a04219ce5693d85d20df"),
        .binaryTarget(name: "Libswresample", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v8.1.3-r6/Libswresample.xcframework.zip", checksum: "2c8fe1a630aa6cf29bab8e3316c44fa5042dceed9fe0d42dd1b2403ec8b16006"),
        .binaryTarget(name: "Libswscale", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v8.1.3-r6/Libswscale.xcframework.zip", checksum: "206f55e57b41767fe1d2ae78f61d0147801855b5052002179f478bfe38a8db8f"),
        .binaryTarget(name: "Libavcodec", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v8.1.3-r6/Libavcodec.xcframework.zip", checksum: "b5470991a30efc7e81f5f9f1236ab27f55563da803bc98f27921f1ad353d2c6b"),
        .binaryTarget(name: "Libavformat", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v8.1.3-r6/Libavformat.xcframework.zip", checksum: "a60aa6d5cf35cedf69f264486f0495296dc59e680c38ee4121689a3dfcd26e3e"),
        .binaryTarget(name: "Libavfilter", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v8.1.3-r6/Libavfilter.xcframework.zip", checksum: "d16664191c7dcacbf7c6a3cf82de7373a0c14321a64e74bc0bfe2258f3c9c847"),
        .binaryTarget(name: "Libavdevice", url: "https://github.com/albaintor/ffmpeg-apple/releases/download/build-v8.1.3-r6/Libavdevice.xcframework.zip", checksum: "deb69f521480cb4f86bcf19f314174ed9cb9295ccbfc85a85a70c672e748058f")
    ]
)
