#!/usr/bin/env bash
# セッションが立つたびに Orca を起動し、最初の窓を最大化する(利用者の自動起動。70-orca.sh が置く)。
# Orca は最初の窓を、起動したときの画面の作業領域の大きさにする。自動起動のときは誰も RDP でつないでおらず
# ヘッドレスのセッションの画面が小さいので 600×400(最小)で開き、つないで画面が大きくなっても広がらない(#83)。
# 外からウィンドウ マネージャーに最大化を頼むと作業領域いっぱいになった(v0.4.1 の VM)。Orca は最大化したことを
# 覚え、次に Dock から開いたときも最大化で開く。最大化した窓が、RDP でつないで画面が広がるのに合わせて
# 広がるのを、v0.5.0 のリリースの VM で確かめた。
# Orca の窓が出たら、Xwayland のキー配列もホストの配列(/etc/default/keyboard)に合わせる。gnome-shell が落ちて
# セッションが立ちなおったあと、Xwayland が us の配列のまま立ち、jp の台で Orca の半角/全角キーが ` として届いて、
# mstsc では押しっぱなしのまま入り続けた(v0.5.0 のリリースの VM。Wayland で動く Xfce Terminal は正しかった)。
# mutter はあとから合わせなおさなかった。なぜ us で立つかは調べていない
set -euo pipefail

# sync_xkb: Xwayland の配列を、ホストの配列と GNOME の xkb-options(Caps Lock を止めるなど)に合わせる
sync_xkb() {
    local XKBMODEL="" XKBLAYOUT="" XKBVARIANT="" opts args=()
    # shellcheck source=/dev/null
    [ -r /etc/default/keyboard ] && . /etc/default/keyboard
    [ -n "$XKBLAYOUT" ] || return 0
    args=(-layout "$XKBLAYOUT" -variant "$XKBVARIANT" -option)
    [ -z "$XKBMODEL" ] || args+=(-model "$XKBMODEL")
    opts="$(gsettings get org.gnome.desktop.input-sources xkb-options 2>/dev/null | tr -d "[]' " | sed 's/^@as//')" || opts=""
    [ -z "$opts" ] || args+=(-option "$opts")
    setxkbmap "${args[@]}" 2>/dev/null || echo "[agent-host] Xwayland のキー配列を $XKBLAYOUT に合わせられなかった" >&2
}

(
    # Orca の窓(WM_CLASS に orca を含む)が出るまで 2 分待つ。出たら一度だけ最大化する
    for _ in $(seq 1 120); do
        sleep 1
        ids="$(wmctrl -lx 2>/dev/null | awk 'tolower($3) ~ /orca/ {print $1}')" || true
        [ -n "$ids" ] || continue
        sleep 2  # 窓が出た直後は、Orca が自分で大きさを決めなおすことがある
        sync_xkb
        for id in $ids; do
            wmctrl -i -r "$id" -b add,maximized_vert,maximized_horz || true
        done
        exit 0
    done
    echo "[agent-host] Orca の窓が 2 分出なかったので、最大化しなかった" >&2
) &

# X11(Xwayland)で、日本語入力は fcitx5 の GTK のモジュールで受ける(理由は 70-orca.sh)
exec env GTK_IM_MODULE=fcitx /opt/Orca/orca-ide --ozone-platform=x11 "$@"
