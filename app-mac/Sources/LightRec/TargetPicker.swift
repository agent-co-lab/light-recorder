import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import SwiftUI

/// 録画対象ピッカー（FR-18 / Issue #20、ADR-0011）。
///
/// ポップオーバーとは別のウィンドウで開くサムネイル選択 UI。合意モック
/// （docs/target-picker-mock.html。削除済みで Git 履歴から参照できる）の構成要素どおりに作る:
/// - タブは「画面全体／ウィンドウ／アプリ」の3つ、既定はウィンドウ
/// - 画面全体カード: サムネイル＋2行テキスト（ディスプレイ名／補足）＋右端に実ピクセル寸法バッジ
/// - ウィンドウカード: サムネイル＋メタ行（左にアプリアイコン、右にタイトル／アプリ名の2行）。寸法は出さない
/// - アプリカード: サムネイルなし。大きいアプリアイコン＋アプリ名＋「ウィンドウ N枚」
/// - 選択中カードは青枠＋右上に✓。シングルクリックで選択、「選択する」か
///   ダブルクリックで確定
///
/// 質感（フォント・マテリアル・影）は macOS ネイティブの標準表現に任せ、
/// 揃えるのは構成要素の種類・並び・有無だけとする（ユーザー合意事項）。
/// 一覧とサムネイルはピッカーを開くたびに取り直す（FR-13 の最新化方針）。

// MARK: - サムネイル取得

/// SCScreenshotManager による単発キャプチャ（サムネイル用）。
/// 失敗した対象は nil を返し、呼び出し側はプレースホルダ表示にする
/// （サムネイルが撮れなくても一覧自体は出す）。
enum TargetThumbnail {
    /// ディスプレイのサムネイル（デスクトップ全体）。
    static func capture(display: SCDisplay, maxWidth: Int) async -> NSImage? {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        return await capture(filter: filter, frame: display.frame, maxWidth: maxWidth)
    }

