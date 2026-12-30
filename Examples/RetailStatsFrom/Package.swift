// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "RetailStatsFrom",
  platforms: [.macOS(.v14)],
  dependencies: [.package(name: "teaql-swift", path: "../..")],
  targets: [
    .target(name: "GeneratedTeaQL", dependencies: [
      .product(name: "TeaQLCore", package: "teaql-swift")
    ], path: "swift-lib-core/Sources/GeneratedTeaQL"),
    .executableTarget(name: "RetailStatsFrom", dependencies: [
      "GeneratedTeaQL",
      .product(name: "TeaQLCore", package: "teaql-swift"),
      .product(name: "TeaQLSQLite", package: "teaql-swift")
    ])
  ]
)
