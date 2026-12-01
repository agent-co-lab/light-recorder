import AppKit
import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// マイクの選択肢（UI の Picker 用）。先頭は常に「システム既定」。
struct MicrophoneOption: Identifiable, Equatable {
    /// 「システム既定」選択肢の ID（実デバイスの uniqueID とは衝突しない値にする）
    static let systemDefaultID = "system-default"

    /// AVCaptureDevice.uniqueID。システム既定の選択肢では nil。
    let deviceID: String?
    let name: String

    var id: String { deviceID ?? Self.systemDefaultID }
}

/// 録画セッションの統括（状態・権限・UI への公開値）。
/// CaptureEngine → VideoEncoder → MovieWriter の配線と、開始/停止の手順を担う。
@MainActor
final class Recorder: ObservableObject {
    enum Phase {
        case idle
        case starting
        case recording
        case stopping
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    /// 品質低下の可視化（FR-10）: 落とした映像フレーム＋書き出しで捨てたサンプル
    @Published private(set) var droppedCount = 0
    @Published private(set) var lastSavedURL: URL?
    /// 停止→ファイル確定にかかった時間 [秒]（SPEC.md P4 の実測表示）
    @Published private(set) var lastFinalizeSeconds: TimeInterval?
    @Published var errorMessage: String?

    // 権限（UI の案内表示用）
    @Published private(set) var screenAccessGranted = false
    @Published private(set) var microphoneAccessGranted = false

    // MARK: 録画対象の選択

    /// 一覧（refreshCaptureTargets で取得したスナップショット。UI の Picker 用）
    @Published private(set) var displayOptions: [SCDisplay] = []
    @Published private(set) var windowOptions: [SCWindow] = []
    @Published private(set) var applicationOptions: [SCRunningApplication] = []
    /// 現在の選択（IDのみ保持。実体は開始時に再取得して解決する）
    @Published var targetSelection: CaptureTargetSelection = .display(0)

    // MARK: 対象ピッカーとチップ表示（FR-18）

    /// 対象ピッカーのウィンドウ管理（初回表示時に生成）。
    private var targetPickerController: TargetPickerWindowController?

    /// ポップオーバーのチップ行に出す、現在の選択のサムネイル。
    /// アプリ選択では nil（代わりに targetChipIcon を出す）。
    /// 一覧を取り直すたびに撮り直す（updateTargetOptions 経由）。
    @Published private(set) var targetChipThumbnail: NSImage?
    /// チップ行に出す、現在の選択のアプリアイコン（ウィンドウ／アプリ選択時）。
    @Published private(set) var targetChipIcon: NSImage?

    /// チップ行の1行目（タイトル）。一覧に見つからなければ種別の汎用文言。
    var targetChipTitle: String {
        switch targetSelection {
        case .display(let displayID):
            return displayOptions.first { $0.displayID == displayID }?.displayName ?? "ディスプレイ"
        case .window(let windowID):
            return windowOptions.first { $0.windowID == windowID }?.title ?? "ウィンドウ"
        case .application(let bundleIdentifier, let processID):
            return applicationOptions.first {
                $0.bundleIdentifier == bundleIdentifier && $0.processID == processID
            }?.applicationName ?? "アプリ"
        }
    }

    /// チップ行の2行目（アプリ名・種別）。モックの「ターミナル ・ ウィンドウ」形式。
    var targetChipSubtitle: String {
        switch targetSelection {
        case .display:
            return "画面全体"
        case .window(let windowID):
            let appName = windowOptions.first { $0.windowID == windowID }?
                .owningApplication?.applicationName
            return appName.map { "\($0) ・ ウィンドウ" } ?? "ウィンドウ"
        case .application:
            return "アプリ"
        }
    }

    /// ピッカーを開くときにこちらでポップオーバーを閉じたかどうか。
    /// ピッカーが閉じたらポップオーバーを再び開く開閉連動（Issue #22）は、
    /// このフラグが立っている場合に限って行う（再表示の performClick は
    /// トグル動作のため、開いているポップオーバーへ誤爆すると閉じてしまう）。
    private var shouldReopenPopoverAfterPicker = false

