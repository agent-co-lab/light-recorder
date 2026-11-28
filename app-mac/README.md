# LightRec（Macアダプタ）

軽量Web会議レコーダの Mac 側実装（Swift）。仕様の正本は上位の `../SPEC.md`、
意思決定は `../docs/adr/` を参照。本 README はこのフォルダの構成と実機手順だけを扱う。

> **検証状況（2026-11-28 更新）**: コンパイルは GitHub Actions の macOS ランナーで確認済み。
> 実機（Mac）でのビルド・起動・録画開始も確認済み（新しい SDK 向けの修正は PR #6 で取り込み済み）。
> 性能の実機実測（メモリ・CPU）と一部機能の実機確認は下記チェックリストで継続中。

## 起動手順（最短）

前提: macOS 15 以上、Xcode（または Swift ツールチェイン）。繰り返し使うなら
Xcode に Apple ID を登録し、Apple Development 証明書を用意すること（理由は手順3）。

### 1. コードを取得

```sh
git clone https://github.com/agent-co-lab/light-recorder
cd light-recorder/app-mac
```

（取得済みなら `git pull` で main を最新にする）

### 2. ビルドして .app に組み立てる

> 手順2〜3は一括スクリプトで済ませられる（証明書があれば自動でそれを使い、なければ ad-hoc にフォールバックする）:
>
> ```sh
> ./build-app.sh          # ビルド＋組み立て＋署名
> ./build-app.sh --open   # ついでに起動まで
> ```
>
> 以下は手作業でやる場合の内訳。

```sh
swift build -c release

APP=LightRec.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/LightRec "$APP/Contents/MacOS/LightRec"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
```

### 3. 署名する

```sh
# 使える証明書の確認（Apple Development: ... があればそれを使う）
security find-identity -v -p codesigning

codesign --force --deep --sign "Apple Development: <あなたの名前>" "$APP"
```

証明書がない場合は ad-hoc でも起動はできる:

```sh
codesign --force --deep --sign - "$APP"
```

> ⚠️ **ad-hoc 署名はビルドのたびに署名のアイデンティティが変わる**ため、画面収録などの
> 許可（TCC）が引き継がれず、録画が開始できなくなることがある（実機で確認済みのハマりどころ）。
> 繰り返し使うなら Apple Development 証明書＋固定の Bundle ID で署名すること。
> 署名・証明書・TCC の状態は Mac ローカルのもので、Git 管理対象ではない。

### 4. 起動する

`LightRec.app` は手順2で **app-mac フォルダの中**に作られる
（＝クローンした場所から見て `light-recorder/app-mac/LightRec.app`。
ビルド成果物なので Git には入っていない）。app-mac にいる状態で:

```sh
open LightRec.app
```

別のフォルダから開く場合はフルパスで指定する:

```sh
open ~/light-recorder/app-mac/LightRec.app   # ← clone した場所に読み替える
```

ウィンドウは出ず、**メニューバーにアイコン（●）が出れば起動完了**。

### 5. 権限を付与して再起動する

1. メニューバーのアイコンを開くと権限案内が出るので、案内に従って許可する
   - システム設定 > プライバシーとセキュリティ > **画面収録とシステムオーディオ録音** で LightRec を ON
   - 同 > **マイク** で LightRec を ON
2. 許可したら **アプリを一度終了して起動し直す**（画面収録の許可は再起動しないと反映されないことがある）

### 6. 録画する

1. メニューバーのアイコンを開く
2. 録画対象（画面全体／ウィンドウ／アプリ）とマイクを選ぶ
3. 「録画開始」→ 録画中は対象範囲に赤枠が出る →「停止」
4. ファイルは `~/Movies/LightRec/lightrec-YYYYMMDD-HHmmss.mp4` に保存される。
   停止後に「通常MP4に変換しますか？」ダイアログが出たら、必要なら「変換する」
   （変換先は同フォルダの `*-standard.mp4`）

### うまく起動・録画できないとき

| 症状 | 対処 |
|---|---|
| 録画開始ボタンが押せない／開始できない | 権限が付与されているか確認し、アプリを再起動。ad-hoc 署名で再ビルドした直後なら TCC がリセットされている（手順3の注意）。直らなければ `tccutil reset ScreenCapture com.example.lightrec` と `tccutil reset Microphone com.example.lightrec` で許可を消してから付け直す |
| メニューバーにアイコンが出ない | `open LightRec.app` をもう一度。プロセスは `pgrep -fl LightRec` で確認できる |
| 署名で失敗する | `security find-identity -v -p codesigning` に証明書があるか確認。なければ Xcode の Settings > Accounts で Apple ID を追加すると Apple Development 証明書が発行される |
| ビルドが `Operation not permitted` で失敗する | コードではなく書き込み権限の問題。`.build` を消して再実行する（`rm -rf app-mac/.build`）。リポジトリが ~/Documents 配下にある場合は macOS の保護（TCC）でも起きる。`build-app.sh` は成果物を ~/Library/Caches に置くのでこの影響を受けない。**sudo で通る場合は `.build` の所有者が root 等にずれている**のが原因なので、`sudo rm -rf app-mac/.build` で消してから sudo なしで回すこと（sudo でビルドし続けると成果物が root 所有になり、同じ失敗を繰り返す） |

