#!/usr/bin/env bash
# Windows 11 の VM(QEMU/KVM)を立て、エージェントが ssh と画面の撮影で Windows の側を確かめられるようにする。
# 確かめたいのは、手元の PC が Windows のときに当たること(リモート デスクトップ接続でホストにつなぐ、Git Bash で just)。
# 評価版の ISO(90 日)で、無人で入れる(scripts/local/win-vm/ の autounattend.xml と setup.ps1)。
# Secure Boot(OVMF の Microsoft の鍵入り)と TPM 2.0(swtpm)を付け、Windows 11 の要件を外さずに入れる。
# ディスクは SATA、NIC は e1000e(Windows に元からあるドライバー。virtio のドライバーを取らずに済む)。
#
# 使い方: scripts/local/win-vm.sh <コマンド> [引数](just win-vm)
#   up                VM を立てる。ディスクがなければ ISO から入れ、ssh でつながるまで待つ(初回は 1〜2 時間)
#   reinstall         ディスクを消して入れなおす(VM の中身はすべて消える)
#   down              シャットダウンする(ssh と ACPI。5 分で止まらなければ強制で切る)
#   status            動いているか、ssh でつながるか
#   ssh [コマンド]    VM に ssh する(既定のシェルは PowerShell)
#   screenshot [PNG]  画面を撮る(既定は build/win-vm/<名前>/screen.png)
#   keys <qcode>...   キーを送る(QEMU の qcode。同時押しは ctrl-alt-delete のように - でつなぐ。
#                     日本語キーボードの半角/全角は grave_accent、変換は henkan、無変換は muhenkan)
#   type <文字列>     英数字と記号を打つ(日本語キーボード 106 の配列の qcode に直して送る。半角の英数のモードで使う)
#   click <x> <y>     画面のその位置(screenshot の画像の座標)を左クリックする(USB のタブレット)
#   gui <プログラム> [引数]  ログインしている利用者の画面で動かす(タスク スケジューラ。ssh で動かしたものは画面に出ないため)
# 環境変数(括弧内は既定):
#   AGENT_HOST_WIN_NAME     VM の名前(win11)。build/win-vm/<名前>/ にディスクなどを置く
#   AGENT_HOST_WIN_ISO      Windows の ISO(なければ AGENT_HOST_WIN_ISO_URL から ~/.cache/agent-host/win/ に取る)
#   AGENT_HOST_WIN_ISO_URL  ISO を取る URL(Windows 11 Enterprise 評価版の日本語。Microsoft Evaluation Center の
#                           go.microsoft.com/fwlink/?linkid=2382604。新しい版が出ると中身が変わるので、取ったファイルの名前で版を記録する)
#   AGENT_HOST_WIN_CPUS     CPU の数(4)
#   AGENT_HOST_WIN_MEMORY   メモリ(MB。6144。Windows 11 の要件は 4GB 以上)
#   AGENT_HOST_WIN_DISK     ディスクの大きさ(80G。要件は 64GB 以上。qcow2 なので使った分だけ取る)
#   AGENT_HOST_WIN_SSH_PORT VM の SSH を転送する手元のポート(2322。ほかの利用者と取り合うなら変える)
#   AGENT_HOST_WIN_TIMEOUT  入れはじめてから ssh でつながるまで待つ時間(分。180。HDD のホストで 45 分〜1 時間 50 分かかった。ホストの重さで変わる)
#   AGENT_HOST_WIN_VNC      VNC で画面を出す(例: 127.0.0.1:5 で 5905 を待ち受ける。既定は出さない)
#   SWTPM                   swtpm のパス(PATH の swtpm。env.yaml の vm で入る)
# VM から手元(このホスト)へは 10.0.2.2 でつながる(QEMU の NAT)。たとえば just vm-test の VM の RDP は 10.0.2.2:13389。
# shellcheck disable=SC2054  # QEMU の引数は , でつなぐ
set -euo pipefail
cd "$(dirname "$0")/../.."

