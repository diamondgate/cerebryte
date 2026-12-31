// swift-tools-version:6.2
import PackageDescription

// Our targets treat warnings as errors; dependencies are unaffected.
let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

// Targets that must build and test on Linux: no Apple-only frameworks here.
var products: [Product] = []
var targets: [Target] = [
  .target(name: "CerebryteCore", swiftSettings: strict),
  // Counters, gauges and durations of a closed catalog, and their JSON and Prometheus text encoders.
  .target(name: "CerebryteMetrics", dependencies: ["CerebryteCore"], swiftSettings: strict),
  .target(
    name: "CerebryteProtocol",
    dependencies: ["CerebryteCore", .product(name: "Crypto", package: "swift-crypto")],
    swiftSettings: strict
  ),
  // The job objects and their rules, shared by the coordinator and the worker.
  .target(name: "CerebryteJobs", dependencies: ["CerebryteProtocol"], swiftSettings: strict),
  // Enrollment: tokens, bundles, requests, the fingerprint, and the authority's and the device's logic.
  .target(
    name: "CerebryteEnrollment",
    dependencies: ["CerebryteProtocol", .product(name: "Crypto", package: "swift-crypto")],
    swiftSettings: strict
  ),
  // Encrypted sessions: the signed handshake, the two HPKE contexts and the frames.
  .target(
    name: "CerebryteSession",
    dependencies: ["CerebryteCore", "CerebryteProtocol", .product(name: "Crypto", package: "swift-crypto")],
    swiftSettings: strict
  ),
  // Generated code only: not held to warnings-as-errors, since generator output
  // can warn on some compiler versions. Hand-written code lives elsewhere.
  .target(
    name: "CerebryteAPI",
    dependencies: [.product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")],
    plugins: [.plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")]
  ),
  // The node-local API (the metrics scrape), generated like the control API from its own document.
  .target(
    name: "CerebryteLocalAPI",
    dependencies: [.product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")],
    plugins: [.plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")]
  ),
  // The model gateway's API, generated like the control API from a document of its own, since its operations travel
  // only inside a routed session to a gateway, never to the coordinator: the operations a gateway answers there.
  .target(
    name: "CerebryteGatewayAPI",
    dependencies: [.product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")],
    plugins: [.plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")]
  ),
  // The system SQLite library: the macOS SDK ships it; Linux needs the development package.
  .systemLibrary(name: "CSQLite", providers: [.apt(["libsqlite3-dev"])]),
  .target(
    name: "CerebryteStorage",
    dependencies: [
      "CSQLite", "CerebryteCore", "CerebryteMetrics", "CerebryteProtocol",
      .product(name: "Crypto", package: "swift-crypto"),
    ],
    swiftSettings: strict
  ),
  .target(
    name: "CerebryteQueue",
    dependencies: [
      "CerebryteCore", "CerebryteEnrollment", "CerebryteJobs", "CerebryteMetrics", "CerebryteProtocol",
      "CerebryteSession", "CerebryteStorage",
    ],
    swiftSettings: strict
  ),
  // The responder's side of sessions, shared by every process that answers them: the session table, its settings,
  // alarms and close reasons, each identity's budgets, the cap on checks of signatures nothing has authenticated yet,
  // the origin a request arrived from, and the alert sink they raise through.
  .target(
    name: "CerebryteSessionServer",
    dependencies: [
      "CerebryteCore", "CerebryteMetrics", "CerebryteProtocol", "CerebryteSession",
      .product(name: "Logging", package: "swift-log"),
    ],
    swiftSettings: strict
  ),
  .target(
    name: "CerebryteCoordinator",
    dependencies: [
      "CerebryteCore", "CerebryteEnrollment", "CerebryteMetrics", "CerebryteProtocol", "CerebryteAPI",
      "CerebryteQueue", "CerebryteScrape",
      "CerebryteSession", "CerebryteSessionServer", "CerebryteStorage",
      .product(name: "Hummingbird", package: "hummingbird"),
      // The child channel the gateway link's upgrade is served through, which Hummingbird does not re-export.
      .product(name: "HummingbirdCore", package: "hummingbird"),
      .product(name: "NIOWebSocket", package: "swift-nio"),
      .product(name: "OpenAPIHummingbird", package: "swift-openapi-hummingbird"),
      .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      .product(name: "Logging", package: "swift-log"),
      .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
    ],
    swiftSettings: strict
  ),
  // The metrics scrape listener: a loopback-only second listener serving the node-local API under a token file.
  .target(
    name: "CerebryteScrape",
    dependencies: [
      "CerebryteCore", "CerebryteLocalAPI", "CerebryteMetrics", "CerebryteProtocol", "CerebryteStorage",
      .product(name: "Crypto", package: "swift-crypto"),
      .product(name: "Hummingbird", package: "hummingbird"),
      // The connection limit's delegate protocol, which Hummingbird does not re-export.
      .product(name: "HummingbirdCore", package: "hummingbird"),
      .product(name: "OpenAPIHummingbird", package: "swift-openapi-hummingbird"),
      .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      .product(name: "Logging", package: "swift-log"),
    ],
    swiftSettings: strict
  ),
  // A node's preflight: the macOS version floor, network time and the clock's offset from a time source, judged
  // against the coordinator's clock offset limits. The programs it reads them with run on macOS only.
  .target(
    name: "CerebrytePreflight",
    dependencies: ["CerebryteCore", "CerebryteQueue", .product(name: "Logging", package: "swift-log")],
    swiftSettings: strict
  ),
  // The terminal of a conversational client, starting with text that cannot drive it.
  .target(name: "CerebryteTerminal", swiftSettings: strict),
  // The model-agnostic core of a conversational client.
  .target(
    name: "CerebryteAgent",
    dependencies: [
      "CerebryteCore", "CerebryteMetrics", .product(name: "Crypto", package: "swift-crypto"),
      .product(name: "Logging", package: "swift-log"),
    ],
    swiftSettings: strict,
    plugins: ["ToolCatalogPlugin"]
  ),
  // The conversational client's model transport through the fleet's model gateway: each provider request a signed
  // start, its reply read back as the provider's stream, over sessions it is handed.
  .target(
    name: "CerebryteFleetModel",
    dependencies: [
      "CerebryteAgent", "CerebryteGatewayAPI", "CerebryteProtocol",
      .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
    ],
    swiftSettings: strict
  ),
  // Writes the client's operation catalog from the control API's spec; the plugin runs it at build time.
  .executableTarget(
    name: "cerebryte-tool-catalog",
    dependencies: [.product(name: "Yams", package: "Yams")],
    swiftSettings: strict
  ),
  .plugin(name: "ToolCatalogPlugin", capability: .buildTool(), dependencies: ["cerebryte-tool-catalog"]),
  // Throwaway keys, rosters and signed requests for tests. No executable links it.
  .target(
    name: "CerebryteTestSupport",
    dependencies: [
      "CerebryteCore", "CerebryteEnrollment", "CerebryteJobs", "CerebryteMetrics", "CerebrytePreflight",
      "CerebryteProtocol", "CerebryteQueue", "CerebryteStorage",
      .product(name: "Crypto", package: "swift-crypto"),
    ],
    swiftSettings: strict
  ),
  .testTarget(name: "CerebryteCoreTests", dependencies: ["CerebryteCore"], swiftSettings: strict),
  .testTarget(name: "CerebryteTerminalTests", dependencies: ["CerebryteTerminal"], swiftSettings: strict),
  .testTarget(
    name: "CerebrytePreflightTests",
    dependencies: [
      "CerebrytePreflight", "CerebryteQueue", "CerebryteTestSupport",
      .product(name: "Logging", package: "swift-log"),
    ],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteAgentTests",
    dependencies: ["CerebryteAgent", .product(name: "Crypto", package: "swift-crypto")],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteFleetModelTests",
    dependencies: [
      "CerebryteAgent", "CerebryteFleetModel", "CerebryteGatewayAPI", "CerebryteProtocol",
      .product(name: "HTTPTypes", package: "swift-http-types"),
      .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
    ],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteToolCatalogTests", dependencies: ["cerebryte-tool-catalog"], swiftSettings: strict),
  .testTarget(
    name: "CerebryteMetricsTests", dependencies: ["CerebryteMetrics", "CerebryteCore"], swiftSettings: strict),
  .testTarget(
    name: "CerebryteProtocolTests",
    dependencies: [
      "CerebryteProtocol", "CerebryteStorage", .product(name: "Crypto", package: "swift-crypto"),
    ],
    resources: [.copy("Resources")],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteAPITests",
    dependencies: ["CerebryteAPI", "CerebryteProtocol", .product(name: "Yams", package: "Yams")],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteScrapeTests",
    dependencies: [
      "CerebryteScrape", "CerebryteCore", "CerebryteMetrics", "CerebryteProtocol", "CerebryteStorage",
      "CerebryteTestSupport",
      .product(name: "HummingbirdTesting", package: "hummingbird"),
      .product(name: "Logging", package: "swift-log"),
    ],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteStorageTests",
    dependencies: [
      "CerebryteCore", "CerebryteStorage", "CerebryteProtocol", "CerebryteTestSupport", "CSQLite",
    ],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteEnrollmentTests",
    dependencies: [
      "CerebryteEnrollment", "CerebryteProtocol", "CerebryteTestSupport",
      .product(name: "Crypto", package: "swift-crypto"),
    ],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteSessionTests",
    dependencies: [
      "CerebryteSession", "CerebryteProtocol", "CerebryteTestSupport",
      .product(name: "Crypto", package: "swift-crypto"),
    ],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteJobsTests",
    dependencies: [
      "CerebryteJobs", "CerebryteProtocol", "CerebryteQueue", "CerebryteStorage", "CerebryteTestSupport",
    ],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteQueueTests",
    dependencies: [
      "CerebryteCore", "CerebryteEnrollment", "CerebryteJobs", "CerebryteMetrics", "CerebryteQueue",
      "CerebryteStorage",
      "CerebryteProtocol", "CerebryteTestSupport",
    ],
    swiftSettings: strict
  ),
  .testTarget(
    name: "CerebryteCoordinatorTests",
    dependencies: [
      "CerebryteCoordinator", "CerebryteAPI", "CerebryteCore", "CerebryteEnrollment", "CerebryteJobs",
      "CerebryteMetrics", "CerebryteProtocol",
      "CerebryteQueue", "CerebryteScrape", "CerebryteSession", "CerebryteSessionServer", "CerebryteStorage",
      "CerebryteTestSupport",
      .product(name: "HummingbirdTesting", package: "hummingbird"),
      // A gateway's side of the link, dialed in the tests from a WebSocket client of their own.
      .product(name: "NIOCore", package: "swift-nio"),
      .product(name: "NIOPosix", package: "swift-nio"),
      .product(name: "NIOWebSocket", package: "swift-nio"),
      .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
      .product(name: "Yams", package: "Yams"),
    ],
    swiftSettings: strict
  ),
]

// Executables, the worker and the CLI are macOS-only by design (Secure Enclave, Touch ID, Containerization).
#if os(macOS)
  products += [
    .executable(name: "cerebryte", targets: ["cerebryte"]),
    .executable(name: "cerebryte-coordinator", targets: ["cerebryte-coordinator"]),
    .executable(name: "cerebryte-worker", targets: ["cerebryte-worker"]),
  ]
  targets += [
    .target(
      name: "CerebryteWorker",
      dependencies: [
        "CerebryteAPI", "CerebryteCore", "CerebryteDeviceEnrollment", "CerebryteJobs", "CerebryteMetrics",
        "CerebryteProtocol", "CerebryteScrape", "CerebryteSession", "CerebryteSessionClient",
        "CerebryteStorage",
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      ],
      swiftSettings: strict
    ),
    // Enrollment as a device makes it, shared by every process that enrolls with a key it creates itself: the
    // bundle handed over, the steps and their files, the node key, and the calls to the coordinator.
    .target(
      name: "CerebryteDeviceEnrollment",
      dependencies: [
        "CerebryteAPI", "CerebryteCore", "CerebryteEnrollment", "CerebryteJobs", "CerebryteProtocol",
        "CerebryteSecureEnclave",
        "CerebryteStorage",
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      ],
      swiftSettings: strict
    ),
    // The initiator's side of a session with the coordinator, shared by every process that opens one: the session it
    // holds, the carriers that reach the coordinator, the roster it checks the coordinator against, and the API's
    // generated client carried inside the session.
    .target(
      name: "CerebryteSessionClient",
      dependencies: [
        "CerebryteAPI", "CerebryteDeviceEnrollment", "CerebryteProtocol", "CerebryteSession",
        "CerebryteStorage",
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      ],
      swiftSettings: strict
    ),
    // A client of the control API, such as the command-line client: its roster, its enrollment as an operator device,
    // and the jobs it submits and checks.
    .target(
      name: "CerebryteClient",
      dependencies: [
        "CerebryteDeviceEnrollment", "CerebryteJobs", "CerebryteProtocol", "CerebryteSession",
        "CerebryteSessionClient", "CerebryteStorage", .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteClientTests",
      dependencies: [
        "CerebryteClient", "CerebryteAPI", "CerebryteDeviceEnrollment", "CerebryteEnrollment",
        "CerebryteJobs",
        "CerebryteProtocol", "CerebryteQueue", "CerebryteSession", "CerebryteSessionClient",
        "CerebryteStorage", "CerebryteTestSupport",
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      ],
      swiftSettings: strict
    ),
    // The model gateway: a node of its own that answers routed sessions, under development trust only for now. Its
    // identity and enrollment as a node, the roster it holds through its own session with the coordinator, its clock
    // guard, its session table and the operations of its API.
    .target(
      name: "CerebryteGateway",
      dependencies: [
        "CerebryteAPI", "CerebryteDeviceEnrollment", "CerebryteGatewayAPI", "CerebryteJobs",
        "CerebryteMetrics", "CerebryteProtocol", "CerebryteScrape", "CerebryteSession",
        "CerebryteSessionClient", "CerebryteSessionServer", "CerebryteStorage",
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "Logging", package: "swift-log"),
        // The gateway's side of its link to the coordinator, the WebSocket client that dials it.
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOWebSocket", package: "swift-nio"),
        .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteGatewayTests",
      dependencies: [
        // The coordinator only for the test that holds the gateway's refusals equal to the coordinator's.
        "CerebryteCoordinator",
        "CerebryteGateway", "CerebryteAPI", "CerebryteDeviceEnrollment", "CerebryteEnrollment",
        "CerebryteGatewayAPI", "CerebryteMetrics", "CerebryteProtocol", "CerebryteScrape",
        "CerebryteSession", "CerebryteSessionClient", "CerebryteSessionServer", "CerebryteStorage",
        "CerebryteTestSupport",
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "HummingbirdTesting", package: "hummingbird"),
        .product(name: "Logging", package: "swift-log"),
        // The dialer's link on a testing channel, and against a listener of the tests' own on loopback.
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOEmbedded", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOWebSocket", package: "swift-nio"),
        .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      ],
      swiftSettings: strict
    ),
    // What the command-line tools share: a command line the parser refuses is refused without being repeated.
    .target(
      name: "CerebryteCommandLine",
      dependencies: [.product(name: "ArgumentParser", package: "swift-argument-parser")],
      swiftSettings: strict
    ),
    // The node's identity key held in the Secure Enclave.
    .target(
      name: "CerebryteSecureEnclave",
      dependencies: [
        "CerebryteProtocol", "CerebryteStorage", .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteSecureEnclaveTests",
      dependencies: [
        "CerebryteSecureEnclave", "CerebryteProtocol", "CerebryteTestSupport",
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: strict
    ),
    .executableTarget(
      name: "cerebryte",
      dependencies: [
        "CerebryteAgent", "CerebryteAPI", "CerebryteClient", "CerebryteCommandLine", "CerebryteCore",
        "CerebryteDeviceEnrollment", "CerebryteEnrollment",
        "CerebryteJobs", "CerebryteMetrics", "CerebryteProtocol", "CerebryteSession",
        "CerebryteSessionClient", "CerebryteStorage", "CerebryteTerminal",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      ],
      swiftSettings: strict
    ),
    .executableTarget(
      name: "cerebryte-coordinator",
      dependencies: [
        "CerebryteCommandLine", "CerebryteCoordinator", "CerebryteCore", "CerebryteDeviceEnrollment",
        "CerebryteEnrollment", "CerebryteMetrics", "CerebrytePreflight", "CerebryteProtocol",
        "CerebryteQueue", "CerebryteScrape", "CerebryteSessionServer", "CerebryteStorage",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
      ],
      swiftSettings: strict
    ),
    .executableTarget(
      name: "cerebryte-worker",
      dependencies: [
        "CerebryteCommandLine", "CerebryteCore", "CerebryteDeviceEnrollment", "CerebryteEnrollment",
        "CerebrytePreflight", "CerebryteProtocol", "CerebryteScrape", "CerebryteStorage", "CerebryteWorker",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: strict
    ),
    // Built and tested, and no product yet: nothing can reach a gateway's sessions until its link is built.
    .executableTarget(
      name: "cerebryte-gateway",
      dependencies: [
        "CerebryteCommandLine", "CerebryteCore", "CerebryteDeviceEnrollment", "CerebryteEnrollment",
        "CerebryteGateway", "CerebrytePreflight", "CerebryteProtocol", "CerebryteScrape",
        "CerebryteSessionServer", "CerebryteStorage",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteGatewayCommandTests",
      dependencies: [
        "cerebryte-gateway", "CerebryteDeviceEnrollment", "CerebryteEnrollment", "CerebryteGateway",
        "CerebrytePreflight", "CerebryteProtocol", "CerebryteScrape", "CerebryteSessionServer",
        "CerebryteStorage", "CerebryteTestSupport",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteWorkerTests",
      dependencies: [
        "CerebryteWorker", "CerebryteAPI", "CerebryteCoordinator", "CerebryteCore",
        "CerebryteDeviceEnrollment", "CerebryteEnrollment", "CerebryteJobs", "CerebryteMetrics",
        "CerebryteProtocol", "CerebryteQueue", "CerebryteScrape", "CerebryteSession",
        "CerebryteSessionClient", "CerebryteSessionServer",
        "CerebryteStorage", "CerebryteTestSupport",
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "HummingbirdTesting", package: "hummingbird"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteWorkerCommandTests",
      dependencies: [
        "cerebryte-worker", "CerebryteDeviceEnrollment", "CerebrytePreflight", "CerebryteQueue",
        "CerebryteScrape", "CerebryteStorage", "CerebryteTestSupport", "CerebryteWorker",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteCommandTests",
      dependencies: [
        "cerebryte", "CerebryteAgent", "CerebryteAPI", "CerebryteClient", "CerebryteCoordinator",
        "CerebryteDeviceEnrollment", "CerebryteEnrollment",
        "CerebryteJobs", "CerebryteMetrics", "CerebryteProtocol", "CerebryteQueue", "CerebryteSession",
        "CerebryteSessionClient", "CerebryteSessionServer",
        "CerebryteStorage", "CerebryteTerminal", "CerebryteTestSupport", "cerebryte-own-group",
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "HummingbirdTesting", package: "hummingbird"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "OpenAPIHummingbird", package: "swift-openapi-hummingbird"),
        .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteCoordinatorCommandTests",
      dependencies: [
        "cerebryte-coordinator", "CerebryteCoordinator", "CerebryteDeviceEnrollment", "CerebryteEnrollment",
        "CerebryteMetrics", "CerebrytePreflight", "CerebryteProtocol", "CerebryteQueue", "CerebryteScrape",
        "CerebryteSessionServer", "CerebryteStorage", "CerebryteTestSupport",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: strict
    ),
    // Insecure development tooling: built and tested, never a product, so never part of a release.
    .executableTarget(
      name: "cerebryte-dev",
      dependencies: [
        "CerebryteCommandLine", "CerebryteCore", "CerebryteDeviceEnrollment", "CerebryteEnrollment",
        "CerebryteJobs", "CerebryteProtocol", "CerebryteStorage",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      swiftSettings: strict
    ),
    .testTarget(
      name: "CerebryteDevTests",
      dependencies: [
        "cerebryte-dev", "CerebryteEnrollment", "CerebryteJobs", "CerebryteProtocol", "CerebryteStorage",
        "CerebryteTestSupport",
        .product(name: "Hummingbird", package: "hummingbird"),
      ],
      swiftSettings: strict
    ),
    // Test tooling: built and tested, never a product. Runs a program in a process group of its own, for the
    // child-process tests' sleepers.
    .executableTarget(name: "cerebryte-own-group", swiftSettings: strict),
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
    // Already in the graph through Hummingbird and the OpenAPI runtime; declared because our targets use them
    // directly.
    .package(url: "https://github.com/apple/swift-http-types", from: "1.8.0"),
    .package(url: "https://github.com/apple/swift-log", from: "1.18.0"),
    .package(url: "https://github.com/apple/swift-nio", from: "2.106.0"),
    .package(url: "https://github.com/swift-server/swift-service-lifecycle", from: "2.13.0"),
  ],
  targets: targets
)
