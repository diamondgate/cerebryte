// swift-tools-version:6.2
import PackageDescription

// Our targets treat warnings as errors; dependencies are unaffected.
let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

// Targets that must build and test on Linux: no Apple-only frameworks here.
var products: [Product] = []
var targets: [Target] = [
  .target(name: "CerebryteCore", swiftSettings: strict),
  .target(
    name: "CerebryteProtocol",
    dependencies: ["CerebryteCore", .product(name: "Crypto", package: "swift-crypto")],
    swiftSettings: strict
  ),
  // Generated code only: not held to warnings-as-errors, since generator output
  // can warn on some compiler versions. Hand-written code lives elsewhere.
  .target(
    name: "CerebryteAPI",
    dependencies: [.product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")],
    plugins: [.plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")]
  ),
  .testTarget(name: "CerebryteCoreTests", dependencies: ["CerebryteCore"], swiftSettings: strict),
  .testTarget(
    name: "CerebryteProtocolTests",
    dependencies: ["CerebryteProtocol", .product(name: "Crypto", package: "swift-crypto")],
    resources: [.copy("Resources")],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteAPITests",
    dependencies: ["CerebryteAPI", .product(name: "Yams", package: "Yams")],
    swiftSettings: strict
  ),
]

// Coordinator, worker and CLI are macOS-only by design (Secure Enclave, Touch ID, Containerization).
#if os(macOS)
  products += [
    .executable(name: "cerebryte", targets: ["cerebryte"]),
    .executable(name: "cerebryte-coordinator", targets: ["cerebryte-coordinator"]),
    .executable(name: "cerebryte-worker", targets: ["cerebryte-worker"]),
  ]
  targets += [
    .target(
      name: "CerebryteCoordinator",
      dependencies: [
        "CerebryteCore", "CerebryteProtocol", "CerebryteAPI",
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "OpenAPIHummingbird", package: "swift-openapi-hummingbird"),
      ],
      swiftSettings: strict
    ),
    .target(
      name: "CerebryteWorker",
      dependencies: ["CerebryteCore", "CerebryteProtocol"],
      swiftSettings: strict
    ),
    .executableTarget(
      name: "cerebryte",
      dependencies: [
        "CerebryteCore",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      swiftSettings: strict
    ),
    .executableTarget(
      name: "cerebryte-coordinator",
      dependencies: [
        "CerebryteCoordinator",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      swiftSettings: strict
    ),
    .executableTarget(
      name: "cerebryte-worker",
      dependencies: [
        "CerebryteWorker",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteCoordinatorTests",
      dependencies: [
        "CerebryteCoordinator",
        .product(name: "HummingbirdTesting", package: "hummingbird"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteWorkerTests",
      dependencies: ["CerebryteWorker"],
      swiftSettings: strict
    ),
  ]
#endif

let package = Package(
  name: "cerebryte",
  platforms: [.macOS(.v26)],
  products: products,
  dependencies: [
    .package(url: "https://github.com/apple/swift-openapi-generator", from: "1.14.4"),
    .package(url: "https://github.com/apple/swift-openapi-runtime", from: "1.13.4"),
    .package(url: "https://github.com/hummingbird-project/hummingbird", from: "2.29.0"),
    .package(url: "https://github.com/swift-server/swift-openapi-hummingbird", from: "2.1.0"),
    .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"),
    .package(url: "https://github.com/jpsim/Yams", from: "6.3.0"),
    .package(url: "https://github.com/apple/swift-crypto", from: "5.2.0"),
  ],
  targets: targets
)
