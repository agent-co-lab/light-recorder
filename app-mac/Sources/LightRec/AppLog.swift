import Foundation

/// 診断ログの共通出力（Issue #33）。
///
/// `[LightRec]` 接頭辞の診断行を、標準出力とログファイル
/// （~/Movies/LightRec/lightrec.log）の両方へ出す。アプリは
/// LaunchServices（open）起動だと標準出力がどこにも繋がらず、
/// ターミナルから起動しない限り診断ログを読む手段が無かったため、
/// 実機での切り分け（Issue #29 のウィンドウ全件ダンプ、Issue #31 の
/// bpp 計測ログ等）はファイル側でも読めるようにする。
///
/// 書き込みに失敗してもアプリ動作へ影響させない（失敗は黙って無視し、
/// 標準出力への出力は継続する）。呼ばれるのは録画開始・停止、ピッカーを
/// 開く操作、ポップオーバーの再表示スキップ時などの低頻度箇所のみで、
/// フレーム処理のホットパスには置かない。
enum AppLog {
    /// ログファイルの URL。録画ファイルと同じ保存先フォルダ
    /// （FileManager の .moviesDirectory + "LightRec"、
    /// Recorder.makeOutputURL と同じ解決方法）に置く。
    static var fileURL: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        return movies
            .appendingPathComponent("LightRec", isDirectory: true)
            .appendingPathComponent("lightrec.log")
    }

    /// 並行呼び出しで行が混ざらないようにするための直列化ロック。
    /// 日時整形（ISO8601DateFormatter はスレッドセーフでない）もこの内側で行う。
    private static let lock = NSLock()

    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// 診断ログを1行出す。本文は従来どおり `[LightRec]` 接頭辞つきの
    /// 完成した文字列を渡すこと（接頭辞と本文の形式は変えない）。
    /// 先頭に ISO8601 の日時を付け、標準出力とログファイルへ同じ行を書く。
    static func log(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "\(timestampFormatter.string(from: Date())) \(message)"
        print(line)
        appendToFile(line)
    }

    /// ログファイルへ1行追記する。フォルダが無ければ作る。
    /// 失敗しても呼び出し側へ伝播させない（診断ログが本処理を止めない）。
    private static func appendToFile(_ line: String) {
        do {
            let url = fileURL
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            guard let data = (line + "\n").data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url)
            }
        } catch {
            // 診断ログの書き込み失敗（権限・ディスク等）は無視する。
            // 標準出力への出力は済んでいる。
        }
    }
}
