#!/usr/bin/env python3
"""Search Browser MCP Server (Full 21-tool & Gemini 5-tool profiles).

    python3 /Applications/Search.app/Contents/Resources/search_mcp.py --profile gemini
    python3 /Applications/Search.app/Contents/Resources/search_mcp.py

Speaks MCP over stdio (concurrent tools/call + notifications/cancelled socket
abort) and drives Search over its local AF_UNIX bench socket. Python 3.9+ stdlib only.
"""

from __future__ import annotations

import sys

# Never write __pycache__ inside signed Search.app/Contents/Resources/.
sys.dont_write_bytecode = True

import base64, difflib, json, math, mimetypes, os, re, socket, stat, subprocess, tempfile, threading, time
from concurrent.futures import Future, ThreadPoolExecutor, wait as _wait_futures
from typing import Any, Dict, List, Optional, Sequence, Tuple

VERSION, PATIENCE, MAX_WORKERS, DEFAULT_SPILL = "2.0.0", 10, 8, 24_000
SHUTDOWN_GRACE = float(os.environ.get("SEARCH_MCP_SHUTDOWN_GRACE", "1.0"))
WORLD = os.environ.get("SEARCH_WORLD", "").strip().lower()
PROFILE = os.environ.get("SEARCH_MCP_PROFILE", "full").strip().lower()
PROFILE = PROFILE if PROFILE in ("full", "gemini") else "full"
FROM = os.environ.get("SEARCH_MCP_FROM") or ("gemini" if PROFILE == "gemini" else "claude")

_state_lock, _stdout_lock, _inflight_lock = threading.RLock(), threading.Lock(), threading.Lock()
_ctx, _spill_seq = threading.local(), 0
_inflight: Dict[Any, List[socket.socket]] = {}
_cancelled: set = set()
_cancel_events: Dict[Any, threading.Event] = {}
current: Dict[str, Optional[str]] = {"id": None}
shots: Dict[str, str] = {}
shot_order: List[str] = []
recording: Dict[str, Any] = {"on": False, "frames": []}


class Refused(Exception):
    pass


# MARK: - Socket Transport, Cancellation & 24 KB Spill


def _resolve_socket() -> str:
    override = os.environ.get("SEARCH_SOCKET", "").strip()
    if override:
        return os.path.expanduser(override)
    world = os.environ.get("SEARCH_WORLD", "").strip().lower()
    folder = f"~/Library/Application Support/Search ({world})" if world else "~/Library/Application Support/Search"
    return os.path.expanduser(os.path.join(folder, "bench.sock"))


def _is_cancelled(req_id: Any) -> bool:
    if req_id is None:
        return False
    with _inflight_lock:
        return req_id in _cancelled


def _cancel(req_id: Any = None) -> None:
    """Abort one in-flight request (or all requests when req_id is None)."""
    with _inflight_lock:
        if req_id is None:
            socks, events = [s for lst in _inflight.values() for s in lst], list(_cancel_events.values())
            _cancelled.update(_inflight.keys())
        elif req_id in _inflight:
            _cancelled.add(req_id)
            socks = list(_inflight.get(req_id, ()))
            ev = _cancel_events.get(req_id)
            events = [ev] if ev is not None else []
        else:
            return
    for ev in events:
        ev.set()
    for s in socks:
        try:
            # Darwin/XNU: shutdown(SHUT_RDWR) wakes poll() inside recv();
            # never close() from another thread (owning thread closes in finally).
            s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


def _untrack(req_id: Any, s: socket.socket) -> None:
    if req_id is not None:
        with _inflight_lock:
            lst = _inflight.get(req_id)
            if lst and s in lst:
                lst.remove(s)


def connect(timeout: float) -> socket.socket:
    """Connect to Search's AF_UNIX socket, auto-launching Search.app if absent."""
    sock_path, req_id = _resolve_socket(), getattr(_ctx, "req_id", None)
    custom = bool(os.environ.get("SEARCH_SOCKET", "").strip() or os.environ.get("SEARCH_WORLD", "").strip())
    for attempt in range(2):
        if _is_cancelled(req_id):
            raise Refused("request cancelled")
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(timeout)
        try:
            if req_id is not None:
                with _inflight_lock:
                    if req_id in _cancelled:
                        raise Refused("request cancelled")
                    _inflight.setdefault(req_id, []).append(s)
            s.connect(sock_path)
            return s
        except Exception as exc:
            _untrack(req_id, s)
            s.close()
            if _is_cancelled(req_id):
                raise Refused("request cancelled")
            if not isinstance(exc, (FileNotFoundError, ConnectionRefusedError)):
                raise
            if attempt or custom or subprocess.run(["pgrep", "-x", "Search"], capture_output=True).returncode == 0:
                break
            subprocess.run(["open", "-g", "-b", "com.officecommun.search"], capture_output=True)
            for _ in range(40):
                if _is_cancelled(req_id):
                    raise Refused("request cancelled")
                time.sleep(0.25)
                if os.path.exists(sock_path):
                    break
    raise Refused("Search isn't listening. Open Search and turn on Settings › General › “Let Claude use Search”.")

