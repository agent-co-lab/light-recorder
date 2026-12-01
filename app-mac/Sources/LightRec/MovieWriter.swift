import AVFoundation
import CoreMedia
import Foundation

/// AVAssetWriter によるフラグメントMP4 の書き出し（ADR-0003 の Mac 実装）。
///
/// - movieFragmentInterval にフラグメント間隔を設定し、録画中からフラグメント単位で
///   ファイルが確定していく。停止時は finishWriting だけで、変換・コピーは発生しない。
/// - 映像は VideoToolbox でエンコード済みのサンプルをパススルー（outputSettings = nil）。
/// - 音声は SCK の PCM サンプルを AVAssetWriter に AAC へエンコードさせる。
/// - システム音声とマイクは **別トラック** で書く。
///   ※ D3（分離 vs ミックス）は未決のため、これは暫定の既定。ミックスに決まれば
///     書き出し前に合成する経路へ差し替える（SPEC.md §11）。
///
/// AVAssetWriter はスレッドセーフではないため、このクラスへの全アクセスを
/// 専用の直列キューに閉じ込める。append は参照渡しのみで軽いので単一キューで十分。
final class MovieWriter {
    /// input が受け付けずに捨てたサンプル数（映像・音声別。FR-10 の表示用）
    private(set) var droppedVideoSamples = 0
    private(set) var droppedAudioSamples = 0
    /// セッション開始（最初のサンプル）前に届いて捨てた音声サンプル数
    private(set) var droppedPreSessionAudioSamples = 0
    /// AVAssetWriterInput.append が false を返した音声サンプル数（トラック別）
    private(set) var appendFailedMicrophoneSamples = 0
    private(set) var appendFailedSystemAudioSamples = 0

    private let queue = DispatchQueue(label: "jp.lightrec.writer")
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let systemAudioInput: AVAssetWriterInput
    private let microphoneInput: AVAssetWriterInput
    private var sessionStarted = false
    private var finished = false

    init(outputURL: URL, videoWidth: Int, videoHeight: Int) throws {
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        // フラグメントMP4化（startWriting の前に設定する）
        writer.movieFragmentInterval = CMTime(seconds: Settings.fragmentSeconds, preferredTimescale: 1000)

        // パススルー入力は、新しい SDK では形式ヒントがないと canAdd が false になる。
        // 実際のサンプルの形式は VideoToolbox の出力（H.264）に従う。
        var formatHint: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: kCMVideoCodecType_H264,
            width: Int32(videoWidth), height: Int32(videoHeight),
            extensions: nil, formatDescriptionOut: &formatHint
        )
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formatHint)
        videoInput.expectsMediaDataInRealTime = true

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Settings.audioSampleRate,
            AVNumberOfChannelsKey: Settings.audioChannels,
            AVEncoderBitRateKey: Settings.audioBitRateBps,
        ]
        systemAudioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        systemAudioInput.expectsMediaDataInRealTime = true
        microphoneInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        microphoneInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(videoInput), writer.canAdd(systemAudioInput), writer.canAdd(microphoneInput) else {
            throw MovieWriterError.cannotAddInput
        }
        writer.add(videoInput)
        writer.add(systemAudioInput)
        writer.add(microphoneInput)

        guard writer.startWriting() else {
            throw writer.error ?? MovieWriterError.startWritingFailed
        }
    }

    // MARK: append（各コールバック経路から呼ばれる。内部で直列化する）

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        queue.async { [self] in
            guard !finished else { return }
            startSessionIfNeeded(with: sampleBuffer)
            guard videoInput.isReadyForMoreMediaData else {
                // 書き出しが詰まったら溜めずに落として数える（SPEC.md §5 の方針）
                droppedVideoSamples += 1
                return
            }
            videoInput.append(sampleBuffer)
        }
    }

    func appendSystemAudio(_ sampleBuffer: CMSampleBuffer) {
        queue.async { [self] in
            appendAudio(sampleBuffer, to: systemAudioInput)
        }
    }

    func appendMicrophone(_ sampleBuffer: CMSampleBuffer) {
        queue.async { [self] in
            appendAudio(sampleBuffer, to: microphoneInput)
        }
    }

    // MARK: 終了

    /// 全 input を閉じてファイルを確定する。確定は O(1)（ADR-0003）であり、
    /// 所要時間は呼び出し側で計測して表示する（SPEC.md P4）。
    func finish(completion: @escaping () -> Void) {
        queue.async { [self] in
            guard !finished else { completion(); return }
            finished = true
            videoInput.markAsFinished()
            systemAudioInput.markAsFinished()
            microphoneInput.markAsFinished()
            writer.finishWriting(completionHandler: completion)
        }
    }

    var status: AVAssetWriter.Status {
        writer.status
    }

    var error: Error? {
        writer.error
    }

    // MARK: 内部

    private func appendAudio(_ sampleBuffer: CMSampleBuffer, to input: AVAssetWriterInput) {
        guard !finished else { return }
        guard sessionStarted else {
            // 映像の初回サンプルでセッションを開始するまでは時刻の基準がないため捨てる
            // （録画開始直後の一瞬だけ。件数は数えておく）
            droppedPreSessionAudioSamples += 1
            return
        }
        guard input.isReadyForMoreMediaData else {
            // 音声は本来落とさない方針（SPEC.md §5）。詰まりは件数で可視化する。
            droppedAudioSamples += 1
            return
        }
        // append の失敗（形式不一致・writer の異常等）は黙って握りつぶさず数える。
        // 以前は戻り値を見ておらず、マイクだけ書けていなくても気づけなかった。
        if !input.append(sampleBuffer) {
            if input === microphoneInput {
                appendFailedMicrophoneSamples += 1
            } else {
                appendFailedSystemAudioSamples += 1
            }
        }
    }

    /// 書き出し側の診断要約（録画停止時に AppLog へ出す）。
    /// 直列キュー上の値を読むため queue.sync で取る。finish の完了通知など、
    /// 当キュー以外から呼ぶこと（キュー上から呼ぶとデッドロックする）。
    func diagnosticsSummary() -> String {
        queue.sync {
            "[LightRec] writer audio: preSessionDropped=\(droppedPreSessionAudioSamples) "
                + "notReadyDropped=\(droppedAudioSamples) "
                + "appendFailed(mic)=\(appendFailedMicrophoneSamples) "
                + "appendFailed(system)=\(appendFailedSystemAudioSamples) "
                + "status=\(writer.status.rawValue) error=\(writer.error.map { $0.localizedDescription } ?? "none")"
        }
    }

    private func startSessionIfNeeded(with sampleBuffer: CMSampleBuffer) {
        guard !sessionStarted else { return }
        sessionStarted = true
        let startTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        writer.startSession(atSourceTime: startTime)
    }
}

enum MovieWriterError: Error {
    case cannotAddInput
    case startWritingFailed
}
