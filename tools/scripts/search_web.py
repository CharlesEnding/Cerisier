#!/usr/bin/env python3
"""Tool: search_web. Search the web and return structured results as embed cards.

Args: {"query": "...", "max_results": <optional int, default 10>,
       "engine": <optional "auto" | one engine id, default "auto">}

Replaces the old Bing-backed tool (Bing's HTML SERP now returns anti-crawler
junk to scripted clients). Ported from the `ketch` search library: every engine
here is **keyless** (no API key) and reachable over plain HTTP, so we dropped the
library's keyed backends (Brave, Tavily, Serply, ...) and its config registry /
health probes / key pools. The mechanics we kept are the ones that actually
matter: per-engine fetch + parse, canonical-URL dedup, and Reciprocal Rank Fusion
to merge several engines into one ranked list (the `backends` field on each
result is the "several engines agree" consensus signal).

Engine ids (auto = query all, in order, then fuse):
  parallel  -> Parallel Search MCP   (keyless)
  exa       -> Exa MCP               (keyless)
  keenable  -> Keenable public API   (keyless, needs an app-name header)
  youcom    -> You.com free profile  (keyless)
  firecrawl -> Firecrawl hosted v2   (keyless)
  ddg       -> DuckDuckGo HTML       (keyless, scrape + uddg unwrap + 202 retry)

A result from each engine carries title/url/snippet; the web UI renders a
`.search-embed source-web` card.
"""
import sys
import os
import json
import time
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlparse, parse_qsl, urlencode

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from cerisier_search import (http_get, make_soup, clean_text, truncate,
                             strip_html, emit, fail, parse_args, get_num, UA_BROWSER)

import requests

# --- shared request settings ---
REQ_TIMEOUT = 12          # per-engine connect+read budget; engines run in parallel
DDG_TRY_TIMEOUT = 4       # DuckDuckGo per-attempt budget (retries below, so keep short)
DDG_RETRY_DELAYS = (0.5, 1.5, 3.0)  # backoff before each retry on the 202 anti-bot throttle
DDG_UA = ("Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0")

# Fan-out order for "auto" (mirrors ketch's AutoRank preference: better first).
ENGINE_ORDER = ["parallel", "exa", "keenable", "youcom", "firecrawl", "ddg"]

# Reciprocal Rank Fusion constant. k=60 is the published default (Cormack,
# Clarke & Buttcher, SIGIR 2009): it dampens rank-1 vs rank-2 so one engine's
# top hit cannot outvote two engines agreeing mid-list. Not a tuning knob.
RRF_K = 60

# Per-engine fetch depth for fusion overlap (clamped; engines may cap it).
FETCH_MIN = 3
FETCH_MAX = 15


# --- canonical URL: dedup key for fusion (ported from ketch search/canonical.go) ---
# Exact blocklist of pure click/campaign-attribution query params to strip.
# Anything else survives, because query params routinely select the page.
# Under-merging costs one duplicate row; over-merging silently deletes a
# distinct result, so the list stays narrow.
_TRACKING_PARAMS = {
    "fbclid", "gclid", "gbraid", "wbraid", "dclid", "msclkid", "yclid",
    "twclid", "igshid", "mc_cid", "mc_eid", "_hsenc", "_hsmi", "mkt_tok",
}


def _is_tracking_param(name):
    return name.startswith("utm_") or name in _TRACKING_PARAMS


def canonical_url(raw):
    """Reduce a raw backend URL to a stable merge key (dedup only).

    Rules: lower-case scheme/host, fold http->https, drop default ports, strip
    one leading www., drop the fragment, drop tracking-only params, sort the
    rest, trim one trailing slash. The displayed URL is always an original
    backend URL, so a mistake can mis-merge but never emit a URL no engine gave.
    """
    try:
        p = urlparse(raw)
    except ValueError:
        return raw
    if not p.netloc:
        return raw

    scheme = p.scheme.lower()
    if scheme == "http":
        scheme = "https"

    host = p.netloc.lower()
    if "@" in host:            # netloc may carry userinfo in Python; drop it
        host = host.split("@", 1)[1]
    if host.endswith(":80"):
        host = host[:-3]
    elif host.endswith(":443"):
        host = host[:-4]
    if host.startswith("www."):
        host = host[4:]

    path = p.path
    if path == "":
        path = "/"
    elif path != "/":
        path = path.rstrip("/")
        if path == "":
            path = "/"

    # A query string that fails to parse must not silently lose pairs (that
    # would over-merge distinct pages): keep the raw query verbatim instead.
    try:
        pairs = parse_qsl(p.query, keep_blank_values=True)
    except ValueError:
        key = f"{scheme}://{host}{path}"
        if p.query:
            key += "?" + p.query
        return key

    kept = sorted((k, v) for (k, v) in pairs if not _is_tracking_param(k))
    encoded = urlencode(kept)
    key = f"{scheme}://{host}{path}"
    if encoded:
        key += "?" + encoded
    return key


