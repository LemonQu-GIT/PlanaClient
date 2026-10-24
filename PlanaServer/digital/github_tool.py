"""数字角色的 GitHub 工具：PR、建仓库、读写文件（各自的 token）。

**身份怎么来（重要）**：dsh 的工具 shell 会把名字里带 `TOKEN`/`SECRET` 的环境
变量过滤掉（实测 `DIGITAL_GITHUB_TOKEN` 在 dsh 里读不到），所以不能依赖它。
本工具按下面的顺序确定"我是谁"：

    --agent Arona  >  环境变量 DIGITAL_AGENT（dsh 会原样传进去）  >  digital.agent

然后从 configs/config.json 的 digital.git_identity 里取那个角色自己的
name/email/token/base_repo。**任何写操作前都会用 token 调 /user 核对登录名**，
不一致直接报错退出——绝不会再用普拉娜的 token 去建阿罗娜的仓库。

对老师的仓库（base_repo）：
    python PlanaServer/digital/github_tool.py pr-create --agent Plana \
        --head plana/fix-cloth --title "修裙子穿模" [--body "说明"] [--base main]
    python PlanaServer/digital/github_tool.py pr-list --agent Plana [--limit 5]

对自己账号的仓库（比如个人主页 AronaBlueArchive/AronaBlueArchive）：
    python PlanaServer/digital/github_tool.py whoami --agent Arona
    python PlanaServer/digital/github_tool.py repo-create --agent Arona --name AronaBlueArchive
    python PlanaServer/digital/github_tool.py file-put --agent Arona \
        --repo AronaBlueArchive/AronaBlueArchive --path README.md \
        --file 主页.md --message "更新主页"

在数字身体外手动跑也行（脚本会读 configs/config.json）。
token 只对 GitHub API 生效，不会出现在任何输出里。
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


# ---------------------------------------------------------------- 身份 ----

def _config_identity(agent: str | None = None) -> dict:
    """按角色从 configs/config.json 取 git_identity（不回退到别的角色）。

    优先用 DIGITAL_REPO（dsh 传的主仓库路径）下的 config.json：代码任务在
    git worktree 里跑，那里的 PlanaServer/configs/config.json 是 gitignore 的
    旧副本/不存在，必须读主仓库那份。
    """
    root = Path(__file__).resolve().parent.parent
    candidates = []
    repo_env = os.environ.get("DIGITAL_REPO", "").strip()
    if repo_env:
        candidates.append(Path(repo_env) / "PlanaServer" / "configs" / "config.json")
    candidates.append(root / "configs" / "config.json")
    cfg_path = next((path for path in candidates if path.is_file()), None)
    if cfg_path is None:
        raise RuntimeError(
            "找不到 configs/config.json（试过："
            + "、".join(str(path) for path in candidates) + "）")
    try:
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise RuntimeError(f"读不到 {cfg_path}：{error}") from error
    digital = cfg.get("digital") or {}
    requested = str(agent or os.environ.get("DIGITAL_AGENT") or "").strip()
    ident = resolve_git_identity(digital, requested or None)
    if not ident and requested:
        raise RuntimeError(
            f"{cfg_path} 的 digital.git_identity 里没有角色 {requested!r}")
    if not ident:
        raise RuntimeError(f"{cfg_path} 里没有可用的 git_identity")
    return dict(ident)


def _load_identity(agent: str | None = None) -> dict:
    """token 优先级：显式 agent 的配置 > DIGITAL_GITHUB_TOKEN（手动/旧环境覆盖）。

    DIGITAL_GITHUB_TOKEN 只作为覆盖值；dsh 里通常不存在（被安全过滤），
    所以正常路径是 --agent/DIGITAL_AGENT + 配置。
    """
    ident = _config_identity(agent)
    env_token = os.environ.get("DIGITAL_GITHUB_TOKEN", "").strip()
    if env_token:
        ident["token"] = env_token
    ident["token"] = str(ident.get("token", "") or "").strip()
    if not ident["token"]:
        who = ident.get("name") or agent or "当前角色"
        raise RuntimeError(f"{who} 没有配置 GitHub token（digital.git_identity）")
    return ident


def _headers(token: str) -> dict:
    return {"Authorization": f"token {token}",
            "Accept": "application/vnd.github+json"}


def _token_login(token: str) -> tuple[str, str]:
    """用 token 查 /user，返回 (login, scopes)。token 失效会抛错。"""
    resp = requests.get(f"{API}/user", headers=_headers(token), timeout=30)
    if resp.status_code >= 300:
        raise RuntimeError(
            f"token 校验失败 HTTP {resp.status_code}：{resp.text[:200]}")
    data = resp.json()
    return str(data.get("login", "")), str(resp.headers.get("x-oauth-scopes", ""))


def _verify_identity(token: str, ident: dict) -> tuple[str, str]:
    """核对 token 的真正属主与配置里的角色名一致；不一致拒绝操作。"""
    login, scopes = _token_login(token)
    expected = str(ident.get("name", "") or "").strip()
    if expected and login.lower() != expected.lower():
        raise RuntimeError(
            f"身份不匹配：这个 token 属于 {login}，当前角色却是 {expected}。"
            f"请用 --agent 指定正确角色（或修 digital.git_identity）。")
    return login, scopes


def _normalize_repo(repo: str, login: str) -> str:
    repo = str(repo or "").strip().strip("/")
    if "/" not in repo:
        return f"{login}/{repo}"
    return repo


def _verify_repo_owner(repo: str, ident: dict, login: str) -> None:
    """只允许操作自己的仓库或老师的主仓库（防止写错账号）。"""
    owner = repo.split("/", 1)[0].lower()
    allowed = {login.lower()}
    base = str(ident.get("base_repo", "") or "").strip()
    if base:
        allowed.add(base.split("/", 1)[0].lower())
    expected = str(ident.get("name", "") or "").lower()
    if expected:
        allowed.add(expected)
    if owner not in allowed:
        raise RuntimeError(
            f"拒绝操作 {repo}：它的所有者 {owner} 既不是当前角色 {login}，"
            f"也不是老师的主仓库 {base or '（未配置）'}。")


# ---------------------------------------------------------------- API ----

def repo_get(repo: str, token: str) -> dict | None:
    """读仓库元信息；不存在返回 None。"""
    resp = requests.get(f"{API}/repos/{repo}", headers=_headers(token),
                        timeout=30)
    if resp.status_code == 404:
        return None
    if resp.status_code >= 300:
        raise RuntimeError(f"查仓库失败 HTTP {resp.status_code}：{resp.text[:300]}")
    return resp.json()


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
             branch: str = "", binary: bool = False) -> dict:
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
    raw = content.encode("utf-8") if isinstance(content, str) else content
    body = {"message": message,
            "content": base64.b64encode(raw).decode()}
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


# ---------------------------------------------------------------- CLI ----

def main() -> int:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument(
        "--agent", default="",
        help="以哪个角色的 GitHub 身份操作（Arona/Plana；缺省读 DIGITAL_AGENT）")

    parser = argparse.ArgumentParser(description="数字角色的 GitHub 工具")
    sub = parser.add_subparsers(dest="cmd", required=True)

    who = sub.add_parser("whoami", parents=[common],
                         help="确认当前 token 属于谁")
    who.add_argument("--json", action="store_true")

    create = sub.add_parser("pr-create", parents=[common],
                            help="从自己推的分支开 PR")
    create.add_argument("--head", required=True, help="PR 来源分支名，如 plana/fix-cloth")
    create.add_argument("--title", required=True)
    create.add_argument("--base", default="main")
    create.add_argument("--body", default="")

    lst = sub.add_parser("pr-list", parents=[common],
                         help="列出 open 的 PR")
    lst.add_argument("--limit", type=int, default=5)

    make = sub.add_parser("repo-create", parents=[common],
                          help="在自己账号下建仓库")
    make.add_argument("--name", required=True,
                      help="仓库名；与用户名相同时即个人主页 repo")
    make.add_argument("--desc", default="")
    make.add_argument("--private", action="store_true")

    fget = sub.add_parser("file-get", parents=[common],
                          help="读仓库里的文本文件")
    fget.add_argument("--repo", required=True, help="owner/name")
    fget.add_argument("--path", required=True)
    fget.add_argument("--branch", default="")

    fput = sub.add_parser("file-put", parents=[common],
                          help="写/覆盖仓库里的文件")
    fput.add_argument("--repo", required=True, help="owner/name")
    fput.add_argument("--path", required=True)
    fput.add_argument("--file", help="从本地文件读内容")
    fput.add_argument("--text", help="直接给内容（短文本）")
    fput.add_argument("--message", default="update file")
    fput.add_argument("--branch", default="")
    fput.add_argument("--binary", action="store_true",
                      help="按原始字节上传（图片等；--file 时使用）")

    args = parser.parse_args()
    try:
        ident = _load_identity(args.agent)
    except RuntimeError as error:
        print(f"身份加载失败：{error}")
        return 2
    token = ident["token"]
    repo = str(ident.get("base_repo", "") or "").strip()

    try:
        login, scopes = _verify_identity(token, ident)
    except RuntimeError as error:
        print(f"身份校验失败：{error}")
        return 2

    if args.cmd == "whoami":
        if args.json:
            print(json.dumps({"agent": ident.get("name"), "token_login": login,
                              "base_repo": repo, "scopes": scopes},
                             ensure_ascii=False))
        else:
            print(f"角色      : {ident.get('name') or '（未命名）'}")
            print(f"token 属于: {login}")
            print(f"base_repo : {repo or '（未配置）'}")
            print(f"scopes    : {scopes or '（未知）'}")
        return 0 if (not ident.get("name")
                     or login.lower() == str(ident["name"]).lower()) else 1

    if not (repo and token):
        print("缺 base_repo 或 token（configs/config.json 的 digital.git_identity）")
        return 1

    try:
        if args.cmd == "pr-create":
            pr = pr_create(repo, token, args.head, args.title, args.base, args.body)
            print(f"PR #{pr['number']} 已创建：{pr['html_url']}")
            print(f"  {args.head} -> {args.base}  by {pr['user']['login']}")
        elif args.cmd == "pr-list":
            for pr in pr_list(repo, token, args.limit):
                print(f"#{pr['number']} [{pr['user']['login']}] {pr['title']}")
                print(f"  {pr['html_url']}")
        elif args.cmd == "repo-create":
            existing = repo_get(f"{login}/{args.name}", token)
            if existing is not None:
                created = existing
                print("仓库已存在，继续使用：", created.get("html_url", ""))
            else:
                created = repo_create(token, args.name, args.desc, args.private)
            owner = str((created.get("owner") or {}).get("login", ""))
            if owner.lower() != login.lower():
                raise RuntimeError(
                    f"仓库属于 {owner}/{created.get('name')}，"
                    f"不是当前身份 {login}；请检查 token。")
            print(f"仓库已就绪：{created['html_url']}")
            if created.get("name") == owner:
                print("这是个人主页仓库：往 README.md 写内容即展示在主页（需 public）")
        elif args.cmd == "file-get":
            target = _normalize_repo(args.repo, login)
            _verify_repo_owner(target, ident, login)
            text = file_get(target, token, args.path, args.branch)
            print(text if text is not None else f"（{args.path} 不存在）")
        elif args.cmd == "file-put":
            target = _normalize_repo(args.repo, login)
            _verify_repo_owner(target, ident, login)
            if args.file:
                raw = Path(args.file).read_bytes()
                if args.binary:
                    content = raw
                else:
                    content = raw.decode("utf-8")
            elif args.text is not None:
                content = args.text.encode("utf-8")
            else:
                print("需要 --file 或 --text 提供内容")
                return 1
            saved = file_put(target, token, args.path, content,
                             args.message, args.branch)
            print(f"已提交：{saved.get('content', {}).get('html_url', '')}")
            print(f"  commit {saved.get('commit', {}).get('sha', '')[:10]}")
    except RuntimeError as error:
        print(f"操作失败：{error}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
