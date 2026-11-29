#!/usr/bin/env python3
"""固定している版と、上流の最新の版を並べる(just versions。読むだけで、何も変えない)。

リリースの前に固定の版を見直すときに使う(docs/release.md の手順 1)。固定の版はスクリプトの先頭の値を読む。
最新は、npm のレジストリ、GitHub のリリース、Node.js の配布の一覧、apt のリポジトリ、extensions.gnome.org から取る。
取れなかったものは「取れなかった」と出す(止めない)。GitHub は名前なしの API で、1 時間に 60 回まで。
上げるときは、各スクリプトの先頭のコメントにある SHA256 の取り方に従う。

使い方: python3 scripts/local/versions.py
"""
import gzip
import json
import re
import sys
import urllib.request

P = "scripts/post-install/"
DOCKER_APT = "https://download.docker.com/linux/ubuntu/dists/resolute/stable/binary-amd64/Packages"
# (名前, ファイル, 変数, 最新の取り方)
ITEMS = [
    ("Node.js 24", P + "60-devtools.sh", "NODE_VERSION", ("node", "24")),
    ("Claude Code", P + "60-devtools.sh", "CLAUDE_CODE_VERSION",
     ("apt", "https://downloads.claude.ai/claude-code/apt/stable/dists/stable/main/binary-amd64/Packages", "claude-code")),
    ("Codex", P + "60-devtools.sh", "CODEX_VERSION", ("npm", "@openai/codex")),
    ("CCManager", P + "60-devtools.sh", "CCMANAGER_VERSION", ("npm", "ccmanager")),
    ("Mermaid CLI", P + "60-devtools.sh", "MERMAID_CLI_VERSION", ("npm", "@mermaid-js/mermaid-cli")),
    ("puppeteer", P + "60-devtools.sh", "PUPPETEER_VERSION", ("npm", "puppeteer")),
    ("GitHub CLI", P + "60-devtools.sh", "GH_VERSION", ("github", "cli/cli")),
    ("Gitea CLI", P + "60-devtools.sh", "TEA_VERSION", ("gitea", "gitea/tea")),
    ("uv", P + "60-devtools.sh", "UV_VERSION", ("github", "astral-sh/uv")),
    ("mise", P + "60-devtools.sh", "MISE_VERSION", ("github", "jdx/mise")),
    ("OpenCode", P + "62-agents.sh", "OPENCODE_VERSION", ("npm", "opencode-ai")),
    ("GitHub Copilot CLI", P + "62-agents.sh", "COPILOT_VERSION", ("npm", "@github/copilot")),
    ("Antigravity CLI", P + "62-agents.sh", "ANTIGRAVITY_VERSION", ("github", "google-antigravity/antigravity-cli")),
    ("AWS CLI", P + "63-clouds.sh", "AWSCLI_VERSION", ("tags", "aws/aws-cli", "2.")),
    ("Google Cloud CLI", P + "63-clouds.sh", "GCLOUD_VERSION",
     ("apt", "https://packages.cloud.google.com/apt/dists/cloud-sdk/main/binary-amd64/Packages", "google-cloud-cli")),
    ("Azure CLI", P + "63-clouds.sh", "AZURE_CLI_VERSION",
     ("apt", "https://packages.microsoft.com/repos/azure-cli/dists/resolute/main/binary-amd64/Packages", "azure-cli")),
    ("Ollama", P + "64-llm.sh", "OLLAMA_VERSION", ("github", "ollama/ollama")),
    ("Docker", P + "65-docker.sh", "DOCKER_VERSION", ("apt", DOCKER_APT, "docker-ce")),
    ("containerd", P + "65-docker.sh", "CONTAINERD_VERSION", ("apt", DOCKER_APT, "containerd.io")),
    ("Docker Buildx", P + "65-docker.sh", "BUILDX_VERSION", ("apt", DOCKER_APT, "docker-buildx-plugin")),
    ("Docker Compose", P + "65-docker.sh", "COMPOSE_VERSION", ("apt", DOCKER_APT, "docker-compose-plugin")),
    ("Orca", P + "70-orca.sh", "ORCA_VERSION", ("github", "stablyai/orca")),
    ("VS Code", P + "72-editors.sh", "VSCODE_VERSION",
     ("apt", "https://packages.microsoft.com/repos/code/dists/stable/main/binary-amd64/Packages", "code")),
    ("Zed", P + "72-editors.sh", "ZED_VERSION", ("github", "zed-industries/zed")),
    ("Clipboard Indicator", P + "76-desktop.sh", "CLIPBOARD_INDICATOR_VERSION_TAG", ("gnome", "clipboard-indicator@tudmotu.com", "50")),
]


def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "agent-host-versions"})
    with urllib.request.urlopen(req, timeout=60) as r:
        data = r.read()
    return gzip.decompress(data) if url.endswith(".gz") else data


def vkey(v):
    return [int(x) if x.isdigit() else x for x in re.split(r"[.~:+-]", v)]


def latest(src):
    kind = src[0]
    if kind == "npm":
        return json.loads(get(f"https://registry.npmjs.org/{src[1]}/latest"))["version"], ""
    if kind == "github":
        d = json.loads(get(f"https://api.github.com/repos/{src[1]}/releases/latest"))
        return d["tag_name"].removeprefix("v"), d["published_at"][:10]
    if kind == "tags":
        tags = [t["name"] for t in json.loads(get(f"https://api.github.com/repos/{src[1]}/tags?per_page=30"))]
        return max((t for t in tags if t.startswith(src[2])), key=vkey), ""
    if kind == "gitea":
        return json.loads(get(f"https://gitea.com/api/v1/repos/{src[1]}/releases/latest"))["tag_name"].removeprefix("v"), ""
    if kind == "node":
        rel = [x for x in json.loads(get("https://nodejs.org/dist/index.json")) if x["version"].startswith(f"v{src[1]}.")][0]
        return rel["version"][1:], rel["date"] + (" セキュリティの修正" if rel["security"] else "")
    if kind == "apt":
        vers, name = [], None
        for line in get(src[1]).decode().splitlines():
            if line.startswith("Package: "):
                name = line[9:]
            elif line.startswith("Version: ") and name == src[2]:
                vers.append(line[9:])
        return max(vers, key=vkey), ""
    if kind == "gnome":
        d = json.loads(get(f"https://extensions.gnome.org/extension-info/?uuid={src[1]}&shell_version={src[2]}"))
        return str(d["version_tag"]), f"拡張機能の版 {d['version']}"
    raise ValueError(kind)


def pinned(path, var):
    with open(path, encoding="utf-8") as f:
        m = re.search(rf'^{var}="?([^"\s]+)"?', f.read(), re.M)
    return m.group(1) if m else "?"


def main():
    rows = []
    for name, path, var, src in ITEMS:
        now = pinned(path, var)
        try:
            new, note = latest(src)
        except Exception as e:  # 1 つ取れなくても続ける
            new, note = "取れなかった", type(e).__name__
        mark = " " if new == now else "*"
        if mark == " ":
            note = note.replace(" セキュリティの修正", "")  # 上げ終わったものには出さない
        rows.append((mark, name, now, new, note))
    w = [max(len(r[i]) for r in rows) for i in range(1, 4)]
    for mark, name, now, new, note in rows:
        print(f"{mark} {name:<{w[0]}}  {now:<{w[1]}}  {new:<{w[2]}}  {note}".rstrip())
    print("\n* は固定の版と最新が違うもの。セキュリティの修正は必ず上げ、ほかは上げるか見送るかを CHANGELOG に書く")
    return 0


if __name__ == "__main__":
    sys.exit(main())
