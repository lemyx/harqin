# SPDX-License-Identifier: GPL-3.0-or-later
"""Read only the terminal Codex error. Never publish or log raw CLI output."""
from dataclasses import dataclass
import json
import math
import re

BACKOFF = (15, 45, 120)
TRANSIENT = {"network", "rate", "server", "routing", "routing_model_403"}
MESSAGES = {
    "auth": "登录失效或未授权，请在主机检查 Codex 登录。",
    "forbidden": "访问被拒绝（403），请检查服务访问权限和网络。",
    "quota": "额度已用尽，请确认可用额度或重置时间。",
    "rate": "请求被限流（429），请稍后再试。",
    "server": "模型服务暂时不可用（502/503/504）。",
    "routing": "工作区路由发现失败，请检查模型服务连接。",
    "routing_model_403": "工作区路由发现失败，同次刷新模型列表收到 HTTP 403。请检查网络及服务访问权限。",
    "network": "网络连接中断或请求超时。",
    "sandbox": "命令隔离失败，请在主机运行沙箱自检。",
    "timeout": "任务超过时间限制，已停止。",
    "format": "未收到有效的结构化回复。",
    "unknown": "执行失败，原因未识别，请在主机核对 CLI 和服务日志。",
}


@dataclass(frozen=True)
class Failure:
    category: str
    delay: int = 0

    @property
    def message(self):
        return MESSAGES[self.category]


def classify(text):
    text = text.lower()
    if re.search(r"insufficient_quota|usage.limit|quota.exceeded|exceeded.*quota|out of credits|billing", text):
        return Failure("quota")
    if re.search(r"\b401\b|unauthorized|not logged in|login required|invalid_grant|"
                 r"refresh.token|authentication failed|invalid.api.key|token.expired", text):
        return Failure("auth")
    if re.search(r"\b403\b|forbidden|access denied", text):
        return Failure("forbidden")
    if "workspace routing discovery failed" in text:
        return Failure("routing")
    if "sandbox" in text or "bubblewrap" in text:
        return Failure("sandbox")
    if re.search(r"\b429\b|too many requests|rate.limit", text):
        hint = re.search(r'(?:retry[-_ ]after|try again in)["\s:=]+(\d{1,9}(?:\.\d+)?)\s*(ms|m(?:in(?:ute)?s?)?|h(?:ours?)?)?\b', text)
        if hint:
            amount, unit = hint.groups()
            scale = {"ms": 0.001, "h": 3600, "m": 60}
            key = unit if unit in (None, "ms") else unit[0]
            return Failure("rate", math.ceil(float(amount) * scale.get(key, 1)))
        return Failure("rate")
    if re.search(r"\b50[234]\b|bad gateway|service unavailable|gateway timeout", text):
        return Failure("server")
    if re.search(r"timed out|timeout|stream disconnected|connection (reset|closed|refused)|"
                 r"temporary failure in name resolution|network is unreachable|broken pipe", text):
        return Failure("network")
    return Failure("unknown")


def tail(stream):
    stream.seek(max(0, stream.seek(0, 2) - 65536))
    return stream.read(65536).decode("utf-8", "replace")


def failure(events, stderr):
    """A model-list warning is context only and never determines retryability."""
    reason = terminal_error(events, stderr)
    if reason.category == "routing" and re.search(
            r"failed to refresh available models: unexpected status 403\b", tail(stderr), re.I):
        return Failure("routing_model_403")
    return reason


def terminal_error(events, stderr):
    last = ""
    for line in tail(events).splitlines():
        try:
            event = json.loads(line)
        except (ValueError, RecursionError):
            continue
        if not isinstance(event, dict):
            continue
        kind = event.get("type")
        if kind == "turn.failed":
            error = event.get("error")
            return classify(json.dumps(error, ensure_ascii=False))
        if kind == "turn.completed":
            return Failure("unknown")
        if kind == "error":
            last = str(event.get("message", ""))
    if last:
        return classify(last)
    for line in reversed(tail(stderr).splitlines()):
        if line.lower().startswith("error:"):
            return classify(line)
    return Failure("unknown")
