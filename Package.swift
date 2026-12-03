// swift-tools-version: 5.10
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "NetCore",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "NetCore",
            targets: ["NetCore"]),
        // The SignalR transport for `RealTimeClient`. A separate product, so apps that do not use
        // SignalR never link it.
        .library(
            name: "NetCoreSignalR",
            targets: ["NetCoreSignalR"]),
    ],
    dependencies: [
        // `from:` rather than a tighter rule, so apps that also use this library can pick any 1.x.
        // SwiftPM fetches it for every app on NetCore; only apps using `NetCoreSignalR` link it.
        .package(url: "https://github.com/dotnet/signalr-client-swift", from: "1.0.0"),
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "NetCore"),
        .target(
            name: "NetCoreSignalR",
            dependencies: [
                "NetCore",
                .product(name: "SignalRClient", package: "signalr-client-swift"),
            ]),
        .testTarget(
            name: "NetCoreTests",
            dependencies: [
                "NetCore",
                "NetCoreSignalR",
                .product(name: "SignalRClient", package: "signalr-client-swift"),
            ]),
    ]
)
