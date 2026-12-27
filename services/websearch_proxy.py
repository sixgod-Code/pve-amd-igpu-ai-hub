import asyncio
import datetime
import ipaddress
import json
import os
import re
import socket
from typing import Any, Dict, List, Optional
from urllib.parse import urlparse

import httpx
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, Response, StreamingResponse

UPSTREAM_URL = os.environ.get("LLM_UPSTREAM_URL", "http://127.0.0.1:8080")
SEARXNG_URL = os.environ.get("SEARXNG_URL", "http://127.0.0.1:8888")
WEB_SUFFIX = "-web"
MAX_RESULTS = 4

CST = datetime.timezone(datetime.timedelta(hours=8))
WEEKDAYS_ZH = ["星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日"]

PREFIX_FILLER_RE = re.compile(
    r"^(请|麻烦|帮我|你能|能不能|我想知道|告诉我|查一下|搜索一下|搜一下|联网查一下|联网搜一下|请问|帮我查下|帮我搜下)+"
)
SUFFIX_INSTR_RE = re.compile(
    r"[，,。；;]\s*(用.{0,12}(回答|总结|概括|说明|介绍|回复)|简洁.{0,8}|简短.{0,8}|详细.{0,8}|分点.{0,8}|列个表.{0,8}|控制在.{0,10}).*$"
)
RECENCY_RE = re.compile(r"(今天|昨天|最近|最新|实时|今年|现在|本周|本月|今日|昨日)")
SCRIPT_STYLE_RE = re.compile(r"(?is)<(script|style|noscript|svg|header|footer|nav)[^>]*>.*?</\1>")
HTML_TAG_RE = re.compile(r"(?s)<[^>]+>")
MULTI_WS_RE = re.compile(r"\s+")

app = FastAPI(title="Private OpenAI Web-Search Proxy", docs_url=None, redoc_url=None)
_http: Optional[httpx.AsyncClient] = None


def _client() -> httpx.AsyncClient:
    global _http
    if _http is None or _http.is_closed:
        _http = httpx.AsyncClient(
            timeout=httpx.Timeout(connect=10.0, read=600.0, write=30.0, pool=10.0),
            follow_redirects=True,
        )
    return _http


@app.on_event("shutdown")
async def _shutdown():
    if _http is not None and not _http.is_closed:
        await _http.aclose()


def _extract_text(content: Any) -> str:
    if isinstance(content, str):
        return content.strip()
    if isinstance(content, list):
        parts = []
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text":
                t = str(item.get("text", "")).strip()
                if t:
                    parts.append(t)
        return "\n".join(parts).strip()
    return ""


def _build_search_query(messages: List[Dict[str, Any]]) -> str:
    user_texts = [
        _extract_text(m.get("content"))
        for m in messages
        if isinstance(m, dict) and m.get("role") == "user"
    ]
    user_texts = [t for t in user_texts if t]
    if not user_texts:
        return ""
    latest = MULTI_WS_RE.sub(" ", user_texts[-1]).strip()
    cleaned = PREFIX_FILLER_RE.sub("", latest).strip()
    cleaned = SUFFIX_INSTR_RE.sub("", cleaned).strip(" ，。？！?!,")

    if len(cleaned) < 12 and len(user_texts) >= 2:
        prev = SUFFIX_INSTR_RE.sub("", PREFIX_FILLER_RE.sub("", MULTI_WS_RE.sub(" ", user_texts[-2]).strip()))[:36]
        cleaned = f"{prev} {cleaned}".strip()

    # Anchor recency queries with current year/month if no year is mentioned
    now = datetime.datetime.now(CST)
    if RECENCY_RE.search(cleaned) and str(now.year) not in cleaned:
        cleaned = f"{cleaned} {now.year}年{now.month}月"

    return cleaned[:120]


def _is_public_url(url: str) -> bool:
    try:
        parsed = urlparse(url)
        if parsed.scheme not in ("http", "https") or not parsed.hostname:
            return False
        infos = socket.getaddrinfo(parsed.hostname, None)
        for info in infos:
            ip = ipaddress.ip_address(info[4][0])
            if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_multicast or ip.is_reserved:
                return False
        return True
    except Exception:
        return False


