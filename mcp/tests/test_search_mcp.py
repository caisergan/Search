#!/usr/bin/env python3
"""Real-socket conformance & integration tests for mcp/search_mcp.py and ./bench."""

from __future__ import annotations

import base64, json, os, queue, re, shutil, socket, stat, subprocess, sys, tempfile, threading, time, unittest
from typing import Any, Dict, List, Optional

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
MCP_SCRIPT, BENCH_SCRIPT = os.path.join(REPO, "mcp", "search_mcp.py"), os.path.join(REPO, "bench")
SHOT_JPG_B64 = base64.b64encode(b"\xff\xd8\xff\xd9").decode("ascii")
CAP_IMG_B64 = base64.b64encode(b"\xff\xd8\xff\xe0CAP\xff\xd9").decode("ascii")


class _StubBenchServer:
    """Real AF_UNIX JSON-line stub implementing Search's bench.sock wire contract."""

    def __init__(self) -> None:
        self.tmpdir = tempfile.mkdtemp(dir="/tmp", prefix="smcp-")
        self.path = os.path.join(self.tmpdir, "bench.sock")
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(self.path)
        self.sock.listen(32)
        self.sock.settimeout(0.2)
        self.stop_ev, self.hang_entered, self.lock = threading.Event(), threading.Event(), threading.Lock()
        self.requests: List[Dict[str, Any]] = []
        self.tabs: Dict[str, Dict[str, Any]] = {}
        self.pages: Dict[str, str] = {}
        self.fail_read_urls: set = set()
        self.hang_verbs: Dict[str, float] = {}
        self.tab_seq, self.js_result, self.hold_after_reply = 0, {"answer": 42}, False
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self.stop_ev.set()
        try: self.sock.close()
        except OSError: pass
        self._thread.join(timeout=1.0)
        shutil.rmtree(self.tmpdir, ignore_errors=True)

    def _serve(self) -> None:
        while not self.stop_ev.is_set():
            try: conn, _ = self.sock.accept()
            except socket.timeout: continue
            except OSError: break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn: socket.socket) -> None:
        try:
            buf = bytearray()
            conn.settimeout(5.0)
            while b"\n" not in buf:
                chunk = conn.recv(65536)
                if not chunk: return
                buf.extend(chunk)
            req = json.loads(buf.split(b"\n", 1)[0].decode("utf-8"))
            with self.lock: self.requests.append(req)
            verb = req.get("do", "")
            if self.hang_verbs.get(verb, 0.0) > 0:
                self.hang_entered.set()
                self.stop_ev.wait(self.hang_verbs[verb])
                if self.stop_ev.is_set(): return
            conn.sendall((json.dumps(self._dispatch(verb, req)) + "\n").encode("utf-8"))
            if self.hold_after_reply: self.stop_ev.wait(1.5)
        except OSError:
            pass
        finally:
            try: conn.close()
            except OSError: pass

    def _dispatch(self, verb: str, req: Dict[str, Any]) -> Dict[str, Any]:
        with self.lock:
            if verb in ("a.tabs", "tabs"):
                return {"ok": True, "tabs": list(self.tabs.values()), "level": "Your tabs too", "yours": True}
            if verb == "a.open":
                self.tab_seq += 1
                tid = f"t{self.tab_seq}"
                self.tabs[tid] = {"id": tid, "url": req["url"], "title": f"Title {tid}", "bench": True, "shy": bool(req.get("private"))}
                return {"ok": True, "id": tid, "url": req["url"], "title": f"Title {tid}", "shy": bool(req.get("private"))}
            if verb == "a.close":
                self.tabs.pop(req.get("id"), None)
                return {"ok": True, "closed": req.get("id")}
            if verb == "a.resize":
                return {"ok": True, "width": int(req["width"]), "height": int(req["height"]), "mobile": bool(req.get("mobile"))}
            if verb == "a.read":
                tid = req.get("id")
                url = self.tabs.get(tid, {}).get("url", "https://front.test") if tid else "https://front.test"
                if url in self.fail_read_urls: return {"ok": False, "error": f"read failed for {url}"}
                key = f"{tid or 'front'}|{req.get('filter', 'interactive')}|{req.get('selector', '')}|{bool(req.get('viewportOnly'))}"
                return {"ok": True, "page": self.pages.get(key) or self.pages.get(url) or f"[r1] link Home ({key})", "title": "Page", "url": url, "tab": tid or "user_front"}
            if verb == "a.text":
                tid = req.get("id")
                url = self.tabs.get(tid, {}).get("url", "https://ex.test")
                return {"ok": True, "text": f"{req.get('mode', 'full')} text for {url}", "title": "Doc", "url": url, "tab": tid or "front"}
            if verb == "a.find": return {"ok": True, "found": [f"[r1] button {req.get('query')}"]}
            if verb == "a.shot":  # impl-swift-engine & baseline: "jpeg" + "density"
                return {"ok": True, "jpeg": SHOT_JPG_B64, "density": req.get("scale", 0.5), "tab": req.get("id") or "front"}
            if verb == "a.capture":  # impl-swift-engine: "image" + "scale" + "page"
                return {"ok": True, "image": CAP_IMG_B64, "mediaType": "image/jpeg", "scale": req.get("scale", 0.5), "page": "[r1] button CaptureBtn", "title": "Cap", "url": "https://cap.test", "tab": req.get("id") or "front"}
            if verb == "a.console": return {"ok": True, "messages": [{"level": "error", "text": "TypeError: boom"}, {"level": "log", "text": "info"}]}
            if verb == "a.network": return {"ok": True, "requests": [{"status": 500, "method": "GET", "type": "fetch", "ms": 42, "url": "https://api.test/fail"}, {"status": 200, "method": "GET", "type": "doc", "ms": 10, "url": "https://api.test/ok"}]}
            if verb == "a.js": return {"ok": True, "value": self.js_result}
            if verb == "a.batch": return self._batch(req)
            return {"ok": True, "dialogs": [], "id": req.get("id"), "url": req.get("url", "https://ex.test"), "title": "Nav"}

    def _batch(self, req: Dict[str, Any]) -> Dict[str, Any]:
        cur, res, stopped = req.get("id"), [], None
        for idx, st in enumerate(req.get("steps") or []):
            sv = st.get("do", "")
            if sv == "a.open":
                self.tab_seq += 1
                cur = f"t{self.tab_seq}"
                self.tabs[cur] = {"id": cur, "url": st["url"], "title": "BatchTab", "bench": True}
                res.append({"ok": True, "id": cur, "url": st["url"], "title": "BatchTab"})
            elif sv == "a.shot": res.append({"ok": True, "jpeg": SHOT_JPG_B64, "density": 0.5, "tab": cur})
            elif sv == "a.capture": res.append({"ok": True, "image": CAP_IMG_B64, "mediaType": "image/jpeg", "scale": 0.5, "page": "[r1] cap"})
            elif st.get("match") == "FAIL_ME":
                if st.get("optional"): res.append({"ok": True, "skipped": True})
                else:
                    res.append({"ok": False, "error": "element not found"})
                    if not req.get("keepGoing"):
                        stopped = {"step": idx, "error": "element not found"}
                        break
            else: res.append({"ok": True, "tab": cur})
        out: Dict[str, Any] = {"ok": stopped is None, "steps": res, "tab": cur, **({"stopped": stopped} if stopped is not None else {})}
        if req.get("observe") and stopped is None:
            obs = req["observe"]
            out["observation"] = {"image": CAP_IMG_B64, "mediaType": "image/jpeg", "scale": 0.5, "page": "[r9] cap obs"} if obs == "capture" else {"page": f"[r9] observed ({obs}) on {cur}", "url": "https://obs.test"}
        if req.get("autoClose") and cur: self.tabs.pop(cur, None)
        return out


