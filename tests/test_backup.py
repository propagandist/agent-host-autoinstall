"""移行の書き出し(agent-host-backup)が、作りなおせるものだけを除き、原本を除かないことの試験(Issue #4)と、
書き出しと取り込みが、利用者の置いたリンクをたどって root のファイルを読み書きしないことの試験(Issue #23)。

実物の scripts/migrate/agent-host-backup を root で動かすので、使い捨てのコンテナ(just test は Docker の中で root で動く)の
ときだけ実行する。/opt/agent-host/lib と agent ユーザーを作る。
"""
import os
import pwd
import shutil
import subprocess
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOME = "/home/agent"
WORK = f"{HOME}/work"

IN_CONTAINER = os.path.exists("/.dockerenv") and os.geteuid() == 0 and shutil.which("git") and shutil.which("zstd")


def run(*args, **kw):
    return subprocess.run(args, check=True, capture_output=True, text=True, **kw)


def write(path, text="x\n"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


@unittest.skipUnless(IN_CONTAINER, "使い捨てのコンテナの中で root のときだけ(git と zstd も要る)")
class TestBackupExcludes(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        os.makedirs("/opt/agent-host/lib", exist_ok=True)
        shutil.copy(os.path.join(REPO, "scripts", "lib", "common.sh"), "/opt/agent-host/lib/common.sh")
        # 書き出しは env.sh の利用者(AH_USERS)全員の分を書く
        write("/opt/agent-host/env.sh", "AH_USERS=agent\n")
        write("/opt/agent-host/users/agent.env", "AH_USER_PORT=3389\n")
        try:
            pwd.getpwnam("agent")
        except KeyError:
            run("useradd", "--create-home", "--shell", "/bin/bash", "agent")
        shutil.rmtree(WORK, ignore_errors=True)
        proj = f"{WORK}/proj"
        git = ["git", "-C", proj, "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        write(f"{proj}/dist/committed.txt")
        write(f"{proj}/src/main.py")
        write(f"{proj}/target", "a file named target\n")
        run("git", "init", "-q", "-b", "main", proj)
        run(*git, "add", "-A")
        run(*git, "commit", "-q", "-m", "first")
        # push していないブランチ(名前が除外の名前と同じ)
        run(*git, "branch", "dist")
        run(*git, "branch", "feature/target")
        write(f"{proj}/dist/untracked.txt")
        # 作りなおせるもの
        write(f"{proj}/node_modules/left-pad/index.js")
        write(f"{proj}/src/__pycache__/main.cpython-314.pyc")
        write(f"{proj}/.venv/bin/python")
        # git 管理でないディレクトリの中の dist
        write(f"{WORK}/notes/dist/report.md")
        # Orca のキャッシュと設定
        write(f"{HOME}/.config/orca/Cache/data_0")
        write(f"{HOME}/.config/orca/Partitions/p/Code Cache/js/index")
        write(f"{HOME}/.config/orca/Preferences", "{}\n")
        # 動いている Orca の印(Issue #52)
        write(f"{HOME}/.config/orca/orcad.lock", "{}\n")
        if not os.path.lexists(f"{HOME}/.config/orca/SingletonLock"):  # TestRestore からもう一度呼ばれる
            os.symlink("old-host-123", f"{HOME}/.config/orca/SingletonLock")
        # クラウドの CLI と Gitea CLI のログイン(Issue #7)
        write(f"{HOME}/.aws/config")
        write(f"{HOME}/.config/gcloud/credentials.db")
        write(f"{HOME}/.config/gcloud/logs/2026.10.25/x.log")
        write(f"{HOME}/.azure/msal_token_cache.json")
        write(f"{HOME}/.config/tea/config.yml")
        run("chown", "-R", "agent:agent", HOME)
        # 利用者が途中のディレクトリを、root だけが読めるディレクトリへのリンクにする(Issue #23)
        write("/srv/ah-secret/config.json", "ROOT-ONLY\n")
        os.chmod("/srv/ah-secret/config.json", 0o600)
        os.chmod("/srv/ah-secret", 0o700)
        run("runuser", "-u", "agent", "--", "ln", "-sfn", "/srv/ah-secret", f"{HOME}/.docker")
        # 通り抜けはできる(711)が、その先のファイルは読めない場合
        write("/srv/ah-711/keyrings/login.keyring", "ROOT-711\n")
        os.chmod("/srv/ah-711/keyrings/login.keyring", 0o600)
        os.chmod("/srv/ah-711", 0o711)
        run("runuser", "-u", "agent", "--", "mkdir", "-p", f"{HOME}/.local")
        run("runuser", "-u", "agent", "--", "ln", "-sfn", "/srv/ah-711", f"{HOME}/.local/share")
        # rootless Docker のコンテナが作ったデータのように、~/work の中に利用者の読めないディレクトリがある
        write(f"{WORK}/proj/pgdata/base/1")
        # 持ち主は別の UID なら何でもよい。rootless Docker の中の試験でも chown できるよう、65536 より小さくする
        run("chown", "-R", "59998:59998", f"{WORK}/proj/pgdata")
        os.chmod(f"{WORK}/proj/pgdata", 0o700)
        out = tempfile.mkdtemp()
        cls.archive = os.path.join(out, "backup.tar.zst")
        with open(cls.archive, "wb") as f:
            subprocess.run(["bash", os.path.join(REPO, "scripts", "migrate", "agent-host-backup")],
                           stdout=f, stderr=subprocess.PIPE, check=True)
        # 書き出しは root の tar のあとに利用者ごとの tar が続くので、-i で全部を読む
        cls.members = set(run("tar", "--zstd", "-i", "-tf", cls.archive).stdout.splitlines())
        cls.manifest = run("tar", "--zstd", "-i", "-xOf", cls.archive, "agent-host-manifest.txt").stdout
        cls.contents = subprocess.run(["tar", "--zstd", "-i", "-xOf", cls.archive], check=True, capture_output=True).stdout

    def has(self, path):
        p = path.lstrip("/")
        return any(m.rstrip("/") == p or m.startswith(p + "/") for m in self.members)

    def test_originals_are_kept(self):
        for path in (f"{WORK}/proj/dist/committed.txt", f"{WORK}/proj/dist/untracked.txt", f"{WORK}/proj/target",
                     f"{WORK}/proj/src/main.py", f"{WORK}/notes/dist/report.md",
                     f"{WORK}/proj/.git/refs/heads/dist", f"{WORK}/proj/.git/refs/heads/feature/target",
                     f"{HOME}/.config/orca/Preferences", f"{HOME}/.aws/config",
                     f"{HOME}/.config/gcloud/credentials.db", f"{HOME}/.azure/msal_token_cache.json",
                     f"{HOME}/.config/tea/config.yml"):
            with self.subTest(path=path):
                self.assertTrue(self.has(path), path)

    def test_rebuildable_are_excluded(self):
        for path in (f"{WORK}/proj/node_modules", f"{WORK}/proj/src/__pycache__", f"{WORK}/proj/.venv",
                     f"{HOME}/.config/orca/Cache", f"{HOME}/.config/orca/Partitions/p/Code Cache",
                     f"{HOME}/.config/orca/orcad.lock", f"{HOME}/.config/orca/SingletonLock",
                     f"{HOME}/.config/gcloud/logs"):
            with self.subTest(path=path):
                self.assertFalse(self.has(path), path)

    def test_manifest_lists_users(self):
        # 取り込みは利用者ごとに UID を比べ、このホストにいない人の分を除く
        self.assertIn(f"uid.agent={pwd.getpwnam('agent').pw_uid}", self.manifest)
        self.assertIn("home.agent=home/agent", self.manifest)

    def test_root_only_file_behind_link_is_not_read(self):
        # ホームの分は利用者の権限で読むので、リンクの先の root だけが読めるファイルは入らない(Issue #23)
        self.assertFalse(self.has(f"{HOME}/.docker/config.json"))
        self.assertNotIn(b"ROOT-ONLY", self.contents)
        self.assertNotIn(b"ROOT-711", self.contents)

    def test_unreadable_are_reported_and_others_kept(self):
        # 利用者に読めないものは書き出しを止めずに除き、記録に残す。ほかのものは書き出す
        self.assertIn(f"unreadable={WORK.lstrip('/')}/proj/pgdata", self.manifest)
        self.assertIn(f"unreadable={HOME.lstrip('/')}/.local/share/keyrings/login.keyring", self.manifest)
        self.assertFalse(self.has(f"{WORK}/proj/pgdata"))
        self.assertTrue(self.has(f"{WORK}/proj/src/main.py"))

    def test_manifest_lists_excluded(self):
        self.assertIn(f"excluded={WORK.lstrip('/')}/proj/node_modules", self.manifest)
        self.assertIn(f"excluded={WORK.lstrip('/')}/proj/.venv", self.manifest)


def restore(archive):
    with open(archive, "rb") as f:
        return subprocess.run(["bash", os.path.join(REPO, "scripts", "migrate", "agent-host-restore")],
                              stdin=f, capture_output=True, text=True)


@unittest.skipUnless(IN_CONTAINER, "使い捨てのコンテナの中で root のときだけ(git と zstd も要る)")
class TestRestore(unittest.TestCase):
    """取り込みが、ホームの分を利用者の権限で展開すること(Issue #23)。"""

    @classmethod
    def setUpClass(cls):
        TestBackupExcludes.setUpClass()
        cls.archive = TestBackupExcludes.archive
        write("/var/lib/agent-host/provisioned", "")
        # 取り込み先は入れなおしたばかりのホームとして、書き出しの試験で置いたホームの外へのリンクを片づける
        for link in (f"{HOME}/.docker", f"{HOME}/.local/share"):
            os.remove(link)

    def setUp(self):
        shutil.rmtree("/srv/ah-out", ignore_errors=True)
        os.makedirs("/srv/ah-out", mode=0o755)

    def test_restored_as_user(self):
        shutil.rmtree(f"{HOME}/.aws")
        r = restore(self.archive)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(os.path.exists(f"{HOME}/.aws/config"))
        self.assertEqual(pwd.getpwuid(os.stat(f"{HOME}/.aws/config").st_uid).pw_name, "agent")

    def test_existing_relative_link_is_not_followed(self):
        # 取り込む前のホームに、ホームの外を指す相対パスのリンクがあっても、その先に書かない。
        # 書庫に項目のある ~/.config/tea などは tar がリンクを置き換えるので、項目のない ~/.config をリンクにする
        os.rename(f"{HOME}/.config", f"{HOME}/.config.keep")
        try:
            run("runuser", "-u", "agent", "--", "ln", "-sfn", "../../srv/ah-out", f"{HOME}/.config")
            r = restore(self.archive)
            self.assertEqual(os.listdir("/srv/ah-out"), [])
            # 利用者の権限では書けずに、その人の取り込みは失敗として終わる(ホストの身元とほかの人の分は続ける)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("取り込みに失敗した利用者: agent", r.stderr)
        finally:
            os.remove(f"{HOME}/.config")
            os.rename(f"{HOME}/.config.keep", f"{HOME}/.config")

    def test_orca_lock_in_old_archive_is_not_restored(self):
        # 印を除く前の書き出し(書庫に orcad.lock と SingletonLock がある)から取り込んでも、印は置かない(Issue #52)
        src = tempfile.mkdtemp()
        try:
            manifest = os.path.join(src, "agent-host-manifest.txt")
            write(manifest, f"hostname=old\ndate=now\nuid.agent={pwd.getpwnam('agent').pw_uid}\n"
                            f"home.agent={HOME.lstrip('/')}\npath={HOME.lstrip('/')}/.config/orca\n")
            orca = os.path.join(src, HOME.lstrip("/"), ".config", "orca")
            write(os.path.join(orca, "orcad.lock"), '{"pid": 1}\n')
            write(os.path.join(orca, "kept"), "x\n")
            os.symlink("old-host-123", os.path.join(orca, "SingletonLock"))
            archive = os.path.join(src, "old.tar.zst")
            run("tar", "--zstd", "-cf", archive, "--owner=0", "--group=0", "-C", src,
                "agent-host-manifest.txt", HOME.lstrip("/"))
            for name in ("orcad.lock", "SingletonLock", "kept"):
                if os.path.lexists(f"{HOME}/.config/orca/{name}"):
                    os.remove(f"{HOME}/.config/orca/{name}")
            r = restore(archive)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertTrue(os.path.exists(f"{HOME}/.config/orca/kept"))
            self.assertFalse(os.path.lexists(f"{HOME}/.config/orca/orcad.lock"))
            self.assertFalse(os.path.lexists(f"{HOME}/.config/orca/SingletonLock"))
        finally:
            shutil.rmtree(src)

    def test_work_dir_is_on_var_tmp(self):
        # 書き出しは /tmp(tmpfs)ではなく /var/tmp に置き、終わったら残さない(Issue #51)。
        # TMPDIR が使えない場所を指していても、/var/tmp に置くので通る
        before = set(os.listdir("/var/tmp"))
        with open(self.archive, "rb") as f:
            r = subprocess.run(["bash", os.path.join(REPO, "scripts", "migrate", "agent-host-restore")],
                               stdin=f, capture_output=True, text=True, env={**os.environ, "TMPDIR": "/nonexistent"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(set(os.listdir("/var/tmp")), before)

    def test_old_format_is_restored_as_user(self):
        # v0.2.0 までの書き出し(記録は agent_uid= だけ。ホームの分も root の tar の中)も、利用者の権限で取り込む
        src = tempfile.mkdtemp()
        write(f"{src}/agent-host-manifest.txt",
              f"hostname=old\nagent_uid={pwd.getpwnam('agent').pw_uid}\npath=home/agent/.legacy\n")
        write(f"{src}/home/agent/.legacy/file", "old\n")
        archive = os.path.join(src, "old.tar.zst")
        run("tar", "--zstd", "-cf", archive, "-C", src, "agent-host-manifest.txt", "home/agent/.legacy")
        shutil.rmtree(f"{HOME}/.legacy", ignore_errors=True)
        r = restore(archive)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(pwd.getpwuid(os.stat(f"{HOME}/.legacy/file").st_uid).pw_name, "agent")


def samba_hash(user):
    """Samba の記録にある <user> の NT ハッシュ。アカウントがなければ空。"""
    r = subprocess.run(["pdbedit", "-L", "-w", "-u", user], capture_output=True, text=True)
    return r.stdout.split(":")[3] if r.returncode == 0 else ""


@unittest.skipUnless(IN_CONTAINER and shutil.which("pdbedit"), "使い捨てのコンテナの中で root のときで、Samba があるときだけ")
class TestSambaPasswords(unittest.TestCase):
    """本人が変えた Samba のパスワードを、書き出しと取り込みで保つこと(Issue #76)。"""

    @classmethod
    def setUpClass(cls):
        TestBackupExcludes.setUpClass()
        write("/var/lib/agent-host/provisioned", "")
        for link in (f"{HOME}/.docker", f"{HOME}/.local/share"):
            if os.path.islink(link):
                os.remove(link)

    def tearDown(self):
        write("/opt/agent-host/env.sh", "AH_USERS=agent\n")

    def backup(self):
        out = tempfile.mkdtemp()
        archive = os.path.join(out, "backup.tar.zst")
        with open(archive, "wb") as f:
            subprocess.run(["bash", os.path.join(REPO, "scripts", "migrate", "agent-host-backup")],
                           stdout=f, stderr=subprocess.PIPE, check=True)
        return archive

    def set_password(self, pw):
        subprocess.run(["smbpasswd", "-a", "-s", "agent"], input=f"{pw}\n{pw}\n", text=True, check=True,
                       capture_output=True)

    def test_changed_password_is_kept(self):
        self.set_password("changed-by-user-1")
        want = samba_hash("agent")
        archive = self.backup()
        manifest = run("tar", "--zstd", "-xOf", archive, "agent-host-manifest.txt").stdout
        self.assertIn("samba_passwords=1", manifest.splitlines())
        # 取り込み先は仮のパスワードのアカウント(45-samba.sh が作ったもの)
        self.set_password("initial-password")
        self.assertNotEqual(samba_hash("agent"), want)
        write("/opt/agent-host/env.sh", "AH_USERS=agent\nAH_SAMBA=1\n")
        r = restore(archive)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(samba_hash("agent"), want)
        # ハッシュはホームの外の / には置かない
        self.assertFalse(os.path.exists("/agent-host-samba.txt"))

    def test_account_is_created_when_missing(self):
        self.set_password("changed-by-user-2")
        want = samba_hash("agent")
        archive = self.backup()
        run("pdbedit", "-x", "-u", "agent")
        write("/opt/agent-host/env.sh", "AH_USERS=agent\nAH_SAMBA=1\n")
        r = restore(archive)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(samba_hash("agent"), want)

    def test_not_restored_without_samba(self):
        self.set_password("changed-by-user-3")
        archive = self.backup()
        self.set_password("initial-password")
        before = samba_hash("agent")
        r = restore(archive)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(samba_hash("agent"), before)
        self.assertIn("samba を選んでいない", r.stderr)


if __name__ == "__main__":
    unittest.main()
