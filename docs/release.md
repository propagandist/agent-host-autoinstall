# リリースの手順

GitFlow の release ブランチで版を決め、確かめてから main に入れる。
タグを push すると GitHub Actions(`.github/workflows/release.yml`)が手順書の PDF を作り、GitHub Release に付ける。

## 版の付け方

[Semantic Versioning](https://semver.org/lang/ja/) で、タグは `v<メジャー>.<マイナー>.<パッチ>`。

| 上げる桁 | 変更 |
|---|---|
| パッチ | 固定したバージョンの更新、修正、文書の直し |
| マイナー | 機能や env.yaml の項目の追加(既存の env.yaml はそのまま使える) |
| メジャー | env.yaml の互換性がなくなる変更(既存の env.yaml を直さないと ISO を作れない) |

0.x のあいだは、env.yaml の互換性がなくなる変更もマイナーを上げる(例: 0.2.0 → 0.3.0)。互換性の約束は 1.0.0 からで、そこからは上の表のとおりメジャーを上げる。どの版でも、互換性がなくなる変更は CHANGELOG の「env.yaml の変更」に、各ホストの env.yaml で直すことを書く。

リリースは VM での受け入れテストが通ったら出す(最初は v0.1.0)。実機での確認は必須にせず、実機で問題が出たら hotfix で直す(下の「実機で問題が出たとき」)。しばらく運用して問題がないと判断するまでは 0.x とし、GitHub では pre-release にする。

## 成果物

- 詳細な設定手順書の PDF(`agent-host-setup-guide-v<版>.pdf`)。表紙とフッターに日付とタグが入る
- ソース(GitHub が zip と tar.gz を自動で付ける)
- **ISO は成果物にしない。** env.yaml のパスワードのハッシュ、RDP の仮のパスワード、Webhook の URL が入るため。使う人が自分の env.yaml で `just iso` を実行して作る

## 初めて行うときの準備

git-flow のタグに `v` を付ける(手元の設定で、リポジトリには入らない)。

```sh
git config gitflow.prefix.versiontag v
```

`just vm-test` のための試験用の env.yaml を `build/test/env.yaml` に作る(build/ はコミットされない)。Ubuntu の ISO は `just fetch-iso` で build/ に取得しておく。

- `lan_cidrs` に VM の NAT の `10.0.2.0/24`(VirtualBox も QEMU の user モードも同じ)を入れる(VM の 22 は手元の PC の 127.0.0.1:2222 に、RDP の 3389〜3392 は 127.0.0.1:13389〜13392 に転送する)
- `keyboard_layout` は、確かめる人の手元のキーボードに合わせる(日本語キーボードなら `jp`)。`us` のまま日本語キーボードの mstsc からつなぐと、半角/全角キーが `` ` `` として届き、押しっぱなしのまま入り続ける
- `users` は 2 人以上にし、`port` は 3389〜3392 にする(vm-test は 1 人目のセッションを落とし、2 人目が続いていることも確かめる)。`dev_ports` は `port` と重ねない(例 `3000:3099`)
- 同じ Windows から mstsc で 2 人分を同時につなぐときは、2 つ目を `127.0.0.2:<転送先のポート>` にする(127.0.0.1 への 2 つ目は mstsc が「既に進行中のコンソール セッション」で止める)。VirtualBox の転送も 127.0.0.2 に足す(`VBoxManage controlvm <VM> natpf1 "<名前>,tcp,127.0.0.2,<ポート>,,<ポート - 10000>"`)
- 試験用の鍵を作り(`ssh-keygen -t ed25519 -f build/test/id_ed25519 -N ""`)、公開鍵を `sysadmin.ssh_authorized_keys` に入れる
- sudo のパスワードは、実行したときに聞かれる(環境変数 `AGENT_HOST_SUDO_PASSWORD` でも渡せる)
- `editors`・`agents`・`clouds` などは、確かめたいものをすべて選んでおく。`samba: true` にする(vm-test の段 5 が Samba を確かめる)
- VM の名前・CPU・メモリなどは環境変数で変えられる(`scripts/local/vm-test.sh` の先頭)。Windows で Hyper-V(Docker Desktop)と共存させると、CPU 2 つ以上でゲストが止まった(docs/notes.md)ので、VirtualBox の既定は CPU 1(QEMU は 2)

VM の道具は自動で選ぶ(`AGENT_HOST_VM_BACKEND` で `virtualbox` か `qemu` に決められる)。VBoxManage があれば VirtualBox、なくて QEMU と `/dev/kvm` があれば QEMU/KVM。

- エージェントのホストで回すときは、そのホストの env.yaml で `vm: true` にして `just update` する(66-vm.sh が QEMU/KVM と UEFI のファームウェアを入れ、利用者を kvm に入れる)。kvm のグループは次のログインから効くが、それまでも vm-test が `sg kvm` で実行しなおすので、そのまま回せる
- Windows の側(リモート デスクトップ接続)を確かめるときは、`just win-vm up` で Windows 11 の VM を立てる(初回は ISO と OpenSSH の MSI を取り、HDD のホストで 1〜2 時間で入る)。操作は `just win-vm ssh`・`gui`・`screenshot`・`keys`・`type`・`click`(`scripts/local/win-vm.sh` の先頭)。メモリを 6GB 使うので、vm-test の VM と同時に動かすときはホストの空きを見る
- QEMU の VM は `build/vm/<名前>/` に置く(ディスク、UEFI の変数、pid、シリアルのログ `serial.log`)。画面は出さない
- ほかの利用者と共有するホストでは、転送のポートを取り合わないよう人ごとに変える(`AGENT_HOST_VM_SSH_PORT`(既定 2222)、`AGENT_HOST_VM_RDP_PORT_OFFSET`(既定 10000))。使われていれば、入れなおす前に止まる
- 人が見ていないので、sudo のパスワードは `AGENT_HOST_SUDO_PASSWORD` で渡す

## 手順

例は v0.1.0。

1. 入れたい feature を develop にマージしておく(`git flow feature finish --no-ff <名前>`)
   - 固定の版を見直す。`just versions` で固定の版と上流の最新を並べ、上げるものは feature ブランチで上げて develop に入れる(SHA256 の取り方は各スクリプトの先頭のコメント)。セキュリティの修正は必ず上げる。ほかは上げるか見送るかを決め、見送ったものは理由を CHANGELOG の「変更」に書く。上げたものは手順書の付録「固定しているバージョン」も直す(手順 3)。動くかは手順 5 の VM で確かめる
2. release ブランチを作る
   ```sh
   git checkout develop && git pull
   git flow release start 0.1.0
   ```
3. 版の内容を書く(このブランチでは版の記録と文書の手直しだけを行い、機能は足さない)
   - `CHANGELOG.md` の `## [未リリース]` を `## [0.1.0] - <日付> — <位置づけ>` にし(位置づけは日本語 4〜27 字。例: 最初の版。Release の名前「v0.1.0 — 最初の版」になる)、上に空の `## [未リリース]` を足す。「確認した環境」に、VM と実機で確かめた範囲を書く
   - 「env.yaml の変更」の欄に、構成リポジトリの各ホストの env.yaml で直すこと(項目の追加・名前の変更・使えなくなった値)を書く。なければ「なし」。互換性がなくなる変更ならメジャーを上げる(0.x のあいだはマイナー)
   - 手順書(docs/setup-guide.tex)の付録「固定しているバージョン」の日付と値を、スクリプトの先頭の値に合わせる
   - docs/notes.md の「検証した環境」と「確認できていないこと」を直す
   - コミットする
4. リリースの前の確認
   ```sh
   just release-check    # コミット済みか、CHANGELOG の節、lint、just test、PDF の作成とはみ出しの検査
   ```
5. release ブランチのスクリプトで VM に新しく入れなおし、受け入れテスト(docs/acceptance-test.md)を行う。直したら release ブランチにコミットし、4 をやりなおす(VM の確かめなおしは下のとおり)
   ```sh
   just vm-test          # 入れなおし → verify・verify-rdp(全員) → 電源を切って戻るか → 1 人目のセッションが落ちて、その人だけ戻るか
                         # → 機能ごとの確認(ホームの隔離、Samba、パスワードの変更、just update のあと)
   ```
   VM での確認は、版ごとにこの 1 回にまとめる(feature ブランチでは流さない。CLAUDE.md の「検証」)。同じ VM のまま、このマイルストーンの Issue の受け入れ基準のうち「(リリースの VM で)」と書いたものも行う。VM は 6 の仕上げまで止めない。ここで見つかったものを直したら、入れ方(autoinstall.yaml、late-commands、setup-provision.sh・provision.sh)に触れていなければ、同じ VM に `just update` を当てて `AGENT_HOST_VM_REUSE=1 just vm-test` で確かめる。入れ方に触れたら入れなおす。文書だけなら流さない。どのコミットで入れなおし、どれを update で確かめたかを CHANGELOG の「確認した環境」に書く

   vm-test の段 5 は、互いのホームが読めないこと、Samba(試験の env が `samba: true` のとき)、1 人目のパスワードの変更と、そのあとの `just update` を機械で確かめる(終わったら 1 人目を仮のパスワードに戻す)。

   通ったら、残りの人が確かめるもの(RDP の画面と日本語入力、エージェントが動くこと、切断しても続くこと、2 人で同時に RDP できること)を RDP で行う。手元の Windows から全員同時につなぐ一式は `just rdp-check` で作る(build/rdp-check/ を手元の Windows に写し、`rdp-check.cmd <エージェントのホスト>` を開く。SSH のトンネル、試験の仮のパスワードの `cmdkey`、全員の mstsc をまとめて開き、終わったら認証情報を消す)
6. 仕上げる(main へのマージ、タグ、develop への戻し)
   ```sh
   git flow release finish -m "v0.1.0" 0.1.0
   git push origin main develop --tags
   ```
7. GitHub の Actions で `release` が通り、Releases に v0.1.0 と PDF ができたことを確かめる。PDF を開き、表紙の版が `v0.1.0` になっていること
8. 出したあとを片付ける(ここまで済んで、リリースの作業が終わる)
   - このマイルストーンの Issue を 1 件ずつ見て、受け入れ基準をどこまで何で確かめたかを、時点を添えてコメントに書いてから閉じる。実機でしか確かめられない基準が残るものは閉じず、残りをコメントに書く。マイルストーンの Issue が片付いたら、マイルストーンも閉じる
   - 構成リポジトリ(docs/fleet.md)に、版が出たことと、この版で要らなくなった手での回避を書く。ホストへの反映(`just update <ホスト>`)は管理者の作業

## うまくいかなかったとき

- **Actions が失敗した:** 直したものを hotfix(下と同じ手順。main から `git flow hotfix start 0.1.1`)として出す。タグは付けなおさない
- **CHANGELOG の節がないと言われた:** 見出しが `## [0.1.0] - <日付> — <位置づけ>` の形か(タグの `v` は付けない。` — ` は前後に空白のある em dash)
- **PDF だけ作りなおしたい:** Actions の画面から、失敗した実行を再実行する。Release が先にできていれば、手元で `just guide` を実行し `gh release upload v0.1.0 <PDF> --clobber` で差し替える

## 実機で問題が出たとき(hotfix)

リリースした版で、実機(や VM)で問題が見つかったら、main から hotfix ブランチを作り、パッチの版を出す。例は v0.1.1。

1. hotfix ブランチを作る
   ```sh
   git checkout main && git pull
   git flow hotfix start 0.1.1
   ```
2. 直してコミットする。`CHANGELOG.md` に `## [0.1.1] - <日付> — <位置づけ>`(手順 3 と同じ形。例: 実機の RDP を直す版)を足し、直したこと、確認した環境(実機か VM か)、「env.yaml の変更」(なければ「なし」)を書く。docs/notes.md にも、何が起きてどう直したかを書く
3. 確かめる
   ```sh
   just release-check    # hotfix ブランチでも使える
   ```
   VM で確かめられることは VM で(`just vm-test`)、実機でしか起きない問題は、その実機に `just update` して直ったことを確かめる(`just verify <ホスト>`)
4. 仕上げる(main と develop へのマージ、タグ)。タグの push で Actions が Release と PDF を作る
   ```sh
   git flow hotfix finish -m "v0.1.1" 0.1.1
   git push origin main develop --tags
   ```
5. 構成リポジトリ(docs/fleet.md)で、submodule を新しいタグにして、問題の出たホストから反映する

## 公開するとき

リポジトリを Public にするときに行う。

- GitHub の secret scanning と push protection を有効にする
- `git log --all --format='%ae %ce' | sort -u` で、作成者のメールアドレスが noreply などの公開してよいものだけであることを確かめる
- main と develop に、強制 push と削除を禁止する保護を入れる(Private のリポジトリでは、契約によっては設定できない)
- 既定ブランチを main にする(開いた人がリリース済みの状態を見る)。マージ済みのブランチを自動で消す設定(`delete_branch_on_merge`)が入っていることを確かめる
- About 欄の description(日本語 1 文、60〜80 字)と topics(6 個)が入っていることを確かめる。Zenn などの紹介記事を公開したら、Website にその URL を入れる
- 公開したあとで、`gh api repos/<owner>/<repo>/license --jq .license.spdx_id` が `Apache-2.0` になること、右柱に `v0.1.0 — 最初の版` のような Release が出ていることを確かめる
