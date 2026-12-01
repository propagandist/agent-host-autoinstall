#!/usr/bin/env bash
# ホストが仕様どおりに構成されているかを、機械的に確かめる(読むだけで、何も変えない)。
# 例外は利用者ごとの rootless Docker で hello-world を動かすこと(手元になければ取得し、終わったら消して戻す)。
# 固定した版は、このホストの /opt/agent-host/post-install/ に書いてある値と比べる(入れた版と、入れるはずの版が合っているか)。
# env.yaml の選択(editors・agents・clouds など)は /opt/agent-host/env.sh から、利用者ごとの値は users/<名前>.env から読む。
# 利用者(env.yaml の users)ごとの検査は、1 人ずつ「利用者 <名前>」の節に出る。
#
# 使い方: sudo /opt/agent-host/verify.sh(手元からは just verify <ホスト>)
# 結果: 1 項目 1 行で ✓ か ✗。✗ が 1 つでもあれば終了コード 1
set -euo pipefail

AH_ROOT=/opt/agent-host
AH_USERS_GROUP=agent-host-users
export LC_ALL=C.UTF-8

[ "$(id -u)" = 0 ] || { echo "root で実行する(sudo)" >&2; exit 2; }
[ -r "$AH_ROOT/env.sh" ] || { echo "$AH_ROOT/env.sh がない(このホストは agent-host-autoinstall で作られていない)" >&2; exit 2; }
# shellcheck source=/dev/null
. "$AH_ROOT/env.sh"

passed=0
failed=0
section() { printf '\n[%s]\n' "$1"; }
ok() { passed=$((passed + 1)); printf '  ✓ %s\n' "$1"; }
ng() { failed=$((failed + 1)); printf '  ✗ %s%s\n' "$1" "${2:+: $2}"; }
# check <説明> <コマンド...>: コマンドが成功すれば ✓
check() {
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then ok "$desc"; else ng "$desc"; fi
}
# eq <説明> <実際の値> <期待する値>
eq() {
    if [ "$2" = "$3" ]; then ok "$1"; else ng "$1" "「$2」(期待は「$3」)"; fi
}

# post-install/ に書いてある固定の版(NAME=値 の行)
pin() { sed -n "s/^$1=//p" "$AH_ROOT"/post-install/*.sh | head -1 | tr -d '"'; }
# post-install/ に書いてある並び(NAME=( ... ) の中。コメントは除く)
pin_list() {
    awk -v name="$1=(" 'index($0, name) == 1 {on = 1; sub(/^[^(]*\(/, "")}
        on {sub(/#.*/, ""); done = sub(/\).*/, ""); print; if (done) exit}' "$AH_ROOT"/post-install/*.sh |
        tr -s ' \t' '\n' | sed '/^$/d'
}
selected() { [[ " $1 " == *" $2 "* ]]; }
installed() { dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null | grep -q '^ii'; }
dpkg_ver() { dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true; }
holds="$(apt-mark showhold 2>/dev/null || true)"
held() { grep -qx "$1" <<<"$holds"; }
# パッケージが固定の版で入り、hold されている
pkg_pinned() {
    local pkg="$1" want="$2" have
    have="$(dpkg_ver "$pkg")"
    if [ "$have" != "$want" ]; then
        ng "$pkg $want" "入っているのは「${have:-なし}」"
    elif ! held "$pkg"; then
        ng "$pkg $want" "hold されていない"
    else
        ok "$pkg $want(hold)"
    fi
}
# コマンドの版の表示に、期待する文字列が入っている
cmd_ver() {
    local desc="$1" want="$2" have
    shift 2
    have="$("$@" 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | head -1 || true)"
    if [[ "$have" == *"$want"* ]]; then ok "$desc $want"; else ng "$desc $want" "「$have」"; fi
}

