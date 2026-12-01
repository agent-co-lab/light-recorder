import AudioToolbox
import CoreMedia
import Foundation

/// 音声サンプルの音量計算と、音声ストリームの診断統計（Issue: Teams 通話中に
/// マイクが録れなかった不具合の切り分けと、ポップオーバーのマイク波形表示用）。
///
/// 計算量はサンプル数に比例する単純な最大値走査のみで、確保・コピーは行わない
/// （ADR-0001: 録画中の負荷とメモリを増やさない）。
enum AudioLevel {
    /// PCM サンプルバッファのピーク振幅（0.0〜1.0、線形）。
    /// 非 PCM、または形式が未対応（Float32 / Int16 / Int32 以外）なら nil。
    static func peak(of sampleBuffer: CMSampleBuffer) -> Float? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM else {
            return nil
        }

        var sizeNeeded = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        ) == noErr, sizeNeeded > 0 else {
            return nil
        }

        // 非インターリーブ（チャンネルごとに別バッファ）でも足りるサイズを確保する
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        let listPointer = raw.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: listPointer,
            bufferListSize: sizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr else {
            return nil
        }

        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bits = asbd.mBitsPerChannel
        var peak: Float = 0
        var decoded = false

        for buffer in UnsafeMutableAudioBufferListPointer(listPointer) {
            guard let data = buffer.mData else { continue }
            let byteCount = Int(buffer.mDataByteSize)
            if isFloat && bits == 32 {
                let count = byteCount / MemoryLayout<Float>.size
                let samples = data.bindMemory(to: Float.self, capacity: count)
                for i in 0..<count { peak = max(peak, abs(samples[i])) }
                decoded = true
            } else if !isFloat && bits == 16 {
                let count = byteCount / MemoryLayout<Int16>.size
                let samples = data.bindMemory(to: Int16.self, capacity: count)
                for i in 0..<count { peak = max(peak, abs(Float(samples[i])) / 32768) }
                decoded = true
            } else if !isFloat && bits == 32 {
                let count = byteCount / MemoryLayout<Int32>.size
                let samples = data.bindMemory(to: Int32.self, capacity: count)
                for i in 0..<count { peak = max(peak, abs(Float(samples[i])) / 2_147_483_648) }
                decoded = true
            }
        }
        _ = blockBuffer
        return decoded ? min(peak, 1) : nil
    }

    /// 線形ピーク → dBFS（無音は -120 で打ち止め）。
    static func decibels(_ linearPeak: Float) -> Float {
        guard linearPeak > 0 else { return -120 }
        return max(-120, 20 * log10(linearPeak))
    }

    /// 波形表示用の 0.0〜1.0 への写像（-60dBFS 以下は 0、0dBFS が 1）。
    static func meterLevel(_ linearPeak: Float) -> Float {
        let db = decibels(linearPeak)
        return min(1, max(0, (db + 60) / 60))
    }

    /// ASBD を「48000Hz/2ch/f32」のような短い文字列にする（診断ログ用）。
    static func formatLabel(of sampleBuffer: CMSampleBuffer) -> String? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else {
            return nil
        }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let layout = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? "planar" : "interleaved"
        let sample = isFloat ? "f\(asbd.mBitsPerChannel)" : "i\(asbd.mBitsPerChannel)"
        return "\(Int(asbd.mSampleRate))Hz/\(asbd.mChannelsPerFrame)ch/\(sample)/\(layout)"
    }
}

/// 音声ストリーム（マイク／システム音声）1本分の診断統計。
/// 録画セッション中にコールバックから `record` を呼び、停止時に1行へ要約して
/// AppLog へ出す。コールバックスレッドと停止処理のスレッドが違うためロックで守る。
final class AudioStreamStats: @unchecked Sendable {
    private let lock = NSLock()
    private var bufferCount = 0
    private var frameCount = 0
    private var undecodableBuffers = 0
    private var peak: Float = 0
    private var firstPTS: CMTime?
    private var lastPTS: CMTime?
    /// 出現した形式を出現順に（途中で形式が変わったかを見るため。最大8件）
    private var formats: [String] = []
    private var formatChanges = 0

    func record(_ sampleBuffer: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let level = AudioLevel.peak(of: sampleBuffer)
        let label = AudioLevel.formatLabel(of: sampleBuffer)

        lock.lock()
        defer { lock.unlock() }
        bufferCount += 1
        frameCount += max(0, frames)
        if firstPTS == nil { firstPTS = pts }
        lastPTS = pts
        if let level {
            peak = max(peak, level)
        } else {
            undecodableBuffers += 1
        }
        if let label, formats.last != label {
            if !formats.isEmpty { formatChanges += 1 }
            if formats.count < 8 { formats.append(label) }
        }
    }

    /// 1行の診断要約。`name` は "mic" / "system" など。
    func summary(name: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        guard bufferCount > 0 else {
            return "[LightRec] audio stats \(name): buffers=0 (サンプルが1つも届いていない)"
        }
        let first = firstPTS.map { String(format: "%.3f", $0.seconds) } ?? "-"
        let last = lastPTS.map { String(format: "%.3f", $0.seconds) } ?? "-"
        let db = AudioLevel.decibels(peak)
        let silent = peak == 0 && undecodableBuffers < bufferCount ? " SILENT(全サンプルが無音)" : ""
        return "[LightRec] audio stats \(name): buffers=\(bufferCount) frames=\(frameCount) "
            + "pts=\(first)...\(last) peak=\(String(format: "%.1f", db))dBFS\(silent) "
            + "undecodable=\(undecodableBuffers) formatChanges=\(formatChanges) formats=\(formats)"
    }
}
