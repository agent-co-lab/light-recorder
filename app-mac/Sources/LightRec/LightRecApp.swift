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
    static func close(excluding excludedWindow: NSWindow?) {
        for window in NSApp.windows where window.isVisible && window is NSPanel {
            if let excludedWindow, window === excludedWindow { continue }
            guard window.level != .screenSaver else { continue }
            window.orderOut(nil)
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

            if !recorder.isRecording {
                // 録画対象の選択（画面全体／特定ウィンドウ／特定アプリ）。
                // マイクの Picker と形を揃え、ラベルはコントロールの外に置き、
                // Menu ボタン側には現在の選択名だけを出す（Issue #13）。
                // Menu は開くたびに中身が再構築されるため、中身の onAppear で
                // 一覧を取り直し「選択肢を開くたびに最新化」する（Issue #8）。
                // 手動の「対象リストを更新」ボタンは #8 の実機確認を受けて廃止。
                HStack {
                    Text("録画対象")
                    Menu {
                        targetMenuItems
                    } label: {
                        Text(targetSelectionLabel)
                    }
                }

                // マイクの選択（FR-03）。先頭は「システム既定」
                Picker("マイク", selection: $recorder.selectedMicrophoneOptionID) {
                    ForEach(recorder.microphoneOptions) { option in
                        Text(option.name).tag(option.id)
                    }
                }
                .pickerStyle(.menu)
            }

            // FR-03: 掴むマイクの明示
            Text("使用中のマイク: \(recorder.currentMicrophoneName)")
                .font(.caption)
                .foregroundStyle(.secondary)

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
                Button("停止") {
                    recorder.stopRecording()
                }
                .keyboardShortcut(".", modifiers: .command)
            } else {
                Button("録画開始") {
                    recorder.startRecording()
                }
                .disabled(recorder.phase != .idle || !recorder.screenAccessGranted || !recorder.microphoneAccessGranted)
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
        }
    }

    /// 保存済みファイルと後変換（通常MP4へのリマックス）の表示（Issue #13）。
    /// ファイル名＋アイコンボタンの行形式に統合した。フルパスはコピーボタンで
    /// 取得する（#4 のフルパス表示はユーザー指示によりこの形式へ置き換え）。
    /// 後変換は録画停止後に手動で実行する機能で、自動変換はしない（ADR-0003）。
    @ViewBuilder
    private var savedFileSection: some View {
        if let saved = recorder.lastSavedURL {
            VStack(alignment: .leading, spacing: 4) {
                fileRow(for: saved, remuxButton: showsRemuxButton)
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

    /// 録画対象メニューの中身（Issue #8）。Menu の中身は開くたびに再構築される
    /// ため、ここの onAppear で一覧を取り直すと「選択肢を開くたびに最新化」になる。
    /// 現在の選択にはチェックを付ける。
    @ViewBuilder
    private var targetMenuItems: some View {
        Group {
            Section("画面全体") {
                ForEach(recorder.displayOptions, id: \.displayID) { display in
                    Button {
                        recorder.targetSelection = .display(display.displayID)
                    } label: {
                        if case .display(let selectedID) = recorder.targetSelection,
                           selectedID == display.displayID {
                            Label(display.listLabel, systemImage: "checkmark")
                        } else {
                            Text(display.listLabel)
                        }
                    }
                }
            }
            Section("ウィンドウ") {
                ForEach(recorder.windowOptions, id: \.windowID) { window in
                    Button {
                        recorder.targetSelection = .window(window.windowID)
                    } label: {
                        if case .window(let selectedID) = recorder.targetSelection,
                           selectedID == window.windowID {
                            Label(window.listLabel, systemImage: "checkmark")
                        } else {
                            Text(window.listLabel)
                        }
                    }
                }
            }
            Section("アプリ") {
                ForEach(recorder.applicationOptions, id: \.processID) { app in
                    Button {
                        recorder.targetSelection = .application(
                            bundleIdentifier: app.bundleIdentifier,
                            processID: app.processID
                        )
                    } label: {
                        if case .application(let selectedBundleID, let selectedPID) = recorder.targetSelection,
                           selectedBundleID == app.bundleIdentifier, selectedPID == app.processID {
                            Label(app.listLabel, systemImage: "checkmark")
                        } else {
                            Text(app.listLabel)
                        }
                    }
                }
            }
        }
        .onAppear { recorder.refreshCaptureTargets() }
    }

    /// 対象メニューのラベルに出す現在の選択名。一覧に見つからなければ汎用文言。
    private var targetSelectionLabel: String {
        switch recorder.targetSelection {
        case .display(let displayID):
            return recorder.displayOptions.first { $0.displayID == displayID }?.listLabel ?? "対象を選択"
        case .window(let windowID):
            return recorder.windowOptions.first { $0.windowID == windowID }?.listLabel ?? "対象を選択"
        case .application(let bundleIdentifier, let processID):
            return recorder.applicationOptions.first {
                $0.bundleIdentifier == bundleIdentifier && $0.processID == processID
            }?.listLabel ?? "対象を選択"
        }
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
