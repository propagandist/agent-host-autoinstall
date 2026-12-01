#!/usr/bin/env bash
# リリースの画面の確認(人が手元の Windows の mstsc で、vm-test の VM に 2 人同時につなぐ)のための一式を
# build/rdp-check/ に作る(just rdp-check)。利用者ごとの接続ファイル(<利用者>.rdp)と、
# エージェントのホストへの SSH のトンネル・cmdkey での認証情報・利用者の数の mstsc をまとめて開き、
# 終わったら認証情報を消すバッチ(rdp-check.cmd)。手元の Windows に build/rdp-check/ を写してバッチを開く。
# 同じ Windows から同じホストへの 2 つ目の接続は mstsc が「既に進行中のコンソール セッション」で止めるので、
# 利用者ごとに 127.0.0.1、127.0.0.2… と分ける(docs/release.md)。
# パスワードは試験の env.yaml の仮の値をバッチに書く(試験用の VM だけに使う。build/ はコミットされない)。
#
# 使い方: scripts/local/rdp-check.sh <env.yaml>...
#   環境変数 AGENT_HOST_VM_RDP_PORT_OFFSET: VM の RDP を転送している手元のポートのずれ(vm-test と同じ。既定 10000)
set -euo pipefail
# shellcheck source=envs.sh
. "$(dirname "$0")/envs.sh"

[ $# -ge 1 ] || { echo "試験用の env.yaml を指定する" >&2; exit 2; }
offset="${AGENT_HOST_VM_RDP_PORT_OFFSET:-10000}"
copy_envs "$@"
scripts/local/in-ubuntu.sh python3-yaml python3 \
    python3 scripts/render-autoinstall.py autoinstall/autoinstall.yaml "${ENV_FILES[@]}" "$RUN_DIR" >/dev/null
# shellcheck source=/dev/null
. "$RUN_DIR/env.sh"

out=build/rdp-check
rm -rf "$out"
mkdir -p "$out"
chmod 700 "$out"
tunnel="" creds="" open="" del="" i=0
for user in $AH_USERS; do
    # shellcheck source=/dev/null
    . "$RUN_DIR/users/$user.env"
    i=$((i + 1))
    [ "$i" -le 4 ] || { echo "利用者が 5 人以上いる。最初の 4 人だけにする" >&2; break; }
    addr="127.0.0.$i"
    port=$((AH_USER_PORT + offset))
    sed -e 's/\r$//' -e "s/^full address:s:.*/full address:s:$addr:$port/" -e "s/^username:s:.*/username:s:$AH_RDP_USER/" \
        -e 's/$/\r/' docs/agent-host.rdp.example >"$out/$user.rdp"
    case "$AH_RDP_INITIAL_PASSWORD" in *[\"%^\&\|\<\>]*)
        echo "$user の仮のパスワードに、バッチで扱えない文字(\" % ^ & | < >)がある" >&2
        exit 1
        ;;
    esac
    tunnel+=" -L $addr:$port:127.0.0.1:$port"
    creds+="cmdkey /generic:TERMSRV/$addr /user:$AH_RDP_USER /pass:$AH_RDP_INITIAL_PASSWORD >nul"$'\n'
    open+="start \"\" mstsc \"%~dp0$user.rdp\""$'\n'
    del+="cmdkey /delete:TERMSRV/$addr >nul"$'\n'
done
# バッチの文は英語にする(手元の Windows のコード ページに左右されないように)
{
    printf '%s\n' '@echo off' \
        'rem agent-host: release screen check (test VM only). Usage: rdp-check.cmd [ssh-host]' \
        'setlocal' \
        'set HOST=%1' \
        'if "%HOST%"=="" set /p HOST=Agent host name or IP: ' \
        'echo Opening SSH tunnel as sysadmin (enter key passphrase in the new window)...' \
        "start \"agent-host tunnel\" ssh -N$tunnel sysadmin@%HOST%" \
        'echo Press any key after the tunnel window is waiting (no output = connected).' \
        'pause >nul'
    printf '%s' "$creds" "$open"
    printf '%s\n' 'echo Sessions are opening. When done, press any key to remove the saved test credentials.' 'pause >nul'
    printf '%s' "$del"
    printf '%s\n' 'echo Removed. Close the tunnel window to finish.' 'endlocal'
} | sed 's/$/\r/' >"$out/rdp-check.cmd"
chmod 600 "$out"/*
echo "作成した: $out/(手元の Windows に写して rdp-check.cmd を開く。引数はエージェントのホストの名前か IP)"
