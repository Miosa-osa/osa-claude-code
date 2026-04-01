defmodule ClaudeCode.Keybindings.LoadUserBindings do
  @moduledoc """
  User keybinding configuration loader with hot-reload support.

  Ported from: src/keybindings/loadUserBindings.ts

  Loads keybindings from `~/.claude/keybindings.json` (or the path given by
  `ClaudeCode.Config.keybindings_path/0`) and provides both synchronous
  (initial render) and asynchronous (hot-reload) access.

  The file is expected to contain a JSON object with a `"bindings"` array:

      { "bindings": [ { "context": "Chat", "bindings": { ... } } ] }

  User bindings are appended after the defaults, so they override defaults
  through last-binding-wins resolution in the resolver.

  ## GenServer state

  This module is a GenServer.  Start it once (typically in your supervision
  tree) before calling `load_sync/0` or subscribing to changes.

  The watcher uses `:fs` (inotify/kqueue) if available; it falls back to
  polling via `FileSystem` in the OTP application if configured.
  """

  use GenServer
  require Logger

  alias ClaudeCode.Keybindings.DefaultBindings
  alias ClaudeCode.Keybindings.Parser
  alias ClaudeCode.Keybindings.Types
  alias ClaudeCode.Keybindings.Validate

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Result of loading keybindings."
  @type load_result :: %{
          bindings: [Types.parsed_binding()],
          warnings: [Validate.keybinding_warning()]
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc "Start the loader GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Return the path to the user keybindings file."
  @spec keybindings_path() :: String.t()
  def keybindings_path do
    config_home = System.get_env("CLAUDE_CONFIG_HOME") || Path.join(System.user_home!(), ".claude")
    Path.join(config_home, "keybindings.json")
  end

  @doc """
  Load keybindings synchronously, using cache when available.

  Returns only the parsed bindings list (without warnings).

  Mirrors `loadKeybindingsSync` in `src/keybindings/loadUserBindings.ts`.
  """
  @spec load_sync() :: [Types.parsed_binding()]
  def load_sync do
    result = load_sync_with_warnings()
    result.bindings
  end

  @doc """
  Load keybindings synchronously, returning bindings + warnings.

  Uses the GenServer cache when the server is running; falls back to a
  direct file read if the server is not available.

  Mirrors `loadKeybindingsSyncWithWarnings` in `src/keybindings/loadUserBindings.ts`.
  """
  @spec load_sync_with_warnings() :: load_result()
  def load_sync_with_warnings do
    try do
      GenServer.call(__MODULE__, :get_cached, 5_000)
    catch
      :exit, _ -> load_from_disk_sync()
    end
  end

  @doc """
  Asynchronously load keybindings from disk.

  Returns `{:ok, result}` where `result` is a `load_result()`.

  Mirrors `loadKeybindings` in `src/keybindings/loadUserBindings.ts`.
  """
  @spec load_async() :: {:ok, load_result()}
  def load_async do
    {:ok, load_from_disk_sync()}
  end

  @doc """
  Get cached validation warnings (empty list if not yet loaded).

  Mirrors `getCachedKeybindingWarnings` in `src/keybindings/loadUserBindings.ts`.
  """
  @spec cached_warnings() :: [Validate.keybinding_warning()]
  def cached_warnings do
    try do
      GenServer.call(__MODULE__, :get_warnings, 5_000)
    catch
      :exit, _ -> []
    end
  end

  @doc """
  Subscribe to keybinding changes.

  The calling process will receive `{:keybindings_changed, load_result()}`
  messages when the user keybindings file is modified.

  Returns `:ok`.
  """
  @spec subscribe() :: :ok
  def subscribe do
    GenServer.cast(__MODULE__, {:subscribe, self()})
  end

  @doc """
  Reset internal state (for testing).

  Mirrors `resetKeybindingLoaderForTesting` in `src/keybindings/loadUserBindings.ts`.
  """
  @spec reset_for_testing() :: :ok
  def reset_for_testing do
    GenServer.call(__MODULE__, :reset)
  end

  # ── GenServer callbacks ────────────────────────────────────────────────────

  @impl GenServer
  def init(_opts) do
    result = load_from_disk_sync()

    path = keybindings_path()
    dir = Path.dirname(path)

    # Set up file watching if the config directory exists.
    watch_ref =
      if File.dir?(dir) do
        setup_file_watch(path)
      else
        nil
      end

    {:ok,
     %{
       cached_bindings: result.bindings,
       cached_warnings: result.warnings,
       subscribers: [],
       watch_ref: watch_ref
     }}
  end

  @impl GenServer
  def handle_call(:get_cached, _from, state) do
    {:reply, %{bindings: state.cached_bindings, warnings: state.cached_warnings}, state}
  end

  def handle_call(:get_warnings, _from, state) do
    {:reply, state.cached_warnings, state}
  end

  def handle_call(:reset, _from, state) do
    # Cancel existing watcher if any.
    if state.watch_ref, do: stop_file_watch(state.watch_ref)

    result = load_from_disk_sync()
    {:reply, :ok, %{state | cached_bindings: result.bindings, cached_warnings: result.warnings}}
  end

  @impl GenServer
  def handle_cast({:subscribe, pid}, state) do
    # Monitor so we can clean up when subscriber exits.
    Process.monitor(pid)
    {:noreply, %{state | subscribers: [pid | state.subscribers]}}
  end

  @impl GenServer
  def handle_info({:file_event, _watcher, {path, _events}}, state) do
    Logger.debug("[keybindings] Detected change to #{path}")
    result = load_from_disk_sync()
    new_state = %{state | cached_bindings: result.bindings, cached_warnings: result.warnings}
    notify_subscribers(new_state.subscribers, result)
    {:noreply, new_state}
  end

  def handle_info({:file_event, _watcher, :stop}, state), do: {:noreply, state}

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply, %{state | subscribers: List.delete(state.subscribers, pid)}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private helpers ────────────────────────────────────────────────────────

  defp default_parsed_bindings do
    Parser.parse_bindings(DefaultBindings.default_bindings())
  end

  defp load_from_disk_sync do
    defaults = default_parsed_bindings()
    path = keybindings_path()

    case File.read(path) do
      {:error, :enoent} ->
        %{bindings: defaults, warnings: []}

      {:error, reason} ->
        Logger.debug("[keybindings] Error reading #{path}: #{inspect(reason)}")
        %{
          bindings: defaults,
          warnings: [
            %{
              type: :parse_error,
              severity: :error,
              message: "Failed to read keybindings.json: #{inspect(reason)}",
              key: nil,
              context: nil,
              action: nil,
              suggestion: nil
            }
          ]
        }

      {:ok, content} ->
        parse_content(content, defaults, path)
    end
  end

  defp parse_content(content, defaults, path) do
    case Jason.decode(content) do
      {:error, reason} ->
        Logger.debug("[keybindings] JSON parse error in #{path}: #{inspect(reason)}")
        %{
          bindings: defaults,
          warnings: [
            %{
              type: :parse_error,
              severity: :error,
              message: "Failed to parse keybindings.json: #{inspect(reason)}",
              key: nil,
              context: nil,
              action: nil,
              suggestion: nil
            }
          ]
        }

      {:ok, parsed} ->
        extract_user_blocks(parsed, content, defaults)
    end
  end

  defp extract_user_blocks(parsed, content, defaults) do
    user_blocks =
      if is_map(parsed) and Map.has_key?(parsed, "bindings") do
        parsed["bindings"]
      else
        nil
      end

    if is_nil(user_blocks) do
      %{
        bindings: defaults,
        warnings: [
          %{
            type: :parse_error,
            severity: :error,
            message: "keybindings.json must have a \"bindings\" array",
            key: nil,
            context: nil,
            action: nil,
            suggestion: "Use format: { \"bindings\": [ ... ] }"
          }
        ]
      }
    else
      merge_user_blocks(user_blocks, content, defaults)
    end
  end

  defp merge_user_blocks(user_blocks, content, defaults) do
    if not (is_list(user_blocks) and keybinding_block_list?(user_blocks)) do
      error_msg =
        if not is_list(user_blocks) do
          "\"bindings\" must be an array"
        else
          "keybindings.json contains invalid block structure"
        end

      suggestion =
        if not is_list(user_blocks) do
          "Set \"bindings\" to an array of keybinding blocks"
        else
          "Each block must have \"context\" (string) and \"bindings\" (object)"
        end

      %{
        bindings: defaults,
        warnings: [
          %{
            type: :parse_error,
            severity: :error,
            message: error_msg,
            key: nil,
            context: nil,
            action: nil,
            suggestion: suggestion
          }
        ]
      }
    else
      # Normalise string-keyed maps to atom-keyed structs for parser.
      normalized_blocks =
        Enum.map(user_blocks, fn block ->
          bindings_raw = block["bindings"] || %{}
          %{
            context: block["context"],
            bindings:
              Enum.into(bindings_raw, %{}, fn {k, v} -> {k, v} end)
          }
        end)

      user_parsed = Parser.parse_bindings(normalized_blocks)
      merged = defaults ++ user_parsed

      dup_key_warnings = Validate.check_duplicate_keys_in_json(content)
      validation_warnings = Validate.validate_bindings(normalized_blocks, merged)

      all_warnings = dup_key_warnings ++ validation_warnings

      if all_warnings != [] do
        Logger.debug("[keybindings] Found #{length(all_warnings)} validation issue(s)")
      end

      %{bindings: merged, warnings: all_warnings}
    end
  end

  defp keybinding_block_list?(list) do
    Enum.all?(list, fn item ->
      is_map(item) and
        is_binary(Map.get(item, "context")) and
        is_map(Map.get(item, "bindings"))
    end)
  end

  defp notify_subscribers(subscribers, result) do
    Enum.each(subscribers, fn pid ->
      send(pid, {:keybindings_changed, result})
    end)
  end

  defp setup_file_watch(path) do
    # Use FileSystem library if available; otherwise return nil.
    # FileSystem must be started separately in the supervision tree.
    try do
      {:ok, pid} = FileSystem.start_link(dirs: [Path.dirname(path)])
      FileSystem.subscribe(pid)
      pid
    rescue
      _ -> nil
    end
  end

  defp stop_file_watch(pid) when is_pid(pid) do
    try do
      GenServer.stop(pid)
    catch
      _, _ -> :ok
    end
  end

  defp stop_file_watch(_), do: :ok
end
