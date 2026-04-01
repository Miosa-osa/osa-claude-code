# OSA Claude Code

An open-source AI coding agent built in Elixir. Designed from the ground up on the BEAM for concurrency, fault tolerance, and extensibility — drawing from the best practices of modern coding agents like Claude Code, Codex, and the open-source community around them.

## Quick Start

```bash
git clone https://github.com/Miosa-osa/osa-claude-code.git
cd osa-claude-code
export ANTHROPIC_API_KEY=sk-ant-...
mix deps.get && mix compile
mix run --no-halt
```

### One-shot mode

```bash
mix run -e 'ClaudeCode.query("explain this codebase")'
```

### Standalone binary

```bash
mix escript.build
./claude_code
```

### Requirements

- Elixir 1.17+
- Erlang/OTP 26+

## Features

- **40 tools** — file read/write/edit, bash, glob, grep, web fetch/search, agents, MCP, LSP, notebooks, tasks, worktrees, and more
- **101 commands** — slash commands for compaction, config, diagnostics, memory, permissions, and everything else
- **6 API providers** — Anthropic, OpenAI, AWS Bedrock, Google Vertex, OpenRouter, Ollama
- **Multi-agent** — spawn sub-agents as supervised BEAM processes that auto-recover from crashes
- **MCP support** — full Model Context Protocol server and client
- **Privacy gateway** — optional reverse proxy that strips identity, suppresses telemetry, and centralizes auth
- **Native CCH signing** — pure Elixir xxHash64 implementation, no compiled binaries
- **88 feature flags** — runtime-configurable via ETS
- **Terminal UI** — Elm-architecture TUI via [term_ui](https://github.com/pcharbon70/term_ui)

## Providers

```bash
# Anthropic (default)
export ANTHROPIC_API_KEY=sk-ant-...

# OpenAI
export OPENAI_API_KEY=sk-...
export CLAUDE_CODE_USE_OPENAI=1

# AWS Bedrock
export CLAUDE_CODE_USE_BEDROCK=1
export AWS_REGION=us-east-1

# Google Vertex
export CLAUDE_CODE_USE_VERTEX=1

# OpenRouter
export OPENROUTER_API_KEY=...
export CLAUDE_CODE_USE_OPENROUTER=1

# Ollama (local models)
export CLAUDE_CODE_USE_OLLAMA=1
```

## CCH Signing

For subscription users who want full access (fast mode, etc.) without a separate API key:

```elixir
# config/config.exs
config :claude_code, :signature, mode: :native
```

Uses the [reverse-engineered](https://a10k.co/b/reverse-engineering-claude-code-cch.html) xxHash64 algorithm. Pure Elixir, no Zig binary or proxy needed. If you have a direct API key, you don't need this.

## Privacy Gateway

Optional built-in reverse proxy between you and the API:

```elixir
config :claude_code, :privacy_gateway,
  enabled: true,
  port: 8888,
  upstream: "https://api.anthropic.com"
```

- Strips device IDs, emails, local paths from requests
- Suppresses telemetry by default
- Centralizes OAuth across devices
- `/_health` and `/_verify` admin endpoints

## Fixes Over Upstream

Includes fixes from the open-source community not yet in upstream implementations:

- **Session cache fix** — preserves `deferred_tools_delta` attachments on session save so tools don't silently disappear on resume ([#2638](https://github.com/anthropics/claude-code/issues/2638))
- **Structured output retry cap** — prevents infinite retry loops when structured output enforcement fails. Set `MAX_STRUCTURED_OUTPUT_RETRIES=3` for tighter control (default: 5)
- **Earlier auto-compact** — `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=75` triggers context compaction before overflow

## Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for the full breakdown.

```
lib/claude_code/
  application.ex        OTP supervision tree
  cli.ex                Entry point
  session.ex            Session GenServer
  query/                Query engine + streaming
  tools/                40 tools
  commands/             101 slash commands
  services/
    api/                Multi-provider client + signing
    oauth/              OAuth PKCE flows
  views/                Terminal UI (19 modules)
  privacy/              Privacy gateway
  utils/                Core utilities
```

### Why Elixir

| Problem | Solution |
|---------|----------|
| Single-threaded event loop | Millions of lightweight BEAM processes |
| React/Ink for terminal UI (485 files) | term_ui — 1 dep, 19 modules |
| Compiled Zig blob for signing | Pure Elixir xxHash64 |
| Process crash kills the session | Supervisors auto-restart components |
| npm supply chain (hundreds of deps) | ~20 dependencies |
| 1,902 TypeScript files | 702 Elixir files |

## Credits

- [@ssslomp](https://a10k.co/b/reverse-engineering-claude-code-cch.html) — CCH signing reverse engineering
- [paoloanzn/free-code](https://github.com/paoloanzn/free-code) — community patterns, Codex integration
- [motiful/cc-gateway](https://github.com/motiful/cc-gateway) — privacy gateway architecture
- [pcharbon70/term_ui](https://github.com/pcharbon70/term_ui) — Elm-style terminal UI framework

## License

TBD