class _McpProc:
    """Drives mcp/search_mcp.py over real stdin/stdout pipes."""

    def __init__(self, sock_path: str, *args: str, env_extra: Optional[Dict[str, str]] = None) -> None:
        env = {k: v for k, v in os.environ.items() if k not in ("SEARCH_MCP_PROFILE", "SEARCH_MCP_FROM")}
        env.update(SEARCH_SOCKET=sock_path, **(env_extra or {}))
        self.proc = subprocess.Popen([sys.executable, MCP_SCRIPT, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self._q: "queue.Queue[Optional[Dict[str, Any]]]" = queue.Queue()
        self._seq = 0
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self) -> None:
        assert self.proc.stdout is not None
        for raw in self.proc.stdout:
            if raw.strip(): self._q.put(json.loads(raw.decode("utf-8")))
        self._q.put(None)

    def send(self, msg: Dict[str, Any]) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write((json.dumps(msg) + "\n").encode("utf-8"))
        self.proc.stdin.flush()

    def rpc(self, method: str, params: Optional[Dict[str, Any]] = None, timeout: float = 5.0) -> Dict[str, Any]:
        self._seq += 1
        mid, deadline = self._seq, time.monotonic() + timeout
        self.send({"jsonrpc": "2.0", "id": mid, "method": method, "params": params or {}})
        while True:
            item = self._q.get(timeout=max(0.01, deadline - time.monotonic()))
            if item is None: raise EOFError("MCP server exited unexpectedly")
            if item.get("id") == mid: return item

    def call(self, name: str, arguments: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        return self.rpc("tools/call", {"name": name, "arguments": arguments or {}})["result"]

    def close(self) -> int:
        if self.proc.stdin:
            try: self.proc.stdin.close()
            except OSError: pass
        try: rc = self.proc.wait(timeout=3.0)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            rc = self.proc.wait()
        for p in (self.proc.stdout, self.proc.stderr):
            if p: p.close()
        return rc


def _validate_schema(node: Any, path: str, *, allow_empty_props: bool = False) -> None:
    assert isinstance(node, dict) and node, f"{path}: empty schema"
    typ = node.get("type")
    assert typ in ("string", "number", "integer", "boolean", "array", "object"), f"{path}: bad type {typ!r}"
    if typ == "object":
        props = node.get("properties")
        assert isinstance(props, dict) and (allow_empty_props or props), f"{path}: missing properties"
        for k, v in props.items(): _validate_schema(v, f"{path}.{k}")
    elif typ == "array":
        assert "items" in node, f"{path}: array missing items"
        _validate_schema(node["items"], f"{path}[]")


class SearchMcpTests(unittest.TestCase):
    def setUp(self) -> None:
        self.stub = _StubBenchServer()

    def tearDown(self) -> None:
        self.stub.close()

    def test_strict_schemas_budgets_and_no_pycache(self) -> None:
        pycache = os.path.join(REPO, "mcp", "__pycache__")
        shutil.rmtree(pycache, ignore_errors=True)
        for profile, count, budget in (("full", 21, 15_000), ("gemini", 5, 6_000)):
            cli = _McpProc(self.stub.path, "--profile", profile)
            try:
                cli.rpc("initialize", {"protocolVersion": "2024-11-05"})
                tools = cli.rpc("tools/list")["result"]["tools"]
                self.assertEqual(len(tools), count)
                self.assertLessEqual(len(json.dumps(tools)), budget)
                for t in tools:
                    ann = t.get("annotations") or {}
                    self.assertIsInstance(ann.get("readOnlyHint"), bool)
                    self.assertIsInstance(ann.get("destructiveHint"), bool)
                    _validate_schema(t["inputSchema"], t["name"], allow_empty_props=(t["name"] == "tabs_context"))
            finally:
                self.assertEqual(cli.close(), 0)
        self.assertFalse(os.path.exists(pycache))

    def test_from_attribution(self) -> None:
        for profile, expected in (("full", "claude"), ("gemini", "gemini")):
            cli = _McpProc(self.stub.path, "--profile", profile)
            try:
                cli.call("tabs_context" if profile == "full" else "web_inspect", {} if profile == "full" else {"what": "tabs"})
                self.assertEqual(self.stub.requests[-1]["from"], expected)
            finally:
                cli.close()

    def test_read_page_no_hijack_and_diff_isolation(self) -> None:
        cli = _McpProc(self.stub.path, "--profile", "full")
        try:
            cli.call("read_page", {})
            cli.call("find", {"query": "Submit"})
            self.assertNotIn("id", self.stub.requests[-1])
            self.stub.pages["t1|interactive||False"] = "[r1] link A\n[r2] btn B"
            self.stub.pages["t1|interactive|#main|True"] = "[r5] btn Main"
            self.assertIn("[r1] link A", cli.call("read_page", {"tabId": "t1", "diff": True})["content"][0]["text"])
            self.assertIn("[r5] btn Main", cli.call("read_page", {"tabId": "t1", "selector": "#main", "viewport_only": True, "diff": True})["content"][0]["text"])
            self.assertIn("unchanged: 2", cli.call("read_page", {"tabId": "t1", "diff": True})["content"][0]["text"])
            self.stub.pages["t1|interactive||False"] = "[r1] link A\n[r3] btn C"
            delta = cli.call("read_page", {"tabId": "t1", "diff": True})["content"][0]["text"]
            self.assertIn("- [r2] btn B", delta)
            self.assertIn("+ [r3] btn C", delta)
        finally:
            cli.close()

    def test_batch_errors_optional_and_last_preserves_image_and_tab(self) -> None:
        cli = _McpProc(self.stub.path, "--profile", "full")
        try:
            err = cli.call("batch", {"steps": [{"do": "click", "match": "FAIL_ME"}]})
            self.assertTrue(err.get("isError"))
            self.assertIn("stopped at step 1", err["content"][0]["text"])

            opt = cli.call("batch", {"steps": [{"do": "click", "match": "FAIL_ME", "optional": True}, {"do": "sleep", "ms": 1}]})
            self.assertFalse(opt.get("isError", False))
            self.assertIn("skipped (optional)", opt["content"][0]["text"])

            res = cli.call("batch", {"steps": [{"do": "open", "url": "https://img.test"}, {"do": "shot"}], "output": "last"})
            self.assertFalse(res.get("isError", False))
            img = next(b for b in res["content"] if b["type"] == "image")
            txt = next(b["text"] for b in res["content"] if b["type"] == "text")
            self.assertEqual(img["data"], SHOT_JPG_B64)
            self.assertIn("tabId: t", txt)
            self.assertIn("scale=0.5", txt)
        finally:
            cli.close()

    def test_shot_jpeg_and_capture_image_wire_contract(self) -> None:
        cli = _McpProc(self.stub.path, "--profile", "full")
        try:
            shot = cli.call("computer", {"action": "screenshot"})
            self.assertEqual(shot["content"][0]["data"], SHOT_JPG_B64)
            self.assertIn("scale=0.5", shot["content"][1]["text"])
            cap = cli.call("computer", {"action": "capture"})
            self.assertEqual(cap["content"][0]["data"], CAP_IMG_B64)
            self.assertIn("[r1] button CaptureBtn", cap["content"][1]["text"])
            b_shot = cli.call("browse", {"url": "https://s.test", "mode": "shot"})
            self.assertEqual(b_shot["content"][0]["data"], SHOT_JPG_B64)
            b_cap = cli.call("browse", {"url": "https://c.test", "mode": "capture"})
            self.assertEqual(b_cap["content"][0]["data"], CAP_IMG_B64)
            self.assertEqual(len(self.stub.tabs), 0)
        finally:
            cli.close()

    def test_gemini_compound_tools_and_guaranteed_cleanup(self) -> None:
        self.stub.fail_read_urls.add("https://bad.test")
        cli = _McpProc(self.stub.path, "--profile", "gemini")
        try:
            self.assertIn("reader text for https://ok.test", cli.call("web_browse", {"url": "https://ok.test", "mode": "reader"})["content"][0]["text"])
            self.assertEqual(len(self.stub.tabs), 0)

            par = cli.call("web_browse", {"urls": ["https://ok.test", "https://bad.test"], "mode": "read"})["content"][0]["text"]
            self.assertIn("Error: read failed for https://bad.test", par)
            self.assertEqual(len(self.stub.tabs), 0)

            ok_run = cli.call("web_run", {"url": "https://run.test", "steps": [{"do": "click", "match": "Go"}], "observe": "capture"})
            self.assertFalse(ok_run.get("isError", False))
            self.assertEqual(ok_run["content"][0]["data"], CAP_IMG_B64)
            self.assertEqual(len(self.stub.tabs), 0)

            fail_run = cli.call("web_run", {"url": "https://fail.test", "steps": [{"do": "click", "match": "FAIL_ME"}]})
            self.assertTrue(fail_run.get("isError"))
            self.assertEqual(len(self.stub.tabs), 0)

            cli.call("web_tab", {"action": "open", "url": "https://insp.test"})
            self.stub.pages["https://insp.test"] = "[r1] btn A"
            cli.call("web_inspect", {"what": "diff"})
            self.stub.pages["https://insp.test"] = "[r1] btn A\n[r2] btn B"
            self.assertIn("+ [r2] btn B", cli.call("web_inspect", {"what": "diff"})["content"][0]["text"])

            audit = cli.call("web_inspect", {"what": "audit"})["content"][0]["text"]
            self.assertIn("Console errors (1)", audit)
            self.assertIn("Failed requests (1)", audit)
            self.assertEqual(cli.call("web_inspect", {"what": "shot"})["content"][0]["data"], SHOT_JPG_B64)
            cap = cli.call("web_inspect", {"what": "capture"})
            self.assertEqual(cap["content"][0]["data"], CAP_IMG_B64)
            self.assertIn("[r1] button CaptureBtn", cap["content"][1]["text"])

            self.assertIn("42", cli.call("web_eval", {"url": "https://eval.test", "code": "1+1"})["content"][0]["text"])
            self.assertIn("390×844 as a phone", cli.call("web_tab", {"action": "resize", "width": 390, "height": 844, "mobile": True})["content"][0]["text"])
            cli.call("web_tab", {"action": "close"})
            self.assertEqual(len(self.stub.tabs), 0)
        finally:
            cli.close()

    def test_notifications_cancelled_aborts_inflight(self) -> None:
        self.stub.hang_verbs["a.wait"] = 10.0
        cli = _McpProc(self.stub.path, "--profile", "full")
        try:
            cli.rpc("ping")
            cli.send({"jsonrpc": "2.0", "id": 77, "method": "tools/call", "params": {"name": "wait_for", "arguments": {"seconds": 10}}})
            self.assertTrue(self.stub.hang_entered.wait(2.0))
            t0 = time.monotonic()
            cli.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 77}})
            resp = cli._q.get(timeout=1.5)
            elapsed = time.monotonic() - t0
            self.assertEqual(resp["id"], 77)
            self.assertTrue(resp["result"].get("isError"))
            self.assertIn("cancelled", resp["result"]["content"][0]["text"].lower())
            self.assertLess(elapsed, 0.5)
        finally:
            cli.close()

    def test_stdin_eof_exits_cleanly_with_hung_call(self) -> None:
        self.stub.hang_verbs["a.wait"] = 10.0
        cli = _McpProc(self.stub.path, "--profile", "full")
        cli.rpc("ping")
        cli.send({"jsonrpc": "2.0", "id": 88, "method": "tools/call", "params": {"name": "wait_for", "arguments": {"seconds": 10}}})
        self.assertTrue(self.stub.hang_entered.wait(2.0))
        t0 = time.monotonic()
        self.assertEqual(cli.close(), 0)
        self.assertLess(time.monotonic() - t0, 2.0)

    def test_auto_spill_24kb_private_0600(self) -> None:
        big = "line-payload-0123456789\n" * 1300  # ~31.2 KB > 24 KB
        self.stub.js_result = big
        spill_tmp = tempfile.mkdtemp(dir="/tmp", prefix="smcp-spill-")
        cli = _McpProc(self.stub.path, "--profile", "gemini", env_extra={"TMPDIR": spill_tmp})
        try:
            txt = cli.call("web_eval", {"code": "big()"})["content"][0]["text"]
            m = re.search(r"\[output spilled to ([^\s—]+)", txt)
            self.assertIsNotNone(m, txt)
            path = m.group(1)
            self.assertIn("--- head ---", txt)
            self.assertIn("--- tail ---", txt)
            self.assertTrue(path.startswith(os.path.join(spill_tmp, f"search-mcp-{os.getuid()}")))
            self.assertEqual(stat.S_IMODE(os.lstat(os.path.dirname(path)).st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(os.lstat(path).st_mode), 0o600)
            with open(path, "r", encoding="utf-8") as f:
                self.assertEqual(f.read(), big)
        finally:
            cli.close()
            shutil.rmtree(spill_tmp, ignore_errors=True)

    def test_bench_socket_override_and_newline_break(self) -> None:
        self.stub.hold_after_reply = True
        t0 = time.monotonic()
        out = subprocess.run([sys.executable, BENCH_SCRIPT, "tabs"], env=dict(os.environ, SEARCH_SOCKET=self.stub.path, SEARCH_BENCH_TIMEOUT="5"), capture_output=True, text=True, timeout=5)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertLess(time.monotonic() - t0, 0.8)


if __name__ == "__main__":
    unittest.main()
