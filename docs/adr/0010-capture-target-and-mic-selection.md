# ADR-0010: 録画対象とマイクはアプリ内で列挙して選択し、開始時に再解決する

- 状態: Accepted
- 日付: 2026-11-28

## 背景

ユーザー要求（2026-11-28）で、録画対象の選択（特定ウィンドウ／特定アプリ、FR-13）とマイクのデバイス選択（FR-03 の選択部分）を実装することになった。ScreenCaptureKit には OS 標準の選択UI（SCContentSharingPicker）もあるため、選択の出し方と、選択の保持・解決方法を決める必要があった。

## 決定

- **選択UIはアプリ内列挙方式**とする。`SCShareableContent` でディスプレイ／ウィンドウ／実行中アプリを列挙し、メニューバーUIの Picker で選ぶ。OS標準ピッカーは使わない（メニューバー常駐アプリの操作の流れに組み込め、選択をアプリ側の状態として保持できるため）。
- **選択は ID だけで保持**し（ディスプレイ=CGDirectDisplayID、ウィンドウ=CGWindowID、アプリ=bundleID+pid）、録画開始時にコンテンツを再取得して実オブジェクトへ解決する。メニューを開いた時点の一覧は古くなりうるため、開始時の再解決を正とする。
- **選択対象が開始時に存在しなければエラーとして知らせ、画面全体へ黙ってフォールバックしない**（意図と違う範囲を録る事故を防ぐ。会議の録り直しは効かないため、止まる方が正しい）。
- フィルタは対象ごとに `SCContentFilter` の公式形を使う: 全画面＝display（excludingWindowsなし）、ウィンドウ＝desktopIndependentWindow、アプリ＝display（including 対象アプリ, exceptingWindowsなし）。
- **マイク列挙は AVCaptureDevice.DiscoverySession**（音声）で行い、先頭に「システム既定」を置く。選択したデバイスの `uniqueID` を `SCStreamConfiguration.microphoneCaptureDeviceID` に渡す。

## 却下した代替案

- OS標準の SCContentSharingPicker: 録画のたびにシステムUIを挟む形になり、選択の保持・再利用や「前回の対象でそのまま始める」ができないため却下。将来、対象を都度選び直す運用が主になったら再検討する。
- 選択時に SCWindow/SCRunningApplication のオブジェクト自体を保持する: 一覧取得後にウィンドウが閉じる・アプリが再起動すると陳腐化し、黙って別対象を録る危険があるため却下（ID保持＋開始時再解決にした）。
- 対象が消えていたら全画面で代替録画する: 録画範囲の意図を裏切るため却下。

## 帰結・留保

- `microphoneCaptureDeviceID` に渡す ID が `AVCaptureDevice.uniqueID` で正しいかは **実機未確認**（コード内に TODO 明記）。実機で選択が効かない場合は、まずここを疑う。
- ウィンドウ対象の出力寸法は、ウィンドウの属するスクリーンの backingScaleFactor でポイント→ピクセル換算する。スクリーンを特定できない場合は 2.0 を暫定既定とする（Settings.swift、TODO明記）。
- アプリ対象は「対象アプリの全ウィンドウ」をそのディスプレイ上で録る。音声は従来どおりシステム全体のミックスであり、対象アプリだけの音にはならない（公式手段がない、SPEC §7.5）。
