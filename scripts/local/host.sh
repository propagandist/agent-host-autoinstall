#!/usr/bin/env bash
# 手元の PC から、動いているホストを扱う(just のレシピから使う)。
#
# 使い方: scripts/local/host.sh <操作> <ホスト> [引数]
#   status  <ホスト>                 置いた版と成功した版・構成・RDP・利用者のセッション・ディスク・メモリ・失敗した unit を見る
#   footprint <ホスト> [秒]          メモリと CPU を、サービス・利用者のセッション・アプリの単位(cgroup)ごとに見る
#                                    (CPU は指定の秒数(既定 30)のあいだの平均。読むだけ、sudo は要らない)
#   facts   <ホスト>                 台帳のための情報を YAML で出す(sudo のパスワードを聞かれる)
#   logs    <ホスト>                 構成・最後の just update・利用者ごとの first-login の記録を見る(sudo のパスワードを聞かれる)
#   verify  <ホスト>                 仕様どおりに構成されているかを確かめる(scripts/verify.sh。何も変えない)
#   verify-rdp <ホスト> [--ask <利用者>] <env.yaml>...  利用者ごとに RDP の認証が通るかを確かめる(FreeRDP)。
#                                    仮のパスワードで確かめる。--ask で、その利用者の今のパスワードを聞いて確かめる。
#                                    ポートに足す数は環境変数 AGENT_HOST_RDP_PORT_OFFSET(試験用の VM は 10000)
#   perf    <ホスト> [日数] [--json]  負荷の履歴と速さの測定をまとめて見る(sudo は要らない)
#   perf-bench <ホスト> [--force]    速さを今すぐ測る(約 3 分。忙しければ測らない。--force で測る)
#   update  <ホスト> <env.yaml>...   スクリプトと env.yaml の変更を反映して構成を再実行する(OS は入れなおさない)
#   backup  <ホスト> [出力ファイル]  移行の書き出し(既定は build/backups/<ホスト>-<日時>.tar.zst)
#   restore <ホスト> <ファイル>      移行の取り込み
# SSH に足すオプションは環境変数 AGENT_HOST_SSH_OPTS(例: 試験用の VM なら "-p 2222 -i build/test/id_ed25519")
set -euo pipefail
# shellcheck source=envs.sh
. "$(dirname "$0")/envs.sh"

usage() { awk 'NR > 1 && /^#/ {sub(/^# ?/, ""); print; next} NR > 1 {exit}' "$0" >&2; exit 2; }
[ $# -ge 2 ] || usage
op="$1"
host="$2"
shift 2
# shellcheck disable=SC2206  # オプションは空白で分けて渡す
ssh_opts=(${AGENT_HOST_SSH_OPTS:-})
target="sysadmin@$host"

# sudo のパスワードを 1 回だけ聞く(標準入力を受け渡しに使う操作では、先頭の 1 行で sudo -S に渡す)。
# 端末がない自動化や試験のときだけ、環境変数 AGENT_HOST_SUDO_PASSWORD を使える(履歴に残さないこと)
ask_password() {
    if [ -n "${AGENT_HOST_SUDO_PASSWORD:-}" ]; then
        PW="$AGENT_HOST_SUDO_PASSWORD"
        return
    fi
    read -rsp "$target の sudo のパスワード: " PW </dev/tty
    echo >&2
}

case "$op" in
status)
    ssh "${ssh_opts[@]}" "$target" '
        if [ -f /opt/agent-host/BUILD-INFO ]; then
            . /opt/agent-host/BUILD-INFO
            echo "置いた版: 道具 $tool${config:+、構成 $config}($built)"
        else echo "置いた版: 記録なし(BUILD-INFO を置く前の版で作った)"; fi
        if [ -f /var/lib/agent-host/BUILD-INFO.ok ]; then
            ( . /var/lib/agent-host/BUILD-INFO.ok; echo "最後に適用に成功した版: 道具 $tool${config:+、構成 $config}($built)" )
        fi
        if [ -f /var/lib/agent-host/provision-incomplete ]; then
            echo "構成: 前回の実行が最後まで終わっていない(失敗か中断。just logs で止まったところを見て、直してから just update)"
        elif [ -f /var/lib/agent-host/provisioned ]; then echo "構成: 済み"
        else echo "構成: 未完了(サービスは $(systemctl is-active agent-host-provision.service))"; fi
        echo "待ち受けているポート(22 と localhost 以外。RDP は利用者ごと): $(ss -tlnH | awk '\''{print $4}'\'' |
            grep -v -E "^(127\.|\[::1\]|\[::ffff:127\.)" | sed "s/.*://" | grep -vx 22 | sort -un | tr "\n" " ")"
        for u in $(getent group agent-host-users | cut -d: -f4 | tr "," " "); do
            s="$(loginctl list-sessions --no-legend | awk -v u="$u" '\''$3 == u && $6 == "user" {print $1; exit}'\'')"
            echo "$u のセッション: $([ -n "$s" ] && echo "あり($s)" || echo "なし")($(systemctl is-active "gnome-headless-session@$u.service" 2>/dev/null || true))"
        done
        df -h / | awk '\''NR == 2 {print "ディスク: " $3 " / " $2 "(" $5 ")"}'\''
        free -h | awk '\''NR == 2 {print "メモリ: 使用 " $3 " / " $2}'\''
        echo "失敗した unit:"; systemctl --failed --no-legend --no-pager | sed "s/^/  /"
    '
    ;;
