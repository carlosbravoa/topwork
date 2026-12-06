// swift-tools-version:5.9
import PackageDescription

// The prototype GPU device uses virglrenderer, built with local patches by
// scripts/build-virglrenderer.sh into vendor/ (`make build` runs it). libepoxy comes from
// Homebrew.
// Vulkan spike: with UBUNTU_ON_MAC_VENUS=1 in the environment the build uses a newer
// virglrenderer with its Vulkan backend (Venus), built by hand into vendor/venus. See NOTES.md.
let venus = Context.environment["UBUNTU_ON_MAC_VENUS"] == "1"
let virgl = "\(Context.packageDirectory)/vendor/\(venus ? "venus" : "virglrenderer")"
let epoxy = "/opt/homebrew/opt/libepoxy"

let package = Package(
    name: "UbuntuOnMac",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "CVirgl",
            path: "Sources/CVirgl",
            cSettings: [
                .unsafeFlags([
                    "-I\(virgl)/include/virgl",
                    "-I\(epoxy)/include",
                ] + (venus ? ["-DCVIRGL_VENUS=1"] : []))
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(virgl)/lib", "-L\(epoxy)/lib"]),
                .linkedLibrary("virglrenderer"),
                .linkedLibrary("epoxy"),
                .linkedFramework("OpenGL"),
                .linkedFramework("Metal", .when(platforms: venus ? [.macOS] : [])),
                .linkedFramework("Foundation", .when(platforms: venus ? [.macOS] : [])),
            ]
        ),
        .executableTarget(
            name: "UbuntuOnMac",
            dependencies: ["CVirgl"],
            path: "Sources/UbuntuOnMac"
        ),
    ]
)
