"""mitmproxy 插件：把播放器请求过的媒体地址记下来。

只用环境变量配置，不含任何本机路径：

    DT_URLS   结果文件（每行一个已签名的完整 URL）
    DT_HOSTS  逗号分隔的域名关键字白名单，只记这些域名的请求

用法：
    mitmdump -p 8081 -s addon/capture.py --set block_global=false
"""

from __future__ import annotations

import os
import threading

from mitmproxy import http

# 只关心媒体扩展名，避免把整页 HTML/JS 都记下来
MEDIA_EXT = (".m3u8", ".ts", ".m4s", ".mp4", ".mkv", ".flv", ".mov", ".mpd")
# 这些字符 mitmproxy 会解码成裸字符，但对象存储的签名是按原始编码算的，
# 回放前必须重新编码，否则 403 SignatureDoesNotMatch
REENCODE = (("{", "%7B"), ("}", "%7D"), (",", "%2C"), ("|", "%7C"))

_lock = threading.Lock()
_seen: set[tuple[str, str]] = set()


def _hosts() -> list[str]:
    raw = os.environ.get("DT_HOSTS", "aliyuncs.com,alicdn.com,dingtalk,ddstatic")
    return [h.strip().lower() for h in raw.split(",") if h.strip()]


def _output() -> str:
    return os.environ.get("DT_URLS") or os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "urls.txt"
    )


def _wanted(host: str) -> bool:
    host = host.lower()
    return any(key in host for key in _hosts())


def _build_url(request: http.Request) -> str:
    path = request.path
    for raw, encoded in REENCODE:
        path = path.replace(raw, encoded)
    scheme = request.scheme
    host = request.pretty_host
    default_port = 443 if scheme == "https" else 80
    if request.port and request.port != default_port:
        host = f"{host}:{request.port}"
    return f"{scheme}://{host}{path}"


class Grab:
    def response(self, flow: http.HTTPFlow) -> None:
        request = flow.request
        if not _wanted(request.pretty_host):
            return
        if flow.response is not None and flow.response.status_code >= 400:
            return

        plain = request.path.split("?", 1)[0].lower()
        if not plain.endswith(MEDIA_EXT):
            return

        key = (request.pretty_host, request.path)
        with _lock:
            if key in _seen:
                return
            _seen.add(key)
            try:
                with open(_output(), "a", encoding="utf-8") as handle:
                    handle.write(_build_url(request) + "\n")
            except OSError:
                return


addons = [Grab()]