defmodule ClaudeCode.Views.REPL do
  @moduledoc """
  Main REPL screen — the heart of the Claude Code UI.

  Ported from: src/screens/REPL.tsx (5,005 LOC)

  This is the primary Elm-architecture component. It owns the message
  history, the prompt input, the permission-dialog queue, the spinner,
  and all overlays. Every interaction the user has with Claude flows
  through this module.

  ## Architecture

  The REPL follows the `TermUI.Elm` pattern:

  - `init/1`       — builds the initial model from startup options
  - `event_to_msg/2` — maps raw terminal key/resize events to typed messages
  - `update/2`     — pure state machine; returns `{new_state, commands}`
  - `view/1`       — pure render; produces a `RenderNode` tree

  Side effects (API calls, file I/O, shell execution) are dispatched via
  `TermUI.Command` values returned from `update/2`.

  ## State

  The model is a plain Elixir map. The main fields are:

  | Field                    | Type                                    | Description                          |
  |-------------------------|-----------------------------------------|--------------------------------------|
  | `:messages`             | `[map()]`                               | Full conversation history             |
  | `:input`                | `String.t()`                           | Current text in the prompt            |
  | `:cursor_pos`           | `non_neg_integer()`                    | Cursor offset in `:input`            |
  | `:screen`               | `:prompt | :transcript`                 | Active display mode                   |
  | `:is_loading`           | `boolean()`                             | API query in flight                   |
  | `:stream_mode`          | `:responding | :requesting | :tool_use` | Spinner label                         |
  | `:streaming_tool_uses`  | `[map()]`                               | Tools currently streaming             |
  | `:tool_jsx`             | `map() | nil`                           | Active overlay from a slash command   |
  | `:tool_use_confirm_queue`| `[map()]`                              | Pending permission dialogs            |
  | `:permission_mode`      | `atom()`                                | From AppState                         |
  | `:vim_mode`             | `nil | :normal | :insert | :visual`     | Vim input mode                        |
  | `:model`                | `String.t()`                           | Current model ID                      |
  | `:cost_usd`             | `float()`                               | Accumulated session cost              |
  | `:input_tokens`         | `non_neg_integer()`                    | Input token total                     |
  | `:output_tokens`        | `non_neg_integer()`                    | Output token total                    |
  | `:width`                | `pos_integer()`                         | Terminal width                        |
  | `:height`               | `pos_integer()`                         | Terminal height                       |
  | `:notification`         | `map() | nil`                           | Current notification banner           |
  | `:spinner_tip`          | `String.t() | nil`                     | Tip shown in spinner                  |
  | `:conversation_id`      | `String.t() | nil`                     | Stable conversation UUID              |
  | `:viewing_agent_task_id`| `String.t() | nil`                     | Sub-agent being viewed                |
  | `:show_all_in_transcript`| `boolean()`                            | Expand collapsed items in transcript  |
  | `:search_open`          | `boolean()`                             | Transcript search bar visible         |
  | `:search_query`         | `String.t()`                           | Current search pattern                |

  ## Messages

  Messages are the vocabulary of `update/2`. The main message types are:

  ### Input
  - `{:input_char, char}` — user typed a printable character
  - `:backspace`           — delete character before cursor
  - `:delete`              — delete character after cursor
  - `{:move_cursor, direction}` — `:left | :right | :home | :end`
  - `:submit`              — Enter pressed; send message to Claude
  - `:cancel`              — Ctrl+C; cancel running query or clear input
  - `{:paste, text}`       — paste event with multi-line text

  ### Query lifecycle
  - `{:query_started, input}` — API call dispatched
  - `{:stream_chunk, chunk}` — streaming response token arrived
  - `{:tool_use_started, tool}` — model is calling a tool
  - `{:tool_result, tool_id, result}` — tool execution completed
  - `{:query_complete, final_messages}` — turn finished
  - `{:query_error, reason}` — API error

  ### Permission dialogs
  - `{:permission_request, confirm}` — tool use needing approval
  - `{:permission_response, allow}` — user approved/denied

  ### Navigation
  - `:toggle_transcript`   — Ctrl+O: switch between prompt and transcript
  - `:toggle_show_all`     — Ctrl+E: expand/collapse all in transcript
  - `{:resize, width, height}` — terminal resized

  ### Notifications
  - `{:notification, text}` — show a banner
  - `:dismiss_notification` — hide the current banner

  ### Session
  - `{:cost_update, usd, input_tokens, output_tokens}` — token usage update
  - `{:agent_state_update, state}` — sub-agent state change
  """

  use TermUI.Elm

  alias ClaudeCode.Views.StatusBar
  alias ClaudeCode.Views.Messages, as: MessagesView
  alias ClaudeCode.Views.Permissions, as: PermissionsView
  alias TermUI.Component.RenderNode
  alias TermUI.Event
  alias TermUI.Style

  # ── Styles ─────────────────────────────────────────────────────────────────

  @style_input Style.new() |> Style.fg(:white)
  @style_cursor Style.new() |> Style.fg(:black) |> Style.bg(:white)
  @style_prompt Style.new() |> Style.fg(:bright_green) |> Style.bold()
  @style_muted Style.new() |> Style.fg(:bright_black)
  @style_notification_low Style.new() |> Style.fg(:bright_black)
  @style_notification_high Style.new() |> Style.fg(:yellow) |> Style.bold()
  @style_spinner Style.new() |> Style.fg(:cyan)
  @style_tip Style.new() |> Style.fg(:bright_black) |> Style.italic()
  @style_search_bar Style.new() |> Style.fg(:white)
  @style_search_no_match Style.new() |> Style.fg(:red)
  @style_transcript_footer Style.new() |> Style.fg(:bright_black) |> Style.dim()

  # Spinner animation frames (Braille dots pattern)
  # Interval is driven externally via :spinner_tick messages at ~80ms cadence.
  @spinner_frames ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

  # ── init/1 ─────────────────────────────────────────────────────────────────

  @doc """
  Builds the initial REPL model.

  Options (keyword list):

  - `:initial_messages`     — `[map()]` pre-populated messages (resume)
  - `:model`                — String.t model ID
  - `:permission_mode`      — atom
  - `:fast_mode`            — boolean
  - `:effort_value`         — atom or nil
  - `:disabled`             — boolean, hide prompt input
  - `:vim_mode_enabled`     — boolean, start in vim mode
  - `:width`                — initial terminal width
  - `:height`               — initial terminal height
  """
  @impl TermUI.Elm
  def init(opts) do
    %{
      # ── Messages ──────────────────────────────────────────────────────────
      messages: Keyword.get(opts, :initial_messages, []),
      conversation_id: nil,

      # ── Input ────────────────────────────────────────────────────────────
      input: "",
      cursor_pos: 0,
      input_history: [],
      input_history_index: -1,

      # ── Screen mode ───────────────────────────────────────────────────────
      screen: :prompt,
      show_all_in_transcript: false,
      search_open: false,
      search_query: "",
      search_current: 0,
      search_count: 0,

      # ── Query state ───────────────────────────────────────────────────────
      is_loading: false,
      stream_mode: :responding,
      streaming_tool_uses: [],
      streaming_thinking: nil,
      user_input_on_processing: nil,

      # ── Permission overlays ───────────────────────────────────────────────
      tool_use_confirm_queue: [],
      tool_jsx: nil,
      prompt_queue: [],
      elicitation_queue: [],

      # ── Notifications ─────────────────────────────────────────────────────
      notification: nil,

      # ── Session / model ───────────────────────────────────────────────────
      model: Keyword.get(opts, :model, "claude-sonnet-4-6"),
      permission_mode: Keyword.get(opts, :permission_mode, :default),
      fast_mode: Keyword.get(opts, :fast_mode, false),
      effort_value: Keyword.get(opts, :effort_value, nil),
      disabled: Keyword.get(opts, :disabled, false),

      # ── Cost / tokens ─────────────────────────────────────────────────────
      cost_usd: 0.0,
      input_tokens: 0,
      output_tokens: 0,
      spinner_tip: nil,

      # ── Vim ───────────────────────────────────────────────────────────────
      vim_mode: if(Keyword.get(opts, :vim_mode_enabled, false), do: :normal, else: nil),

      # ── Terminal size ─────────────────────────────────────────────────────
      width: Keyword.get(opts, :width, 80),
      height: Keyword.get(opts, :height, 24),

      # ── Spinner animation tick ────────────────────────────────────────────
      spinner_frame: 0,

      # ── Agent view ────────────────────────────────────────────────────────
      viewing_agent_task_id: nil,
      tasks: %{}
    }
  end

  # ── event_to_msg/2 ─────────────────────────────────────────────────────────

  @impl TermUI.Elm
  def event_to_msg(%Event.Key{key: :enter}, %{is_loading: false, screen: :prompt} = state) do
    cond do
      state.search_open -> {:msg, :search_commit}
      String.trim(state.input) == "" -> :ignore
      true -> {:msg, :submit}
    end
  end

  def event_to_msg(%Event.Key{key: :enter}, %{screen: :transcript}) do
    :ignore
  end

  def event_to_msg(%Event.Key{key: :backspace}, %{screen: :prompt}) do
    {:msg, :backspace}
  end

  def event_to_msg(%Event.Key{key: :delete}, %{screen: :prompt}) do
    {:msg, :delete}
  end

  def event_to_msg(%Event.Key{key: :left}, %{screen: :prompt}) do
    {:msg, {:move_cursor, :left}}
  end

  def event_to_msg(%Event.Key{key: :right}, %{screen: :prompt}) do
    {:msg, {:move_cursor, :right}}
  end

  def event_to_msg(%Event.Key{key: :home}, %{screen: :prompt}) do
    {:msg, {:move_cursor, :home}}
  end

  def event_to_msg(%Event.Key{key: :end}, %{screen: :prompt}) do
    {:msg, {:move_cursor, :end}}
  end

  def event_to_msg(%Event.Key{key: :up}, %{screen: :prompt}) do
    {:msg, :history_up}
  end

  def event_to_msg(%Event.Key{key: :down}, %{screen: :prompt}) do
    {:msg, :history_down}
  end

  def event_to_msg(%Event.Key{key: :ctrl_c}, _state) do
    {:msg, :cancel}
  end

  def event_to_msg(%Event.Key{key: :ctrl_o}, _state) do
    {:msg, :toggle_transcript}
  end

  def event_to_msg(%Event.Key{key: :ctrl_e}, %{screen: :transcript}) do
    {:msg, :toggle_show_all}
  end

  def event_to_msg(%Event.Key{key: :escape}, %{search_open: true}) do
    {:msg, :search_cancel}
  end

  def event_to_msg(%Event.Key{key: :escape}, %{vim_mode: :insert}) do
    {:msg, {:vim_transition, :normal}}
  end

  def event_to_msg(%Event.Key{char: "/"}, %{screen: :transcript, is_loading: false}) do
    {:msg, :search_open}
  end

  def event_to_msg(%Event.Key{char: char}, %{screen: :prompt, vim_mode: nil})
      when is_binary(char) do
    {:msg, {:input_char, char}}
  end

  def event_to_msg(%Event.Key{char: "i"}, %{screen: :prompt, vim_mode: :normal}) do
    {:msg, {:vim_transition, :insert}}
  end

  def event_to_msg(%Event.Key{char: "a"}, %{screen: :prompt, vim_mode: :normal}) do
    {:msg, {:vim_insert_after}}
  end

  def event_to_msg(%Event.Key{char: char}, %{screen: :prompt, vim_mode: :insert})
      when is_binary(char) do
    {:msg, {:input_char, char}}
  end

  def event_to_msg(%Event.Resize{width: w, height: h}, _state) do
    {:msg, {:resize, w, h}}
  end

  def event_to_msg(_event, _state), do: :ignore

  # ── update/2 ───────────────────────────────────────────────────────────────

  @impl TermUI.Elm

  # ── Input editing ─────────────────────────────────────────────────────────

  def update({:input_char, char}, state) do
    {before, after_cursor} = split_at_cursor(state.input, state.cursor_pos)
    new_input = before <> char <> after_cursor
    new_pos = state.cursor_pos + String.length(char)

    {%{state | input: new_input, cursor_pos: new_pos}, []}
  end

  def update(:backspace, %{cursor_pos: 0} = state) do
    {state, []}
  end

  def update(:backspace, state) do
    {before, after_cursor} = split_at_cursor(state.input, state.cursor_pos)
    new_before = String.slice(before, 0..-2//1)
    new_input = new_before <> after_cursor
    new_pos = max(0, state.cursor_pos - 1)

    {%{state | input: new_input, cursor_pos: new_pos}, []}
  end

  def update(:delete, state) do
    {before, after_cursor} = split_at_cursor(state.input, state.cursor_pos)

    if after_cursor == "" do
      {state, []}
    else
      new_after = String.slice(after_cursor, 1..-1//1)
      {%{state | input: before <> new_after}, []}
    end
  end

  def update({:move_cursor, :left}, state) do
    {%{state | cursor_pos: max(0, state.cursor_pos - 1)}, []}
  end

  def update({:move_cursor, :right}, state) do
    max_pos = String.length(state.input)
    {%{state | cursor_pos: min(max_pos, state.cursor_pos + 1)}, []}
  end

  def update({:move_cursor, :home}, state) do
    {%{state | cursor_pos: 0}, []}
  end

  def update({:move_cursor, :end}, state) do
    {%{state | cursor_pos: String.length(state.input)}, []}
  end

  def update({:paste, text}, state) do
    {before, after_cursor} = split_at_cursor(state.input, state.cursor_pos)
    new_input = before <> text <> after_cursor
    new_pos = state.cursor_pos + String.length(text)
    {%{state | input: new_input, cursor_pos: new_pos}, []}
  end

  # ── Input history ──────────────────────────────────────────────────────────

  def update(:history_up, state) do
    history = state.input_history
    idx = state.input_history_index

    if Enum.empty?(history) do
      {state, []}
    else
      new_idx = min(idx + 1, length(history) - 1)
      new_input = Enum.at(history, new_idx, state.input)

      {%{state | input: new_input, cursor_pos: String.length(new_input),
                 input_history_index: new_idx}, []}
    end
  end

  def update(:history_down, state) do
    idx = state.input_history_index

    if idx <= 0 do
      {%{state | input: "", cursor_pos: 0, input_history_index: -1}, []}
    else
      new_idx = idx - 1
      history = state.input_history
      new_input = Enum.at(history, new_idx, "")

      {%{state | input: new_input, cursor_pos: String.length(new_input),
                 input_history_index: new_idx}, []}
    end
  end

  # ── Submit ─────────────────────────────────────────────────────────────────

  def update(:submit, %{disabled: true} = state) do
    {state, []}
  end

  def update(:submit, %{is_loading: true} = state) do
    {state, []}
  end

  def update(:submit, %{tool_use_confirm_queue: [_ | _]} = state) do
    {state, []}
  end

  def update(:submit, state) do
    input = String.trim(state.input)

    if input == "" do
      {state, []}
    else
      new_history = [input | state.input_history] |> Enum.take(200)

      new_state = %{
        state
        | input: "",
          cursor_pos: 0,
          input_history: new_history,
          input_history_index: -1,
          is_loading: true,
          stream_mode: :requesting,
          user_input_on_processing: input
      }

      cmd = {:query, input}
      {new_state, [cmd]}
    end
  end

  # ── Cancel ────────────────────────────────────────────────────────────────

  def update(:cancel, %{is_loading: true} = state) do
    new_state = %{state | is_loading: false, stream_mode: :responding,
                          streaming_tool_uses: [], user_input_on_processing: nil}
    {new_state, [{:abort_query}]}
  end

  def update(:cancel, %{input: ""} = state) do
    # Ctrl+C with empty input — handled upstream (exit flow)
    {state, [{:maybe_exit}]}
  end

  def update(:cancel, state) do
    {%{state | input: "", cursor_pos: 0}, []}
  end

  # ── Query lifecycle ────────────────────────────────────────────────────────

  def update({:query_started, _input}, state) do
    {%{state | is_loading: true, stream_mode: :requesting, streaming_tool_uses: []}, []}
  end

  def update({:stream_chunk, chunk}, state) do
    new_mode = if state.stream_mode == :requesting, do: :responding, else: state.stream_mode

    # Update the last assistant message or append a new streaming message
    messages = append_stream_chunk(state.messages, chunk)
    {%{state | stream_mode: new_mode, messages: messages}, []}
  end

  def update({:tool_use_started, tool}, state) do
    new_streaming = state.streaming_tool_uses ++ [tool]
    {%{state | stream_mode: :tool_use, streaming_tool_uses: new_streaming}, []}
  end

  def update({:tool_use_finished, tool_id}, state) do
    new_streaming = Enum.reject(state.streaming_tool_uses, &(Map.get(&1, :id) == tool_id))
    new_mode = if Enum.empty?(new_streaming), do: :responding, else: :tool_use
    {%{state | streaming_tool_uses: new_streaming, stream_mode: new_mode}, []}
  end

  def update({:query_complete, final_messages}, state) do
    {%{
       state
       | is_loading: false,
         stream_mode: :responding,
         messages: final_messages,
         streaming_tool_uses: [],
         streaming_thinking: nil,
         user_input_on_processing: nil
     }, []}
  end

  def update({:query_error, _reason}, state) do
    {%{
       state
       | is_loading: false,
         stream_mode: :responding,
         streaming_tool_uses: [],
         streaming_thinking: nil,
         user_input_on_processing: nil
     }, []}
  end

  # ── Permission dialogs ────────────────────────────────────────────────────

  def update({:permission_request, confirm}, state) do
    new_queue = state.tool_use_confirm_queue ++ [confirm]
    {%{state | tool_use_confirm_queue: new_queue}, []}
  end

  def update({:permission_response, allow}, %{tool_use_confirm_queue: [current | rest]} = state) do
    new_state = %{state | tool_use_confirm_queue: rest}
    cmd = {:respond_permission, current, allow}
    {new_state, [cmd]}
  end

  def update({:permission_response, _allow}, state) do
    {state, []}
  end

  # ── Transcript navigation ─────────────────────────────────────────────────

  def update(:toggle_transcript, %{screen: :prompt} = state) do
    {%{state | screen: :transcript, search_open: false, search_query: ""}, []}
  end

  def update(:toggle_transcript, %{screen: :transcript} = state) do
    {%{state | screen: :prompt}, []}
  end

  def update(:toggle_show_all, state) do
    {%{state | show_all_in_transcript: not state.show_all_in_transcript}, []}
  end

  # ── Search ────────────────────────────────────────────────────────────────

  def update(:search_open, %{screen: :transcript} = state) do
    {%{state | search_open: true}, []}
  end

  def update(:search_open, state), do: {state, []}

  def update(:search_cancel, state) do
    {%{state | search_open: false, search_query: ""}, []}
  end

  def update(:search_commit, state) do
    {%{state | search_open: false}, []}
  end

  def update({:search_query_changed, query}, state) do
    {%{state | search_query: query}, []}
  end

  def update({:search_results, count, current}, state) do
    {%{state | search_count: count, search_current: current}, []}
  end

  # ── Vim ───────────────────────────────────────────────────────────────────

  def update({:vim_transition, mode}, state) do
    {%{state | vim_mode: mode}, []}
  end

  def update(:vim_insert_after, state) do
    new_pos = min(state.cursor_pos + 1, String.length(state.input))
    {%{state | vim_mode: :insert, cursor_pos: new_pos}, []}
  end

  # ── Resize ────────────────────────────────────────────────────────────────

  def update({:resize, w, h}, state) do
    {%{state | width: w, height: h}, []}
  end

  # ── Notifications ─────────────────────────────────────────────────────────

  def update({:notification, notif}, state) do
    {%{state | notification: notif}, []}
  end

  def update(:dismiss_notification, state) do
    {%{state | notification: nil}, []}
  end

  # ── Cost / token updates ───────────────────────────────────────────────────

  def update({:cost_update, usd, input_tokens, output_tokens}, state) do
    {%{state | cost_usd: usd, input_tokens: input_tokens, output_tokens: output_tokens}, []}
  end

  # ── Spinner tick ──────────────────────────────────────────────────────────

  def update(:spinner_tick, %{is_loading: true} = state) do
    next_frame = rem(state.spinner_frame + 1, length(@spinner_frames))
    {%{state | spinner_frame: next_frame}, []}
  end

  def update(:spinner_tick, state), do: {state, []}

  # ── Tool JSX overlay ──────────────────────────────────────────────────────

  def update({:set_tool_jsx, jsx_data}, state) do
    {%{state | tool_jsx: jsx_data}, []}
  end

  def update(:clear_tool_jsx, state) do
    {%{state | tool_jsx: nil}, []}
  end

  # ── Messages update (for external state sync) ─────────────────────────────

  def update({:set_messages, messages}, state) do
    {%{state | messages: messages}, []}
  end

  def update({:append_message, message}, state) do
    {%{state | messages: state.messages ++ [message]}, []}
  end

  # ── Agent view ────────────────────────────────────────────────────────────

  def update({:set_viewing_agent, task_id}, state) do
    {%{state | viewing_agent_task_id: task_id}, []}
  end

  def update({:task_update, task_id, task_state}, state) do
    new_tasks = Map.put(state.tasks, task_id, task_state)
    {%{state | tasks: new_tasks}, []}
  end

  # ── Spinner tip ───────────────────────────────────────────────────────────

  def update({:set_spinner_tip, tip}, state) do
    {%{state | spinner_tip: tip}, []}
  end

  # ── Fallthrough ───────────────────────────────────────────────────────────

  def update(_msg, _state), do: :noreply

  # ── view/1 ─────────────────────────────────────────────────────────────────

  @impl TermUI.Elm
  def view(%{screen: :transcript} = state) do
    render_transcript_screen(state)
  end

  def view(state) do
    render_prompt_screen(state)
  end

  # ── Private: transcript screen ────────────────────────────────────────────

  @spec render_transcript_screen(map()) :: RenderNode.t()
  defp render_transcript_screen(state) do
    messages_node = render_messages(state)
    footer = render_transcript_footer(state)

    stack(:vertical, [messages_node, footer], style: Style.new())
  end

  @spec render_transcript_footer(map()) :: RenderNode.t()
  defp render_transcript_footer(%{search_open: true} = state) do
    render_search_bar(state)
  end

  defp render_transcript_footer(state) do
    show_all = state.show_all_in_transcript
    toggle_text = if show_all, do: "Ctrl+E to collapse", else: "Ctrl+E to show all"

    stack(:horizontal, [
      text("Showing detailed transcript  ·  Ctrl+O to toggle  ·  #{toggle_text}",
        @style_transcript_footer)
    ])
  end

  @spec render_search_bar(map()) :: RenderNode.t()
  defp render_search_bar(state) do
    query = state.search_query
    count = Map.get(state, :search_count, 0)
    current = Map.get(state, :search_current, 0)

    counter_text =
      cond do
        count == 0 and query != "" -> " no matches"
        count > 0 -> " #{current}/#{count}"
        true -> ""
      end

    counter_style = if count == 0 and query != "", do: @style_search_no_match, else: @style_muted

    stack(:horizontal, [
      text("/", @style_search_bar),
      text(query, @style_search_bar),
      text(counter_text, counter_style)
    ])
  end

  # ── Private: prompt screen ────────────────────────────────────────────────

  @spec render_prompt_screen(map()) :: RenderNode.t()
  defp render_prompt_screen(state) do
    # Layer 1: messages
    messages_node = render_messages(state)

    # Layer 2: streaming placeholder
    placeholder_node = render_placeholder(state)

    # Layer 3: tool overlay / spinner
    overlay_node = render_overlay(state)

    # Layer 4: prompt input
    prompt_node = render_prompt_input(state)

    # Layer 5: status bar
    status_bar_node = render_status_bar_row(state)

    # Layer 6: notification banner
    notification_node = render_notification(state)

    all =
      [
        messages_node,
        placeholder_node,
        overlay_node,
        prompt_node,
        notification_node,
        status_bar_node
      ]
      |> Enum.reject(&is_empty_node?/1)

    stack(:vertical, all, style: Style.new())
  end

  # ── Private: message list ─────────────────────────────────────────────────

  @spec render_messages(map()) :: RenderNode.t()
  defp render_messages(state) do
    displayed =
      if state.viewing_agent_task_id do
        agent_task = Map.get(state.tasks, state.viewing_agent_task_id)
        Map.get(agent_task || %{}, :messages, [])
      else
        state.messages
      end

    if Enum.empty?(displayed) do
      empty()
    else
      # Render each message through the Messages view functions, then stack them
      nodes =
        Enum.map(displayed, fn msg ->
          role = Map.get(msg, :role)
          type = Map.get(msg, :type)

          cond do
            role == :assistant and type == :stream ->
              MessagesView.render_assistant_message(%{text: Map.get(msg, :content, "")})

            role == :user ->
              MessagesView.render_user_message(Map.get(msg, :content, ""))

            type == :system ->
              MessagesView.render_system_message(msg)

            role == :tool ->
              MessagesView.render_tool_result(msg)

            true ->
              text(inspect(msg), @style_muted)
          end
        end)

      stack(:vertical, nodes)
    end
  end

  # ── Private: placeholder for in-flight user message ───────────────────────

  @spec render_placeholder(map()) :: RenderNode.t()
  defp render_placeholder(%{user_input_on_processing: nil}), do: empty()
  defp render_placeholder(%{viewing_agent_task_id: id}) when not is_nil(id), do: empty()

  defp render_placeholder(state) do
    text("❯ #{state.user_input_on_processing}", @style_muted)
  end

  # ── Private: overlay (spinner / permission dialog / tool JSX) ────────────

  @spec render_overlay(map()) :: RenderNode.t()
  defp render_overlay(state) do
    cond do
      not Enum.empty?(state.tool_use_confirm_queue) ->
        render_permission_dialog(state)

      not Enum.empty?(state.prompt_queue) ->
        render_prompt_dialog(state)

      not is_nil(state.tool_jsx) ->
        render_tool_jsx(state)

      state.is_loading ->
        render_spinner(state)

      true ->
        empty()
    end
  end

  @spec render_permission_dialog(map()) :: RenderNode.t()
  defp render_permission_dialog(state) do
    [confirm | _] = state.tool_use_confirm_queue

    PermissionsView.render_permission_prompt(%{
      confirm: confirm,
      permission_mode: state.permission_mode,
      width: state.width
    })
  end

  @spec render_prompt_dialog(map()) :: RenderNode.t()
  defp render_prompt_dialog(state) do
    [prompt_req | _] = state.prompt_queue

    # Minimal inline prompt dialog: title + text input hint
    title = Map.get(prompt_req, :title, "Input required")
    stack(:vertical, [
      text(title, Style.new() |> Style.fg(:bright_white) |> Style.bold()),
      text("Press Enter to submit, Esc to cancel", @style_muted)
    ])
  end

  @spec render_tool_jsx(map()) :: RenderNode.t()
  defp render_tool_jsx(%{tool_jsx: %{content: content}}) when is_binary(content) do
    text(content, Style.new() |> Style.fg(:white))
  end

  defp render_tool_jsx(_state), do: empty()

  @spec render_spinner(map()) :: RenderNode.t()
  defp render_spinner(state) do
    frame = Enum.at(@spinner_frames, state.spinner_frame, "⠋")
    verb = spinner_verb(state.stream_mode)
    tip = state.spinner_tip

    elapsed_s = Map.get(state, :elapsed_ms, 0) |> div(1000)

    elapsed_text =
      if elapsed_s > 0 do
        " (#{elapsed_s}s)"
      else
        ""
      end

    tool_count = length(state.streaming_tool_uses)

    tool_suffix =
      if tool_count > 0 do
        " [#{tool_count} tool#{if tool_count > 1, do: "s"}]"
      else
        ""
      end

    tip_line =
      if tip do
        text("  #{tip}", @style_tip)
      else
        empty()
      end

    spinner_line =
      stack(:horizontal, [
        text("#{frame} #{verb}#{tool_suffix}#{elapsed_text}", @style_spinner)
      ])

    stack(:vertical, [spinner_line, tip_line] |> Enum.reject(&is_empty_node?/1))
  end

  @spec spinner_verb(atom()) :: String.t()
  defp spinner_verb(:requesting), do: "Thinking"
  defp spinner_verb(:tool_use), do: "Running"
  defp spinner_verb(_), do: "Responding"

  # ── Private: prompt input ─────────────────────────────────────────────────

  @spec render_prompt_input(map()) :: RenderNode.t()
  defp render_prompt_input(%{disabled: true}), do: empty()

  defp render_prompt_input(%{is_loading: true} = state) do
    # During loading show a thin "working…" line instead of a dead input box
    if Enum.empty?(state.tool_use_confirm_queue) do
      empty()
    else
      render_input_box(state)
    end
  end

  defp render_prompt_input(state) do
    render_input_box(state)
  end

  @spec render_input_box(map()) :: RenderNode.t()
  defp render_input_box(state) do
    input = state.input
    cursor_pos = state.cursor_pos
    vim_mode = state.vim_mode

    # Mode glyph
    {prompt_glyph, prompt_style} =
      case vim_mode do
        :normal -> {"[N] ❯", @style_muted}
        :visual -> {"[V] ❯", @style_muted}
        _ -> {"❯", @style_prompt}
      end

    # Split the input around the cursor for inline cursor rendering
    {before_cursor, cursor_char, after_cursor} = split_for_cursor(input, cursor_pos)

    input_parts = [
      text(before_cursor, @style_input),
      text(cursor_char, @style_cursor),
      text(after_cursor, @style_input)
    ]

    stack(:horizontal, [
      text("#{prompt_glyph} ", prompt_style)
      | input_parts
    ])
  end

  @spec split_for_cursor(String.t(), non_neg_integer()) ::
          {String.t(), String.t(), String.t()}
  defp split_for_cursor(input, cursor_pos) do
    chars = String.graphemes(input)
    len = length(chars)

    before = chars |> Enum.take(cursor_pos) |> Enum.join()

    {cursor_char, after_part} =
      if cursor_pos < len do
        {Enum.at(chars, cursor_pos), chars |> Enum.drop(cursor_pos + 1) |> Enum.join()}
      else
        {" ", ""}
      end

    {before, cursor_char, after_part}
  end

  # ── Private: status bar row ───────────────────────────────────────────────

  @spec render_status_bar_row(map()) :: RenderNode.t()
  defp render_status_bar_row(state) do
    StatusBar.render_status_bar(%{
      model: state.model,
      fast_mode: state.fast_mode,
      effort_value: state.effort_value,
      input_tokens: state.input_tokens,
      output_tokens: state.output_tokens,
      cost_usd: state.cost_usd,
      permission_mode: state.permission_mode,
      vim_mode: state.vim_mode,
      width: state.width
    })
  end

  # ── Private: notification banner ─────────────────────────────────────────

  @spec render_notification(map()) :: RenderNode.t()
  defp render_notification(%{notification: nil}), do: empty()

  defp render_notification(%{notification: notif}) do
    text = Map.get(notif, :text, "")
    priority = Map.get(notif, :priority, :low)

    style =
      case priority do
        :high -> @style_notification_high
        _ -> @style_notification_low
      end

    text(text, style)
  end

  # ── Private: utilities ────────────────────────────────────────────────────

  # Splits input string at `pos` grapheme boundary.
  @spec split_at_cursor(String.t(), non_neg_integer()) :: {String.t(), String.t()}
  defp split_at_cursor(input, pos) do
    chars = String.graphemes(input)
    before = chars |> Enum.take(pos) |> Enum.join()
    after_cursor = chars |> Enum.drop(pos) |> Enum.join()
    {before, after_cursor}
  end

  # Appends a stream chunk (text delta) to the last assistant message.
  # If the last message is not an assistant streaming message, appends a new one.
  @spec append_stream_chunk([map()], map()) :: [map()]
  defp append_stream_chunk([], chunk) do
    [%{role: :assistant, type: :stream, content: Map.get(chunk, :text, ""), streaming: true}]
  end

  defp append_stream_chunk(messages, chunk) do
    last = List.last(messages)

    if Map.get(last, :type) == :stream and Map.get(last, :role) == :assistant and
         Map.get(last, :streaming) do
      new_content = Map.get(last, :content, "") <> Map.get(chunk, :text, "")
      updated = Map.put(last, :content, new_content)
      List.replace_at(messages, -1, updated)
    else
      messages ++
        [%{role: :assistant, type: :stream, content: Map.get(chunk, :text, ""), streaming: true}]
    end
  end

  @spec is_empty_node?(RenderNode.t()) :: boolean()
  defp is_empty_node?(%RenderNode{type: :empty}), do: true
  defp is_empty_node?(_), do: false
end
