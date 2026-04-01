# Architecture: Claude Code TypeScript vs Elixir Port

## Side-by-Side Architecture Comparison

```
TYPESCRIPT (1,902 files)                          ELIXIR (684 files)
========================                          ==================

src/                                              lib/claude_code/
  main.tsx ............... Entry point              cli.ex .................. Entry point
  setup.ts ............... Init orchestrator        setup.ex ................ Init orchestrator
  QueryEngine.ts ......... One-shot query           query_engine.ex ......... One-shot query
  query.ts ............... Query loop               query/query.ex .......... Query GenServer
  Tool.ts ................ Tool behaviour            tool.ex ................. Tool behaviour
  tools.ts ............... Tool assembly             tools.ex ................ Tool assembly
  Task.ts ................ Task types                task.ex ................. Task types
  tasks.ts ............... Task management           tasks.ex ................ Task management
  commands.ts ............ Command registry          commands.ex ............. Command utils
  context.ts ............. Context management        context.ex .............. Context management
  history.ts ............. Message history           history.ex .............. Message history
  cost-tracker.ts ........ Cost tracking             cost_tracker.ex ......... Cost tracking
  costHook.ts ............ Cost hook                 cost_hook.ex ............ Cost hook
  ink.ts ................. React renderer            (replaced by term_ui dep)
  replLauncher.tsx ....... REPL launcher             views/app.ex ............ term_ui app

  tools/ (184 files)                                tools/ (50 files)
    AgentTool/ (20) ........                          agent.ex + agent/ (4)
    BashTool/ (18) .........                          bash.ex + bash/ (4)
    FileReadTool/ (5) ......                          file_read.ex
    FileEditTool/ (6) ......                          file_edit.ex + file_edit/ (2)
    FileWriteTool/ (3) .....                          file_write.ex
    GlobTool/ (3) ..........                          glob.ex
    GrepTool/ (3) ..........                          grep.ex
    PowerShellTool/ (14) ...                          powershell.ex
    LSPTool/ (6) ...........                          lsp.ex
    MCPTool/ (4) ...........                          mcp_tool.ex
    WebFetchTool/ (5) ......                          web_fetch.ex
    WebSearchTool/ (3) .....                          web_search.ex
    + 30 more tools .......                           + 30 more .ex files

  commands/ (207 files)                             commands/ (104 files)
    101 command dirs ......                           101 command modules
    Each: index.ts + helpers                         Each: single .ex file
    command.ex (behaviour)                           command.ex (behaviour)
    registry.ex                                      registry.ex

  services/ (130 files)                             services/ (54 files)
    api/ (20) ..............                          api/ (15)
      client.ts ............                            client.ex
      providers/ (6) .......                            providers/ (6)
      streaming.ts .........                            streaming.ex
      signature system .....                            signature.ex + utils/cch.ex
    oauth/ (5) .............                          oauth/ (2) + codex_client.ex
    mcp/ (23) ..............                          mcp/ (6) via MCP.Manager
    compact/ (11) ..........                          compact/ (2)
    analytics/ (9) .........                          analytics.ex (GenServer)
    + 15 more services .....                          + 15 more .ex modules

  components/ (389 files)                           views/ (19 files)
    messages/ (41) .........                          messages.ex (15+ render fns)
    permissions/ (51) ......                          permissions.ex
    PromptInput/ (21) ......                          prompt_input.ex
    agents/ (26) ...........                          agents.ex
    tasks/ (12) ............                          tasks.ex
    mcp/ (13) ..............                          mcp.ex
    Spinner/ (12) ..........                          spinner.ex
    design-system/ (16) ....                          design_system.ex
    + 15 more dirs .........                          + 10 more .ex files

  ink/ (96 files)                                   (NOT NEEDED - term_ui dep)
    renderer, reconciler,                             TermUI.Elm handles all
    layout, keypress, etc.                            rendering natively

  hooks/ (104 files)                                hooks/ (15 files)
    React hooks ............                          Domain-grouped modules
    useState → ............                           GenServer state
    useEffect → ...........                           PubSub subscribe
    useContext → ...........                           State.Store calls

  utils/ (564 files)                                utils/ (254 files)
    bash/ (23) .............                          bash/ (15)
    permissions/ (24) ......                          permissions/ (21)
    swarm/ (22) ............                          swarm/ (25)
    plugins/ (44) ..........                          plugins/ (32)
    settings/ (19) .........                          settings/ (18)
    model/ (16) ............                          model/ (16)
    hooks/ (17) ............                          hooks/ (17)
    shell/ (10) ............                          shell/ (8)
    telemetry/ (9) .........                          telemetry/ (8)
    computerUse/ (15) ......                          computer_use/ (12)
    secureStorage/ (6) .....                          secure_storage/ (3)
    git/ (3) ...............                          git/ (3)
    + 298 top-level files ..                          + 71 top-level files

  state/ (6 files)                                  state/ (5 files)
  context/ (9 files)                                context/ (9 files)
  constants/ (21 files)                             constants/ (20 files)
  types/ (11 files)                                 types/ (6 files)
  bridge/ (31 files)                                bridge/ (31 files)
  remote/ (4 files)                                 remote/ (4 files)
  query/ (4 files)                                  query/ (4 files)
  schemas/ (1 file)                                 schemas/ (1 file)
  keybindings/ (14 files)                           keybindings/ (11 files)
  vim/ (5 files)                                    vim/ (6 files)
  buddy/ (6 files)                                  buddy/ (5 files)
  skills/ (20 files)                                skills/ (5 files)
  tasks/ (12 files)                                 tasks/ (10 files)
  migrations/ (11 files)                            migrations/ (1 file)
  screens/ (3 files)                                views/repl.ex, doctor.ex, resume.ex
  coordinator/ (1 file)                             coordinator.ex
  assistant/ (1 file)                               assistant.ex
  bootstrap/ (1 file)                               bootstrap/state.ex
  entrypoints/ (8 files)                            entrypoints/ (3 files)
  upstreamproxy/ (2 files)                          upstreamproxy/ (2 files)
  server/ (3 files)                                 server/ (3 files)
  voice/ (1 file)                                   voice/ (1 file)
  plugins/ (2 files)                                plugins/ (2 files)
  moreright/ (1 file)                               moreright/ (1 file)
  outputStyles/ (1 file)                            output_styles/ (1 file)

  ADDITIONAL (Elixir only):
                                                    privacy/ (4 files) - Gateway, Identity,
                                                      TelemetryControl, RequestFilter
                                                    features/ (7 files) - Feature flags,
                                                      bash classifier, ultrathink, etc.
                                                    application.ex - OTP supervision tree
```

