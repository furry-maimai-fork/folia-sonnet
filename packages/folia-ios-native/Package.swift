// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FoliaIosNative",
    platforms: [.iOS(.v15)],
    products: [
        .library(
            name: "FoliaIosNative",
            targets: ["FoliaIosNativePlugin"])
    ],
    dependencies: [
        .package(url: "https://github.com/ionic-team/capacitor-swift-pm.git", from: "8.0.0")
    ],
    targets: [
        // ONNX Runtime 1.23.0 official iOS arm64 slice, vendored so `xcodebuild` and CI
        // need no extra download step. See vendor/ONNXRUNTIME_LICENSE.
        .binaryTarget(
            name: "onnxruntime",
            path: "vendor/onnxruntime.xcframework"),
        // C++ bridge for ONNX Runtime C API plus beat_this / SCNet DSP. The public header is
        // imported by Swift as the FoliaOnnxBridge module.
        .target(
            name: "FoliaOnnxBridge",
            dependencies: ["onnxruntime"],
            path: "ios/OnnxBridge",
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("include"),
                .headerSearchPath("onnxruntime-headers")
            ],
            linkerSettings: [
                .linkedLibrary("c++")
            ]),
        .target(
            name: "FoliaIosNativePlugin",
            dependencies: [
                .product(name: "Capacitor", package: "capacitor-swift-pm"),
                .product(name: "Cordova", package: "capacitor-swift-pm"),
                "FoliaOnnxBridge"
            ],
            path: "ios/Sources/FoliaIosNativePlugin")
    ]
)