def ask(request: Dict[str, Any], timeout: float = 30 + PATIENCE, *, check_ok: bool = True) -> Dict[str, Any]:
    """Send one JSON line, read until newline, and close socket (cancellable)."""
    req = {**request, "from": request.get("from", FROM)}
    req_id, s, buf, nl = getattr(_ctx, "req_id", None), connect(timeout), bytearray(), -1
    try:
        s.sendall((json.dumps(req, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8"))
        while True:
            chunk = s.recv(1 << 20)
            if not chunk:
                break
            start = len(buf)
            buf.extend(chunk)
            nl = buf.find(b"\n", start)
            if nl != -1:
                break
    except OSError:
        if _is_cancelled(req_id):
            raise Refused("request cancelled")
        raise
    finally:
        _untrack(req_id, s)
        try: s.close()
        except OSError: pass
    if _is_cancelled(req_id):
        raise Refused("request cancelled")
    raw = bytes(buf[:nl] if nl != -1 else buf)
    if not raw.strip():
        raise Refused("Search closed connection without answering")
    answer = json.loads(raw.decode("utf-8"))
    if check_ok and (answer.get("ok") is False or "error" in answer):
        error = str(answer.get("error") or "request failed")
        if error.startswith("no tab"):
            with _state_lock:
                if current["id"] and req.get("id") == current["id"]:
                    current["id"] = None
        raise Refused(error)
    return answer


def _private_dir() -> str:
    uid = os.getuid()
    base = os.environ.get("TMPDIR") or tempfile.gettempdir()
    folder = os.path.join(base, f"search-mcp-{uid}")
    try:
        os.makedirs(folder, mode=0o700, exist_ok=True)
        st = os.lstat(folder)
        if not stat.S_ISLNK(st.st_mode) and stat.S_ISDIR(st.st_mode) and st.st_uid == uid:
            os.chmod(folder, 0o700)
            return folder
    except OSError:
        pass
    fb = tempfile.mkdtemp(prefix=f"search-mcp-{uid}-", dir=base)
    os.chmod(fb, 0o700)
    return fb


def _write_0600(folder: str, name_fmt: str, raw: bytes) -> str:
    global _spill_seq
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    for _ in range(100):
        with _state_lock:
            _spill_seq += 1
            path = os.path.join(folder, name_fmt.format(seq=_spill_seq))
        try:
            fd = os.open(path, flags, 0o600)
        except FileExistsError:
            continue
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(raw)
            return path
        except Exception:
            try: os.unlink(path)
            except OSError: pass
            raise
    raise Refused("could not allocate spill file")


def _spill(content: str, max_chars: int = DEFAULT_SPILL) -> str:
    """Atomically spill text > max_chars to 0600 file inside 0700 $TMPDIR/search-mcp-<uid>/."""
    if max_chars <= 0 or len(content) <= max_chars:
        return content
    path = _write_0600(_private_dir(), f"out-{os.getpid()}-{int(time.time() * 1000)}-{{seq}}.txt", content.encode("utf-8"))
    total, n_lines = len(content), content.count("\n") + 1
    head_n, tail_n = min(1200, max(120, max_chars // 4)), min(600, max(80, max_chars // 8))
    head, tail = content[:head_n].rstrip(), (content[-tail_n:].lstrip() if total > head_n + tail_n else "")
    omitted = max(0, total - len(head) - len(tail))
    parts = [f"[output spilled to {path} — {total} chars, {n_lines} lines (limit {max_chars})]", "--- head ---", head]
    if tail:
        parts.extend([f"--- ... {omitted} chars omitted (read {path}) ... ---", "--- tail ---", tail])
    return "\n".join(parts)


# MARK: - Snapshot Diff Cache & Helpers


class _SnapshotCache:
    """Thread-safe diff cache keyed by (tab, filter, selector, viewport_only)."""
    def __init__(self) -> None:
        self._lock, self._data = threading.Lock(), {}
    def _k(self, tab: str, filt: str, sel: str, vp: bool) -> Tuple[str, str, str, bool]:
        return (str(tab or "__front__"), (filt or "interactive").strip().lower(), (sel or "").strip(), bool(vp))
    def seed(self, tab: str, url: str, page: str, filt: str = "interactive", sel: str = "", vp: bool = False) -> None:
        with self._lock: self._data[self._k(tab, filt, sel, vp)] = (url or "", page.splitlines())
    def diff(self, tab: str, url: str, page: str, filt: str = "interactive", sel: str = "", vp: bool = False) -> str:
        cur, key = page.splitlines(), self._k(tab, filt, sel, vp)
        with self._lock:
            prev = self._data.get(key)
            self._data[key] = (url or "", cur)
        if prev is None or prev[0] != (url or ""):
            return page
        old, delta, add, rem, same = prev[1], [], 0, 0, 0
        for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, old, cur, autojunk=False).get_opcodes():
            if tag == "equal": same += i2 - i1
            if tag in ("delete", "replace"):
                rem += i2 - i1
                delta.extend(f"- {ln}" for ln in old[i1:i2])
            if tag in ("insert", "replace"):
                add += j2 - j1
                delta.extend(f"+ {ln}" for ln in cur[j1:j2])
        if not add and not rem:
            return f"unchanged: {same} elements" + (f" ({url})" if url else "")
        return "\n".join([f"unchanged: {same} (+{add}/-{rem})" + (f" — {url}" if url else ""), *delta])
    def invalidate(self, tab: Optional[str]) -> None:
        if tab:
            t = str(tab)
            with self._lock:
                for k in [k for k in self._data if k[0] == t or k[0].startswith(t) or t.startswith(k[0])]:
                    self._data.pop(k, None)


_snapshots = _SnapshotCache()


def _pick(args: Dict[str, Any], *keys: str, default: Any = None) -> Any:
    return next((args[k] for k in keys if args.get(k) is not None), default)

def _num(val: Any, label: str, *, minimum: Optional[float] = None) -> float:
    if isinstance(val, bool):
        raise Refused(f"{label} must be a number")
    try:
        n = float(val)
    except (TypeError, ValueError) as exc:
        raise Refused(f"{label} must be a number") from exc
    if not math.isfinite(n) or (minimum is not None and n < minimum):
        raise Refused(f"{label} out of range")
    return n

def _xy(val: Any, label: str) -> Tuple[float, float]:
    if not isinstance(val, (list, tuple)) or len(val) != 2:
        raise Refused(f"{label} must be [x, y]")
    return _num(val[0], label), _num(val[1], label)

def tab_of(args: Dict[str, Any]) -> Optional[str]:
    with _state_lock:
        if args.get("tabId"):
            current["id"] = str(args["tabId"])
        return current["id"]

def with_tab(req: Dict[str, Any], args: Dict[str, Any], *, tab_id: Optional[str] = None) -> Dict[str, Any]:
    tid = tab_id if tab_id is not None else tab_of(args)
    if tid:
        req["id"] = tid
    return req

def _close_quietly(tab_id: Optional[str]) -> None:
    if not tab_id:
        return
    try: ask({"do": "a.close", "id": tab_id}, timeout=15, check_ok=False)
    except Exception: pass
    _snapshots.invalidate(tab_id)
    with _state_lock:
        if current["id"] == tab_id:
            current["id"] = None

def text(val: Any) -> Dict[str, str]:
    return {"type": "text", "text": val if isinstance(val, str) else json.dumps(val, ensure_ascii=False, indent=1)}

def tab_line(t: Dict[str, Any]) -> str:
    mark = ("claude, private" if t.get("shy") else "claude") if t.get("bench") else ("front" if t.get("active") else "yours")
    state = " (loading)" if t.get("loading") else (" (asleep)" if t.get("asleep") else "")
    return f"{t['id']}  [{mark}]  {t.get('title') or '—'}  {t.get('url')}{state}"

def _extract_image(ans: Dict[str, Any]) -> Tuple[Optional[str], str]:
    b64 = ans.get("image") or ans.get("jpeg") or ans.get("webp") or ans.get("data")
    mime = ans.get("mediaType") or ans.get("mimeType") or ("image/webp" if (ans.get("webp") or ans.get("format") == "webp") else "image/jpeg")
    return (b64 if isinstance(b64, str) and b64 else None), str(mime)

def keep_shot(ans: Dict[str, Any]) -> str:
    b64, _ = _extract_image(ans)
    with _state_lock:
        img_id = f"img_{(int(shot_order[-1].split('_')[1]) + 1) if shot_order else 1}"
        shots[img_id] = b64 or ""
        shot_order.append(img_id)
        while len(shot_order) > 20:
            shots.pop(shot_order.pop(0), None)
        return img_id


def frame(args: Dict[str, Any], label: str, click: Any = None, drag: Any = None, answer: Any = None) -> None:
    with _state_lock:
        if not recording["on"]:
            return
    try:
        a = answer or ask(with_tab({"do": "a.shot", "quality": 0.5, "scale": 0.75}, args))
    except Exception:
        return
    b64, _ = _extract_image(a)
    if b64:
        entry = {"jpeg": b64, "pageWidth": a.get("pageWidth", a.get("width", 1280)), "label": label, **({"click": click} if click else {}), **({"drag": drag} if drag else {})}
        with _state_lock:
            if recording["on"]:
                recording["frames"].append(entry)
                del recording["frames"][:-200]


def spot(args: Dict[str, Any], ans: Any) -> Optional[List[float]]:
    at = ans.get("at") if isinstance(ans, dict) else None
    if at and len(at) == 2:
        return [float(at[0]), float(at[1])]
    return list(_xy(args["coordinate"], "coordinate")) if args.get("coordinate") is not None else None


def _apply_target(req: Dict[str, Any], args: Dict[str, Any]) -> Dict[str, Any]:
    req.update({k: args[k] for k in ("ref", "selector", "match", "role") if args.get(k) is not None})
    if args.get("nth") is not None: req["nth"] = int(args["nth"])
    if args.get("exact") is not None: req["exact"] = bool(args["exact"])
    if _pick(args, "wait_ms", "waitMs") is not None: req["waitMs"] = int(_pick(args, "wait_ms", "waitMs"))
    if args.get("coordinate") is not None: req["x"], req["y"] = _xy(args["coordinate"], "coordinate")
    if args.get("norm") is not None: req["norm"] = list(_xy(args["norm"], "norm"))
    if args.get("settle") is not None: req["settle"] = bool(args["settle"])
    return req


def plain(verb: str, ans: Dict[str, Any]) -> str:
    clean = {k: v for k, v in ans.items() if k not in ("dialogs", "opened", "tab", "ok", "image", "jpeg", "webp")}
    if verb in ("a.read", "a.capture"):
        return str(ans.get("page", ""))
    if verb == "a.find":
        return "\n".join(ans.get("found", [])) or "nothing found"
    if verb == "a.text":
        head = f"{ans.get('title') or '—'} — {ans.get('url') or ''}".rstrip(" —")
        return (f"{head}\n\n{ans.get('text', '')}" if head else str(ans.get("text", ""))) + ("\n[… cut]" if ans.get("truncated") else "")
    if verb == "a.js":
        val = ans.get("value")
        return val if isinstance(val, str) else json.dumps(val, ensure_ascii=False)
    if verb in ("a.navigate", "a.open"):
        out = f"{ans.get('id') or ans.get('tab') or ''}: {ans.get('title') or '—'} — {ans.get('url') or ''}"
        return out + (f"\nfailed: {ans['failure']}" if ans.get("failure") else "") + ("\n(still loading)" if ans.get("timeout") else "")
    scale = ans.get("scale") or ans.get("density") or 1
    return f"screenshot (scale={scale})" if verb == "a.shot" else json.dumps(clean or {"ok": True}, ensure_ascii=False)


def said(verb: str, ans: Dict[str, Any]) -> str:
    extra = [
        f"the page asked ({d.get('kind')}): {d.get('message')} — {'accepted' if d.get('accepted') else 'refused'}"
        + (f", answered “{d['answered']}”" if d.get("answered") else "")
        for d in (ans.get("dialogs") or [])
    ] + [f"the page opened a new tab: {t}" for t in (ans.get("opened") or [])]
    return plain(verb, ans) + ("\n" + "\n".join(extra) if extra else "")


# MARK: - Strict Schemas (Gemini <=6 KB, Full <=15 KB)

_S, _B, _N, _I = {"type": "string"}, {"type": "boolean"}, {"type": "number"}, {"type": "integer"}
_XY, _SL = {"type": "array", "items": _N}, {"type": "array", "items": _S}
_RO, _RW, _DEL = {"readOnlyHint": True, "destructiveHint": False}, {"readOnlyHint": False, "destructiveHint": False}, {"readOnlyHint": False, "destructiveHint": True}
_OBS = ["none", "read", "viewport", "diff", "text", "reader", "shot", "capture", "audit"]
_MODES = ["interactive", "read", "all", "text", "reader", "shot", "capture", "audit", "js"]
_FILT = {"type": "string", "enum": ["interactive", "all"]}
_WAIT_SCHEMA = {"type": "object", "properties": {"selector": _S, "text": _S, "idle": _B, "gone": _B, "url": _S, "seconds": _N}}

_STEP_SCHEMA = {
    "type": "object",
    "properties": {
        "do": {"type": "string", "enum": [
            "open", "close", "tabs", "navigate", "wait", "sleep", "read", "find", "text", "js",
            "click", "hover", "type", "fill", "key", "scroll", "focus", "drag", "shot", "capture",
            "console", "network", "resize", "show", "dialog", "dialogs", "upload",
        ]},
        "url": _S, "ref": _S, "selector": _S, "match": _S, "role": _S, "nth": _I, "exact": _B,
        "wait_ms": _I, "value": _S, "text": _S, "keys": _S, "code": _S, "query": _S,
        "coordinate": _XY, "to_ref": _S, "to_coordinate": _XY, "norm": _XY, "to_norm": _XY,
        "button": {"type": "string", "enum": ["left", "double", "triple", "right"]},
        "direction": {"type": "string", "enum": ["up", "down", "left", "right"]}, "amount": _N,
        "idle": _B, "gone": _B, "seconds": _N, "ms": _I, "filter": _FILT, "viewport_only": _B,
        "mode": {"type": "string", "enum": ["full", "reader"]}, "scale": _N, "annotate": _B,
        "optional": _B, "settle": _B, "paths": _SL,
    },
    "required": ["do"],
}


def _tool(name: str, desc: str, props: Dict[str, Any], req: Sequence[str] = (), ann: Dict[str, bool] = _RW) -> Dict[str, Any]:
    return {"name": name, "description": desc, "annotations": ann, "inputSchema": {"type": "object", "properties": props, **({"required": list(req)} if req else {})}}


FULL_INSTRUCTIONS = (
    "Search browser on this Mac. Use `browse` for 1-shot/parallel URL reads (auto-closes) and `batch` to chain "
    "actions (match/role/selector/norm/optional/observe). Prefer `read_page` (diff/viewport_only/selector) and `find` "
    "over screenshots; `computer` screenshot defaults scale=0.5 and supports `capture` for SoM [rN] shot+refs."
)
GEMINI_INSTRUCTIONS = (
    "Search native Mac browser. Finish in 1-2 calls: `web_browse` (1 or <=12 URLs, auto-closes), "
    "`web_run` (multi-step flow with match/role/selector/ref/norm:[0..1000], optional, observe, auto_close), "
    "`web_inspect` (tabs/page/diff/find/text/reader/console/network/audit/shot/capture), `web_eval` (async JS), `web_tab`."
)

_BROWSE_PROPS = {
    "url": _S, "urls": {"type": "array", "items": _S, "maxItems": 12}, "mode": {"type": "string", "enum": _MODES},
    "wait": _WAIT_SCHEMA, "selector": _S, "js": _S, "viewport_only": _B, "keep_open": _B,
    "private": _B, "mobile": _B, "scale": _N, "max_chars": _I,
}

GEMINI_TOOLS: List[Dict[str, Any]] = [
    _tool("web_browse", "Open url or <=12 urls in parallel, wait, extract (interactive|read|all|text|reader|shot|capture|audit|js), auto-close.", _BROWSE_PROPS),
    _tool("web_run", "Run steps in 1 call (optional url opens & auto-closes in finally). Supports match/role/selector/ref/norm, optional, settle, observe.", {
        "url": _S, "tabId": _S, "steps": {"type": "array", "items": _STEP_SCHEMA}, "observe": {"type": "string", "enum": _OBS},
        "auto_close": _B, "private": _B, "mobile": _B, "stop_on_error": _B, "settle": _B,
        "output": {"type": "string", "enum": ["compact", "last", "all"]}, "max_chars": _I,
    }, ("steps",)),
    _tool("web_inspect", "Read-only inspect: tabs|page|diff|find|text|reader|console|network|audit|shot|capture (SoM [rN]).", {
        "what": {"type": "string", "enum": ["tabs", "page", "diff", "find", "text", "reader", "console", "network", "audit", "shot", "capture"]},
        "tabId": _S, "query": _S, "selector": _S, "ref": _S, "filter": _FILT, "viewport_only": _B, "coords": _B,
        "compact": _B, "max": _I, "max_chars": _I, "pattern": _S, "only_errors": _B, "failed_only": _B,
        "clear": _B, "limit": _I, "scale": _N, "max_dim": _I, "annotate": _B, "inline": _B, "region_norm": _XY,
    }, (), _RO),
    _tool("web_eval", "Run page-world JS (top-level await). Optional url opens & auto-closes tab.", {
        "code": _S, "tabId": _S, "url": _S, "auto_close": _B, "private": _B, "max_chars": _I,
    }, ("code",)),
    _tool("web_tab", "Tab lifecycle: list|open|close|show|resize|dialog|upload|gif.", {
        "action": {"type": "string", "enum": ["list", "open", "close", "show", "resize", "dialog", "upload", "gif"]},
        "tabId": _S, "url": _S, "show": _B, "private": _B, "mobile": _B, "width": _N, "height": _N,
        "accept": _B, "text": _S, "ref": _S, "selector": _S, "match": _S, "paths": _SL, "imageId": _S,
        "filename": _S, "gif_action": {"type": "string", "enum": ["start_recording", "stop_recording", "export", "clear"]},
    }, ("action",)),
]

FULL_TOOLS: List[Dict[str, Any]] = [
    _tool("browse", "Open url or <=12 urls in parallel, wait, extract (interactive|read|all|text|reader|shot|capture|audit|js), auto-close.", _BROWSE_PROPS),
    _tool("tabs_context", "List accessible Search tabs (id, mark, title, url, state).", {}, (), _RO),
    _tool("tabs_create", "Open agent tab at url (1280x800). mobile: iPhone UA; private: empty cookies; show: focus.", {"url": _S, "show": _B, "width": _N, "height": _N, "mobile": _B, "private": _B}, ("url",)),
    _tool("resize_page", "Resize agent tab (e.g. 390x844 mobile:true).", {"tabId": _S, "width": _N, "height": _N, "mobile": _B}, ("width", "height")),
    _tool("tabs_close", "Close an agent tab.", {"tabId": _S}, (), _DEL),
    _tool("tab_show", "Bring a tab to the front of Search's window.", {"tabId": _S}),
    _tool("navigate", "Go to url or back|forward|reload|hard|empty (wait=true). Opens a tab if none active.", {"tabId": _S, "url": _S, "wait": _B, "seconds": _N}, ("url",)),
    _tool("read_page", "List elements with refs (r12, f1.r4). Supports filter, depth, ref, selector, viewport_only, coords, compact, diff.", {
        "tabId": _S, "filter": _FILT, "depth": _I, "ref": _S, "selector": _S, "max": _I,
        "viewport_only": _B, "coords": _B, "compact": _B, "diff": _B, "max_chars": _I,
    }, (), _RO),
    _tool("find", "Find elements by text, label, placeholder, role, id, or name.", {"tabId": _S, "query": _S, "max": _I}, ("query",), _RO),
    _tool("get_page_text", "Extract page text (mode: full|reader), or text under ref.", {"tabId": _S, "ref": _S, "mode": {"type": "string", "enum": ["full", "reader"]}, "max": _I, "max_chars": _I}, (), _RO),
    _tool("computer", "Mouse/keyboard/screenshot/capture actions. Prefer ref/selector/match/norm. screenshot defaults scale=0.5; capture returns SoM [rN] shot+refs; key accepts key/text.", {
        "tabId": _S,
        "action": {"type": "string", "enum": ["screenshot", "capture", "zoom", "left_click", "double_click", "triple_click", "right_click", "hover", "left_click_drag", "type", "key", "scroll", "scroll_to", "wait"]},
        "ref": _S, "selector": _S, "match": _S, "role": _S, "nth": _I, "exact": _B, "wait_ms": _I,
        "coordinate": _XY, "norm": _XY, "to_ref": _S, "to_coordinate": _XY, "to_norm": _XY,
        "text": _S, "key": _S, "keys": _B, "modifiers": _S, "repeat": _I,
        "scroll_direction": {"type": "string", "enum": ["up", "down", "left", "right"]}, "scroll_amount": _N, "duration": _N,
        "region": _XY, "region_norm": _XY, "scale": _N, "quality": _N, "max_dim": _I, "annotate": _B,
        "inline": _B, "save_to_disk": _B, "settle": _B, "filter": _FILT, "viewport_only": _B, "coords": _B, "compact": _B,
    }, ("action",)),
    _tool("form_input", "Set text field, select, checkbox, or radio by ref, selector, or match.", {
        "tabId": _S, "ref": _S, "selector": _S, "match": _S, "role": _S, "nth": _I, "exact": _B, "wait_ms": _I, "settle": _B, "value": _S,
    }, ("value",)),
    _tool("upload_file", "Upload local files (<=24 MB) to a file input or drop zone.", {"tabId": _S, "ref": _S, "selector": _S, "match": _S, "role": _S, "nth": _I, "exact": _B, "paths": _SL}, ("paths",)),
    _tool("upload_image", "Upload/drop a recent screenshot (imageId) onto ref, selector, match, coordinate, or norm.", {"tabId": _S, "imageId": _S, "ref": _S, "selector": _S, "match": _S, "coordinate": _XY, "norm": _XY, "filename": _S}, ("imageId",)),
    _tool("gif_creator", "Record actions as an animated GIF (start_recording|stop_recording|export|clear).", {
        "tabId": _S, "action": {"type": "string", "enum": ["start_recording", "stop_recording", "export", "clear"]},
        "download": _B, "filename": _S, "coordinate": _XY,
        "options": {"type": "object", "properties": {"showClickIndicators": _B, "showDragPaths": _B, "showActionLabels": _B, "showProgressBar": _B}},
    }, ("action",)),
    _tool("wait_for", "Wait for selector, text, gone:true, URL substring, or network idle (default 10s).", {"tabId": _S, "selector": _S, "text": _S, "idle": _B, "gone": _B, "url": _S, "seconds": _N}, (), _RO),
    _tool("handle_dialog", "Set next alert/confirm/prompt/login answer (accept, text) or list past dialogs.", {"tabId": _S, "accept": _B, "text": _S}),
    _tool("javascript_tool", "Run page-world JS (top-level await, returns last expression).", {"tabId": _S, "code": _S, "max_chars": _I}, ("code",)),
    _tool("read_console_messages", "Read console messages, uncaught errors, and blocked content.", {"tabId": _S, "pattern": _S, "onlyErrors": _B, "clear": _B, "limit": _I, "max_chars": _I}, (), _RO),
    _tool("read_network_requests", "Read document, asset, fetch, and XHR requests with status, timing, and failures.", {"tabId": _S, "pattern": _S, "onlyFailed": _B, "clear": _B, "limit": _I, "max_chars": _I}, (), _RO),
    _tool("batch", "Run multiple steps in 1 call (open/close/navigate/wait/sleep/read/find/text/js/click/hover/type/fill/key/scroll/drag/shot/capture/etc).", {
        "tabId": _S, "steps": {"type": "array", "items": _STEP_SCHEMA}, "keepGoing": _B, "stop_on_error": _B,
        "auto_close": _B, "observe": {"type": "string", "enum": _OBS}, "output": {"type": "string", "enum": ["compact", "last", "all"]},
        "settle": _B, "max_chars": _I,
    }, ("steps",)),
]


def configure_profile(profile: str) -> None:
    global PROFILE, TOOLS, INSTRUCTIONS, FROM
    p = (profile or "full").strip().lower()
    if p not in ("full", "gemini"):
        raise ValueError(f"unknown profile {profile!r}")
    PROFILE = p
    TOOLS, INSTRUCTIONS = (GEMINI_TOOLS, GEMINI_INSTRUCTIONS) if p == "gemini" else (FULL_TOOLS, FULL_INSTRUCTIONS)
    FROM = os.environ.get("SEARCH_MCP_FROM") or ("gemini" if p == "gemini" else "claude")


TOOLS, INSTRUCTIONS = (GEMINI_TOOLS, GEMINI_INSTRUCTIONS) if PROFILE == "gemini" else (FULL_TOOLS, FULL_INSTRUCTIONS)


# MARK: - Shared Tool Implementations

_NAV_GO = ("back", "forward", "reload", "hard", "empty")
_STEP_VERBS = {v: f"a.{v}" for v in (
    "open", "close", "tabs", "navigate", "wait", "sleep", "read", "find", "text", "js", "click", "hover",
    "type", "fill", "key", "scroll", "focus", "drag", "shot", "capture", "console", "network", "resize",
    "show", "dialog", "dialogs", "upload",
)}
_SETTLE_VERBS = {"a.click", "a.type", "a.key", "a.drag", "a.fill"}


def _step(raw: Dict[str, Any], *, default_settle: Optional[bool] = None) -> Dict[str, Any]:
    if not isinstance(raw, dict):
        raise Refused("each step must be an object")
    s = dict(raw)
    verb_raw = str(s.pop("do", None) or s.pop("cmd", None) or "").strip()
    short = verb_raw[2:] if verb_raw.startswith("a.") else verb_raw
    if short not in _STEP_VERBS:
        raise Refused(f"batch: unknown step “{verb_raw}”")
    wv = _STEP_VERBS[short]
    s.pop("world", None)
    if s.get("coordinate") is not None:
        s["x"], s["y"] = _xy(s.pop("coordinate"), "coordinate")
    if s.get("to_coordinate") is not None:
        s["toX"], s["toY"] = _xy(s.pop("to_coordinate"), "to_coordinate")
    for src, dst in (("to_ref", "toRef"), ("to_norm", "toNorm"), ("wait_ms", "waitMs"), ("viewport_only", "viewportOnly"), ("max_dim", "maxDim"), ("region_norm", "regionNorm"), ("modifiers", "mods")):
        if s.get(src) is not None and dst not in s:
            s[dst] = s.pop(src)
    if wv == "a.key":
        s["keys"] = str(s.get("keys") if isinstance(s.get("keys"), str) else (s.pop("key", None) or s.pop("text", None) or ""))
    elif wv == "a.sleep":
        s["ms"] = int(_num(s["ms"], "ms", minimum=0.0)) if "ms" in s else int(round(min(30.0, _num(s.pop("seconds", 0.5), "seconds", minimum=0.0)) * 1000))
    elif wv == "a.scroll" and "direction" in s:
        d, amt = str(s.pop("direction")), _num(s.pop("amount", 3), "amount") * 100
        s["dx"], s["dy"] = {"left": -amt, "right": amt}.get(d, 0), {"up": -amt, "down": amt}.get(d, 0)
    elif wv == "a.navigate" and s.get("url") in _NAV_GO:
        s.setdefault("go", s["url"])
    if default_settle is not None and wv in _SETTLE_VERBS and "settle" not in s:
        s["settle"] = default_settle
    s["do"] = wv
    return s


def _format_shot(a: Dict[str, Any], *, action: str = "screenshot", ref: Optional[str] = None, inline: bool = True, save_to_disk: bool = False, extra: str = "") -> List[Dict[str, Any]]:
    b64, mime = _extract_image(a)
    img_id = keep_shot(a) if b64 else None
    w, h, pw, ph = a.get("width"), a.get("height"), a.get("pageWidth", a.get("width")), a.get("pageHeight", a.get("height"))
    if w and h:
        l, t = a.get("left", 0), a.get("top", 0)
        where = (
            f"{w}×{h} picture from ({l}, {t}) to ({l + pw}, {t + ph})" if action == "zoom" else
            f"{w}×{h} — element from ({l}, {t})" if ref else
            f"{w}×{h}, scaled from {pw}×{ph} (multiply by {pw / w:.3g} for page coords)" if (pw and w != pw) else
            f"{w}×{h} — 1:1 CSS pixel coordinates"
        )
    else:
        where = f"screenshot (scale={a.get('scale') or a.get('density') or 1})"
    if img_id:
        where += f"\nimageId: {img_id}"
    saved = a.get("path")
    if (save_to_disk or not inline) and not saved and b64 and img_id:
        folder = os.path.join(os.path.expanduser("~/Downloads"), "Search screenshots") if save_to_disk else _private_dir()
        os.makedirs(folder, mode=0o755 if save_to_disk else 0o700, exist_ok=True)
        saved = _write_0600(folder, f"screenshot-{time.strftime('%Y%m%d-%H%M%S')}-{img_id}-{{seq}}{'.webp' if 'webp' in mime else '.jpg'}", base64.b64decode(b64))
    if saved:
        where += f"\nsaved: {saved}"
    where = f"{where}\n\n{extra}" if extra else where
    return [text(where)] if (not inline or not b64) else [{"type": "image", "data": b64, "mimeType": mime}, text(where)]


def _read_page(args: Dict[str, Any], *, tab_id: Optional[str] = None, force_diff: bool = False, default_vp: bool = False, default_spill: int = DEFAULT_SPILL) -> List[Dict[str, Any]]:
    req = with_tab({"do": "a.read"}, args, tab_id=tab_id)
    filt, selector = str(args.get("filter") or "interactive"), str(args.get("selector") or "")
    vp = bool(_pick(args, "viewport_only", "viewportOnly", default=default_vp))
    req.update({k: args[k] for k in ("filter", "ref", "selector") if args.get(k)})
    req.update({k: int(args[k]) for k in ("depth", "max") if args.get(k) is not None})
    if vp or _pick(args, "viewport_only", "viewportOnly") is not None:
        req["viewportOnly"] = vp
    req.update({k: bool(args[k]) for k in ("coords", "compact") if args.get(k) is not None})
    a = ask(req)
    # Never overwrite current["id"] when tabId was omitted.
    tab_key, url, page = str(a.get("tab") or req.get("id") or "__front__"), str(a.get("url") or ""), str(a.get("page", ""))
    if force_diff or args.get("diff"):
        rendered = said("a.read", dict(a, page=_snapshots.diff(tab_key, url, page, filt=filt, sel=selector, vp=vp)))
    else:
        _snapshots.seed(tab_key, url, page, filt=filt, sel=selector, vp=vp)
        rendered = said("a.read", a)
    cap = int(_pick(args, "max_chars", "maxChars", default=default_spill))
    return [text(_spill(rendered, cap) if cap else rendered)]


def _get_page_text(args: Dict[str, Any], *, tab_id: Optional[str] = None, force_mode: Optional[str] = None, default_spill: int = DEFAULT_SPILL) -> List[Dict[str, Any]]:
    req = with_tab({"do": "a.text", **({"mode": force_mode or args["mode"]} if (force_mode or args.get("mode")) else {}), **({"ref": args["ref"]} if args.get("ref") is not None else {}), **({"max": int(args["max"])} if args.get("max") is not None else {})}, args, tab_id=tab_id)
    rendered = said("a.text", ask(req))
    cap = int(_pick(args, "max_chars", "maxChars", default=default_spill))
    return [text(_spill(rendered, cap) if cap else rendered)]


def _read_console(args: Dict[str, Any], *, tab_id: Optional[str] = None, default_spill: int = DEFAULT_SPILL) -> Tuple[str, int]:
    only_err = bool(_pick(args, "onlyErrors", "only_errors", default=False))
    a = ask(with_tab({"do": "a.console", "clear": bool(args.get("clear")), **({"onlyErrors": True} if only_err else {})}, args, tab_id=tab_id))
    msgs = [m for m in a.get("messages", []) if not only_err or m.get("level") in ("error", "exception")]
    if args.get("pattern"):
        rx = re.compile(args["pattern"])
        msgs = [m for m in msgs if rx.search(str(m.get("text", "")))]
    lines = [f"[{m.get('level', 'log')}] {m.get('text', '')}" for m in msgs[-int(args.get("limit") or 100):]]
    body = ("listening from now on — earlier messages were not heard\n" if a.get("since") == "now" else "") + ("\n".join(lines) or "no messages")
    cap = int(_pick(args, "max_chars", "maxChars", default=default_spill))
    return (_spill(body, cap) if cap else body), len(lines)


def _read_network(args: Dict[str, Any], *, tab_id: Optional[str] = None, default_spill: int = DEFAULT_SPILL) -> Tuple[str, int]:
    only_fail = bool(_pick(args, "onlyFailed", "failed_only", default=False))
    a = ask(with_tab({"do": "a.network", "clear": bool(args.get("clear")), **({"onlyFailed": True} if only_fail else {})}, args, tab_id=tab_id))
    reqs = [r for r in a.get("requests", []) if not only_fail or r.get("failed") or (r.get("status") or 0) >= 400]
    if args.get("pattern"):
        rx = re.compile(args["pattern"])
        reqs = [r for r in reqs if rx.search(str(r.get("url", "")))]
    rows = [
        f"{('FAILED (' + str(r['failed']) + ')') if r.get('failed') else r.get('status', '—')} {r.get('method', 'GET')} {r.get('type', '')}"
        + (f" {r['ms']}ms" if r.get("ms") is not None else "") + (f" {r['bytes']}B" if r.get("bytes") else "") + f" {r.get('url', '')}"
        for r in reqs[-int(args.get("limit") or 100):]
    ]
    body = ("listening from now on — only initial page files are listed\n" if a.get("since") == "now" else "") + ("\n".join(rows) or "no requests")
    cap = int(_pick(args, "max_chars", "maxChars", default=default_spill))
    return (_spill(body, cap) if cap else body), len(rows)


def _audit(args: Dict[str, Any], *, tab_id: Optional[str] = None, default_spill: int = DEFAULT_SPILL) -> str:
    page_txt = _read_page(args, tab_id=tab_id, default_spill=0)[0]["text"]
    con_txt, con_n = _read_console({"onlyErrors": True, "limit": 50, "tabId": args.get("tabId")}, tab_id=tab_id, default_spill=0)
    net_txt, net_n = _read_network({"onlyFailed": True, "limit": 50, "tabId": args.get("tabId")}, tab_id=tab_id, default_spill=0)
    out = f"{page_txt}\n\n--- Console errors ({con_n}) ---\n{con_txt}\n\n--- Failed requests ({net_n}) ---\n{net_txt}"
    cap = int(_pick(args, "max_chars", "maxChars", default=default_spill))
    return _spill(out, cap) if cap else out


def _shot(args: Dict[str, Any], *, tab_id: Optional[str] = None, capture: bool = False, action: str = "screenshot", default_inline: bool = True, default_spill: int = DEFAULT_SPILL) -> List[Dict[str, Any]]:
    req = with_tab({"do": "a.capture" if capture else "a.shot"}, args, tab_id=tab_id)
    scale = _num(args["scale"], "scale", minimum=0.1) if args.get("scale") is not None else (0.5 if action in ("screenshot", "capture") else None)
    if scale is not None: req["scale"] = scale
    if args.get("quality") is not None: req["quality"] = _num(args["quality"], "quality", minimum=0.1)
    if _pick(args, "max_dim", "maxDim") is not None: req["maxDim"] = int(_pick(args, "max_dim", "maxDim"))
    rn = _pick(args, "region_norm", "regionNorm")
    if capture:
        req["annotate"] = True if args.get("annotate") is None else bool(args["annotate"])
        req.update({k: args[k] for k in ("filter", "selector") if args.get(k) is not None})
        if _pick(args, "viewport_only", "viewportOnly") is not None: req["viewportOnly"] = bool(_pick(args, "viewport_only", "viewportOnly"))
        req.update({k: bool(args[k]) for k in ("coords", "compact") if args.get(k) is not None})
    elif action == "zoom":
        if rn is not None: req["regionNorm"] = [_num(v, "region_norm") for v in rn]
        elif isinstance(args.get("region"), (list, tuple)) and len(args["region"]) == 4:
            x0, y0, x1, y1 = (_num(v, "region") for v in args["region"])
            req.update(region=[x0, y0, x1, y1], x=min(x0, x1), y=min(y0, y1), w=abs(x1 - x0), h=abs(y1 - y0))
        else: raise Refused("zoom needs region [x0, y0, x1, y1] or region_norm")
    else:
        _apply_target(req, args)
        if args.get("annotate") is not None: req["annotate"] = bool(args["annotate"])
        if args.get("region") is not None: req["region"] = [_num(v, "region") for v in args["region"]]
        if rn is not None: req["regionNorm"] = [_num(v, "region_norm") for v in rn]
    try:
        a = ask(req)
    except Refused as exc:
        if capture and "unknown command" in str(exc).lower():
            a = {**ask(with_tab({"do": "a.shot", "scale": scale or 0.5}, args, tab_id=tab_id)), **ask(with_tab({"do": "a.read"}, args, tab_id=tab_id))}
        else: raise
    inline = default_inline if args.get("inline") is None else bool(args["inline"])
    cap = int(_pick(args, "max_chars", "maxChars", default=default_spill))
    extra = (_spill(str(a.get("page", "")), cap) if cap else str(a.get("page", ""))) if capture else ""
    if action == "screenshot" and not args.get("ref") and not capture: frame(args, "screenshot", answer=a)
    return _format_shot(a, action=action, ref=None if capture else args.get("ref"), inline=inline, save_to_disk=bool(args.get("save_to_disk")), extra=extra)


def _open_tab(url: str, *, private: bool = False, mobile: bool = False, show: bool = False, width: Any = None, height: Any = None) -> Dict[str, Any]:
    req: Dict[str, Any] = {"do": "a.open", "url": url, "show": bool(show), **({"mobile": True} if mobile else {}), **({"private": True} if private else {})}
    if width and height:
        req["width"], req["height"] = _num(width, "width", minimum=1.0), _num(height, "height", minimum=1.0)
    a = ask(req)
    if private and a.get("id") and not a.get("shy"):
        if not any(t.get("id") == a["id"] and t.get("shy") for t in ask({"do": "a.tabs"}).get("tabs", [])):
            _close_quietly(a["id"])
            raise Refused("this Search can't open a private tab yet — tab was closed")
    return a


def _browse_one(url: str, args: Dict[str, Any], *, mode: str, keep_open: bool, default_vp: bool, default_spill: int, rid: Any = None) -> Tuple[List[Dict[str, Any]], Optional[str]]:
    if rid is not None:
        _ctx.req_id = rid
    tid: Optional[str] = None
    try:
        tid = _open_tab(url, private=bool(args.get("private")), mobile=bool(args.get("mobile"))).get("id")
        if not tid:
            raise Refused("a.open did not return a tab id")
        if isinstance(args.get("wait"), dict):
            w = args["wait"]
            secs = _num(w.get("seconds", 10), "seconds", minimum=0.0)
            ask({"do": "a.wait", "id": tid, "seconds": secs, **{k: w[k] for k in ("selector", "text", "url") if w.get(k)}, **{k: True for k in ("idle", "gone") if w.get(k)}}, timeout=secs + 5 + PATIENCE)
        if mode in ("interactive", "read", "all"):
            blocks = _read_page(dict(args, filter="all" if mode == "all" else (args.get("filter") or "interactive")), tab_id=tid, default_vp=default_vp, default_spill=default_spill)
        elif mode in ("text", "reader"):
            blocks = _get_page_text(args, tab_id=tid, force_mode="reader" if mode == "reader" else "full", default_spill=default_spill)
        elif mode == "js":
            code = args.get("js") or args.get("code")
            if not code:
                raise Refused("browse(mode='js') requires 'js'")
            cap = int(_pick(args, "max_chars", "maxChars", default=default_spill))
            res = said("a.js", ask({"do": "a.js", "id": tid, "code": str(code)}))
            blocks = [text(_spill(res, cap) if cap else res)]
        elif mode == "audit":
            blocks = [text(_audit(args, tab_id=tid, default_spill=default_spill))]
        elif mode in ("shot", "capture"):
            blocks = _shot(args, tab_id=tid, capture=(mode == "capture"), action=mode, default_inline=True, default_spill=default_spill)
        else:
            raise Refused(f"browse: unknown mode “{mode}”")
        if keep_open:
            with _state_lock:
                current["id"] = tid
            if blocks and blocks[-1].get("type") == "text":
                blocks[-1] = text(f"tabId: {tid}\n{blocks[-1]['text']}")
        return blocks, tid
    finally:
        if tid and not keep_open:
            _close_quietly(tid)


def _browse(args: Dict[str, Any], *, default_vp: bool = False, default_spill: int = DEFAULT_SPILL) -> Tuple[List[Dict[str, Any]], bool]:
    url, urls = args.get("url"), args.get("urls")
    mode = str(args.get("mode") or ("js" if args.get("js") else "read")).strip().lower()
    keep_open = bool(_pick(args, "keep_open", "keepOpen", default=False))
    if urls is not None:
        if not isinstance(urls, list) or not 1 <= len(urls) <= 12:
            raise Refused("urls must be a list of 1 to 12 URLs")
        rid = getattr(_ctx, "req_id", None)

        def _one(u: str) -> Tuple[str, str, Optional[str], bool]:
            try:
                blks, tid = _browse_one(str(u), args, mode=mode, keep_open=keep_open, default_vp=default_vp, default_spill=0, rid=rid)
                return str(u), "\n".join(b["text"] for b in blks if b.get("type") == "text"), tid, True
            except Exception as exc:
                return str(u), f"Error: {exc}", None, False

        with ThreadPoolExecutor(max_workers=max(1, min(12, int(args.get("workers") or 6), len(urls)))) as ex:
            results = list(ex.map(_one, urls))
        sections = [f"=== [{i}/{len(results)}] {u}{(f' (tabId: {tid})' if keep_open and tid else '')} ===\n{txt}" for i, (u, txt, tid, _) in enumerate(results, 1)]
        cap = int(_pick(args, "max_chars", "maxChars", default=default_spill))
        joined = "\n\n".join(sections)
        return [text(_spill(joined, cap) if cap else joined)], not any(r[3] for r in results)
    if not url:
        raise Refused("browse requires 'url' or 'urls'")
    return _browse_one(str(url), args, mode=mode, keep_open=keep_open, default_vp=default_vp, default_spill=default_spill)[0], False


def _run_batch(
    raw_steps: Sequence[Dict[str, Any]], *, tab_id: Optional[str] = None, stop_on_error: bool = True,
    auto_close: Optional[bool] = None, observe: Optional[str] = None, output: str = "compact",
    settle: Optional[bool] = None, max_chars: int = DEFAULT_SPILL, opened_hint: Optional[str] = None,
) -> Tuple[List[Dict[str, Any]], bool]:
    if not isinstance(raw_steps, list) or not raw_steps:
        raise Refused("steps must be a non-empty list")
    if output not in ("compact", "last", "all"):
        raise Refused(f"invalid output mode “{output}”")
    steps, tid = [_step(s, default_settle=settle) for s in raw_steps], (tab_id if tab_id is not None else tab_of({}))
    obs = (observe or "none").strip().lower()
    wire_obs = "read" if obs == "diff" else (obs if obs in ("read", "viewport", "text", "reader", "shot", "capture") else None)
    req = {"do": "a.batch", "steps": steps, "keepGoing": not stop_on_error, **({"id": tid} if tid else {}), **({"autoClose": True} if auto_close else {}), **({"observe": wire_obs} if wire_obs else {})}
    a = ask(req, timeout=170 + PATIENCE, check_ok=False)
    if "steps" not in a and "results" not in a and (a.get("ok") is False or "error" in a):
        raise Refused(str(a.get("error") or "batch failed"))
    step_res = a.get("steps") if isinstance(a.get("steps"), list) else (a.get("results") or [])
    final_tab, opened_id, closed, imgs = a.get("tab") or opened_hint or tid, opened_hint, bool(auto_close), []

    def _collect_img(d: Dict[str, Any]) -> None:
        b64, mime = _extract_image(d)
        if b64:
            keep_shot(d)
            imgs.append({"type": "image", "data": b64, "mimeType": mime})

    for s, r in zip(steps, step_res):
        if not isinstance(r, dict): continue
        ok_step = "error" not in r and r.get("ok") is not False
        if s["do"] == "a.open" and ok_step:
            opened_id = final_tab = r.get("id") or a.get("tab") or opened_id or final_tab
            if opened_id and not auto_close:
                with _state_lock: current["id"] = opened_id
        elif s["do"] == "a.close" and ok_step:
            closed = True
            _snapshots.invalidate(r.get("closed") or final_tab)
        if s["do"] in ("a.shot", "a.capture") and ok_step:
            _collect_img(r)

    obs_data, obs_txt = a.get("observation"), ""
    if isinstance(obs_data, dict):
        if obs in ("shot", "capture"):
            _collect_img(obs_data)
            obs_txt = plain("a.capture" if obs == "capture" else "a.shot", obs_data)
        elif obs == "diff" and "page" in obs_data:
            obs_txt = _snapshots.diff(str(final_tab or "__front__"), str(obs_data.get("url") or ""), str(obs_data["page"]))
        elif "page" in obs_data:
            _snapshots.seed(str(final_tab or "__front__"), str(obs_data.get("url") or ""), str(obs_data["page"]), vp=(obs == "viewport"))
            obs_txt = str(obs_data["page"])
        else:
            obs_txt = plain("a.text", obs_data) if "text" in obs_data else json.dumps(obs_data, ensure_ascii=False)
    elif obs == "audit" and final_tab and not closed:
        obs_txt = _audit({}, tab_id=final_tab, default_spill=0)

    stopped = a.get("stopped")
    has_stopped = "stopped" in a and stopped is not None and stopped is not False
    if isinstance(stopped, dict):
        idx = stopped.get("step", stopped.get("index"))
        stop_line = f"stopped at step {int(idx) + 1}: {stopped.get('error', '')}" if idx is not None else f"stopped: {stopped.get('error', '')}"
    else:
        stop_line = f"stopped at step {int(stopped) + 1}" if has_stopped else ""

    lines: List[str] = []
    if output == "last":
        if opened_id and not closed: lines.append(f"tabId: {opened_id}")
        if obs_txt: lines.append(obs_txt)
        elif step_res and isinstance(step_res[-1], dict):
            ls, lr = steps[len(step_res) - 1], step_res[-1]
            lines.append(f"error: {lr.get('error', 'failed')}" if (lr.get("ok") is False or "error" in lr) else said(ls["do"], lr))
    else:
        for n, (s, r) in enumerate(zip(steps, step_res), 1):
            rd, v = (r if isinstance(r, dict) else {"value": r}), s["do"][2:]
            if rd.get("skipped"): lines.append(f"{n}. {v}: skipped (optional)")
            elif rd.get("ok") is False or "error" in rd: lines.append(f"{n}. {v}: error: {rd.get('error', 'failed')}")
            elif output == "compact" and s["do"] in _SETTLE_VERBS | {"a.wait", "a.sleep", "a.hover", "a.scroll", "a.focus"}: lines.append(f"{n}. {v}: ok")
            else: lines.append(f"{n}. {v}: {said(s['do'], rd)}")
        if obs_txt: lines.append(obs_txt)
    if stop_line: lines.append(stop_line)
    out_str = "\n".join(ln for ln in lines if ln) or "ok"
    return [*imgs, text(_spill(out_str, max_chars) if max_chars else out_str)], bool(has_stopped and stop_on_error)


def _tabs_context() -> List[Dict[str, Any]]:
    a = ask({"do": "a.tabs"})
    lines, level = [tab_line(t) for t in a.get("tabs", [])], a.get("level") or ""
    # Preserve "\n\n" separator parsed by ClaudeLink.swift.
    return [text("\n".join(lines) + (f"\n\nAccess: {level}." if a.get("yours") else f"\n\nAccess: {level}. Only tabs marked [claude] are accessible."))]


def call_with_status(name: str, args: Dict[str, Any]) -> Tuple[List[Dict[str, Any]], bool]:
    if not isinstance(args, dict):
        raise Refused("arguments must be an object")

    # Gemini 5-tool profile (shares exact helpers with FULL_TOOLS)
    if name == "web_browse":
        return _browse(args, default_vp=True, default_spill=DEFAULT_SPILL)
    if name == "web_run":
        raw_steps = args.get("steps")
        if not isinstance(raw_steps, list) or not raw_steps:
            raise Refused("web_run requires a non-empty 'steps' list")
        url = args.get("url")
        auto_close = bool(url) if args.get("auto_close") is None else bool(args["auto_close"])
        stop = True if args.get("stop_on_error") is None else bool(args["stop_on_error"])
        opened_tid = _open_tab(str(url), private=bool(args.get("private")), mobile=bool(args.get("mobile"))).get("id") if url else None
        if url and not opened_tid:
            raise Refused("a.open did not return a tab id")
        target_tid = opened_tid if url else tab_of(args)
        try:
            blks, err = _run_batch(
                raw_steps, tab_id=target_tid, stop_on_error=stop, auto_close=False, observe=args.get("observe"),
                output=str(args.get("output") or "compact"), settle=None if args.get("settle") is None else bool(args["settle"]),
                max_chars=int(_pick(args, "max_chars", "maxChars", default=DEFAULT_SPILL)),
                opened_hint=opened_tid if (opened_tid and not auto_close) else None,
            )
            if opened_tid and not auto_close:
                with _state_lock: current["id"] = opened_tid
            return blks, err
        finally:
            if auto_close and (opened_tid or target_tid): _close_quietly(opened_tid or target_tid)
    if name == "web_inspect":
        what = str(args.get("what") or args.get("mode") or "page").strip().lower()
        cap = int(_pick(args, "max_chars", "maxChars", default=DEFAULT_SPILL))
        inspect_map = {
            "tabs": lambda: (_tabs_context(), False),
            "page": lambda: (_read_page(args, force_diff=False, default_spill=cap), False),
            "diff": lambda: (_read_page(args, force_diff=True, default_spill=cap), False),
            "find": lambda: call_with_status("find", args),
            "text": lambda: (_get_page_text(args, force_mode="full", default_spill=cap), False),
            "reader": lambda: (_get_page_text(args, force_mode="reader", default_spill=cap), False),
            "console": lambda: ([text(_read_console(args, default_spill=cap)[0])], False),
            "network": lambda: ([text(_read_network(args, default_spill=cap)[0])], False),
            "audit": lambda: ([text(_audit(args, default_spill=cap))], False),
            "shot": lambda: (_shot(args, capture=False, action="shot", default_inline=True, default_spill=cap), False),
            "capture": lambda: (_shot(args, capture=True, action="capture", default_inline=True, default_spill=cap), False),
        }
        if what in inspect_map: return inspect_map[what]()
        raise Refused(f"web_inspect: unknown what “{what}”")
    if name == "web_eval":
        code = args.get("code")
        if not isinstance(code, str) or not code.strip(): raise Refused("web_eval requires non-empty 'code'")
        cap = int(_pick(args, "max_chars", "maxChars", default=DEFAULT_SPILL))
        if args.get("url"):
            ac = True if args.get("auto_close") is None else bool(args["auto_close"])
            return _browse_one(str(args["url"]), args, mode="js", keep_open=not ac, default_vp=False, default_spill=cap)[0], False
        return [text(_spill(said("a.js", ask(with_tab({"do": "a.js", "code": code}, args))), cap))], False
    if name == "web_tab":
        act = str(args.get("action") or "").strip().lower()
        direct = {"list": "tabs_context", "open": "tabs_create", "close": "tabs_close", "show": "tab_show", "resize": "resize_page"}
        if act in direct: return call_with_status(direct[act], args)
        if act == "dialog": return call_with_status("handle_dialog", {k: v for k, v in args.items() if k in ("tabId", "accept", "text")})
        if act == "upload": return call_with_status("upload_image" if args.get("imageId") else "upload_file", args)
        if act == "gif": return call_with_status("gif_creator", dict(args, action=args.get("gif_action") or "stop_recording"))
        raise Refused(f"web_tab: unknown action “{act}”")

    # Full 21-tool profile
    if name == "browse": return _browse(args, default_vp=False, default_spill=DEFAULT_SPILL)
    if name == "tabs_context": return _tabs_context(), False
    if name == "tabs_create":
        if not args.get("url"): raise Refused("tabs_create requires 'url'")
        a = _open_tab(str(args["url"]), private=bool(args.get("private")), mobile=bool(args.get("mobile")), show=bool(args.get("show")), width=args.get("width"), height=args.get("height"))
        if a.get("id"):
            with _state_lock: current["id"] = a["id"]
        return [text(said("a.open", a))], False
    if name == "tabs_close":
        tab = tab_of(args)
        if not tab: raise Refused("which tab? see tabs_context")
        a = ask({"do": "a.close", "id": tab})
        _snapshots.invalidate(tab)
        with _state_lock:
            if current["id"] == tab: current["id"] = None
        return [text(f"closed {a.get('closed', tab)}")], False
    if name == "resize_page":
        req = with_tab({"do": "a.resize", "width": _num(args["width"], "width", minimum=1.0), "height": _num(args["height"], "height", minimum=1.0), **({"mobile": bool(args["mobile"])} if args.get("mobile") is not None else {})}, args)
        a = ask(req)
        words = f"{a['width']}×{a['height']}" + (" as a phone" if a.get("mobile") else "") + (", reloaded with that user agent" if a.get("reloaded") else "")
        if a.get("page") and a["page"] != [a["width"], a["height"]]: words += f"; the page itself says {a['page'][0]}×{a['page'][1]}"
        return [text(words + (" — in the user's window, shown at that size" if a.get("front") else ""))], False
    if name == "tab_show": return [text(f"in front: {tab_line(ask(with_tab({'do': 'a.show'}, args)))}")], False
    if name == "navigate":
        url, wait_flag = str(args["url"]), True if args.get("wait") is None else bool(args["wait"])
        if not args.get("tabId") and not tab_of({}) and url not in _NAV_GO:
            a = ask({"do": "a.open", "url": url, **({"wait": False} if not wait_flag else {})})
        else:
            a = ask(with_tab({"do": "a.navigate", "url": url, "wait": wait_flag, **({"go": url} if url in _NAV_GO else {}), **({"seconds": _num(args["seconds"], "seconds", minimum=0.0)} if args.get("seconds") is not None else {})}, args))
        if a.get("id"):
            with _state_lock: current["id"] = a["id"]
        frame(args, "navigate " + url)
        return [text(said("a.navigate", a))], False
    if name == "read_page": return _read_page(args, default_vp=False, default_spill=DEFAULT_SPILL), False
    if name == "find": return [text(said("a.find", ask(with_tab({"do": "a.find", "query": str(args["query"]), **({"max": int(args["max"])} if args.get("max") else {})}, args))))], False
    if name == "get_page_text": return _get_page_text(args, default_spill=DEFAULT_SPILL), False
    if name == "form_input":
        if not any(args.get(k) is not None for k in ("ref", "selector", "match")) or "value" not in args:
            raise Refused("form_input requires 'value' and 'ref', 'selector', or 'match'")
        return [text(said("a.fill", ask(_apply_target(with_tab({"do": "a.fill", "value": args["value"]}, args), args))))], False
    if name == "wait_for":
        secs = _num(args.get("seconds", 10), "seconds", minimum=0.0)
        req = with_tab({"do": "a.wait", "seconds": secs, **{k: args[k] for k in ("selector", "text", "url") if args.get(k)}, **{k: True for k in ("idle", "gone") if args.get(k)}}, args)
        return [text(said("a.wait", ask(req, timeout=secs + 5 + PATIENCE)))], False
    if name == "javascript_tool":
        if not isinstance(args.get("code"), str): raise Refused("javascript_tool requires 'code'")
        return [text(_spill(said("a.js", ask(with_tab({"do": "a.js", "code": args["code"]}, args))), int(_pick(args, "max_chars", "maxChars", default=DEFAULT_SPILL))))], False
    if name == "read_console_messages": return [text(_read_console(args, default_spill=DEFAULT_SPILL)[0])], False
    if name == "read_network_requests": return [text(_read_network(args, default_spill=DEFAULT_SPILL)[0])], False
    if name in ("upload_file", "upload_image"):
        if name == "upload_file":
            if not any(args.get(k) is not None for k in ("ref", "selector", "match")):
                raise Refused("upload_file requires 'ref', 'selector', or 'match'")
            files, total = [], 0
            for p in args["paths"]:
                fp = os.path.expanduser(str(p))
                with open(fp, "rb") as f:
                    data = f.read()
                total += len(data)
                if total > 24_000_000:
                    raise Refused("more than 24 MB — upload fewer or smaller files")
                files.append({"name": os.path.basename(fp), "type": mimetypes.guess_type(fp)[0] or "", "data": base64.b64encode(data).decode()})
            unit = "file(s)"
        else:
            img_id = str(args.get("imageId") or "")
            with _state_lock:
                data_b64 = shots.get(img_id)
            if not data_b64:
                raise Refused(f"no screenshot {img_id} — take one with computer screenshot first")
            files, unit = [{"name": os.path.basename(args.get("filename") or "screenshot.jpg"), "type": "image/jpeg", "data": data_b64}], "image"
        req = _apply_target(with_tab({"do": "a.upload", "files": files}, args), args)
        if not any(k in req for k in ("ref", "selector", "match", "x", "norm")):
            raise Refused(f"{name} needs ref, selector, match, coordinate, or norm")
        a = ask(req)
        return [text(f"{a.get('files')} {unit} " + ("put in the field" if a.get("into") == "field" else "dropped"))], False
    if name == "handle_dialog":
        if "accept" in args or "text" in args:
            ask(with_tab({"do": "a.dialog", "accept": bool(args.get("accept", True)), **({"text": str(args["text"])} if args.get("text") is not None else {})}, args))
            return [text("the next dialog will be answered that way")], False
        a = ask(with_tab({"do": "a.dialogs"}, args))
        return [text("\n".join(f"{d.get('kind')}: {d.get('message')} — {'accepted' if d.get('accepted') else 'refused'}" for d in a.get("dialogs", [])) or "nothing was asked")], False
    if name == "gif_creator":
        act = args.get("action")
        if act in ("start_recording", "stop_recording", "clear"):
            with _state_lock:
                if act == "stop_recording":
                    recording["on"] = False
                    return [text(f"stopped with {len(recording['frames'])} frames")], False
                recording.update(on=(act == "start_recording"), frames=[])
            return [text("recording — take a screenshot now for the first frame" if act == "start_recording" else "frames discarded")], False
        if act != "export":
            raise Refused(f"unknown action {act}")
        with _state_lock:
            frames = list(recording["frames"])
        if not frames:
            raise Refused("no frames — start_recording, act, then export")
        a = ask({"do": "a.gif", "frames": frames, "options": args.get("options") or {}, "name": args.get("filename") or ""}, timeout=120)
        if args.get("coordinate"):
            x, y = _xy(args["coordinate"], "coordinate")
            with open(a["path"], "rb") as f:
                gif = base64.b64encode(f.read()).decode()
            ask(with_tab({"do": "a.upload", "x": x, "y": y, "files": [{"name": os.path.basename(a["path"]), "type": "image/gif", "data": gif}]}, args))
            return [text(f"{a['frames']} frames, {a['bytes'] // 1024} KB, dropped on the page — also at {a['path']}")], False
        return [text(f"{a['frames']} frames, {a['bytes'] // 1024} KB: {a['path']}")], False
    if name == "batch":
        stop_opt = _pick(args, "stop_on_error", "stopOnError")
        stop = (not bool(args["keepGoing"])) if (stop_opt is None and "keepGoing" in args) else (True if stop_opt is None else bool(stop_opt))
        ac = _pick(args, "auto_close", "autoClose")
        return _run_batch(
            args["steps"], tab_id=tab_of(args), stop_on_error=stop, auto_close=bool(ac) if ac is not None else None,
            observe=args.get("observe"), output=str(args.get("output") or "compact"),
            settle=None if args.get("settle") is None else bool(args["settle"]),
            max_chars=int(_pick(args, "max_chars", "maxChars", default=DEFAULT_SPILL)),
        )
    if name == "computer":
        act = args["action"]
        if act in ("screenshot", "zoom", "capture"):
            return _shot(args, capture=(act == "capture"), action=act, default_inline=True, default_spill=DEFAULT_SPILL), False
        if act == "wait":
            dur = min(30.0, _num(args.get("duration", 1), "duration", minimum=0.0))
            rid = getattr(_ctx, "req_id", None)
            with _inflight_lock:
                ev = _cancel_events.get(rid) if rid is not None else None
            if ev is not None and ev.wait(dur):
                raise Refused("request cancelled")
            if ev is None:
                time.sleep(dur)
            return [text("waited")], False
        req = _apply_target(with_tab({}, args), args)
        if act == "left_click_drag":
            req.update(do="a.drag", **({"toRef": args["to_ref"]} if args.get("to_ref") else {}), **({"toNorm": list(_xy(args["to_norm"], "to_norm"))} if args.get("to_norm") is not None else {}))
            if args.get("to_coordinate") is not None:
                req["toX"], req["toY"] = _xy(args["to_coordinate"], "to_coordinate")
            a = ask(req)
            s_pt, e_pt = spot(args, a), list(_xy(args["to_coordinate"], "to_coordinate")) if args.get("to_coordinate") is not None else None
            frame(args, "drag", drag=(s_pt + e_pt) if s_pt and e_pt else None)
            return [text(said("a.drag", a))], False
        if act in ("left_click", "double_click", "triple_click", "right_click", "hover"):
            verb = "a.hover" if act == "hover" else "a.click"
            req.update(do=verb, **({} if act == "hover" else {"button": act.split("_", 1)[0], **({"mods": args["modifiers"]} if args.get("modifiers") else {})}))
            a = ask(req)
            frame(args, act.replace("_", " "), click=spot(args, a))
            return [text(said(verb, a))], False
        if act == "type":
            txt = str(args.get("text", ""))
            a = ask(dict(req, do="a.type", text=txt, **({"keys": True} if args.get("keys") else {})))
            frame(args, "type “" + txt[:40] + "”")
            return [text(said("a.type", a))], False
        if act == "key":
            chords = str((args.get("keys") if isinstance(args.get("keys"), str) else None) or args.get("key") or args.get("text") or "")
            a = ask(dict(req, do="a.key", keys=chords, **({"repeat": int(args["repeat"])} if args.get("repeat") else {})))
            frame(args, "key " + chords)
            return [text(said("a.key", a))], False
        if act in ("scroll", "scroll_to"):
            req["do"] = "a.scroll"
            if act == "scroll":
                amt, d = _num(args.get("scroll_amount", 3), "scroll_amount") * 100, str(args.get("scroll_direction", "down"))
                req["dx"], req["dy"] = {"left": -amt, "right": amt}.get(d, 0), {"up": -amt, "down": amt}.get(d, 0)
            a = ask(req)
            frame(args, f"scroll {args.get('scroll_direction', '')}" if act == "scroll" else f"scroll to {args.get('ref', '')}")
            return [text(said("a.scroll", a))], False
        raise Refused(f"unknown action {act}")
    raise Refused(f"unknown tool {name}")


def call(name: str, args: Dict[str, Any]) -> List[Dict[str, Any]]:
    return call_with_status(name, args)[0]


# MARK: - Concurrent MCP over Stdio


def send(message: Any) -> None:
    line = json.dumps(message, ensure_ascii=False, separators=(",", ":")) + "\n"
    with _stdout_lock:
        sys.stdout.write(line)
        sys.stdout.flush()


def handle_request(message: Any) -> Optional[Dict[str, Any]]:
    if not isinstance(message, dict) or not isinstance(message.get("method"), str) or not message["method"]:
        return {"jsonrpc": "2.0", "id": message.get("id") if isinstance(message, dict) else None, "error": {"code": -32600, "message": "Invalid Request"}}
    method, mid = message["method"], message.get("id")
    if mid is None:
        if method == "notifications/cancelled" and isinstance(message.get("params"), dict) and "requestId" in message["params"]:
            _cancel(message["params"]["requestId"])
        return None
    try:
        if method == "initialize":
            params = message.get("params") or {}
            proto = params.get("protocolVersion", "2024-11-05") if isinstance(params, dict) else "2024-11-05"
            result: Dict[str, Any] = {"protocolVersion": proto, "capabilities": {"tools": {}}, "serverInfo": {"name": "search", "version": VERSION}, "instructions": INSTRUCTIONS}
        elif method == "tools/list":
            result = {"tools": TOOLS}
        elif method == "tools/call":
            params = message.get("params") or {}
            if not isinstance(params, dict):
                return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "Invalid params"}}
            _ctx.req_id = mid
            with _inflight_lock:
                _inflight.setdefault(mid, [])
                _cancel_events.setdefault(mid, threading.Event())
            try:
                if _is_cancelled(mid):
                    raise Refused("request cancelled")
                blocks, is_err = call_with_status(str(params.get("name") or ""), params.get("arguments") or {})
                result = {"content": blocks, **({"isError": True} if is_err else {})}
            except Refused as e:
                result = {"content": [text(f"Error: {e}")], "isError": True}
            except (socket.timeout, OSError) as e:
                result = {"content": [text(f"Error: Search didn't answer ({e})")], "isError": True}
            finally:
                _ctx.req_id = None
                with _inflight_lock:
                    _inflight.pop(mid, None)
                    _cancelled.discard(mid)
                    _cancel_events.pop(mid, None)
        elif method == "ping":
            result = {}
        else:
            return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"no method {method}"}}
        return {"jsonrpc": "2.0", "id": mid, "result": result}
    except Exception as e:
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": str(e)}}


