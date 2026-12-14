// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Vedulo",
    // macOS is here so `swift test` runs on a Mac without a simulator; the SDK is for iOS 14 and later.
    platforms: [.iOS(.v14), .macOS(.v11), .tvOS(.v14)],
    products: [
        .library(name: "Vedulo", targets: ["Vedulo"]),
    ],
    targets: [
        .target(
            name: "Vedulo",
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(
            name: "VeduloTests",
            dependencies: ["Vedulo"],
            resources: [.copy("Resources/mobile.json")]
        ),
    ]
)