    /// ウィンドウのサムネイル（そのウィンドウ単体。他ウィンドウの被りは入らない）。
    static func capture(window: SCWindow, maxWidth: Int) async -> NSImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        return await capture(filter: filter, frame: window.frame, maxWidth: maxWidth)
    }

    /// 現在の選択に対するサムネイル（ポップオーバーのチップ行用）。
    /// アプリ選択はサムネイルを持たない（チップではアイコンを出す）ため nil。
    static func capture(for selection: CaptureTargetSelection, in content: SCShareableContent, maxWidth: Int) async -> NSImage? {
        switch selection {
        case .display(let displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else { return nil }
            return await capture(display: display, maxWidth: maxWidth)
        case .window(let windowID):
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
            return await capture(window: window, maxWidth: maxWidth)
        case .application:
            return nil
        }
    }

    /// 撮影サイズ [px]。幅は maxWidth に固定し、高さは対象のアスペクト比から決める。
    private static func captureSize(for frame: CGRect, maxWidth: Int) -> (width: Int, height: Int) {
        guard frame.width > 0, frame.height > 0 else { return (width: maxWidth, height: maxWidth) }
        let height = max(2, Int((Double(maxWidth) * Double(frame.height) / Double(frame.width)).rounded()))
        return (width: maxWidth, height: height)
    }

    private static func capture(filter: SCContentFilter, frame: CGRect, maxWidth: Int) async -> NSImage? {
        let size = captureSize(for: frame, maxWidth: maxWidth)
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        // サムネイルにカーソルは不要
        config.showsCursor = false
        guard let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

// MARK: - アプリアイコン

/// 実行中アプリのアイコン取得（ウィンドウ／アプリのカードとチップ行用）。
enum AppIconProvider {
    static func icon(forProcessID pid: pid_t) -> NSImage? {
        NSRunningApplication(processIdentifier: pid)?.icon
    }
}

// MARK: - カードモデル

/// ピッカーのカード1枚分。構成要素はモックの DOM 構成に対応させる:
/// - thumbnail: 上段のサムネイル（アプリカードでは常に nil＝サムネイルなし）
/// - icon: ウィンドウカードのメタ行左とアプリカード中央の大きいアイコン
/// - title / subtitle: 2行テキスト（画面全体=名前／補足、ウィンドウ=タイトル／アプリ名、
///   アプリ=アプリ名／「ウィンドウ N枚」）
/// - badge: 右端の寸法バッジ（画面全体カードのみ。それ以外は nil）
struct TargetCard: Identifiable {
    let selection: CaptureTargetSelection
    let title: String
    let subtitle: String?
    let badge: String?
    let icon: NSImage?
    var thumbnail: NSImage?

    var id: CaptureTargetSelection { selection }
}

// MARK: - ピッカーの状態

@MainActor
final class TargetPickerModel: ObservableObject {
    enum Tab: CaseIterable {
        case displays
        case windows
        case applications

        var title: String {
            switch self {
            case .displays: return "画面全体"
            case .windows: return "ウィンドウ"
            case .applications: return "アプリ"
            }
        }
    }

    @Published private(set) var displayCards: [TargetCard] = []
    @Published private(set) var windowCards: [TargetCard] = []
    @Published private(set) var applicationCards: [TargetCard] = []
    @Published var activeTab: Tab = .windows
    @Published var selection: CaptureTargetSelection?
    @Published private(set) var loadErrorMessage: String?

    /// 確定／キャンセルでピッカーを閉じるときに呼ぶ（ウィンドウ管理側が差す）。
    var onFinish: (() -> Void)?

    /// ウィンドウカードのサムネイル枠の縦横比（幅÷高さ）。ウィンドウごとに
    /// ばらばらな枠だと一覧が見づらいため、ピッカーを表示するスクリーンの
    /// 画面比率で一律に揃える（Issue #29）。開くたびにウィンドウ管理側
    /// （TargetPickerWindowController.show）が更新する。画面全体カードの
    /// 枠は対象外（ディスプレイ自体の比率が前提のため現行のまま）。
    @Published private(set) var windowThumbnailAspectRatio: CGFloat = 16.0 / 10.0

    /// 表示先スクリーンからウィンドウサムネイル枠の画面比率を求めて反映する。
    func updateWindowThumbnailAspectRatio(for screen: NSScreen?) {
        windowThumbnailAspectRatio = Self.screenPixelAspectRatio(of: screen)
    }

    /// スクリーンのピクセル寸法の比（幅÷高さ）。表示モード（CGDisplayMode）の
    /// 実ピクセル寸法から取る（CaptureTarget.modePixelSize を再利用する）。
    /// モードが取れない場合はスクリーンのフレーム（ポイント寸法）の比へ
    /// フォールバックし、それも無ければ従来の 16:10 を返す。
    private static func screenPixelAspectRatio(of screen: NSScreen?) -> CGFloat {
        if let screen,
           let displayID = CaptureTarget.displayID(of: screen),
           let size = CaptureTarget.modePixelSize(of: displayID),
           size.width > 0, size.height > 0 {
            return CGFloat(size.width) / CGFloat(size.height)
        }
        if let screen, screen.frame.height > 0 {
            return screen.frame.width / screen.frame.height
        }
        return 16.0 / 10.0
    }

    private weak var recorder: Recorder?
    /// reload の世代。古い非同期結果で新しい一覧を上書きしないための番兵。
    private var reloadGeneration = 0

    init(recorder: Recorder) {
        self.recorder = recorder
    }

    /// 選択の種別に対応するタブ（画面全体→画面全体、ウィンドウ→ウィンドウ、
    /// アプリ→アプリ）。選択が無ければ従来の既定のウィンドウタブ。
    private static func tab(for selection: CaptureTargetSelection?) -> Tab {
        switch selection {
        case .display: return .displays
        case .application: return .applications
        case .window, .none: return .windows
        }
    }

    /// 「選択する」を押せる状態か（現在の選択が最新の一覧に存在すること）。
    var canConfirm: Bool {
        guard let selection else { return false }
        return displayCards.contains { $0.selection == selection }
            || windowCards.contains { $0.selection == selection }
            || applicationCards.contains { $0.selection == selection }
    }

    /// 一覧とサムネイルを取り直す（ピッカーを開くたびに呼ぶ）。
    /// SCShareableContent を再取得し、Recorder 側の一覧スナップショットも
    /// 同じ取得結果で更新する。サムネイルは非同期に届いたものから差し替える。
    func reload() {
        reloadGeneration += 1
        let generation = reloadGeneration
        loadErrorMessage = nil
        selection = recorder?.targetSelection
        // 開いたときは、いま選択中の対象の種別のタブを表示する
        activeTab = Self.tab(for: selection)
        Task {
            do {
                let content = try await CaptureEngine.fetchShareableContent()
                guard generation == reloadGeneration else { return }
                Self.logDisplays(content)
                Self.logAllWindows(content)
                Self.logExcludedWindows(content)
                recorder?.updateTargetOptions(from: content)
                buildCards(from: content)
                // 再検証で選択が付け替わっていたら追随する。一覧に無い選択は
                // canConfirm で弾く（確定できないだけで、勝手には変えない）。
                if !canConfirm {
                    selection = recorder?.targetSelection
                }
                fetchThumbnails(from: content, generation: generation)
            } catch {
                guard generation == reloadGeneration else { return }
                displayCards = []
                windowCards = []
                applicationCards = []
                loadErrorMessage = "一覧を取得できませんでした。画面収録の許可を確認してください。"
            }
        }
    }

    /// 確定: 選択を Recorder に反映して閉じる。反映後は Recorder 側の一覧・
    /// チップ表示を最新化する（refreshCaptureTargets 経由）。
    func confirm() {
        guard canConfirm, let selection else { return }
        recorder?.targetSelection = selection
        recorder?.refreshCaptureTargets()
        onFinish?()
    }

    /// キャンセル: 選択は変更せずに閉じる。
    func cancel() {
        onFinish?()
    }

    /// ディスプレイ列挙の計装（Issue #23）: ピッカーを開くたびに、
    /// SCShareableContent が返したディスプレイ全件について displayID と
    /// 名前解決（NSScreen 対応付け）の成否を出す（寸法決定ログと同じ
    /// `[LightRec]` 接頭辞の流儀）。
    /// 仮想ディスプレイが画面全体タブに出ない場合の切り分け用:
    /// - ログにその displayID 自体が無い → OS が列挙していない
    ///   （アプリ側では出せない）
    /// - ログにあるのにカードが無い → アプリ側のカード構築の問題
    /// カード構築（buildCards）と Recorder の一覧構築は displays を
    /// 全件そのまま使う実装で、落とす経路は無いことをコードで確認済み。
    private static func logDisplays(_ content: SCShareableContent) {
        AppLog.log("[LightRec] shareable displays count=\(content.displays.count)")
        for display in content.displays {
            let matchedName = display.screenMatchedName
            let frameW = Int(display.frame.width.rounded())
            let frameH = Int(display.frame.height.rounded())
            AppLog.log("[LightRec] display id=\(display.displayID) name=\(matchedName ?? "unresolved") screenMatch=\(matchedName != nil) frame=\(frameW)x\(frameH)")
        }
    }

    /// SCK が返したウィンドウ全件のダンプ（Issue #29）。
    /// 他 Space のウィンドウが実機で一覧に出ない問題の切り分け用:
    /// 取得は onScreenWindowsOnly: false（CaptureEngine.fetchShareableContent）
    /// で、フィルタ（usableWindows）にも Space の条件は無いのに出ないため、
    /// まず「SCK の返却に含まれているか」を証拠として残す。
    /// - このダンプに他 Space のウィンドウ自体が無い → SCK が返していない
    ///   （アプリ側の一覧構築では出せない）
    /// - ダンプにあるのにカードが無い → フィルタ側の問題で、続けて出る
    ///   除外ログ（logExcludedWindows）の reason と突き合わせられる
    private static func logAllWindows(_ content: SCShareableContent) {
        AppLog.log("[LightRec] shareable windows count=\(content.windows.count)")
        for window in content.windows {
            let appName = window.owningApplication?.applicationName ?? "不明なアプリ"
            let bundleID = window.owningApplication?.bundleIdentifier ?? "unknown"
            let frame = window.frame
            let x = Int(frame.origin.x.rounded())
            let y = Int(frame.origin.y.rounded())
            let w = Int(frame.width.rounded())
            let h = Int(frame.height.rounded())
            AppLog.log("[LightRec] window title=\(window.title ?? "無題") app=\(appName) bundle=\(bundleID) layer=\(window.windowLayer) frame=\(x),\(y) \(w)x\(h)")
        }
    }

    /// 一覧から除外したウィンドウの計装（Issue #25・#27）。
    /// 「Display1Backstop」（WindowServer 所有）や「Wallpaper」系
    /// （通常レイヤー以外）等の疑似ウィンドウが実際に落ちたことを
    /// 実機ログで確認できるようにする。除外自体は
    /// CaptureTargetCatalog.usableWindows で行う（ピッカーと Recorder
    /// の両方に効く）。理由の判定もそちらと共有している。
    private static func logExcludedWindows(_ content: SCShareableContent) {
        let excluded = CaptureTargetCatalog.excludedWindows(from: content)
        guard !excluded.isEmpty else { return }
        AppLog.log("[LightRec] windows excluded count=\(excluded.count)")
        for entry in excluded {
            let window = entry.window
            let appName = window.owningApplication?.applicationName ?? "不明なアプリ"
            let bundleID = window.owningApplication?.bundleIdentifier ?? "unknown"
            AppLog.log("[LightRec] window excluded title=\(window.title ?? "無題") app=\(appName) bundle=\(bundleID) layer=\(window.windowLayer) reason=\(entry.reason)")
        }
    }

    private func buildCards(from content: SCShareableContent) {
        // 画面全体: SCShareableContent.displays をそのまま出す。仮想ディスプレイも
        // OS からは通常のディスプレイとして列挙されるため特別扱いしない
        // （存在すれば複数でも出るし、なければ出ない）。
        // 名前解決に失敗しても displayName 側でフォールバック名が付くため、
        // ここでディスプレイを落とすことはない（Issue #23）。
        displayCards = content.displays.map { display in
            let size = CaptureTarget.pixelSize(of: display)
            return TargetCard(
                selection: .display(display.displayID),
                title: display.displayName,
                subtitle: Self.displaySubtitle(of: display.displayID),
                badge: "\(size.width) × \(size.height)",
                icon: nil,
                thumbnail: nil
            )
        }
        windowCards = CaptureTargetCatalog.usableWindows(from: content).map { window in
            TargetCard(
                selection: .window(window.windowID),
                title: window.title ?? "無題",
                subtitle: window.owningApplication?.applicationName,
                badge: nil,
                icon: window.owningApplication.flatMap { AppIconProvider.icon(forProcessID: $0.processID) },
                thumbnail: nil
            )
        }
        applicationCards = CaptureTargetCatalog.usableApplications(from: content).map { app in
            let windowCount = content.windows.filter {
                $0.owningApplication?.processID == app.processID
            }.count
            return TargetCard(
                selection: .application(bundleIdentifier: app.bundleIdentifier, processID: app.processID),
                title: app.applicationName,
                subtitle: "ウィンドウ \(windowCount)枚",
                badge: nil,
                icon: AppIconProvider.icon(forProcessID: app.processID),
                thumbnail: nil
            )
        }
    }

    /// 画面全体カードの補足行（モックの2行目）。メイン／内蔵／外部の区別を出す。
    private static func displaySubtitle(of displayID: CGDirectDisplayID) -> String {
        if CGDisplayIsMain(displayID) != 0 {
            return "メインディスプレイ"
        }
        if CGDisplayIsBuiltin(displayID) != 0 {
            return "内蔵ディスプレイ"
        }
        return "外部ディスプレイ"
    }

    /// サムネイルを対象ごとに非同期で撮り、届いたものからカードへ差し替える。
    /// 失敗した対象は thumbnail が nil のまま（プレースホルダ表示）になる。
    private func fetchThumbnails(from content: SCShareableContent, generation: Int) {
        for display in content.displays {
            Task {
                let image = await TargetThumbnail.capture(display: display, maxWidth: Settings.thumbnailMaxWidth)
                guard generation == reloadGeneration, let image else { return }
                if let index = displayCards.firstIndex(where: { $0.selection == .display(display.displayID) }) {
                    displayCards[index].thumbnail = image
                }
            }
        }
        for window in CaptureTargetCatalog.usableWindows(from: content) {
            Task {
                let image = await TargetThumbnail.capture(window: window, maxWidth: Settings.thumbnailMaxWidth)
                guard generation == reloadGeneration, let image else { return }
                if let index = windowCards.firstIndex(where: { $0.selection == .window(window.windowID) }) {
                    windowCards[index].thumbnail = image
                }
            }
        }
    }
}

// MARK: - ピッカーのビュー

struct TargetPickerView: View {
    @ObservedObject var model: TargetPickerModel

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            content
            Divider()
            footer
        }
        // ウィンドウのリサイズに追随する（最小サイズは Settings）。
        // 既定サイズはディスプレイの縦横80%で、ウィンドウ側
        // （TargetPickerWindowController）が開くたびに決める（Issue #25）。
        .frame(
            minWidth: Settings.pickerMinWidth,
            maxWidth: .infinity,
            minHeight: Settings.pickerMinHeight,
            maxHeight: .infinity
        )
    }

    // MARK: タブ（モック: 3つの等幅タブ、アクティブは青地）

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(TargetPickerModel.Tab.allCases, id: \.self) { tab in
                Button {
                    model.activeTab = tab
                } label: {
                    Text(tab.title)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(model.activeTab == tab ? Color.accentColor : Color.secondary.opacity(0.15))
                        )
                        .foregroundStyle(model.activeTab == tab ? Color.white : Color.primary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // 開いた直後にタブへフォーカスが当たってフォーカスリングが
                // 出るのを防ぐ（Issue #25）。タブはクリックでのみ切り替える。
                .focusable(false)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    // MARK: 一覧

    @ViewBuilder
    private var content: some View {
        if let message = model.loadErrorMessage {
            placeholderText(message)
        } else {
            switch model.activeTab {
            case .displays:
                cardGrid(cards: model.displayCards, minimumCardWidth: Settings.pickerDisplayCardMinWidth) { card in
                    thumbnailCard(card, thumbnailAspectRatio: 16.0 / 10.0, thumbnailContentMode: .fill)
                }
            case .windows:
                cardGrid(cards: model.windowCards, minimumCardWidth: Settings.pickerCardMinWidth) { card in
                    thumbnailCard(card, thumbnailAspectRatio: model.windowThumbnailAspectRatio, thumbnailContentMode: .fit)
                }
            case .applications:
                cardGrid(cards: model.applicationCards, minimumCardWidth: Settings.pickerCardMinWidth) { card in
                    appCard(card)
                }
            }
        }
    }

    private func placeholderText(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// カードのグリッド。固定列数ではなく、カード最小幅から入るだけ
    /// 列を並べる適応型（Issue #25）: ウィンドウが広いほど一度に見える
    /// サムネイルが増える。カード内の要素構成は変えない。
    private func cardGrid<Content: View>(
        cards: [TargetCard],
        minimumCardWidth: CGFloat,
        @ViewBuilder cardView: @escaping (TargetCard) -> Content
    ) -> some View {
        Group {
            if cards.isEmpty {
                placeholderText("対象がありません")
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: minimumCardWidth), spacing: 12)],
                        spacing: 12
                    ) {
                        ForEach(cards) { card in
                            cardView(card)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 画面全体／ウィンドウ共通のカード: 上段サムネイル＋下段メタ行。
    /// メタ行の構成はタブで異なる（モック準拠）:
    /// - 画面全体: 2行テキスト（名前／補足）＋右端に寸法バッジ。アイコンなし
    /// - ウィンドウ: 左にアプリアイコン＋2行テキスト（タイトル／アプリ名）。バッジなし
    /// （TargetCard の icon/badge が nil かどうかで出し分ける）
    private func thumbnailCard(_ card: TargetCard, thumbnailAspectRatio: CGFloat, thumbnailContentMode: ContentMode) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            thumbnailArea(card, aspectRatio: thumbnailAspectRatio, imageContentMode: thumbnailContentMode)
            HStack(spacing: 6) {
                if let icon = card.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 18, height: 18)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(card.title)
                        .font(.caption)
                        .lineLimit(1)
                    if let subtitle = card.subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if let badge = card.badge {
                    Text(badge)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.15)))
                }
            }
        }
        .padding(8)
        .modifier(SelectableCardModifier(isSelected: model.selection == card.selection))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            model.selection = card.selection
            model.confirm()
        }
        .onTapGesture(count: 1) {
            model.selection = card.selection
        }
    }

    /// カード上段のサムネイル領域。枠の縦横比と画像の収め方はタブで異なる:
    /// - 画面全体: 枠は 16:10 固定、画像は fill（従来どおり、Issue #29 の対象外）
    /// - ウィンドウ: 枠は表示先スクリーンの画面比率で一律（Issue #29）。
    ///   画像自体はアスペクトを保持したまま fit で中央に収め、余白は
    ///   背景の矩形で受ける（引き伸ばし・切り取りはしない）
    /// 未着・失敗時はプレースホルダ: ウィンドウはアプリアイコン、
    /// 画面全体はディスプレイのシンボルを出す。
    private func thumbnailArea(_ card: TargetCard, aspectRatio: CGFloat, imageContentMode: ContentMode) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.secondary.opacity(0.12))
            if let thumbnail = card.thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: imageContentMode)
            } else if let icon = card.icon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 40, height: 40)
            } else {
                Image(systemName: "display")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(aspectRatio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    /// アプリカード: サムネイルなし。中央に大きいアイコン＋アプリ名＋ウィンドウ枚数。
    private func appCard(_ card: TargetCard) -> some View {
        VStack(spacing: 4) {
            Group {
                if let icon = card.icon {
                    Image(nsImage: icon)
                        .resizable()
                } else {
                    Image(systemName: "app.dashed")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 44, height: 44)
            Text(card.title)
                .font(.caption)
                .lineLimit(1)
            if let subtitle = card.subtitle {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .modifier(SelectableCardModifier(isSelected: model.selection == card.selection))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            model.selection = card.selection
            model.confirm()
        }
        .onTapGesture(count: 1) {
            model.selection = card.selection
        }
    }

    // MARK: フッタ

    /// フッターは「キャンセル」「選択する」を右寄せで並べるだけ
    /// （モック確定時に脚注テキストは置かないことになった）。
    private var footer: some View {
        HStack(spacing: 10) {
            Spacer()
            Button("キャンセル") {
                model.cancel()
            }
            .keyboardShortcut(.cancelAction)
            Button("選択する") {
                model.confirm()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canConfirm)
        }
        .padding(12)
    }
}

/// 選択カードの見た目（モック: 選択時は青枠＋右上に✓）。
/// 質感はネイティブの色・記号に寄せ、構成（枠と✓の有無）だけをモックに揃える。
private struct SelectableCardModifier: ViewModifier {
    let isSelected: Bool

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: isSelected ? 2 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .background(Circle().fill(Color.white))
                        .offset(x: 7, y: -7)
                }
            }
    }
}

