#!/bin/bash
# LightRec.app のビルド・組み立て・署名を一括で行う（README「起動手順」の手順2〜3の自動化）。
# 使い方: ./build-app.sh [--open]   （--open を付けると署名後にアプリを起動する）
set -euo pipefail
cd "$(dirname "$0")"

# ビルド成果物はリポジトリの外（~/Library/Caches）に置く。
# リポジトリを ~/Documents 配下に置くと macOS の保護（TCC）で書き込みが
# "Operation not permitted" になることがあるのと、壊れた .build に
# 引きずられないようにするため。場所は LIGHTREC_SCRATCH で上書き可能。
SCRATCH="${LIGHTREC_SCRATCH:-$HOME/Library/Caches/LightRec/build}"
swift build -c release --scratch-path "$SCRATCH"
BIN_PATH="$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)"

APP=LightRec.app
# 以前に sudo でビルドすると .app が root 所有になり、通常権限では消せない。
# rm の生の権限エラーを並べる代わりに、対処法を案内して止まる。
if [ -e "$APP" ] && ! rm -rf "$APP" 2>/dev/null; then
  echo "エラー: $APP を削除できませんでした（sudo でビルドした名残で root 所有になっています）。"
  echo "       次を1回だけ実行してから、このスクリプトを再実行してください:"
  echo "       sudo rm -rf $APP ~/Library/Caches/LightRec"
  exit 1
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_PATH/LightRec" "$APP/Contents/MacOS/LightRec"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# 署名: Apple Development 証明書があればそれを使う（署名のアイデンティティが
# ビルドをまたいで一定になるため、画面収録などの TCC 許可が引き継がれる）。
# なければ ad-hoc 署名にフォールバックする（ビルドごとにアイデンティティが
# 変わり、許可がリセットされることがある点に注意）。
IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep 'Apple Development' | head -1 | sed -E 's/.*"(.*)"/\1/' || true)"
if [ -n "${IDENTITY:-}" ]; then
  echo "署名: $IDENTITY"
  codesign --force --deep --sign "$IDENTITY" "$APP"
else
  echo "警告: Apple Development 証明書が見つからないため ad-hoc 署名します。"
  echo "       ビルドのたびに画面収録などの許可がリセットされることがあります。"
  codesign --force --deep --sign - "$APP"
fi

echo "完成: $APP"
if [ "${1:-}" = "--open" ]; then
  open "$APP"
fi
