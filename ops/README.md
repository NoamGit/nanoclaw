# ops/ — running NanoClaw on a host

`baz` is the single entry point (symlink it into your PATH: `ln -s $PWD/baz ~/bin/baz`).

| Command | Does |
|---|---|
| `baz start` / `baz down` | restart / stop NanoClaw (`start-nanoclaw.sh`, `nanoclaw.pid`) |
| `baz recover [--check\|--ensure]` | full recovery after a power cut or reboot (`recover-after-shutdown.sh`) |
| `baz backup [--dry-run]` | verified backup of `groups/`, all SQLite DBs (WAL-safe), Claude transcripts, `container/`, uncommitted patch |
| `baz cleanup [status\|daily\|weekly\|watchdog] [--dry-run]` | Docker/npm/pnpm/uv cache hygiene, log rotation, disk watchdog + Telegram alert |
| `baz watch [--dry-run]` | detects "up but can't answer": Anthropic 401s at the OneCLI gateway, or messages stuck in `processing` >25 min; Telegram alert on failure, repeat every 6h, "recovered" message on clearing |
| `baz status` / `baz health` / `baz logs [-e]` / `baz wiring` | state, Gmail/Calendar/Drive check, logs, MCP wiring preview |

## Safety rules
- Cleanup never touches `data/`, `groups/`, Docker volumes or bind mounts, and never runs `docker image prune -a` or `volume prune`.
- Routine cleanup refuses to run without a verified backup from the last 36h.
- Credentials are never backed up: `data/env`, `~/.gmail-mcp`, the OneCLI vault.

## Config
Scripts derive paths from their own location; override via env or `~/.config/nanoclaw/ops.env`
(see `ops.env.example`, `alert.env.example`, `crontab.example`).