name="${AGENT_HOST_WIN_NAME:-win11}"
iso_url="${AGENT_HOST_WIN_ISO_URL:-https://go.microsoft.com/fwlink/?linkid=2382604&clcid=0x411&culture=ja-jp&country=jp}"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/agent-host/win"
cpus="${AGENT_HOST_WIN_CPUS:-4}"
memory="${AGENT_HOST_WIN_MEMORY:-6144}"
disk_size="${AGENT_HOST_WIN_DISK:-80G}"
ssh_port="${AGENT_HOST_WIN_SSH_PORT:-2322}"
timeout_min="${AGENT_HOST_WIN_TIMEOUT:-180}"
swtpm="${SWTPM:-$(command -v swtpm || true)}"
user=tester
# OpenSSH サーバー(Win32-OpenSSH の MSI。公式の版はどれも Preview の名前で出ている)。Windows の機能の追加(Windows Update から取る)
# では、入れたばかりの VM で 100 分かかったので、手元で取って USB のディスクで渡す
openssh_ver=10.4.0.0
openssh_url="https://github.com/PowerShell/Win32-OpenSSH/releases/download/${openssh_ver}p1-Preview/OpenSSH-Win64-v$openssh_ver.msi"
openssh_sha256=788d8643464a01eb63640a2fd746f9ed23d106b5a901a35f88dc8cd40e446ac9
# -daemonize のあとは作業ディレクトリが変わりうるので、パスは絶対にする
qdir="$PWD/build/win-vm/$name"
key="$qdir/id_ed25519"
# UNIX のソケットのパスは 108 字まで。リポジトリが深い場所にあっても収まるよう、実行時のディレクトリに置く
sockdir="${XDG_RUNTIME_DIR:-/tmp}/agent-host-win-vm-$(id -u)-$name"
qmp_sock="$sockdir/qmp.sock"
tpm_sock="$sockdir/tpm.sock"
ovmf_code=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd
ovmf_vars=/usr/share/OVMF/OVMF_VARS_4M.ms.fd

step() { printf '\n=== %s (%s)\n' "$1" "$(date +%H:%M:%S)"; }
die() { echo "$*" >&2; exit 1; }

need_tools() {
    command -v qemu-system-x86_64 >/dev/null || die "qemu-system-x86_64 がない(env.yaml の vm を true にして just update)"
    [ -n "$swtpm" ] && [ -x "$swtpm" ] || die "swtpm がない(env.yaml の vm を true にして just update。SWTPM でパスを指定できる)"
    [ -f "$ovmf_code" ] && [ -f "$ovmf_vars" ] || die "$ovmf_code か $ovmf_vars がない(ovmf-generic)"
    if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
        # kvm に入れたあと、まだ新しいログインをしていない。グループが効いていればそれで実行しなおす(vm-test.sh と同じ)
        if [ -z "${AGENT_HOST_VM_SG:-}" ] && command -v sg >/dev/null && getent group kvm | cut -d: -f4 | tr , '\n' | grep -qx "$(id -un)"; then
            echo "kvm のグループが今のセッションに効いていないので、sg kvm で実行しなおす" >&2
            exec env AGENT_HOST_VM_SG=1 sg kvm -c "$(printf '%q ' "$PWD/scripts/local/win-vm.sh" "${ARGV[@]}")"
        fi
        die "/dev/kvm を読み書きできない(kvm のグループに入っていない。env.yaml の vm)"
    fi
}

