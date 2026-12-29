#!/bin/sh
set -eu
cd "$(dirname "$0")"
# 自己署名証明書があればそれで署名し、許可を引き継ぐ
if security find-identity -p codesigning 2>/dev/null | grep -q "clovernotes Code Signing"; then
    SIGN_IDENTITY="clovernotes Code Signing"
    export SIGN_IDENTITY
fi
./build.sh
# 起動中の旧版が残っていると open が新版を起動しないことがある
pkill -x DockGlimpse 2>/dev/null || true
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/DockGlimpse.app"
cp -R DockGlimpse.app "$HOME/Applications/DockGlimpse.app"
# 同じbundle IDの .app が複数あると許可が混乱するので、ビルド側は残さない
rm -rf DockGlimpse.app
# ad-hoc署名はビルドごとに変わり、古い許可が「オンに見えて効かない」
# 状態になるので、許可をリセットしておく。tccutilはbundle IDを
# LaunchServicesで解決するため、先に新版を登録しておかないと
# 「No such bundle identifier」で失敗することがある。
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$LSREGISTER" -f "$HOME/Applications/DockGlimpse.app" 2>/dev/null || true
if [ -n "${SIGN_IDENTITY:-}" ]; then
    RESET_OK=1
elif tccutil reset Accessibility local.dockglimpse; then
    RESET_OK=1
else
    RESET_OK=0
fi
open "$HOME/Applications/DockGlimpse.app"
echo "installed: ~/Applications/DockGlimpse.app"
if [ "$RESET_OK" = 1 ]; then
    echo "アクセシビリティ許可をリセットしました。システム設定 > プライバシーとセキュリティ > アクセシビリティ で DockGlimpse をオンにしてください。"
else
    echo "許可のリセットに失敗しました。手動で tccutil reset Accessibility local.dockglimpse を実行してから DockGlimpse を再起動し、アクセシビリティ許可をオンにしてください。"
fi
echo "ログイン時起動はメニューバーのピンアイコン > ログイン時に起動 で切り替えます。"
