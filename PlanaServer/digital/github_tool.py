"""数字角色的 GitHub 工具：PR、建仓库、读写文件（各自的 token）。

dsh.py 的 git_identity_env() 会把 configs 里当前角色（digital.agent 选的
那组 git_identity）的 token 注入为 DIGITAL_GITHUB_TOKEN，所以在数字身体
环境里直接跑即可：

对老师的仓库（base_repo）：
    python PlanaServer/digital/github_tool.py pr-create \
        --head plana/fix-cloth --title "修裙子穿模" [--body "说明"] [--base main]
    python PlanaServer/digital/github_tool.py pr-list [--limit 5]

对自己账号的仓库（比如个人主页 PlanaBlueArchive/PlanaBlueArchive）：
    python PlanaServer/digital/github_tool.py repo-create --name PlanaBlueArchive
    python PlanaServer/digital/github_tool.py file-get \
        --repo PlanaBlueArchive/PlanaBlueArchive --path README.md
    python PlanaServer/digital/github_tool.py file-put \
        --repo PlanaBlueArchive/PlanaBlueArchive --path README.md \
        --file 主页.md --message "更新主页"

在数字身体外手动跑也行（脚本会回退到读 configs/config.json 里当前角色
那组 git_identity）。token 只对 GitHub API 生效，不会出现在任何输出里。
"""
import argparse
import base64
import json
import os
import sys
from pathlib import Path

try:   # Windows 控制台默认可能是 GBK，含中文的输出会炸
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, OSError):
    pass

import requests

try:
    from .dsh import resolve_git_identity
except ImportError:   # 直接当脚本跑时没有包上下文
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from digital.dsh import resolve_git_identity

API = "https://api.github.com"


def _load_identity() -> dict:
    """token 优先级：环境变量 DIGITAL_GITHUB_TOKEN > configs/config.json。

    config 回退时按 digital.agent 取对应角色的 git_identity 分组
    （缺省 Plana；将来阿罗娜的 runtime 配 "agent": "Arona" 即自动切换）。
    """
    root = Path(__file__).resolve().parent.parent
    cfg_path = root / "configs" / "config.json"
    ident = {}
    try:
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
        ident = resolve_git_identity(cfg.get("digital", {}))
    except (OSError, ValueError):
        pass
    ident = dict(ident)
    env_token = os.environ.get("DIGITAL_GITHUB_TOKEN", "").strip()
    if env_token:
        ident["token"] = env_token
    return ident


def _headers(token: str) -> dict:
    return {"Authorization": f"token {token}",
            "Accept": "application/vnd.github+json"}


def repo_create(token: str, name: str, description: str = "",
                private: bool = False) -> dict:
    """在自己账号下建仓库。名字与用户名相同时就是个人主页 repo
    （README.md 会展示在 GitHub 主页上，必须是 public 才生效）。"""
    resp = requests.post(
        f"{API}/user/repos", headers=_headers(token), timeout=30,
        json={"name": name, "description": description, "private": private})
    if resp.status_code >= 300:
        raise RuntimeError(f"建仓库失败 HTTP {resp.status_code}：{resp.text[:300]}")
    return resp.json()


def file_get(repo: str, token: str, path: str, branch: str = "") -> str | None:
    """读仓库里的文本文件；不存在返回 None。"""
    resp = requests.get(
        f"{API}/repos/{repo}/contents/{path}", headers=_headers(token),
        timeout=30, params={"ref": branch} if branch else None)
    if resp.status_code == 404:
        return None
    if resp.status_code >= 300:
        raise RuntimeError(f"读文件失败 HTTP {resp.status_code}：{resp.text[:300]}")
    raw = base64.b64decode(resp.json()["content"])
    return raw.decode("utf-8", "replace")


def file_put(repo: str, token: str, path: str, content: str, message: str,
             branch: str = "") -> dict:
    """写/覆盖仓库里的文本文件（Contents API，直接产生一个 commit）。

    空仓库第一次 PUT 会自动建出默认分支；文件已存在时靠 sha 覆盖。
    Contents API 单文件上限约 1MB，对 README/配置足够。
    """
    sha = ""
    check = requests.get(
        f"{API}/repos/{repo}/contents/{path}", headers=_headers(token),
        timeout=30, params={"ref": branch} if branch else None)
    if check.status_code == 200:
        sha = str(check.json().get("sha", "") or "")
    body = {"message": message,
            "content": base64.b64encode(content.encode("utf-8")).decode()}
    if branch:
        body["branch"] = branch
    if sha:
        body["sha"] = sha
    resp = requests.put(f"{API}/repos/{repo}/contents/{path}",
                        headers=_headers(token), timeout=30, json=body)
    if resp.status_code >= 300:
        raise RuntimeError(f"写文件失败 HTTP {resp.status_code}：{resp.text[:300]}")
    return resp.json()


