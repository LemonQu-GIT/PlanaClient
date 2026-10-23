"""数字身体的对外通道：桌面 / 邮件（QQ 渠道不接入，用户明确不要）。

  desktop.py  状态式通道：桌面端直接读 state.json，这里只记"最近一句话/通知"
  email.py    Plana 的独立数字身份：IMAP 轮询收信、SMTP 线程化回信
"""
