import AppKit
import SwiftUI

/// LightRec — メニューバー常駐型の最小 UI（SPEC.md §3 の App シェル）。
/// 開始/停止、経過時間、想定サイズ、権限案内、品質低下の表示だけを持つ。
@main
struct LightRecApp: App {
    @StateObject private var recorder = Recorder()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(recorder: recorder)
        } label: {
            Image(systemName: recorder.isRecording ? "record.circle.fill" : "record.circle")
                .foregroundStyle(recorder.isRecording ? .red : .primary)
        }
        .menuBarExtraStyle(.window)
    }
}

/// MenuBarExtra（.window スタイル）のポップオーバーを閉じるヘルパー（FR-17 / Issue #18）。
///
/// SwiftUI の MenuBarExtra には開閉を操作する公式 API がないため、NSApp.windows
/// からポップオーバー本体のパネルを特定して orderOut する。誤って他の
/// ウィンドウを閉じないよう、対象は次をすべて満たすものに限る:
/// - 表示中（isVisible）である
/// - NSPanel である（メニューバーのステータス項目ウィンドウ等は NSPanel ではない）
/// - 赤枠パネルではない（呼び出し側が実体を渡して同一性で除外する。赤枠は
///   level も .screenSaver のため、下の条件でも二重に除外される）
/// - level が .screenSaver ではない（赤枠と、.screenSaver に引き上げて表示
///   する変換確認ダイアログ＝NSAlert を守る）
///
/// SwiftUI 側の開閉状態管理とずれる可能性は実機で確認する（VERIFICATION.md）。
@MainActor
enum MenuBarPopover {
    /// 直近に close で閉じたポップオーバーのウィンドウ。reopen で前面に戻す。
    private static var lastClosed: [NSWindow] = []

    static func close(excluding excludedWindow: NSWindow?) {
        var closed: [NSWindow] = []
        for window in NSApp.windows where window.isVisible && window is NSPanel {
            if let excludedWindow, window === excludedWindow { continue }
            guard window.level != .screenSaver else { continue }
            window.orderOut(nil)
            closed.append(window)
        }
        if !closed.isEmpty { lastClosed = closed }
        AppLog.log("[LightRec] popover close: closed=\(closed.map { "\(type(of: $0))" })")
    }

    /// ポップオーバーが表示中か（close と同じ判定条件）。
    static func isShown(excluding excludedWindow: NSWindow?) -> Bool {
        NSApp.windows.contains { window in
            window.isVisible && window is NSPanel && window !== excludedWindow
                && window.level != .screenSaver
        }
    }

    /// ポップオーバーを再び開く（FR-18 の開閉連動、Issue #22）。
    ///
    /// 開く公式 API もないため、ステータス項目のボタン（NSStatusBarButton）を
    /// NSApp.windows のビュー階層から探して performClick する。performClick は
    /// トグル動作なので、誤って呼ぶと開いているポップオーバーを閉じてしまう。
    /// 安全条件:
    /// - 呼び出しは「こちらで閉じた」ことを把握している場合に限る
    ///   （Recorder の shouldReopenPopoverAfterPicker で管理する）
    /// - 候補がちょうど1つに特定できない場合は、誤爆を避けて何もしない
    ///   （AppLog へログだけ出す）
    static func reopen() {
        // 閉じたウィンドウを直接前面に戻す（performClick では MenuBarExtra が
        // 開かなかったため、実機ログを受けて方式を変更）
        if !lastClosed.isEmpty {
            for window in lastClosed {
                window.orderFrontRegardless()
                window.makeKey()
            }
            AppLog.log("[LightRec] popover reopen: ordered front \(lastClosed.count) window(s); panels=\(describePanels())")
            lastClosed = []
            return
        }
        let buttons = statusBarButtons()
        guard buttons.count == 1, let button = buttons.first else {
            AppLog.log("[LightRec] popover reopen skipped: NSStatusBarButton candidates = \(buttons.count)")
            return
        }
        button.performClick(nil)
        AppLog.log("[LightRec] popover reopen: performClick sent; panels=\(describePanels())")
    }

    /// 診断用: 表示中の NSPanel の一覧（クラス名・level）。
    static func describePanels() -> String {
        NSApp.windows.filter { $0.isVisible && $0 is NSPanel }
            .map { "\(type(of: $0))(level=\($0.level.rawValue))" }
            .joined(separator: ",")
    }

