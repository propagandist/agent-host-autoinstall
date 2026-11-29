# 手元の PC での作業をまとめたもの。一覧は just(または just --list)
# Windows では Git Bash で動かす(Linux の道具が要るものは Docker の Ubuntu 26.04 で動かす)
set shell := ["bash", "-euo", "pipefail", "-c"]
set windows-shell := ["C:/Program Files/Git/bin/bash.exe", "-euo", "pipefail", "-c"]

env := "autoinstall/env.yaml"
ubuntu := "ubuntu-26.04.1-desktop-amd64.iso"

# 相対パスの引数(env.yaml、出力先、書き出したファイル)を、just を呼んだディレクトリから見るため(scripts/local/envs.sh)。
# 構成リポジトリから just -f tool/justfile ... で呼んでも、構成リポジトリの hosts/ などを渡せる(docs/fleet.md)
export AGENT_HOST_CALLER_DIR := invocation_directory()

_default:
    @just --list --unsorted

# Ubuntu の ISO を build/ に取得して SHA256 を照合する
fetch-iso:
    mkdir -p build
    curl -fL -C - -o build/{{ubuntu}} https://releases.ubuntu.com/26.04/{{ubuntu}}
    cd build && curl -fsSL https://releases.ubuntu.com/26.04/SHA256SUMS | grep ' \*{{ubuntu}}$' | sha256sum -c

# env.yaml を検査する(値の形、CHANGE_ME の残り、知らないキー)。複数渡すと前から順に重ねる(後のファイルの値が勝つ)
check-env +envs=env:
    scripts/local/iso.sh check {{envs}}

# インストール用の ISO を作る(USB には Rufus の DD イメージのモードで書き込む)。env.yaml は複数渡せる
iso out="build/agent-host.iso" +envs=env:
    scripts/local/iso.sh build build/{{ubuntu}} {{out}} {{envs}}

# shellcheck と構文の検査
lint:
    scripts/local/in-ubuntu.sh shellcheck shellcheck bash -c 'shellcheck -x scripts/*.sh scripts/lib/*.sh scripts/post-install/*.sh scripts/first-login/*.sh scripts/local/*.sh scripts/notify/agent-host-diskcheck scripts/notify/agent-host-ups-notify scripts/migrate/agent-host-* scripts/passwd/agent-host-passwd examples/fleet/scripts/*.sh'
    scripts/local/in-ubuntu.sh python3 python3 python3 -c 'import ast; [ast.parse(open(f, encoding="utf-8").read(), f) for f in ("scripts/notify/agent-notify", "scripts/perf/agent-host-perf", "scripts/render-autoinstall.py", "scripts/post-install/mozc-config.py", "scripts/local/gen-cover.py", "scripts/local/guide-check.py", "scripts/local/versions.py", "tests/run.py", "tests/test_render.py", "tests/test_agent_home.py", "tests/test_backup.py", "tests/test_notify.py", "tests/test_perf.py", "tests/test_envs.py", "tests/test_mozc_config.py")]'
    @echo "検査は問題ない"

# env.yaml の検査と、/opt/agent-host に置くものの試験(tests/。ホストは要らない)。root が要る試験もあるので、
# 手元が Linux でもいつも Docker の Ubuntu 26.04 の中で root として流す。--no-skip で、飛ばした試験があれば失敗にする
test *args:
    scripts/local/in-ubuntu.sh "python3-yaml git zstd samba" ! python3 tests/run.py {{args}}

# 詳細な設定手順書の PDF を build/setup-guide/ に作る(Docker の TeX Live で作る。初回はイメージの作成に数分かかる)
guide:
    scripts/local/build-guide.sh

# 手順書の PDF を作り、余白へのはみ出しがないかを確かめる(ログの Overfull、コマンドの枠の長い行、ページの画像の余白)
guide-check: guide
    scripts/local/guide-check.sh

# 固定している版と上流の最新を並べる(読むだけ。リリースを始める前に見直す。docs/release.md)
versions:
    scripts/local/in-ubuntu.sh "python3" "python3" python3 scripts/local/versions.py

# リリースの前の確認(release か hotfix のブランチで、コミット済みであること、検査と PDF の作成が通ること)。手順は docs/release.md
release-check:
    case "$(git branch --show-current)" in release/*|hotfix/*) ;; *) echo "release/<版> か hotfix/<版> のブランチで実行する" >&2; exit 1 ;; esac
    git diff --quiet && git diff --cached --quiet || { echo "コミットしていない変更がある" >&2; exit 1; }
    v="$(git branch --show-current)"; v="${v#*/}"; grep -q "^## \[$v\] - .* — ." CHANGELOG.md || { echo "CHANGELOG.md に ## [$v] - <日付> — <位置づけ> の見出しがない" >&2; exit 1; }
    just lint
    just test --no-skip
    just guide-check
    @echo "リリースの前の確認は問題ない。次は VM での入れなおしと受け入れテスト(docs/release.md)"

