// swift-tools-version: 6.0

import PackageDescription

let package = Package(
  name: "teaql-swift",
  platforms: [
    .macOS(.v14),
    .iOS(.v17),
  ],
  products: [
    .library(name: "TeaQLCore", targets: ["TeaQLCore"]),
    .library(name: "TeaQLObjectReference", targets: ["TeaQLObjectReference"]),
    .executable(name: "teaql-object-reference-peer", targets: ["ObjectReferencePeer"]),
    .executable(name: "teaql-order-item-edit", targets: ["OrderItemEdit"]),
    .library(name: "TeaQLSQL", targets: ["TeaQLSQL"]),
    .library(name: "TeaQLSQLite", targets: ["TeaQLSQLite"]),
    .library(name: "TeaQLFederal", targets: ["TeaQLFederal"]),
    .library(name: "TeaQLTestSupport", targets: ["TeaQLTestSupport"]),
    .library(name: "TeaQLOpenTelemetry", targets: ["TeaQLOpenTelemetry"]),
    .library(name: "TeaQLStandardTelemetry", targets: ["TeaQLStandardTelemetry"]),
    .executable(name: "teaql-order-management", targets: ["OrderManagement"]),
  ],
  dependencies: [
    // The runtime and S3 workspaces pin swift-crypto 4.x and 5.x respectively.
    .package(url: "https://github.com/apple/swift-crypto.git", "4.5.1"..<"6.0.0"),
    .package(url: "https://github.com/open-telemetry/opentelemetry-swift-core.git", from: "2.2.0"),
    .package(url: "https://github.com/open-telemetry/opentelemetry-swift.git", from: "2.2.0"),
  ],
  targets: [
    .systemLibrary(
      name: "CSQLite",
      providers: [.apt(["libsqlite3-dev"]), .brew(["sqlite3"])]
    ),
    .target(name: "TeaQLCore", resources: [.process("Resources")]),
    .target(name: "TeaQLObjectReference", dependencies: ["TeaQLCore", .product(name: "Crypto", package: "swift-crypto")]),
    .executableTarget(name: "ObjectReferencePeer", dependencies: ["TeaQLObjectReference", "TeaQLCore"], path: "Examples/ObjectReferencePeer"),
    .executableTarget(name: "OrderItemEdit", dependencies: ["TeaQLCore", "TeaQLSQLite", "TeaQLObjectReference"],
      path: "Examples/OrderItemEdit", exclude: ["README.md"]),
    .testTarget(name: "TeaQLObjectReferenceTests", dependencies: ["TeaQLObjectReference", "TeaQLCore"]),
    .target(name: "TeaQLSQL", dependencies: ["TeaQLCore"]),
    .target(name: "TeaQLSQLite", dependencies: ["TeaQLCore", "TeaQLSQL", "CSQLite"]),
    .target(name: "TeaQLFederal", dependencies: ["TeaQLCore"]),
    .target(name: "TeaQLTestSupport", dependencies: ["TeaQLCore", "TeaQLSQLite"]),
    .target(
      name: "TeaQLOpenTelemetry",
      dependencies: [
        "TeaQLCore",
        .product(name: "OpenTelemetryApi", package: "opentelemetry-swift-core"),
      ]
    ),
    .target(name: "TeaQLStandardTelemetry", dependencies: [
      "TeaQLCore",
      .product(name: "OpenTelemetryApi", package: "opentelemetry-swift-core"),
      .product(name: "OpenTelemetrySdk", package: "opentelemetry-swift-core"),
      .product(name: "OpenTelemetryProtocolExporterHTTP", package: "opentelemetry-swift"),
    ]),
    .testTarget(name: "TeaQLStandardTelemetryTests", dependencies: [
      "TeaQLStandardTelemetry", "TeaQLCore", "TeaQLSQLite",
      .product(name: "OpenTelemetryApi", package: "opentelemetry-swift-core"),
      .product(name: "OpenTelemetrySdk", package: "opentelemetry-swift-core"),
    ]),
    .executableTarget(
      name: "OrderManagement",
      dependencies: ["TeaQLCore", "TeaQLSQLite", "TeaQLFederal"],
      path: "Examples/OrderManagement",
      exclude: ["README.md", "model.xml", "showcase.json", "verify.sh", "swift-lib-core/Package.swift", "swift-lib-core/Package.resolved", "swift-lib-core/fixture-manifest.json", "swift-lib-core/README.md", "swift-lib-core/teaql", "swift-lib-core/teaql-i18n.json", "swift-app-console/Package.swift", "swift-app-console/Package.resolved", "swift-app-console/README.md", "swift-app-console/AGENTS.md", "swift-app-console/STANDARD_TELEMETRY.md", "swift-app-console/teaql", "swift-app-console/teaql-i18n.json"],
      sources: ["swift-app-console/Sources/TeaQLConsole", "swift-lib-core/Sources/GeneratedTeaQL"]
    ),
    .testTarget(name: "TeaQLCoreTests", dependencies: ["TeaQLCore"], resources: [.process("fixtures")]),
    .testTarget(name: "TeaQLSQLTests", dependencies: ["TeaQLSQL"]),
    .testTarget(name: "TeaQLSQLiteTests", dependencies: ["TeaQLSQLite", "TeaQLTestSupport"]),
    .testTarget(name: "TeaQLFederalTests", dependencies: ["TeaQLFederal"]),
    .testTarget(
      name: "TeaQLOpenTelemetryTests",
      dependencies: [
        "TeaQLOpenTelemetry",
        .product(name: "OpenTelemetrySdk", package: "opentelemetry-swift-core"),
        .product(name: "InMemoryExporter", package: "opentelemetry-swift"),
        .product(name: "OpenTelemetryProtocolExporterHTTP", package: "opentelemetry-swift"),
      ]
    ),
  ],
  swiftLanguageModes: [.v6]
)