def main(argv: Optional[Sequence[str]] = None) -> None:
    args = sys.argv[1:] if argv is None else list(argv)
    for i, tok in enumerate(args):
        if tok == "--profile" and i + 1 < len(args): configure_profile(args[i + 1]); break
        if tok.startswith("--profile="): configure_profile(tok.split("=", 1)[1]); break
    sys.stdin.reconfigure(encoding="utf-8")
    sys.stdout.reconfigure(encoding="utf-8")
    pool, pending = ThreadPoolExecutor(max_workers=MAX_WORKERS), []
    try:
        for line in sys.stdin:
            line = line.strip()
            if not line: continue
            if len(pending) > 32: pending = [f for f in pending if not f.done()]
            try: message = json.loads(line)
            except json.JSONDecodeError:
                send({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}})
                continue
            if isinstance(message, dict) and message.get("method") == "tools/call" and message.get("id") is not None:
                with _inflight_lock:
                    _inflight.setdefault(message["id"], [])
                    _cancel_events.setdefault(message["id"], threading.Event())
                pending.append(pool.submit(lambda m: (lambda r: send(r) if r is not None else None)(handle_request(m)), message))
            else:
                resp = handle_request(message)
                if resp is not None: send(resp)
    except (KeyboardInterrupt, BrokenPipeError):
        pass
    finally:
        live = [f for f in pending if not f.done()]
        if live:
            _, still = _wait_futures(live, timeout=max(0.1, SHUTDOWN_GRACE))
            if still:
                _cancel(None)
                _wait_futures(still, timeout=0.5)
        pool.shutdown(wait=False, cancel_futures=True)


if __name__ == "__main__":
    main()