# 利用者の RDP の接続ファイルを build/<ホスト>-<ポート>.rdp に作る(ポートとユーザーは env.yaml の users の port と rdp.username。
# ユーザーを省くと、接続ファイルにユーザー名を書かない)
rdp host port="3389" user="":
    case '{{user}}' in *[!A-Za-z0-9._@-]*) echo "ユーザー名に使えない文字がある: {{user}}" >&2; exit 2 ;; esac
    mkdir -p build
    sed -e 's/\r$//' -e 's/^full address:s:.*/full address:s:{{host}}:{{port}}/' -e '{{ if user == "" { "/^username:s:/d" } else { "s/^username:s:.*/username:s:" + user + "/" } }}' -e 's/$/\r/' docs/agent-host.rdp.example > build/{{host}}-{{port}}.rdp
    @echo "作成した: build/{{host}}-{{port}}.rdp(ダブルクリックで接続)"

# sysadmin で SSH する(AGENT_HOST_SSH_OPTS でオプションを足せる)
ssh host:
    ssh ${AGENT_HOST_SSH_OPTS:-} sysadmin@{{host}}

# ホストの状態を見る(置いた版と成功した版、構成、RDP、セッション、ディスク、メモリ、失敗した unit)
status host:
    scripts/local/host.sh status {{host}}

# メモリと CPU をサービス・利用者のセッション・アプリの単位で見る(CPU は secs 秒の平均。システムが使う分を減らすときの物差し)
footprint host secs="30":
    scripts/local/host.sh footprint {{host}} {{secs}}

# 台帳のためにホストの情報を YAML で出す(機種、シリアル、MAC、ディスク、メモリ、OS、置いた版、鍵の指紋)
facts host:
    scripts/local/host.sh facts {{host}}

# 仕様どおりに構成されているかを確かめる(読むだけ。✗ があれば失敗する。sudo のパスワードを聞かれる)
verify host:
    scripts/local/host.sh verify {{host}}

# 利用者ごとに RDP の認証が通るかを確かめる(FreeRDP。画面は開かない)。env.yaml の users の仮のパスワードで確かめ、
# 本人が変えていれば「未検証」と出る。今のパスワードで確かめるなら: just verify-rdp <ホスト> --ask <利用者> <env.yaml>
verify-rdp host +args=env:
    scripts/local/host.sh verify-rdp {{host}} {{args}}

# VirtualBox の VM に入れなおし、検査・電源を切ったあと・セッションが落ちたあとを通しで確かめる(VM の中身は消える。1〜2 時間)
vm-test +envs="build/test/env.yaml":
    scripts/local/vm-test.sh {{envs}}

# リリースの画面の確認のため、vm-test の VM に手元の Windows の mstsc で全員同時につなぐ一式を build/rdp-check/ に作る
# (接続ファイルと、SSH のトンネル・認証情報・mstsc をまとめて開くバッチ。試験の env.yaml の仮のパスワードが入る)
rdp-check +envs="build/test/env.yaml":
    scripts/local/rdp-check.sh {{envs}}

# Windows 11 の VM(QEMU/KVM)を立てて操作する(エージェントが Windows の側を確かめるため)。just win-vm で使い方
win-vm *args:
    scripts/local/win-vm.sh {{args}}

# 負荷の履歴と速さの測定をまとめて見る(読むだけ。sudo は要らない)。日数(1〜35。既定 7)と --json を渡せる
perf host *args:
    scripts/local/host.sh perf {{host}} {{args}}

# 速さを今すぐ測る(約 3 分。ハードウェアや設定を変える前後に。sudo のパスワードを聞かれる)。忙しければ測らない。--force で測る
perf-bench host *args:
    scripts/local/host.sh perf-bench {{host}} {{args}}

# 構成・first-login・セッションの見張りの記録を見る
logs host:
    scripts/local/host.sh logs {{host}}

# スクリプトと env.yaml の変更をホストに反映して構成を再実行する(OS は入れなおさない)。env.yaml は複数渡せる
update host +envs=env:
    scripts/local/host.sh update {{host}} {{envs}}

# 移行の書き出し(既定は build/backups/。ログインの情報が入る)
backup host out="":
    scripts/local/host.sh backup {{host}} {{out}}

# 移行の取り込み(構成が終わったホストに)
restore host file:
    scripts/local/host.sh restore {{host}} {{file}}
