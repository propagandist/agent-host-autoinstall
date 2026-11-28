#!/usr/bin/env bash
# env.yaml の samba を選んだら、利用者が手元のエクスプローラーから自分のホームを開けるように Samba(smbd)を構成する
# (\\<ホスト>\<利用者> をネットワーク ドライブにつなぐ。Issue #76)。ufw の 445 番は 40-ssh-ufw.sh が開ける。
# - 共有は本人のホーム全体([homes])だけ。本人しか入れず、一覧に出さない。SFTP と届く範囲は同じ
# - SMB3 だけ・暗号化は必須・445 番だけ(NetBIOS と nmbd は使わない)・印刷なし・guest なし
# - smbd は認証のあと利用者の権限で動くので、root が利用者のホームを読み書きしない。共有の外を指すリンクはたどらない
#   (wide links は既定の no)
# - パスワード: Samba のアカウントがまだないときだけ、RDP と同じ仮のパスワード(users[].rdp.initial_password)を入れる。
#   本人は agent-host-passwd で RDP と一緒に変える(20-sessions.sh が置く)。変えた値は上書きしない
# - env.yaml から外した利用者は、Samba のアカウントを止める(戻せば有効に戻す)
# 選ばなくなったら smbd を止める(入れたパッケージとアカウントは消さない。戻せば元のパスワードで使える)。
set -euo pipefail
# shellcheck source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
load_env

samba_has() { command -v pdbedit >/dev/null && pdbedit -L -u "$1" >/dev/null 2>&1; }
# 止めたアカウントは Account Flags に D が付く([DU         ] の形。Samba 4.23、Docker で確認)
samba_disabled() { pdbedit -v -u "$1" 2>/dev/null | grep -q '^Account Flags:.*\[[^]]*D'; }
removed=()
for u in $(getent group "$AH_USERS_GROUP" | cut -d: -f4 | tr ',' ' '); do
    case " $AH_USERS " in *" $u "*) continue ;; esac
    removed+=("$u")
done

if [ "${AH_SAMBA:-0}" != 1 ]; then
    if systemctl is-enabled --quiet smbd.service 2>/dev/null || systemctl is-active --quiet smbd.service; then
        systemctl disable --now smbd.service
        log "env.yaml の samba が false なので smbd を止めた(パッケージとアカウントは残す)"
    fi
    exit 0
fi

# 版は固定しない。LAN に 445 番を開けるので、セキュリティ更新を unattended-upgrades で受ける。
# 推奨(wsdd など、ネットワークに名前を知らせるもの)は入れない
apt-get install -y --no-install-recommends samba

# --- 設定 ---
# パッケージの smb.conf は一度だけ smb.conf.dist に残し、全体を置き換える
[ -e /etc/samba/smb.conf.dist ] || cp -p /etc/samba/smb.conf /etc/samba/smb.conf.dist
conf_new="$(mktemp)"
cat >"$conf_new" <<'CONF'
# agent-host-autoinstall(45-samba.sh)が置いた設定。手で直しても just update で戻る
[global]
   server role = standalone server
   workgroup = WORKGROUP
   passdb backend = tdbsam
   # SMB3 だけ。暗号化は必須(署名の条件も満たす)
   server min protocol = SMB3
   server smb encrypt = required
   # NetBIOS(137〜139 番、nmbd)は使わない。445 番だけ
   disable netbios = yes
   smb ports = 445
   # 印刷と guest を止める。名前なしでは何も見せない
   load printers = no
   printing = bsd
   printcap name = /dev/null
   disable spoolss = yes
   map to guest = never
   restrict anonymous = 2
   # 利用者が自分で共有を足せないようにする
   usershare max shares = 0
   # Linux のアカウントの期限切れ(外した利用者)も PAM で見る。Samba のパスワードは Linux のものとつなげない
   obey pam restrictions = yes
   unix password sync = no
   logging = file
   log file = /var/log/samba/log.%m
   max log size = 1000

# 本人のホーム(\\<ホスト>\<利用者>)。本人だけが入れ、一覧に出さない
[homes]
   comment = home
   browseable = no
   valid users = %S
   read only = no
   # Windows から置いたファイルに実行権を付けない(付くと git の差分に mode の変更が出る)
   map archive = no
   create mask = 0644
   directory mask = 0755
CONF
testparm -s "$conf_new" >/dev/null 2>&1 || { log "smb.conf の検査(testparm)が通らない"; testparm -s "$conf_new"; exit 1; }
changed=false
if ! cmp -s "$conf_new" /etc/samba/smb.conf; then
    install -m 644 "$conf_new" /etc/samba/smb.conf
    changed=true
fi
rm -f "$conf_new"

# nmbd(NetBIOS の名前)は使わない。パッケージが起動するので止める
systemctl disable --now nmbd.service >/dev/null 2>&1 || true
systemctl mask nmbd.service >/dev/null 2>&1 || true

# --- アカウントの方針: 5 回続けて間違えたら 10 分止める(LAN の中からの総当たりを遅らせる) ---
set_policy() {
    local now
    now="$(pdbedit -P "$1" 2>/dev/null | sed -n 's/.*value is: *//p')"
    [ "$now" = "$2" ] || { pdbedit -P "$1" -C "$2" >/dev/null; log "Samba のアカウントの方針「$1」を $2 にした"; }
}
set_policy "bad lockout attempt" 5
set_policy "lockout duration" 10
set_policy "reset count minutes" 10

# --- 利用者のアカウント ---
setup_samba_user() {
    if ! samba_has "$AGENT_USER"; then
        printf '%s\n%s\n' "$AH_RDP_INITIAL_PASSWORD" "$AH_RDP_INITIAL_PASSWORD" | smbpasswd -a -s "$AGENT_USER" >/dev/null
        log "$AGENT_USER の Samba のアカウントを作り、RDP と同じ仮のパスワードを入れた(本人が agent-host-passwd で変える)"
    elif samba_disabled "$AGENT_USER"; then
        smbpasswd -e "$AGENT_USER" >/dev/null
        log "$AGENT_USER の Samba のアカウントを有効に戻した"
    fi
}
for_each_user setup_samba_user
for u in "${removed[@]}"; do
    if samba_has "$u" && ! samba_disabled "$u"; then
        smbpasswd -d "$u" >/dev/null
        log "$u は env.yaml の users にないので、Samba のアカウントを止めた"
    fi
done

systemctl enable smbd.service >/dev/null 2>&1
if $changed && systemctl is-active --quiet smbd.service; then
    # 待ち受けるポートの変更は再読み込みでは効かないので再起動する(つないでいる人は切れ、つなぎなおす)
    systemctl restart smbd.service
else
    systemctl start smbd.service
fi
log "Samba で利用者のホームを共有した(445 番。SMB3 と暗号化だけ)"
