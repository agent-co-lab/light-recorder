import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// 録画対象の選択（UI が保持する軽量な表現）。
///
/// SCShareableContent のオブジェクトは取得した時点のスナップショットなので、
/// UI はオブジェクト自体ではなく ID だけを保持し、録画開始時に再取得した
/// コンテンツから対象を解決し直す（CaptureTargetResolver）。
/// 選択した対象が消えていた場合はエラーにし、黙って全画面へ
/// フォールバックすることはしない。
enum CaptureTargetSelection: Hashable {
    /// 画面全体（ディスプレイ）
    case display(CGDirectDisplayID)
    /// 特定ウィンドウ
    case window(CGWindowID)
    /// 特定アプリ（そのアプリのウィンドウ群）
    case application(bundleIdentifier: String, processID: pid_t)
}

/// 解決済みの録画対象（SCContentFilter と出力寸法の決定に使う）。
enum CaptureTarget {
    case display(SCDisplay)
    case window(SCWindow)
    case application(SCRunningApplication, display: SCDisplay)

    /// 出力ピクセル幅。ディスプレイ／アプリはディスプレイのピクセル寸法、
    /// ウィンドウはウィンドウの実ピクセル寸法（frame はポイント単位のため換算する）。
    /// いずれも H.264 の都合で偶数へ丸める（Issue #1）。
    var pixelWidth: Int {
        switch self {
        case .display(let display):
            return Self.evenDimension(display.width)
        case .application(_, let display):
            return Self.evenDimension(display.width)
        case .window(let window):
            return Self.pixelSize(of: window).width
        }
    }

    var pixelHeight: Int {
        switch self {
        case .display(let display):
            return Self.evenDimension(display.height)
        case .application(_, let display):
            return Self.evenDimension(display.height)
        case .window(let window):
            return Self.pixelSize(of: window).height
        }
    }

    /// H.264 は偶数寸法が必要なため、ピクセル寸法を偶数へ切り捨てる（最小2）。
    /// 奇数のままエンコーダや SCStreamConfiguration に渡すと、暗黙に丸められて
    /// 指定寸法と出力寸法がずれることがあるため、入口で統一的に揃える。
    static func evenDimension(_ value: Int) -> Int {
        max(2, value - value % 2)
    }

    /// ウィンドウの実ピクセル寸法。
    /// SCWindow.frame はポイント単位（グローバル座標）なので、ウィンドウが属する
    /// スクリーンの backingScaleFactor を掛けてピクセルへ換算する。
    static func pixelSize(of window: SCWindow) -> (width: Int, height: Int) {
        let scale = screen(forFrame: window.frame)?.backingScaleFactor
            // TODO(実機確認): スクリーンを特定できない場合の既定値（Settings 側にも明記）。
            // どの条件で照合に失敗するかは実機で確認し、失敗が起きるなら換算方法を見直す。
            ?? Settings.defaultBackingScaleFactor
        return (
            width: evenDimension(Int((window.frame.width * scale).rounded())),
            height: evenDimension(Int((window.frame.height * scale).rounded()))
        )
    }

    /// 録画対象の現在の範囲（CG グローバル座標 [pt]、左上原点）。
    /// 赤枠オーバーレイ（Issue #2）の表示位置決めに使う。位置は保持している
    /// スナップショットではなく、渡された最新の SCShareableContent から引き直す。
    /// - ディスプレイ: CGDisplayBounds。
    /// - ウィンドウ: そのウィンドウの現在の frame。
    /// - アプリ: そのアプリの全ウィンドウの frame の union（無ければディスプレイ bounds）。
    func frameInCGCoordinates(in content: SCShareableContent) -> CGRect? {
        switch self {
        case .display(let display):
            return CGDisplayBounds(display.displayID)
        case .window(let window):
            let current = content.windows.first { $0.windowID == window.windowID }
            return (current ?? window).frame
        case .application(let app, let display):
            let frames = content.windows
                .filter { $0.owningApplication?.processID == app.processID }
                .map(\.frame)
            guard let first = frames.first else {
                return CGDisplayBounds(display.displayID)
            }
            return frames.dropFirst().reduce(first) { $0.union($1) }
        }
    }

    // MARK: 座標変換（CG ↔ Cocoa）

    /// y 反転の基準になるプライマリ画面の高さ [pt]。
    /// CG グローバル座標におけるプライマリ画面の高さ（CGDisplayBounds）を
    /// そのまま使う。NSScreen の origin 位置からプライマリ画面を推定する方式は
    /// ディスプレイ構成によって誤ることがあるため使わない（Issue #7）。
    static var primaryScreenHeight: CGFloat {
        CGDisplayBounds(CGMainDisplayID()).height
    }