    /// 対象ピッカーを開く（開くたびに一覧とサムネイルを取り直す）。
    /// ピッカーがポップオーバーに被って見づらくなるため、開くときに
    /// ポップオーバーを閉じ、ピッカーが閉じたら再び開く（Issue #22）。
    func showTargetPicker() {
        if targetPickerController == nil {
            let controller = TargetPickerWindowController(recorder: self)
            controller.onPickerClosed = { [weak self] in
                self?.handleTargetPickerClosed()
            }
            targetPickerController = controller
        }
        targetPickerController?.show()
        // ピッカーは通常の NSWindow なので、MenuBarPopover.close（表示中の
        // NSPanel を対象に特定する）の対象にはならず誤って閉じられない
        MenuBarPopover.close(excluding: borderOverlay.panelWindow)
        shouldReopenPopoverAfterPicker = true
    }

    /// 対象ピッカーを閉じる（録画開始時に開いたままにしないため）。
    /// この経路ではポップオーバーを再表示しない（録画開始フローと競合
    /// させないため、先にフラグを落としてから閉じる）。
    func closeTargetPicker() {
        shouldReopenPopoverAfterPicker = false
        targetPickerController?.close()
    }

    /// ピッカーが閉じたとき（確定／キャンセル／×のすべて）にコントローラ
    /// から呼ばれる。こちらでポップオーバーを閉じた場合に限り再表示する。
    private func handleTargetPickerClosed() {
        AppLog.log("[LightRec] picker closed: shouldReopen=\(shouldReopenPopoverAfterPicker) phase=\(phase)")
        guard shouldReopenPopoverAfterPicker else { return }
        shouldReopenPopoverAfterPicker = false
        // ピッカーを閉じた直後はアクティベーションが切り替わる最中のため、
        // 少し待ってから開く。開けていなければ（orderOut 済みのポップオーバー
        // を SwiftUI が開いている扱いのままだとクリックが空振りする）、
        // もう一度だけ押し直す。
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            // 録画開始などで状況が変わっていたら開かない
            guard self.phase == .idle else { return }
            MenuBarPopover.reopen()
            try? await Task.sleep(nanoseconds: 300_000_000)
            AppLog.log("[LightRec] popover reopen check: shown=\(MenuBarPopover.isShown(excluding: self.borderOverlay.panelWindow)) panels=\(MenuBarPopover.describePanels())")
            if self.phase == .idle, !MenuBarPopover.isShown(excluding: self.borderOverlay.panelWindow) {
                MenuBarPopover.reopen()
            }
        }
    }

    // MARK: マイクの選択（FR-03）

    @Published private(set) var microphoneOptions: [MicrophoneOption] = [
        MicrophoneOption(deviceID: nil, name: "システム既定"),
    ]
    /// 選択中マイクの選択肢ID（MicrophoneOption.id）。既定は「システム既定」。
    /// 選択の明示はポップオーバーのマイク行自体が担う（FR-03 / Issue #22）。
    @Published var selectedMicrophoneOptionID: String = MicrophoneOption.systemDefaultID

    /// SCStreamConfiguration.microphoneCaptureDeviceID へ渡す値。
    /// 「システム既定」選択時は nil（＝SCK の既定動作に任せる）。
    var selectedMicrophoneDeviceID: String? {
        selectedMicrophoneOptionID == MicrophoneOption.systemDefaultID ? nil : selectedMicrophoneOptionID
    }

    // MARK: 後変換（通常MP4へのリマックス）

    enum RemuxPhase {
        case idle
        case running
        case completed(URL)
        case failed(String)
    }

    @Published private(set) var remuxPhase: RemuxPhase = .idle
    /// 変換後に元の fMP4 を削除済みか（表示で元ファイルの行を隠すために使う）
    @Published private(set) var sourceDeleted = false
    @Published private(set) var remuxProgress: Float = 0

    private var remuxer: Remuxer?
    private var remuxTimer: Timer?

    private var engine: CaptureEngine?
    private var encoder: VideoEncoder?
    private var writer: MovieWriter?
    private var recordingStartedAt: Date?
    /// 現セッションで使っている画質係数の決定結果（Issue #31）。
    /// 開始時に1回だけ解決して保持し、確定ログで「使った係数」として出す。
    private var sessionVideoBitsPerPixel: Settings.ResolvedVideoBitsPerPixel?
    private var timer: Timer?
    private var encoderDroppedFrames = 0