footprint)
    # システムが使う分を減らすときの物差し(docs/notes.md「システムの資源を減らす」)。cgroup の memory.current は
    # ページキャッシュを含む。利用者は user-<uid>.slice を名前に置き換えて出す
    secs="${1:-30}"
    [[ "$secs" =~ ^[1-9][0-9]*$ ]] || { echo "秒は 1 以上の整数で指定する" >&2; exit 2; }
    # shellcheck disable=SC2029  # 秒の数は手元で確かめてから VM に渡す
    ssh "${ssh_opts[@]}" "$target" "bash -s $secs" <<'EOF'
set -euo pipefail
secs="$1"
cg=/sys/fs/cgroup
echo "== メモリ(MB)"
free -m | awk 'NR <= 3'
zramctl --output NAME,DISKSIZE,DATA,COMPR,TOTAL 2>/dev/null || true
# <cgroup> <CPU の累計 µs> <メモリ>
snap() {
    find "$cg/system.slice" "$cg/user.slice" "$cg/init.scope" -maxdepth 5 -name cpu.stat 2>/dev/null | while read -r f; do
        d="${f%/cpu.stat}"
        printf '%s %s %s\n' "${d#"$cg"/}" "$(sed -n 's/^usage_usec //p' "$f")" "$(cat "$d/memory.current" 2>/dev/null || echo 0)"
    done
}
names="$(getent passwd | awk -F: '$3 >= 1000 || $1 ~ /^gdm/ {print $3, $1}')"
a="$(snap)"; sleep "$secs"; b="$(snap)"
echo
echo "== cgroup ごと(メモリ 8MB 以上か CPU 0.5% 以上。CPU は ${secs} 秒の平均、1 コア = 100%)"
printf '%8s %7s  %s\n' MB CPU% cgroup
awk -v secs="$secs" -v names="$names" '
    BEGIN { n = split(names, kv, "\n"); for (i = 1; i <= n; i++) { split(kv[i], p, " "); user[p[1]] = p[2] } }
    NR == FNR { cpu0[$1] = $2; next }
    {
        mb = $3 / 1048576; pct = ($2 - cpu0[$1]) / (secs * 10000)
        if (mb < 8 && pct < 0.5) next
        path = $1
        if (match(path, /user-[0-9]+\.slice/)) {
            uid = substr(path, RSTART + 5, RLENGTH - 11)
            if (uid in user) gsub("user-" uid "\\.slice", "[" user[uid] "]", path)
        }
        printf "%8.0f %7.1f  %s\n", mb, pct, path
    }' <(printf '%s\n' "$a") <(printf '%s\n' "$b") | sort -k3
echo
echo "== プロセス(RSS の上位 20。共有の分を重ねて数える)"
ps -eo rss=,user=,comm= --sort=-rss | head -20 | awk '{printf "%8.0f  %-12s %s\n", $1 / 1024, $2, $3}'
echo
echo "== タイマー($(systemctl list-timers --all --no-legend | wc -l) 個)"
systemctl list-timers --all --no-legend --no-pager | awk '{print "  " $(NF - 1)}' | sort
EOF
    ;;