# 利用者のユーザーのバス(linger)で動かす(gsettings・grdctl・systemctl --user を読む)。AGENT_USER などは use_user が決める
AGENT_USER=""
AGENT_HOME=""
agent_uid=0
runtime_dir=""
use_user() {
    AGENT_USER="$1"
    AGENT_HOME="$(getent passwd "$1" | cut -d: -f6 || true)"
    AGENT_HOME="${AGENT_HOME:-/home/$1}"
    agent_uid="$(id -u "$1" 2>/dev/null || echo 0)"
    runtime_dir="/run/user/$agent_uid"
    AH_USER_PORT="" AH_RDP_USER="" AH_GIT_USER_NAME="" AH_GIT_USER_EMAIL=""
    # shellcheck source=/dev/null
    [ -r "$AH_ROOT/users/$1.env" ] && . "$AH_ROOT/users/$1.env"
}
as_agent() {
    (cd / && runuser -u "$AGENT_USER" -- env HOME="$AGENT_HOME" XDG_RUNTIME_DIR="$runtime_dir" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime_dir/bus" "$@")
}
gset() { as_agent gsettings get "$@" 2>/dev/null || true; }
# 利用者の rootless Docker に聞く(取得が止まっても verify が止まらないよう、2 分で打ち切る)
docker_as() { as_agent env DOCKER_HOST="unix://$runtime_dir/docker.sock" timeout 120 docker "$@"; }

section "構成"
check "構成が完了している(/var/lib/agent-host/provisioned)" test -f /var/lib/agent-host/provisioned
check "前回の構成の実行が最後まで終わった(provision-incomplete がない)" test ! -e /var/lib/agent-host/provision-incomplete
if [ -f "$AH_ROOT/BUILD-INFO" ]; then
    eq "置いた版の適用に成功している(BUILD-INFO.ok と同じ)" \
        "$(cmp -s "$AH_ROOT/BUILD-INFO" /var/lib/agent-host/BUILD-INFO.ok && echo 同じ || echo 違う)" 同じ
fi
if [ -f "$AH_ROOT/BUILD-INFO" ]; then
    # shellcheck source=/dev/null
    tool="$(. "$AH_ROOT/BUILD-INFO" && echo "$tool")"
    ok "置いた版の記録がある(道具 $tool)"
else
    ng "置いた版の記録がある" "$AH_ROOT/BUILD-INFO がない"
fi
eq "ホスト名が env.yaml と同じ" "$(hostname)" "$AH_HOSTNAME"
failed_units="$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ' || true)"
eq "失敗した unit がない" "${failed_units% }" ""
check "dpkg のロックを待つ設定" grep -q 'DPkg::Lock::Timeout' /etc/apt/apt.conf.d/90-agent-host-lock-timeout

admin_home="$(getent passwd sysadmin | cut -d: -f6)"
if [ -f "$AH_ROOT/sysadmin_authorized_keys" ]; then
    check "sysadmin の SSH の鍵が env.yaml と同じ" cmp -s "$AH_ROOT/sysadmin_authorized_keys" "$admin_home/.ssh/authorized_keys"
fi
if [ -n "${AH_SYSADMIN_PASSWORD_HASH:-}" ]; then
    check "sysadmin のパスワードが env.yaml と同じ" test "$(getent shadow sysadmin | cut -d: -f2)" = "$AH_SYSADMIN_PASSWORD_HASH"
fi

section "セッション(全員ヘッドレス)"
check "GDM の自動ログインを使わない" bash -c "! grep -qx 'AutomaticLoginEnable *= *[Tt]rue' /etc/gdm3/custom.conf"
check "0.2 までのセッションの見張りがない" test ! -e /etc/systemd/system/agent-host-session-watchdog.timer
hl_dropin=/etc/systemd/system/gnome-headless-session@.service.d/50-agent-host.conf
check "ヘッドレスのセッションを静的な gdm で動かす(drop-in)" bash -c "grep -qx 'DynamicUser=no' $hl_dropin && grep -qx 'User=gdm' $hl_dropin"
check "ヘッドレスのセッションは落ちても立ちなおす(Restart=always)" grep -qx 'Restart=always' "$hl_dropin"
# 漏れて膨らんだ gnome-shell は応答しないまま続いた(docs/notes.md、#36)。上限で止めて立ちなおさせる
shell_dropin=/etc/systemd/user/org.gnome.Shell@.service.d/50-agent-host.conf
check "gnome-shell のメモリに上限がある(drop-in)" bash -c "grep -qx 'MemoryMax=30%' $shell_dropin && grep -qx 'MemorySwapMax=512M' $shell_dropin"
# RDP のデーモンが Wayland より先に EGL を初期化すると、GPU で符号化しない(#53)
check "RDP のデーモンはセッションが立ってから起動する(drop-in)" \
    grep -qx 'After=gnome-session-initialized.target' /etc/systemd/user/gnome-remote-desktop-headless.service.d/50-agent-host.conf
eq "スリープが mask されている" "$(systemctl is-enabled sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null | sort -u | tr '\n' ' ')" "masked "

section "SSH と ufw"
sshd_t="$(sshd -T 2>/dev/null || true)"
eq "SSH のパスワード認証なし" "$(printf '%s\n' "$sshd_t" | sed -n 's/^passwordauthentication //p')" no
eq "SSH の root ログインなし" "$(printf '%s\n' "$sshd_t" | sed -n 's/^permitrootlogin //p')" no
eq "SSH のキーボード対話の認証なし" "$(printf '%s\n' "$sshd_t" | sed -n 's/^kbdinteractiveauthentication //p')" no
check "利用者は SFTP だけ" grep -q 'ForceCommand internal-sftp' /etc/ssh/sshd_config.d/10-agent-host.conf
eq "SSH に入れるのは sysadmin と利用者だけ(AllowUsers)" \
    "$(printf '%s\n' "$sshd_t" | sed -n 's/^allowusers //p' | tr ' ' '\n' | sed '/^$/d' | sort | tr '\n' ' ')" \
    "$(printf 'sysadmin %s' "$AH_USERS" | tr ' ' '\n' | sed '/^$/d' | sort | tr '\n' ' ')"
check "22 を待ち受けている" bash -c "ss -tlnH | awk '{print \$4}' | grep -qE ':22\$'"
ufw_v="$(ufw status verbose 2>/dev/null || true)"
check "ufw が有効" grep -q '^Status: active' <<<"$ufw_v"
check "ufw の既定は受信を拒否" grep -q 'deny (incoming)' <<<"$ufw_v"
# 許可の規則の送信元が、すべて lan_cidrs のどれかであること(Anywhere を含まない)
bad_from=""
while read -r from; do
    selected "$AH_LAN_CIDRS" "$from" || bad_from+="$from "
done < <(ufw status 2>/dev/null | sed "s/ *#.*//" | awk '$2 == "ALLOW" || $3 == "ALLOW" {print $NF}')
eq "ufw の許可は lan_cidrs からだけ" "${bad_from% }" ""

section "更新"
check "自動更新を有効にしている" grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades
check "自動更新はセキュリティ更新と Chrome だけ" test -f /etc/apt/apt.conf.d/52agent-host-unattended-upgrades

section "要らないものを止めた・消した"
check "snapd がない" bash -c "! dpkg-query -W -f='\${db:Status-Abbrev}' snapd 2>/dev/null | grep -q '^ii'"
check "snapd を入れない設定" test -f /etc/apt/preferences.d/agent-host-no-snapd.pref
check "スクリーンリーダー(orca)がない" test ! -e /usr/bin/orca
check "wmctrl が入っている(Orca の窓を最大化する)" installed wmctrl
check "x11-xkb-utils が入っている(Xwayland のキー配列を合わせる)" installed x11-xkb-utils
check "kdump-tools がない" bash -c "! dpkg-query -W -f='\${db:Status-Abbrev}' kdump-tools 2>/dev/null | grep -q '^ii'"
check "crashkernel を予約しない(GRUB の設定)" bash -c "! grep -q crashkernel= /boot/grub/grub.cfg"
check "起動画面(splash)を出さない(GRUB の設定)" bash -c "! grep -E '^[[:space:]]*linux[[:space:]]' /boot/grub/grub.cfg | grep -qw splash"
if grep -qE 'crashkernel=|(^| )splash( |$)' /proc/cmdline; then
    # 構成の前のカーネル引数で動いている(入れた直後の初回の起動など)。再起動すると GRUB の設定になる
    printf '  - 動いているカーネルの引数に crashkernel か splash が残っている(再起動で反映される)\n'
fi
for unit in cups.service avahi-daemon.service ModemManager.service bluetooth.service rsyslog.service syslog.socket \
    motd-news.timer fwupd-refresh.timer apt-news.service esm-cache.service; do
    state="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
    case "$state" in masked | "" | not-found) ok "$unit は止めている(${state:-なし})" ;; *) ng "$unit は止めている" "$state" ;; esac
done
for pkg in appstream packagekit; do
    check "$pkg がない" bash -c "! dpkg-query -W -f='\${db:Status-Abbrev}' $pkg 2>/dev/null | grep -q '^ii'"
done
for plugin in A11ySettings Color Datetime Housekeeping Rfkill ScreensaverProxy Sharing Sound UsbProtection; do
    eq "利用者のセッションで gsd の $plugin を動かさない" \
        "$(systemctl --global is-enabled "org.gnome.SettingsDaemon.$plugin.service" 2>/dev/null || true)" masked
done
check "journald の記録の上限(1GB)" grep -qx 'SystemMaxUse=1G' /etc/systemd/journald.conf.d/60-agent-host.conf
check "zram のスワップがある" bash -c "swapon --show=NAME --noheadings | grep -q zram"
eq "スワップの積極さ(vm.swappiness)" "$(sysctl -n vm.swappiness)" 180
eq "スワップの先読み(vm.page-cluster)" "$(sysctl -n vm.page-cluster)" 0
check "cloud-init を止めている" test -f /etc/cloud/cloud-init.disabled