async def _fetch_page_excerpt(url: str) -> str:
    if not await asyncio.to_thread(_is_public_url, url):
        return ""
    try:
        resp = await _client().get(
            url,
            headers={"User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36"},
            timeout=2.5,
        )
        if resp.status_code != 200:
            return ""
        ctype = resp.headers.get("content-type", "")
        if "text/html" not in ctype and "text/plain" not in ctype:
            return ""
        html = resp.text[:40000]
        text = SCRIPT_STYLE_RE.sub(" ", html)
        text = HTML_TAG_RE.sub(" ", text)
        text = MULTI_WS_RE.sub(" ", text).strip()
        return text[:450]
    except Exception:
        return ""


async def _search_searxng(query: str) -> List[Dict[str, str]]:
    if not query:
        return []
    try:
        resp = await _client().get(
            f"{SEARXNG_URL}/search",
            params={"q": query, "format": "json", "language": "zh-CN"},
            headers={
                "X-Forwarded-For": "127.0.0.1",
                "X-Real-IP": "127.0.0.1",
                "Accept": "application/json",
            },
            timeout=6.5,
        )
        if resp.status_code != 200:
            return []
        data = resp.json()
        raw_results = data.get("results", [])
    except Exception:
        return []

    seen_urls = set()
    picked: List[Dict[str, str]] = []
    for r in raw_results:
        url = str(r.get("url", "")).strip()
        title = MULTI_WS_RE.sub(" ", str(r.get("title", "")).strip())
        snippet = MULTI_WS_RE.sub(" ", str(r.get("content", "")).strip())
        pub = str(r.get("publishedDate", "") or "").strip()
        if not url or url in seen_urls or not title:
            continue
        seen_urls.add(url)
        picked.append({
            "title": title[:120],
            "url": url,
            "snippet": snippet[:220],
            "date": pub[:25],
        })
        if len(picked) >= MAX_RESULTS:
            break

    boost_tasks = []
    boost_indices = []
    for i, item in enumerate(picked[:2]):
        if len(item["snippet"]) < 100:
            boost_indices.append(i)
            boost_tasks.append(_fetch_page_excerpt(item["url"]))
    if boost_tasks:
        excerpts = await asyncio.gather(*boost_tasks, return_exceptions=True)
        for idx, ex in zip(boost_indices, excerpts):
            if isinstance(ex, str) and len(ex) > len(picked[idx]["snippet"]):
                picked[idx]["snippet"] = ex[:280]

    return picked


def _build_grounding_prompt(query: str, results: List[Dict[str, str]]) -> str:
    now = datetime.datetime.now(CST)
    date_str = f"{now.strftime('%Y-%m-%d %H:%M')} ({WEEKDAYS_ZH[now.weekday()]}，北京时间)"
    if not results:
        return (
            f"【实时时间】{date_str}\n"
            f"【联网搜索状态】本次尝试检索「{query}」未获取到有效实时网页结果。请如实告知用户暂时未搜到最新数据，不要编造近期实时数字。"
        )
    lines = [
        f"【实时时间】{date_str}",
        f"【实时联网搜索结果（关键词：{query}）】",
    ]
    for i, r in enumerate(results, 1):
        d = f" ({r['date']})" if r["date"] else ""
        lines.append(f"[{i}] {r['title']}{d}\n摘要：{r['snippet']}\n来源：{r['url']}")
    lines.append(
        "【回答要求】请结合以上实时联网搜索结果与当前日期准确作答，明确时间与关键事实，不要编造未出现在搜索结果中的最新数据。"
        "如果是文字对话可在结尾简要标注来源名称；如果提示词包含实时语音通话模式，请直接用自然口语播报结论，不要念出网址 URL。"
    )
    return "\n".join(lines)


@app.get("/health")
async def health():
    return {"ok": True, "upstream": UPSTREAM_URL, "searxng": SEARXNG_URL}