qmp() { python3 -I scripts/local/qmp.py "$qmp_sock" "$@"; }
pid_of() { cat "$1" 2>/dev/null || true; }
alive() { # alive <pid のファイル> <comm の頭>
    local pid
    pid="$(pid_of "$1")"
    [ -n "$pid" ] && [ -d "/proc/$pid" ] && [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" == "$2"* ]]
}
running() { alive "$qdir/qemu.pid" qemu; }
port_busy() { timeout 2 bash -c "</dev/tcp/127.0.0.1/$1" 2>/dev/null; }

ssh_opts=(-p "$ssh_port" -i "$key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
    -o ConnectTimeout=10 -o BatchMode=yes)
# コマンドを渡したときは、出力を UTF-8 にする(既定はシステムのコードページ。日本語では CP932 で、手元で化ける)
# shellcheck disable=SC2029  # コマンドは手元で組み立てて VM に渡す
win_ssh() {
    if [ $# -gt 0 ]; then
        ssh "${ssh_opts[@]}" "$user@127.0.0.1" "[Console]::OutputEncoding = [Text.Encoding]::UTF8; $*"
    else
        ssh "${ssh_opts[@]}" "$user@127.0.0.1"
    fi
}

# ISO がなければ取る。URL の転送先のファイルの名前(版が入る)で置き、途中で切れても続きから取る
find_iso() {
    if [ -n "${AGENT_HOST_WIN_ISO:-}" ]; then
        [ -f "$AGENT_HOST_WIN_ISO" ] || die "$AGENT_HOST_WIN_ISO がない"
        iso="$(realpath "$AGENT_HOST_WIN_ISO")"
        return
    fi
    local real file
    real="$(curl -fsSIL -o /dev/null -w '%{url_effective}' "$iso_url")" || die "$iso_url の転送先を引けない"
    file="$(basename "${real%%\?*}")"
    case "$file" in *.iso) ;; *) die "$iso_url の転送先が ISO でない: $real" ;; esac
    iso="$cache/$file"
    if [ ! -f "$iso" ]; then
        mkdir -p "$cache"
        step "ISO を取る: $file(数 GB。時間がかかる)"
        curl -fL -C - --retry 5 -o "$iso.part" "$real"
        mv "$iso.part" "$iso"
    fi
}

# 応答ファイルと setup.ps1 と公開鍵を、USB のディスクにするディレクトリにそろえる。パスワードと鍵は初回に作って残す
prepare_unattend() {
    mkdir -p "$qdir/unattend"
    chmod 700 "$qdir"
    [ -f "$key" ] || ssh-keygen -q -t ed25519 -N '' -C "win-vm-$name" -f "$key"
    # tr </dev/urandom | head は pipefail で SIGPIPE になるので、python で作る
    [ -f "$qdir/password" ] || (umask 077 && python3 -I -c 'import secrets, string; a = string.ascii_letters + string.digits; print("".join(secrets.choice(a) for _ in range(20)), end="")' >"$qdir/password")
    local pw computer
    pw="$(cat "$qdir/password")"
    computer="$(printf 'AHWIN-%s' "$name" | tr '[:lower:]' '[:upper:]' | tr -dc 'A-Z0-9-' | cut -c1-15)"
    sed -e "s/@USER@/$user/g" -e "s/@PASSWORD@/$pw/g" -e "s/@COMPUTER@/$computer/g" \
        scripts/local/win-vm/autounattend.xml >"$qdir/unattend/autounattend.xml"
    # Windows PowerShell 5.1 は BOM のない .ps1 をシステムのコードページ(日本語では CP932)で読むので、BOM を付ける
    { printf '\xef\xbb\xbf'; cat scripts/local/win-vm/setup.ps1; } >"$qdir/unattend/setup.ps1"
    cp "$key.pub" "$qdir/unattend/authorized_keys"
    local msi="$cache/OpenSSH-Win64-v$openssh_ver.msi"
    if [ ! -f "$msi" ]; then
        mkdir -p "$cache"
        curl -fsSL --retry 5 -o "$msi.part" "$openssh_url"
        mv "$msi.part" "$msi"
    fi
    echo "$openssh_sha256  $msi" | sha256sum -c --quiet - || { rm -f "$msi"; die "$msi の sha256 が合わない"; }
    rm -f "$qdir/unattend/"OpenSSH-Win64-*.msi
    cp "$msi" "$qdir/unattend/"
}

start_tpm() {
    alive "$qdir/swtpm.pid" swtpm && return 0
    mkdir -p "$qdir/tpm" "$sockdir"
    rm -f "$tpm_sock"
    # --terminate: QEMU が切れたら swtpm も終わる。状態は $qdir/tpm に残る(BitLocker などの鍵もここ)
    "$swtpm" socket --tpm2 --tpmstate "dir=$qdir/tpm" --ctrl "type=unixio,path=$tpm_sock" \
        --terminate --daemon --pid "file=$qdir/swtpm.pid" --log "file=$qdir/swtpm.log"
    for _ in $(seq 20); do [ -S "$tpm_sock" ] && return 0; sleep 0.5; done
    die "swtpm が待ち受けない($qdir/swtpm.log)"
}