    // 録画範囲の赤枠オーバーレイ（Issue #2）と、その追従タイマ
    private let borderOverlay = RecordingBorderOverlay()
    private var borderFollowTimer: Timer?

    var isRecording: Bool { phase == .recording }

    // MARK: ライブプレビュー（FR-19）

    /// ポップオーバー表示中だけ動く、録画対象の映像とマイク音量の確認表示。
    let livePreview = LivePreview()
    private var popoverVisible = false
    private var livePreviewWatchdog: Timer?
    private var cancellables = Set<AnyCancellable>()

    // 録画セッションの音声診断（停止時に AppLog へ1行ずつ出す）
    private var microphoneStats: AudioStreamStats?
    private var systemAudioStats: AudioStreamStats?

    init() {
        // 対象またはマイクの選択が変わったら、開いている間のプレビューを作り直す。
        // @Published は値の代入前に流れるため、Task へ逃がして代入後の値を読ませる。
        $targetSelection
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in Task { @MainActor in self?.syncLivePreview() } }
            .store(in: &cancellables)
        $selectedMicrophoneOptionID
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in Task { @MainActor in self?.syncLivePreview() } }
            .store(in: &cancellables)
    }

    /// ポップオーバーの表示／非表示が変わったとき（View 側から通知）。
    /// 同じ値の再通知は無視する（onAppear と可視状態の監視が両方来るため）。
    func popoverVisibilityChanged(_ visible: Bool) {
        guard visible != popoverVisible else { return }
        popoverVisible = visible
        AppLog.log("[LightRec] popover visibility changed: visible=\(visible)")
        if visible {
            refreshPermissions()
            // 通知が取りこぼされてもプレビューが出っぱなしにならないよう、
            // 表示中は定期的に実際の表示状態を確認する（orderOut で閉じる経路は
            // SwiftUI の onDisappear に届かないため。保険）。
            livePreviewWatchdog?.invalidate()
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.popoverVisible else { return }
                    if !MenuBarPopover.isShown(excluding: self.borderOverlay.panelWindow) {
                        self.popoverVisibilityChanged(false)
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            livePreviewWatchdog = timer
        } else {
            livePreviewWatchdog?.invalidate()
            livePreviewWatchdog = nil
        }
        syncLivePreview()
    }

    /// 今の状態（表示中・待機中・画面収録の許可あり）に合わせてプレビューを
    /// 開始／再開／停止する。録画中・開始処理中・停止処理中は動かさない
    /// （本番のストリームと競合させない）。
    private func syncLivePreview() {
        guard popoverVisible, phase == .idle, screenAccessGranted else {
            Task { await livePreview.stop() }
            return
        }
        let selection = targetSelection
        let microphoneDeviceID = selectedMicrophoneDeviceID
        let captureMicrophone = microphoneAccessGranted
        Task {
            await livePreview.start(
                selection: selection,
                microphoneDeviceID: microphoneDeviceID,
                captureMicrophone: captureMicrophone
            )
        }
    }

    // MARK: 権限

    func refreshPermissions() {
        screenAccessGranted = CGPreflightScreenCaptureAccess()
        microphoneAccessGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        refreshMicrophoneOptions()
    }

    // MARK: 録画対象・マイクの一覧

    /// SCShareableContent を取得し、録画対象の一覧を更新する。
    /// 選択中だった対象が一覧から消えていたら、先頭ディスプレイへ戻す
    /// （これは一覧表示上の選択の付け替えであり、録画開始時の解決ではない。
    /// 開始時に消えていた場合はフォールバックせずエラーにする）。
    func refreshCaptureTargets() {
        Task {
            do {
                let content = try await CaptureEngine.fetchShareableContent()
                updateTargetOptions(from: content)
            } catch {
                // 画面収録の許可がない等。一覧は空のままにし、案内表示に任せる
                displayOptions = []
                windowOptions = []
                applicationOptions = []
                targetChipThumbnail = nil
                targetChipIcon = nil
            }
        }
    }

    /// 取得済みの SCShareableContent で一覧スナップショットを更新する。
    /// 対象ピッカー（FR-18）が自分の取得結果をこちらへも反映するために使う
    /// （二重取得を避け、ピッカーとポップオーバーで一覧を一致させる）。
    /// あわせてチップ行のサムネイル／アイコンも撮り直す。
    func updateTargetOptions(from content: SCShareableContent) {
        displayOptions = content.displays
        windowOptions = CaptureTargetCatalog.usableWindows(from: content)
        applicationOptions = CaptureTargetCatalog.usableApplications(from: content)
        targetSelection = validatedSelection()
        refreshTargetChip(from: content)
    }

    /// チップ行のサムネイルとアイコンを、現在の選択に合わせて取り直す。
    /// サムネイル撮影は非同期に行い、届いたら差し替える（失敗時は nil のまま
    /// プレースホルダ表示になる）。
    private func refreshTargetChip(from content: SCShareableContent) {
        switch targetSelection {
        case .window(let windowID):
            targetChipIcon = content.windows.first { $0.windowID == windowID }?
                .owningApplication.flatMap { AppIconProvider.icon(forProcessID: $0.processID) }
        case .application(_, let processID):
            targetChipIcon = AppIconProvider.icon(forProcessID: processID)
        case .display:
            targetChipIcon = nil
        }
        let selection = targetSelection
        Task {
            targetChipThumbnail = await TargetThumbnail.capture(
                for: selection, in: content, maxWidth: Settings.chipThumbnailMaxWidth
            )
        }
    }

    private func validatedSelection() -> CaptureTargetSelection {
        switch targetSelection {
        case .display(let displayID):
            if displayOptions.contains(where: { $0.displayID == displayID }) { return targetSelection }
        case .window(let windowID):
            if windowOptions.contains(where: { $0.windowID == windowID }) { return targetSelection }
        case .application(let bundleIdentifier, let processID):
            if applicationOptions.contains(where: {
                $0.bundleIdentifier == bundleIdentifier && $0.processID == processID
            }) { return targetSelection }
        }
        if let first = displayOptions.first {
            return .display(first.displayID)
        }
        return targetSelection
    }

    /// 音声入力デバイスを列挙し直し、マイクの選択肢を更新する（FR-03）。
    /// TODO(実機確認): DiscoverySession の deviceTypes に .microphone / .external を
    /// 指定した列挙で、内蔵マイク・イヤホン・USBマイクがすべて拾えるかは実機未確認。
    /// 拾えない種類があれば deviceTypes の指定を見直すこと。
    private func refreshMicrophoneOptions() {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        var options = [MicrophoneOption(deviceID: nil, name: "システム既定")]
        options += session.devices
            .sorted { $0.localizedName < $1.localizedName }
            .map { MicrophoneOption(deviceID: $0.uniqueID, name: $0.localizedName) }
        microphoneOptions = options
        // 選択中デバイスが抜かれていたら「システム既定」へ戻す
        if let deviceID = selectedMicrophoneDeviceID,
           !session.devices.contains(where: { $0.uniqueID == deviceID }) {
            selectedMicrophoneOptionID = MicrophoneOption.systemDefaultID
        }
    }

    /// 画面収録の許可ダイアログを出す（許可済みなら何も起きない）。
    /// 実際の付与は「システム設定 > プライバシーとセキュリティ」で行う。
    func requestScreenAccess() {
        _ = CGRequestScreenCaptureAccess()
        refreshPermissions()
    }

    func requestMicrophoneAccess() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
            }
        }
    }

    // MARK: 開始前表示（FR-08）

    /// 想定ファイルサイズと録画可能時間の表示文。
    /// 見積りは SPEC.md §6 の実測ベース（Settings.estimatedTotalBitRateBps）。
    func estimateText() -> String {
        let twoHours = Settings.estimatedFileBytes(seconds: 2 * 3600)
        let sizeText = ByteCountFormatter.string(fromByteCount: twoHours, countStyle: .file)
        if let free = freeDiskBytes() {
            let recordableHours = Double(free) / (Double(Settings.estimatedTotalBitRateBps) / 8.0) / 3600.0
            return "2時間の想定サイズ: 約\(sizeText) / 空き容量で約\(String(format: "%.0f", recordableHours))時間録画可能"
        }
        return "2時間の想定サイズ: 約\(sizeText)"
    }

    private func freeDiskBytes() -> Int64? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let capacity = values.volumeAvailableCapacityForImportantUsage else {
            return nil
        }
        return capacity
    }

    // MARK: 録画開始/停止

    func startRecording() {
        guard phase == .idle else { return }
        // 対象ピッカーが開いたまま録画が始まらないようにする（FR-18）
        closeTargetPicker()
        phase = .starting
        errorMessage = nil
        lastFinalizeSeconds = nil
        droppedCount = 0
        encoderDroppedFrames = 0
        remuxPhase = .idle
        sourceDeleted = false
        remuxProgress = 0

        // 開始時点の選択を控える（解決は最新の SCShareableContent に対して行う）
        let selection = targetSelection
        let microphoneDeviceID = selectedMicrophoneDeviceID

        // [self] を明示する（内側のコールバックの [weak self] とキャプチャの
        // 強さを揃え、ImplicitStrongCapture 警告を出さないため）
        Task { [self] in
            // ライブプレビューの SCStream を先に止める（本番のストリームと並走させない）
            await livePreview.stop()
            do {
                let engine = CaptureEngine()
                // 対象は開始時に再取得して解決する。選択したウィンドウ/アプリが
                // 消えていたら CaptureError.targetUnavailable になり、エラー表示で
                // 終わる（黙って全画面で録り始めることはしない）。
                let content = try await CaptureEngine.fetchShareableContent()
                let target = try CaptureTargetResolver.resolve(selection, in: content)
                // 寸法決定の計装（Issue #17）: 決定寸法とその内訳を1回だけ出す
                AppLog.log(target.dimensionLogLine)

                // 画質係数の決定（Issue #31）: セッション開始時に1回だけ
                // 解決し、エンコーダへ明示的に渡す。UserDefaults の実験用
                // 上書きがあればそれを使い、異常値なら既定へフォールバック
                // した旨もログに残す（録り比べ時に条件を取り違えないため）。
                let bpp = Settings.resolveVideoBitsPerPixel()
                self.sessionVideoBitsPerPixel = bpp
                if bpp.source == .invalidOverrideFallback {
                    AppLog.log("[LightRec] video bpp override invalid raw=\(bpp.rawOverride ?? .nan) -> fallback to default \(Settings.videoBitsPerPixel)")
                }
                let averageBitRateBps = Settings.videoAverageBitRateBps(
                    width: target.pixelWidth, height: target.pixelHeight, bitsPerPixel: bpp.value
                )
                AppLog.log("[LightRec] video bpp=\(bpp.value) source=\(bpp.sourceLabel) avgBitRate=\(String(format: "%.2f", Double(averageBitRateBps) / 1_000_000))Mbps")

                let outputURL = try Self.makeOutputURL()
                let writer = try MovieWriter(outputURL: outputURL, videoWidth: target.pixelWidth, videoHeight: target.pixelHeight)
                let encoder = try VideoEncoder(width: target.pixelWidth, height: target.pixelHeight, bitsPerPixel: bpp.value)

                // 配線: SCK →（映像）VT → Writer /（音声）Writer
                encoder.onEncodedSample = { [weak writer] sample in
                    writer?.appendVideo(sample)
                }
                encoder.onFrameDropped = { [weak self] in
                    // VT 内部キューからのコールバック。計数は次のタイマ更新で UI に反映する
                    Task { @MainActor in
                        self?.encoderDroppedFrames += 1
                    }
                }
                engine.onVideoFrame = { [weak encoder] sample in
                    guard let encoder,
                          let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { return }
                    // ★ ゼロコピー（ADR-0002）: CVPixelBuffer の参照をそのまま渡すだけ。
                    // ピクセルのコピーはここでも、それ以降の自前コードでも行わない。
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                    let duration = CMSampleBufferGetDuration(sample)
                    encoder.encode(pixelBuffer: pixelBuffer, presentationTimeStamp: pts, duration: duration)
                }
                // 音声の診断統計（サンプル数・ピーク・形式変化。停止時に AppLog へ出す）。
                // 計算はピークの最大値走査だけで、確保・コピーはしない。
                let microphoneStats = AudioStreamStats()
                let systemAudioStats = AudioStreamStats()
                self.microphoneStats = microphoneStats
                self.systemAudioStats = systemAudioStats
                engine.onSystemAudio = { [weak writer] sample in
                    systemAudioStats.record(sample)
                    writer?.appendSystemAudio(sample)
                }
                engine.onMicrophone = { [weak writer] sample in
                    microphoneStats.record(sample)
                    writer?.appendMicrophone(sample)
                }
                engine.onError = { [weak self] error in
                    Task { @MainActor in
                        self?.errorMessage = "キャプチャが停止しました: \(error.localizedDescription)"
                        self?.stopRecording()
                    }
                }

                self.engine = engine
                self.encoder = encoder
                self.writer = writer
                self.lastSavedURL = outputURL

                try await engine.start(target: target, microphoneDeviceID: microphoneDeviceID)

                recordingStartedAt = Date()
                elapsedSeconds = 0
                phase = .recording
                startTimer()
                // 赤枠オーバーレイ（Issue #2）: 開始成功直後に表示し、追従を始める
                showBorderOverlay(for: target, in: content)
                startBorderFollowTimer(selection: selection)
                // ポップオーバーを閉じる（FR-17）: 開始に成功したら操作パネルは
                // 不要になるため、開いたままにしない。赤枠は除外して守る。
                MenuBarPopover.close(excluding: borderOverlay.panelWindow)
            } catch CaptureError.targetUnavailable {
                hideBorderOverlay()
                phase = .idle
                errorMessage = "選択した録画対象が見つかりませんでした（ウィンドウが閉じられた、またはアプリが終了した可能性があります）。対象を選び直してください。"
                refreshCaptureTargets()
                syncLivePreview()
            } catch {
                hideBorderOverlay()
                phase = .idle
                // SCShareableContent の取得失敗は、ほぼ画面収録の許可不足
                errorMessage = "開始できませんでした。画面収録の許可を確認してください。（\(error.localizedDescription)）"
                refreshPermissions()
                syncLivePreview()
            }
        }
    }

    func stopRecording() {
        guard phase == .recording || phase == .starting else { return }
        phase = .stopping
        hideBorderOverlay()
        timer?.invalidate()
        timer = nil
        let finalizeStartedAt = Date()
        // 録画時間は停止要求の時点までとする（確定処理の時間を含めない）。
        // 確定ログ（Issue #31）の実平均ビットレート算出に使う。
        let recordedSeconds = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? elapsedSeconds

        let engine = self.engine
        let encoder = self.encoder
        let writer = self.writer
        let microphoneStats = self.microphoneStats
        let systemAudioStats = self.systemAudioStats
        self.engine = nil
        self.encoder = nil
        self.writer = nil
        self.microphoneStats = nil
        self.systemAudioStats = nil

        // [self] を明示する（writer.finish の [weak self] とキャプチャの
        // 強さを揃え、ImplicitStrongCapture 警告を出さないため）
        Task { [self] in
            await engine?.stop()
            encoder?.finish()
            writer?.finish { [weak self] in
                let finalize = Date().timeIntervalSince(finalizeStartedAt)
                Task { @MainActor in
                    guard let self else { return }
                    // 音声の診断ログ: マイクだけ録れなかった等の事後調査用。
                    // 値が揃うのは engine 停止後の確定時点なのでここで出す。
                    if let microphoneStats {
                        AppLog.log(microphoneStats.summary(name: "mic"))
                    }
                    if let systemAudioStats {
                        AppLog.log(systemAudioStats.summary(name: "system"))
                    }
                    if let writer {
                        AppLog.log(writer.diagnosticsSummary())
                    }
                    self.lastFinalizeSeconds = finalize
                    if let error = writer?.error {
                        self.errorMessage = "書き出しでエラーが発生しました: \(error.localizedDescription)"
                    }
                    self.phase = .idle
                    // ポップオーバーが開いたままなら閉じてからダイアログを出す
                    // （FR-17）。終了時に新たに開く挙動は入れない。
                    MenuBarPopover.close(excluding: self.borderOverlay.panelWindow)
                    // 変換確認ダイアログ（Issue #3）はファイル確定が終わってから
                    // 出す（確定処理＝P4 をダイアログで妨げない）。書き出しエラーが
                    // あった場合は変換対象として扱わず、ダイアログも出さない。
                    if writer?.error == nil, let savedURL = self.lastSavedURL {
                        // 確定ログ（Issue #31）: 画質係数の実測比較のため、
                        // ファイルサイズ・録画時間・実平均ビットレート・
                        // 使った係数を1行で出す（3条件分をそのままコピー
                        // して並べられる形にする）
                        let fileBytes = Int64((try? savedURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                        if let bpp = self.sessionVideoBitsPerPixel, fileBytes > 0, recordedSeconds > 0 {
                            let avgMbps = Double(fileBytes) * 8 / recordedSeconds / 1_000_000
                            AppLog.log("[LightRec] recorded bpp=\(bpp.value) source=\(bpp.sourceLabel) size=\(fileBytes)bytes (\(String(format: "%.2f", Double(fileBytes) / 1_000_000))MB) duration=\(String(format: "%.1f", recordedSeconds))s avgBitRate=\(String(format: "%.2f", avgMbps))Mbps file=\(savedURL.lastPathComponent)")
                        }
                        self.promptRemuxAfterRecording(savedURL: savedURL)
                    }
                }
            }
        }
    }

    // MARK: 後変換（通常MP4へのリマックス）

    /// 最後に保存した録画を通常MP4へ変換する（手動実行のみ、自動変換はしない）。
    /// 録画中・変換中は実行できない（二重実行防止）。
    func remuxLastRecordingToStandardMP4() {
        guard phase == .idle, let source = lastSavedURL else { return }
        if case .running = remuxPhase { return }

        let remuxer = Remuxer()
        self.remuxer = remuxer
        remuxPhase = .running
        remuxProgress = 0

        remuxTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self, weak remuxer] _ in
            Task { @MainActor in
                guard let self, let remuxer else { return }
                self.remuxProgress = remuxer.progress
            }
        }

        Task {
            do {
                let output = try await remuxer.export(source: source)
                remuxProgress = 1
                remuxPhase = .completed(output)
                remuxTimer?.invalidate()
                remuxTimer = nil
                self.remuxer = nil
                promptDeleteSource(source, convertedTo: output)
                return
            } catch {
                remuxPhase = .failed(error.localizedDescription)
            }
            remuxTimer?.invalidate()
            remuxTimer = nil
            self.remuxer = nil
        }
    }

    // MARK: 録画範囲の赤枠オーバーレイ（Issue #2）

    private func showBorderOverlay(for target: CaptureTarget, in content: SCShareableContent) {
        if let frame = target.frameInCGCoordinates(in: content) {
            borderOverlay.display(frameInCGCoordinates: frame)
        }
    }

    /// 録画中、対象の移動・リサイズに枠を追従させる。
    /// コンテンツを再取得して選択を再解決し直す。再取得・再解決・frame 取得に
    /// 失敗しても枠は消さない（Issue #7: 過渡的な失敗で枠が消えたままになる
    /// 問題への対策。最後に表示できた位置を保持し、成功したときだけ更新する）。
    /// 枠を消すのは録画停止・開始失敗のときだけ（hideBorderOverlay 経由）。
    /// 録画自体の異常検知はストリーム側の onError に任せ、ここでは録画を止めない。
    private func startBorderFollowTimer(selection: CaptureTargetSelection) {
        borderFollowTimer?.invalidate()
        // async 文脈から scheduledTimer を作ると登録先 RunLoop が不確定になり
        // 発火しないことがあるため、メイン RunLoop へ明示的に登録する（Issue #7）
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .recording else { return }
                guard let content = try? await CaptureEngine.fetchShareableContent(),
                      let target = try? CaptureTargetResolver.resolve(selection, in: content),
                      let frame = target.frameInCGCoordinates(in: content) else {
                    // 失敗時は枠を消さず、最後に表示できた位置のまま保持する
                    return
                }
                // await の間に録画が停止していたら描画しない。停止処理の
                // hideBorderOverlay の後に display すると枠が再生成され、
                // 誰も消さずに残り続ける（停止との競合）。
                guard self.phase == .recording else { return }
                self.borderOverlay.display(frameInCGCoordinates: frame)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        borderFollowTimer = timer
    }

    private func hideBorderOverlay() {
        borderFollowTimer?.invalidate()
        borderFollowTimer = nil
        borderOverlay.hide()
    }

    // MARK: 変換後の元ファイル削除確認

    /// 変換完了後に、元の fMP4 を削除するか確認する。OK なら削除し、
    /// ロック等で削除できなければその旨をダイアログで知らせる（元ファイルは残る）。
    private func promptDeleteSource(_ source: URL, convertedTo output: URL) {
        let alert = NSAlert()
        alert.messageText = "元のファイルを削除しますか？"
        alert.informativeText = "変換が完了しました（\(output.lastPathComponent)）。元の録画ファイル \(source.lastPathComponent) を削除します。"
        alert.addButton(withTitle: "削除する")
        alert.addButton(withTitle: "残す")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.level = .screenSaver
        alert.window.orderFrontRegardless()
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            // ロック（uchg）されたファイルは削除できない。原因を明示するため先に確認する
            if (try? source.resourceValues(forKeys: [.isUserImmutableKey]))?.isUserImmutable == true {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.removeItem(at: source)
            sourceDeleted = true
        } catch {
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = "元のファイルを削除できませんでした"
            failure.informativeText = "\(source.lastPathComponent) はロックされているか、削除する権限がない可能性があります。元のファイルはそのまま残っています。\n（\(error.localizedDescription)）"
            failure.addButton(withTitle: "OK")
            failure.window.level = .screenSaver
            failure.window.orderFrontRegardless()
            failure.runModal()
        }
    }

    // MARK: 録画完了時の変換確認ダイアログ（Issue #3）

    /// 録画完了直後に「通常MP4へ変換するか」を推定時間つきで確認する。
    /// 呼ばれるのはファイル確定後（phase == .idle）であり、確定処理（SPEC.md
    /// P4）の完了を待たせることはない。「変換する」を選んだ場合だけ既存の
    /// 手動変換と同じ経路を実行する（自動変換ではない）。
    private func promptRemuxAfterRecording(savedURL: URL) {
        let fileBytes = Int64((try? savedURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        let sizeText = ByteCountFormatter.string(fromByteCount: fileBytes, countStyle: .file)
        let estimateText = Settings.formatRemuxEstimate(Settings.estimatedRemuxSeconds(fileBytes: fileBytes))

        let alert = NSAlert()
        alert.messageText = "録画を通常MP4に変換しますか？"
        alert.informativeText = "ファイルサイズは \(sizeText) です。このまま変換すると\(estimateText)かかります。"
        alert.addButton(withTitle: "変換する")
        alert.addButton(withTitle: "しない")
        // LSUIElement（メニューバー常駐）アプリでは、前面に出さないと
        // ダイアログが他のウィンドウの陰に埋もれる
        NSApp.activate(ignoringOtherApps: true)
        // 停止ボタンを押したポップオーバー（MenuBarExtra）が開いたままだと
        // そのウィンドウがダイアログの上に被る（Issue #11）。アラートの
        // ウィンドウレベルをポップオーバーより上へ引き上げてから表示する
        alert.window.level = .screenSaver
        alert.window.orderFrontRegardless()
        if alert.runModal() == .alertFirstButtonReturn {
            remuxLastRecordingToStandardMP4()
        }
    }

    // MARK: 内部

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let startedAt = self.recordingStartedAt else { return }
                self.elapsedSeconds = Date().timeIntervalSince(startedAt)
                // ドロップ件数の合算（FR-10）。Writer 側のカウンタは直列キュー内で
                // 更新されるため、ここでの読みは近似でよい（表示専用）。
                let writerDrops = (self.writer?.droppedVideoSamples ?? 0) + (self.writer?.droppedAudioSamples ?? 0)
                self.droppedCount = self.encoderDroppedFrames + writerDrops
            }
        }
    }

    /// 保存先とファイル名。
    /// TODO(D5): 保存先・命名規則は未決（SPEC.md §11）。暫定で
    /// ~/Movies/LightRec/lightrec-YYYYMMDD-HHmmss.mp4 とする。
    private static func makeOutputURL() throws -> URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        let dir = movies.appendingPathComponent("LightRec", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "lightrec-\(formatter.string(from: Date())).mp4"
        return dir.appendingPathComponent(name)
    }
}
