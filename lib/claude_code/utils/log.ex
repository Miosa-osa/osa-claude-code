defmodule ClaudeCode.Utils.Log do
  @moduledoc """
  Error logging, in-memory error ring-buffer, and session log utilities.

  Ported from: src/utils/log.ts

  ## Overview

  Provides `log_error/1` as the primary error-logging entry point.  Errors
  are written to an in-memory ring-buffer (max 100 entries) so they can be
  included in bug reports or displayed to users.

  The module implements a *sink* pattern analogous to the TypeScript version:
  an `ErrorLogSink` behaviour can be attached at runtime.  Events received
  before a sink is attached are queued and drained on attachment.

  MCP server errors and debug messages are also routed through the same sink.

  ## Key Functions

    * `log_error/1` — Log an error (or any term coercible to one).
    * `log_mcp_error/2` — Log an MCP server error.
    * `log_mcp_debug/2` — Log an MCP server debug message.
    * `attach_error_log_sink/1` — Attach the write-through error sink.
    * `get_in_memory_errors/0` — Retrieve the recent in-memory error entries.
    * `date_to_filename/1` — Format a `DateTime` as an ISO-derived filename.
    * `get_log_display_title/2` — Resolve the human-readable title for a log entry.
  """

  @behaviour_key :claude_error_log_sink
  @queue_key :claude_error_log_queue
  @in_memory_key :claude_in_memory_errors
  @max_in_memory_errors 100

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @typedoc "In-memory error entry."
  @type error_entry :: %{error: String.t(), timestamp: String.t()}

  @typedoc """
  Callbacks that the error-log sink module must implement.
  """
  @type sink :: %{
          log_error: (Exception.t() -> :ok),
          log_mcp_error: (String.t(), term() -> :ok),
          log_mcp_debug: (String.t(), String.t() -> :ok)
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Attaches `sink` as the error-log backend.

  Drains any queued events immediately.  Idempotent: if a sink is already
  attached this is a no-op, so it is safe to call from multiple startup paths.
  """
  @spec attach_error_log_sink(sink()) :: :ok
  def attach_error_log_sink(sink) when is_map(sink) do
    case :persistent_term.get(@behaviour_key, nil) do
      nil ->
        :persistent_term.put(@behaviour_key, sink)
        drain_queue()

      _existing ->
        :ok
    end
  end

  @doc """
  Logs an error.

  The error is added to the in-memory ring-buffer (regardless of whether a
  sink is attached).  If a sink is attached the error is forwarded to it;
  otherwise it is queued.

  When the `CLAUDE_CODE_USE_BEDROCK`, `CLAUDE_CODE_USE_VERTEX`,
  `CLAUDE_CODE_USE_FOUNDRY`, or `DISABLE_ERROR_REPORTING` environment
  variables are set, logging is skipped entirely.
  """
  @spec log_error(term()) :: :ok
  def log_error(error) do
    if error_reporting_disabled?() do
      :ok
    else
      err = coerce_to_error(error)
      err_str = Exception.message(err)
      ts = DateTime.to_iso8601(DateTime.utc_now())

      add_to_in_memory_log(%{error: err_str, timestamp: ts})

      case :persistent_term.get(@behaviour_key, nil) do
        nil ->
          enqueue({:error, err})

        sink ->
          sink.log_error.(err)
      end

      :ok
    end
  rescue
    _ -> :ok
  end

  @doc """
  Returns the recent in-memory error entries (at most 100).
  """
  @spec get_in_memory_errors() :: [error_entry()]
  def get_in_memory_errors do
    :persistent_term.get(@in_memory_key, [])
  end

  @doc """
  Logs an MCP server error with `server_name` as context.
  """
  @spec log_mcp_error(String.t(), term()) :: :ok
  def log_mcp_error(server_name, error) when is_binary(server_name) do
    case :persistent_term.get(@behaviour_key, nil) do
      nil ->
        enqueue({:mcp_error, server_name, error})

      sink ->
        sink.log_mcp_error.(server_name, error)
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Logs an MCP server debug `message`.
  """
  @spec log_mcp_debug(String.t(), String.t()) :: :ok
  def log_mcp_debug(server_name, message) when is_binary(server_name) and is_binary(message) do
    case :persistent_term.get(@behaviour_key, nil) do
      nil ->
        enqueue({:mcp_debug, server_name, message})

      sink ->
        sink.log_mcp_debug.(server_name, message)
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Formats a `DateTime` as a filename-safe ISO 8601 string.

  All `:` and `.` characters are replaced with `-` so the result is valid on
  all filesystems.

  ## Examples

      iex> dt = ~U[2024-01-15 10:30:00.123Z]
      iex> ClaudeCode.Utils.Log.date_to_filename(dt)
      "2024-01-15T10-30-00-123Z"
  """
  @spec date_to_filename(DateTime.t()) :: String.t()
  def date_to_filename(%DateTime{} = dt) do
    dt
    |> DateTime.to_iso8601()
    |> String.replace(~r/[:\.]/, "-")
  end

  @doc """
  Returns the display title for a log entry `log`.

  Falls back through: agent name → custom title → summary → first prompt →
  `default_title` → truncated session ID → empty string.

  The first prompt is skipped when it begins with an autonomous tick/goal tag.
  Display-unfriendly XML tags are stripped from the result.
  """
  @spec get_log_display_title(map(), String.t() | nil) :: String.t()
  def get_log_display_title(log, default_title \\ nil) when is_map(log) do
    first_prompt = Map.get(log, :first_prompt) || Map.get(log, "first_prompt")
    is_autonomous = is_binary(first_prompt) and String.starts_with?(first_prompt, "<tick>")

    stripped_first_prompt =
      if is_binary(first_prompt) do
        strip_display_tags(first_prompt)
      else
        ""
      end

    use_first_prompt = stripped_first_prompt != "" and not is_autonomous

    title =
      Map.get(log, :agent_name) ||
        Map.get(log, "agentName") ||
        Map.get(log, :custom_title) ||
        Map.get(log, "customTitle") ||
        Map.get(log, :summary) ||
        Map.get(log, "summary") ||
        (if use_first_prompt, do: stripped_first_prompt) ||
        default_title ||
        (if is_autonomous, do: "Autonomous session") ||
        truncate_session_id(Map.get(log, :session_id) || Map.get(log, "sessionId")) ||
        ""

    strip_display_tags(title) |> String.trim()
  end

  @doc """
  Resets error log state.  For testing only.
  """
  @spec reset_for_testing() :: :ok
  def reset_for_testing do
    :persistent_term.erase(@behaviour_key)
    :persistent_term.erase(@queue_key)
    :persistent_term.put(@in_memory_key, [])
    :ok
  rescue
    _ -> :ok
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec error_reporting_disabled?() :: boolean()
  defp error_reporting_disabled? do
    truthy?(System.get_env("CLAUDE_CODE_USE_BEDROCK")) or
      truthy?(System.get_env("CLAUDE_CODE_USE_VERTEX")) or
      truthy?(System.get_env("CLAUDE_CODE_USE_FOUNDRY")) or
      truthy?(System.get_env("DISABLE_ERROR_REPORTING"))
  end

  @spec truthy?(String.t() | nil) :: boolean()
  defp truthy?(nil), do: false
  defp truthy?(""), do: false
  defp truthy?("0"), do: false
  defp truthy?("false"), do: false
  defp truthy?("no"), do: false
  defp truthy?(_), do: true

  @spec add_to_in_memory_log(error_entry()) :: :ok
  defp add_to_in_memory_log(entry) do
    current = :persistent_term.get(@in_memory_key, [])

    updated =
      if length(current) >= @max_in_memory_errors do
        tl(current) ++ [entry]
      else
        current ++ [entry]
      end

    :persistent_term.put(@in_memory_key, updated)
    :ok
  end

  @spec enqueue(term()) :: :ok
  defp enqueue(event) do
    queue = :persistent_term.get(@queue_key, [])
    :persistent_term.put(@queue_key, queue ++ [event])
    :ok
  end

  @spec drain_queue() :: :ok
  defp drain_queue do
    sink = :persistent_term.get(@behaviour_key, nil)

    case {sink, :persistent_term.get(@queue_key, [])} do
      {nil, _} ->
        :ok

      {_, []} ->
        :ok

      {sink, events} ->
        :persistent_term.put(@queue_key, [])

        Enum.each(events, fn
          {:error, err} -> sink.log_error.(err)
          {:mcp_error, server, err} -> sink.log_mcp_error.(server, err)
          {:mcp_debug, server, msg} -> sink.log_mcp_debug.(server, msg)
        end)

        :ok
    end
  end

  @spec coerce_to_error(term()) :: Exception.t()
  defp coerce_to_error(%{__exception__: true} = err), do: err

  defp coerce_to_error(msg) when is_binary(msg) do
    %RuntimeError{message: msg}
  end

  defp coerce_to_error(other) do
    %RuntimeError{message: inspect(other)}
  end

  @spec strip_display_tags(String.t()) :: String.t()
  defp strip_display_tags(str) when is_binary(str) do
    # Remove known display-unfriendly XML tags used in Claude Code:
    # <ide_opened_file>, <command-name>, etc.
    Regex.replace(~r/<(?:ide_opened_file|command-name)[^>]*>.*?<\/(?:ide_opened_file|command-name)>/s, str, "")
    |> String.trim()
  end

  @spec truncate_session_id(String.t() | nil) :: String.t() | nil
  defp truncate_session_id(nil), do: nil
  defp truncate_session_id(""), do: nil
  defp truncate_session_id(id), do: String.slice(id, 0, 8)
end
