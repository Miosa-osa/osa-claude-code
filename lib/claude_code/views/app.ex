defmodule ClaudeCode.Views.App do
  @moduledoc """
  Top-level term_ui application entry point.

  Ported from: src/entrypoints/cli.tsx (screen routing), src/screens/REPL.tsx (main screen),
  src/screens/ResumeConversation.tsx (resume flow).

  This module is the root Elm component that the `TermUI.Runtime` runs. It is
  responsible for:

  1. **Screen routing** — deciding which child screen is active
     - `:repl`    — the main REPL (default after startup)
     - `:resume`  — the session-resume picker
     - `:doctor`  — the system-diagnostics screen

  2. **Global keyboard shortcuts** that work on any screen
     - `Ctrl+C` (double): exit the application
     - `Ctrl+Z`: suspend (SIGTSTP)

  3. **Global state** — wraps the child component state with app-level fields:
     - which screen is showing
     - pending exit flow
     - terminal dimensions

  4. **Starting the runtime** — `App.start/1` is the public entry called by
     `ClaudeCode.CLI` once startup checks pass. It initialises the TermUI
     runtime with this module as the root component.

  ## State machine

       :resume ──(select)──> :repl
       :repl   ──(/doctor)─> :doctor ──(done)──> :repl
       :repl   ──(/resume)─> :resume ──(select)─> :repl
       :repl   ──(Ctrl+C×2)─> :exiting ──(confirm)──> exit

  ## Usage

      # Called by ClaudeCode.CLI after startup completes
      ClaudeCode.Views.App.start(
        resume: false,
        initial_messages: [],
        model: "claude-sonnet-4-6",
        permission_mode: :default,
        width: 120,
        height: 40,
        debug: false
      )
  """

  use TermUI.Elm

  alias ClaudeCode.Views.Doctor, as: DoctorView
  alias ClaudeCode.Views.REPL
  alias ClaudeCode.Views.Resume, as: ResumeView
  alias TermUI.Component.RenderNode
  alias TermUI.Event
  alias TermUI.Runtime
  alias TermUI.Style

  # ── Styles ─────────────────────────────────────────────────────────────────

  @style_exit_banner Style.new() |> Style.fg(:yellow) |> Style.bold()
  @style_muted Style.new() |> Style.fg(:bright_black)
  @style_error Style.new() |> Style.fg(:red) |> Style.bold()

  # Window between two Ctrl+C presses that triggers the exit flow.
  # Matches the TypeScript source (1500 ms).
  @ctrl_c_double_window_ms 1500

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Starts the TermUI runtime with the App as the root component.

  This is the **only public entry point** used by `ClaudeCode.CLI`.

  Options (keyword list):

  - `:resume`              — boolean, open the resume picker instead of blank REPL
  - `:resume_session_id`   — String.t | nil, specific session to resume
  - `:initial_messages`    — `[map()]`, pre-populated messages
  - `:model`               — model ID string (default: `"claude-sonnet-4-6"`)
  - `:permission_mode`     — atom (default: `:default`)
  - `:fast_mode`           — boolean
  - `:effort_value`        — atom or nil
  - `:disabled`            — boolean, hide prompt
  - `:vim_mode_enabled`    — boolean
  - `:debug`               — boolean
  - `:width`               — initial terminal width (default: `80`)
  - `:height`              — initial terminal height (default: `24`)

  Blocks until the application exits.
  """
  @spec start(keyword()) :: :ok | {:error, term()}
  def start(opts \\ []) do
    case Runtime.start_link(root: __MODULE__, opts: opts) do
      {:ok, runtime} ->
        # Block the caller — Runtime.start_link is non-blocking, but the
        # CLI process should stay alive until the user exits.
        ref = Process.monitor(runtime)

        receive do
          {:DOWN, ^ref, :process, _pid, _reason} -> :ok
        end

      {:error, _} = err ->
        err
    end
  end

  # ── init/1 ─────────────────────────────────────────────────────────────────

  @impl TermUI.Elm
  def init(opts) do
    resume = Keyword.get(opts, :resume, false)
    initial_screen = if resume, do: :resume, else: :repl

    # Build child state
    repl_state = REPL.init(opts)

    resume_state = %{
      logs: [],
      loading: resume,
      resuming: false,
      selected_index: 0,
      scroll_offset: 0,
      show_all_projects: false,
      cross_project_command: nil,
      filter_by_pr: Keyword.get(opts, :filter_by_pr),
      width: Keyword.get(opts, :width, 80)
    }

    doctor_state = %{
      diagnostic: nil,
      agent_info: nil,
      context_warnings: nil,
      version_lock_info: nil,
      tools: [],
      plugin_errors: [],
      errors_excluding_mcp: [],
      env_validation_errors: [],
      updates_channel: "latest",
      latest_version: nil,
      stable_version: nil,
      version_fetch_failed: false
    }

    %{
      # ── Screen routing ────────────────────────────────────────────────────
      screen: initial_screen,

      # ── Child component states ────────────────────────────────────────────
      repl: repl_state,
      resume: resume_state,
      doctor: doctor_state,

      # ── Terminal dimensions ───────────────────────────────────────────────
      width: Keyword.get(opts, :width, 80),
      height: Keyword.get(opts, :height, 24),

      # ── Exit flow ─────────────────────────────────────────────────────────
      exit_pending: false,
      last_ctrl_c_at: nil,
      exit_reason: nil,

      # ── Debug ─────────────────────────────────────────────────────────────
      debug: Keyword.get(opts, :debug, false)
    }
  end

  # ── event_to_msg/2 ─────────────────────────────────────────────────────────

  @impl TermUI.Elm

  # Global resize — always handled at the App level
  def event_to_msg(%Event.Resize{width: w, height: h}, _state) do
    {:msg, {:resize, w, h}}
  end

  # Ctrl+C handling at the App level (double-press exit)
  def event_to_msg(%Event.Key{key: :ctrl_c}, state) do
    now = :os.system_time(:millisecond)
    last = state.last_ctrl_c_at

    if last && now - last <= @ctrl_c_double_window_ms do
      {:msg, :exit_confirmed}
    else
      # Forward cancel to child and record timestamp for double-press detection
      {:msg, {:app_ctrl_c, now}}
    end
  end

  # Route all other events to the active child screen
  def event_to_msg(event, state) do
    case state.screen do
      :repl ->
        case REPL.event_to_msg(event, state.repl) do
          {:msg, msg} -> {:msg, {:repl, msg}}
          :ignore -> :ignore
          :propagate -> :propagate
        end

      :resume ->
        route_resume_event(event, state)

      :doctor ->
        route_doctor_event(event, state)
    end
  end

  # ── update/2 ───────────────────────────────────────────────────────────────

  @impl TermUI.Elm

  # ── App-level: resize ─────────────────────────────────────────────────────

  def update({:resize, w, h}, state) do
    new_repl = update_child_state(state.repl, REPL, {:resize, w, h})
    new_resume = %{state.resume | width: w}

    {%{state | width: w, height: h, repl: new_repl, resume: new_resume}, []}
  end

  # ── App-level: exit ───────────────────────────────────────────────────────

  def update(:exit_confirmed, state) do
    new_state = %{state | exit_pending: true, exit_reason: :user_exit}
    {new_state, [{:exit, 0}]}
  end

  def update({:app_ctrl_c, timestamp}, state) do
    new_state = %{state | last_ctrl_c_at: timestamp}

    # Also forward cancel to the active child (clears input / aborts query)
    child_msg = if state.screen == :repl, do: :cancel, else: nil

    new_repl =
      if child_msg && state.screen == :repl do
        update_child_state(state.repl, REPL, child_msg)
      else
        state.repl
      end

    {%{new_state | repl: new_repl}, []}
  end

  # ── Screen routing: switch to doctor ────────────────────────────────────

  def update(:show_doctor, state) do
    # Kick off async diagnostic loading
    cmd = {:load_doctor_info}
    {%{state | screen: :doctor}, [cmd]}
  end

  def update(:hide_doctor, state) do
    {%{state | screen: :repl}, []}
  end

  def update({:doctor_loaded, info}, state) do
    new_doctor = Map.merge(state.doctor, info)
    {%{state | doctor: new_doctor}, []}
  end

  # ── Screen routing: switch to resume ─────────────────────────────────────

  def update(:show_resume, state) do
    new_resume = %{state.resume | loading: true, logs: [], selected_index: 0}
    cmd = {:load_session_logs, state.repl.working_directory || File.cwd!()}
    {%{state | screen: :resume, resume: new_resume}, [cmd]}
  end

  def update({:resume_logs_loaded, logs}, state) do
    new_resume = %{state.resume | logs: logs, loading: false}
    {%{state | resume: new_resume}, []}
  end

  def update({:resume_session_selected, session_log}, state) do
    new_resume = %{state.resume | resuming: true}
    cmd = {:load_resume_conversation, session_log}
    {%{state | resume: new_resume}, [cmd]}
  end

  def update({:resume_loaded, resume_data}, state) do
    messages = Map.get(resume_data, :messages, [])

    new_repl = %{state.repl | messages: messages, conversation_id: nil}

    {%{state | screen: :repl, repl: new_repl, resume: reset_resume_state(state.resume)}, []}
  end

  def update(:resume_cancelled, state) do
    if state.resume.resuming or not Enum.empty?(state.resume.logs) do
      # Was shown mid-session from /resume command — go back to REPL
      {%{state | screen: :repl}, []}
    else
      # Was the startup resume picker — exit entirely
      {state, [{:exit, 1}]}
    end
  end

  # ── Resume screen navigation ──────────────────────────────────────────────

  def update({:resume, :nav_up}, state) do
    new_idx = max(0, state.resume.selected_index - 1)
    new_offset = scroll_offset_for(new_idx, state.resume.scroll_offset)
    new_resume = %{state.resume | selected_index: new_idx, scroll_offset: new_offset}
    {%{state | resume: new_resume}, []}
  end

  def update({:resume, :nav_down}, state) do
    max_idx = max(0, length(state.resume.logs) - 1)
    new_idx = min(max_idx, state.resume.selected_index + 1)
    new_offset = scroll_offset_for(new_idx, state.resume.scroll_offset)
    new_resume = %{state.resume | selected_index: new_idx, scroll_offset: new_offset}
    {%{state | resume: new_resume}, []}
  end

  def update({:resume, :toggle_all_projects}, state) do
    new_all = not state.resume.show_all_projects
    new_resume = %{state.resume | show_all_projects: new_all, loading: true, logs: []}
    cwd = Map.get(state.repl, :working_directory, File.cwd!())
    cmd = {:load_session_logs, cwd, new_all}
    {%{state | resume: new_resume}, [cmd]}
  end

  def update({:resume, :select}, state) do
    logs = state.resume.logs
    idx = state.resume.selected_index
    selected = Enum.at(logs, idx)

    if selected do
      update({:resume_session_selected, selected}, state)
    else
      {state, []}
    end
  end

  def update({:resume, :cancel}, state) do
    update(:resume_cancelled, state)
  end

  # ── REPL messages (forwarded from child) ─────────────────────────────────

  def update({:repl, repl_msg}, state) do
    {new_repl, commands} = REPL.update(repl_msg, state.repl) |> normalize_repl_result(state.repl)

    # Intercept commands that affect App-level routing
    {app_cmds, passthrough_cmds} = Enum.split_with(commands, &app_level_command?/1)
    {new_state, extra_cmds} = apply_app_commands(app_cmds, %{state | repl: new_repl})

    {new_state, passthrough_cmds ++ extra_cmds}
  end

  # ── Doctor messages ────────────────────────────────────────────────────────

  def update({:doctor, :dismiss}, state) do
    update(:hide_doctor, state)
  end

  # ── Catch-all ─────────────────────────────────────────────────────────────

  def update(_msg, _state), do: :noreply

  # ── view/1 ─────────────────────────────────────────────────────────────────

  @impl TermUI.Elm
  def view(state) do
    screen_node =
      case state.screen do
        :repl ->
          REPL.view(state.repl)

        :resume ->
          ResumeView.render_session_picker(state.resume)

        :doctor ->
          DoctorView.render_doctor(state.doctor)
      end

    if state.exit_pending do
      render_exit_overlay(screen_node)
    else
      screen_node
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec render_exit_overlay(RenderNode.t()) :: RenderNode.t()
  defp render_exit_overlay(screen_node) do
    banner = text("Exiting Claude Code…", @style_exit_banner)
    stack(:vertical, [screen_node, banner])
  end

  # Route keyboard events to the resume picker
  @spec route_resume_event(Event.t(), map()) :: TermUI.Elm.event_to_msg_result()
  defp route_resume_event(%Event.Key{key: :up}, _state), do: {:msg, {:resume, :nav_up}}
  defp route_resume_event(%Event.Key{key: :down}, _state), do: {:msg, {:resume, :nav_down}}
  defp route_resume_event(%Event.Key{key: :enter}, _state), do: {:msg, {:resume, :select}}
  defp route_resume_event(%Event.Key{key: :escape}, _state), do: {:msg, {:resume, :cancel}}
  defp route_resume_event(%Event.Key{char: "q"}, _state), do: {:msg, {:resume, :cancel}}

  defp route_resume_event(%Event.Key{char: "\t"}, _state),
    do: {:msg, {:resume, :toggle_all_projects}}

  defp route_resume_event(_, _), do: :ignore

  # Route keyboard events to the doctor screen
  @spec route_doctor_event(Event.t(), map()) :: TermUI.Elm.event_to_msg_result()
  defp route_doctor_event(%Event.Key{key: :enter}, _state), do: {:msg, {:doctor, :dismiss}}
  defp route_doctor_event(%Event.Key{key: :escape}, _state), do: {:msg, {:doctor, :dismiss}}
  defp route_doctor_event(%Event.Key{char: "q"}, _state), do: {:msg, {:doctor, :dismiss}}
  defp route_doctor_event(_, _), do: :ignore

  # Apply a child update result to the child state; returns only the new child state.
  @spec update_child_state(map(), module(), term()) :: map()
  defp update_child_state(child_state, module, msg) do
    case module.update(msg, child_state) do
      {new_child, _commands} -> new_child
      :noreply -> child_state
    end
  end

  # Normalise REPL.update/2 result to {state, [commands]}.
  @spec normalize_repl_result(TermUI.Elm.update_result(), map()) :: {map(), [term()]}
  defp normalize_repl_result({new_state, commands}, _old) when is_list(commands) do
    {new_state, commands}
  end

  defp normalize_repl_result({new_state}, _old), do: {new_state, []}
  defp normalize_repl_result(:noreply, old), do: {old, []}

  # Decide whether a command returned from REPL should be handled at the App level.
  @spec app_level_command?(term()) :: boolean()
  defp app_level_command?({:show_doctor}), do: true
  defp app_level_command?({:show_resume}), do: true
  defp app_level_command?({:exit, _code}), do: true
  defp app_level_command?(_), do: false

  # Apply App-level commands and return updated state + any new commands.
  @spec apply_app_commands([term()], map()) :: {map(), [term()]}
  defp apply_app_commands([], state), do: {state, []}

  defp apply_app_commands([cmd | rest], state) do
    {new_state, new_cmds} =
      case cmd do
        {:show_doctor} -> update(:show_doctor, state)
        {:show_resume} -> update(:show_resume, state)
        {:exit, _} = exit_cmd -> {state, [exit_cmd]}
        _ -> {state, []}
      end

    {final_state, more_cmds} = apply_app_commands(rest, new_state)
    {final_state, new_cmds ++ more_cmds}
  end

  # Reset the resume picker state to its blank starting values.
  @spec reset_resume_state(map()) :: map()
  defp reset_resume_state(resume) do
    %{
      resume
      | logs: [],
        loading: false,
        resuming: false,
        selected_index: 0,
        scroll_offset: 0,
        cross_project_command: nil
    }
  end

  # Compute the scroll offset to keep `selected_index` visible in a 12-row window.
  @visible_entries 12

  @spec scroll_offset_for(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp scroll_offset_for(selected, current_offset) do
    cond do
      selected < current_offset ->
        selected

      selected >= current_offset + @visible_entries ->
        selected - @visible_entries + 1

      true ->
        current_offset
    end
  end
end
