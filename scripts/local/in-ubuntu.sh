#!/usr/bin/env bash
# Linux の道具が要るコマンドを、手元にその道具があればそのまま、なければ Docker の Ubuntu 26.04 の中で動かす。
# just のレシピから使う(Windows でも Docker Desktop があれば動く)。
#
# 使い方: scripts/local/in-ubuntu.sh "<apt のパッケージ>" "<要るコマンド>" <コマンド> [引数...]
#   例: scripts/local/in-ubuntu.sh "xorriso python3-yaml" "xorriso python3" bash scripts/build-usb.sh ...
#   <要るコマンド> を - にすると、手元に道具があっても Linux(手元が Linux ならそのまま、ほかは Docker)で動かす。
#   ! にすると、手元が Linux でもいつも Docker の中で(root として)動かす(root が要る試験のため)
set -euo pipefail

[ $# -ge 3 ] || { echo "使い方: $0 \"<パッケージ>\" \"<要るコマンド>\" <コマンド> [引数...]" >&2; exit 2; }
pkgs="$1"
need="$2"
shift 2

native=yes
if [ "$need" = ! ]; then
    native=no
elif [ "$need" = - ]; then
    [ "$(uname -s)" = Linux ] || native=no
else
    for cmd in $need; do
        "$cmd" --version >/dev/null 2>&1 || native=no
    done
fi
if [ "$native" = yes ]; then
    exec "$@"
fi

if [ "$need" = ! ]; then
    command -v docker >/dev/null || { echo "Docker の中で動かすので、Docker を用意する" >&2; exit 1; }
else
    command -v docker >/dev/null || { echo "$need がなく、Docker もない。どちらかを用意する" >&2; exit 1; }
fi
root="$(pwd -W 2>/dev/null || pwd)"  # Git Bash では Windows の形のパスにする
args="$(printf '%q ' "$@")"
# 手元が Linux なら、コンテナから手元の 127.0.0.1(試験用の VM のポートの転送先)が見えるよう、手元のネットワークを使う。
# Linux の Docker には host.docker.internal がない(rootless Docker で確認。Docker Desktop にはある)
net=()
[ "$(uname -s)" = Linux ] && net=(--network host)
MSYS_NO_PATHCONV=1 exec docker run --rm -i "${net[@]}" -v "$root:/repo" -w /repo ubuntu:26.04 bash -c \
    "apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $pkgs >/dev/null && $args"