facts)
    # 台帳(構成リポジトリの docs/inventory.md など)に写すための情報。秘密情報は出さない
    ask_password
    # 標準入力の先頭の 1 行は sudo のパスワード、残りは bash に渡すスクリプト
    {
        printf '%s\n' "$PW"
        cat <<'EOF'
set -u
dmi() { cat "/sys/class/dmi/id/$1" 2>/dev/null | tr -d '\n' || true; }
q() { printf '"%s"' "$(printf '%s' "$1" | sed 's/["\\]/\\&/g')"; }
echo "hostname: $(q "$(hostname)")"
if [ -f /opt/agent-host/BUILD-INFO ]; then
    . /opt/agent-host/BUILD-INFO
    echo "build:"
    echo "  tool: $(q "$tool")"
    echo "  config: $(q "$config")"
    echo "  env: $(q "$env")"
    echo "  built: $(q "$built")"
fi
echo "machine:"
echo "  vendor: $(q "$(dmi sys_vendor)")"
echo "  product: $(q "$(dmi product_name)")"
echo "  serial: $(q "$(dmi product_serial)")"
echo "  bios: $(q "$(dmi bios_version) ($(dmi bios_date))")"
echo "  cpu: $(q "$(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -1)($(nproc) スレッド)")"
echo "  memory: $(q "$(free -h | awk 'NR==2 {print $2}')")"
echo "disks:"
lsblk -dno NAME,SIZE,MODEL -e 7,11 | while read -r name size model; do
    case "$name" in zram*) continue ;; esac  # メモリ上のスワップ
    echo "  - $(q "$name $size ${model:-}")"
done
echo "network:"
for dev in $(ls /sys/class/net); do
    [ "$dev" = lo ] && continue
    mac="$(cat "/sys/class/net/$dev/address")"
    ips="$(ip -4 -o addr show dev "$dev" | awk '{printf "%s ", $4}')"
    echo "  - $(q "$dev $mac ${ips% }")"
done
. /etc/os-release
echo "os: $(q "$PRETTY_NAME (kernel $(uname -r))")"
echo "ssh_host_key: $(q "$(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}')")"
echo "rdp_certs:"
for u in $(getent group agent-host-users | cut -d: -f4 | tr "," " "); do
    crt="$(getent passwd "$u" | cut -d: -f6)/.local/share/gnome-remote-desktop/tls.crt"
    if [ -f "$crt" ]; then
        echo "  $u: $(q "$(openssl x509 -in "$crt" -noout -fingerprint -sha256 | cut -d= -f2)")"
    fi
done
EOF
    } | ssh "${ssh_opts[@]}" "$target" 'sudo -S -p "" bash -s'
    unset PW
    ;;
verify)
    # 手元の scripts/verify.sh を流す(ホストに置いた版が古くても、今の検査で確かめる)。固定の版はホストの post-install/ と比べる
    ask_password
    { printf '%s\n' "$PW"; cat "$(dirname "$0")/../verify.sh"; } | ssh "${ssh_opts[@]}" "$target" 'sudo -S -p "" bash -s'
    unset PW
    ;;
verify-rdp)
    make_run_dir
    pw_file=-
    if [ "${1:-}" = --ask ]; then
        [ $# -ge 2 ] || { echo "--ask のあとに利用者の名前を書く" >&2; exit 2; }
        read -rsp "$2 の今の RDP のパスワード: " rdp_pw </dev/tty
        echo
        pw_file="$RUN_DIR/rdp-password"
        (umask 077 && printf '%s\t%s\n' "$2" "$rdp_pw" >"$pw_file")
        unset rdp_pw
        shift 2
    fi
    [ $# -ge 1 ] || { echo "env.yaml を指定する(RDP の認証情報を読む)" >&2; exit 2; }
    copy_envs "$@"
    scripts/local/in-ubuntu.sh "freerdp3-x11 python3-yaml" "xfreerdp3 python3" \
        env AGENT_HOST_RDP_PORT_OFFSET="${AGENT_HOST_RDP_PORT_OFFSET:-0}" \
        bash scripts/local/rdp-auth.sh "$host" "$pw_file" "${ENV_FILES[@]}"
    ;;
logs)
    ssh -t "${ssh_opts[@]}" "$target" '
        echo "--- 初回の構成"; sudo journalctl -u agent-host-provision.service -o cat --no-pager | grep -E "^\[agent-host\]|注意|^(E|W):" | tail -20
        if sudo test -f /var/log/agent-host-update.log; then
            echo "--- 最後の just update(/var/log/agent-host-update.log の最後)"; sudo tail -25 /var/log/agent-host-update.log
        fi
        for u in $(getent group agent-host-users | cut -d: -f4 | tr "," " "); do
            echo "--- $u の first-login"; sudo tail -5 "$(getent passwd "$u" | cut -d: -f6)/.local/state/agent-host/first-login.log"
            echo "--- $u のセッション"; sudo journalctl -u "gnome-headless-session@$u.service" -o cat --no-pager | tail -5
        done
    '
    ;;
perf)
    report_args=()
    for a in "$@"; do
        case "$a" in
        --json) report_args+=(--json) ;;
        *[!0-9]* | "") echo "日数か --json を指定する: $a" >&2; exit 2 ;;
        *) report_args+=(--days "$a") ;;
        esac
    done
    # shellcheck disable=SC2029  # 渡すのは、上で確かめた日数と --json だけ
    ssh "${ssh_opts[@]}" "$target" /usr/local/bin/agent-host-perf report "${report_args[@]}"
    ;;
