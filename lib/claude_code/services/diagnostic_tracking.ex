defmodule ClaudeCode.Services.DiagnosticTracking do
  @moduledoc """
  IDE diagnostic tracking service.

  Captures baseline LSP diagnostics before each file edit and exposes only
  *new* diagnostics (those not present in the baseline) after the edit
  completes. This gives Claude a focused signal about what broke, rather than
  the entire workspace diagnostic set.

  ## Lifecycle

  1. `handle_query_start/1` — called at the start of each query loop.
     Initialises the tracker on the first call; resets it on subsequent calls
     (each query starts with a fresh baseline).

  2. `before_file_edited/2` — called before editing a file. Captures the
     current diagnostics for that path as the baseline.

  3. `get_new_diagnostics/1` — called after edits complete. Returns only
     diagnostics that appeared after the baseline was taken.

  ## URI protocols

  The service handles three URI schemes from the IDE:
  - `file://path` — the actual saved file
  - `_claude_fs_right:path` — the unsaved (right) side of a diff view
  - `_claude_fs_left:path` — the saved (left) side of a diff view

  When both a `file://` and a `_claude_fs_right:` entry are present for the
  same path, the `_claude_fs_right:` entry is used for the comparison (it
  reflects the most recent edits before the file is saved).

  ## MCP client

  Diagnostics are fetched via the `getDiagnostics` MCP RPC call. The tracker
  holds a reference to the connected IDE MCP client. If the IDE disconnects,
  the tracker degrades gracefully and returns empty results.

  Ported from: src/services/diagnosticTracking.ts
  """

  require Logger

  @max_summary_chars 4000

  # ── Types ─────────────────────────────────────────────────────────────────

  @type severity :: :error | :warning | :info | :hint

  @type position :: %{
          required(:line) => non_neg_integer(),
          required(:character) => non_neg_integer()
        }

  @type range :: %{
          required(:start) => position(),
          required(:end) => position()
        }

  @type diagnostic :: %{
          required(:message) => String.t(),
          required(:severity) => severity(),
          required(:range) => range(),
          optional(:source) => String.t() | nil,
          optional(:code) => String.t() | nil
        }

  @type diagnostic_file :: %{
          required(:uri) => String.t(),
          required(:diagnostics) => [diagnostic()]
        }

  @type state :: %{
          initialized: boolean(),
          mcp_client: term() | nil,
          baseline: %{String.t() => [diagnostic()]},
          last_processed_timestamps: %{String.t() => integer()},
          right_file_diagnostics_state: %{String.t() => [diagnostic()]}
        }

  # ── ETS-backed singleton state ────────────────────────────────────────────

  @ets_table :diagnostic_tracking_state

  defp ensure_table do
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:named_table, :public, :set])
      set_state(initial_state())
    end

    :ok
  end

  defp initial_state do
    %{
      initialized: false,
      mcp_client: nil,
      baseline: %{},
      last_processed_timestamps: %{},
      right_file_diagnostics_state: %{}
    }
  end

  defp get_state do
    ensure_table()

    case :ets.lookup(@ets_table, :state) do
      [{:state, s}] -> s
      [] -> initial_state()
    end
  end

  defp set_state(state) do
    ensure_table()
    :ets.insert(@ets_table, {:state, state})
    state
  end

  defp update_state(fun) do
    set_state(fun.(get_state()))
  end

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Handle the start of a new query.

  - If not yet initialised and an IDE MCP client can be found in `clients`,
    initialise the tracker.
  - If already initialised, reset tracking state so each query starts clean.
  """
  @spec handle_query_start(clients :: [term()]) :: :ok
  def handle_query_start(clients) when is_list(clients) do
    state = get_state()

    if not state.initialized do
      case find_connected_ide_client(clients) do
        nil ->
          :ok

        client ->
          update_state(fn s ->
            %{s | initialized: true, mcp_client: client}
          end)

          Logger.debug("[DiagnosticTracking] Initialized with IDE client")
      end
    else
      reset()
    end

    :ok
  end

  @doc """
  Capture baseline diagnostics for a file before editing.

  Safe to call even when not initialised — returns `:ok` immediately.
  """
  @spec before_file_edited(state :: state() | nil, file_path :: String.t()) :: :ok
  def before_file_edited(_ctx \\ nil, file_path) do
    state = get_state()

    if not state.initialized or is_nil(state.mcp_client) do
      :ok
    else
      timestamp = System.os_time(:millisecond)
      normalized = normalize_file_uri(file_path)

      case call_get_diagnostics(state.mcp_client, "file://#{file_path}") do
        {:ok, files} ->
          baseline_diags =
            files
            |> Enum.find(fn f ->
              paths_equal(normalize_file_uri(f.uri), normalize_file_uri(file_path))
            end)
            |> case do
              nil -> []
              f -> f.diagnostics
            end

          update_state(fn s ->
            %{
              s
              | baseline: Map.put(s.baseline, normalized, baseline_diags),
                last_processed_timestamps:
                  Map.put(s.last_processed_timestamps, normalized, timestamp)
            }
          end)

        {:error, _} ->
          # Fail silently — IDE may not support diagnostics
          :ok
      end

      :ok
    end
  end

  @doc """
  Return new diagnostics that appeared after the baseline was captured.

  Only returns diagnostics for files that have a baseline entry (i.e. were
  passed to `before_file_edited/2`). Prefers `_claude_fs_right:` URIs when
  they are available and have changed.
  """
  @spec get_new_diagnostics(state :: state() | nil) :: [diagnostic_file()]
  def get_new_diagnostics(_ctx \\ nil) do
    state = get_state()

    if not state.initialized or is_nil(state.mcp_client) do
      []
    else
      case call_get_diagnostics(state.mcp_client, nil) do
        {:ok, all_files} ->
          compute_new_diagnostics(all_files, state)

        {:error, _} ->
          []
      end
    end
  end

  @doc """
  Reset tracking state (baselines, timestamps, right-file state) while keeping
  the service initialised.
  """
  @spec reset() :: :ok
  def reset do
    update_state(fn s ->
      %{
        s
        | baseline: %{},
          last_processed_timestamps: %{},
          right_file_diagnostics_state: %{}
      }
    end)

    :ok
  end

  @doc """
  Shut down the tracker: de-initialise and clear all state.
  """
  @spec shutdown() :: :ok
  def shutdown do
    set_state(initial_state())
    :ok
  end

  @doc """
  Format a list of diagnostic files into a human-readable summary string.

  Truncates to `#{@max_summary_chars}` characters.
  """
  @spec format_diagnostics_summary(files :: [diagnostic_file()]) :: String.t()
  def format_diagnostics_summary(files) do
    truncation_marker = "...[truncated]"

    result =
      files
      |> Enum.map(fn file ->
        filename = Path.basename(file.uri)

        diagnostics =
          file.diagnostics
          |> Enum.map(fn d ->
            sym = severity_symbol(d.severity)
            line = d.range.start.line + 1
            char = d.range.start.character + 1
            code = if d[:code], do: " [#{d.code}]", else: ""
            source = if d[:source], do: " (#{d.source})", else: ""
            "  #{sym} [Line #{line}:#{char}] #{d.message}#{code}#{source}"
          end)
          |> Enum.join("\n")

        "#{filename}:\n#{diagnostics}"
      end)
      |> Enum.join("\n\n")

    max_len = @max_summary_chars - String.length(truncation_marker)

    if String.length(result) > @max_summary_chars do
      String.slice(result, 0, max_len) <> truncation_marker
    else
      result
    end
  end

  @doc """
  Return the severity symbol for display in summary output.
  """
  @spec severity_symbol(severity :: severity()) :: String.t()
  def severity_symbol(:error), do: "x"
  def severity_symbol(:warning), do: "!"
  def severity_symbol(:info), do: "i"
  def severity_symbol(:hint), do: "*"
  def severity_symbol(_), do: "-"

  # ── Private ────────────────────────────────────────────────────────────────

  defp compute_new_diagnostics(all_files, state) do
    file_uri_files =
      all_files
      |> Enum.filter(fn f ->
        Map.has_key?(state.baseline, normalize_file_uri(f.uri)) and
          String.starts_with?(f.uri, "file://")
      end)

    right_file_map =
      all_files
      |> Enum.filter(fn f ->
        Map.has_key?(state.baseline, normalize_file_uri(f.uri)) and
          String.starts_with?(f.uri, "_claude_fs_right:")
      end)
      |> Map.new(fn f -> {normalize_file_uri(f.uri), f} end)

    {new_files, updated_right_state} =
      Enum.reduce(file_uri_files, {[], state.right_file_diagnostics_state}, fn file,
                                                                                {acc, right_state} ->
        normalized = normalize_file_uri(file.uri)
        baseline_diags = Map.get(state.baseline, normalized, [])
        right_file = Map.get(right_file_map, normalized)

        {file_to_use, new_right_state} =
          if right_file do
            prev_right = Map.get(right_state, normalized)

            if is_nil(prev_right) or not diagnostics_arrays_equal?(prev_right, right_file.diagnostics) do
              {right_file, Map.put(right_state, normalized, right_file.diagnostics)}
            else
              {file, Map.put(right_state, normalized, right_file.diagnostics)}
            end
          else
            {file, right_state}
          end

        new_diags =
          Enum.reject(file_to_use.diagnostics, fn d ->
            Enum.any?(baseline_diags, &diagnostics_equal?(&1, d))
          end)

        if new_diags != [] do
          {[%{uri: file.uri, diagnostics: new_diags} | acc], new_right_state}
        else
          {acc, new_right_state}
        end
      end)

    # Update right file state
    update_state(fn s ->
      updated_baseline =
        Enum.reduce(file_uri_files, s.baseline, fn file, b ->
          normalized = normalize_file_uri(file.uri)
          right_file = Map.get(right_file_map, normalized)

          if right_file do
            Map.put(b, normalized, right_file.diagnostics)
          else
            Map.put(b, normalized, file.diagnostics)
          end
        end)

      %{s | right_file_diagnostics_state: updated_right_state, baseline: updated_baseline}
    end)

    Enum.reverse(new_files)
  end

  defp normalize_file_uri(uri) when is_binary(uri) do
    prefixes = ["file://", "_claude_fs_right:", "_claude_fs_left:"]

    stripped =
      Enum.find_value(prefixes, uri, fn prefix ->
        if String.starts_with?(uri, prefix) do
          String.slice(uri, String.length(prefix), String.length(uri))
        end
      end)

    # Normalise case on Windows-style paths
    if :os.type() == {:win32, :nt} do
      String.downcase(stripped)
    else
      stripped
    end
  end

  defp paths_equal(a, b) do
    normalize_file_uri(a) == normalize_file_uri(b)
  end

  defp diagnostics_equal?(a, b) do
    a.message == b.message and
      a.severity == b.severity and
      Map.get(a, :source) == Map.get(b, :source) and
      Map.get(a, :code) == Map.get(b, :code) and
      a.range.start.line == b.range.start.line and
      a.range.start.character == b.range.start.character and
      a.range.end.line == b.range.end.line and
      a.range.end.character == b.range.end.character
  end

  defp diagnostics_arrays_equal?(a, b) do
    length(a) == length(b) and
      Enum.all?(a, fn da -> Enum.any?(b, &diagnostics_equal?(da, &1)) end) and
      Enum.all?(b, fn db -> Enum.any?(a, &diagnostics_equal?(db, &1)) end)
  end

  defp call_get_diagnostics(client, uri) do
    call_fn = Application.get_env(:claude_code, :ide_rpc_fn)

    params = if uri, do: %{uri: uri}, else: %{}

    if is_function(call_fn, 3) do
      try do
        case call_fn.(:getDiagnostics, params, client) do
          {:ok, result} -> {:ok, parse_diagnostic_result(result)}
          {:error, _} = err -> err
        end
      rescue
        e ->
          Logger.debug("[DiagnosticTracking] getDiagnostics failed: #{Exception.message(e)}")
          {:error, :rpc_failed}
      end
    else
      {:error, :no_rpc_fn}
    end
  end

  defp parse_diagnostic_result(result) when is_list(result) do
    text_block = Enum.find(result, fn b -> is_map(b) and b["type"] == "text" end)

    if text_block && text_block["text"] do
      case Jason.decode(text_block["text"]) do
        {:ok, parsed} when is_list(parsed) -> Enum.map(parsed, &map_to_diagnostic_file/1)
        _ -> []
      end
    else
      []
    end
  end

  defp parse_diagnostic_result(_), do: []

  defp map_to_diagnostic_file(raw) when is_map(raw) do
    %{
      uri: raw["uri"] || "",
      diagnostics: (raw["diagnostics"] || []) |> Enum.map(&map_to_diagnostic/1)
    }
  end

  defp map_to_diagnostic(raw) when is_map(raw) do
    %{
      message: raw["message"] || "",
      severity: parse_severity(raw["severity"]),
      range: parse_range(raw["range"]),
      source: raw["source"],
      code: if(raw["code"], do: to_string(raw["code"]))
    }
  end

  defp parse_severity("Error"), do: :error
  defp parse_severity("Warning"), do: :warning
  defp parse_severity("Info"), do: :info
  defp parse_severity("Hint"), do: :hint
  defp parse_severity(_), do: :info

  defp parse_range(nil), do: %{start: %{line: 0, character: 0}, end: %{line: 0, character: 0}}

  defp parse_range(%{"start" => s, "end" => e}) do
    %{
      start: %{line: s["line"] || 0, character: s["character"] || 0},
      end: %{line: e["line"] || 0, character: e["character"] || 0}
    }
  end

  defp find_connected_ide_client(clients) do
    find_fn = Application.get_env(:claude_code, :get_connected_ide_client_fn)

    if is_function(find_fn, 1) do
      find_fn.(clients)
    else
      nil
    end
  end
end
