---
name: gemini-in-search
description: >
  Drive the Search macOS browser fast from Gemini or Antigravity using the
  5-tool `search` MCP (`--profile gemini`): `web_browse`, `web_run`,
  `web_inspect`, `web_eval`, and `web_tab`. Use whenever asked to browse,
  read pages, fill forms, audit localhost apps, scrape URLs, or visually
  inspect web UIs in Search.
metadata:
  short-description: Fast browser automation in Search (5-tool MCP)
---

# Gemini in Search — 5-Tool MCP Playbook

Search exposes 5 compound MCP tools (`--profile gemini`, `<= 6 KB` schema,
`from="gemini"`) over its local `AF_UNIX` socket. Complete almost every task
in **1–2 tool calls**.

## Tool Picker

| Goal | Tool | Key Options |
|---|---|---|
| Read / audit / capture 1 or up to 12 URLs | `web_browse` | `url` or `urls: [...]`, `mode: "reader"\|"read"\|"audit"\|"capture"\|"shot"\|"text"\|"js"`, `wait`, `selector`, `viewport_only`, `keep_open` |
| Multi-step UI flow (click, fill, submit, wait) | `web_run` | optional `url`, `steps: [...]`, `observe: "diff"\|"viewport"\|"read"\|"capture"\|"audit"`, `auto_close` (default `true` with `url`), `output: "compact"\|"last"\|"all"` |
| Inspect current/existing tab (read-only) | `web_inspect` | `what: "tabs"\|"page"\|"diff"\|"find"\|"text"\|"reader"\|"console"\|"network"\|"audit"\|"shot"\|"capture"` |
| Bulk DOM extraction or page-world async JS | `web_eval` | `code` (top-level `await`), optional `url` + `auto_close` |
| Open, close, focus, resize, dialog, upload, GIF | `web_tab` | `action: "list"\|"open"\|"close"\|"show"\|"resize"\|"dialog"\|"upload"\|"gif"` |

## Minimum-Call Rules

1. **Read in 1 call:** Use `web_browse(url, mode="reader"|"read"|"audit")`. For multiple URLs, pass `urls: [...]` (parallel up to 12, auto-closes every tab even on error).
2. **Act in 1 call:** Bundle the whole flow into ONE `web_run` with semantic `match`/`role`, `optional: true` on dismissible banners, and fused `observe` (`"diff"`, `"viewport"`, `"capture"`, or `"audit"`).
3. **Visual grounding in 1 call:** Use `web_inspect(what="capture")` for an atomic Set-of-Mark `[rN]` screenshot + DOM refs. Target elements by `ref`, semantic `match`, CSS `selector`, or normalized `norm: [nx, ny]` (`0..1000`).
4. **Oversized output auto-spills:** Text `> 24 KB` spills atomically (`0600`) to `$TMPDIR/search-mcp-<uid>/` with a head+tail preview — read slices from the spilled file instead of re-fetching.

## Recipes

```json
// 1-call multi-URL reader fetch (auto-closes all tabs)
web_browse({"urls": ["https://a.example", "https://b.example"], "mode": "reader"})

// 1-call form flow + diff observation + guaranteed tab cleanup
web_run({
  "url": "http://localhost:3000",
  "observe": "diff",
  "auto_close": true,
  "steps": [
    {"do": "click", "match": "Accept", "optional": true},
    {"do": "fill", "match": "Email", "value": "ada@example.com"},
    {"do": "click", "match": "Sign in", "role": "button"},
    {"do": "wait", "text": "Dashboard"}
  ]
})

// 1-call health audit or Set-of-Mark visual capture on an open tab
web_inspect({"what": "audit"})
web_inspect({"what": "capture", "annotate": true, "scale": 0.5})
```

## Avoid

- Do **not** ping-pong `web_inspect` → single click → `web_inspect` across turns; fuse steps into `web_run`.
- Do **not** guess `rN` refs on an unread page when `match` + `role` works on the first shot.
- Do **not** leave temporary tabs open; keep `auto_close: true` or close via `web_tab(action="close")`.
- Do **not** poll in a loop; use `{"do": "wait", "selector"|"text"|"url"|"gone"|"idle": ...}` inside `web_run`.
