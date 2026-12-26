// swift-tools-version: 6.0

import PackageDescription

var packageDependencies: [Package.Dependency] = []
var coreDependencies: [Target.Dependency] = []
var targets: [Target] = []

#if os(Linux)
packageDependencies.append(
    .package(url: "https://github.com/apple/swift-crypto.git", from: "3.7.0")
)
targets.append(
    .systemLibrary(
        name: "CSQLite",
        pkgConfig: "sqlite3",
        providers: [.apt(["libsqlite3-dev"])]
    )
)
coreDependencies.append("CSQLite")
coreDependencies.append(
    .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))
)
#endif

targets.append(
    .target(
        name: "ShelfCore",
        dependencies: coreDependencies,
        path: "Sources/ShelfCore",
        swiftSettings: [
            .swiftLanguageMode(.v6)
        ]
    )
)

targets.append(
    .testTarget(
        name: "ShelfCoreTests",
        dependencies: ["ShelfCore"],
        path: "Tests/ShelfCoreTests",
        swiftSettings: [
            .swiftLanguageMode(.v6)
        ]
    )
)

#if os(macOS)
targets.append(
    .executableTarget(
        name: "ShelfApp",
        dependencies: ["ShelfCore"],
        path: "Sources/ShelfApp",
        swiftSettings: [
            .swiftLanguageMode(.v6)
        ]
    )
)

targets.append(
    .testTarget(
        name: "ShelfAppTests",
        dependencies: ["ShelfApp", "ShelfCore"],
        path: "Tests/ShelfAppTests",
        swiftSettings: [
            .swiftLanguageMode(.v6)
        ]
    )
)
#endif

let package = Package(
    name: "Shelf",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ShelfCore", targets: ["ShelfCore"])
    ],
    dependencies: packageDependencies,
    targets: targets
)
