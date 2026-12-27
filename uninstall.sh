#!/bin/sh
# DockGlimpseを削除する。設定も消す場合はそのまま、残す場合は --keep-settings。
set -eu
APP="$HOME/Applications/DockGlimpse.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

pkill -x DockGlimpse 2>/dev/null || true

if [ -d "$APP" ]; then
    # ログイン項目（SMAppService）の登録を外す。アプリを消す前に実行する。
    # --unregister-login を知らない旧版だと通常起動して終了しないため、
    # 3秒で打ち切る。
    "$APP/Contents/MacOS/DockGlimpse" --unregister-login 2>/dev/null &
    UNREG_PID=$!
    WAITED=0
    while kill -0 "$UNREG_PID" 2>/dev/null && [ "$WAITED" -lt 30 ]; do
        sleep 0.1
        WAITED=$((WAITED + 1))
    done
    kill "$UNREG_PID" 2>/dev/null || true
    wait "$UNREG_PID" 2>/dev/null || true
    pkill -x DockGlimpse 2>/dev/null || true
    # tccutilはbundle IDをLaunchServicesで解決するため、
    # アプリが存在するうちにアクセシビリティ許可をリセットする。
    tccutil reset Accessibility local.dockglimpse 2>/dev/null || true
    "$LSREGISTER" -u "$APP" 2>/dev/null || true
    rm -rf "$APP"
    echo "removed: ~/Applications/DockGlimpse.app"
else
    echo "DockGlimpse.app は見つかりませんでした（削除済み？）"
fi

if [ "${1:-}" = "--keep-settings" ]; then
    echo "設定（local.dockglimpse.plist）は残しました"
else
    defaults delete local.dockglimpse 2>/dev/null || true
    rm -f "$HOME/Library/Preferences/local.dockglimpse.plist"
    echo "設定を削除しました（残す場合は --keep-settings）"
fi
echo "アンインストール完了"