# --- HTTP helpers ---
def _post(url, payload, extra_headers=None, timeout=REQ_TIMEOUT):
    """POST a JSON body; returns the requests Response (caller handles errors)."""
    h = {"User-Agent": UA_BROWSER, "Accept": "application/json"}
    if extra_headers:
        h.update(extra_headers)
    return requests.post(url, json=payload, headers=h, timeout=timeout)


def _mcp_payload(text):
    """Extract the JSON-RPC envelope from an MCP reply: last SSE `data:` line,
    else the raw body (Parallel replies as plain JSON, Exa/You.com as SSE)."""
    payload = None
    for line in text.split("\n"):
        line = line.strip()
        if line.startswith("data:"):
            v = line[5:].strip()
            if v:
                payload = v
    return payload if payload is not None else text


def _mcp_error(env):
    """Return an error message from an MCP JSON-RPC envelope, or None if ok.
    A hosted MCP server can signal failure as a JSON-RPC error or as a tool-level
    isError under HTTP 200; either must be surfaced, not treated as empty success."""
    if env.get("error"):
        e = env["error"]
        return f"JSON-RPC error {e.get('code', '')}: {e.get('message', '')}"
    res = env.get("result", {})
    if res.get("isError"):
        for c in res.get("content", []):
            t = clean_text(c.get("text", ""))
            if t:
                return t
        return "search tool returned an error"
    return None


# --- engine parsers: each returns (list_or_None, error_or_None) ---
def _mk(title, url, snippet):
    return {"title": title or "(untitled)", "url": url, "snippet": snippet}


def ddg_results(query, limit):
    """DuckDuckGo's HTML endpoint (GET), keyless, retry on the 202 anti-bot."""
    url = "https://html.duckduckgo.com/html/"
    resp = None
    attempts = len(DDG_RETRY_DELAYS) + 1
    for attempt in range(attempts):
        try:
            resp = http_get(url, params={"q": query},
                            headers={"User-Agent": DDG_UA}, timeout=DDG_TRY_TIMEOUT)
        except Exception as e:
            return None, f"ddg request failed: {e}"
        if resp.status_code == 200:
            break
        if resp.status_code == 202 and attempt < attempts - 1:  # anti-bot throttle -> backoff
            resp.close()
            time.sleep(DDG_RETRY_DELAYS[attempt])
            continue
        resp.close()
        if resp.status_code == 202:
            return None, "ddg rate limited after retries"
        return None, f"ddg returned status {resp.status_code}"

    soup = make_soup(resp.text)
    out = []
    for d in soup.select(".result"):
        if len(out) >= limit:
            break
        a = d.select_one(".result__title .result__a") or d.find("a", class_="result__a")
        if not a:
            continue
        href = a.get("href", "")
        if not href:
            continue
        # DDG wraps its links in a redirect carrying the target in `uddg`.
        real = href
        try:
            for k, v in parse_qsl(urlparse(href).query):
                if k == "uddg" and v:
                    real = v
                    break
        except ValueError:
            pass
        title = clean_text(a.get_text(" ", strip=True))
        sn = d.select_one(".result__snippet")
        snippet = truncate(strip_html(sn.get_text(" ", strip=True)), 360) if sn else ""
        out.append(_mk(title, real, snippet))
    if not out:
        return None, "no results parsed from duckduckgo"
    return out, None


def firecrawl_results(query, limit):
    """Firecrawl hosted v2 search, keyless (free tier, no API key; ~1 result)."""
    resp = _post("https://api.firecrawl.dev/v2/search",
                 {"query": query, "limit": limit})
    if resp.status_code != 200:
        return None, f"firecrawl returned status {resp.status_code}"
    try:
        data = resp.json()
    except Exception:
        return None, "failed to decode firecrawl response"
    if not data.get("success"):
        return None, "firecrawl returned success=false"
    out = []
    for r in data.get("data", {}).get("web", []):
        if len(out) >= limit:
            break
        url = r.get("url", "")
        if not url:
            continue
        out.append(_mk(clean_text(r.get("title", "")), url,
                       truncate(strip_html(r.get("description", "")), 360)))
    if not out:
        return None, "no results parsed from firecrawl"
    return out, None


