# OSA - Claude Code (Elixir)

**A complete Elixir-native port of Claude Code.** Every feature, every tool, every command — rebuilt on the BEAM for concurrency, fault tolerance, and true openness.

## What is this?

A near 1:1 feature port of Anthropic's [Claude Code](https://docs.anthropic.com/en/docs/claude-code) from TypeScript to Elixir. Not a wrapper, not a subset — the full system: 38 tools, 101 commands, 6 API providers, multi-agent coordination, MCP protocol, privacy gateway, and the reverse-engineered CCH signing system.

684 Elixir files do the work of 1,902 TypeScript files. That's what happens when you don't need React, Ink, barrel exports, or Promise wrappers.

## Why Elixir?

| TypeScript | Elixir |
|-----------|--------|
| Single-threaded event loop | Millions of lightweight processes |
| async/await concurrency | Native message passing |
| npm supply chain (hundreds of deps) | ~20 dependencies |
| React/Ink rendering (485 files) | term_ui (1 dependency) |
| Compiled Zig blobs for signing | Pure Elixir xxHash64 |
| Child processes for agents | BEAM processes + supervisors |
| Crashes kill the session | Supervisors restart components |

## Status

| Metric | Value |
|--------|-------|
| Elixir source files | 702 |
| Tools | 38 (all ported) |
| Commands | 101 (all ported) |
| API Providers | 6 (Anthropic, OpenAI, Bedrock, Vertex, OpenRouter, Ollama) |
| Feature Flags | 88 (runtime-configurable) |
| Community fixes | 3 (session cache, retry cap, auto-compact) |
| Compile errors | 0 |

## Getting Started

### Prerequisites

- Elixir ~> 1.17
- Erlang/OTP 26+

### Setup

```bash
# Clone
git clone <repo-url>
cd claude_code

# Install dependencies
mix deps.get

# Compile
mix compile

# Run interactive REPL
mix run --no-halt

# Run one-shot query
mix run -e 'ClaudeCode.query("explain this codebase")'

# Build escript binary
mix escript.build
./claude_code
```

### Configuration

```bash
# API key (direct API — simplest)
export ANTHROPIC_API_KEY=sk-ant-...

# OAuth (subscription path)
export ANTHROPIC_AUTH_TOKEN=...

# OpenAI provider
export OPENAI_API_KEY=sk-...
export CLAUDE_CODE_USE_OPENAI=1

# AWS Bedrock
export CLAUDE_CODE_USE_BEDROCK=1
export AWS_REGION=us-east-1

# Google Vertex
export CLAUDE_CODE_USE_VERTEX=1

# CCH signing mode (for subscription users)
# In config/config.exs:
config :claude_code, :signature, mode: :native
```

### Signature Modes

| Mode | Use When |
|------|----------|
| `:api_key` | You have an `ANTHROPIC_API_KEY` (default) |
| `:oauth` | You have an OAuth token |
| `:native` | Subscription users — computes real `cch=` hashes |
| `:subscription_proxy` | Using a cc-gateway proxy |
| `:custom` | Custom signing function |
| `:zeros` | Transparent third-party client |

## Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for the full side-by-side comparison with the TypeScript codebase.

```
lib/claude_code/
  application.ex           OTP supervision tree
  cli.ex                   CLI entry point
  session.ex               Session GenServer
  query/                   Query engine (4 files)
  tools/                   38 tool implementations (50 files)
  commands/                101 slash commands (104 files)
  services/                API, OAuth, MCP, analytics (54 files)
    api/                   Multi-provider API client (15 files)
      providers/           Anthropic, OpenAI, Bedrock, Vertex, OpenRouter, Ollama
      signature.ex         CCH signing (6 modes)
    oauth/                 Anthropic + Codex OAuth PKCE
  views/                   Terminal UI via term_ui (19 files)
    repl.ex                Main REPL (Elm architecture)
    app.ex                 Top-level app + screen routing
    messages.ex            Message rendering
    permissions.ex         Permission dialogs
    prompt_input.ex        Text input + completions
  privacy/                 Built-in privacy gateway (4 files)
    gateway.ex             Reverse proxy + identity normalization
    telemetry_control.ex   Telemetry suppression (opt-OUT)
  utils/                   Utilities (254 files)
    cch.ex                 xxHash64 CCH computation
    permissions/           Permission rules + classifiers (21 files)
    hooks/                 Hook execution engine (17 files)
    model/                 Model selection + capabilities (16 files)
    swarm/                 Multi-agent backends (25 files)
    plugins/               Plugin system (32 files)
  hooks/                   UI hooks as GenServer/PubSub (15 files)
  features/                Feature flags + gating (7 files)
  constants/               Product constants (20 files)
  context/                 Context providers (9 files)
  state/                   App state management (5 files)
  bridge/                  IDE integration (31 files)
  memory/                  Persistent memory (6 files)
  mcp/                     Model Context Protocol (6 files)
  keybindings/             Custom keybinding system (11 files)
  vim/                     Vim mode (6 files)
  computer_use/            Screen control (4 files)
  remote/                  Remote sessions (4 files)
```

