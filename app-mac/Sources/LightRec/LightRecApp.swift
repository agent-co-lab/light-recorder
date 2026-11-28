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
                // 録画対象の選択（画面全体／特定ウィンドウ／特定アプリ）
                Picker("録画対象", selection: $recorder.targetSelection) {
                    Section("画面全体") {
                        ForEach(recorder.displayOptions, id: \.displayID) { display in
                            Text(display.listLabel)
                                .tag(CaptureTargetSelection.display(display.displayID))
                        }
                    }
                    Section("ウィンドウ") {
                        ForEach(recorder.windowOptions, id: \.windowID) { window in
                            Text(window.listLabel)
                                .tag(CaptureTargetSelection.window(window.windowID))
                        }
                    }
                    Section("アプリ") {
                        ForEach(recorder.applicationOptions, id: \.processID) { app in
                            Text(app.listLabel)
                                .tag(CaptureTargetSelection.application(
                                    bundleIdentifier: app.bundleIdentifier,
                                    processID: app.processID
                                ))
                        }
                    }
                }
                .pickerStyle(.menu)
                Button("対象リストを更新") {
                    recorder.refreshCaptureTargets()
                }
                .font(.caption)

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

            if let saved = recorder.lastSavedURL, recorder.phase == .idle {
                Text("保存先: \(saved.path)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if let finalize = recorder.lastFinalizeSeconds {
                Text(String(format: "確定時間: %.2f 秒", finalize))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if recorder.phase == .idle, recorder.lastSavedURL != nil {
                remuxSection
            }
            if let message = recorder.errorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button("エラー文をコピー") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message, forType: .string)
                }
                .font(.caption)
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

    /// 後変換（通常MP4へのリマックス）の状態表示と実行ボタン。
    /// 録画停止後に手動で実行する機能で、自動変換はしない（ADR-0003）。
    @ViewBuilder
    private var remuxSection: some View {
        switch recorder.remuxPhase {
        case .idle, .failed:
            Button("最後の録画を通常MP4に変換") {
                recorder.remuxLastRecordingToStandardMP4()
            }
            .font(.caption)
            if case .failed(let message) = recorder.remuxPhase {
                Text("変換に失敗しました: \(message)")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        case .running:
            VStack(alignment: .leading, spacing: 4) {
                Text("通常MP4へ変換中…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ProgressView(value: Double(recorder.remuxProgress))
            }
        case .completed(let outputURL):
            Text("変換先: \(outputURL.path)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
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

    private func openPrivacySettings(for pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}
