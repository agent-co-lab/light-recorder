import AppKit
import CoreImage
import CoreMedia
import Foundation
import ScreenCaptureKit

/// ポップオーバー表示中だけ流す、録画前の確認用ライブプレビュー（FR-19）。
///
/// 選択中の録画対象を低解像度・低fpsで映し、同じストリームで取るマイク音量を
/// 波形表示する。「録画ボタンを押す前に、録れる状態か自分の目と声で確かめる」
/// ためのもので、ファイルは一切書かない。
///
/// - 本番と同じ ScreenCaptureKit のストリーム（captureMicrophone を含む）で
///   取るため、「他アプリ（Teams 通話等）がマイクを使っていて SCK のマイクが
///   無音になる」といった問題も、録画前にここで見える（ADR-0013）。
/// - ポップオーバーが閉じる／録画が始まる／対象やマイクが変わるたびに止めて
///   作り直す。Recorder が開閉と状態遷移に合わせて start / stop を呼ぶ。
@MainActor
final class LivePreview: ObservableObject {
    enum MicState: Equatable {
        /// マイクを取っていない（許可なし、またはプレビュー停止中）
        case off
        /// 開始直後でサンプル待ち
        case waiting
        /// サンプルが届いている
        case receiving
        /// 開始から一定時間たってもサンプルが1つも届かない
        case noSamples
    }

    /// 最新のプレビュー画像（対象が映らない間は nil）
    @Published private(set) var image: NSImage?
    /// マイク音量の履歴（0.0〜1.0、古い→新しい）。波形表示用。
    @Published private(set) var micLevels: [Float] = Array(repeating: 0, count: LivePreview.historyCount)
    @Published private(set) var micState: MicState = .off
    /// プレビューを出せない理由（対象が見つからない等）。正常時は nil。
    @Published private(set) var message: String?

    /// 波形のバー数（約0.05秒に1本 → 約2.4秒分）
    static let historyCount = 48

    private var stream: PreviewStream?
    /// start / stop の世代。await をまたいで古い開始結果が新しい状態を壊さないための印。
    private var generation = 0

    /// プレビューを（再）開始する。すでに動いていれば止めてから作り直す。
    func start(selection: CaptureTargetSelection, microphoneDeviceID: String?, captureMicrophone: Bool) async {
        generation += 1
        let myGeneration = generation
        await stopStream()
        guard myGeneration == generation else { return }

        image = nil
        message = nil
        micLevels = Array(repeating: 0, count: Self.historyCount)
        micState = captureMicrophone ? .waiting : .off

        do {
            let content = try await CaptureEngine.fetchShareableContent()
            guard myGeneration == generation else { return }
            let target = try CaptureTargetResolver.resolve(selection, in: content)
            let ownApp = content.applications.first {
                $0.bundleIdentifier == Bundle.main.bundleIdentifier
            }

            let newStream = PreviewStream()
            newStream.onImage = { [weak self] cgImage in
                Task { @MainActor in
                    guard let self, self.generation == myGeneration else { return }
                    self.image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                }
            }
            newStream.onMicLevel = { [weak self] linearPeak in
                Task { @MainActor in
                    guard let self, self.generation == myGeneration else { return }
                    self.pushMicLevel(AudioLevel.meterLevel(linearPeak))
                }
            }
            newStream.onStopped = { [weak self] error in
                Task { @MainActor in
                    guard let self, self.generation == myGeneration else { return }
                    self.message = "プレビューが止まりました: \(error.localizedDescription)"
                }
            }
            try await newStream.start(
                target: target,
                ownApplication: ownApp,
                microphoneDeviceID: microphoneDeviceID,
                captureMicrophone: captureMicrophone
            )
            guard myGeneration == generation else {
                await newStream.stop()
                return
            }
            stream = newStream
            AppLog.log("[LightRec] live preview started mic=\(captureMicrophone)")

            if captureMicrophone {
                scheduleNoSamplesCheck(generation: myGeneration)
            }
        } catch CaptureError.targetUnavailable {
            guard myGeneration == generation else { return }
            message = "対象が見つかりません"
        } catch {
            guard myGeneration == generation else { return }
            message = "プレビューを開始できませんでした"
            AppLog.log("[LightRec] live preview start failed: \(error.localizedDescription)")
        }
    }