section "システム"
check "時刻同期(chrony)が動いている" systemctl is-active chrony
eq "inotify の上限" "$(sysctl -n fs.inotify.max_user_watches)" 524288

section "開発の道具(版は post-install/ の固定の値)"
cmd_ver "Node.js" "v$(pin NODE_VERSION)" node --version
pkg_pinned claude-code "$(pin CLAUDE_CODE_VERSION)"
cmd_ver "Codex" "$(pin CODEX_VERSION)" codex --version
cmd_ver "CCManager" "$(pin CCMANAGER_VERSION)" ccmanager --version
cmd_ver "Mermaid CLI(mmdc)" "$(pin MERMAID_CLI_VERSION)" mmdc --version
eq "puppeteer(Mermaid CLI が使う) $(pin PUPPETEER_VERSION)" \
    "$(node -p "require('/opt/mermaid-cli-$(pin MERMAID_CLI_VERSION)/node_modules/puppeteer/package.json').version" 2>/dev/null || true)" \
    "$(pin PUPPETEER_VERSION)"
pkg_pinned gh "$(pin GH_VERSION)"
cmd_ver "Gitea CLI(tea)" "$(pin TEA_VERSION)" tea --version
cmd_ver "uv" "$(pin UV_VERSION)" uv --version
cmd_ver "mise" "$(pin MISE_VERSION)" mise --version
check "git-flow が入っている" installed git-flow
check "python が python3 を指す" test "$(readlink -f /usr/bin/python)" = "$(readlink -f /usr/bin/python3)"
pkg_pinned orca-ide "$(pin ORCA_VERSION)"
check "Google Chrome が入っている" installed google-chrome-stable
check "Chrome のポリシー" test -f /etc/opt/chrome/policies/managed/agent-host.json
check "Chrome は窓を閉じたら後ろに残らない(ポリシー)" \
    grep -q '"BackgroundModeEnabled": false' /etc/opt/chrome/policies/managed/agent-host.json
check "Xfce Terminal が入っている" installed xfce4-terminal
check "Atril が入っている" installed atril
npm_ver() { node -p "require('$(npm root -g)/$1/package.json').version" 2>/dev/null || true; }
selected "${AH_AGENTS:-}" opencode && eq "OpenCode $(pin OPENCODE_VERSION)" "$(npm_ver opencode-ai)" "$(pin OPENCODE_VERSION)"
selected "${AH_AGENTS:-}" copilot && eq "GitHub Copilot CLI $(pin COPILOT_VERSION)" "$(npm_ver @github/copilot)" "$(pin COPILOT_VERSION)"
selected "${AH_AGENTS:-}" antigravity && check "Antigravity CLI $(pin ANTIGRAVITY_VERSION)" \
    bash -c "readlink -f /usr/local/bin/agy | grep -q '/opt/antigravity-$(pin ANTIGRAVITY_VERSION)/'"
selected "${AH_CLOUDS:-}" aws && cmd_ver "AWS CLI" "aws-cli/$(pin AWSCLI_VERSION) " aws --version
selected "${AH_CLOUDS:-}" gcp && pkg_pinned google-cloud-cli "$(pin GCLOUD_VERSION)"
selected "${AH_CLOUDS:-}" azure && pkg_pinned azure-cli "$(pin AZURE_CLI_VERSION)"

section "VM(env.yaml の vm: $([ "${AH_VM:-0}" = 1 ] && echo true || echo false))"
in_kvm() { id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qx kvm; }
not_in_kvm() { ! in_kvm "$1"; }
if [ "${AH_VM:-0}" = 1 ]; then
    for pkg in qemu-system-x86 qemu-utils ovmf-generic util-linux-extra swtpm; do check "$pkg が入っている" installed "$pkg"; done
    check "UEFI のファームウェア(OVMF_CODE_4M.fd・OVMF_VARS_4M.fd)がある" \
        test -f /usr/share/OVMF/OVMF_CODE_4M.fd -a -f /usr/share/OVMF/OVMF_VARS_4M.fd
    check "Secure Boot の UEFI のファームウェア(OVMF_CODE_4M.secboot.fd・OVMF_VARS_4M.ms.fd)がある" \
        test -f /usr/share/OVMF/OVMF_CODE_4M.secboot.fd -a -f /usr/share/OVMF/OVMF_VARS_4M.ms.fd
    for u in $AH_USERS; do check "$u が kvm に入っている" in_kvm "$u"; done
else
    for u in $AH_USERS; do check "$u が kvm に入っていない" not_in_kvm "$u"; done
fi

section "Samba(env.yaml の samba: $([ "${AH_SAMBA:-0}" = 1 ] && echo true || echo false))"
# smb.conf の値(testparm で、既定の値も含めて読む)。<名前> [<共有>]
smbparm() { testparm -s ${2:+--section-name="$2"} --parameter-name="$1" 2>/dev/null; }
samba_has() { command -v pdbedit >/dev/null && pdbedit -L -u "$1" >/dev/null 2>&1; }
samba_disabled() { pdbedit -v -u "$1" 2>/dev/null | grep -q '^Account Flags:.*\[[^]]*D'; }
samba_enabled() { samba_has "$1" && ! samba_disabled "$1"; }
samba_off() { ! samba_enabled "$1"; }
samba_policy() { pdbedit -P "$1" 2>/dev/null | sed -n 's/.*value is: *//p'; }
if [ "${AH_SAMBA:-0}" = 1 ]; then
    check "smbd が動いている" systemctl is-active smbd.service
    check "smbd が起動のときに立つ" systemctl is-enabled smbd.service
    check "nmbd(NetBIOS)が動いていない" bash -c "! systemctl is-active --quiet nmbd.service"
    eq "SMB3 だけ(server min protocol)" "$(smbparm 'server min protocol')" SMB3
    eq "暗号化が必須(server smb encrypt)" "$(smbparm 'server smb encrypt')" required
    eq "NetBIOS を使わない" "$(smbparm 'disable netbios')" Yes
    eq "445 番だけで待ち受ける" "$(smbparm 'smb ports')" 445
    eq "印刷を止めている" "$(smbparm 'load printers')" No
    eq "guest に替えない(map to guest)" "$(smbparm 'map to guest')" Never
    eq "名前なしでは何も見せない(restrict anonymous)" "$(smbparm 'restrict anonymous')" 2
    eq "利用者が共有を足せない(usershare max shares)" "$(smbparm 'usershare max shares')" 0
    eq "ホームの共有は本人だけ(valid users)" "$(smbparm 'valid users' homes)" "%S"
    eq "ホームの共有を一覧に出さない" "$(smbparm browseable homes)" No
    eq "ホームの共有は guest なし" "$(smbparm 'guest ok' homes)" No
    eq "共有の外を指すリンクをたどらない(wide links)" "$(smbparm 'wide links' homes)" No
    eq "Windows から置いたファイルに実行権を付けない(map archive)" "$(smbparm 'map archive' homes)" No
    eq "5 回続けて間違えたら止める" "$(samba_policy 'bad lockout attempt')" 5
    eq "止めるのは 10 分" "$(samba_policy 'lockout duration')" 10
    check "445 番を待ち受けている" timeout 3 bash -c "</dev/tcp/127.0.0.1/445"
    check "ufw で 445 を lan_cidrs に開けている" bash -c "ufw status | grep -E '^445/tcp ' | grep -q 'agent-host-samba'"
    for u in $AH_USERS; do check "$u の Samba のアカウントがあって有効" samba_enabled "$u"; done