@app.get("/v1/models")
async def list_models(request: Request):
    resp = await _client().get(f"{UPSTREAM_URL}/v1/models")
    if resp.status_code != 200:
        return Response(content=resp.content, status_code=resp.status_code, media_type=resp.headers.get("content-type"))
    data = resp.json()
    models = data.get("data", [])
    augmented = list(models)
    existing_ids = {m.get("id") for m in models if isinstance(m, dict)}
    for m in models:
        if not isinstance(m, dict):
            continue
        mid = m.get("id", "")
        if mid and not mid.endswith(WEB_SUFFIX) and f"{mid}{WEB_SUFFIX}" not in existing_ids:
            clone = dict(m)
            clone["id"] = f"{mid}{WEB_SUFFIX}"
            clone["owned_by"] = "llama-swap+searxng"
            augmented.append(clone)
    data["data"] = augmented
    return JSONResponse(data)


@app.post("/v1/chat/completions")
async def chat_completions(request: Request):
    raw_body = await request.body()
    try:
        payload = json.loads(raw_body)
    except Exception:
        return JSONResponse({"error": "Invalid JSON body"}, status_code=400)

    model = str(payload.get("model", ""))
    is_web = model.endswith(WEB_SUFFIX)

    if is_web:
        payload["model"] = model[: -len(WEB_SUFFIX)]
        messages = payload.get("messages")
        if isinstance(messages, list):
            query = _build_search_query(messages)
            results = await _search_searxng(query)
            grounding = _build_grounding_prompt(query, results)
            # Keep historical prefix intact for llama.cpp KV-cache reuse:
            # inject dynamic web search grounding into the LAST user message (supports both str and multimodal list).
            new_messages = [dict(m) if isinstance(m, dict) else m for m in messages]
            last_user_idx = -1
            for idx in range(len(new_messages) - 1, -1, -1):
                if isinstance(new_messages[idx], dict) and new_messages[idx].get("role") == "user":
                    last_user_idx = idx
                    break
            if last_user_idx >= 0:
                u_msg = new_messages[last_user_idx]
                u_content = u_msg.get("content")
                if isinstance(u_content, list):
                    u_msg["content"] = list(u_content) + [
                        {"type": "text", "text": f"\n\n{grounding}"}
                    ]
                else:
                    base_text = "" if u_content is None else str(u_content)
                    u_msg["content"] = f"{base_text}\n\n{grounding}".strip()
            else:
                new_messages.append({"role": "user", "content": grounding})
            payload["messages"] = new_messages
        forward_body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    else:
        forward_body = raw_body

    forward_headers = {"Content-Type": "application/json"}
    accept = request.headers.get("accept")
    if accept:
        forward_headers["Accept"] = accept

    stream_mode = bool(payload.get("stream", False))
    if stream_mode:
        client = _client()
        req = client.build_request(
            "POST",
            f"{UPSTREAM_URL}/v1/chat/completions",
            content=forward_body,
            headers=forward_headers,
        )
        upstream_resp = await client.send(req, stream=True)

        async def _stream_iter():
            try:
                async for chunk in upstream_resp.aiter_raw():
                    yield chunk
            finally:
                await upstream_resp.aclose()

        return StreamingResponse(
            _stream_iter(),
            status_code=upstream_resp.status_code,
            media_type=upstream_resp.headers.get("content-type", "text/event-stream"),
            headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
        )
    else:
        upstream_resp = await _client().post(
            f"{UPSTREAM_URL}/v1/chat/completions",
            content=forward_body,
            headers=forward_headers,
        )
        return Response(
            content=upstream_resp.content,
            status_code=upstream_resp.status_code,
            media_type=upstream_resp.headers.get("content-type", "application/json"),
        )


@app.api_route("/{full_path:path}", methods=["GET", "POST", "PUT", "DELETE", "OPTIONS"])
async def fallback_proxy(full_path: str, request: Request):
    body = await request.body()
    headers = {}
    if "content-type" in request.headers:
        headers["Content-Type"] = request.headers["content-type"]
    resp = await _client().request(
        request.method,
        f"{UPSTREAM_URL}/{full_path}",
        params=request.query_params,
        content=body,
        headers=headers,
    )
    return Response(
        content=resp.content,
        status_code=resp.status_code,
        media_type=resp.headers.get("content-type"),
    )