## CCH Signing

The `cch=` signature system has been fully reverse-engineered (credits: [@ssslomp](https://a10k.co/b/reverse-engineering-claude-code-cch.html)). It's xxHash64 with a known seed:

```elixir
# The entire algorithm
@seed 0x6E52736AC806831E

def sign_body(body) do
  hash = XXHash.xxh64(body, @seed)
          |> Bitwise.band(0xFFFFF)
          |> Integer.to_string(16)
          |> String.downcase()
          |> String.pad_leading(5, "0")

  String.replace(body, "cch=00000", "cch=#{hash}")
end
```

Set `config :claude_code, :signature, mode: :native` to enable.

## Privacy Gateway

Built-in reverse proxy that normalizes identity, sanitizes telemetry, and centralizes OAuth:

```elixir
# In your supervision tree or config:
{ClaudeCode.Privacy.Gateway, [
  port: 8888,
  upstream: "https://api.anthropic.com",
  tokens: [%{name: "laptop", token: "bearer-token"}],
  refresh_token: "oauth-refresh-token"
]}
```

Features:
- Identity normalization (device_id, email, paths)
- Environment fingerprint replacement (40+ dimensions)
- Telemetry suppression (opt-OUT default)
- Process metrics randomization
- Centralized OAuth token management
- `/_health` and `/_verify` admin endpoints

## Multi-Provider API

```elixir
# Switch providers via env vars or config
config :claude_code, :api_provider, :anthropic   # default
config :claude_code, :api_provider, :openai
config :claude_code, :api_provider, :bedrock
config :claude_code, :api_provider, :vertex
config :claude_code, :api_provider, :openrouter
config :claude_code, :api_provider, :ollama
```

## Community Fixes Applied

This port includes critical fixes discovered by the community:

### Session Storage Cache Fix (db8)
The original Claude Code discards "attachment" messages during session save, which silently drops `deferred_tools_delta` entries. When the session resumes, deferred tool definitions are missing — tools like Read, Edit, Grep silently vanish from the model's available toolset.

**Fix:** Preserve attachment messages with types `deferred_tools_delta`, `mcp_instructions_delta`, and `hook_additional_context` instead of filtering them out.

Credit: [@Rangizingo](https://github.com/anthropics/claude-code/issues/2638)

### Structured Output Retry Cap (MAX_STRUCTURED_OUTPUT_RETRIES)
When structured output enforcement is active, the query loop can enter an infinite retry cycle if the model repeatedly fails to call the `SyntheticOutput` tool. The default limit was 5 but uncapped in practice.

**Fix:** Count `SyntheticOutput` tool calls across the message history and terminate the loop when the cap is reached. Configurable via `MAX_STRUCTURED_OUTPUT_RETRIES` env var (default: 5, recommended: 3).

### Auto-Compact Threshold (CLAUDE_AUTOCOMPACT_PCT_OVERRIDE)
Default auto-compaction fires too late, causing context overflow before compaction runs.

**Fix:** Set `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=75` to trigger compaction earlier.

## Credits

- [Anthropic](https://anthropic.com) for Claude Code
- [@ssslomp](https://a10k.co/b/reverse-engineering-claude-code-cch.html) for reverse-engineering the CCH signing system
- [paoloanzn/free-code](https://github.com/paoloanzn/free-code) for the community fork and Codex integration
- [motiful/cc-gateway](https://github.com/motiful/cc-gateway) for the privacy gateway architecture
- [pcharbon70/term_ui](https://github.com/pcharbon70/term_ui) for the Elm-style terminal UI framework

## License

TBD