else
    check "smbd が動いていない" bash -c "! systemctl is-active --quiet smbd.service"
    check "ufw で 445 を開けていない" bash -c "! ufw status | grep -qE '^445/tcp '"
fi
check "パスワードを変える agent-host-passwd がある" test -x /usr/local/bin/agent-host-passwd

section "ローカル LLM(env.yaml の llm: ${AH_LLM_MODE:-none})"
ollama_unit=agent-host-ollama.service
case "${AH_LLM_MODE:-none}" in
none)
    eq "Ollama が動いていない" "$(systemctl is-active "$ollama_unit" 2>/dev/null || true)" inactive
    check "claude-local を置いていない" test ! -e /usr/local/bin/claude-local
    ;;
local | remote)
    if [ "$AH_LLM_MODE" = local ]; then
        check "Ollama が動いている" systemctl is-active "$ollama_unit"
        check "Ollama が起動のときに立つ" systemctl is-enabled "$ollama_unit"
        cmd_ver "Ollama" "$(pin OLLAMA_VERSION)" env HOME="${HOME:-/root}" ollama --version
        check "Ollama は 127.0.0.1:11434 だけで待ち受ける" bash -c "ss -tlnH | awk '{print \$4}' | grep -qx '127.0.0.1:11434' && ! ss -tlnH | awk '{print \$4}' | grep -qE '^(0\\.0\\.0\\.0|\\*|\\[::\\]):11434\$'"
        eq "文脈の長さが env.yaml と同じ" "$(sed -n 's/^OLLAMA_CONTEXT_LENGTH=//p' /etc/agent-host/ollama.env 2>/dev/null)" "${AH_LLM_CONTEXT_LENGTH:-}"
        have_models="$(HOME="${HOME:-/root}" OLLAMA_HOST=127.0.0.1:11434 ollama list 2>/dev/null | awk 'NR > 1 {print $1}')"
        for m in $AH_LLM_MODELS; do
            # タグを書かなければ :latest として入る
            [[ "$m" == *:* ]] && want="$m" || want="$m:latest"
            check "モデル $m がある" grep -qx -- "$want" <<<"$have_models"
        done
    else
        eq "このホストの Ollama は動いていない(remote)" "$(systemctl is-active "$ollama_unit" 2>/dev/null || true)" inactive
    fi
    llm_auth=()
    [ -z "${AH_LLM_API_KEY:-}" ] || llm_auth=(-H "Authorization: Bearer $AH_LLM_API_KEY")
    check "LLM のサーバー($AH_LLM_URL)が応える" curl -fsS --noproxy 127.0.0.1 -m 10 "${llm_auth[@]}" "$AH_LLM_URL/api/version"
    check "claude-local がある" test -x /usr/local/bin/claude-local
    eq "接続先は root と利用者だけが読める" "$(stat -c '%a %U:%G' /etc/agent-host/llm.env 2>/dev/null)" "640 root:$AH_USERS_GROUP"
    ;;
esac

section "Docker(rootless)"
for pkg in docker-ce docker-ce-cli docker-ce-rootless-extras; do pkg_pinned "$pkg" "$(pin DOCKER_VERSION)"; done
pkg_pinned containerd.io "$(pin CONTAINERD_VERSION)"
pkg_pinned docker-buildx-plugin "$(pin BUILDX_VERSION)"
pkg_pinned docker-compose-plugin "$(pin COMPOSE_VERSION)"
eq "root の Docker は止めている" "$(systemctl is-active docker.service 2>/dev/null || true)" inactive
check "root の Docker のソケットがない" test ! -e /var/run/docker.sock
check "passt(rootless Docker の通信の中継 pasta)が入っている" installed passt
# subuid/subgid: 利用者ごとに 65536 個以上あり、ファイルの中の範囲どうしが重ならない(useradd が割り当てる。65-docker.sh)
for f in /etc/subuid /etc/subgid; do
    bad="$(awk -F: -v users="$AH_USERS" '
        BEGIN { n = split(users, u, " "); for (i = 1; i <= n; i++) want[u[i]] = 1 }
        NF >= 3 { m++; name[m] = $1; lo[m] = $2; hi[m] = $2 + $3; if (($1 in want) && $3 >= 65536) enough[$1] = 1 }
        END {
            for (i = 1; i <= m; i++) for (j = i + 1; j <= m; j++)
                if (lo[i] < hi[j] && lo[j] < hi[i]) printf "%s と %s が重なる ", name[i], name[j]
            for (x in want) if (!(x in enough)) printf "%s の行がないか 65536 個に足りない ", x
        }' "$f" 2>&1 || true)"
    eq "$f の範囲が利用者ごとに 65536 個以上で、重ならない" "${bad% }" ""
done

section "GPU(RDP の画面の符号化)"
check "vainfo が入っている" installed vainfo
check "Vulkan のドライバー(mesa-vulkan-drivers)が入っている" installed mesa-vulkan-drivers
# /dev/dri がない(DRM のドライバーが読み込まれていない)と find が失敗するので、対象外として続ける(Issue #12)
render="$(find /dev/dri -name 'renderD*' 2>/dev/null | sort | head -1 || true)"
gpu_vendor=""
if [ -n "$render" ]; then
    gpu_vendor="$(cat "/sys/class/drm/${render##*/}/device/vendor" 2>/dev/null || true)"
fi
case "$gpu_vendor" in
0x8086 | 0x1002)
    # Intel か AMD: VA-API で H.264(High)を符号化できること
    if [ "$gpu_vendor" = 0x8086 ]; then
        check "Intel の VA-API の full 版" installed intel-media-va-driver-non-free
    fi
    if vainfo --display drm --device "$render" 2>/dev/null | grep -qE 'VAProfileH264High[[:space:]]*:[[:space:]]*VAEntrypointEncSlice'; then
        ok "GPU($gpu_vendor)で H.264 を符号化できる(vainfo)"
    else
        ng "GPU($gpu_vendor)で H.264 を符号化できる(vainfo)" "vainfo --display drm --device $render に VAEntrypointEncSlice がない"
    fi
    # RDP でつないだあとに、gnome-remote-desktop が VA-API を使い始めた記録が残る。H.264 に対応したクライアントが
    # つないだ記録があるのに成功の記録がなければ、CPU で符号化している(デーモンが Wayland より先に EGL を初期化して
    # 失敗すると、記録を残さずに GPU を使わない。#53)
    for u in $AH_USERS; do
        use_user "$u"
        # _COMM は 15 字で切れる
        grd_log="$(journalctl -b "_UID=$agent_uid" _COMM=gnome-remote-de -o cat --no-pager 2>/dev/null || true)"
        if grep -q 'HWAccel.VAAPI\] Successfully initialized' <<<"$grd_log"; then
            ok "$u の RDP が GPU で符号化している(gnome-remote-desktop の記録)"
        elif grep -q 'H264 (AVC420): true' <<<"$grd_log"; then
            ng "$u の RDP が GPU で符号化している(gnome-remote-desktop の記録)" \
                "H.264 のクライアントがつないだのに HWAccel.VAAPI の成功の記録がない(CPU で符号化している)"
        else
            printf '  - %s の RDP が GPU で符号化しているかは、H.264 のクライアントでつないだあとに確かめる(記録がまだない)\n' "$u"
        fi
    done
    ;;