## 構成

| ファイル | 役割 |
|---|---|
| `Package.swift` | Swift Package 定義（macOS 15+、executable ターゲット） |
| `Info.plist` | .app バンドル組み立て用（利用目的文言 `NSScreenCaptureUsageDescription` / `NSMicrophoneUsageDescription`、`LSUIElement` でメニューバー常駐化、`CFBundleIconFile` でアイコン指定） |
| `AppIcon/` | アプリアイコン。`AppIcon.icns`（16〜512pt @1x/@2x）が配布用、`AppIcon-1024.png` がマスター、`icon-source.webp` が生成元の原画 |
| `Sources/LightRec/LightRecApp.swift` | @main。MenuBarExtra の最小 UI（開始/停止、経過時間、想定サイズ、権限案内、ドロップ件数表示） |
| `Sources/LightRec/Recorder.swift` | セッション統括。権限チェック、各部品の配線、開始/停止手順、確定時間の計測、保存先決定 |
| `Sources/LightRec/CaptureEngine.swift` | ScreenCaptureKit。1本の SCStream で画面＋システム音声＋マイクを取得（ADR-0006/0008） |
| `Sources/LightRec/CaptureTarget.swift` | 録画対象（画面全体/ウィンドウ/アプリ）の選択モデル・一覧フィルタ・開始時の解決（FR-13、ADR-0010） |
| `Sources/LightRec/Remuxer.swift` | 後変換。AVAssetExportSession のパススルーで通常MP4へ（FR-14、ADR-0003 の逃げ機能） |
| `Sources/LightRec/VideoEncoder.swift` | VideoToolbox。IOSurface をそのまま渡すゼロコピー H.264 エンコード（ADR-0002） |
| `Sources/LightRec/MovieWriter.swift` | AVAssetWriter。フラグメントMP4（`movieFragmentInterval`）書き出し（ADR-0003 の Mac 実装） |
| `Sources/LightRec/Settings.swift` | チューニングパラメータの一元管理（SPEC.md §8） |

データの流れ:

```
SCStream ─映像(CMSampleBuffer/IOSurface)─▶ VTCompressionSession ─H.264─▶ AVAssetWriter ─▶ .mp4 (fMP4)
        ─システム音声(PCM)───────────────▶ (AAC変換) ─────────────────▶ AVAssetWriter
        ─マイク(PCM)─────────────────────▶ (AAC変換) ─────────────────▶ AVAssetWriter（別トラック）
```

### SPEC / ADR との対応で押さえる点

- **ゼロコピー（ADR-0002）**: 自前コードのどこにもピクセルを Data／配列へコピーする処理はない。
  `CMSampleBufferGetImageBuffer` で得た CVPixelBuffer の参照をそのまま
  `VTCompressionSessionEncodeFrame` に渡している（Recorder.swift の配線部）。
- **fMP4（ADR-0003）**: 本実装では AVAssetWriter の `movieFragmentInterval` を使う現実解を採った。
  SPEC 本来の「コア側の自前 Muxer」は **将来課題**（Rust コアとの統合時に再検討）。
  そのため P4（確定 O(1)）・P6（クラッシュ時の損失）は AVAssetWriter の挙動に依存し、実測で確認する。
- **音声トラック（D3 未決）**: システム音声とマイクを **別トラック** で書く暫定実装。
  ミックスに決まったら MovieWriter の手前に合成経路を入れる。
- **保存先（D5 未決）**: 暫定で `~/Movies/LightRec/lightrec-YYYYMMDD-HHmmss.mp4`。

## Mac実機でのビルド・確認手順

### 1. ビルドと .app バンドルの組み立て

SwiftPM はバイナリしか作らないため、TCC 許可のために .app 化する。

```sh
cd app-mac
swift build -c release

# .app バンドルの組み立て
APP=LightRec.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/LightRec "$APP/Contents/MacOS/LightRec"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# 署名（開発用: 手元の証明書があればそれを、なければ ad-hoc）
codesign --force --deep --sign - "$APP"
# 証明書を使う場合: codesign --force --deep --sign "Apple Development: <あなたの名前>" "$APP"

open "$APP"
```

