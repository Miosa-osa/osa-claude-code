defmodule ClaudeCode.Bridge.UI do
  @moduledoc """
  Terminal UI for the bridge status display.

  Ported from: src/bridge/bridgeUI.ts

  Renders a live status block at the bottom of the terminal: connection
  state, repo/branch, session count, tool activity trail, and a QR code.
  Uses ANSI escape sequences to clear and redraw the block in-place on
  each update.

  ## State machine

  - `:idle`        — Ready, waiting for a session.
  - `:attached`    — A session is connected.
  - `:titled`      — Session has a title (single-session).
  - `:reconnecting`— Transport error, retrying.
  - `:failed`      — Non-recoverable error.

  ## Usage

      {:ok, ui} = ClaudeCode.Bridge.UI.start_link(verbose: true)
      ClaudeCode.Bridge.UI.print_banner(ui, config, environment_id)
      ClaudeCode.Bridge.UI.update_idle_status(ui)
      ClaudeCode.Bridge.UI.set_attached(ui, session_id)
  """

  use GenServer

  require Logger

  alias ClaudeCode.Bridge.StatusUtil

  # ANSI codes used in rendering
  @ansi_cursor_up "\e[%dA"
  @ansi_erase_below "\e[J"

  # Spinner frames for connecting animation
  @spinner_frames ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

  # Bridge terminal indicators
  @ready_indicator "◆"
  @failed_indicator "✗"

  # ---------------------------------------------------------------------------
  # State
  # ---------------------------------------------------------------------------

  defstruct verbose: false,
            write_fn: nil,
            # Status line tracking
            status_line_count: 0,
            # State machine
            current_state: :idle,
            current_state_text: "Ready",
            repo_name: "",
            branch: "",
            debug_log_path: "",
            # URLs
            connect_url: "",
            cached_ingress_url: "",
            cached_environment_id: "",
            active_session_url: nil,
            # QR code
            qr_lines: [],
            qr_visible: false,
            # Tool activity
            last_tool_summary: nil,
            last_tool_time: 0,
            # Session count
            session_active: 0,
            session_max: 1,
            spawn_mode: :single_session,
            spawn_mode_display: nil,
            # Per-session display info (keyed by compat session ID)
            session_display_info: %{},
            # Connecting spinner
            connecting_timer: nil,
            connecting_tick: 0

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @spec print_banner(GenServer.server(), map(), String.t()) :: :ok
  def print_banner(pid, config, environment_id) do
    GenServer.call(pid, {:print_banner, config, environment_id})
  end

  @spec log_session_start(GenServer.server(), String.t(), String.t()) :: :ok
  def log_session_start(pid, session_id, prompt) do
    GenServer.call(pid, {:log_session_start, session_id, prompt})
  end

  @spec log_session_complete(GenServer.server(), String.t(), non_neg_integer()) :: :ok
  def log_session_complete(pid, session_id, duration_ms) do
    GenServer.call(pid, {:log_session_complete, session_id, duration_ms})
  end

  @spec log_session_failed(GenServer.server(), String.t(), String.t()) :: :ok
  def log_session_failed(pid, session_id, error) do
    GenServer.call(pid, {:log_session_failed, session_id, error})
  end

  @spec log_status(GenServer.server(), String.t()) :: :ok
  def log_status(pid, message) do
    GenServer.call(pid, {:log_status, message})
  end

  @spec log_verbose(GenServer.server(), String.t()) :: :ok
  def log_verbose(pid, message) do
    GenServer.call(pid, {:log_verbose, message})
  end

  @spec log_error(GenServer.server(), String.t()) :: :ok
  def log_error(pid, message) do
    GenServer.call(pid, {:log_error, message})
  end

  @spec log_reconnected(GenServer.server(), non_neg_integer()) :: :ok
  def log_reconnected(pid, disconnected_ms) do
    GenServer.call(pid, {:log_reconnected, disconnected_ms})
  end

  @spec set_repo_info(GenServer.server(), String.t(), String.t()) :: :ok
  def set_repo_info(pid, repo, branch) do
    GenServer.call(pid, {:set_repo_info, repo, branch})
  end

  @spec set_debug_log_path(GenServer.server(), String.t()) :: :ok
  def set_debug_log_path(pid, path) do
    GenServer.call(pid, {:set_debug_log_path, path})
  end

  @spec update_idle_status(GenServer.server()) :: :ok
  def update_idle_status(pid), do: GenServer.call(pid, :update_idle_status)

  @spec set_attached(GenServer.server(), String.t()) :: :ok
  def set_attached(pid, session_id), do: GenServer.call(pid, {:set_attached, session_id})

  @spec update_reconnecting_status(GenServer.server(), String.t(), String.t()) :: :ok
  def update_reconnecting_status(pid, delay_str, elapsed_str) do
    GenServer.call(pid, {:update_reconnecting_status, delay_str, elapsed_str})
  end

  @spec update_failed_status(GenServer.server(), String.t()) :: :ok
  def update_failed_status(pid, error), do: GenServer.call(pid, {:update_failed_status, error})

  @spec update_session_status(GenServer.server(), String.t(), String.t(), map(), [String.t()]) ::
          :ok
  def update_session_status(pid, session_id, elapsed, activity, trail) do
    GenServer.call(pid, {:update_session_status, session_id, elapsed, activity, trail})
  end

  @spec clear_status(GenServer.server()) :: :ok
  def clear_status(pid), do: GenServer.call(pid, :clear_status)

  @spec toggle_qr(GenServer.server()) :: :ok
  def toggle_qr(pid), do: GenServer.call(pid, :toggle_qr)

  @spec update_session_count(GenServer.server(), non_neg_integer(), pos_integer(), atom()) :: :ok
  def update_session_count(pid, active, max, mode) do
    GenServer.call(pid, {:update_session_count, active, max, mode})
  end

  @spec set_spawn_mode_display(GenServer.server(), atom() | nil) :: :ok
  def set_spawn_mode_display(pid, mode), do: GenServer.call(pid, {:set_spawn_mode_display, mode})

  @spec add_session(GenServer.server(), String.t(), String.t()) :: :ok
  def add_session(pid, session_id, url), do: GenServer.call(pid, {:add_session, session_id, url})

  @spec update_session_activity(GenServer.server(), String.t(), map()) :: :ok
  def update_session_activity(pid, session_id, activity) do
    GenServer.call(pid, {:update_session_activity, session_id, activity})
  end

  @spec set_session_title(GenServer.server(), String.t(), String.t()) :: :ok
  def set_session_title(pid, session_id, title) do
    GenServer.call(pid, {:set_session_title, session_id, title})
  end

  @spec remove_session(GenServer.server(), String.t()) :: :ok
  def remove_session(pid, session_id), do: GenServer.call(pid, {:remove_session, session_id})

  @spec refresh_display(GenServer.server()) :: :ok
  def refresh_display(pid), do: GenServer.call(pid, :refresh_display)

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    verbose = Keyword.get(opts, :verbose, false)
    write_fn = Keyword.get(opts, :write, &default_write/1)

    state = %__MODULE__{verbose: verbose, write_fn: write_fn}
    {:ok, state}
  end

  @impl GenServer
  def handle_call({:print_banner, config, environment_id}, _from, state) do
    ingress_url = config[:session_ingress_url] || ""
    connect_url = StatusUtil.build_connect_url(environment_id, ingress_url)

    if state.verbose do
      write(state, "Remote Control\n")

      if config[:spawn_mode] != :single_session do
        write(state, "Spawn mode: #{config[:spawn_mode]}\n")
        write(state, "Max concurrent sessions: #{config[:max_sessions]}\n")
      end

      write(state, "Environment ID: #{environment_id}\n")
    end

    if config[:sandbox] do
      write(state, "Sandbox: Enabled\n")
    end

    write(state, "\n")

    new_state = %{
      state
      | cached_ingress_url: ingress_url,
        cached_environment_id: environment_id,
        connect_url: connect_url
    }

    new_state = start_connecting(new_state)
    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:log_session_start, session_id, prompt}, _from, state) do
    if state.verbose do
      short = StatusUtil.truncate_to_width(prompt, 80)
      print_log(state, "[#{StatusUtil.timestamp()}] Session started: \"#{short}\" (#{session_id})\n")
    end

    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call({:log_session_complete, session_id, duration_ms}, _from, state) do
    print_log(
      state,
      "[#{StatusUtil.timestamp()}] Session completed (#{StatusUtil.format_duration(duration_ms)}) #{session_id}\n"
    )

    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call({:log_session_failed, session_id, error}, _from, state) do
    print_log(state, "[#{StatusUtil.timestamp()}] Session failed: #{error} #{session_id}\n")
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call({:log_status, message}, _from, state) do
    print_log(state, "[#{StatusUtil.timestamp()}] #{message}\n")
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call({:log_verbose, message}, _from, state) do
    if state.verbose do
      print_log(state, "[#{StatusUtil.timestamp()}] #{message}\n")
    end

    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call({:log_error, message}, _from, state) do
    print_log(state, "[#{StatusUtil.timestamp()}] Error: #{message}\n")
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call({:log_reconnected, disconnected_ms}, _from, state) do
    print_log(
      state,
      "[#{StatusUtil.timestamp()}] Reconnected after #{StatusUtil.format_duration(disconnected_ms)}\n"
    )

    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call({:set_repo_info, repo, branch}, _from, state) do
    {:reply, :ok, %{state | repo_name: repo, branch: branch}}
  end

  @impl GenServer
  def handle_call({:set_debug_log_path, path}, _from, state) do
    {:reply, :ok, %{state | debug_log_path: path}}
  end

  @impl GenServer
  def handle_call(:update_idle_status, _from, state) do
    state = stop_connecting(state)

    new_state = %{
      state
      | current_state: :idle,
        current_state_text: "Ready",
        last_tool_summary: nil,
        last_tool_time: 0,
        active_session_url: nil
    }

    new_state = render_status_line(new_state)
    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:set_attached, session_id}, _from, state) do
    state = stop_connecting(state)

    new_state = %{
      state
      | current_state: :attached,
        current_state_text: "Connected",
        last_tool_summary: nil,
        last_tool_time: 0
    }

    new_state =
      if state.session_max <= 1 do
        active_session_url =
          StatusUtil.build_session_url(
            session_id,
            state.cached_environment_id,
            state.cached_ingress_url
          )

        %{new_state | active_session_url: active_session_url}
      else
        new_state
      end

    new_state = render_status_line(new_state)
    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:update_reconnecting_status, delay_str, elapsed_str}, _from, state) do
    state = stop_connecting(state)
    state = clear_status_lines(state)
    new_state = %{state | current_state: :reconnecting}

    frame = Enum.at(@spinner_frames, rem(new_state.connecting_tick, length(@spinner_frames)))
    new_state = %{new_state | connecting_tick: new_state.connecting_tick + 1}

    line =
      "#{frame} Reconnecting · retrying in #{delay_str} · disconnected #{elapsed_str}\n"

    new_state = write_status(new_state, line)
    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:update_failed_status, error}, _from, state) do
    state = stop_connecting(state)
    state = clear_status_lines(state)
    new_state = %{state | current_state: :failed}

    suffix = build_suffix(new_state)
    new_state = write_status(new_state, "#{@failed_indicator} Remote Control Failed#{suffix}\n")
    new_state = write_status(new_state, "#{StatusUtil.failed_footer_text()}\n")

    new_state =
      if error != "" do
        write_status(new_state, "#{error}\n")
      else
        new_state
      end

    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:update_session_status, _session_id, _elapsed, activity, _trail}, _from, state) do
    new_state =
      if activity[:type] == :tool_start do
        %{state | last_tool_summary: activity[:summary], last_tool_time: System.system_time(:millisecond)}
      else
        state
      end

    new_state = render_status_line(new_state)
    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call(:clear_status, _from, state) do
    state = stop_connecting(state)
    new_state = clear_status_lines(state)
    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call(:toggle_qr, _from, state) do
    new_state = render_status_line(%{state | qr_visible: !state.qr_visible})
    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:update_session_count, active, max, mode}, _from, state) do
    if state.session_active == active and state.session_max == max and state.spawn_mode == mode do
      {:reply, :ok, state}
    else
      {:reply, :ok, %{state | session_active: active, session_max: max, spawn_mode: mode}}
    end
  end

  @impl GenServer
  def handle_call({:set_spawn_mode_display, mode}, _from, state) do
    new_state = %{state | spawn_mode_display: mode}

    new_state =
      if mode do
        %{new_state | spawn_mode: mode}
      else
        new_state
      end

    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:add_session, session_id, url}, _from, state) do
    info = Map.get(state.session_display_info, session_id, %{})
    updated = Map.put(state.session_display_info, session_id, Map.put(info, :url, url))
    {:reply, :ok, %{state | session_display_info: updated}}
  end

  @impl GenServer
  def handle_call({:update_session_activity, session_id, activity}, _from, state) do
    case Map.get(state.session_display_info, session_id) do
      nil ->
        {:reply, :ok, state}

      info ->
        updated = Map.put(state.session_display_info, session_id, Map.put(info, :activity, activity))
        {:reply, :ok, %{state | session_display_info: updated}}
    end
  end

  @impl GenServer
  def handle_call({:set_session_title, session_id, title}, _from, state) do
    case Map.get(state.session_display_info, session_id) do
      nil ->
        {:reply, :ok, state}

      info ->
        updated_info = Map.put(info, :title, title)
        new_display = Map.put(state.session_display_info, session_id, updated_info)

        new_state = %{state | session_display_info: new_display}

        new_state =
          if state.current_state not in [:reconnecting, :failed] and state.session_max == 1 do
            %{
              new_state
              | current_state: :titled,
                current_state_text: StatusUtil.truncate_to_width(title, 40)
            }
          else
            new_state
          end

        new_state =
          if state.current_state not in [:reconnecting, :failed] do
            render_status_line(new_state)
          else
            new_state
          end

        {:reply, :ok, new_state}
    end
  end

  @impl GenServer
  def handle_call({:remove_session, session_id}, _from, state) do
    {:reply, :ok, %{state | session_display_info: Map.delete(state.session_display_info, session_id)}}
  end

  @impl GenServer
  def handle_call(:refresh_display, _from, state) do
    new_state =
      if state.current_state not in [:reconnecting, :failed] do
        render_status_line(state)
      else
        state
      end

    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_info(:spinner_tick, state) do
    new_state = %{state | connecting_tick: state.connecting_tick + 1}
    new_state = render_connecting_line(new_state)
    {:noreply, new_state}
  end

  # ---------------------------------------------------------------------------
  # Private rendering helpers
  # ---------------------------------------------------------------------------

  defp render_status_line(%{current_state: state} = s) when state in [:reconnecting, :failed] do
    s
  end

  defp render_status_line(state) do
    state = clear_status_lines(state)
    is_idle = state.current_state == :idle

    # QR code above the status line
    state =
      if state.qr_visible do
        Enum.reduce(state.qr_lines, state, fn line, acc ->
          write_status(acc, "#{line}\n")
        end)
      else
        state
      end

    indicator = @ready_indicator
    state_text = state.current_state_text
    suffix = build_suffix(state)

    state =
      if System.get_env("USER_TYPE") == "ant" and state.debug_log_path != "" do
        write_status(state, "[ANT-ONLY] Logs: #{state.debug_log_path}\n")
      else
        state
      end

    state = write_status(state, "#{indicator} #{state_text}#{suffix}\n")

    # Session count (multi-session)
    state =
      if state.session_max > 1 do
        mode_hint =
          case state.spawn_mode do
            :worktree -> "New sessions will be created in an isolated worktree"
            _ -> "New sessions will be created in the current directory"
          end

        state =
          write_status(state, "    Capacity: #{state.session_active}/#{state.session_max} · #{mode_hint}\n")

        Enum.reduce(state.session_display_info, state, fn {_id, info}, acc ->
          title_text =
            case info[:title] do
              nil -> "Attached"
              t -> StatusUtil.truncate_to_width(t, 35)
            end

          act = info[:activity]
          show_act = act && act[:type] not in [:result, :error]

          act_text =
            if show_act do
              " #{StatusUtil.truncate_to_width(act[:summary], 40)}"
            else
              ""
            end

          write_status(acc, "    #{title_text}#{act_text}\n")
        end)
      else
        state
      end

    # Mode line for single-slot modes
    state =
      if state.session_max == 1 do
        mode_text =
          case state.spawn_mode do
            :single_session -> "Single session · exits when complete"
            :worktree -> "Capacity: #{state.session_active}/1 · New sessions will be created in an isolated worktree"
            _ -> "Capacity: #{state.session_active}/1 · New sessions will be created in the current directory"
          end

        write_status(state, "    #{mode_text}\n")
      else
        state
      end

    # Tool activity line
    state =
      if state.session_max == 1 and not is_idle and state.last_tool_summary and
           System.system_time(:millisecond) - state.last_tool_time <
             StatusUtil.tool_display_expiry_ms() do
        write_status(state, "  #{StatusUtil.truncate_to_width(state.last_tool_summary, 60)}\n")
      else
        state
      end

    # Footer
    url = state.active_session_url || state.connect_url

    if url != "" do
      footer_text =
        if is_idle do
          StatusUtil.idle_footer_text(url)
        else
          StatusUtil.active_footer_text(url)
        end

      qr_hint =
        if state.qr_visible do
          "space to hide QR code"
        else
          "space to show QR code"
        end

      toggle_hint =
        if state.spawn_mode_display do
          " · w to toggle spawn mode"
        else
          ""
        end

      state = write_status(state, "\n")
      state = write_status(state, "#{footer_text}\n")
      write_status(state, "#{qr_hint}#{toggle_hint}\n")
    else
      state
    end
  end

  defp render_connecting_line(state) do
    state = clear_status_lines(state)
    frame = Enum.at(@spinner_frames, rem(state.connecting_tick, length(@spinner_frames)))

    suffix = build_suffix(state)
    write_status(state, "#{frame} Connecting#{suffix}\n")
  end

  defp build_suffix(state) do
    suffix =
      if state.repo_name != "" do
        " · #{state.repo_name}"
      else
        ""
      end

    if state.branch != "" and state.spawn_mode != :worktree do
      suffix <> " · #{state.branch}"
    else
      suffix
    end
  end

  defp write_status(state, text) do
    write(state, text)
    line_count = count_visual_lines(text)
    %{state | status_line_count: state.status_line_count + line_count}
  end

  defp clear_status_lines(%{status_line_count: 0} = state), do: state

  defp clear_status_lines(state) do
    write(state, :io_lib.format(@ansi_cursor_up, [state.status_line_count]))
    write(state, @ansi_erase_below)
    %{state | status_line_count: 0}
  end

  defp print_log(state, line) do
    state = clear_status_lines(state)
    write(state, line)
  end

  defp write(state, text) when is_list(text), do: write(state, IO.iodata_to_binary(text))

  defp write(state, text) do
    state.write_fn.(text)
  end

  defp start_connecting(state) do
    state = stop_connecting(state)
    state = render_connecting_line(state)
    timer = Process.send_after(self(), :spinner_tick, StatusUtil.shimmer_interval_ms())
    %{state | connecting_timer: timer}
  end

  defp stop_connecting(%{connecting_timer: nil} = state), do: state

  defp stop_connecting(state) do
    if state.connecting_timer do
      Process.cancel_timer(state.connecting_timer)
    end

    %{state | connecting_timer: nil}
  end

  defp count_visual_lines(text) do
    cols = 80
    logical_lines = String.split(text, "\n")

    count =
      Enum.sum(
        Enum.map(logical_lines, fn line ->
          if line == "" do
            1
          else
            width = byte_size(line)
            max(1, div(width + cols - 1, cols))
          end
        end)
      )

    # Trailing \n: cursor sits at start of next line, not a new visual row
    if String.ends_with?(text, "\n"), do: count - 1, else: count
  end

  defp default_write(text), do: IO.write(text)
end