0x10de)
    # NVIDIA: プロプライエタリ ドライバーと NVENC(gnome-remote-desktop は CUDA と NVENC を使う)
    check "NVIDIA のドライバーが動いている" test -d /sys/module/nvidia
    check "NVENC のライブラリがある" bash -c "ldconfig -p | grep -q libnvidia-encode.so"
    ;;
*)
    printf '  - GPU がない(VM など。vendor %s)ので、符号化の確認は対象外\n' "${gpu_vendor:-なし}"
    ;;
esac

section "日本語"
for pkg in fcitx5 fcitx5-mozc mozc-utils-gui language-pack-ja language-pack-gnome-ja fonts-noto-cjk; do
    check "$pkg が入っている" installed "$pkg"
done
# IBus の Mozc は、RDP の半角/全角の押しっぱなしで gnome-shell を漏らす(docs/notes.md)。日本語入力は fcitx5
check "ibus-mozc がない" bash -c "! dpkg-query -W -f='\${db:Status-Abbrev}' ibus-mozc 2>/dev/null | grep -q '^ii'"
# ibus があると、gnome-session が XMODIFIERS=@im=ibus を入れ、ibus-x11 が利用者ごとに起動する(#42)
check "ibus がない" bash -c "! dpkg-query -W -f='\${db:Status-Abbrev}' ibus 2>/dev/null | grep -q '^ii'"
eq "IBus のデーモンを立てない(user のユニットを mask)" \
    "$(systemctl --global is-enabled org.freedesktop.IBus.session.GNOME.service 2>/dev/null || true)" masked
eq "セッションが立つたびに fcitx5 を起動する" \
    "$(systemctl --global is-enabled agent-host-fcitx5.service 2>/dev/null || true)" enabled

if selected "${AH_EDITORS:-}" vscode; then
    section "VS Code"
    pkg_pinned code "$(pin VSCODE_VERSION)"
fi

if selected "${AH_EDITORS:-}" zed; then
    section "Zed"
    check "Zed $(pin ZED_VERSION)" bash -c "readlink -f /usr/local/bin/zed | grep -q '/opt/zed-$(pin ZED_VERSION)/'"
fi

if selected "${AH_EDITORS:-}" neovim; then
    section "Neovim"
    check "Neovim が入っている" installed neovim
fi

section "UPS(env.yaml の ups: ${AH_UPS_MODE:-none})"
case "${AH_UPS_MODE:-none}" in
none)
    eq "UPS を見ていない" "$(systemctl is-active nut-monitor.service 2>/dev/null || true)" inactive
    ;;
usb | netclient)
    check "upsmon が動いている" systemctl is-active nut-monitor.service
    if [ "$AH_UPS_MODE" = usb ]; then
        check "upsd が動いている(127.0.0.1 だけ)" bash -c "ss -tlnH | awk '{print \$4}' | grep -qx '127.0.0.1:3493' && ! ss -tlnH | awk '{print \$4}' | grep -qE '^(0\\.0\\.0\\.0|\\*|\\[::\\]):3493\$'"
        target="$AH_UPS_NAME@localhost"
        check "終了の最後に UPS の出力を止める(nutshutdown)" test -x /usr/lib/systemd/system-shutdown/nutshutdown
        eq "UPS の出力を止めるのは終了のときだけ(/etc/killpower がない)" "$(test -e /etc/killpower && echo ある || echo ない)" ない
    else
        target="$AH_UPS_NAME@$AH_UPS_SERVER"
    fi
    status="$(upsc "$target" ups.status 2>/dev/null || true)"
    case " $status " in
    *" OL "*) ok "UPS の状態を読める($target: $status)" ;;
    "  ") ng "UPS の状態を読める" "upsc $target で読めない" ;;
    *) ng "UPS は電源から給電している" "$target: $status(OB はバッテリー運転、LB はバッテリーが少ない)" ;;
    esac
    check "upsmon の設定は root と nut だけが読める" bash -c "[ \"\$(stat -c '%a %U:%G' /etc/nut/upsmon.conf)\" = '640 root:nut' ]"
    check "UPS の通知を agent-notify に渡す" grep -q '^NOTIFYCMD /usr/local/sbin/agent-host-ups-notify' /etc/nut/upsmon.conf
    check "nut が通知の送り先を読める(ACL)" bash -c "getfacl -p /etc/agent-host/notify.env 2>/dev/null | grep -q '^user:nut:r'"
    check "nut が通知の記録を書ける(/var/lib/nut)" runuser -u nut -- test -w /var/lib/nut
    ;;
esac

section "通知と移行"
check "通知のスクリプト" test -x /usr/local/bin/agent-notify
eq "通知の設定は root と利用者だけが読める" "$(stat -c '%a %U:%G' /etc/agent-host/notify.env 2>/dev/null)" "640 root:$AH_USERS_GROUP"
check "ディスクの残りの監視のタイマー" systemctl is-active agent-host-diskcheck.timer
check "移行のスクリプト" test -x /usr/local/sbin/agent-host-backup

section "性能の記録"
check "sysstat の記録のタイマー" systemctl is-active sysstat-collect.timer
eq "sar の記録を残す日数" "$(sed -n 's/^HISTORY=//p' /etc/sysstat/sysstat 2>/dev/null)" 28
check "負荷の記録のスクリプト" test -x /usr/local/bin/agent-host-perf
check "負荷の記録のタイマー" systemctl is-active agent-host-perf-sample.timer
check "速さの測定のタイマー" systemctl is-active agent-host-perf-bench.timer
check "fio と sysbench" bash -c 'command -v fio && command -v sysbench'
eq "記録の場所は利用者も読める" "$(stat -c '%a' /var/lib/agent-host/perf 2>/dev/null)" 755
# 起動の直後は、まだタイマーが動いていないことがある
if [ "$(cut -d. -f1 /proc/uptime)" -lt 900 ]; then
    ok "直近の記録(起動から 15 分たっていないので見ない)"