# start [<ISO>]: ディスクを先に、ISO を後に起動の順に入れる。空のディスクからは起動できないので ISO から入る
start() {
    running && { echo "もう動いている(PID $(pid_of "$qdir/qemu.pid"))"; return 0; }
    if port_busy "$ssh_port"; then die "手元のポート $ssh_port が使われている(AGENT_HOST_WIN_SSH_PORT で変える)"; fi
    start_tpm
    rm -f "$qmp_sock"
    # ISO から入れる間は VM から外へ出さない(restrict=on。手元からの ssh の転送は効く)。OOBE が更新を取りに行く段階で
    # 「問題が発生しました(OOBEZDP)」と出て止まったため。入れおわったら止めて、外へ出られるようにして立てなおす
    local restrict=off display=(-display none)
    [ -n "${1:-}" ] && restrict=on
    [ -n "${AGENT_HOST_WIN_VNC:-}" ] && display=(-display none -vnc "${AGENT_HOST_WIN_VNC}")
    local args=(
        -name "$name" -enable-kvm
        # Secure Boot の OVMF は SMM が要る。pflash の書き込みを SMM に限る
        -machine q35,smm=on -global driver=cfi.pflash01,property=secure,value=on
        -cpu host,hv_relaxed,hv_spinlocks=0x1fff,hv_vapic,hv_time -smp "$cpus" -m "$memory" -rtc base=localtime
        -drive "if=pflash,format=raw,readonly=on,file=$ovmf_code"
        -drive "if=pflash,format=raw,file=$qdir/OVMF_VARS.fd"
        -chardev "socket,id=chrtpm,path=$tpm_sock" -tpmdev emulator,id=tpm0,chardev=chrtpm -device tpm-tis,tpmdev=tpm0
        # q35 の SATA(AHCI)。ディスクは cache=unsafe(試験用で、ホストが落ちて壊れてもよい。HDD でも速く入る。#66)
        -drive "if=none,id=disk,format=qcow2,cache=unsafe,discard=unmap,file=$qdir/disk.qcow2"
        -device "ide-hd,drive=disk,bus=ide.0,bootindex=1"
        -netdev "user,id=net0,restrict=$restrict,hostfwd=tcp:127.0.0.1:$ssh_port-:22" -device e1000e,netdev=net0
        -device qemu-xhci -device usb-tablet -device VGA,vgamem_mb=64
        "${display[@]}" -qmp "unix:$qmp_sock,server=on,wait=off"
        -daemonize -pidfile "$qdir/qemu.pid"
    )
    if [ -n "${1:-}" ]; then
        args+=(-drive "if=none,id=cd,media=cdrom,readonly=on,file=$1" -device "ide-cd,drive=cd,bus=ide.1,bootindex=2")
        # 応答ファイルは USB のディスクで渡す(ディレクトリを FAT に見せる。読むだけ)。Setup は取り外しのできるメディアの
        # 直下だけを探すので removable=on にする(付けないと固定のディスクに見え、読まれずに言語の画面で止まった)
        args+=(-drive "if=none,id=unattend,format=raw,readonly=on,file=fat:$qdir/unattend" -device usb-storage,drive=unattend,removable=on)
    fi
    qemu-system-x86_64 "${args[@]}"
    echo "QEMU を起動した(PID $(pid_of "$qdir/qemu.pid"))"
}

# ISO の起動は「Press any key to boot from CD or DVD」で数秒待つので、そのあいだキーを送りつづける
press_boot_key() {
    for _ in $(seq 20); do
        qmp '{"execute":"send-key","arguments":{"keys":[{"type":"qcode","data":"spc"}]}}' >/dev/null 2>&1 || true
        sleep 1
    done
}

