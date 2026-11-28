import AppKit
import CoreGraphics
import Foundation

/// 録画範囲を示す赤枠オーバーレイ（Issue #2）。
///
/// 録画中に「いま、どこが録れているか」を画面上で示すための枠。
/// クリック透過・常に最前面の NSPanel で、内側は完全に透明で、赤い枠線
/// だけを描く。録画の開始で表示し、停止で消す。対象の移動・リサイズには
/// 呼び出し側（Recorder）が定期的に表示位置を更新して追従する。
///
/// 映り込み防止: ウィンドウの sharingType を .none にし、WindowServer
/// レベルで他プロセスのキャプチャから見えないようにする。
/// TODO(実機確認): sharingType = .none で本アプリ自身の ScreenCaptureKit
/// 録画にも映り込まないことは実機未確認。実機で録画ファイルを確認し、
/// 万一映る場合は SCContentFilter の除外ウィンドウ指定など別の手当てに
/// 切り替えること。
@MainActor
final class RecordingBorderOverlay {
    /// 枠線の太さ [pt]
    private let borderLineWidth: CGFloat = 3

    private var panel: NSPanel?

    var isVisible: Bool { panel != nil }

    /// 自パネルの NSWindow。ポップオーバーの自動開閉（Issue #18）で、閉じる
    /// 対象から赤枠を除外するために Recorder が参照する。
    var panelWindow: NSWindow? { panel }

    /// 指定範囲に枠を表示する。表示中なら位置と大きさだけを更新する（追従用）。
    /// - Parameter cgFrame: CG グローバル座標（原点=プライマリ画面の左上、y下向き）の矩形。
    func display(frameInCGCoordinates cgFrame: CGRect) {
        // NSPanel の frame は Cocoa 座標（原点=左下）なので反転変換してから渡す
        let cocoaFrame = CaptureTarget.cocoaFrame(fromCGFrame: cgFrame)
        if let panel {
            panel.setFrame(cocoaFrame, display: true)
            // 前面表示を再主張する（他のウィンドウに埋もれていた場合に備える、Issue #7）
            panel.orderFrontRegardless()
            return
        }

        let panel = NSPanel(
            contentRect: cocoaFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // 枠は操作の邪魔をしない: クリックは素通しし、キーウィンドウにもならない
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        // 通常ウィンドウより前面に出し続ける
        panel.level = .screenSaver
        // 全スペースとフルスクリーンに追随する
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // キャプチャ対象から外す（映り込み防止。上記の TODO も参照）
        panel.sharingType = .none
        // 枠ビューはパネルの contentRect と同サイズで作り、パネルのリサイズにも
        // autoresizing で追従させる（frame=.zero で作ると描画されないことがある、Issue #7）
        let borderView = BorderView(
            frame: NSRect(origin: .zero, size: cocoaFrame.size),
            lineWidth: borderLineWidth
        )
        borderView.autoresizingMask = [.width, .height]
        panel.contentView = borderView
        panel.orderFrontRegardless()
        self.panel = panel
    }

    /// 枠を消す。
    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

/// 枠線だけを描くビュー。内側には何も描かない（完全に透明）。
private final class BorderView: NSView {
    private let lineWidth: CGFloat

    init(frame: NSRect, lineWidth: CGFloat) {
        self.lineWidth = lineWidth
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) は使わない")
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // ストローク全体がビューの内側に収まるよう、線幅の半分だけ内側に寄せる。
        // 角丸は対象の見た目に合わせて控えめな固定値にする。
        let rect = bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        guard rect.width > 0, rect.height > 0 else { return }
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        path.lineWidth = lineWidth
        NSColor.red.setStroke()
        path.stroke()
    }
}