else
    check "直近の sar の記録(15 分以内)" bash -c "find /var/log/sysstat -name 'sa[0-9][0-9]' -mmin -15 | grep -q ."
    check "直近の負荷の記録(15 分以内)" bash -c "find /var/lib/agent-host/perf -name 'samples-*.jsonl' -mmin -15 | grep -q ."
fi
check "負荷の記録を読める(agent-host-perf report)" /usr/local/bin/agent-host-perf report --json
eq "root の containerd は止めている" "$(systemctl is-enabled containerd.service 2>/dev/null || true)" masked
if [ -f /etc/default/apport ]; then
    check "apport(クラッシュの報告)が無効" grep -q '^enabled=0' /etc/default/apport
fi
check "開けるファイルの数の既定(65536)" grep -q 'DefaultLimitNOFILE=65536' /etc/systemd/user.conf.d/60-agent-host-nofile.conf

# --- 利用者ごとの検査 ---
user_checks() {
    use_user "$1"
    section "利用者 $AGENT_USER(RDP のポート ${AH_USER_PORT:-?})"
    check "$AGENT_USER がいる" id "$AGENT_USER"
    check "$AGENT_USER の値がある(users/$AGENT_USER.env)" test -r "$AH_ROOT/users/$AGENT_USER.env"
    if id -nG "$AGENT_USER" | tr ' ' '\n' | grep -qxE 'sudo|admin|docker'; then
        ng "sudo・docker のグループに入っていない" "$(id -nG "$AGENT_USER")"
    else
        ok "sudo・docker のグループに入っていない"
    fi
    check "sudo できない" bash -c "sudo -n -l -U $AGENT_USER 2>&1 | grep -q 'not allowed'"
    eq "ホームは 700" "$(stat -c %a "$AGENT_HOME")" 700
    eq "期限切れになっていない" "$(getent shadow "$AGENT_USER" | cut -d: -f8)" ""
    check "linger(セッションがなくても systemd(ユーザー)が動く)" test -e "/var/lib/systemd/linger/$AGENT_USER"

    # セッション
    check "ヘッドレスのセッションが動いている(gnome-headless-session@$AGENT_USER)" systemctl is-active "gnome-headless-session@$AGENT_USER.service"
    check "ヘッドレスのセッションが起動のときに立つ" systemctl is-enabled "gnome-headless-session@$AGENT_USER.service"
    check "GNOME のセッションがある" bash -c "loginctl list-sessions --no-legend | awk '\$3 == \"$AGENT_USER\" && \$6 == \"user\"' | grep -q ."
    eq "画面のロックが無効" "$(gset org.gnome.desktop.screensaver lock-enabled)" false
    eq "ロックの操作もできない" "$(gset org.gnome.desktop.lockdown disable-lock-screen)" true
    eq "アイドルで画面を消さない" "$(gset org.gnome.desktop.session idle-delay)" "uint32 0"
    disabled_ext="$(gset org.gnome.shell disabled-extensions)"
    if [[ "$disabled_ext" == *"'ding@rastersoft.com'"* && "$disabled_ext" == *"'snapd-search-provider@canonical.com'"* ]]; then
        ok "使わない拡張機能(デスクトップのアイコン、snap の検索など)を止めている"
    else
        ng "使わない拡張機能(デスクトップのアイコン、snap の検索など)を止めている" "disabled-extensions=$disabled_ext"
    fi
    eq "壁紙の色が env.yaml と同じ" "$(gset org.gnome.desktop.background primary-color)" "'${AH_DESKTOP_COLOR:-#4a4a4a}'"
    check "壁紙の色と Dock を入れる自動起動" test -f "$AGENT_HOME/.config/autostart/agent-host-desktop.desktop"
    check "空パスワードのログインキーリングがある" test -f "$AGENT_HOME/.local/share/keyrings/login.keyring"
    check "first-login が済んでいる" test -f "$AGENT_HOME/.config/agent-host/first-login.done"
    check "GNOME の初回の案内を出さない" test -f "$AGENT_HOME/.config/gnome-initial-setup-done"

    # RDP(gnome-remote-desktop の headless)
    local grd
    grd="$(as_agent grdctl --headless status --show-credentials 2>&1 || true)"
    grd_field() { printf '%s\n' "$grd" | sed -n "s/^[[:space:]]*$1: *//p" | head -1; }
    eq "RDP(headless)が動いている" "$(grd_field 'Unit status')" active
    eq "RDP が有効" "$(grd_field Status)" enabled
    eq "RDP のポートが env.yaml と同じ" "$(grd_field Port)" "${AH_USER_PORT:-?}"
    # 閲覧だけでないこと(disable-view-only)は headless の status に出ないので、RDP で操作して確かめる(受け入れテスト 4)
    eq "ポートを変えない" "$(grd_field 'Negotiate port')" no
    # パスワードは本人が変えるので、ユーザー名が入っていることだけを見る(パスワードは just verify-rdp)
    eq "RDP のユーザー名が env.yaml と同じ" "$(grd_field Username)" "${AH_RDP_USER:-?}"
    check "TLS の証明書がある" test -f "$AGENT_HOME/.local/share/gnome-remote-desktop/tls.crt"
    check "0.2 までのデスクトップ共有(gnome-remote-desktop.service)を止めている" \
        bash -c "! systemctl --user -M $AGENT_USER@ is-enabled gnome-remote-desktop.service 2>/dev/null | grep -qx enabled"
    # ss の一覧には、待ち受けている gnome-remote-desktop のソケットが出ないことがあった(VirtualBox。原因は調べていない)。実際につないで確かめる
    check "${AH_USER_PORT:-?} を待ち受けている" timeout 3 bash -c "</dev/tcp/127.0.0.1/${AH_USER_PORT:-0}"
    check "ufw で ${AH_USER_PORT:-?} を lan_cidrs に開けている" bash -c "ufw status | grep -E '^${AH_USER_PORT:-x}/tcp ' | grep -q 'agent-host-rdp:$AGENT_USER'"

    # アプリ
    check "Orca の自動起動" test -f "$AGENT_HOME/.config/autostart/orca.desktop"
    # Wayland だと、つないでいないセッションで gnome-shell と CPU を使い続ける(#50)
    check "Orca を起動して最大化する(orca-start.sh)" grep -qx "Exec=$AH_ROOT/first-login/orca-start.sh" \
        "$AGENT_HOME/.config/autostart/orca.desktop"
    check "自動起動の Orca を X11 で起動する" grep -q -- '--ozone-platform=x11' "$AH_ROOT/first-login/orca-start.sh"
    # Orca が使う Xwayland のキー配列がホストと同じ(us のまま立つと、jp の台で半角/全角が ` になる。orca-start.sh)
    xw="$(pgrep -u "$AGENT_USER" -x Xwayland | head -1 || true)"
    if [ -n "$xw" ]; then
        # shellcheck source=/dev/null
        host_layout="$(. /etc/default/keyboard 2>/dev/null && echo "${XKBLAYOUT%%,*}")"
        xw_display="$(tr '\0' '\n' <"/proc/$xw/cmdline" | sed -n 2p)"
        xw_auth="$(tr '\0' '\n' <"/proc/$xw/cmdline" | grep -A1 -x -- -auth | tail -1)"
        xw_symbols="$(as_agent env DISPLAY="$xw_display" XAUTHORITY="$xw_auth" xkbcomp -xkb "$xw_display" - 2>/dev/null |
            grep -m1 xkb_symbols || true)"
        if [[ "$xw_symbols" =~ \"pc[+_]${host_layout}[+_\(\"] ]]; then
            ok "Xwayland のキー配列がホストと同じ(${host_layout})"
        else
            ng "Xwayland のキー配列がホストと同じ(${host_layout})" "${xw_symbols:-読めなかった}"
        fi
    else
        printf '  - Xwayland がまだ動いていないので、キー配列は確かめない\n'
    fi
    check "Dock から起動した Orca も X11" grep -qx 'Exec=env GTK_IM_MODULE=fcitx /opt/Orca/orca-ide --ozone-platform=x11 %U' \
        /usr/local/share/applications/orca-ide.desktop
    check "既定のブラウザが Chrome" grep -q 'x-scheme-handler/https=google-chrome.desktop' "$AGENT_HOME/.config/mimeapps.list"
    check "PDF の既定のアプリが Atril" grep -q '^application/pdf=atril.desktop' "$AGENT_HOME/.config/mimeapps.list"

    # Docker(rootless)
    check "Docker(rootless)が動いている" as_agent systemctl --user is-active docker.service
    check "Docker の掃除のタイマー" as_agent systemctl --user is-active docker-prune.timer
    if as_agent systemctl --user show docker.service -p Environment 2>/dev/null | grep -q 'DOCKERD_ROOTLESS_ROOTLESSKIT_NET=pasta'; then
        ok "Docker の通信を pasta で中継する(drop-in が効いている)"
    else
        ng "Docker の通信を pasta で中継する(drop-in が効いている)" "docker.service の Environment に DOCKERD_ROOTLESS_ROOTLESSKIT_NET=pasta がない"
    fi
    local dinfo had_image=0
    dinfo="$(docker_as info --format '{{.SecurityOptions}}' 2>&1 || true)"
    if [[ "$dinfo" == *rootless* ]]; then ok "docker が rootless で応える"; else ng "docker が rootless で応える" "$dinfo"; fi
    # コンテナが動く。hello-world が手元になければ取得し(デーモンの取得も pasta を通る)、取得できなければ未検証とする。
    # 取得したものは終わったら消して、利用者のイメージを変えない
    docker_as image inspect hello-world >/dev/null 2>&1 && had_image=1
    if [ "$had_image" = 1 ] || docker_as pull -q hello-world >/dev/null 2>&1; then
        check "コンテナが動く(hello-world)" docker_as run --rm --pull never hello-world
        [ "$had_image" = 1 ] || docker_as image rm hello-world >/dev/null 2>&1 || true
    else
        printf '  - コンテナが動くかは未検証(hello-world を取得できない。docker login・プロキシ・Docker Hub の回数の制限を確かめる)\n'
    fi

    # 日本語入力(fcitx5 と Mozc。GNOME の入力ソースは配列だけで、切り替えは fcitx5 の Ctrl+Space)
    local sources
    sources="$(gset org.gnome.desktop.input-sources sources)"
    if [[ "$sources" == "[('xkb', "* && "$sources" != *"('ibus', "* ]]; then
        ok "入力ソースは配列だけ(IBus がない)"
    else
        ng "入力ソースは配列だけ(IBus がない)" "$sources"
    fi
    if [[ "$(gset org.gnome.desktop.wm.keybindings switch-input-source)" != *"'<Control>space'"* ]]; then
        ok "Ctrl+Space を GNOME が取らない(fcitx5 の切り替えに使う)"
    else
        ng "Ctrl+Space を GNOME が取らない(fcitx5 の切り替えに使う)" "$(gset org.gnome.desktop.wm.keybindings switch-input-source)"
    fi
    check "fcitx5 の設定に Mozc がある" grep -qx 'Name=mozc' "$AGENT_HOME/.config/fcitx5/profile"
    # RDP の半角/全角は押しっぱなしで届く(#21)。何度押されても同じになる「日本語にする」だけにし、Mozc からは外す
    # shellcheck disable=SC2016  # awk の式
    local in_section='/^\[/{f=0} f && $0==k{ok=1} END{exit !ok}'
    check "半角/全角は fcitx5 で日本語にするだけ(ActivateKeys)" awk -v k=0=Zenkaku_Hankaku \
        "/^\\[Hotkey\\/ActivateKeys\\]/{f=1;next} $in_section" "$AGENT_HOME/.config/fcitx5/config"
    check "無変換で英字に戻す(DeactivateKeys)" awk -v k=0=Muhenkan \
        "/^\\[Hotkey\\/DeactivateKeys\\]/{f=1;next} $in_section" "$AGENT_HOME/.config/fcitx5/config"
    check "Mozc の割り当てが独自の表で、半角/全角がない" bash -c \
        "grep -aq \$'status\\tkey\\tcommand' '$AGENT_HOME/.config/mozc/config1.db' && ! grep -aq 'Hankaku/Zenkaku' '$AGENT_HOME/.config/mozc/config1.db'"
    check "fcitx5 が動いている" as_agent systemctl --user is-active agent-host-fcitx5.service
    local shell_max
    shell_max="$(as_agent systemctl --user show org.gnome.Shell@ubuntu.service -p MemoryMax --value 2>/dev/null || true)"
    if [[ "$shell_max" =~ ^[0-9]+$ ]]; then ok "gnome-shell のメモリの上限が効いている($((shell_max / 1048576))MB)"; else ng "gnome-shell のメモリの上限が効いている" "MemoryMax=${shell_max:-?}"; fi
    check "ibus-daemon が動いていない" bash -c "! pgrep -u '$AGENT_USER' -x ibus-daemon >/dev/null"

    if selected "${AH_EDITORS:-}" vscode; then
        check "表示を日本語にする設定(argv.json)" grep -q '"locale": *"ja"' "$AGENT_HOME/.vscode/argv.json"
        check "Language Pack の一覧(languagepacks.json)に ja" grep -q '"ja"' "$AGENT_HOME/.config/Code/languagepacks.json"
        check "VS Code の本体の自動更新を止めている" grep -q '"update.mode": *"none"' "$AGENT_HOME/.config/Code/User/settings.json"
        local exts have missing ext lower
        exts=()
        mapfile -t exts < <(pin_list VSCODE_EXTENSIONS)
        selected "${AH_CLOUDS:-}" aws && exts+=("$(pin VSCODE_EXT_AWS)")
        selected "${AH_CLOUDS:-}" gcp && exts+=("$(pin VSCODE_EXT_GCP)")
        selected "${AH_CLOUDS:-}" azure && exts+=("$(pin VSCODE_EXT_AZURE)")
        [ -n "${AH_CLOUDS:-}" ] && exts+=("$(pin VSCODE_EXT_TERRAFORM)")
        for ext in ${AH_VSCODE_EXTENSIONS:-}; do exts+=("$ext"); done
        have="$(as_agent code --list-extensions --show-versions 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
        missing=""
        for ext in "${exts[@]}"; do
            lower="$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')"
            if [[ "$lower" == *@* ]]; then
                grep -qxF "$lower" <<<"$have" || missing+="$ext "
            else
                grep -q "^${lower}@" <<<"$have" || missing+="$ext "
            fi
        done
        eq "VS Code の拡張機能が固定の版で入っている(${#exts[@]} 個)" "${missing% }" ""
    fi
    if selected "${AH_EDITORS:-}" zed; then
        local zed_settings zexts missing ext
        zed_settings="$AGENT_HOME/.config/zed/settings.json"
        check "Zed の本体の自動更新を止めている" grep -q '"auto_update": *false' "$zed_settings"
        zexts=()
        mapfile -t zexts < <(pin_list ZED_EXTENSIONS)
        [ -n "${AH_CLOUDS:-}" ] && zexts+=(terraform)
        for ext in ${AH_ZED_EXTENSIONS:-}; do zexts+=("$ext"); done
        missing=""
        for ext in "${zexts[@]}"; do grep -q "\"$ext\": *true" "$zed_settings" || missing+="$ext "; done
        eq "Zed の拡張機能を入れる設定(${#zexts[@]} 個)" "${missing% }" ""
    fi

    # 利用者の設定(post-install が置くもの)
    local env_d
    env_d="$AGENT_HOME/.config/environment.d"
    # shellcheck disable=SC2016  # $HOME はファイルの中の文字のまま探す
    check "ホームのフォルダー名が英語(user-dirs.dirs)" grep -q 'XDG_DESKTOP_DIR="$HOME/Desktop"' "$AGENT_HOME/.config/user-dirs.dirs"
    check "更新の通知(update-notifier)を出さない" grep -q '^Hidden=true' "$AGENT_HOME/.config/autostart/update-notifier.desktop"
    check "Orca の利用統計を送らない" grep -qx 'ORCA_TELEMETRY_DISABLED=1' "$env_d/60-orca.conf"
    check "mise の shims を PATH に入れる" grep -q 'mise/shims' "$env_d/995-mise.conf"
    if selected "${AH_CLOUDS:-}" aws; then
        check "AWS CLI の出力をページャーに渡さない" grep -qx 'AWS_PAGER=' "$env_d/63-aws.conf"
    fi
    if [ -n "${AH_GITEA_URL:-}" ]; then
        check "Gitea の URL(GITEA_SERVER_URL)" grep -qx "GITEA_SERVER_URL=$AH_GITEA_URL" "$env_d/60-gitea.conf"
    fi
    eq "git の名前が env.yaml と同じ" "$(runuser -u "$AGENT_USER" -- env HOME="$AGENT_HOME" git config --global user.name 2>/dev/null || true)" "$AH_GIT_USER_NAME"
    eq "git のメールが env.yaml と同じ" "$(runuser -u "$AGENT_USER" -- env HOME="$AGENT_HOME" git config --global user.email 2>/dev/null || true)" "$AH_GIT_USER_EMAIL"

    # エージェントへの説明と通知
    for notes in "$AGENT_HOME/.claude/CLAUDE.md" "$AGENT_HOME/.codex/AGENTS.md"; do
        check "${notes#"$AGENT_HOME"/} がある" grep -q 'agent-host-autoinstall' "$notes"
    done
    check "Claude Code の通知の hook" grep -q 'agent-notify --claude' "$AGENT_HOME/.claude/settings.json"

    # ローカル LLM(64-llm.sh)
    local oc_conf="$AGENT_HOME/.config/opencode/opencode.json"
    if [ "${AH_LLM_MODE:-none}" != none ]; then
        check "Codex の LLM の接続先(config.toml の model_providers)" grep -qF "base_url = \"$AH_LLM_URL/v1\"" "$AGENT_HOME/.codex/config.toml"
        check "Codex の profile(local.config.toml。codex --profile local)" grep -qx 'model_provider = "agent-host-llm"' "$AGENT_HOME/.codex/local.config.toml"
        # Codex 0.134.0 からは、config.toml に [profiles.local] があると --profile local がエラーになる
        check "Codex の config.toml に古い形の [profiles.local] がない" bash -c "! grep -q '^[[:space:]]*\[profiles\.local\]' '$AGENT_HOME/.codex/config.toml'"
        if selected "${AH_AGENTS:-}" opencode; then
            check "OpenCode の LLM の設定(agent-host-llm)" grep -qF "\"baseURL\": \"$AH_LLM_URL/v1\"" "$oc_conf"
        fi
    else
        check "Codex に LLM の設定がない" bash -c "! grep -qF '[model_providers.agent-host-llm]' '$AGENT_HOME/.codex/config.toml' && ! grep -qs 'agent-host-autoinstall(64-llm.sh)' '$AGENT_HOME/.codex/local.config.toml'"
        check "OpenCode に LLM の設定がない" bash -c "! grep -qF '\"agent-host-llm\"' '$oc_conf' 2>/dev/null"
    fi
}
for u in $AH_USERS; do
    user_checks "$u"
done

# --- env.yaml から外した利用者: ログインとセッションが止まっている ---
removed=""
for u in $(getent group "$AH_USERS_GROUP" | cut -d: -f4 | tr ',' ' '); do
    case " $AH_USERS " in *" $u "*) continue ;; esac
    removed+="$u "
done
if [ -n "$removed" ]; then
    section "外した利用者(ユーザーとホームは残す)"
    for u in $removed; do
        eq "$u は期限切れ(鍵の SSH も拒む)" "$(getent shadow "$u" | cut -d: -f8)" 1
        check "$u は linger なし" test ! -e "/var/lib/systemd/linger/$u"
        check "$u のセッションが動いていない" bash -c "! systemctl is-active --quiet gnome-headless-session@$u.service"
        check "$u の rootless Docker が動いていない" bash -c "! pgrep -u $u -x 'dockerd|rootlesskit|containerd' >/dev/null"
        check "$u の RDP のポートを ufw で開けていない" bash -c "! ufw status | grep -q 'agent-host-rdp:$u'"
        check "$u が kvm に入っていない" not_in_kvm "$u"
        check "$u の Samba のアカウントがないか、止まっている" samba_off "$u"
    done
fi

printf '\n%d 項目のうち %d 項目が通った' "$((passed + failed))" "$passed"
if [ "$failed" -gt 0 ]; then
    printf '(✗ が %d 項目)\n' "$failed"
    exit 1
fi
printf '\n'
