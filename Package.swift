// swift-tools-version:5.9
import PackageDescription

// The prototype GPU device uses virglrenderer, built with local patches by
// scripts/build-virglrenderer.sh into vendor/ (`make build` runs it). libepoxy comes from
// Homebrew.
// It includes the Vulkan backend (Venus), which loads MoltenVK from the app bundle.
let virgl = "\(Context.packageDirectory)/vendor/virglrenderer"
let epoxy = "/opt/homebrew/opt/libepoxy"

let package = Package(
    name: "Topwork",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "CVirgl",
            path: "Sources/CVirgl",
            cSettings: [
                .unsafeFlags([
                    "-I\(virgl)/include/virgl",
                    "-I\(epoxy)/include",
                ])
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(virgl)/lib", "-L\(epoxy)/lib"]),
                .linkedLibrary("virglrenderer"),
                .linkedLibrary("epoxy"),
                .linkedFramework("OpenGL"),
                .linkedFramework("IOSurface"),
                .linkedFramework("Metal"),
                .linkedFramework("Foundation"),
            ]
        ),
        .executableTarget(
            name: "Topwork",
            dependencies: ["CVirgl"],
            path: "Sources/Topwork"
        ),
        // The small program inside the launcher apps made for Linux programs.
        .executableTarget(
            name: "TopworkLauncher",
            path: "Sources/TopworkLauncher"
        ),
    ]
)
