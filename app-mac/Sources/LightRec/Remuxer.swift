import AVFoundation
import Foundation

/// フラグメントMP4 → 通常MP4 への後変換（リマックス）。
///
/// ADR-0003 の「逃げ」機能: 録画そのものはフラグメントMP4で確定させ（確定 O(1)）、
/// 通常MP4が要る場合だけ、停止後に手動でこの変換を行う。自動変換はしない。
///
/// - AVAssetExportSession + AVAssetExportPresetPassthrough を使うため、
///   映像・音声ともストリームコピー（再エンコードなし）。所要時間とメモリは
///   ファイルの読み書き律速で、録画長に対して素直に比例するだけに留まる。
/// - shouldOptimizeForNetworkUse = true で moov を先頭側へ寄せ、通常MP4としての
///   互換性（先頭 moov を期待するプレイヤー/編集ソフト）を上げる。
/// - 元ファイルは消さない。出力は元ファイル名 + Settings.remuxedFileSuffix + ".mp4"。
final class Remuxer {
    /// 書き出しの進行率 0.0〜1.0（表示専用。KVO で更新する）。
    private(set) var progress: Float = 0

    private var session: AVAssetExportSession?
    private var progressObservation: NSKeyValueObservation?

    /// 変換後の出力先 URL（元ファイルと同じフォルダ）。
    static func outputURL(for source: URL) -> URL {
        let base = source.deletingPathExtension().lastPathComponent
        return source
            .deletingLastPathComponent()
            .appendingPathComponent(base + Settings.remuxedFileSuffix + ".mp4")
    }

    /// リマックスを実行し、出力先 URL を返す。失敗時は throw する。
    ///
    /// TODO(実機確認): AVAssetWriter が書いたフラグメントMP4を入力にして
    /// パススルー書き出しが問題なく通るか（特に音声2トラックの扱い）は実機未確認。
    /// 失敗する場合はプリセットや入力の扱いを見直すこと。
    func export(source: URL) async throws -> URL {
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw RemuxerError.cannotCreateSession
        }
        self.session = session
        defer {
            progressObservation = nil
            self.session = nil
        }

        let output = Self.outputURL(for: source)
        // AVAssetExportSession は既存ファイルへ上書きできないため、同名があれば消す
        // （消すのは変換先のみ。元ファイルには触らない）。
        if FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.removeItem(at: output)
        }

        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        progress = 0
        progressObservation = session.observe(\.progress, options: [.new]) { [weak self] observedSession, _ in
            self?.progress = observedSession.progress
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                switch session.status {
                case .completed:
                    continuation.resume()
                case .failed, .cancelled:
                    continuation.resume(throwing: session.error ?? RemuxerError.exportFailed)
                default:
                    continuation.resume(throwing: RemuxerError.exportFailed)
                }
            }
        }
        progress = 1
        return output
    }
}

enum RemuxerError: LocalizedError {
    case cannotCreateSession
    case exportFailed

    var errorDescription: String? {
        switch self {
        case .cannotCreateSession:
            return "変換セッションを作成できませんでした"
        case .exportFailed:
            return "通常MP4への変換に失敗しました"
        }
    }
}