    /// 全ウィンドウのビュー階層を再帰探索し、NSStatusBarButton を集める。
    private static func statusBarButtons() -> [NSStatusBarButton] {
        var found: [NSStatusBarButton] = []
        func walk(_ view: NSView) {
            if let button = view as? NSStatusBarButton {
                found.append(button)
            }
            for subview in view.subviews {
                walk(subview)
            }
        }
        for window in NSApp.windows {
            if let contentView = window.contentView {
                walk(contentView)
            }
        }
        return found
    }
}

/// 録画対象のライブプレビュー画像（FR-19）。映像が来るまでは小さな案内を出す。
/// 横幅いっぱい・縦は対象の縦横比に合わせ、高さは上限で頭打ちにする。
private struct LivePreviewImageView: View {
    @ObservedObject var preview: LivePreview

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.black.opacity(0.85))
            if let image = preview.image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(preview.message ?? "プレビューを準備中…")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if preview.image != nil {
                Text("LIVE")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.red.opacity(0.85)))
                    .padding(6)
            }
        }
        .frame(height: 150)
        .frame(maxWidth: .infinity)
    }
}

/// マイク音量の波形（FR-19）。選択中のマイクに向かって話すと、音量に応じて
/// 波打つ。サンプルが届かない場合は、その旨を文字で出す（録ってからでは
/// 手遅れになる「マイクが入っていない」を録画前に気づけるようにする）。
private struct MicWaveformView: View {
    @ObservedObject var preview: LivePreview

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Canvas { context, size in
                let count = preview.micLevels.count
                guard count > 0 else { return }
                let step = size.width / CGFloat(count)
                for (index, level) in preview.micLevels.enumerated() {
                    let height = max(2, CGFloat(level) * size.height)
                    let rect = CGRect(
                        x: CGFloat(index) * step + 0.75,
                        y: (size.height - height) / 2,
                        width: max(1, step - 1.5),
                        height: height
                    )
                    let color: Color = level > 0.95 ? .orange : .green
                    context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
                }
            }
            .frame(height: 28)
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))

            switch preview.micState {
            case .off:
                EmptyView()
            case .waiting:
                caption("マイクを確認中…", color: .secondary)
            case .receiving:
                caption("話すと波形が動きます", color: .secondary)
            case .noSamples:
                caption("マイクの音声が届いていません（他のアプリがマイクを使用中、または別の入力に切り替わっている可能性）", color: .orange)
            }
        }
    }

    private func caption(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 自分が載っているウィンドウの可視状態（occlusionState の .visible）の変化を
/// 通知するだけの裏方ビュー。ポップオーバーの開閉検知（FR-19）に使う。
private struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: TrackingView, context: Context) {
        nsView.onChange = onChange
    }

    final class TrackingView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            guard let window else { return }
            // 初回の表示は onAppear が通知するため、ここでは変化だけを拾う
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                guard let window else { return }
                let visible = window.occlusionState.contains(.visible)
                MainActor.assumeIsolated { self?.onChange?(visible) }
            }
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
}

private struct MenuContentView: View {
    @ObservedObject var recorder: Recorder

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("LightRec — 軽量会議レコーダ")
                .font(.headline)

            permissionSection

            Divider()

            // 開始前表示（FR-08）: 想定サイズと録画可能時間
            Text(recorder.estimateText())
                .font(.caption)
                .foregroundStyle(.secondary)
                // 同上: 長い見積り文も見切れず折り返す
                .fixedSize(horizontal: false, vertical: true)

            if !recorder.isRecording {
                // 録画対象の選択（FR-18 / Issue #20）: 現在の選択をサムネイル付き
                // チップ行で示し、行全体のクリックで別パネルのピッカーを開く
                // （「変更」ボタンは置かない。テキスト Menu 方式は廃止）。
                // 一覧の最新化は、ポップオーバー表示時（このビューの onAppear）と
                // ピッカーを開くたびの再取得で行う（Issue #8 の方針を継承）。
                VStack(alignment: .leading, spacing: 4) {
                    Text("録画対象")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    // 録画される画面のライブ表示（FR-19）。ポップオーバーを開いている間だけ流れる。
                    LivePreviewImageView(preview: recorder.livePreview)
                    targetChip
                }

                // マイクの選択（FR-03）。モックの形に合わせ、「マイク」ラベル
                // の下に選択中のマイク名を示す全幅の行を置き、タップで選択
                // メニューを開く。行自体が選択の明示を兼ねるため、以前の
                // 「使用中のマイク: 〜」の別行は廃止した（Issue #22）。
                VStack(alignment: .leading, spacing: 4) {
                    Text("マイク")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    microphoneRow
                    // 話すと波打つマイク音量の波形（FR-19）
                    MicWaveformView(preview: recorder.livePreview)
                }
            }