def keenable_results(query, limit):
    """Keenable public API, keyless but requires an app-name header."""
    resp = _post("https://api.keenable.ai/v1/search/public",
                 {"query": query, "mode": "pro"},
                 extra_headers={"X-Keenable-Title": "cerisier"})
    if resp.status_code != 200:
        return None, f"keenable returned status {resp.status_code}"
    try:
        data = resp.json()
    except Exception:
        return None, "failed to decode keenable response"
    out = []
    for r in data.get("results", []):
        if len(out) >= limit:
            break
        url = r.get("url", "")
        if not url:
            continue
        desc = r.get("snippet", "") or r.get("description", "")
        out.append(_mk(clean_text(r.get("title", "")), url, truncate(strip_html(desc), 360)))
    if not out:
        return None, "no results parsed from keenable"
    return out, None


def parallel_results(query, limit):
    """Parallel Search MCP (plain JSON reply): content[].text is JSON."""
    resp = _post("https://search.parallel.ai/mcp",
                 {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                  "params": {"name": "web_search",
                             "arguments": {"objective": query, "search_queries": [query]}}},
                 extra_headers={"Accept": "application/json, text/event-stream"})
    if resp.status_code != 200:
        return None, f"parallel returned status {resp.status_code}"
    try:
        env = json.loads(_mcp_payload(resp.text))
    except Exception:
        return None, "failed to decode parallel response"
    err = _mcp_error(env)
    if err:
        return None, f"parallel: {err}"
    out = []
    for c in env.get("result", {}).get("content", []):
        if c.get("type") != "text" or not (c.get("text", "") or "").strip():
            continue
        try:
            payload = json.loads(c["text"])
        except Exception:
            continue
        for r in payload.get("results", []):
            if len(out) >= limit:
                break
            url = r.get("url", "")
            if not url:
                continue
            ex = [x for x in r.get("excerpts", []) if (x or "").strip()]
            desc = truncate(strip_html(ex[0]), 360) if ex else ""
            out.append(_mk(clean_text(r.get("title", "")), url, desc))
        if len(out) >= limit:
            break
    if not out:
        return None, "no results parsed from parallel"
    return out, None


def exa_results(query, limit):
    """Exa MCP (SSE reply): content[].text is text blocks (Title:/URL:/... split by ---)."""
    resp = _post("https://mcp.exa.ai/mcp",
                 {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                  "params": {"name": "web_search_exa",
                             "arguments": {"query": query, "numResults": limit,
                                           "type": "auto", "livecrawl": "fallback",
                                           "contextMaxCharacters": 3000}}},
                 extra_headers={"Accept": "application/json, text/event-stream"})
    if resp.status_code != 200:
        return None, f"exa returned status {resp.status_code}"
    try:
        env = json.loads(_mcp_payload(resp.text))
    except Exception:
        return None, "failed to decode exa response"
    err = _mcp_error(env)
    if err:
        return None, f"exa: {err}"
    out = []

    def _is_meta(line):
        return any(line.startswith(p) for p in ("Title:", "URL:", "Highlights:",
                                                "Published date:", "Author:", "Score:"))

    for c in env.get("result", {}).get("content", []):
        if c.get("type") != "text":
            continue
        for block in c["text"].split("\n---\n"):
            if len(out) >= limit:
                break
            title = url = desc = ""
            for line in block.split("\n"):
                line = line.strip()
                if not line:
                    continue
                if line.startswith("Title:"):
                    title = clean_text(line.split(":", 1)[1])
                elif line.startswith("URL:"):
                    url = line.split(":", 1)[1].strip()
                elif not _is_meta(line) and not desc:
                    desc = line
            if title and url:
                out.append(_mk(title, url, truncate(strip_html(desc), 360)))
    if not out:
        return None, "no results parsed from exa"
    return out, None


def youcom_results(query, limit):
    """You.com free-profile MCP (SSE reply): content[].text is JSON results.web."""
    resp = _post("https://api.you.com/mcp?profile=free",
                 {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                  "params": {"name": "you-search",
                             "arguments": {"query": query, "count": limit,
                                           "extraction": "none"}}},
                 extra_headers={"Accept": "application/json, text/event-stream"})
    if resp.status_code != 200:
        return None, f"youcom returned status {resp.status_code}"
    try:
        env = json.loads(_mcp_payload(resp.text))
    except Exception:
        return None, "failed to decode youcom response"
    err = _mcp_error(env)
    if err:
        return None, f"youcom: {err}"
    out = []
    for c in env.get("result", {}).get("content", []):
        if c.get("type") != "text" or not (c.get("text", "") or "").strip():
            continue
        try:
            payload = json.loads(c["text"])
        except Exception:
            continue
        for r in payload.get("results", {}).get("web", []):
            if len(out) >= limit:
                break
            url = r.get("url", "")
            if not url:
                continue
            snippets = r.get("snippets", [])
            desc = r.get("description", "") or (snippets[0] if snippets else "")
            out.append(_mk(clean_text(r.get("title", "")), url, truncate(strip_html(desc), 360)))
        if len(out) >= limit:
            break
    if not out:
        return None, "no results parsed from youcom"
    return out, None