// MARK: - ピッカーのウィンドウ管理

/// ピッカーウィンドウの生成・表示・破棄（Recorder が保持する）。
///
/// あえて NSPanel ではなく通常の NSWindow にする: FR-17 のポップオーバーを
/// 閉じるヘルパー（MenuBarPopover.close）は「表示中の NSPanel」を対象に
/// 特定するため、ピッカーが NSPanel だと誤って閉じられる側になる。
/// NSWindow なら対象外になり、ピッカーの開閉はここで明示的に管理できる。
@MainActor
final class TargetPickerWindowController {
    private let model: TargetPickerModel
    private var window: NSWindow?
    /// ウィンドウの×で閉じられたことを検知するデリゲート（下記）。
    private let windowCloseDelegate = PickerWindowCloseDelegate()

    /// ピッカーが閉じたときに呼ばれる（確定／キャンセル／×のすべてを
    /// ここに集約する）。Recorder がポップオーバーの再表示に使う（Issue #22）。
    /// 録画開始経由で閉じた場合も通知自体は行くが、再表示するかどうかは
    /// Recorder 側の状態（こちらでポップオーバーを閉じたか）で判断する。
    var onPickerClosed: (() -> Void)?

    init(recorder: Recorder) {
        model = TargetPickerModel(recorder: recorder)
        model.onFinish = { [weak self] in
            self?.close()
        }
        windowCloseDelegate.onWillClose = { [weak self] in
            self?.onPickerClosed?()
        }
    }

