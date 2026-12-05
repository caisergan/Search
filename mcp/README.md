# Search MCP Server (Claude, Gemini & Antigravity)

`mcp/search_mcp.py` is a single self-contained Python 3.9+ stdlib-only MCP server
that lets Claude Code, Gemini, and Antigravity drive the Search macOS browser over
its local `AF_UNIX` bench socket (`Sources/Search/Bench.swift` & `Agent.swift`).

## Set it up

In Search, turn on Settings › General › **Let Claude use Search** and pick an
[access level](#access-levels). The setting persists across launches.

### Gemini / Antigravity (`--profile gemini`, 5 compound tools)

Use `--profile gemini` (or `SEARCH_MCP_PROFILE=gemini`) for a compact, strictly
typed 5-tool schema (`<= 6 KB`, `from="gemini"`).

**Antigravity** (`mcp_config.json`):

```json
{
  "mcpServers": {
    "search": {
      "command": "python3",
      "args": ["/Applications/Search.app/Contents/Resources/search_mcp.py", "--profile", "gemini"]
    }
  }
}
```

**Gemini CLI:**

```sh
gemini mcp add --scope user search python3 /Applications/Search.app/Contents/Resources/search_mcp.py -- --profile gemini
```

### Claude Code (`--profile full`, default, 21 tools)

Settings › General › **Connect Claude Code** configures this automatically, or by hand:

```sh
claude mcp add --scope user search -- python3 /Applications/Search.app/Contents/Resources/search_mcp.py
```

From a checkout, `mcp/search_mcp.py` works identically. Useful environment overrides:

- `SEARCH_MCP_PROFILE`: `full` (default) or `gemini` (`--profile` CLI flag overrides).
- `SEARCH_MCP_FROM`: client attribution tag (defaults to `gemini` in `gemini` profile, else `claude`).
- `SEARCH_WORLD`: target a `SEARCH_PROBE` test world (e.g. `SEARCH_WORLD=test`).
- `SEARCH_SOCKET`: override the `AF_UNIX` socket path directly.

## Profiles & tools

### `--profile gemini` (5 compound tools)

| Tool | What it does |
|---|---|
| `web_browse` | Open 1 `url` or up to 12 `urls` in parallel, optional `wait`, extract (`interactive\|read\|all\|text\|reader\|shot\|capture\|audit\|js`), and auto-close unless `keep_open: true` |
| `web_run` | Run multi-step flows in 1 call (optional `url` auto-opens and auto-closes in `finally`). Supports `match`/`role`/`nth`/`exact`/`wait_ms`, `selector`, `ref`, `norm` (`0..1000`), `optional`, `settle`, `observe` (`none\|read\|viewport\|diff\|text\|reader\|shot\|capture\|audit`), and `output` (`compact\|last\|all`) |
| `web_inspect` | Read-only (`readOnlyHint: true`) page inspector: `what` in `tabs\|page\|diff\|find\|text\|reader\|console\|network\|audit\|shot\|capture` |
| `web_eval` | Run page-world JS (top-level `await`), optionally against a one-shot `url` with `auto_close: true` |
| `web_tab` | Tab and browser lifecycle: `action` in `list\|open\|close\|show\|resize\|dialog\|upload\|gif` |

### `--profile full` (21 tools, default)

Includes all 20 baseline tools plus compound `browse`:

| Tool | What it does |
|---|---|
| `browse` | One-shot or parallel (`urls` up to 12) open + wait + extract (`interactive\|read\|all\|text\|reader\|shot\|capture\|audit\|js`) + guaranteed auto-close |
| `tabs_context` | Lists accessible tabs: the agent's own, and yours if allowed |
| `tabs_create`, `tabs_close`, `tab_show` | Open an agent tab (`mobile`, `private`, custom size), close it, or bring it to the front |
| `navigate` | Go to a URL or `back`, `forward`, `reload`, `hard`, `empty`; supports `wait: false` |
| `resize_page` | Resize an agent tab (e.g. `390×844` with `mobile: true` for iPhone UA and layout) |
| `read_page` | Interactive or `all` elements with stable refs (`r12`, `f1.r4`). Supports `selector`, `ref`, `depth`, `viewport_only`, `coords`, `compact`, and `diff: true` (isolated per `(tab, filter, selector, viewport_only)`) |
| `find` | Find elements by text, label, placeholder, role, id, or name |
| `get_page_text` | Extract page text (`mode: "full"` or `"reader"`), or under one `ref` |
| `computer` | Real NSEvent mouse/keyboard/scroll plus `screenshot` (default `scale=0.5`, `annotate`, `max_dim`, `region_norm`), `capture` (Set-of-Mark `[rN]` shot + DOM), `zoom`, and `wait`. Supports `ref`, `selector`, `match`, `role`, `nth`, `exact`, `wait_ms`, `coordinate`, `norm`, `to_norm`, `settle` |
| `form_input` | Set a text field, `<select>`, checkbox, or radio by `ref`, `selector`, or `match` |
| `upload_file`, `upload_image` | Upload local Mac files (`<= 24 MB`) or a prior `imageId` screenshot |
| `gif_creator` | Record browser actions as an animated GIF (`start_recording\|stop_recording\|export\|clear`) |
| `wait_for` | Wait for `selector`, `text`, `gone: true`, `url` substring, or `idle: true` |
| `handle_dialog` | Pre-configure alert/confirm/prompt/login answers or list recent dialogs |
| `javascript_tool` | Run JS in the page's own world (top-level `await`) |
| `read_console_messages` | Console output, uncaught errors, failed resources, and CSP blocks |
| `read_network_requests` | Document, asset, fetch, and XHR timings, statuses, and failures |
| `batch` | Run multiple steps in 1 call (`open`, `close`, `navigate`, `wait`, `sleep`, `read`, `find`, `text`, `js`, `click`, `hover`, `type`, `fill`, `key`, `scroll`, `drag`, `shot`, `capture`, etc.) with `optional`, `settle`, `auto_close`, `observe`, `output` (`all\|last\|compact`), image/tabId preservation, and MCP `isError` on stopped failure |

## Runtime features

- **Strict Gemini JSON Schemas & MCP annotations:** Every property, array item, and nested object has an explicit type; zero `{}` schemas; `readOnlyHint` and `destructiveHint` on all tools.
- **Concurrent dispatch & instant cancellation:** Executes `tools/call` on a `ThreadPoolExecutor(max_workers=8)` and handles `notifications/cancelled` immediately on the reader thread by shutting down and closing in-flight sockets. Bounded drain on stdin EOF prevents hung subprocesses.
- **24 KB auto-spill:** Text outputs exceeding `max_chars` (default `24,000`) spill atomically (`0600`) inside `$TMPDIR/search-mcp-<uid>/` (`0700`) with a head/tail preview and file path.
- **Bundle-safe:** Sets `sys.dont_write_bytecode = True` so running from inside a signed `Search.app/Contents/Resources/` never creates `.pyc` files.

## Testing

```sh
# Headless real-socket conformance suite (Python 3.9+ compatible)
python3 -m unittest discover -s mcp/tests -p "test_*.py" -v
/usr/bin/python3 -m unittest discover -s mcp/tests -p "test_*.py" -v

# Live E2E access-level suite against a built Search.app bundle
python3 mcp/tests/access.py build/Search.app
```

## Access levels

One setting, **Let Claude use Search**, controls reach:

| Level | Agent's own tabs | Your tabs | Clipboard |
|---|---|---|---|
| **Off** | Socket closed (for `./bench` too) | — | — |
| **Its own tabs** | Isolated cookie store, no extensions | Not visible | No |
| **Signed in as you** | Shares your cookies and sign-ins | Not visible | No |
| **Your tabs too** | As above | Accessible (read, click, type, show) | ⌘C, ⌘X, ⌘V |

## Safety

- Agents reach only web pages — never your private tabs, extension pages, or `file:` URLs.
- Below *Your tabs too*, your tabs are off-limits at both MCP and socket level.
- Keys sent by agents never trigger Search window shortcuts (`⌘W`, `⌘Q`).
- `javascript_tool` / `web_eval` run in the page's own world only, never Search's.
- Keep "Let Claude use Search" off when not driving Search.
