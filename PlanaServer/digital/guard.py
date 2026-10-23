"""数字身体的权限模型（由代码强制，不靠提示词自觉）。

三条硬规则：

1. **任务类型决定沙盒档位**，LLM 只能选 kind，改不了 permission：
     observe -> read-only        （只读：看代码、查仓库、读文件）
     code    -> workspace-write  （只能在独立 worktree 里改，主仓库不受影响）
     system  -> danger-full-access（真机操作/外发，执行前必须人工批准）
2. **system 一律进审批队列**；用户空闲自发的任务只允许 observe/code。
3. **合并闸门**：diff 触碰受保护路径（账号配置、权限代码、CI、记忆）时，
   即使任务本身是 code，也必须人工批准后才能合并。

注意：这不是"运行时拦截"——dsh 子进程在自己的沙盒里做事，我们能保证的是
"它改不到主仓库、发不出去消息、系统级操作必须过审批"。运行时真正兜底的是
工作区隔离（digital/workspace.py）+ 审批（runtime/state.py 的 approvals）。
"""
import fnmatch
import posixpath
import re

KIND_TO_MODE = {
    "observe": "read-only",
    "code": "workspace-write",
    "system": "danger-full-access",
}

KIND_LABELS = {
    "observe": "只读观察",
    "code": "修改代码（工作副本）",
    "system": "系统操作（需批准）",
}

# 受保护路径（相对仓库根，posix 风格、小写匹配）：合并前必须人工批准
PROTECTED_PATTERNS = (
    "planaServer/configs/*",          # 账号授权码、模型/端点配置
    "planaServer/digital/guard.py",    # 权限规则本身
    "planaServer/digital/dsh_profile.yml",  # 数字身体的登录配置
    "planaServer/relay/*",             # 安全/鉴权/通道基础设施
    "planaServer/memory/*",            # 长期记忆与内心状态（只能经由程序写）
    ".github/workflows/*",             # CI/发布
    "*.pem", "*.key", ".env", "*credentials*",
)


def mode_for(kind: str) -> str:
    """kind -> dsh 沙盒档位；未知 kind 直接拒绝（不是猜一个宽松的默认值）。"""
    try:
        return KIND_TO_MODE[str(kind)]
    except KeyError as error:
        raise ValueError(f"未知任务类型: {kind!r}") from error


def decide(kind: str, *, self_initiated: bool = False,
           source_kind: str = "user", force_full: bool = False) -> dict:
    """返回 {"allowed","mode","needs_approval","reason"}。

    - force_full（超级模式）：任何 kind 都用 danger-full-access 且不审批；
    - system：永远需要审批；
    - 自发任务：只允许 observe/code（用户已明确允许这两类）；
    - 邮件来源：只允许 observe/code，system 需审批（见 channels/email.py 的
      #plana-token 校验，本函数只做类型约束）。
    """
    kind = str(kind)
    if kind not in KIND_TO_MODE:
        return {"allowed": False, "mode": "", "needs_approval": False,
                "reason": f"未知任务类型 {kind!r}"}
    if force_full:
        return {"allowed": True, "mode": "danger-full-access",
                "needs_approval": False, "reason": "超级模式：完全权限"}
    if self_initiated and kind == "system":
        return {"allowed": False, "mode": KIND_TO_MODE[kind],
                "needs_approval": True,
                "reason": "自发任务不允许系统级操作"}
    needs_approval = kind == "system"
    reason = ""
    if needs_approval:
        reason = "系统级操作需要老师批准"
    return {"allowed": True, "mode": KIND_TO_MODE[kind],
            "needs_approval": needs_approval, "reason": reason}


# 失败信息里出现这些词，说明"越界/没权限"而不是逻辑错误：
# 普通模式下数字身体的沙盒只允许访问工作目录，越界会直接报错。
_PERMISSION_HINTS = (
    "permission", "denied", "access is denied", "not allowed",
    "outside the workspace", "工作目录之外", "无权", "没有权限", "权限不足",
    "超出工作区", "sandbox", "eacces", "eperm",
)


def looks_like_permission_denial(text: str) -> bool:
    """任务失败文本是否像"权限/越界"导致（用于给用户一个超级模式重试入口）。"""
    lowered = str(text or "").lower()
    return any(hint in lowered for hint in _PERMISSION_HINTS)


# 任务"成功"但汇报里说自己被权限挡住（dsh 的常见表现：它会礼貌地说明做不到，
# 仍然给出 final 文本）。只收强拒绝词，避免把"工作范围规则"之类的解释误判。
_BLOCKED_HINTS = (
    "无法访问", "没有权限", "无权访问", "权限限制", "权限不足",
    "access denied", "permission denied", "outside the workspace",
    "eacces", "eperm",
)

_WINDOWS_PATH_RE = re.compile(r"[A-Za-z]:[\\/][^\s\"'<>|？?，。；;）)】\]]*")


def outside_paths(text: str, root: str) -> list[str]:
    """文本里出现的、不在 root 之下的 Windows 绝对路径（去重、保序）。

    用于在任务开跑前就判断"这活需要工作区之外的文件"——普通模式下直接给一条
    完全权限重试审批，而不是让数字身体跑一半再道歉。
    """
    root_norm = str(root or "").replace("\\", "/").rstrip("/").lower()
    hits: list[str] = []
    for match in _WINDOWS_PATH_RE.finditer(str(text or "")):
        raw = match.group(0).rstrip("\\/.")
        if not raw:
            continue
        norm = raw.replace("\\", "/").lower()
        if root_norm and (norm == root_norm or norm.startswith(root_norm + "/")):
            continue
        if raw not in hits:
            hits.append(raw)
    return hits


def looks_like_permission_block(text: str) -> bool:
    """汇报文本是否在说"我被权限挡住了"（用于把失败变成可批准的完全权限重试）。"""
    lowered = str(text or "").lower()
    return any(hint in lowered for hint in _BLOCKED_HINTS)


def protected_hits(paths) -> list[str]:
    """diff 里的文件路径命中受保护规则则返回命中的路径列表。"""
    hits = []
    for raw in paths or []:
        path = posixpath.normpath(str(raw).replace("\\", "/")).lower()
        for pattern in PROTECTED_PATTERNS:
            if fnmatch.fnmatch(path, pattern.lower()):
                hits.append(str(raw))
                break
    return hits


def risk_of(kind: str) -> str:
    """UI 上的风险标签。"""
    return {"observe": "low", "code": "medium", "system": "high"}.get(
        str(kind), "high")
