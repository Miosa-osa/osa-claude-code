defmodule ClaudeCode.Commands.Context do
  @moduledoc """
  Context window display command — shows current context usage as a colored
  grid (interactive mode) or plain usage statistics (non-interactive mode).

  Ported from: src/commands/context/

  The TS source has two variants:
  - `context.tsx`                — interactive: renders a colored grid via Ink
  - `context-noninteractive.ts`  — non-interactive: returns token counts as text

  Both variants share `collectContextData()` which pre-applies the same
  transforms as the query pipeline (compact boundary, micro-compact, project
  view) so the numbers match what the model actually sees.

  This Elixir port produces a text-based context report. Visual grid
  rendering is deferred to the CLI layer.
  """

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "context"
  def description, do: "Visualize current context usage as a colored grid"
  def supports_non_interactive?, do: true

  # ─────────────────────────────────────────────────────────────────────────────
  # Types
  # ─────────────────────────────────────────────────────────────────────────────

  @type context_entry :: %{
          label: String.t(),
          tokens: non_neg_integer(),
          percentage: float()
        }

  @type context_data :: %{
          total_tokens: non_neg_integer(),
          context_window: non_neg_integer(),
          usage_pct: float(),
          entries: [context_entry()],
          warnings: [String.t()]
        }

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Compute and format the context usage report.

  `messages`     — the current message history
  `model`        — model name used to determine the context window size
  `system_prompt`— optional system prompt text (counts toward context)
  """
  @spec run([map()], String.t(), String.t() | nil) :: {:ok, String.t()}
  def run(messages, model, system_prompt \\ nil) do
    data = collect_context_data(messages, model, system_prompt)
    {:ok, format_context_data(data)}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Data collection
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Collect context usage data from the message history."
  @spec collect_context_data([map()], String.t(), String.t() | nil) :: context_data()
  def collect_context_data(messages, model, system_prompt) do
    window = context_window_for_model(model)

    system_tokens = if system_prompt, do: estimate_tokens(system_prompt), else: 0

    {message_tokens, entries} = compute_message_tokens(messages)

    total = system_tokens + message_tokens
    usage_pct = if window > 0, do: total / window * 100.0, else: 0.0

    base_entries =
      if system_tokens > 0 do
        [%{label: "System prompt", tokens: system_tokens, percentage: system_tokens / window * 100.0}]
      else
        []
      end

    warnings = compute_warnings(usage_pct)

    %{
      total_tokens: total,
      context_window: window,
      usage_pct: usage_pct,
      entries: base_entries ++ entries,
      warnings: warnings
    }
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Token estimation helpers
  # ─────────────────────────────────────────────────────────────────────────────

  # Rough token estimation: ~4 characters per token for English text.
  # The actual tokeniser is not available in Elixir so this is approximate.
  defp estimate_tokens(text) when is_binary(text) do
    div(byte_size(text), 4)
  end

  defp estimate_tokens(_), do: 0

  defp compute_message_tokens(messages) do
    messages
    |> Enum.reduce({0, []}, fn msg, {total, entries} ->
      role = Map.get(msg, :role, Map.get(msg, "role", "unknown"))
      content = Map.get(msg, :content, Map.get(msg, "content", ""))

      tokens = estimate_content_tokens(content)
      label = format_role_label(role)

      entry = %{
        label: label,
        tokens: tokens,
        percentage: 0.0
      }

      {total + tokens, entries ++ [entry]}
    end)
    |> then(fn {total, entries} ->
      {total, entries}
    end)
  end

  defp estimate_content_tokens(content) when is_binary(content) do
    estimate_tokens(content)
  end

  defp estimate_content_tokens(content) when is_list(content) do
    Enum.reduce(content, 0, fn block, acc ->
      case block do
        %{"type" => "text", "text" => text} -> acc + estimate_tokens(text)
        %{type: :text, text: text} -> acc + estimate_tokens(text)
        _ -> acc
      end
    end)
  end

  defp estimate_content_tokens(_), do: 0

  defp format_role_label("user"), do: "User message"
  defp format_role_label("assistant"), do: "Assistant message"
  defp format_role_label(role), do: String.capitalize(to_string(role))

  # ─────────────────────────────────────────────────────────────────────────────
  # Context window sizes (mirrors getModelMaxOutputTokens logic)
  # ─────────────────────────────────────────────────────────────────────────────

  # Context window sizes in tokens for each model family.
  # These are the INPUT context windows, not output limits.
  @context_windows %{
    "claude-opus-4" => 200_000,
    "claude-sonnet-4" => 200_000,
    "claude-haiku-3-5" => 200_000,
    "claude-3-5-sonnet" => 200_000,
    "claude-3-5-haiku" => 200_000,
    "claude-3-opus" => 200_000,
    "claude-3-sonnet" => 200_000,
    "claude-3-haiku" => 200_000
  }

  @default_context_window 200_000

  defp context_window_for_model(model) do
    match =
      Enum.find(@context_windows, fn {prefix, _} ->
        String.starts_with?(model || "", prefix)
      end)

    case match do
      {_, window} -> window
      nil -> @default_context_window
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Warnings
  # ─────────────────────────────────────────────────────────────────────────────

  defp compute_warnings(usage_pct) when usage_pct >= 90.0 do
    ["Context is almost full (#{Float.round(usage_pct, 1)}%). Consider using /compact."]
  end

  defp compute_warnings(usage_pct) when usage_pct >= 75.0 do
    ["Context is getting large (#{Float.round(usage_pct, 1)}%). Compact soon."]
  end

  defp compute_warnings(_), do: []

  # ─────────────────────────────────────────────────────────────────────────────
  # Formatting
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Format context data into a human-readable string."
  @spec format_context_data(context_data()) :: String.t()
  def format_context_data(data) do
    pct_str = "#{Float.round(data.usage_pct, 1)}%"

    header =
      "Context: #{format_tokens(data.total_tokens)} / #{format_tokens(data.context_window)} tokens (#{pct_str})"

    bar = build_usage_bar(data.usage_pct)

    entry_lines =
      data.entries
      |> Enum.map(fn entry ->
        "  #{entry.label}: #{format_tokens(entry.tokens)}"
      end)

    warning_lines = Enum.map(data.warnings, fn w -> "! #{w}" end)

    [header, bar] ++ entry_lines ++ warning_lines
    |> Enum.join("\n")
  end

  defp format_tokens(n) when n >= 1_000_000 do
    "#{Float.round(n / 1_000_000, 1)}M"
  end

  defp format_tokens(n) when n >= 1_000 do
    "#{Float.round(n / 1_000, 1)}K"
  end

  defp format_tokens(n), do: "#{n}"

  defp build_usage_bar(pct) do
    width = 40
    filled = round(pct / 100 * width)
    bar = String.duplicate("█", filled) <> String.duplicate("░", width - filled)
    "[#{bar}]"
  end
end
