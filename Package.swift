// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "AppProxy", platforms: [.macOS(.v14)],
    products: [.executable(name: "AppProxy", targets: ["AppProxy"]),
               .executable(name: "appproxyctl", targets: ["AppProxyCLI"]),
               .executable(name: "AppProxySupervisor", targets: ["AppProxySupervisor"]),
               .executable(name: "AppProxyHelper", targets: ["AppProxyHelper"]),
               .library(name: "AppProxyKit", targets: ["AppProxyKit"])],
    dependencies: [.package(path: "Vendor/Yams")],
    targets: [
        .target(name: "CPlatform"),
        .target(name: "AppProxyKit", dependencies: ["CPlatform", .product(name: "Yams", package: "Yams"), .product(name: "CYaml", package: "Yams")]),
        .executableTarget(name: "AppProxy", dependencies: ["AppProxyKit"]),
        .executableTarget(name: "AppProxyCLI", dependencies: ["AppProxyKit"]),
        .executableTarget(name: "AppProxySupervisor", dependencies: ["AppProxyKit", "CPlatform"]),
        .executableTarget(name: "AppProxyHelper", dependencies: ["AppProxyKit", "CPlatform"]),
        .testTarget(name: "AppProxyKitTests", dependencies: ["AppProxyKit", "CPlatform"]),
        .testTarget(name: "AppProxyTests", dependencies: ["AppProxy", "AppProxyKit"])
    ]
)
