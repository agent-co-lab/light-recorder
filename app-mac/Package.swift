// swift-tools-version: 5.9
import PackageDescription

// LightRec — 軽量Web会議レコーダの Mac アダプタ（SPEC.md §3 の Appシェル＋プラットフォーム層）
//
// 注意: SwiftPM の executable は単体のバイナリを生成するだけで .app バンドルにはならない。
// TCC（画面収録・マイク）の許可はバンドル単位で管理されるため、配布・実機確認時は
// README.md の手順で .app バンドルに組み立ててから実行すること（Info.plist はパッケージ直下）。
let package = Package(
    name: "LightRec",
    platforms: [
        // ADR-0006: サポート下限は macOS 15（マイクも ScreenCaptureKit の同一ストリームで取るため）
        .macOS("15.0")
    ],
    targets: [
        .executableTarget(
            name: "LightRec",
            path: "Sources/LightRec",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
            ]
        )
    ]
)