注意:
- 署名（Bundle ID 含む）を変えると TCC の許可はリセットされる。以後は同じ署名で回すこと。
- **ad-hoc 署名（`--sign -`）はビルドのたびに署名のアイデンティティ（cdhash）が変わる**ため、TCC からは毎回「別のアプリ」に見え、画面収録の許可が引き継がれず録画が開始できないことがある（実機で確認されたハマりどころ）。繰り返し実機テストするなら、Xcode の Apple Development 証明書（無料の Apple ID で発行可）＋固定の Bundle ID で署名すること。許可がおかしくなったら `tccutil reset ScreenCapture <Bundle ID>` で TCC 側の登録を消してから許可し直す。
- Bundle ID は Info.plist の `com.example.lightrec`（仮）。正式な ID に変えたら再署名・再許可が必要。
- なお、署名そのもの・証明書・TCC の許可状態・ビルドした .app はすべて Mac ローカルのもので、Git 管理対象ではない（管理対象はソースと Info.plist まで）。

### 2. 権限付与

1. アプリ起動後、メニューバーのアイコンを開くと権限案内が出る。
2. 「画面収録」: システム設定 > プライバシーとセキュリティ > 画面収録とシステムオーディオ録音 で LightRec を許可（アプリ側のダイアログ経由でも可）。
3. 「マイク」: 同 > マイク で許可。
4. 許可後はアプリを再起動する（SCK の許可は再起動が必要なことがある）。

### 3. 実測項目チェックリスト（SPEC.md §9 の Mac 実機確認分）

動作確認:
- [ ] ビルドが通る（最初の関門。エラー箇所は TODO コメントの有無と合わせて記録する）
- [ ] Teams デスクトップアプリの会議で、画面＋相手の声＋自分の声（イヤホンのマイク）が録れる
- [ ] ブラウザの Google Meet でも同様に録れる（音源アプリによらないこと、ADR-0008）
- [ ] 出力先がイヤホンでも相手の声が入っている
- [ ] 録画ファイルが QuickTime Player でそのまま再生できる（映像・音声2トラック）
- [ ] 権限を外した状態では案内表示が出て、録画開始ボタンが押せない
- [ ] 録画対象の選択（FR-13）: ウィンドウ指定でそのウィンドウだけが録れる／アプリ指定で対象アプリのウィンドウだけが録れる／選択したウィンドウを閉じてから開始するとエラー表示になる（全画面に化けない）
- [ ] マイク選択（FR-03）: イヤホンのマイクを選ぶと、そのマイクの声が入る（`microphoneCaptureDeviceID` への uniqueID 渡しが効くか。効かなければ ADR-0010 の留保どおり ID 形式を疑う）
- [ ] 後変換（FR-14）: 変換した `-standard.mp4` が QuickTime 等で再生でき、音声2トラックとも鳴る

性能実測（SPEC.md §2 の目標と突き合わせる）:
- [ ] P1: 録画中のメモリ — アクティビティモニタ（または Instruments）で録画開始直後と
      30分後・120分後のメモリを比べ、増加傾向がないこと（目標150MB以下）
- [ ] P2: 録画中の CPU が平均15%以下（1コア=100%換算）であること
- [ ] P4: 停止→確定時間が録画長によらず1秒以内（UI に「確定時間」として表示される）
- [ ] P6: 録画中にアプリを強制終了し、最後の約2秒以外が再生できること（フラグメントの効き）
- [ ] P7 / FR-10: 4K相当の高負荷状態などで意図的に負荷をかけ、ドロップが起きたら
      UI に件数が出ること（正常系では0が期待値）
- [ ] NFR-04: 2時間録画の終端で、映像と音声のズレが ±100ms 以内
      （例: 画面にタイマーを表示しながらその読み上げを録音し、終端で照合）
- [ ] ファイルサイズが SPEC.md §6 の見積り（2時間 約1.2〜3.7GB）の範囲に収まること

## 既知の TODO / 未実装

- **一時停止（FR-04）**: 未実装。AVAssetWriter の単一セッションでは停止区間の切り詰めに
  時刻の再マッピングが要るため、コア（Rust）側 Timeline との統合時に実装する。
- **マイク選択の ID 形式（FR-03）**: 選択UIと `microphoneCaptureDeviceID` への伝搬は実装済み。
  渡している `AVCaptureDevice.uniqueID` が正しい形式かは実機未確認（CaptureEngine.swift 内に TODO コメントあり）。
- **Rust コアとの統合**: 状態機械・Timeline・統計は現状 Swift 側の最小実装で代替。
  コア統合と自前 Muxer 化は将来課題（ADR-0003 の本来形）。
- **プレビュー**: 非目標に近い扱いで未実装（SPEC.md §4: 既定OFF・本線から分岐させない）。
- MovieWriter のドロップカウンタは表示専用に別スレッドから読んでいる（近似値でよい前提）。
  厳密な計測が必要になったら §8 のカウンタ設計に合わせて作り替える。