wait_ssh() {
    local deadline=$((SECONDS + timeout_min * 60)) n=0
    step "ssh でつながるのを待つ(最大 $timeout_min 分。画面は just win-vm screenshot)"
    until win_ssh 'Test-Path C:\agent-host\setup.done' 2>/dev/null | grep -q True; do
        running || die "QEMU が止まった"
        [ $SECONDS -lt $deadline ] || die "$timeout_min 分たってもつながらない(just win-vm screenshot で画面を見る)"
        n=$((n + 1))
        # 10 分ごとに画面を残す(どこで止まったかを後から見るため)
        if [ $((n % 20)) -eq 0 ]; then screenshot "$qdir/progress-$(date +%H%M).png" >/dev/null 2>&1 || true; fi
        sleep 30
    done
    # shellcheck disable=SC2016  # PowerShell の $_ は VM の側で展開する
    echo "つながった: $(win_ssh '(Get-CimInstance Win32_OperatingSystem | ForEach-Object { $_.Caption + " " + $_.Version })')"
}

install() {
    find_iso
    prepare_unattend
    step "入れる: $(basename "$iso")"
    rm -f "$qdir/disk.qcow2" "$qdir/OVMF_VARS.fd"
    rm -rf "$qdir/tpm"
    qemu-img create -q -f qcow2 "$qdir/disk.qcow2" "$disk_size"
    cp "$ovmf_vars" "$qdir/OVMF_VARS.fd"
    basename "$iso" >"$qdir/iso-name"
    start "$iso"
    press_boot_key
    wait_ssh
    step "ISO と応答ファイルを外し、外へ出られるようにして立てなおす"
    down
    start
    wait_ssh
}

screenshot() {
    local out
    out="$(realpath -m "${1:-$qdir/screen.png}")"
    running || die "VM が動いていない"
    qmp "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$out\",\"format\":\"png\"}}" >/dev/null
    echo "$out"
}

# keys a b ctrl-alt-delete: 1 つずつ(- でつないだものは同時に)押して離す
send_keys() {
    local k json
    for k in "$@"; do
        json="$(printf '%s' "$k" | tr '-' '\n' | sed 's/.*/{"type":"qcode","data":"&"}/' | paste -sd, -)"
        qmp "{\"execute\":\"send-key\",\"arguments\":{\"keys\":[$json]}}" >/dev/null
        sleep 0.1
    done
}

# 文字を日本語キーボード(106/109)の qcode に直す。この VM は 106 で入れる(autounattend.xml の LayeredDriver)。
# QEMU の qcode は US の配列のキーの名前なので、記号は 106 で同じ字が出るキーを選ぶ(: は apostrophe、\ は ro など)
type_text() {
    local s="$1" c i keys=()
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
        [a-z0-9]) keys+=("$c") ;;
        [A-Z]) keys+=("shift-$(printf '%s' "$c" | tr '[:upper:]' '[:lower:]')") ;;
        ' ') keys+=(spc) ;;
        .) keys+=(dot) ;;
        ,) keys+=(comma) ;;
        /) keys+=(slash) ;;
        \\) keys+=(ro) ;;
        _) keys+=(shift-ro) ;;
        :) keys+=(apostrophe) ;;
        \;) keys+=(semicolon) ;;
        @) keys+=(bracket_left) ;;
        '"') keys+=(shift-2) ;;
        "'") keys+=(shift-7) ;;
        '|') keys+=(shift-yen) ;;
        '=') keys+=(shift-minus) ;;
        '>') keys+=(shift-dot) ;;
        '<') keys+=(shift-comma) ;;
        '&') keys+=(shift-6) ;;
        '(') keys+=(shift-8) ;;
        ')') keys+=(shift-9) ;;
        '*') keys+=(shift-apostrophe) ;;
        '+') keys+=(shift-semicolon) ;;
        '$') keys+=(shift-4) ;;
        '%') keys+=(shift-5) ;;
        -) keys+=(minus) ;;
        *) die "打てない文字: $c" ;;
        esac
    done
    send_keys "${keys[@]}"
}

