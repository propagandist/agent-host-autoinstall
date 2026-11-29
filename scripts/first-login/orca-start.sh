#!/usr/bin/env bash
# セッションが立つたびに Orca を起動し、最初の窓を最大化する(利用者の自動起動。70-orca.sh が置く)。
# Orca は最初の窓を、起動したときの画面の作業領域の大きさにする。自動起動のときは誰も RDP でつないでおらず
# ヘッドレスのセッションの画面が小さいので 600×400(最小)で開き、つないで画面が大きくなっても広がらない(#83)。
# 外からウィンドウ マネージャーに最大化を頼むと作業領域いっぱいになった(v0.4.1 の VM)。Orca は最大化したことを
# 覚え、次に Dock から開いたときも最大化で開く。最大化した窓が、RDP でつないで画面が広がるのに合わせて
# 広がるかは、リリースの VM で確かめる
set -euo pipefail

(
    # Orca の窓(WM_CLASS に orca を含む)が出るまで 2 分待つ。出たら一度だけ最大化する
    for _ in $(seq 1 120); do
        sleep 1
        ids="$(wmctrl -lx 2>/dev/null | awk 'tolower($3) ~ /orca/ {print $1}')" || true
        [ -n "$ids" ] || continue
        sleep 2  # 窓が出た直後は、Orca が自分で大きさを決めなおすことがある
        for id in $ids; do
            wmctrl -i -r "$id" -b add,maximized_vert,maximized_horz || true
        done
        exit 0
    done
    echo "[agent-host] Orca の窓が 2 分出なかったので、最大化しなかった" >&2
) &

# X11(Xwayland)で、日本語入力は fcitx5 の GTK のモジュールで受ける(理由は 70-orca.sh)
exec env GTK_IM_MODULE=fcitx /opt/Orca/orca-ide --ozone-platform=x11 "$@"
