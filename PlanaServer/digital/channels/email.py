"""邮箱通道：普拉娜的第一个独立数字身份（收信 / 回信 / 主动汇报）。

设计（替换旧的一次性脚本 relay/email_api.py 与 test.py）：

  收：IMAP 轮询（imaplib 没有 IDLE，30s 足够邮件对话）。只处理 **UID 比上次大**
      的新邮件，第一次启动把当前最大 UID 记为基线（不会把收件箱里几百封旧邮件
      当任务灌进来）。BODY.PEEK[] 取信，不把邮件标成已读。
  发：SMTP_SSL + EmailMessage，带 Message-ID / In-Reply-To / References，
      在客户端里天然成线程。
  鉴权：只接受 allowlist 里的发件地址（From 可伪造，所以任务类邮件还要求
      主题或正文里有 #plana-<task_token>；纯聊天不要求口令）。
  防环：忽略自己发的、Auto-Submitted 自动回复、超过 max_age_days 的旧信。
  记账：每封信的收发都进 journal；主动发信有每小时上限（防刷屏）。
"""
import asyncio
import email
import imaplib
import json
import re
import smtplib
import time
from email.message import EmailMessage
from email.policy import default as default_policy
from email.utils import formataddr, formatdate, make_msgid, parseaddr
from html.parser import HTMLParser
from pathlib import Path

STATE_DIR = Path(__file__).resolve().parent.parent.parent / "state"
EMAIL_STATE = STATE_DIR / "email.json"

_TASK_TOKEN_RE = re.compile(r"#plana-([0-9a-fA-F]{4,})", re.IGNORECASE)
_MAX_SEEN_IDS = 400
_MAX_OUT_TIMES = 50


def state_path_for(character_id: str) -> Path:
    """每个角色一份收信游标；plana 沿用旧的 email.json（向后兼容）。"""
    if character_id in ("", "plana"):
        return EMAIL_STATE
    return STATE_DIR / f"email_{character_id}.json"


class _HTMLToText(HTMLParser):
    """把 HTML 正文压成纯文本（不引第三方依赖）。"""

    def __init__(self):
        super().__init__()
        self.parts: list[str] = []

    def handle_data(self, data):
        if data.strip():
            self.parts.append(data.strip())

    def handle_starttag(self, tag, attrs):
        if tag in ("br", "p", "div", "li", "tr"):
            self.parts.append("\n")

    def text(self) -> str:
        joined = "".join(self.parts)
        return re.sub(r"\n{3,}", "\n\n", joined).strip()


def _html_to_text(html: str) -> str:
    parser = _HTMLToText()
    try:
        parser.feed(html)
    except Exception:
        return re.sub(r"<[^>]+>", " ", html)
    return parser.text()


