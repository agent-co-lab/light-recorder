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

    /// 出力ピクセル幅。ディスプレイ／アプリは表示モードの実ピクセル寸法、
    /// ウィンドウはウィンドウの実ピクセル寸法（frame はポイント単位のため換算する）。
    /// いずれも H.264 の都合で偶数へ丸める（Issue #1）。
    var pixelWidth: Int {
        switch self {
        case .display(let display):
            return Self.pixelSize(of: display).width
        case .application(_, let display):
            return Self.pixelSize(of: display).width
        case .window(let window):
            return Self.pixelSize(of: window).width
        }
    }

    var pixelHeight: Int {
        switch self {
        case .display(let display):
            return Self.pixelSize(of: display).height
        case .application(_, let display):
            return Self.pixelSize(of: display).height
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

    // MARK: 寸法決定（Issue #17）

    /// 表示モード（CGDisplayMode）の実ピクセル寸法。
    /// SCDisplay.width/height は単位の解釈が実機でポイント寸法に化けた疑いが
    /// あるため（Issue #17）、寸法決定の正はこちらにする。モードが取得できない
    /// 場合のみ nil を返し、呼び出し側が従来値へフォールバックする。
    static func modePixelSize(of displayID: CGDirectDisplayID) -> (width: Int, height: Int)? {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else { return nil }
        return (width: mode.pixelWidth, height: mode.pixelHeight)
    }

    /// ディスプレイの実ピクセル寸法（表示モードの実ピクセル。偶数化済み）。
    /// モードが取れない場合のみ SCDisplay.width/height へフォールバックする。
    static func pixelSize(of display: SCDisplay) -> (width: Int, height: Int) {
        if let mode = modePixelSize(of: display.displayID) {
            return (width: evenDimension(mode.width), height: evenDimension(mode.height))
        }
        return (width: evenDimension(display.width), height: evenDimension(display.height))
    }

    /// アクティブな全ディスプレイの ID。
    static func activeDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids
    }

    /// フレーム（CG グローバル座標）と最も大きく重なるディスプレイの ID。
    /// SCWindow.frame も CGDisplayBounds も同じ CG 座標系なので、座標変換を
    /// 経由せず直接重なりを判定する（Issue #17。従来は Cocoa 座標へ変換して
    /// NSScreen と照合していた）。
    static func displayID(forCGFrame frame: CGRect) -> CGDirectDisplayID? {
        activeDisplayIDs().max { a, b in
            CGDisplayBounds(a).intersection(frame).area < CGDisplayBounds(b).intersection(frame).area
        }
    }

    /// ディスプレイの倍率（実ピクセル ÷ ポイント寸法）を幅・高さ別々に求める。
    /// 表示モードが取れない場合は nil。
    static func displayScale(of displayID: CGDirectDisplayID) -> (x: CGFloat, y: CGFloat)? {
        guard let mode = modePixelSize(of: displayID) else { return nil }
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        return (x: CGFloat(mode.width) / bounds.width, y: CGFloat(mode.height) / bounds.height)
    }

    /// ウィンドウの実ピクセル寸法と、採用した倍率（幅・高さ別）。
    /// SCWindow.frame はポイント単位（CG グローバル座標）なので、ウィンドウが
    /// 属するディスプレイの倍率を掛けてピクセルへ換算する。倍率の決定順:
    /// 1. 属するディスプレイ（CG 座標で特定）の表示モード実ピクセル ÷ bounds
    /// 2. NSScreen の backingScaleFactor（従来方式）
    /// 3. Settings.defaultBackingScaleFactor
    static func pixelSize(of window: SCWindow) -> (width: Int, height: Int, scaleX: CGFloat, scaleY: CGFloat) {
        var scaleX = Settings.defaultBackingScaleFactor
        var scaleY = Settings.defaultBackingScaleFactor
        if let displayID = displayID(forCGFrame: window.frame),
           let scale = displayScale(of: displayID) {
            scaleX = scale.x
            scaleY = scale.y
        } else if let screenScale = screen(forFrame: window.frame)?.backingScaleFactor {
            scaleX = screenScale
            scaleY = screenScale
        }
        return (
            width: evenDimension(Int((window.frame.width * scaleX).rounded())),
            height: evenDimension(Int((window.frame.height * scaleY).rounded())),
            scaleX: scaleX,
            scaleY: scaleY
        )
    }

    /// 録画開始時の計装ログ1行（Issue #17）。
    /// 「録画寸法がポイント寸法に化ける」問題の切り分け用に、対象のフレーム・
    /// 採用した倍率・決定したピクセル寸法（ディスプレイ対象では displayID と
    /// 表示モードの実ピクセルも）を出す。pixelWidth/pixelHeight は複数回
    /// 呼ばれるため、ログ出力は Recorder が解決直後にこれを1回だけ AppLog へ出す。
    var dimensionLogLine: String {
        switch self {
        case .display(let display):
            let size = Self.pixelSize(of: display)
            let mode = Self.modePixelSize(of: display.displayID)
                .map { "\($0.width)x\($0.height)" } ?? "unavailable"
            return "[LightRec] target=display displayID=\(display.displayID) modePixel=\(mode) pixel=\(size.width)x\(size.height)"
        case .application(let app, let display):
            let size = Self.pixelSize(of: display)
            let mode = Self.modePixelSize(of: display.displayID)
                .map { "\($0.width)x\($0.height)" } ?? "unavailable"
            return "[LightRec] target=application app=\(app.bundleIdentifier) displayID=\(display.displayID) modePixel=\(mode) pixel=\(size.width)x\(size.height)"
        case .window(let window):
            let size = Self.pixelSize(of: window)
            let frameW = Int(window.frame.width.rounded())
            let frameH = Int(window.frame.height.rounded())
            let scale = size.scaleX == size.scaleY
                ? String(format: "%.2f", size.scaleX)
                : String(format: "%.2fx%.2f", size.scaleX, size.scaleY)
            return "[LightRec] target=window frame=\(frameW)x\(frameH) scale=\(scale) pixel=\(size.width)x\(size.height)"
        }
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
    /// ウィンドウ一覧から除外するシステムウィンドウの所有アプリ
    /// （WindowServer 本体）の bundle ID。「Display1Backstop」のような
    /// 実体のない画面が黒いサムネイルで一覧に出てしまうため除外する
    /// （Issue #25）。ピッカーのカード構築と Recorder の一覧構築は
    /// どちらも usableWindows 経由なので、この1か所で両方に効く。
    static let systemWindowOwnerBundleIdentifier = "com.apple.WindowServer"

    /// 一覧から除外する理由（計装ログ用）。nil なら一覧に出す。
    /// フィルタの条件はここ1か所に集約し、usableWindows と excludedWindows
    /// で共有する（ログと実際の除外がずれないようにするため）。
    static func exclusionReason(for window: SCWindow) -> String? {
        // WindowServer 所有のシステムウィンドウ（「Display1Backstop」等、Issue #25）
        if window.owningApplication?.bundleIdentifier == systemWindowOwnerBundleIdentifier {
            return "windowServer"
        }
        // 通常レイヤー（windowLayer == 0）以外は、Mission Control に出ない
        // 疑似ウィンドウ（「Wallpaper」「OffScreen Wallpaper Window」等、Issue #27）
        if window.windowLayer != 0 {
            return "layer"
        }
        if (window.title ?? "").isEmpty {
            return "noTitle"
        }
        if window.frame.width < Settings.minimumWindowSidePoints
            || window.frame.height < Settings.minimumWindowSidePoints {
            return "tooSmall"
        }
        if window.owningApplication?.bundleIdentifier == Bundle.main.bundleIdentifier {
            return "ownApp"
        }
        return nil
    }

    /// 一覧から除外されるウィンドウとその理由（計装用、Issue #27）。
    static func excludedWindows(from content: SCShareableContent) -> [(window: SCWindow, reason: String)] {
        content.windows.compactMap { window in
            exclusionReason(for: window).map { (window: window, reason: $0) }
        }
    }

    /// ウィンドウ一覧に出すもの: Mission Control に出る実ウィンドウだけ。
    /// 通常レイヤー（windowLayer == 0）で、タイトルあり・極小でない・
    /// 自アプリ以外・WindowServer 所有のシステムウィンドウ以外（Issue #25・#27）。
    /// 他の Space にあるウィンドウは落とさない（取得側で onScreenWindowsOnly
    /// を指定しないこととセット。CaptureEngine.fetchShareableContent を参照）。
    /// 並びは SCShareableContent.windows の返却順（前面→背面の重なり順）を
    /// そのまま保持し、ここでも呼び出し側でもソートしない（Issue #27）。
    static func usableWindows(from content: SCShareableContent) -> [SCWindow] {
        content.windows.filter { exclusionReason(for: $0) == nil }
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
    /// NSScreen との対応付けで得たディスプレイ名（localizedName）。
    /// 対応付けに失敗したら nil を返す。displayName のフォールバックと
    /// 切り分けられるよう分けてある（Issue #23 の計装で成否をログに出す）。
    var screenMatchedName: String? {
        NSScreen.screens
            .first { CaptureTarget.displayID(of: $0) == displayID }?
            .localizedName
    }

    /// ディスプレイ名（NSScreen.localizedName を displayID で対応付ける）。
    /// ピッカーのカード名とチップ行のタイトルに使う（FR-18）。
    /// 対応付けに失敗した場合は汎用の「ディスプレイ」にフォールバックする。
    /// 名前が引けないことを理由にディスプレイ自体を一覧から落とすことは
    /// しない（Issue #23）。
    var displayName: String {
        screenMatchedName ?? "ディスプレイ"
    }

    var listLabel: String {
        "\(displayName)（\(width)×\(height)）"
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