## Why 684 Elixir Files = 1,902 TypeScript Files

| TypeScript Pattern | Count | Elixir Equivalent | Count |
|-------------------|-------|-------------------|-------|
| React components (JSX) | 389 | term_ui view functions | 19 |
| Ink rendering engine | 96 | term_ui dependency | 0 |
| React hooks (useState/useEffect) | 104 | GenServer + PubSub | 15 |
| index.ts barrel re-exports | ~100 | Not needed | 0 |
| Separate .d.ts type files | ~50 | Inline @type/@spec | 0 |
| Promise/async wrappers | ~30 | Task/GenServer native | 0 |
| Multi-file tool dirs (avg 4 files) | 184 | Single .ex + sub-modules | 50 |
| Multi-file command dirs (avg 2) | 207 | Single .ex each | 104 |
| **Total** | **1,902** | **Total** | **684** |

## OTP Supervision Tree

```
ClaudeCode.Supervisor (one_for_one)
  |
  +-- ClaudeCode.Repo (SQLite)
  +-- Phoenix.PubSub (event bus)
  +-- ClaudeCode.State.Store (global app state)
  +-- ClaudeCode.CostTracker (token/cost)
  +-- ClaudeCode.Services.Analytics (telemetry)
  +-- ClaudeCode.Services.PolicyLimits (enterprise)
  +-- Registry :SessionRegistry
  +-- Registry :AgentRegistry
  +-- ClaudeCode.Permissions.Server (rules engine)
  +-- ClaudeCode.ToolRegistry (tool inventory)
  +-- DynamicSupervisor :MCP.Supervisor
  +-- ClaudeCode.MCP.Manager
  +-- Task.Supervisor :Tasks.Supervisor
  +-- DynamicSupervisor :Agent.Supervisor
  +-- DynamicSupervisor :Session.Supervisor
  +-- ClaudeCode.Services.TeamMemorySync.Watcher
```

## CCH Request Signing

The `cch=` signature in `x-anthropic-billing-header` is computed using xxHash64:

```
Seed: 0x6E52736AC806831E (extracted from Zig native module)

1. Serialize request body as JSON with cch=00000 placeholder
2. hash = xxHash64(body_bytes, seed) & 0xFFFFF
3. Format as 5-char zero-padded lowercase hex
4. Replace cch=00000 with cch=<hash>
```

Implementation: `lib/claude_code/utils/cch.ex`

Credits: @ssslomp for the reverse engineering work.

## API Provider Architecture

```
ClaudeCode.Services.API.Router
  |
  +-- Providers.Anthropic (default)
  +-- Providers.OpenAI (GPT-4o, Codex)
  +-- Providers.Bedrock (AWS)
  +-- Providers.Vertex (GCP)
  +-- Providers.OpenRouter
  +-- Providers.Ollama (local)

Signature Modes:
  :api_key             Direct API key (no cch needed)
  :oauth               OAuth bearer token
  :native              Real cch= via xxHash64
  :subscription_proxy  cc-gateway proxy
  :custom              User-supplied signing fn
  :zeros               Zero-byte fallback
```

## Privacy Gateway (Built-in)

```
ClaudeCode.Privacy.Gateway (GenServer + Plug)
  |
  +-- Bearer token auth (multi-client)
  +-- OAuth auto-refresh (centralized)
  +-- Request body rewriting:
  |     /v1/messages: metadata, system prompt, user messages
  |     /api/event_logging: device_id, email, env, process metrics
  +-- Header rewriting: User-Agent, billing header, strip auth
  +-- Identity normalization (device_id, email, paths)
  +-- Telemetry suppression (opt-OUT default)
  +-- /_health and /_verify admin endpoints
```
