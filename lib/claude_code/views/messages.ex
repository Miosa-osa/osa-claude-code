defmodule ClaudeCode.Views.Messages do
  @moduledoc """
  Terminal rendering functions for all message types.

  Ported from: src/components/messages/ (41 files collapsed into pure render functions)

  Each function receives a plain map describing the message and returns an
  iodata list suitable for `IO.write/1` or buffering into a larger layout.
  No state is held here — callers own all model state.

  ## Color conventions (matching the TS theme)

  - Assistant text:    default fg (inherit terminal default)
  - User prompt:       `:cyan` fg
  - Tool invocation:   `:bright_blue` fg label + `:bright_black` dim input
  - Tool result:       `:bright_black` dim (success) / `:red` (error)
  - Thinking block:    `:bright_black` dim + italic
  - System messages:   `:bright_black` dim
  - Error messages:    `:red` fg

  ## Options map keys (all optional unless stated)

  Most render functions accept an opts map with these boolean keys:
  - `verbose`          — show full content instead of collapsed summaries
  - `transcript_mode`  — static display; hide transient "in progress" text
  - `add_margin`       — prepend a blank line above the block
  """

  alias TermUI.ANSI

  # ── Constants ───────────────────────────────────────────────────────────────

  @max_tool_input_chars 500
  @max_tool_result_chars 2_000
  @max_api_error_chars 1_000
  @truncation_marker "…"

  # Unicode symbols matching TS constants/figures.ts
  @black_circle "●"
  @thinking_label "∴ Thinking"

  # ── Public API ───────────────────────────────────────────────────────────────

  @doc """
  Render an assistant text response.

  Accepts:
  - `param`  — `%{text: String.t()}`
  - `opts`   — `%{verbose: bool, add_margin: bool, show_dot: bool}`

  Returns iodata.

  Mirrors: `AssistantTextMessage` in `src/components/messages/AssistantTextMessage.tsx`
  """
  @spec render_assistant_message(map(), map()) :: iodata()
  def render_assistant_message(%{text: text}, opts \\ %{}) when is_binary(text) do
    if text == "" do
      []
    else
      margin = if Map.get(opts, :add_margin, false), do: "\n", else: []
      dot = if Map.get(opts, :show_dot, false), do: [dim(@black_circle), " "], else: []
      [margin, dot, text, "\n"]
    end
  end

  @doc """
  Render a user prompt message.

  Accepts:
  - `content`  — string or list of content blocks
  - `opts`     — `%{add_margin: bool}`

  Mirrors: `UserPromptMessage`, `UserTextMessage` in the TS source.
  """
  @spec render_user_message(String.t() | list(), map()) :: iodata()
  def render_user_message(content, opts \\ %{})

  def render_user_message(text, opts) when is_binary(text) do
    margin = if Map.get(opts, :add_margin, false), do: "\n", else: []
    [margin, fg(:cyan, "> "), text, "\n"]
  end

  def render_user_message(blocks, opts) when is_list(blocks) do
    margin = if Map.get(opts, :add_margin, false), do: "\n", else: []
    parts = Enum.map(blocks, &render_content_block/1)
    [margin, fg(:cyan, "> "), parts, "\n"]
  end

  @doc """
  Render a tool invocation (tool_use block).

  Accepts:
  - `param` — `%{id: String.t(), name: String.t(), input: map()}`
  - `opts`  — `%{verbose: bool, add_margin: bool}`

  Mirrors: `AssistantToolUseMessage` / tool header rendering.
  """
  @spec render_tool_use(map(), map()) :: iodata()
  def render_tool_use(%{name: name} = param, opts \\ %{}) do
    margin = if Map.get(opts, :add_margin, false), do: "\n", else: []
    verbose = Map.get(opts, :verbose, false)

    input_summary = format_tool_input(Map.get(param, :input, %{}), verbose)

    [
      margin,
      ANSI.format([:bold, :bright_blue]),
      name,
      ANSI.reset(),
      "(",
      dim(input_summary),
      ")\n"
    ]
  end

  @doc """
  Render a tool result (tool_result block).

  Accepts:
  - `param` — `%{tool_use_id: String.t(), content: String.t() | list(), is_error: bool}`
  - `opts`  — `%{verbose: bool, add_margin: bool}`

  Mirrors: `UserToolResultMessage`, `UserToolSuccessMessage`, `UserToolErrorMessage`.
  """
  @spec render_tool_result(map(), map()) :: iodata()
  def render_tool_result(param, opts \\ %{})

  def render_tool_result(%{is_error: true} = param, opts) do
    margin = if Map.get(opts, :add_margin, false), do: "\n", else: []
    verbose = Map.get(opts, :verbose, false)
    content_text = extract_result_text(Map.get(param, :content, ""))
    text = maybe_truncate(content_text, @max_tool_result_chars, verbose)
    [margin, ANSI.foreground(:red), text, ANSI.reset(), "\n"]
  end

  def render_tool_result(param, opts) do
    margin = if Map.get(opts, :add_margin, false), do: "\n", else: []
    verbose = Map.get(opts, :verbose, false)
    content_text = extract_result_text(Map.get(param, :content, ""))
    text = maybe_truncate(content_text, @max_tool_result_chars, verbose)
    [margin, dim(text), "\n"]
  end

  @doc """
  Render an error message (API errors, abort messages, etc.).

  Accepts:
  - `message` — string error text, or `%{text: String.t()}` map
  - `opts`    — `%{verbose: bool, retry_attempt: integer(), retry_in_ms: integer(),
                   max_retries: integer()}`

  Mirrors: `SystemAPIErrorMessage`, `AssistantTextMessage` error branches.
  """
  @spec render_error(String.t() | map(), map()) :: iodata()
  def render_error(message, opts \\ %{})

  def render_error(text, opts) when is_binary(text) do
    verbose = Map.get(opts, :verbose, false)
    truncated = maybe_truncate(text, @max_api_error_chars, verbose)
    retry_line = build_retry_line(opts)
    [ANSI.foreground(:red), truncated, ANSI.reset(), "\n", retry_line]
  end

  def render_error(%{text: text}, opts), do: render_error(text, opts)

  def render_error(%{error: error} = param, opts) do
    verbose = Map.get(opts, :verbose, false)
    truncated = maybe_truncate(to_string(error), @max_api_error_chars, verbose)

    retry_line =
      build_retry_line(%{
        retry_attempt: Map.get(param, :retry_attempt, 0),
        retry_in_ms: Map.get(param, :retry_in_ms, 0),
        max_retries: Map.get(param, :max_retries, 0)
      })

    [ANSI.foreground(:red), truncated, ANSI.reset(), "\n", retry_line]
  end

  @doc """
  Render a system-level informational message.

  Accepts:
  - `message` — `%{subtype: atom(), ...}` system message map
  - `opts`    — `%{verbose: bool, add_margin: bool}`

  Subtypes handled:
  - `:text`          — plain text system output
  - `:turn_duration` — turn timing summary
  - `:memory_saved`  — memory save confirmation
  - `:thinking`      — in-progress thinking indicator
  - `:stop_hook`     — stop hook summary
  - other            — rendered as dim text fallback

  Mirrors: `SystemTextMessage` in `src/components/messages/SystemTextMessage.tsx`
  """
  @spec render_system_message(map(), map()) :: iodata()
  def render_system_message(message, opts \\ %{})

  def render_system_message(%{subtype: :text, text: text}, opts) do
    margin = if Map.get(opts, :add_margin, false), do: "\n", else: []
    [margin, dim(text), "\n"]
  end

  def render_system_message(%{subtype: :turn_duration} = msg, _opts) do
    duration_ms = Map.get(msg, :duration_ms, 0)
    cost = Map.get(msg, :cost_usd)
    turns = Map.get(msg, :turns)

    duration_str = format_duration_ms(duration_ms)
    cost_str = if cost, do: [" · $", :erlang.float_to_binary(cost, decimals: 4)], else: []
    turns_str = if turns, do: [" · ", Integer.to_string(turns), " turns"], else: []

    [dim([duration_str, cost_str, turns_str]), "\n"]
  end

  def render_system_message(%{subtype: :memory_saved} = msg, _opts) do
    path = Map.get(msg, :file_path, "memory")
    [dim(["Memory saved to ", path]), "\n"]
  end

  def render_system_message(%{subtype: :thinking, thinking: text}, opts) do
    render_thinking(%{thinking: text}, opts)
  end

  def render_system_message(%{subtype: :stop_hook} = msg, opts) do
    verbose = Map.get(opts, :verbose, false)
    summary = Map.get(msg, :summary, "")
    text = if verbose, do: summary, else: maybe_truncate(summary, 200, false)
    [dim(["[hook] ", text]), "\n"]
  end

  def render_system_message(%{text: text}, opts) do
    render_system_message(%{subtype: :text, text: text}, opts)
  end

  def render_system_message(msg, _opts) when is_map(msg) do
    [dim("[system]"), "\n"]
  end

  @doc """
  Render a thinking / extended reasoning block.

  Accepts:
  - `param` — `%{thinking: String.t()}`
  - `opts`  — `%{verbose: bool, transcript_mode: bool, add_margin: bool, hide: bool}`

  Mirrors: `AssistantThinkingMessage` in `src/components/messages/AssistantThinkingMessage.tsx`

  When neither `verbose` nor `transcript_mode` is set the full thinking text is
  suppressed — only the `∴ Thinking` label is shown (matching the TS collapse
  behaviour).
  """
  @spec render_thinking(map(), map()) :: iodata()
  def render_thinking(param, opts \\ %{})

  def render_thinking(%{thinking: thinking}, _opts) when thinking == "" or is_nil(thinking) do
    []
  end

  def render_thinking(%{thinking: _thinking}, %{hide: true}) do
    []
  end

  def render_thinking(%{thinking: thinking}, opts) do
    margin = if Map.get(opts, :add_margin, false), do: "\n", else: []
    verbose = Map.get(opts, :verbose, false)
    transcript_mode = Map.get(opts, :transcript_mode, false)
    full = verbose or transcript_mode

    if full do
      [
        margin,
        ANSI.format([:dim, :italic]),
        @thinking_label,
        "…",
        ANSI.reset(),
        "\n",
        "  ",
        dim(thinking),
        "\n"
      ]
    else
      [
        margin,
        ANSI.format([:dim, :italic]),
        @thinking_label,
        " (Ctrl-O to expand)",
        ANSI.reset(),
        "\n"
      ]
    end
  end

  @doc """
  Render a redacted (encrypted) thinking block.

  Mirrors: `AssistantRedactedThinkingMessage`.
  """
  @spec render_redacted_thinking(map()) :: iodata()
  def render_redacted_thinking(_param) do
    [ANSI.format([:dim, :italic]), "∴ Thinking (redacted)", ANSI.reset(), "\n"]
  end

  @doc """
  Render a bash tool output block (stdout/stderr pair).

  Accepts:
  - `content` — string containing `<bash-stdout>` / `<bash-stderr>` tags
  - `opts`    — `%{verbose: bool}`

  Mirrors: `UserBashOutputMessage`, `BashToolResultMessage`.
  """
  @spec render_bash_output(String.t(), map()) :: iodata()
  def render_bash_output(content, opts \\ %{}) when is_binary(content) do
    verbose = Map.get(opts, :verbose, false)
    stdout = extract_xml_tag(content, "bash-stdout")
    stdout = extract_xml_tag(stdout, "persisted-output") || stdout
    stderr = extract_xml_tag(content, "bash-stderr")

    out_part =
      if stdout != "" do
        truncated = maybe_truncate(stdout, @max_tool_result_chars, verbose)
        [truncated, "\n"]
      else
        []
      end

    err_part =
      if stderr != "" do
        truncated = maybe_truncate(stderr, @max_tool_result_chars, verbose)
        [ANSI.foreground(:yellow), truncated, ANSI.reset(), "\n"]
      else
        []
      end

    [out_part, err_part]
  end

  @doc """
  Render a hook progress indicator.

  Accepts:
  - `opts` — `%{hook_event: String.t(), in_progress_count: integer(),
                resolved_count: integer(), transcript_mode: bool}`

  Mirrors: `HookProgressMessage`.
  """
  @spec render_hook_progress(map()) :: iodata()
  def render_hook_progress(opts) do
    hook_event = Map.get(opts, :hook_event, "")
    in_progress = Map.get(opts, :in_progress_count, 0)
    resolved = Map.get(opts, :resolved_count, 0)
    transcript_mode = Map.get(opts, :transcript_mode, false)

    cond do
      in_progress == 0 ->
        []

      hook_event in ["PreToolUse", "PostToolUse"] and transcript_mode ->
        noun = if in_progress == 1, do: " hook", else: " hooks"
        [dim([Integer.to_string(in_progress), " ", bold(hook_event), noun, " ran"]), "\n"]

      hook_event in ["PreToolUse", "PostToolUse"] ->
        []

      resolved == in_progress ->
        []

      true ->
        noun = if in_progress == 1, do: " hook…", else: " hooks…"
        [dim(["Running ", bold(hook_event), noun]), "\n"]
    end
  end

  @doc """
  Render a plan approval request message.

  Mirrors: `PlanApprovalMessage`.
  """
  @spec render_plan_approval(map()) :: iodata()
  def render_plan_approval(%{plan: plan}) do
    [
      ANSI.format([:bold, :cyan]),
      "Plan for approval:",
      ANSI.reset(),
      "\n",
      plan,
      "\n"
    ]
  end

  @doc """
  Render a compact boundary message (context-window compaction separator).

  Mirrors: `CompactBoundaryMessage`.
  """
  @spec render_compact_boundary() :: iodata()
  def render_compact_boundary do
    bar = String.duplicate("─", 40)
    [dim([bar, " [compacted] ", bar]), "\n"]
  end

  @doc """
  Render a rate-limit warning.

  Accepts:
  - `text` — the rate-limit message string from the API
  - `opts` — `%{on_open_options: fun | nil}`

  Mirrors: `RateLimitMessage`.
  """
  @spec render_rate_limit(String.t(), map()) :: iodata()
  def render_rate_limit(text, _opts \\ %{}) do
    [ANSI.foreground(:yellow), "Rate limit: ", text, ANSI.reset(), "\n"]
  end

  @doc """
  Render a shutdown/interrupt confirmation.

  Mirrors: `ShutdownMessage`.
  """
  @spec render_shutdown() :: iodata()
  def render_shutdown do
    [dim("Interrupted."), "\n"]
  end

  @doc """
  Render a task assignment header (swarm / multi-agent).

  Accepts:
  - `param` — `%{agent_id: String.t(), task: String.t(), color: atom()}`

  Mirrors: `TaskAssignmentMessage`.
  """
  @spec render_task_assignment(map()) :: iodata()
  def render_task_assignment(%{agent_id: agent_id, task: task} = param) do
    color = Map.get(param, :color, :cyan)

    [
      ANSI.foreground(color),
      "[",
      agent_id,
      "] ",
      ANSI.reset(),
      task,
      "\n"
    ]
  end

  # ── Helpers: content block dispatch ──────────────────────────────────────────

  @doc """
  Render a single content block by type.
  """
  @spec render_content_block(map()) :: iodata()
  def render_content_block(%{type: :text, text: text}), do: text
  def render_content_block(%{type: "text", text: text}), do: text
  def render_content_block(%{type: :thinking} = b), do: render_thinking(b)
  def render_content_block(%{type: "thinking"} = b), do: render_thinking(b)
  def render_content_block(%{type: :tool_use} = b), do: render_tool_use(b)
  def render_content_block(%{type: "tool_use"} = b), do: render_tool_use(b)
  def render_content_block(%{type: :tool_result} = b), do: render_tool_result(b)
  def render_content_block(%{type: "tool_result"} = b), do: render_tool_result(b)
  def render_content_block(%{type: :image}), do: dim("[image]")
  def render_content_block(%{type: "image"}), do: dim("[image]")
  def render_content_block(_), do: []

  # ── Helpers: markdown / syntax ────────────────────────────────────────────────

  @doc """
  Minimal markdown renderer — converts common inline Markdown to ANSI.

  Handles:
  - `**bold**` / `__bold__`
  - `*italic*` / `_italic_`
  - `` `code` ``
  - `# Headings` (h1–h3)

  Block-level constructs (fenced code blocks, tables) are passed through
  verbatim because they typically already render acceptably in the terminal.
  """
  @spec render_markdown(String.t()) :: iodata()
  def render_markdown(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.map(&render_markdown_line/1)
    |> Enum.intersperse("\n")
  end

  # ── Helpers: formatting ────────────────────────────────────────────────────

  @doc "Wrap text in dim ANSI codes and reset."
  @spec dim(iodata()) :: iodata()
  def dim(text), do: [ANSI.dim(), text, ANSI.reset()]

  @doc "Wrap text in bold ANSI codes and reset."
  @spec bold(iodata()) :: iodata()
  def bold(text), do: [ANSI.bold(), text, ANSI.reset()]

  @doc "Wrap text with a foreground color code and reset."
  @spec fg(atom(), iodata()) :: iodata()
  def fg(color, text), do: [ANSI.foreground(color), text, ANSI.reset()]

  # ── Private helpers ──────────────────────────────────────────────────────────

  defp render_markdown_line(<<"# ", rest::binary>>) do
    [ANSI.bold(), rest, ANSI.reset()]
  end

  defp render_markdown_line(<<"## ", rest::binary>>) do
    [ANSI.bold(), rest, ANSI.reset()]
  end

  defp render_markdown_line(<<"### ", rest::binary>>) do
    [ANSI.underline(), rest, ANSI.reset()]
  end

  defp render_markdown_line(line) do
    line
    |> apply_inline_markdown(:bold, ~r/\*\*(.+?)\*\*|__(.+?)__/)
    |> apply_inline_markdown(:italic, ~r/\*(.+?)\*|_(.+?)_/)
    |> apply_inline_markdown(:code, ~r{`([^`]+)`})
  end

  defp apply_inline_markdown(text, :bold, regex) when is_binary(text) do
    Regex.replace(regex, text, fn _, cap1, cap2 ->
      inner = if cap1 != "", do: cap1, else: cap2
      IO.iodata_to_binary([ANSI.bold(), inner, ANSI.reset()])
    end)
  end

  defp apply_inline_markdown(text, :italic, regex) when is_binary(text) do
    Regex.replace(regex, text, fn _, cap1, cap2 ->
      inner = if cap1 != "", do: cap1, else: cap2
      IO.iodata_to_binary([ANSI.italic(), inner, ANSI.reset()])
    end)
  end

  defp apply_inline_markdown(text, :code, regex) when is_binary(text) do
    Regex.replace(regex, text, fn _, cap ->
      IO.iodata_to_binary([ANSI.format([:bold, :cyan]), cap, ANSI.reset()])
    end)
  end

  # Pass-through for iodata (already processed lines)
  defp apply_inline_markdown(iodata, _type, _regex), do: iodata

  defp format_tool_input(input, verbose) when is_map(input) do
    json =
      try do
        Jason.encode!(input)
      rescue
        _ -> inspect(input)
      end

    maybe_truncate(json, @max_tool_input_chars, verbose)
  end

  defp format_tool_input(input, verbose) do
    maybe_truncate(inspect(input), @max_tool_input_chars, verbose)
  end

  defp extract_result_text(text) when is_binary(text), do: text

  defp extract_result_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.filter(&match?(%{type: t} when t in [:text, "text"], &1))
    |> Enum.map_join("\n", & &1.text)
  end

  defp extract_result_text(_), do: ""

  defp maybe_truncate(text, _max, true), do: text

  defp maybe_truncate(text, max, false) do
    if String.length(text) > max do
      String.slice(text, 0, max) <> @truncation_marker
    else
      text
    end
  end

  defp build_retry_line(%{retry_in_ms: 0}), do: []
  defp build_retry_line(%{retry_in_ms: nil}), do: []

  defp build_retry_line(opts) do
    attempt = Map.get(opts, :retry_attempt, 0)
    max = Map.get(opts, :max_retries, 0)
    secs = div(Map.get(opts, :retry_in_ms, 0), 1_000)
    noun = if secs == 1, do: "second", else: "seconds"
    ellipsis = "\u2026"

    msg = [
      "Retrying in ",
      Integer.to_string(secs),
      " ",
      noun,
      ellipsis,
      " (attempt ",
      Integer.to_string(attempt),
      "/",
      Integer.to_string(max),
      ")"
    ]

    [dim(msg), "\n"]
  end

  defp format_duration_ms(ms) when ms < 1_000, do: "#{ms}ms"
  defp format_duration_ms(ms) when ms < 60_000, do: "#{Float.round(ms / 1_000, 1)}s"

  defp format_duration_ms(ms) do
    secs = div(ms, 1_000)
    mins = div(secs, 60)
    rem_s = rem(secs, 60)
    "#{mins}m #{rem_s}s"
  end

  defp extract_xml_tag(text, tag) when is_binary(text) do
    case Regex.run(~r/<#{tag}>(.*?)<\/#{tag}>/s, text, capture: :all_but_first) do
      [content] -> content
      _ -> ""
    end
  end
end
