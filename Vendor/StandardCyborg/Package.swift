//swift-tools-version:6.0
// Cópia reduzida do StandardCyborgCocoa (MIT, https://github.com/StandardCyborg/StandardCyborgCocoa,
// revisão 8c3bc698944ec41edaa6f627db15a6573e8e2af2) usada como algoritmo alternativo de reconstrução.
// Removidos: testes, apps de exemplo e os modelos CoreML de rastreamento de pé/orelha (o Xcode tenta
// copiar os cabeçalhos gerados por eles para /usr/local/include e a compilação falha).

import PackageDescription

let package = Package(
    name: "StandardCyborg",
    platforms: [
        .iOS(.v16), .macOS(.v12)
    ],
    products: [
        // Easy 3D Scanner: biblioteca estática (o original é dinâmica, que o app precisaria embutir
        // à parte; sem isso o iPhone aborta ao abrir com "Library not loaded").
        .library(
            name: "StandardCyborgFusion",
            targets: ["StandardCyborgFusion"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/ZipArchive/ZipArchive.git", from: "2.6.0"),
    ],
    targets: [
        // MARK: - C++ Dependencies

        .target(
            name: "Eigen",
            path: "CppDependencies/Eigen",
            exclude: ["Package.swift"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "happly",
            path: "CppDependencies/happly",
            exclude: ["Package.swift"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "json",
            path: "CppDependencies/json",
            exclude: ["Package.swift"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "nanoflann",
            path: "CppDependencies/nanoflann",
            exclude: ["Package.swift"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "PoissonRecon",
            path: "CppDependencies/PoissonRecon/Sources",
            publicHeadersPath: "include",
            cxxSettings: [
                .define("STD_LIB_FLAG"),
                .unsafeFlags(["-Wno-dangling-else", "-Wno-nontrivial-memcall"]),
            ],
            linkerSettings: [
                .linkedFramework("Foundation"),
            ]
        ),
        .target(
            name: "SparseICP",
            path: "CppDependencies/SparseICP",
            exclude: ["Package.swift"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "stb",
            path: "CppDependencies/stb",
            exclude: ["Package.swift"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "tinygltf",
            path: "CppDependencies/tinygltf",
            exclude: ["Package.swift"],
            publicHeadersPath: "include"
        ),

        // MARK: - Core C++ SDK

        .target(
            name: "standard_cyborg",
            dependencies: [
                "Eigen", "happly", "json", "nanoflann", "PoissonRecon", "SparseICP", "stb", "tinygltf"
            ],
            path: "scsdk/Sources/standard_cyborg",
            publicHeadersPath: "include",
            cxxSettings: [
                .unsafeFlags(["-fobjc-arc", "-Os", "-fno-math-errno"]),
                .define("FMT_HEADER_ONLY", to: "1", .when(platforms: [.iOS, .macOS])),
                .define("HAVE_CONFIG_H", to: "1", .when(platforms: [.iOS, .macOS])),
                .define("HAVE_PTHREAD", to: "1", .when(platforms: [.iOS, .macOS])),
                .define("GUID_LIBUUID", .when(platforms: [.iOS, .macOS])),
            ]
        ),

        // MARK: - StandardCyborgFusion

        .target(
            name: "StandardCyborgFusion",
            dependencies: [
                "json",
                "standard_cyborg",
                "PoissonRecon",
                "ZipArchive",
            ],
            path: "StandardCyborgFusion/Sources",
            publicHeadersPath: "include",
            cxxSettings: [
                // Always optimize, even for debug builds, in order to be usable while debugging the rest of an app
                .unsafeFlags(["-fobjc-arc", "-Os", "-fno-math-errno", "-ffast-math"]),
                .headerSearchPath("."),
                .headerSearchPath("../libigl/include"),
                .headerSearchPath("StandardCyborgFusion/Algorithm"),
                .headerSearchPath("StandardCyborgFusion/DataStructures"),
                .headerSearchPath("StandardCyborgFusion/Helpers"),
                .headerSearchPath("StandardCyborgFusion/IO"),
                .headerSearchPath("StandardCyborgFusion/MetalDepthProcessor"),
                .headerSearchPath("StandardCyborgFusion/Private"),
                .headerSearchPath("include/StandardCyborgFusion"),
            ],
            linkerSettings: [
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),

    ],
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx17
)
