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
    var pixelWidth: Int {
        switch self {
        case .display(let display):
            return display.width
        case .application(_, let display):
            return display.width
        case .window(let window):
            return Self.pixelSize(of: window).width
        }
    }

    var pixelHeight: Int {
        switch self {
        case .display(let display):
            return display.height
        case .application(_, let display):
            return display.height
        case .window(let window):
            return Self.pixelSize(of: window).height
        }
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
            width: Int((window.frame.width * scale).rounded()),
            height: Int((window.frame.height * scale).rounded())
        )
    }

    /// フレーム（ポイント、グローバル座標）と最も大きく重なる NSScreen を返す。
    static func screen(forFrame frame: CGRect) -> NSScreen? {
        NSScreen.screens.max { a, b in
            a.frame.intersection(frame).area < b.frame.intersection(frame).area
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
            guard let app = content.runningApplications.first(where: {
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
        return content.runningApplications.filter { app in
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