    /// 座標系の y を反転させる。CG（原点=左上、y下向き）↔ Cocoa（原点=左下、
    /// y上向き）の変換はこの式が双方向に成り立つため、両方向で使い回す。
    private static func flippedY(_ rect: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryScreenHeight - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    /// CG グローバル座標 → Cocoa 座標。
    /// SCWindow.frame など SCK / CoreGraphics 系の矩形を、NSScreen.frame や
    /// NSWindow の frame と同じ土俵に載せるための変換。
    static func cocoaFrame(fromCGFrame frame: CGRect) -> CGRect {
        flippedY(frame)
    }

    /// Cocoa 座標 → CG グローバル座標。
    static func cgFrame(fromCocoaFrame frame: CGRect) -> CGRect {
        flippedY(frame)
    }

    /// フレーム（CG グローバル座標）と最も大きく重なる NSScreen を返す。
    /// NSScreen.frame は Cocoa 座標なので、交差判定の前に座標変換する
    /// （Issue #1: 変換せず直接 intersection すると、上下を逆転した位置で
    /// 判定することになり、属するスクリーンを誤る）。
    static func screen(forFrame frame: CGRect) -> NSScreen? {
        let cocoa = cocoaFrame(fromCGFrame: frame)
        return NSScreen.screens.max { a, b in
            a.frame.intersection(cocoa).area < b.frame.intersection(cocoa).area
        }
    }

    /// NSScreen に対応する CGDirectDisplayID（deviceDescription の NSScreenNumber）。
    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

/// 選択（ID）→ 解決済み対象。開始時に再取得した SCShareableContent に対して使う。
enum CaptureTargetResolver {
    static func resolve(_ selection: CaptureTargetSelection, in content: SCShareableContent) throws -> CaptureTarget {
        switch selection {
        case .display(let displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw CaptureError.targetUnavailable
            }
            return .display(display)

        case .window(let windowID):
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw CaptureError.targetUnavailable
            }
            return .window(window)

        case .application(let bundleIdentifier, let processID):
            guard let app = content.applications.first(where: {
                $0.bundleIdentifier == bundleIdentifier && $0.processID == processID
            }) else {
                throw CaptureError.targetUnavailable
            }
            return .application(app, display: try display(for: app, in: content))
        }
    }

    /// アプリが主に表示されているディスプレイ。
    /// そのアプリの先頭ウィンドウが属するスクリーンから引く。引けない場合は
    /// 先頭ディスプレイを使う（対象アプリ自体が無い場合とは区別し、ここは
    /// 「どの画面で取るか」の決定に限るためフォールバックを許す）。
    private static func display(for app: SCRunningApplication, in content: SCShareableContent) throws -> SCDisplay {
        if let frame = content.windows.first(where: { $0.owningApplication?.processID == app.processID })?.frame,
           let screen = CaptureTarget.screen(forFrame: frame),
           let displayID = CaptureTarget.displayID(of: screen),
           let display = content.displays.first(where: { $0.displayID == displayID }) {
            return display
        }
        guard let first = content.displays.first else {
            throw CaptureError.targetUnavailable
        }
        return first
    }
}

/// 一覧表示用フィルタとラベル。
enum CaptureTargetCatalog {
    /// ウィンドウ一覧に出すもの: タイトルあり・極小でない・自アプリ以外。
    static func usableWindows(from content: SCShareableContent) -> [SCWindow] {
        content.windows.filter { window in
            guard let title = window.title, !title.isEmpty else { return false }
            guard window.frame.width >= Settings.minimumWindowSidePoints,
                  window.frame.height >= Settings.minimumWindowSidePoints else { return false }
            guard window.owningApplication?.bundleIdentifier != Bundle.main.bundleIdentifier else { return false }
            return true
        }
    }

    /// アプリ一覧に出すもの: 通常アプリ（NSWorkspace の activationPolicy が
    /// .regular）のみ。自アプリは除く。
    /// ※ SCRunningApplication には activationPolicy がないため、NSWorkspace 側の
    ///   実行中アプリ一覧とプロセスIDで照合する。
    static func usableApplications(from content: SCShareableContent) -> [SCRunningApplication] {
        let regularPIDs = Set(
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .map { $0.processIdentifier }
        )
        return content.applications.filter { app in
            regularPIDs.contains(app.processID)
                && app.bundleIdentifier != Bundle.main.bundleIdentifier
                && !app.applicationName.isEmpty
        }
    }
}

// MARK: - 一覧表示ラベル

extension SCDisplay {
    var listLabel: String {
        let name = NSScreen.screens
            .first { CaptureTarget.displayID(of: $0) == displayID }?
            .localizedName ?? "ディスプレイ"
        return "\(name)（\(width)×\(height)）"
    }
}

extension SCWindow {
    var listLabel: String {
        let appName = owningApplication?.applicationName ?? "不明なアプリ"
        return "\(title ?? "無題") — \(appName)"
    }
}

extension SCRunningApplication {
    var listLabel: String {
        applicationName
    }
}
