// swift-tools-version: 5.9

// Swift Playgrounds app package. Open the Readmill.swiftpm folder in Swift Playgrounds on iPad,
// or in Xcode on a Mac.

import PackageDescription
import AppleProductTypes

let package = Package(
    name: "Readmill",
    platforms: [
        .iOS("17.0")
    ],
    products: [
        .iOSApplication(
            name: "Readmill",
            targets: ["AppModule"],
            bundleIdentifier: "com.bsostek.readmill",
            teamIdentifier: "",
            displayVersion: "0.1",
            bundleVersion: "1",
            appIcon: .placeholder(icon: .bunny),
            supportedDeviceFamilies: [
                .pad,
                .phone
            ],
            supportedInterfaceOrientations: [
                .portrait,
                .landscapeRight,
                .landscapeLeft,
                .portraitUpsideDown(.when(deviceFamilies: [.pad]))
            ],
            capabilities: [
                .camera(purposeString: "The front camera tracks your head so the page can cancel out treadmill bounce. Video never leaves the device.")
            ]
        )
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            path: "."
        )
    ]
)