REGISTRY = {
    "parallel": parallel_results,
    "exa": exa_results,
    "keenable": keenable_results,
    "youcom": youcom_results,
    "firecrawl": firecrawl_results,
    "ddg": ddg_results,
}


# --- Reciprocal Rank Fusion (simplified from ketch search/multi.go) ---
def fuse(lists, limit):
    """Rank-fuse (lists = [(engine, results)]) and cut to limit (<=0 keeps all).

    score(d) = sum over engines that returned d of 1 / (k + rank). Each engine
    contributes at most one term per document (first occurrence wins); a result
    seen by several engines scores higher. Order: score desc, #engines desc,
    canonical URL asc (deterministic). `backends` lists the engines that returned
    a given URL -- the consensus signal.
    """
    docs = {}
    order = []  # first-seen order -> stable tiebreak baseline
    for name, results in lists:
        seen = set()
        for ri, r in enumerate(results):
            key = canonical_url(r.get("url", ""))
            if key in seen:
                continue  # one term per engine per document
            seen.add(key)
            d = docs.get(key)
            if d is None:
                d = {"key": key, "score": 0.0, "entries": []}
                docs[key] = d
                order.append(key)
            d["score"] += 1.0 / (RRF_K + ri + 1)
            d["entries"].append((ri, name, r))

    scored = []
    for key in order:
        d = docs[key]
        d["entries"].sort(key=lambda x: (x[0], x[1]))  # best rank, then engine order
        rep = dict(d["entries"][0][2])                 # best-ranked engine's fields win
        if not rep.get("snippet"):                     # fill snippet from another engine
            for _, _, r in d["entries"]:
                if r.get("snippet"):
                    rep["snippet"] = r["snippet"]
                    break
        rep["backends"] = sorted({e[1] for e in d["entries"]})
        scored.append({"result": rep, "score": d["score"], "nb": len(rep["backends"]), "key": key})

    scored.sort(key=lambda s: (-s["score"], -s["nb"], s["key"]))
    out = [s["result"] for s in scored]
    if limit > 0 and len(out) > limit:
        out = out[:limit]
    return out


# --- orchestration ---
def _normalize_engine(raw):
    s = (raw or "auto").lower().strip()
    if s in ("all", "any"):
        return "auto"
    if s == "duckduckgo":
        return "ddg"
    return s


def main():
    args = parse_args()
    query = args.get("query", "")
    if not isinstance(query, str) or not query.strip():
        fail("query must be a non-empty string")
        return
    query = query.strip()
    max_results = get_num(args, "max_results", 10, lo=1, hi=50)
    engine = _normalize_engine(args.get("engine"))

    if engine == "auto":
        chosen = ENGINE_ORDER
    elif engine in REGISTRY:
        chosen = [engine]
    else:
        fail(f"unknown engine '{args.get('engine')}'; "
             f"use one of auto,{','.join(ENGINE_ORDER)}")
        return

    fetch = min(max(max_results, FETCH_MIN), FETCH_MAX)

    def _run(name):
        try:
            return name, REGISTRY[name](query, fetch)
        except Exception as e:
            return name, (None, f"{name} error: {e}")

    # Fan out concurrently (threads): total wall clock ~= the slowest engine, not
    # the sum. Each engine already bounds itself with a requests timeout.
    with ThreadPoolExecutor(max_workers=max(1, len(chosen))) as ex:
        outcomes = [f.result() for f in [ex.submit(_run, n) for n in chosen]]

    lists = []   # (engine, results) for engines that answered (incl. empty)
    errors = []  # per-engine failures, reported without hiding which were tried
    for name, (res, err) in outcomes:
        if res is not None:      # answered; an error means None
            lists.append((name, res))
        else:
            errors.append(f"{name}: {err}")

    results = fuse(lists, max_results)
    if not results:
        fail("web search failed: " + ("; ".join(errors) if errors else "no results"))
        return

    used = [n for n, r in lists if r]  # engines that actually returned data
    emit("web", query, results, {"engine": ",".join(used) if used else ",".join(n for n, _ in lists)})


if __name__ == "__main__":
    main()