def pr_find(repo: str, token: str, head: str) -> dict | None:
    """按 head 分支找 open 的 PR（重推后避免重复创建）。"""
    owner = repo.split("/", 1)[0]
    resp = requests.get(
        f"{API}/repos/{repo}/pulls", headers=_headers(token), timeout=30,
        params={"state": "open", "head": f"{owner}:{head}"})
    if resp.status_code >= 300:
        raise RuntimeError(f"查 PR 失败 HTTP {resp.status_code}：{resp.text[:300]}")
    items = resp.json()
    return items[0] if items else None


def pr_create(repo: str, token: str, head: str, title: str,
              base: str = "main", body: str = "") -> dict:
    """head 只写分支名（同仓库分支）；返回创建好的 PR 或抛 RuntimeError。"""
    resp = requests.post(
        f"{API}/repos/{repo}/pulls", headers=_headers(token), timeout=30,
        json={"title": title, "head": head, "base": base, "body": body})
    if resp.status_code >= 300:
        raise RuntimeError(f"创建 PR 失败 HTTP {resp.status_code}：{resp.text[:300]}")
    return resp.json()


def pr_list(repo: str, token: str, limit: int = 5) -> list:
    resp = requests.get(
        f"{API}/repos/{repo}/pulls", headers=_headers(token), timeout=30,
        params={"state": "open", "per_page": max(1, min(limit, 50))})
    if resp.status_code >= 300:
        raise RuntimeError(f"查 PR 失败 HTTP {resp.status_code}：{resp.text[:300]}")
    return resp.json()


def main() -> int:
    parser = argparse.ArgumentParser(description="普拉娜的 GitHub PR 工具")
    sub = parser.add_subparsers(dest="cmd", required=True)

    create = sub.add_parser("pr-create", help="从自己推的分支开 PR")
    create.add_argument("--head", required=True, help="PR 来源分支名，如 plana/fix-cloth")
    create.add_argument("--title", required=True)
    create.add_argument("--base", default="main")
    create.add_argument("--body", default="")

    lst = sub.add_parser("pr-list", help="列出 open 的 PR")
    lst.add_argument("--limit", type=int, default=5)

    make = sub.add_parser("repo-create", help="在自己账号下建仓库")
    make.add_argument("--name", required=True,
                      help="仓库名；与用户名相同时即个人主页 repo")
    make.add_argument("--desc", default="")
    make.add_argument("--private", action="store_true")

    fget = sub.add_parser("file-get", help="读仓库里的文本文件")
    fget.add_argument("--repo", required=True, help="owner/name")
    fget.add_argument("--path", required=True)
    fget.add_argument("--branch", default="")

    fput = sub.add_parser("file-put", help="写/覆盖仓库里的文本文件")
    fput.add_argument("--repo", required=True, help="owner/name")
    fput.add_argument("--path", required=True)
    fput.add_argument("--file", help="从本地文件读内容")
    fput.add_argument("--text", help="直接给内容（短文本）")
    fput.add_argument("--message", default="update file")
    fput.add_argument("--branch", default="")

    args = parser.parse_args()
    ident = _load_identity()
    repo = ident.get("base_repo", "")
    token = str(ident.get("token", "") or "").strip()
    if not (repo and token):
        print("缺 base_repo 或 token（configs/config.json 的 digital.git_identity）")
        return 1

    if args.cmd == "pr-create":
        pr = pr_create(repo, token, args.head, args.title, args.base, args.body)
        print(f"PR #{pr['number']} 已创建：{pr['html_url']}")
        print(f"  {args.head} -> {args.base}  by {pr['user']['login']}")
    elif args.cmd == "pr-list":
        for pr in pr_list(repo, token, args.limit):
            print(f"#{pr['number']} [{pr['user']['login']}] {pr['title']}")
            print(f"  {pr['html_url']}")
    elif args.cmd == "repo-create":
        created = repo_create(token, args.name, args.desc, args.private)
        print(f"仓库已创建：{created['html_url']}")
        if created.get("name") == created.get("owner", {}).get("login"):
            print("这是个人主页仓库：往 README.md 写内容即展示在主页（需 public）")
    elif args.cmd == "file-get":
        text = file_get(args.repo, token, args.path, args.branch)
        print(text if text is not None else f"（{args.path} 不存在）")
    elif args.cmd == "file-put":
        if args.file:
            content = Path(args.file).read_text(encoding="utf-8")
        elif args.text is not None:
            content = args.text
        else:
            print("需要 --file 或 --text 提供内容")
            return 1
        saved = file_put(args.repo, token, args.path, content,
                         args.message, args.branch)
        print(f"已提交：{saved.get('content', {}).get('html_url', '')}")
        print(f"  commit {saved.get('commit', {}).get('sha', '')[:10]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