    /// ピッカーを開き、一覧とサムネイルを取り直す。
    /// 既定サイズは、表示先ディスプレイのフレームの縦・横それぞれ80%
    /// （Issue #25）で、開くたびに再計算して適用する（前回ユーザーが
    /// リサイズしていても、開くときは既定サイズに戻る）。
    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        model.reload()
        let screen = window.screen ?? NSScreen.main
        // ウィンドウカードのサムネイル枠は表示先スクリーンの画面比率で
        // 揃える（Issue #29）。サイズ決定と同じスクリーンを基準にする。
        model.updateWindowThumbnailAspectRatio(for: screen)
        window.setContentSize(Self.defaultContentSize(for: screen))
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // 開いた直後はどこにもフォーカスを当てない（タブにフォーカス
        // リングが出るのを防ぐ、Issue #25）。タブボタン側も
        // .focusable(false) で受けないようにしてある。
        window.makeFirstResponder(nil)
    }

    /// 既定サイズ [pt]: スクリーンのフレームの縦・横それぞれ
    /// Settings.pickerScreenSizeFraction 倍（最小サイズは下回らない）。
    /// スクリーンが特定できない場合は Settings のフォールバック値。
    private static func defaultContentSize(for screen: NSScreen?) -> NSSize {
        guard let frame = screen?.frame else {
            return NSSize(width: Settings.pickerFallbackWidth, height: Settings.pickerFallbackHeight)
        }
        return NSSize(
            width: max(Settings.pickerMinWidth, frame.width * Settings.pickerScreenSizeFraction),
            height: max(Settings.pickerMinHeight, frame.height * Settings.pickerScreenSizeFraction)
        )
    }

    /// ピッカーを閉じ、閉じたことを onPickerClosed で通知する。
    /// orderOut で閉じるため windowWillClose は発火せず、通知はここから
    /// 一回だけ行く（×経由は PickerWindowCloseDelegate からの一回だけ）。
    func close() {
        window?.orderOut(nil)
        onPickerClosed?()
    }

    private func makeWindow() -> NSWindow {
        let initialSize = Self.defaultContentSize(for: NSScreen.main)
        let window = NSWindow(
            contentRect: NSRect(
                x: 0, y: 0,
                width: initialSize.width,
                height: initialSize.height
            ),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "録画対象を選ぶ"
        window.delegate = windowCloseDelegate
        window.minSize = NSSize(width: Settings.pickerMinWidth, height: Settings.pickerMinHeight)
        window.contentView = NSHostingView(rootView: TargetPickerView(model: model))
        // 閉じても破棄せず再利用する（次に開くときに一覧を取り直す）
        window.isReleasedWhenClosed = false
        // 自分のピッカーがサムネイル撮影や録画に映り込まないようにする
        // （赤枠オーバーレイと同じ手当て。実機確認は VERIFICATION.md の項目）
        window.sharingType = .none
        return window
    }
}

/// ピッカーウィンドウのクローズ検知専用デリゲート（×ボタンで閉じられた場合）。
/// 本体（TargetPickerWindowController）が @MainActor のため、NSWindowDelegate
/// の受け口はこの小さなオブジェクトに分ける。windowWillClose はメイン
/// スレッドで呼ばれる。
private final class PickerWindowCloseDelegate: NSObject, NSWindowDelegate {
    var onWillClose: (() -> Void)?

    func windowWillClose(_ notification: Notification) {
        onWillClose?()
    }
}
