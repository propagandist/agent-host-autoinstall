#!/usr/bin/env bash
# Orca を公式 .deb の固定バージョンで入れ、利用者ごとのセッションで自動起動させる。
set -euo pipefail
# shellcheck source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
load_env

# --- 固定するバージョン(上げるときはここと手順書の付録「固定しているバージョン」を直す) ---
# SHA256 は GitHub API のアセットの digest(公式の SHA256SUMS ファイルはない)
ORCA_VERSION=1.4.281
ORCA_SHA256=5155625ba9320909b43092e764c5e0b7fd6d2f175b55d1b458590e5bd116742d
# タグは基本 v 付き(1.4.230 は v なしだった)。上げるときはタグ名を確かめる
ORCA_URL="https://github.com/stablyai/orca/releases/download/v$ORCA_VERSION/orca-ide_${ORCA_VERSION}_amd64.deb"

if [ "$(dpkg-query -W -f='${Version}' orca-ide 2>/dev/null || true)" != "$ORCA_VERSION" ]; then
    deb="$AH_CACHE/orca-ide_${ORCA_VERSION}_amd64.deb"
    download_verified "$ORCA_URL" "$ORCA_SHA256" "$deb"
    apt-get install -y --allow-downgrades --allow-change-held-packages "$deb"
fi
# .deb 版の Orca は自分では更新を適用しない(更新の通知は出る。止める設定は見つからなかった)
apt-mark hold orca-ide
log "Orca $ORCA_VERSION を入れて hold した"

# Dock やアプリの一覧から起動したときも X11 にする(理由は下の自動起動のコメント)。パッケージの orca-ide.desktop は
# Exec=/opt/Orca/orca-ide %U で Wayland になり、利用者が一度 Orca を終わらせて開きなおすと #50 が戻った(0.4.1 の確認で見つけた)。
# 同じ名前で /usr/local/share/applications に置くと /usr/share より先に読まれ、Dock の登録(orca-ide.desktop)もこれを指す。
# Exec の行だけを替え、ほかはパッケージの版に合わせる
desktop_new="$(mktemp)"
sed 's|^Exec=.*|Exec=env GTK_IM_MODULE=fcitx /opt/Orca/orca-ide --ozone-platform=x11 %U|' \
    /usr/share/applications/orca-ide.desktop >"$desktop_new"
if ! cmp -s "$desktop_new" /usr/local/share/applications/orca-ide.desktop; then
    install -D -m 644 "$desktop_new" /usr/local/share/applications/orca-ide.desktop
    command -v update-desktop-database >/dev/null && update-desktop-database /usr/local/share/applications || true
    log "Dock から起動した Orca も X11 にした(/usr/local/share/applications/orca-ide.desktop)"
fi
rm -f "$desktop_new"

# 自動起動。/usr/bin/orca-ide は CLI 用のシムなので、GUI 本体の /opt/Orca/orca-ide を書く
# X11(Xwayland)で起動する。Wayland のままだと、一度も RDP でつないでいない(画面がない)セッションで、Orca が
# gnome-shell に wl_display.sync を 1 秒に約 6400 回送り続け、2 つで CPU 1 つを使い切った(#50。VirtualBox で確認)。
# X11 の Chromium は GTK の入力モジュールで日本語を受ける。既定では im-ibus(fcitx5 の IBus の口)を選び、
# 変換は効くが未確定の文字が欄に出なかったので、fcitx5 のモジュールを指定する(どちらも VirtualBox で確認)。
# 起動は first-login/orca-start.sh に任せ、最初の窓を最大化する(つなぐ前の小さな画面で 600×400 で開くため。#83)。
# 最大化は wmctrl でウィンドウ マネージャーに頼む。Xwayland のキー配列は setxkbmap(x11-xkb-utils)で合わせる
apt-get install -y wmctrl x11-xkb-utils
setup_orca() {
    write_agent_file 644 "$AGENT_HOME/.config/autostart/orca.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Orca
Exec=$AH_ROOT/first-login/orca-start.sh
X-GNOME-Autostart-enabled=true
EOF
    log "$AGENT_USER の Orca の自動起動を設定した"

    # 匿名の利用統計(PostHog)を送らない。既定はオン(Orca の公式文書)。設定画面でもオフにする(docs/manual-steps.md)
    # environment.d は利用者の GNOME セッションに入り、autostart の Orca に引き継がれる
    printf 'ORCA_TELEMETRY_DISABLED=1\n' |
        write_agent_file 644 "$AGENT_HOME/.config/environment.d/60-orca.conf"
    # 更新の確認の通信(1 日 1 回と、30 分ごとの nudge.json)は止める設定がない(v1.4.237 のソースで確認)。
    # .deb 版は自分では更新しないので、出るのは通知だけ
}
for_each_user setup_orca