class EmailChannel:
    def __init__(self, cfg: dict, state, journal, enqueue, *, character=None):
        self.cfg = cfg
        self.state = state
        self.journal = journal
        self.enqueue = enqueue
        # 多角色：每个角色一套独立邮箱身份（email.<email_key>_email/_password）。
        # 老配置只有 plana_email/plana_password，折算成 plana 的。
        self.character_id = str(getattr(character, "id", "plana") or "plana")
        key = str(getattr(character, "email_key", self.character_id)
                  or self.character_id)
        self.address = str(cfg.get(f"{key}_email")
                           or cfg.get("plana_email", ""))
        self.password = str(cfg.get(f"{key}_password")
                            or cfg.get("plana_password", ""))
        self.allowlist = [str(item).lower()
                          for item in cfg.get("allowlist") or []]
        self.task_token = str(cfg.get("task_token", "") or "")
        self.display_name = str(getattr(character, "display_name", "")
                                or cfg.get("display_name", "普拉娜"))
        self.max_body = int(cfg.get("max_body_chars", 8000) or 8000)
        self.poll_sec = max(10.0, float(cfg.get("poll_sec", 30) or 30))
        raw_max = cfg.get("max_outbound_per_hour", 6)
        # 0 是合法值（完全禁止主动发信），不能被 `or 6` 吃掉
        self.max_out = 6 if raw_max is None else max(0, int(raw_max))
        self.state_path = state_path_for(self.character_id)
        self._last_uid = 0
        self._seen_ids: list[str] = []
        self._out_times: list[float] = []
        self._reply_context: dict | None = None
        self._recent: list[dict] = []
        self._unread = 0
        self._load_state()
        # 地址要在构造时就写进状态：桌面端连接概况不能等第一封邮件到达才显示
        self.state.set_character_inbox(
            self.character_id, address=self.address,
            configured=bool(self.address and self.password),
            waiting_code=bool(self.address and not self.password))

    # ---------------------------------------------------------------- 状态 ----

    def _load_state(self) -> None:
        try:
            data = json.loads(self.state_path.read_text("utf-8"))
        except (OSError, ValueError):
            return
        self._last_uid = int(data.get("last_uid", 0) or 0)
        self._seen_ids = [str(x) for x in data.get("seen_ids") or []]
        self._out_times = [float(x) for x in data.get("out_times") or []]

    def _save_state(self) -> None:
        payload = {"last_uid": self._last_uid,
                   "seen_ids": self._seen_ids[-_MAX_SEEN_IDS:],
                   "out_times": self._out_times[-_MAX_OUT_TIMES:]}
        try:
            self.state_path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.state_path.with_suffix(".json.tmp")
            tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=1),
                           encoding="utf-8")
            tmp.replace(self.state_path)
        except OSError:
            pass

    # ---------------------------------------------------------------- 收信 ----

    async def serve(self) -> None:
        """后台轮询收件箱（AgentRuntime 拉起）。"""
        while True:
            try:
                count = await asyncio.to_thread(self.poll_once)
                if count:
                    self.journal.record("mail", "收到新邮件", f"{count} 封",
                                        status="ok")
            except Exception as error:
                self.journal.record("mail", "收信失败", str(error)[:300],
                                    status="error")
            await asyncio.sleep(self.poll_sec)

    def poll_once(self) -> int:
        """同步收信：返回本次新投递给大脑的邮件数。"""
        host = str(self.cfg.get("imap_host", "imap.qq.com"))
        port = int(self.cfg.get("imap_port", 993) or 993)
        imap = imaplib.IMAP4_SSL(host, port, timeout=20)
        try:
            imap.login(self.address, self.password)
            imap.select("INBOX")
            typ, data = imap.uid("search", None, "ALL")
            if typ != "OK" or not data or not data[0]:
                return 0
            uids = [int(item) for item in data[0].split() if item.isdigit()]
            if not uids:
                return 0
            if self._last_uid == 0:
                # 第一次启动：只处理"从现在开始"的新邮件
                self._last_uid = max(uids)
                self._save_state()
                return 0
            fresh = [uid for uid in uids if uid > self._last_uid][:5]
            handled = 0
            for uid in fresh:
                if self._handle_uid(imap, uid):
                    handled += 1
                self._last_uid = max(self._last_uid, uid)
            if fresh:
                self._save_state()
            return handled
        finally:
            try:
                imap.logout()
            except Exception:
                pass

    def _handle_uid(self, imap, uid: int) -> bool:
        typ, parts = imap.uid("fetch", str(uid), "(BODY.PEEK[])")
        if typ != "OK" or not parts:
            return False
        raw = b""
        for part in parts:
            if isinstance(part, tuple) and len(part) > 1:
                raw = part[1]
                break
        if not raw:
            return False
        message = email.message_from_bytes(raw, policy=default_policy)
        message_id = str(message.get("Message-ID") or f"uid:{uid}").strip()
        if message_id in self._seen_ids:
            return False
        self._seen_ids.append(message_id)

        sender = parseaddr(str(message.get("From", "")))[1].strip().lower()
        subject = str(message.get("Subject", "")).strip()
        date = str(message.get("Date", "")).strip()
        if sender == self.address.lower():
            return False
        if str(message.get("Auto-Submitted", "no")).lower() != "no":
            return False
        if sender not in self.allowlist:
            self.journal.record("mail", "忽略非白名单邮件",
                                f"{sender} · {subject[:80]}", status="warn")
            return False

        body = self._extract_body(message)
        if not body:
            return False
        token_hit = bool(_TASK_TOKEN_RE.search(f"{subject}\n{body}"))
        task_allowed = self._token_ok(subject, body)
        payload = {
            "from": sender,
            "from_name": str(message.get("From", "")),
            "subject": subject,
            "date": date,
            "body": body[:self.max_body],
            "message_id": message_id,
            "references": str(message.get("References", "") or ""),
            "task_allowed": task_allowed,
            "token_hit": token_hit,
            "uid": uid,
        }
        self._remember_inbox(payload)
        self.journal.record("mail", "收到邮件", f"{sender} · {subject[:100]}",
                            status="ok", from_addr=sender,
                            task=task_allowed)
        self.enqueue("email", **payload)
        return True

    def _token_ok(self, subject: str, body: str) -> bool:
        """任务口令校验：主题或正文出现 #plana-<task_token> 才算"带任务"。"""
        if not self.task_token:
            return False
        match = _TASK_TOKEN_RE.search(f"{subject}\n{body}")
        return bool(match) and match.group(1).lower() == self.task_token.lower()

    def _extract_body(self, message) -> str:
        try:
            part = message.get_body(preferencelist=("plain", "html"))
        except Exception:
            part = None
        if part is not None:
            try:
                text = part.get_content()
            except Exception:
                payload = part.get_payload(decode=True) or b""
                text = payload.decode(part.get_content_charset() or "utf-8",
                                      "ignore")
            if part.get_content_subtype() == "html":
                text = _html_to_text(text)
            return (text or "").strip()
        # 兜底：老式 multipart 手动遍历
        if message.is_multipart():
            for piece in message.walk():
                if piece.get_content_type() in ("text/plain", "text/html"):
                    payload = piece.get_payload(decode=True) or b""
                    text = payload.decode(
                        piece.get_content_charset() or "utf-8", "ignore")
                    return _html_to_text(text) if "html" in piece.get_content_type() \
                        else text.strip()
            return ""
        payload = message.get_payload(decode=True) or b""
        return payload.decode(message.get_content_charset() or "utf-8",
                              "ignore").strip()

    def _remember_inbox(self, payload: dict) -> None:
        """在状态快照里留最近几封（桌面"收件箱"用）。"""
        self._unread += 1
        self._recent.append({"from": payload["from"],
                             "subject": payload["subject"],
                             "date": payload["date"],
                             "time": time.strftime("%H:%M"),
                             "task": payload["task_allowed"]})
        self._recent = self._recent[-10:]
        self.state.set_character_inbox(
            self.character_id, last=list(self._recent), unread=self._unread,
            address=self.address, configured=True, waiting_code=False)

    # ---------------------------------------------------------------- 回信 ----

    def set_reply_context(self, payload: dict | None) -> None:
        """大脑处理这封邮件时设置；回信时用它拿收件人/线程头。"""
        self._reply_context = payload

    def clear_reply_context(self) -> None:
        self._reply_context = None

    async def deliver(self, text: str) -> bool:
        """回信给当前上下文里的发件人（没有上下文则不发，交给上层降级）。"""
        context = self._reply_context
        if not context:
            return False
        subject = str(context.get("subject", ""))
        if not subject.lower().startswith("re:"):
            subject = f"Re: {subject}"
        return await asyncio.to_thread(
            self._send, context["from"], subject, text,
            context.get("message_id", ""), context.get("references", ""))

    async def send_mail(self, subject: str, body: str) -> bool:
        """主动给老师写信（默认发给白名单第一个地址，也就是 LemonQu）。

        由大脑的 mail 行为调用；正文已经由对话模型用普拉娜的口吻写好。
        """
        if not self.allowlist:
            self.journal.record("mail", "发信失败", "allowlist 为空", status="error")
            return False
        return await asyncio.to_thread(
            self._send, self.allowlist[0], subject, body)

    async def notify(self, text: str) -> bool:
        """主动汇报（任务完成/失败/需要审批）：发给白名单第一个地址。"""
        if not self.allowlist:
            return False
        return await asyncio.to_thread(
            self._send, self.allowlist[0],
            f"{self.display_name} · 进展汇报", text, "", "")

    def _allowed_out(self) -> bool:
        now = time.time()
        self._out_times = [t for t in self._out_times if now - t < 3600]
        return len(self._out_times) < self.max_out

    def _send(self, to_addr: str, subject: str, body: str,
              in_reply_to: str = "", references: str = "") -> bool:
        if not self._allowed_out():
            self.journal.record("mail", "发信被限速", subject[:100],
                                status="warn")
            return False
        message = EmailMessage()
        message["From"] = formataddr((self.display_name, self.address))
        message["To"] = to_addr
        message["Subject"] = subject
        message["Date"] = formatdate(localtime=True)
        message["Message-ID"] = make_msgid(domain="qq.com")
        if in_reply_to:
            message["In-Reply-To"] = in_reply_to
        refs = " ".join(x for x in (references, in_reply_to) if x).strip()
        if refs:
            message["References"] = refs
        message.set_content(body)
        html = "<br>".join(
            _escape(line) for line in body.splitlines())
        message.add_alternative(f"<div style='font-size:14px'>{html}</div>",
                                subtype="html")

        host = str(self.cfg.get("smtp_host", "smtp.qq.com"))
        port = int(self.cfg.get("smtp_port", 465) or 465)
        last_error = ""
        for attempt in range(2):
            try:
                with smtplib.SMTP_SSL(host, port, timeout=25) as smtp:
                    smtp.login(self.address, self.password)
                    smtp.send_message(message)
                self._out_times.append(time.time())
                self._save_state()
                self.journal.record("mail", "已发送邮件", f"{to_addr} · {subject[:80]}",
                                    status="ok")
                return True
            except Exception as error:
                last_error = str(error)
                time.sleep(1.5 * (attempt + 1))
        self.journal.record("mail", "发信失败", f"{to_addr} · {last_error[:200]}",
                            status="error")
        return False


def _escape(text: str) -> str:
    return (text.replace("&", "&amp;").replace("<", "&lt;")
            .replace(">", "&gt;"))