# click <x> <y>: 画像の座標を、タブレットの絶対座標(0〜32767)に直して押して離す
click() {
    local w h ax ay
    read -r w h < <(python3 -I -c 'import struct, sys; d = open(sys.argv[1], "rb").read(24); print(*struct.unpack(">II", d[16:24]))' "$(screenshot "$qdir/.click.png")")
    ax=$(($1 * 32767 / (w - 1)))
    ay=$(($2 * 32767 / (h - 1)))
    local move="{\"type\":\"abs\",\"data\":{\"axis\":\"x\",\"value\":$ax}},{\"type\":\"abs\",\"data\":{\"axis\":\"y\",\"value\":$ay}}"
    qmp "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[$move]}}" \
        "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"btn\",\"data\":{\"down\":true,\"button\":\"left\"}}]}}" >/dev/null
    sleep 0.1
    qmp "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"btn\",\"data\":{\"down\":false,\"button\":\"left\"}}]}}" >/dev/null
}

# 画面に出すコマンドは、ログインしている利用者の対話のセッションで動かす(タスク スケジューラの Interactive)。
# ssh で動かしたものは画面のないセッションで動き、画面に出ない。タスクを消すと動いているものも終わるので、
# 消すのは次に動かす前にする。gui <プログラム> [引数]
gui() {
    [ $# -ge 1 ] || die "動かすプログラムを渡す"
    local exe="$1" arg=""
    shift
    [ $# -gt 0 ] && arg="-Argument '$*'"
    win_ssh "Get-ScheduledTask -TaskName agent-host-gui -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:\$false;" \
        "\$a = New-ScheduledTaskAction -Execute '$exe' $arg;" \
        "\$p = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest;" \
        "Register-ScheduledTask -TaskName agent-host-gui -Action \$a -Principal \$p -Force | Out-Null; Start-ScheduledTask agent-host-gui"
}

down() {
    running || { echo "動いていない"; return 0; }
    # ACPI の電源ボタンだけでは、2 分たっても止まらないことがあった(ログインしている利用者がいるため、と見ている。
    # 未確認)。ssh でつながれば Windows に止めさせ、つながらないときのために電源ボタンも送る
    # 止まる途中で接続が黙るので、応答がなければ 15 秒で切る
    ssh "${ssh_opts[@]}" -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "$user@127.0.0.1" 'Stop-Computer -Force' \
        >/dev/null 2>&1 || true
    qmp '{"execute":"system_powerdown"}' >/dev/null || true
    local stopped=
    for _ in $(seq 300); do running || { stopped=1; break; }; sleep 1; done
    if [ -z "$stopped" ]; then
        echo "5 分たっても止まらないので、強制で切る" >&2
        kill -KILL "$(pid_of "$qdir/qemu.pid")"
    fi
    # swtpm は QEMU が切れると終わる(--terminate)。すぐ立てなおすときに、終わりかけの swtpm につながないよう待つ
    for _ in $(seq 20); do alive "$qdir/swtpm.pid" swtpm || break; sleep 0.5; done
    echo "止まった"
}

ARGV=("$@")
cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
up)
    need_tools
    if [ -f "$qdir/disk.qcow2" ] && [ -f "$qdir/install.done" ]; then
        start
        wait_ssh
    else
        install
        touch "$qdir/install.done"
    fi
    ;;
reinstall)
    need_tools
    down
    rm -f "$qdir/install.done"
    install
    touch "$qdir/install.done"
    ;;
down) down ;;
status)
    if running; then
        echo "動いている(PID $(pid_of "$qdir/qemu.pid")、ISO: $(cat "$qdir/iso-name" 2>/dev/null || echo 不明))"
        qmp '{"execute":"query-status"}'
        if win_ssh 'hostname' 2>/dev/null; then echo "ssh でつながる(127.0.0.1:$ssh_port)"; else echo "ssh ではまだつながらない"; fi
    else
        echo "動いていない"
    fi
    ;;
ssh) win_ssh "$@" ;;
screenshot) screenshot "$@" ;;
keys) [ $# -ge 1 ] || die "送るキーを渡す"; send_keys "$@" ;;
type) [ $# -eq 1 ] || die "打つ文字列を 1 つ渡す"; type_text "$1" ;;
click) [ $# -eq 2 ] || die "x と y を渡す"; click "$1" "$2" ;;
gui) gui "$@" ;;
*)
    sed -n '8,20p' "$0" >&2
    exit 2
    ;;
esac