            if recorder.isRecording {
                HStack {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text("録画中 \(formattedElapsed)")
                        .font(.body.monospacedDigit())
                }
                if recorder.droppedCount > 0 {
                    // FR-10: 品質低下は黙らず表示する
                    Text("品質低下: \(recorder.droppedCount) 件のフレーム/サンプルを落としました")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button {
                    recorder.stopRecording()
                } label: {
                    primaryRecordLabel(title: "停止", isStop: true)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(".", modifiers: .command)
            } else {
                Button {
                    recorder.startRecording()
                } label: {
                    primaryRecordLabel(title: "録画開始", isStop: false)
                }
                .buttonStyle(.plain)
                .disabled(!canStartRecording)
                .opacity(canStartRecording ? 1 : 0.5)
                .keyboardShortcut("r", modifiers: .command)
            }

            if recorder.phase == .stopping {
                Text("ファイルを確定しています…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if recorder.phase == .idle, recorder.lastSavedURL != nil {
                savedFileSection
            }
            if let finalize = recorder.lastFinalizeSeconds {
                Text(String(format: "確定時間: %.2f 秒", finalize))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let message = recorder.errorMessage {
                // エラー文も見切れないよう折り返し＋選択可にし、コピーを付ける（Issue #4）
                HStack(alignment: .top, spacing: 6) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Button("コピー") {
                        copyToPasteboard(message)
                    }
                    .font(.caption)
                }
            }

            Divider()

            Button("終了") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(12)
        .frame(width: 320)
        .onAppear {
            recorder.refreshPermissions()
            recorder.refreshCaptureTargets()
            recorder.popoverVisibilityChanged(true)
        }
        .onDisappear {
            recorder.popoverVisibilityChanged(false)
        }
        // ポップオーバーは orderOut で閉じ、orderFront で再表示する経路があり
        // （MenuBarPopover）、その開閉は onAppear / onDisappear に届かない。
        // ウィンドウの可視状態の変化で補う。
        .background(WindowVisibilityReader { visible in
            recorder.popoverVisibilityChanged(visible)
        })
    }

    /// 保存済みファイルと後変換（通常MP4へのリマックス）の表示（Issue #13）。
    /// ファイル名＋アイコンボタンの行形式に統合した。フルパスはコピーボタンで
    /// 取得する（#4 のフルパス表示はユーザー指示によりこの形式へ置き換え）。
    /// 後変換は録画停止後に手動で実行する機能で、自動変換はしない（ADR-0003）。
    @ViewBuilder
    private var savedFileSection: some View {
        if let saved = recorder.lastSavedURL {
            VStack(alignment: .leading, spacing: 4) {
                if !recorder.sourceDeleted {
                    fileRow(for: saved, remuxButton: showsRemuxButton)
                }
                switch recorder.remuxPhase {
                case .idle:
                    EmptyView()
                case .running:
                    // 変換中はアイコンの代わりに行の下へ進捗を出す
                    Text("通常MP4へ変換中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ProgressView(value: Double(recorder.remuxProgress))
                case .completed(let outputURL):
                    // 変換先ファイルも同じ形式の行で出す（変換アイコンは付けない）
                    fileRow(for: outputURL, remuxButton: false)
                case .failed(let message):
                    HStack(alignment: .top, spacing: 6) {
                        Text("変換に失敗しました: \(message)")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        Button("コピー") {
                            copyToPasteboard(message)
                        }
                        .font(.caption)
                    }
                }
            }
        }
    }

    /// 変換アイコンを出す状態か（未実行／失敗時のみ。変換中・変換済みでは出さない。
    /// 二重実行の防止自体は Recorder 側でも行っている）。
    private var showsRemuxButton: Bool {
        switch recorder.remuxPhase {
        case .idle, .failed: return true
        case .running, .completed: return false
        }
    }

    /// ファイル1件分の行: ファイル名＋コピー／Finder のアイコンボタン。
    /// remuxButton が true のときは通常MP4への変換アイコンも並べる。
    private func fileRow(for url: URL, remuxButton: Bool) -> some View {
        HStack(spacing: 8) {
            Text(url.lastPathComponent)
                .font(.caption)
                .textSelection(.enabled)
            iconButton("doc.on.doc", help: "パスをコピー") {
                copyToPasteboard(url.path)
            }
            iconButton("folder", help: "Finderで開く") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            if remuxButton {
                iconButton("arrow.triangle.2.circlepath", help: "通常MP4に変換") {
                    recorder.remuxLastRecordingToStandardMP4()
                }
            }
        }
    }

    /// アイコンだけの小さなボタン（ツールチップ付き）。
    private func iconButton(_ systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .help(help)
    }

    /// 録画対象のチップ行（FR-18）。構成要素はモック準拠:
    /// 左に小サムネイル、その右に2行テキスト（1行目: ウィンドウ名／ディスプレイ名／
    /// アプリ名、2行目: 「アプリ名 ・ 種別」）。「変更」ボタンは置かず、
    /// 行全体をボタンにしてクリックでピッカーを開く。
    private var targetChip: some View {
        Button {
            recorder.showTargetPicker()
        } label: {
            HStack(spacing: 10) {
                chipThumbnail
                VStack(alignment: .leading, spacing: 1) {
                    Text(recorder.targetChipTitle)
                        .lineLimit(1)
                    Text(recorder.targetChipSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(7)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// チップ行左の小サムネイル（56×36）。サムネイルが用意できない場合は
    /// アプリアイコン、それも無ければディスプレイのシンボルで代替する。
    @ViewBuilder
    private var chipThumbnail: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.secondary.opacity(0.15))
            if let thumbnail = recorder.targetChipThumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if let icon = recorder.targetChipIcon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: "display")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 56, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    /// マイク選択行（FR-03 / Issue #22）: 選択中のマイク名＋右端の chevron を
    /// 示す全幅の行で、タップで選択肢のメニューを開く。選択肢の中身
    /// （システム既定＋デバイス一覧）と ID 保持の仕組みは従来の Picker と同じ。
    private var microphoneRow: some View {
        Menu {
            ForEach(recorder.microphoneOptions) { option in
                Button {
                    recorder.selectedMicrophoneOptionID = option.id
                } label: {
                    if option.id == recorder.selectedMicrophoneOptionID {
                        Label(option.name, systemImage: "checkmark")
                    } else {
                        Text(option.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(selectedMicrophoneName)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
    }

    /// マイク行に出す、選択中の選択肢の名前（先頭の選択肢は「システム既定」）。
    private var selectedMicrophoneName: String {
        recorder.microphoneOptions
            .first { $0.id == recorder.selectedMicrophoneOptionID }?.name ?? "システム既定"
    }

    /// 録画開始ボタンが有効な状態か（従来の disabled 条件をそのまま使う）。
    private var canStartRecording: Bool {
        recorder.phase == .idle && recorder.screenAccessGranted && recorder.microphoneAccessGranted
    }

    /// 録画開始／停止ボタンのラベル（Issue #22）: モック準拠の全幅・大きめの
    /// 赤いプライマリボタン（白いドット＋ラベル、角丸8、高さは縦 padding で
    /// 確保）。停止はドットの代わりに白い四角を出す。
    private func primaryRecordLabel(title: String, isStop: Bool) -> some View {
        HStack(spacing: 7) {
            if isStop {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white)
                    .frame(width: 10, height: 10)
            } else {
                Circle()
                    .fill(Color.white)
                    .frame(width: 10, height: 10)
            }
            Text(title)
                .fontWeight(.semibold)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(red: 0.898, green: 0.282, blue: 0.302)))
        .foregroundStyle(.white)
        .contentShape(Rectangle())
    }

    /// 権限がない場合の案内（画面収録・マイク）。
    @ViewBuilder
    private var permissionSection: some View {
        if !recorder.screenAccessGranted {
            VStack(alignment: .leading, spacing: 4) {
                Text("画面収録の許可が必要です（相手の声の取得にもこの許可を使います）")
                    .font(.caption)
                HStack {
                    Button("許可ダイアログを出す") { recorder.requestScreenAccess() }
                    Button("システム設定を開く") { openPrivacySettings(for: "Privacy_ScreenCapture") }
                }
                .font(.caption)
            }
        }
        if !recorder.microphoneAccessGranted {
            VStack(alignment: .leading, spacing: 4) {
                Text("マイクの許可が必要です（あなたの声の録音に使います）")
                    .font(.caption)
                HStack {
                    Button("許可ダイアログを出す") { recorder.requestMicrophoneAccess() }
                    Button("システム設定を開く") { openPrivacySettings(for: "Privacy_Microphone") }
                }
                .font(.caption)
            }
        }
        // 注意の案内（SPEC.md §7.5）: システムのすべての音が入る
        Text("録画には通知音などシステムのすべての音が入ります。集中モードの利用がおすすめです。")
            .font(.caption2)
            .foregroundStyle(.secondary)
            // 幅固定のポップオーバーで見切れないよう、縦に伸ばして折り返す
            .fixedSize(horizontal: false, vertical: true)
    }

    private var formattedElapsed: String {
        let total = Int(recorder.elapsedSeconds)
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    private func openPrivacySettings(for pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}
