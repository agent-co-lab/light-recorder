import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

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

    /// 掴んでいる（予定の）マイク名。FR-03: 黙って別のマイクを掴む事故を防ぐため表示する。
    /// SCK 側のデバイス指定は未実装（CaptureEngine の TODO 参照）のため、現状は
    /// 「システム既定の入力」の表示のみ。
    @Published private(set) var currentMicrophoneName: String = "不明"

    private var engine: CaptureEngine?
    private var encoder: VideoEncoder?
    private var writer: MovieWriter?
    private var recordingStartedAt: Date?
    private var timer: Timer?
    private var encoderDroppedFrames = 0

    var isRecording: Bool { phase == .recording }

    // MARK: 権限

    func refreshPermissions() {
        screenAccessGranted = CGPreflightScreenCaptureAccess()
        microphoneAccessGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        currentMicrophoneName = AVCaptureDevice.default(for: .audio)?.localizedName ?? "システム既定"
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
        phase = .starting
        errorMessage = nil
        lastFinalizeSeconds = nil
        droppedCount = 0
        encoderDroppedFrames = 0

        Task {
            do {
                let engine = CaptureEngine()
                let (_, display) = try await engine.fetchMainDisplay()

                let outputURL = try Self.makeOutputURL()
                let writer = try MovieWriter(outputURL: outputURL)
                let encoder = try VideoEncoder(width: display.width, height: display.height)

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
                engine.onSystemAudio = { [weak writer] sample in
                    writer?.appendSystemAudio(sample)
                }
                engine.onMicrophone = { [weak writer] sample in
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

                try await engine.start(display: display)

                recordingStartedAt = Date()
                elapsedSeconds = 0
                phase = .recording
                startTimer()
            } catch {
                phase = .idle
                // SCShareableContent の取得失敗は、ほぼ画面収録の許可不足
                errorMessage = "開始できませんでした。画面収録の許可を確認してください。（\(error.localizedDescription)）"
                refreshPermissions()
            }
        }
    }

    func stopRecording() {
        guard phase == .recording || phase == .starting else { return }
        phase = .stopping
        timer?.invalidate()
        timer = nil
        let finalizeStartedAt = Date()

        let engine = self.engine
        let encoder = self.encoder
        let writer = self.writer
        self.engine = nil
        self.encoder = nil
        self.writer = nil

        Task {
            await engine?.stop()
            encoder?.finish()
            writer?.finish { [weak self] in
                let finalize = Date().timeIntervalSince(finalizeStartedAt)
                Task { @MainActor in
                    guard let self else { return }
                    self.lastFinalizeSeconds = finalize
                    if let error = writer?.error {
                        self.errorMessage = "書き出しでエラーが発生しました: \(error.localizedDescription)"
                    }
                    self.phase = .idle
                }
            }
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
