defmodule ClaudeCode.Vim do
  @moduledoc """
  Vim mode state machine for Claude Code terminal input.

  Implements the full vim NORMAL mode command parser including:

  - Motions: `h j k l w b e W B E 0 ^ $ G gg gj gk`
  - Operators: `d` (delete), `c` (change), `y` (yank)
  - Text objects: `iw aw i" a" i( a( i[ a[ i{ a{ i< a<` etc.
  - Find motions: `f F t T ; ,`
  - Line operations: `dd cc yy`
  - Counts: `3w`, `d2j`, `5dd`, etc. (capped at `@max_vim_count`)
  - Enter INSERT: `i I a A o O`
  - Delete char: `x`
  - Replace char: `r<char>`
  - Toggle case: `~`
  - Join lines: `J`
  - Paste: `p P`
  - Delete/change to end: `D C`
  - Yank line: `Y`
  - Indent: `>> <<`
  - Undo: `u`
  - Dot repeat: `.`
  - Go-to-line: `G` (last line), `gg` (first line), `<N>G`/`<N>gg`

  ## State machine

  The top-level state is `t:vim_state/0`:

      %{mode: :insert, inserted_text: ""}
      %{mode: :normal, command: command_state()}

  `t:command_state/0` tracks what sub-state the parser is in:

      :idle
      {:count, digits}
      {:operator, op, count}
      {:operator_count, op, count, digits}
      {:operator_find, op, count, find_type}
      {:operator_text_obj, op, count, scope}
      {:find, find_type, count}
      {:g, count}
      {:operator_g, op, count}
      {:replace, count}
      {:indent, dir, count}

  ## Cursor protocol

  Operators and motions receive a `t:cursor_context/0` map. Callers must
  supply callback functions for all cursor operations. The cursor context
  carries:

      %{
        cursor: cursor_value,          # opaque cursor — passed back to callbacks
        text: String.t(),              # full buffer text
        set_text: (String.t() -> :ok),
        set_offset: (non_neg_integer() -> :ok),
        enter_insert: (non_neg_integer() -> :ok),
        get_register: (() -> String.t()),
        set_register: ((String.t(), boolean()) -> :ok),
        get_last_find: (() -> {find_type(), String.t()} | nil),
        set_last_find: ((find_type(), String.t()) -> :ok),
        record_change: ((recorded_change()) -> :ok),
        # Cursor movement callbacks (return new cursor_value):
        cursor_left: (cursor_value() -> cursor_value()),
        cursor_right: (cursor_value() -> cursor_value()),
        cursor_down_logical: (cursor_value() -> cursor_value()),
        cursor_up_logical: (cursor_value() -> cursor_value()),
        cursor_down: (cursor_value() -> cursor_value()),
        cursor_up: (cursor_value() -> cursor_value()),
        cursor_next_vim_word: (cursor_value() -> cursor_value()),
        cursor_prev_vim_word: (cursor_value() -> cursor_value()),
        cursor_end_of_vim_word: (cursor_value() -> cursor_value()),
        cursor_next_word: (cursor_value() -> cursor_value()),
        cursor_prev_word: (cursor_value() -> cursor_value()),
        cursor_end_of_word: (cursor_value() -> cursor_value()),
        cursor_start_of_logical_line: (cursor_value() -> cursor_value()),
        cursor_first_non_blank: (cursor_value() -> cursor_value()),
        cursor_end_of_logical_line: (cursor_value() -> cursor_value()),
        cursor_start_of_last_line: (cursor_value() -> cursor_value()),
        cursor_start_of_first_line: (cursor_value() -> cursor_value()),
        cursor_go_to_line: (cursor_value(), non_neg_integer() -> cursor_value()),
        cursor_offset: (cursor_value() -> non_neg_integer()),
        cursor_find_character: (cursor_value(), String.t(), find_type(), non_neg_integer() -> non_neg_integer() | nil),
        cursor_at_end: (cursor_value() -> boolean()),
        cursor_next_offset: (cursor_value(), non_neg_integer() -> non_neg_integer()),
        cursor_snap_out_of_image_ref: (cursor_value(), non_neg_integer(), :start | :end -> non_neg_integer()),
        cursor_get_position: (cursor_value() -> %{line: non_neg_integer(), col: non_neg_integer()}),
        cursor_equals: (cursor_value(), cursor_value() -> boolean()),
        on_undo: (() -> :ok) | nil,
        on_dot_repeat: (() -> :ok) | nil,
      }

  ## Persistent state

  `t:persistent_state/0` survives across commands and is used for dot-repeat,
  register, and find memory:

      %{
        last_change: recorded_change() | nil,
        last_find: {find_type(), String.t()} | nil,
        register: String.t(),
        register_is_linewise: boolean()
      }
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type operator :: :delete | :change | :yank
  @type find_type :: :f | :F | :t | :T
  @type text_obj_scope :: :inner | :around

  @type command_state ::
          :idle
          | {:count, String.t()}
          | {:operator, operator(), non_neg_integer()}
          | {:operator_count, operator(), non_neg_integer(), String.t()}
          | {:operator_find, operator(), non_neg_integer(), find_type()}
          | {:operator_text_obj, operator(), non_neg_integer(), text_obj_scope()}
          | {:find, find_type(), non_neg_integer()}
          | {:g, non_neg_integer()}
          | {:operator_g, operator(), non_neg_integer()}
          | {:replace, non_neg_integer()}
          | {:indent, :> | :<, non_neg_integer()}

  @type vim_state ::
          %{mode: :insert, inserted_text: String.t()}
          | %{mode: :normal, command: command_state()}

  @type persistent_state :: %{
          last_change: recorded_change() | nil,
          last_find: {find_type(), String.t()} | nil,
          register: String.t(),
          register_is_linewise: boolean()
        }

  @type recorded_change ::
          {:insert, String.t()}
          | {:operator, operator(), String.t(), non_neg_integer()}
          | {:operator_text_obj, operator(), String.t(), text_obj_scope(), non_neg_integer()}
          | {:operator_find, operator(), find_type(), String.t(), non_neg_integer()}
          | {:replace, String.t(), non_neg_integer()}
          | {:x, non_neg_integer()}
          | {:toggle_case, non_neg_integer()}
          | {:indent, :> | :<, non_neg_integer()}
          | {:open_line, :above | :below}
          | {:join, non_neg_integer()}

  @type cursor_value :: any()

  @type text_object_range :: %{start: non_neg_integer(), end: non_neg_integer()} | nil

  @max_vim_count 10_000

  @operators %{"d" => :delete, "c" => :change, "y" => :yank}

  @simple_motions MapSet.new(["h", "l", "j", "k", "w", "b", "e", "W", "B", "E", "0", "^", "$"])

  @find_keys MapSet.new(["f", "F", "t", "T"])

  @text_obj_scopes %{"i" => :inner, "a" => :around}

  @text_obj_types MapSet.new([
    "w", "W",
    "\"", "'", "`",
    "(", ")", "b",
    "[", "]",
    "{", "}", "B",
    "<", ">"
  ])

  @pair_map %{
    "(" => {"(", ")"},
    ")" => {"(", ")"},
    "b" => {"(", ")"},
    "[" => {"[", "]"},
    "]" => {"[", "]"},
    "{" => {"{", "}"},
    "}" => {"{", "}"},
    "B" => {"{", "}"},
    "<" => {"<", ">"},
    ">" => {"<", ">"},
    "\"" => {"\"", "\""},
    "'" => {"'", "'"},
    "`" => {"`", "`"}
  }

  # ---------------------------------------------------------------------------
  # State factories
  # ---------------------------------------------------------------------------

  @doc "Create the initial vim state (INSERT mode)."
  @spec initial_vim_state() :: vim_state()
  def initial_vim_state, do: %{mode: :insert, inserted_text: ""}

  @doc "Create the initial persistent state."
  @spec initial_persistent_state() :: persistent_state()
  def initial_persistent_state do
    %{
      last_change: nil,
      last_find: nil,
      register: "",
      register_is_linewise: false
    }
  end

  # ---------------------------------------------------------------------------
  # Main transition entry point
  # ---------------------------------------------------------------------------

  @doc """
  Process one input character in NORMAL mode.

  `command` is the current `t:command_state/0`. `input` is the raw character
  string (single grapheme for most keys; empty string for backspace/delete in
  literal-char states like replace). `ctx` is the cursor context map.

  Returns `{next_command_state, execute_fn | nil}` where `execute_fn` is a
  zero-argument function to call for side effects. When it is `nil` the state
  changed but nothing needs to execute.

  Callers are responsible for calling `execute_fn.()` after receiving the
  result.
  """
  @spec transition(command_state(), String.t(), map()) ::
          {command_state(), (() -> :ok) | nil}
  def transition(state, input, ctx) do
    {next, execute} = do_transition(state, input, ctx)
    {next || state, execute}
  end

  defp do_transition(:idle, input, ctx), do: from_idle(input, ctx)
  defp do_transition({:count, _} = state, input, ctx), do: from_count(state, input, ctx)
  defp do_transition({:operator, _, _} = state, input, ctx), do: from_operator(state, input, ctx)
  defp do_transition({:operator_count, _, _, _} = state, input, ctx), do: from_operator_count(state, input, ctx)
  defp do_transition({:operator_find, _, _, _} = state, input, ctx), do: from_operator_find(state, input, ctx)
  defp do_transition({:operator_text_obj, _, _, _} = state, input, ctx), do: from_operator_text_obj(state, input, ctx)
  defp do_transition({:find, _, _} = state, input, ctx), do: from_find(state, input, ctx)
  defp do_transition({:g, _} = state, input, ctx), do: from_g(state, input, ctx)
  defp do_transition({:operator_g, _, _} = state, input, ctx), do: from_operator_g(state, input, ctx)
  defp do_transition({:replace, _} = state, input, ctx), do: from_replace(state, input, ctx)
  defp do_transition({:indent, _, _} = state, input, ctx), do: from_indent(state, input, ctx)

  # ---------------------------------------------------------------------------
  # Transition: :idle
  # ---------------------------------------------------------------------------

  defp from_idle(input, ctx) do
    cond do
      Regex.match?(~r/[1-9]/, input) ->
        {{:count, input}, nil}

      input == "0" ->
        {
          :idle,
          fn ->
            offset = apply_cursor_fn(ctx, :cursor_start_of_logical_line, [ctx.cursor])
            ctx.set_offset.(cursor_offset(ctx, offset))
          end
        }

      true ->
        case handle_normal_input(input, 1, ctx) do
          nil -> {:idle, nil}
          result -> result
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Transition: {:count, digits}
  # ---------------------------------------------------------------------------

  defp from_count({:count, digits}, input, ctx) do
    if Regex.match?(~r/[0-9]/, input) do
      new_digits = digits <> input
      count = min(String.to_integer(new_digits), @max_vim_count)
      {{:count, to_string(count)}, nil}
    else
      count = String.to_integer(digits)
      case handle_normal_input(input, count, ctx) do
        nil -> {:idle, nil}
        result -> result
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Transition: {:operator, op, count}
  # ---------------------------------------------------------------------------

  defp from_operator({:operator, op, count}, input, ctx) do
    # dd / cc / yy → line operation
    if input == operator_first_char(op) do
      {:idle, fn -> execute_line_op(op, count, ctx) end}
    else
      cond do
        Regex.match?(~r/[0-9]/, input) ->
          {{:operator_count, op, count, input}, nil}

        true ->
          case handle_operator_input(op, count, input, ctx) do
            nil -> {:idle, nil}
            result -> result
          end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Transition: {:operator_count, op, count, digits}
  # ---------------------------------------------------------------------------

  defp from_operator_count({:operator_count, op, count, digits}, input, ctx) do
    if Regex.match?(~r/[0-9]/, input) do
      new_digits = digits <> input
      parsed = min(String.to_integer(new_digits), @max_vim_count)
      {{:operator_count, op, count, to_string(parsed)}, nil}
    else
      motion_count = String.to_integer(digits)
      effective_count = count * motion_count
      case handle_operator_input(op, effective_count, input, ctx) do
        nil -> {:idle, nil}
        result -> result
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Transition: {:operator_find, op, count, find_type}
  # ---------------------------------------------------------------------------

  defp from_operator_find({:operator_find, op, count, find_type}, input, ctx) do
    {:idle, fn -> execute_operator_find(op, find_type, input, count, ctx) end}
  end

  # ---------------------------------------------------------------------------
  # Transition: {:operator_text_obj, op, count, scope}
  # ---------------------------------------------------------------------------

  defp from_operator_text_obj({:operator_text_obj, op, count, scope}, input, ctx) do
    if MapSet.member?(@text_obj_types, input) do
      {:idle, fn -> execute_operator_text_obj(op, scope, input, count, ctx) end}
    else
      {:idle, nil}
    end
  end

  # ---------------------------------------------------------------------------
  # Transition: {:find, find_type, count}
  # ---------------------------------------------------------------------------

  defp from_find({:find, find_type, count}, input, ctx) do
    {:idle,
     fn ->
       result = ctx.cursor_find_character.(ctx.cursor, input, find_type, count)
       if result != nil do
         ctx.set_offset.(result)
         ctx.set_last_find.({find_type, input})
       end
     end}
  end

  # ---------------------------------------------------------------------------
  # Transition: {:g, count}
  # ---------------------------------------------------------------------------

  defp from_g({:g, count}, input, ctx) do
    case input do
      dir when dir in ["j", "k"] ->
        {:idle,
         fn ->
           target = resolve_motion("g#{dir}", ctx.cursor, count, ctx)
           ctx.set_offset.(cursor_offset(ctx, target))
         end}

      "g" ->
        {:idle,
         fn ->
           if count > 1 do
             lines = String.split(ctx.text, "\n")
             target_line = min(count - 1, length(lines) - 1)
             offset = lines |> Enum.take(target_line) |> Enum.join("\n") |> byte_size()
             actual_offset = if target_line > 0, do: offset + 1, else: offset
             ctx.set_offset.(actual_offset)
           else
             first = apply_cursor_fn(ctx, :cursor_start_of_first_line, [ctx.cursor])
             ctx.set_offset.(cursor_offset(ctx, first))
           end
         end}

      _ ->
        {:idle, nil}
    end
  end

  # ---------------------------------------------------------------------------
  # Transition: {:operator_g, op, count}
  # ---------------------------------------------------------------------------

  defp from_operator_g({:operator_g, op, count}, input, ctx) do
    case input do
      dir when dir in ["j", "k"] ->
        {:idle, fn -> execute_operator_motion(op, "g#{dir}", count, ctx) end}

      "g" ->
        {:idle, fn -> execute_operator_gg(op, count, ctx) end}

      _ ->
        {:idle, nil}
    end
  end

  # ---------------------------------------------------------------------------
  # Transition: {:replace, count}
  # ---------------------------------------------------------------------------

  defp from_replace({:replace, _count}, "", _ctx), do: {:idle, nil}

  defp from_replace({:replace, count}, input, ctx) do
    {:idle, fn -> execute_replace(input, count, ctx) end}
  end

  # ---------------------------------------------------------------------------
  # Transition: {:indent, dir, count}
  # ---------------------------------------------------------------------------

  defp from_indent({:indent, dir, count}, input, ctx) do
    if input == (if dir == :>, do: ">", else: "<") do
      {:idle, fn -> execute_indent(dir, count, ctx) end}
    else
      {:idle, nil}
    end
  end

  # ---------------------------------------------------------------------------
  # Shared: handle_normal_input/3
  # Handles input that is valid in both :idle and {:count, _} states.
  # ---------------------------------------------------------------------------

  defp handle_normal_input(input, count, ctx) do
    op = Map.get(@operators, input)

    cond do
      op != nil ->
        {{:operator, op, count}, nil}

      MapSet.member?(@simple_motions, input) ->
        {
          :idle,
          fn ->
            target = resolve_motion(input, ctx.cursor, count, ctx)
            ctx.set_offset.(cursor_offset(ctx, target))
          end
        }

      MapSet.member?(@find_keys, input) ->
        {{:find, String.to_existing_atom(input), count}, nil}

      input == "g" ->
        {{:g, count}, nil}

      input == "r" ->
        {{:replace, count}, nil}

      input in [">", "<"] ->
        {{:indent, String.to_existing_atom(input), count}, nil}

      input == "~" ->
        {:idle, fn -> execute_toggle_case(count, ctx) end}

      input == "x" ->
        {:idle, fn -> execute_x(count, ctx) end}

      input == "J" ->
        {:idle, fn -> execute_join(count, ctx) end}

      input in ["p", "P"] ->
        {:idle, fn -> execute_paste(input == "p", count, ctx) end}

      input == "D" ->
        {:idle, fn -> execute_operator_motion(:delete, "$", 1, ctx) end}

      input == "C" ->
        {:idle, fn -> execute_operator_motion(:change, "$", 1, ctx) end}

      input == "Y" ->
        {:idle, fn -> execute_line_op(:yank, count, ctx) end}

      input == "G" ->
        {:idle,
         fn ->
           if count == 1 do
             last = apply_cursor_fn(ctx, :cursor_start_of_last_line, [ctx.cursor])
             ctx.set_offset.(cursor_offset(ctx, last))
           else
             target = apply_cursor_fn(ctx, :cursor_go_to_line, [ctx.cursor, count])
             ctx.set_offset.(cursor_offset(ctx, target))
           end
         end}

      input == "." ->
        {:idle, fn -> ctx.on_dot_repeat && ctx.on_dot_repeat.() end}

      input in [";", ","] ->
        {:idle, fn -> execute_repeat_find(input == ",", count, ctx) end}

      input == "u" ->
        {:idle, fn -> ctx.on_undo && ctx.on_undo.() end}

      input == "i" ->
        {:idle, fn -> ctx.enter_insert.(cursor_offset(ctx, ctx.cursor)) end}

      input == "I" ->
        {:idle,
         fn ->
           first_non_blank = apply_cursor_fn(ctx, :cursor_first_non_blank, [ctx.cursor])
           ctx.enter_insert.(cursor_offset(ctx, first_non_blank))
         end}

      input == "a" ->
        {:idle,
         fn ->
           at_end = ctx.cursor_at_end.(ctx.cursor)
           new_offset =
             if at_end do
               cursor_offset(ctx, ctx.cursor)
             else
               right = apply_cursor_fn(ctx, :cursor_right, [ctx.cursor])
               cursor_offset(ctx, right)
             end

           ctx.enter_insert.(new_offset)
         end}

      input == "A" ->
        {:idle,
         fn ->
           eol = apply_cursor_fn(ctx, :cursor_end_of_logical_line, [ctx.cursor])
           ctx.enter_insert.(cursor_offset(ctx, eol))
         end}

      input == "o" ->
        {:idle, fn -> execute_open_line(:below, ctx) end}

      input == "O" ->
        {:idle, fn -> execute_open_line(:above, ctx) end}

      true ->
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # Shared: handle_operator_input/4
  # ---------------------------------------------------------------------------

  defp handle_operator_input(op, count, input, ctx) do
    scope = Map.get(@text_obj_scopes, input)

    cond do
      scope != nil ->
        {{:operator_text_obj, op, count, scope}, nil}

      MapSet.member?(@find_keys, input) ->
        {{:operator_find, op, count, String.to_existing_atom(input)}, nil}

      MapSet.member?(@simple_motions, input) ->
        {:idle, fn -> execute_operator_motion(op, input, count, ctx) end}

      input == "G" ->
        {:idle, fn -> execute_operator_g(op, count, ctx) end}

      input == "g" ->
        {{:operator_g, op, count}, nil}

      true ->
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # Motion resolver
  # ---------------------------------------------------------------------------

  @doc """
  Resolve a motion to a target cursor value.

  Applies the motion `count` times, stopping early if the cursor stops moving.
  """
  @spec resolve_motion(String.t(), cursor_value(), non_neg_integer(), map()) :: cursor_value()
  def resolve_motion(key, cursor, count, ctx) do
    Enum.reduce_while(1..count//1, cursor, fn _i, cur ->
      next = apply_single_motion(key, cur, ctx)
      if ctx.cursor_equals.(next, cur), do: {:halt, cur}, else: {:cont, next}
    end)
  end

  defp apply_single_motion(key, cursor, ctx) do
    case key do
      "h" -> apply_cursor_fn(ctx, :cursor_left, [cursor])
      "l" -> apply_cursor_fn(ctx, :cursor_right, [cursor])
      "j" -> apply_cursor_fn(ctx, :cursor_down_logical, [cursor])
      "k" -> apply_cursor_fn(ctx, :cursor_up_logical, [cursor])
      "gj" -> apply_cursor_fn(ctx, :cursor_down, [cursor])
      "gk" -> apply_cursor_fn(ctx, :cursor_up, [cursor])
      "w" -> apply_cursor_fn(ctx, :cursor_next_vim_word, [cursor])
      "b" -> apply_cursor_fn(ctx, :cursor_prev_vim_word, [cursor])
      "e" -> apply_cursor_fn(ctx, :cursor_end_of_vim_word, [cursor])
      "W" -> apply_cursor_fn(ctx, :cursor_next_word, [cursor])
      "B" -> apply_cursor_fn(ctx, :cursor_prev_word, [cursor])
      "E" -> apply_cursor_fn(ctx, :cursor_end_of_word, [cursor])
      "0" -> apply_cursor_fn(ctx, :cursor_start_of_logical_line, [cursor])
      "^" -> apply_cursor_fn(ctx, :cursor_first_non_blank, [cursor])
      "$" -> apply_cursor_fn(ctx, :cursor_end_of_logical_line, [cursor])
      "G" -> apply_cursor_fn(ctx, :cursor_start_of_last_line, [cursor])
      _ -> cursor
    end
  end

  defp is_inclusive_motion?(key), do: key in ["e", "E", "$"]
  defp is_linewise_motion?(key), do: key in ["j", "k", "G", "gg"]

  # ---------------------------------------------------------------------------
  # Operator execution
  # ---------------------------------------------------------------------------

  defp execute_operator_motion(op, motion, count, ctx) do
    target = resolve_motion(motion, ctx.cursor, count, ctx)
    if ctx.cursor_equals.(target, ctx.cursor) do
      :ok
    else
      {from, to, linewise} = get_operator_range(ctx.cursor, target, motion, op, count, ctx)
      apply_operator(op, from, to, linewise, ctx)
      ctx.record_change.({:operator, op, motion, count})
    end
  end

  defp execute_operator_find(op, find_type, char, count, ctx) do
    target_offset = ctx.cursor_find_character.(ctx.cursor, char, find_type, count)
    if target_offset == nil do
      :ok
    else
      # Reconstruct a fake cursor at that offset
      {from, to} = get_operator_range_for_find(cursor_offset(ctx, ctx.cursor), target_offset, ctx)
      apply_operator(op, from, to, false, ctx)
      ctx.set_last_find.({find_type, char})
      ctx.record_change.({:operator_find, op, find_type, char, count})
    end
  end

  defp execute_operator_text_obj(op, scope, obj_type, count, ctx) do
    range = find_text_object(ctx.text, cursor_offset(ctx, ctx.cursor), obj_type, scope == :inner)
    if range == nil do
      :ok
    else
      apply_operator(op, range.start, range.end, false, ctx)
      ctx.record_change.({:operator_text_obj, op, obj_type, scope, count})
    end
  end

  defp execute_line_op(op, count, ctx) do
    text = ctx.text
    lines = String.split(text, "\n")
    cursor_off = cursor_offset(ctx, ctx.cursor)
    current_line = text |> String.slice(0, cursor_off) |> count_char("\n")
    lines_to_affect = min(count, length(lines) - current_line)
    line_start = cursor_start_of_line_offset(text, current_line)

    {line_end, _} =
      Enum.reduce_while(0..(lines_to_affect - 1)//1, {line_start, 0}, fn _i, {pos, _acc} ->
        next_newline = :binary.match(text, "\n", scope: {pos, byte_size(text) - pos})
        case next_newline do
          {idx, _len} -> {:cont, {idx + 1, 0}}
          :nomatch -> {:halt, {byte_size(text), 0}}
        end
      end)

    content = String.slice(text, line_start, line_end - line_start)
    content = if String.ends_with?(content, "\n"), do: content, else: content <> "\n"
    ctx.set_register.(content, true)

    case op do
      :yank ->
        ctx.set_offset.(line_start)

      :delete ->
        delete_start = line_start
        delete_end = line_end

        {delete_start, delete_end} =
          if delete_end == byte_size(text) and delete_start > 0 and
               String.at(text, delete_start - 1) == "\n" do
            {delete_start - 1, delete_end}
          else
            {delete_start, delete_end}
          end

        new_text = String.slice(text, 0, delete_start) <> String.slice(text, delete_end, byte_size(text) - delete_end)
        ctx.set_text.(if new_text == "", do: "", else: new_text)
        ctx.set_offset.(min(delete_start, max(0, byte_size(new_text) - 1)))

      :change ->
        if length(lines) == 1 do
          ctx.set_text.("")
          ctx.enter_insert.(0)
        else
          before_lines = Enum.take(lines, current_line)
          after_lines = Enum.drop(lines, current_line + lines_to_affect)
          new_text = Enum.join(before_lines ++ [""] ++ after_lines, "\n")
          ctx.set_text.(new_text)
          ctx.enter_insert.(line_start)
        end
    end

    ctx.record_change.({:operator, op, String.slice(to_string(op), 0, 1), count})
  end

  defp execute_x(count, ctx) do
    from = cursor_offset(ctx, ctx.cursor)
    if from >= byte_size(ctx.text) do
      :ok
    else
      to = advance_graphemes(ctx.text, from, count)
      deleted = String.slice(ctx.text, from, to - from)
      new_text = String.slice(ctx.text, 0, from) <> String.slice(ctx.text, to, byte_size(ctx.text) - to)
      ctx.set_register.(deleted, false)
      ctx.set_text.(new_text)
      max_off = max(0, byte_size(new_text) - last_grapheme_length(new_text))
      ctx.set_offset.(min(from, max_off))
      ctx.record_change.({:x, count})
    end
  end

  defp execute_replace(char, count, ctx) do
    offset = cursor_offset(ctx, ctx.cursor)
    text = ctx.text

    {new_text, final_offset} =
      Enum.reduce_while(0..(count - 1)//1, {text, offset}, fn _i, {t, off} ->
        if off >= byte_size(t) do
          {:halt, {t, off}}
        else
          grapheme_len = first_grapheme_length(String.slice(t, off, byte_size(t) - off))
          new_t = String.slice(t, 0, off) <> char <> String.slice(t, off + grapheme_len, byte_size(t) - off - grapheme_len)
          {:cont, {new_t, off + byte_size(char)}}
        end
      end)

    ctx.set_text.(new_text)
    ctx.set_offset.(max(0, final_offset - byte_size(char)))
    ctx.record_change.({:replace, char, count})
  end

  defp execute_toggle_case(count, ctx) do
    start_offset = cursor_offset(ctx, ctx.cursor)
    if start_offset >= byte_size(ctx.text), do: :ok, else: do_toggle_case(start_offset, count, ctx)
  end

  defp do_toggle_case(start_offset, count, ctx) do
    text = ctx.text
    text_bytes = byte_size(text)

    {new_text, final_offset} =
      Enum.reduce_while(0..(count - 1)//1, {text, start_offset}, fn _i, {t, off} ->
        if off >= byte_size(t) do
          {:halt, {t, off}}
        else
          grapheme = String.first(String.slice(t, off, text_bytes - off)) || ""
          grapheme_len = byte_size(grapheme)
          toggled =
            if String.upcase(grapheme) == grapheme,
              do: String.downcase(grapheme),
              else: String.upcase(grapheme)

          new_t =
            String.slice(t, 0, off) <>
              toggled <>
              String.slice(t, off + grapheme_len, byte_size(t) - off - grapheme_len)

          {:cont, {new_t, off + byte_size(toggled)}}
        end
      end)

    ctx.set_text.(new_text)
    ctx.set_offset.(final_offset)
    ctx.record_change.({:toggle_case, count})
  end

  defp execute_join(count, ctx) do
    text = ctx.text
    lines = String.split(text, "\n")
    %{line: current_line} = ctx.cursor_get_position.(ctx.cursor)

    if current_line >= length(lines) - 1 do
      :ok
    else
      lines_to_join = min(count, length(lines) - current_line - 1)
      joined_line = Enum.at(lines, current_line, "")
      cursor_pos = byte_size(joined_line)

      joined_line =
        Enum.reduce(1..lines_to_join//1, joined_line, fn i, acc ->
          next_line = lines |> Enum.at(current_line + i, "") |> String.trim_leading()
          if next_line != "" do
            if String.ends_with?(acc, " ") or acc == "", do: acc <> next_line, else: acc <> " " <> next_line
          else
            acc
          end
        end)

      new_lines =
        Enum.take(lines, current_line) ++
          [joined_line] ++
          Enum.drop(lines, current_line + lines_to_join + 1)

      new_text = Enum.join(new_lines, "\n")
      ctx.set_text.(new_text)
      ctx.set_offset.(get_line_start_offset(new_lines, current_line) + cursor_pos)
      ctx.record_change.({:join, count})
    end
  end

  defp execute_paste(after_cursor, count, ctx) do
    register = ctx.get_register.()
    if register == "" do
      :ok
    else
      is_linewise = String.ends_with?(register, "\n")
      content = if is_linewise, do: String.slice(register, 0, byte_size(register) - 1), else: register

      if is_linewise do
        text = ctx.text
        lines = String.split(text, "\n")
        %{line: current_line} = ctx.cursor_get_position.(ctx.cursor)
        insert_line = if after_cursor, do: current_line + 1, else: current_line
        content_lines = String.split(content, "\n")
        repeated_lines = List.duplicate(content_lines, count) |> List.flatten()

        new_lines =
          Enum.take(lines, insert_line) ++
            repeated_lines ++
            Enum.drop(lines, insert_line)

        new_text = Enum.join(new_lines, "\n")
        ctx.set_text.(new_text)
        ctx.set_offset.(get_line_start_offset(new_lines, insert_line))
      else
        text_to_insert = String.duplicate(content, count)
        cur_off = cursor_offset(ctx, ctx.cursor)

        insert_point =
          if after_cursor and cur_off < byte_size(ctx.text) do
            ctx.cursor_next_offset.(ctx.cursor, cur_off)
          else
            cur_off
          end

        new_text =
          String.slice(ctx.text, 0, insert_point) <>
            text_to_insert <>
            String.slice(ctx.text, insert_point, byte_size(ctx.text) - insert_point)

        last_gr_len = last_grapheme_length(text_to_insert)
        new_offset = max(insert_point, insert_point + byte_size(text_to_insert) - last_gr_len)

        ctx.set_text.(new_text)
        ctx.set_offset.(new_offset)
      end
    end
  end

  defp execute_indent(dir, count, ctx) do
    text = ctx.text
    lines = String.split(text, "\n")
    %{line: current_line} = ctx.cursor_get_position.(ctx.cursor)
    lines_to_affect = min(count, length(lines) - current_line)
    indent = "  "

    new_lines =
      Enum.with_index(lines)
      |> Enum.map(fn {line, idx} ->
        if idx >= current_line and idx < current_line + lines_to_affect do
          case dir do
            :> ->
              indent <> line

            :< ->
              cond do
                String.starts_with?(line, indent) -> String.slice(line, byte_size(indent), byte_size(line) - byte_size(indent))
                String.starts_with?(line, "\t") -> String.slice(line, 1, byte_size(line) - 1)
                true ->
                  # Remove as much leading whitespace as possible up to indent length
                  stripped = String.trim_leading(line)
                  removed = byte_size(line) - byte_size(stripped)
                  to_remove = min(removed, byte_size(indent))
                  String.slice(line, to_remove, byte_size(line) - to_remove)
              end
          end
        else
          line
        end
      end)

    new_text = Enum.join(new_lines, "\n")
    current_line_text = Enum.at(new_lines, current_line, "")
    first_non_blank = byte_size(String.trim_leading(current_line_text) |> then(fn stripped ->
      leading = byte_size(current_line_text) - byte_size(stripped)
      String.slice(current_line_text, 0, leading)
    end))

    ctx.set_text.(new_text)
    ctx.set_offset.(get_line_start_offset(new_lines, current_line) + first_non_blank)
    ctx.record_change.({:indent, dir, count})
  end

  defp execute_open_line(direction, ctx) do
    text = ctx.text
    lines = String.split(text, "\n")
    %{line: current_line} = ctx.cursor_get_position.(ctx.cursor)
    insert_line = if direction == :below, do: current_line + 1, else: current_line

    new_lines =
      Enum.take(lines, insert_line) ++
        [""] ++
        Enum.drop(lines, insert_line)

    new_text = Enum.join(new_lines, "\n")
    ctx.set_text.(new_text)
    ctx.enter_insert.(get_line_start_offset(new_lines, insert_line))
    ctx.record_change.({:open_line, direction})
  end

  defp execute_operator_g(op, count, ctx) do
    target =
      if count == 1 do
        apply_cursor_fn(ctx, :cursor_start_of_last_line, [ctx.cursor])
      else
        apply_cursor_fn(ctx, :cursor_go_to_line, [ctx.cursor, count])
      end

    if ctx.cursor_equals.(target, ctx.cursor) do
      :ok
    else
      {from, to, linewise} = get_operator_range(ctx.cursor, target, "G", op, count, ctx)
      apply_operator(op, from, to, linewise, ctx)
      ctx.record_change.({:operator, op, "G", count})
    end
  end

  defp execute_operator_gg(op, count, ctx) do
    target =
      if count == 1 do
        apply_cursor_fn(ctx, :cursor_start_of_first_line, [ctx.cursor])
      else
        apply_cursor_fn(ctx, :cursor_go_to_line, [ctx.cursor, count])
      end

    if ctx.cursor_equals.(target, ctx.cursor) do
      :ok
    else
      {from, to, linewise} = get_operator_range(ctx.cursor, target, "gg", op, count, ctx)
      apply_operator(op, from, to, linewise, ctx)
      ctx.record_change.({:operator, op, "gg", count})
    end
  end

  defp execute_repeat_find(reverse, count, ctx) do
    last_find = ctx.get_last_find.()
    if last_find == nil do
      :ok
    else
      {find_type, char} = last_find

      effective_find_type =
        if reverse do
          case find_type do
            :f -> :F
            :F -> :f
            :t -> :T
            :T -> :t
          end
        else
          find_type
        end

      result = ctx.cursor_find_character.(ctx.cursor, char, effective_find_type, count)
      if result != nil, do: ctx.set_offset.(result)
    end
  end

  # ---------------------------------------------------------------------------
  # Operator range calculation
  # ---------------------------------------------------------------------------

  defp get_operator_range(cursor, target, motion, op, count, ctx) do
    cur_off = cursor_offset(ctx, cursor)
    target_off = cursor_offset(ctx, target)

    from = min(cur_off, target_off)
    to = max(cur_off, target_off)
    text = ctx.text

    {from, to, linewise} =
      cond do
        op == :change and motion in ["w", "W"] ->
          # cw/cW changes to end of word, not start of next word
          word_cursor =
            Enum.reduce(0..(count - 2)//1, cursor, fn _i, c ->
              if motion == "w",
                do: apply_cursor_fn(ctx, :cursor_next_vim_word, [c]),
                else: apply_cursor_fn(ctx, :cursor_next_word, [c])
            end)

          word_end =
            if motion == "w",
              do: apply_cursor_fn(ctx, :cursor_end_of_vim_word, [word_cursor]),
              else: apply_cursor_fn(ctx, :cursor_end_of_word, [word_cursor])

          new_to = ctx.cursor_next_offset.(word_end, cursor_offset(ctx, word_end))
          {from, new_to, false}

        is_linewise_motion?(motion) ->
          next_newline_pos = :binary.match(text, "\n", scope: {to, byte_size(text) - to})

          {new_from, new_to} =
            case next_newline_pos do
              :nomatch ->
                new_to = byte_size(text)
                new_from = if from > 0 and String.at(text, from - 1) == "\n", do: from - 1, else: from
                {new_from, new_to}

              {idx, _} ->
                {from, idx + 1}
            end

          {new_from, new_to, true}

        is_inclusive_motion?(motion) and cur_off <= target_off ->
          # Reconstruct a cursor-like thing from target_off to advance by one grapheme
          new_to = advance_one_grapheme(text, to)
          {from, new_to, false}

        true ->
          {from, to, false}
      end

    # Snap image ref boundaries
    from = ctx.cursor_snap_out_of_image_ref.(cursor, from, :start)
    to = ctx.cursor_snap_out_of_image_ref.(cursor, to, :end)

    {from, to, linewise}
  end

  defp get_operator_range_for_find(cur_off, target_off, ctx) do
    from = min(cur_off, target_off)
    max_off = max(cur_off, target_off)
    # Build a fake cursor value at max_off to call next_offset
    to = advance_one_grapheme(ctx.text, max_off)
    {from, to}
  end

  defp apply_operator(op, from, to, linewise, ctx) do
    text = ctx.text
    content = String.slice(text, from, to - from)
    content = if linewise and not String.ends_with?(content, "\n"), do: content <> "\n", else: content
    ctx.set_register.(content, linewise)

    case op do
      :yank ->
        ctx.set_offset.(from)

      :delete ->
        new_text = String.slice(text, 0, from) <> String.slice(text, to, byte_size(text) - to)
        ctx.set_text.(if new_text == "", do: "", else: new_text)
        max_off = max(0, byte_size(new_text) - last_grapheme_length(new_text))
        ctx.set_offset.(min(from, max_off))

      :change ->
        new_text = String.slice(text, 0, from) <> String.slice(text, to, byte_size(text) - to)
        ctx.set_text.(if new_text == "", do: "", else: new_text)
        ctx.enter_insert.(from)
    end
  end

  # ---------------------------------------------------------------------------
  # Text object finder
  # ---------------------------------------------------------------------------

  @doc """
  Find a text object at the given byte offset.

  `object_type` is one of: `"w"`, `"W"`, `"\""`, `"'"`, `` "`" ``, `"("`,
  `")"`, `"b"`, `"["`, `"]"`, `"{"`, `"}"`, `"B"`, `"<"`, `">"`.

  Returns `%{start: non_neg_integer(), end: non_neg_integer()}` or `nil`.
  """
  @spec find_text_object(String.t(), non_neg_integer(), String.t(), boolean()) ::
          text_object_range()
  def find_text_object(text, offset, object_type, is_inner) do
    cond do
      object_type == "w" -> find_word_object(text, offset, is_inner, &vim_word_char?/1)
      object_type == "W" -> find_word_object(text, offset, is_inner, &(not vim_whitespace?(&1)))
      Map.has_key?(@pair_map, object_type) ->
        {open, close} = @pair_map[object_type]
        if open == close,
          do: find_quote_object(text, offset, open, is_inner),
          else: find_bracket_object(text, offset, open, close, is_inner)
      true -> nil
    end
  end

  defp find_word_object(text, offset, is_inner, word_char_fn) do
    graphemes = String.graphemes(text)

    grapheme_idx =
      graphemes
      |> Enum.with_index()
      |> Enum.reduce_while({length(graphemes) - 1, 0}, fn {g, idx}, {best, byte_off} ->
        g_len = byte_size(g)
        next_byte = byte_off + g_len

        if byte_off <= offset and offset < next_byte do
          {:halt, {idx, byte_off}}
        else
          {:cont, {best, next_byte}}
        end
      end)
      |> elem(0)

    grapheme_at = fn idx -> Enum.at(graphemes, idx, "") end
    is_ws = fn idx -> vim_whitespace?(grapheme_at.(idx)) end
    is_word = fn idx -> word_char_fn.(grapheme_at.(idx)) end
    is_punct = fn idx -> vim_punctuation?(grapheme_at.(idx)) end

    start_idx = grapheme_idx
    end_idx = grapheme_idx

    offset_at = fn idx ->
      graphemes |> Enum.take(idx) |> Enum.map(&byte_size/1) |> Enum.sum()
    end

    # For whitespace, return immediately without adjusting for surrounding ws
    if is_ws.(grapheme_idx) do
      si = while_decreasing(start_idx, 0, is_ws)
      ei = while_increasing(end_idx, length(graphemes), is_ws)
      %{start: offset_at.(si), end: offset_at.(ei)}
    else
      {start_idx, end_idx} =
        cond do
          is_word.(grapheme_idx) ->
            si = while_decreasing(start_idx, 0, is_word)
            ei = while_increasing(end_idx, length(graphemes), is_word)
            {si, ei}

          is_punct.(grapheme_idx) ->
            si = while_decreasing(start_idx, 0, is_punct)
            ei = while_increasing(end_idx, length(graphemes), is_punct)
            {si, ei}

          true ->
            {start_idx, end_idx}
        end

      {start_idx, end_idx} =
        if not is_inner do
          cond do
            end_idx < length(graphemes) and is_ws.(end_idx) ->
              ei = while_increasing(end_idx, length(graphemes), is_ws)
              {start_idx, ei}

            start_idx > 0 and is_ws.(start_idx - 1) ->
              si = while_decreasing(start_idx, 0, is_ws)
              {si, end_idx}

            true ->
              {start_idx, end_idx}
          end
        else
          {start_idx, end_idx}
        end

      %{start: offset_at.(start_idx), end: offset_at.(end_idx)}
    end
  end

  defp while_decreasing(idx, min_val, pred_fn) do
    if idx > min_val and pred_fn.(idx - 1), do: while_decreasing(idx - 1, min_val, pred_fn), else: idx
  end

  defp while_increasing(idx, max_val, pred_fn) do
    if idx < max_val and pred_fn.(idx), do: while_increasing(idx + 1, max_val, pred_fn), else: idx
  end

  defp find_quote_object(text, offset, quote_char, is_inner) do
    line_start = case :binary.match(text, "\n", scope: {0, offset}) do
      :nomatch -> 0
      {idx, _} when idx < offset ->
        # Find last newline before offset
        scan_last_newline(text, offset)
      _ -> 0
    end

    line_end_search = :binary.match(text, "\n", scope: {offset, byte_size(text) - offset})
    line_end = case line_end_search do
      :nomatch -> byte_size(text)
      {idx, _} -> idx
    end

    line = String.slice(text, line_start, line_end - line_start)
    pos_in_line = offset - line_start

    positions =
      line
      |> String.graphemes()
      |> Enum.with_index()
      |> Enum.reduce({[], 0}, fn {g, _gi}, {acc, byte_off} ->
        acc = if g == quote_char, do: acc ++ [byte_off], else: acc
        {acc, byte_off + byte_size(g)}
      end)
      |> elem(0)

    # Pair quotes: 0-1, 2-3, ...
    find_matching_pair(positions, pos_in_line, line_start, is_inner, quote_char)
  end

  defp scan_last_newline(text, offset) do
    # Binary scan backwards for last newline
    case String.reverse(String.slice(text, 0, offset)) do
      "" -> 0
      rev ->
        case :binary.match(rev, "\n") do
          :nomatch -> 0
          {idx, _} -> offset - idx
        end
    end
  end

  defp find_matching_pair([], _pos, _line_start, _is_inner, _qchar), do: nil
  defp find_matching_pair([_], _pos, _line_start, _is_inner, _qchar), do: nil

  defp find_matching_pair([qs, qe | rest], pos, line_start, is_inner, qchar) do
    if qs <= pos and pos <= qe do
      if is_inner,
        do: %{start: line_start + qs + 1, end: line_start + qe},
        else: %{start: line_start + qs, end: line_start + qe + 1}
    else
      find_matching_pair(rest, pos, line_start, is_inner, qchar)
    end
  end

  defp find_bracket_object(text, offset, open, close, is_inner) do
    # Scan backwards from offset to find matching open bracket
    start = scan_for_open(text, offset, open, close)
    if start == -1 do
      nil
    else
      # Scan forward from start+1 to find matching close bracket
      the_end = scan_for_close(text, start + byte_size(open), open, close)
      if the_end == -1 do
        nil
      else
        if is_inner,
          do: %{start: start + byte_size(open), end: the_end},
          else: %{start: start, end: the_end + byte_size(close)}
      end
    end
  end

  defp scan_for_open(text, start_offset, open, close) do
    len = byte_size(text)
    do_backward_scan(text, start_offset, open, close, 0, len)
  end

  defp do_backward_scan(_text, pos, _open, _close, _depth, _len) when pos < 0, do: -1

  defp do_backward_scan(text, pos, open, close, depth, len) do
    ch_close = if pos + byte_size(close) <= len, do: String.slice(text, pos, byte_size(close)), else: ""
    ch_open = if pos + byte_size(open) <= len, do: String.slice(text, pos, byte_size(open)), else: ""

    cond do
      ch_close == close and pos != -1 -> do_backward_scan(text, pos - 1, open, close, depth + 1, len)
      ch_open == open and depth == 0 -> pos
      ch_open == open -> do_backward_scan(text, pos - 1, open, close, depth - 1, len)
      true -> do_backward_scan(text, pos - 1, open, close, depth, len)
    end
  end

  defp scan_for_close(text, from, open, close) do
    len = byte_size(text)
    do_forward_scan(text, from, open, close, 0, len)
  end

  defp do_forward_scan(_text, pos, _open, _close, _depth, len) when pos >= len, do: -1

  defp do_forward_scan(text, pos, open, close, depth, len) do
    ch_open = if pos + byte_size(open) <= len, do: String.slice(text, pos, byte_size(open)), else: ""
    ch_close = if pos + byte_size(close) <= len, do: String.slice(text, pos, byte_size(close)), else: ""

    cond do
      ch_open == open -> do_forward_scan(text, pos + byte_size(open), open, close, depth + 1, len)
      ch_close == close and depth == 0 -> pos
      ch_close == close -> do_forward_scan(text, pos + byte_size(close), open, close, depth - 1, len)
      true -> do_forward_scan(text, pos + 1, open, close, depth, len)
    end
  end

  # ---------------------------------------------------------------------------
  # Character class helpers (mirroring Cursor.js utilities)
  # ---------------------------------------------------------------------------

  defp vim_whitespace?(ch), do: ch in [" ", "\t", "\n", "\r"]
  defp vim_word_char?(ch), do: Regex.match?(~r/[a-zA-Z0-9_]/u, ch)
  defp vim_punctuation?(ch), do: not vim_whitespace?(ch) and not vim_word_char?(ch)

  # ---------------------------------------------------------------------------
  # Grapheme / offset helpers
  # ---------------------------------------------------------------------------

  defp advance_graphemes(text, from, count) do
    Enum.reduce(1..count//1, from, fn _i, off ->
      if off >= byte_size(text) do
        off
      else
        grapheme_len = first_grapheme_length(String.slice(text, off, byte_size(text) - off))
        off + grapheme_len
      end
    end)
  end

  defp advance_one_grapheme(text, off) do
    if off >= byte_size(text) do
      off
    else
      grapheme_len = first_grapheme_length(String.slice(text, off, byte_size(text) - off))
      off + grapheme_len
    end
  end

  defp first_grapheme_length(""), do: 0

  defp first_grapheme_length(text) do
    text |> String.graphemes() |> List.first("") |> byte_size() |> max(1)
  end

  defp last_grapheme_length(""), do: 0

  defp last_grapheme_length(text) do
    text |> String.graphemes() |> List.last("") |> byte_size() |> max(1)
  end

  defp get_line_start_offset(lines, line_index) do
    lines
    |> Enum.take(line_index)
    |> Enum.join("\n")
    |> byte_size()
    |> then(fn sz -> if line_index > 0, do: sz + 1, else: sz end)
  end

  defp cursor_start_of_line_offset(text, line_idx) do
    text
    |> String.split("\n")
    |> Enum.take(line_idx)
    |> Enum.join("\n")
    |> byte_size()
    |> then(fn sz -> if line_idx > 0, do: sz + 1, else: sz end)
  end

  defp count_char(str, char) do
    str |> String.graphemes() |> Enum.count(&(&1 == char))
  end

  defp operator_first_char(:delete), do: "d"
  defp operator_first_char(:change), do: "c"
  defp operator_first_char(:yank), do: "y"

  # ---------------------------------------------------------------------------
  # Cursor context helpers
  # ---------------------------------------------------------------------------

  defp apply_cursor_fn(ctx, fn_key, args) do
    f = Map.get(ctx, fn_key)
    if f, do: apply(f, args), else: hd(args)
  end

  defp cursor_offset(ctx, cursor) do
    f = Map.get(ctx, :cursor_offset)
    if f, do: f.(cursor), else: cursor
  end

  # ---------------------------------------------------------------------------
  # Constants / metadata
  # ---------------------------------------------------------------------------

  @doc "Maximum count for any vim motion or operator."
  @spec max_vim_count() :: non_neg_integer()
  def max_vim_count, do: @max_vim_count

  @doc "Map of operator key characters to operator atoms."
  @spec operators() :: %{String.t() => operator()}
  def operators, do: @operators

  @doc "Set of simple motion key characters."
  @spec simple_motions() :: MapSet.t()
  def simple_motions, do: @simple_motions

  @doc "Set of find motion key characters (f, F, t, T)."
  @spec find_keys() :: MapSet.t()
  def find_keys, do: @find_keys

  @doc "Map of text-object scope characters to scope atoms."
  @spec text_obj_scopes() :: %{String.t() => text_obj_scope()}
  def text_obj_scopes, do: @text_obj_scopes

  @doc "Set of valid text-object type characters."
  @spec text_obj_types() :: MapSet.t()
  def text_obj_types, do: @text_obj_types
end