perf-bench)
    case "${1:-}" in
    "" | --force) ;;
    *) echo "指定できるのは --force だけ: $1" >&2; exit 2 ;;
    esac
    ask_password
    # shellcheck disable=SC2029  # 渡すのは、上で確かめた --force だけ
    printf '%s\n' "$PW" | ssh "${ssh_opts[@]}" "$target" "sudo -S -p '' /usr/local/bin/agent-host-perf bench ${1:-}"
    unset PW
    ;;
update)
    [ $# -ge 1 ] || { echo "env.yaml を指定する" >&2; exit 2; }
    copy_envs "$@"
    write_build_info "$@"
    tmp="$RUN_DIR/stage"
    mkdir -p "$tmp"
    scripts/local/in-ubuntu.sh python3-yaml python3 \
        bash scripts/stage.sh --build-info "$RUN_DIR/BUILD-INFO" "${ENV_FILES[@]}" "$tmp" >/dev/null
    # 別のホストの env.yaml を流さないよう、重ねた結果のホスト名を確かめる
    want="$(sed -n "s/^AH_HOSTNAME=//p" "$tmp/agent-host/env.sh" | tr -d "'")"
    have="$(ssh "${ssh_opts[@]}" "$target" hostname)"
    [ "$want" = "$have" ] || { echo "env.yaml のホスト名($want)と、つないだホスト($have)が違う" >&2; exit 1; }
    ask_password
    # 今の /opt/agent-host は /opt/agent-host.prev に残す(戻すときに使う)
    { printf '%s\n' "$PW"; tar -C "$tmp" -czf - agent-host; } |
        ssh "${ssh_opts[@]}" "$target" 'sudo -S -p "" bash -c "
            set -euo pipefail
            t=\$(mktemp -d); tar -xzf - -C \$t
            rm -rf /opt/agent-host.prev; mv /opt/agent-host /opt/agent-host.prev; mv \$t/agent-host /opt/agent-host
            chown -R root:root /opt/agent-host; chmod -R u=rwX,go=rX /opt/agent-host
            chmod 600 /opt/agent-host/env.sh /opt/agent-host/sysadmin_authorized_keys /opt/agent-host/users/*; chmod 700 /opt/agent-host/users
            DEBIAN_FRONTEND=noninteractive /opt/agent-host/provision.sh 2>&1 | tee /var/log/agent-host-update.log |
                grep -E \"^\[agent-host\]|注意|^(E|W):\"
        "'
    unset PW
    # sysadmin の SSH の鍵は env.yaml の内容に置き換わる(10-users.sh)。今の鍵で入りなおせるかを確かめる
    if ! ssh "${ssh_opts[@]}" "$target" true; then
        echo "注意: 反映のあと、今の鍵で $target に入れない。env.yaml の sysadmin.ssh_authorized_keys に、" >&2
        echo "      この PC の鍵が入っているかを確かめる(入れなければ、ホストの画面から ~sysadmin/.ssh/authorized_keys を直す)" >&2
        exit 1
    fi
    ;;
backup)
    out="$(resolve_path "${1:-build/backups/$host-$(date +%Y%m%d-%H%M).tar.zst}")"
    mkdir -p "$(dirname "$out")"
    ask_password
    (umask 077; printf '%s\n' "$PW" | ssh "${ssh_opts[@]}" "$target" 'sudo -S -p "" agent-host-backup' >"$out")
    unset PW
    echo "書き出した: $out(ログインの情報が入る。暗号化された場所に移し、取り込んだら消す)" >&2
    ;;
restore)
    file="$(resolve_path "${1:?取り込むファイルを指定する}")"
    [ -f "$file" ] || { echo "$file がない" >&2; exit 1; }
    ask_password
    { printf '%s\n' "$PW"; cat "$file"; } | ssh "${ssh_opts[@]}" "$target" 'sudo -S -p "" agent-host-restore'
    unset PW
    echo "再起動して反映する: ssh -t $target sudo systemctl reboot" >&2
    ;;
*)
    usage
    ;;
esac