    /// プレビューを止める（ポップオーバーが閉じた／録画が始まる）。
    func stop() async {
        generation += 1
        await stopStream()
        image = nil
        message = nil
        micState = .off
        micLevels = Array(repeating: 0, count: Self.historyCount)
    }

    private func stopStream() async {
        let current = stream
        stream = nil
        guard let current else { return }
        await current.stop()
        // 実際にストリームを止めたときだけ出す（開閉の確認用。停止が完了してから出す）
        AppLog.log("[LightRec] live preview stopped")
    }

    private func pushMicLevel(_ level: Float) {
        micState = .receiving
        micLevels.removeFirst()
        micLevels.append(level)
    }

    /// 開始後しばらくマイクのサンプルが1つも来なければ、その旨を表示する。
    /// （Teams 通話中などで SCK のマイクが届かないケースを見える化する）
    private func scheduleNoSamplesCheck(generation expected: Int) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, self.generation == expected, self.micState == .waiting else { return }
            self.micState = .noSamples
            AppLog.log("[LightRec] live preview: マイクのサンプルが2.5秒間1つも届かない")
        }
    }
}

/// プレビュー専用の SCStream。映像は幅 640px 以下・5fps、音声はマイクのみ
/// （システム音声は取らない）。コールバックは各キューで画像化・音量集計だけして
/// 結果を渡す（保持・コピーはしない）。
private final class PreviewStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var onImage: (@Sendable (CGImage) -> Void)?
    /// 約0.05秒ごとの窓内ピーク（線形 0.0〜1.0）
    var onMicLevel: (@Sendable (Float) -> Void)?
    var onStopped: (@Sendable (Error) -> Void)?

    private static let maxWidth = 640
    private static let fps: Int32 = 5
    private static let meterWindowSeconds = 0.05

    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "jp.lightrec.preview.video")
    private let micQueue = DispatchQueue(label: "jp.lightrec.preview.mic")
    /// 画像化用の CIContext。生成コストと確保が大きく、プレビューを開閉するたびに
    /// 作り直すと閉じた後のメモリが増えたため、アプリ全体で1つを使い回す。
    private static let ciContext = CIContext()

    // micQueue 上でのみ触る
    private var windowPeak: Float = 0
    private var windowStart = CFAbsoluteTimeGetCurrent()

    func start(
        target: CaptureTarget,
        ownApplication: SCRunningApplication?,
        microphoneDeviceID: String?,
        captureMicrophone: Bool
    ) async throws {
        let filter = CaptureEngine.contentFilter(
            for: target, excludingApplications: ownApplication.map { [$0] } ?? []
        )

        let config = SCStreamConfiguration()
        let sourceWidth = max(2, target.pixelWidth)
        let sourceHeight = max(2, target.pixelHeight)
        let width = min(Self.maxWidth, sourceWidth)
        let height = Int((Double(width) * Double(sourceHeight) / Double(sourceWidth)).rounded())
        config.width = CaptureTarget.evenDimension(width)
        config.height = CaptureTarget.evenDimension(height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: Self.fps)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.showsCursor = true
        if case .window = target {
            config.ignoreGlobalClipSingleWindow = true
        }
        config.capturesAudio = false
        config.captureMicrophone = captureMicrophone
        if captureMicrophone, let microphoneDeviceID {
            config.microphoneCaptureDeviceID = microphoneDeviceID
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if captureMicrophone {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: micQueue)
        }
        self.stream = stream
        try await stream.startCapture()
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        switch outputType {
        case .screen:
            guard CaptureEngine.isCompleteFrame(sampleBuffer),
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            guard let cgImage = Self.ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
            onImage?(cgImage)
        case .microphone:
            let peak = AudioLevel.peak(of: sampleBuffer) ?? 0
            windowPeak = max(windowPeak, peak)
            let now = CFAbsoluteTimeGetCurrent()
            if now - windowStart >= Self.meterWindowSeconds {
                onMicLevel?(windowPeak)
                windowPeak = 0
                windowStart = now
            }
        default:
            return
        }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStopped?(error)
    }
}
