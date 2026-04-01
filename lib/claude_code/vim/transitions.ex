defmodule ClaudeCode.Vim.Transitions do
  @moduledoc """
  Vim state transition table.

  Ported from: src/vim/transitions.ts

  This is the scannable source of truth for state transitions.  Each
  public function corresponds to a state type; to understand what happens
  in a given state, read the matching function.

  All functions are pure: they receive the current state + input and return
  `{next_state, execute_fn | nil}`.  The caller applies `execute_fn` to an
  `operator_context` when non-nil.

  ## Example

      ctx = %{text: "hello", offset: 0, register: "", register_is_linewise: false}
      {:idle} = ClaudeCode.Vim.Types.create_initial_vim_state() |> elem(1)
      {state, exec} = ClaudeCode.Vim.Transitions.transition({:idle}, "d", ctx)
      # state == {:operator, :delete, 1}, exec == nil
  """

  alias ClaudeCode.Vim.Motions
  alias ClaudeCode.Vim.Operators
  alias ClaudeCode.Vim.Types

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Result of a transition: `{next_state, execute_fn_or_nil}`."
  @type transition_result ::
          {Types.command_state(), (Operators.operator_context() -> Operators.operator_context()) | nil}

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Main transition function.  Dispatches based on the current state type.

  Returns `{next_state, execute_fn | nil}`.  When `execute_fn` is non-nil
  the caller should invoke it with the current operator context and use the
  updated context to modify buffer state.

  Mirrors `transition` in `src/vim/transitions.ts`.
  """
  @spec transition(Types.command_state(), String.t()) :: transition_result()
  def transition(state, input) do
    case state do
      {:idle} -> from_idle(input)
      {:count, digits} -> from_count(digits, input)
      {:operator, op, count} -> from_operator(op, count, input)
      {:operator_count, op, count, digits} -> from_operator_count(op, count, digits, input)
      {:operator_find, op, count, find} -> from_operator_find(op, count, find, input)
      {:operator_text_obj, op, count, scope} -> from_operator_text_obj(op, count, scope, input)
      {:find, find, count} -> from_find(find, count, input)
      {:g, count} -> from_g(count, input)
      {:operator_g, op, count} -> from_operator_g(op, count, input)
      {:replace, count} -> from_replace(count, input)
      {:indent, dir, count} -> from_indent(dir, count, input)
    end
  end

  # ── Shared input handling ──────────────────────────────────────────────────

  defp handle_normal_input(input, count) do
    ops = Types.operators()

    cond do
      Map.has_key?(ops, input) ->
        {{:operator, ops[input], count}, nil}

      MapSet.member?(Types.simple_motions(), input) ->
        {{:idle},
         fn ctx ->
           cursor = %{text: ctx.text, offset: ctx.offset}
           target = Motions.resolve_motion(input, cursor, count)
           %{ctx | new_offset: target.offset}
         end}

      MapSet.member?(Types.find_keys(), input) ->
        {{:find, String.to_atom(input), count}, nil}

      input == "g" -> {{:g, count}, nil}
      input == "r" -> {{:replace, count}, nil}
      input in [">", "<"] -> {{:indent, String.to_atom(input), count}, nil}

      input == "~" ->
        {{:idle}, fn ctx -> Operators.execute_toggle_case(count, ctx) end}

      input == "x" ->
        {{:idle}, fn ctx -> Operators.execute_x(count, ctx) end}

      input == "J" ->
        {{:idle}, fn ctx -> Operators.execute_join(count, ctx) end}

      input in ["p", "P"] ->
        {{:idle}, fn ctx -> Operators.execute_paste(input == "p", count, ctx) end}

      input == "D" ->
        {{:idle}, fn ctx -> Operators.execute_operator_motion(:delete, "$", 1, ctx) end}

      input == "C" ->
        {{:idle}, fn ctx -> Operators.execute_operator_motion(:change, "$", 1, ctx) end}

      input == "Y" ->
        {{:idle}, fn ctx -> Operators.execute_line_op(:yank, count, ctx) end}

      input == "G" ->
        {{:idle},
         fn ctx ->
           lines = String.split(ctx.text, "\n")
           target_line = if count == 1, do: length(lines) - 1, else: min(count - 1, length(lines) - 1)
           off = line_start_offset(lines, target_line)
           %{ctx | new_offset: off}
         end}

      input == "." ->
        {{:idle}, fn ctx -> Map.put(ctx, :dot_repeat, true) end}

      input in [";", ","] ->
        {{:idle},
         fn ctx ->
           last_find = Map.get(ctx, :last_find)
           if last_find do
             flipped =
               if input == "," do
                 %{f: :F, F: :f, t: :T, T: :t}[last_find.type]
               else
                 last_find.type
               end

             case find_character_offset(ctx.text, ctx.offset, last_find.char, flipped, count) do
               nil -> ctx
               off -> %{ctx | new_offset: off}
             end
           else
             ctx
           end
         end}

      input == "u" ->
        {{:idle}, fn ctx -> Map.put(ctx, :undo, true) end}

      input == "i" ->
        {{:idle}, fn ctx -> %{ctx | enter_insert: ctx.offset} end}

      input == "I" ->
        {{:idle}, fn ctx ->
          off = first_non_blank_offset(ctx.text, ctx.offset)
          %{ctx | enter_insert: off}
        end}

      input == "a" ->
        {{:idle},
         fn ctx ->
           rest_size = byte_size(ctx.text) - ctx.offset
           off = if rest_size == 0, do: ctx.offset, else: ctx.offset + grapheme_byte_length(ctx.text, ctx.offset)
           %{ctx | enter_insert: off}
         end}

      input == "A" ->
        {{:idle}, fn ctx ->
          off = end_of_logical_line_offset(ctx.text, ctx.offset)
          %{ctx | enter_insert: off}
        end}

      input == "o" ->
        {{:idle}, fn ctx -> Operators.execute_open_line(:below, ctx) end}

      input == "O" ->
        {{:idle}, fn ctx -> Operators.execute_open_line(:above, ctx) end}

      true ->
        nil
    end
  end

  defp handle_operator_input(op, count, input) do
    cond do
      Types.text_obj_scope_key?(input) ->
        scope = Types.text_obj_scopes()[input]
        {{:operator_text_obj, op, count, scope}, nil}

      MapSet.member?(Types.find_keys(), input) ->
        {{:operator_find, op, count, String.to_atom(input)}, nil}

      MapSet.member?(Types.simple_motions(), input) ->
        {{:idle}, fn ctx -> Operators.execute_operator_motion(op, input, count, ctx) end}

      input == "G" ->
        {{:idle}, fn ctx -> Operators.execute_operator_g(op, count, ctx) end}

      input == "g" ->
        {{:operator_g, op, count}, nil}

      true ->
        nil
    end
  end

  # ── State transition functions ─────────────────────────────────────────────

  defp from_idle(input) do
    cond do
      Regex.match?(~r/[1-9]/, input) ->
        {{:count, input}, nil}

      input == "0" ->
        {{:idle},
         fn ctx ->
           off = start_of_logical_line_offset(ctx.text, ctx.offset)
           %{ctx | new_offset: off}
         end}

      true ->
        handle_normal_input(input, 1) || {{:idle}, nil}
    end
  end

  defp from_count(digits, input) do
    if Regex.match?(~r/[0-9]/, input) do
      new_digits = digits <> input
      count = min(String.to_integer(new_digits), Types.max_vim_count())
      {{:count, Integer.to_string(count)}, nil}
    else
      count = String.to_integer(digits)
      handle_normal_input(input, count) || {{:idle}, nil}
    end
  end

  defp from_operator(op, count, input) do
    op_char = op |> Atom.to_string() |> String.first()

    cond do
      input == op_char ->
        {{:idle}, fn ctx -> Operators.execute_line_op(op, count, ctx) end}

      Regex.match?(~r/[0-9]/, input) ->
        {{:operator_count, op, count, input}, nil}

      true ->
        handle_operator_input(op, count, input) || {{:idle}, nil}
    end
  end

  defp from_operator_count(op, count, digits, input) do
    if Regex.match?(~r/[0-9]/, input) do
      new_digits = digits <> input
      parsed = min(String.to_integer(new_digits), Types.max_vim_count())
      {{:operator_count, op, count, Integer.to_string(parsed)}, nil}
    else
      motion_count = String.to_integer(digits)
      effective_count = count * motion_count
      handle_operator_input(op, effective_count, input) || {{:idle}, nil}
    end
  end

  defp from_operator_find(op, count, find, input) do
    {{:idle}, fn ctx -> Operators.execute_operator_find(op, find, input, count, ctx) end}
  end

  defp from_operator_text_obj(op, count, scope, input) do
    if MapSet.member?(Types.text_obj_types(), input) do
      {{:idle}, fn ctx -> Operators.execute_operator_text_obj(op, scope, input, count, ctx) end}
    else
      {{:idle}, nil}
    end
  end

  defp from_find(find, count, input) do
    {{:idle},
     fn ctx ->
       case find_character_offset(ctx.text, ctx.offset, input, find, count) do
         nil -> ctx
         off -> %{ctx | new_offset: off, last_find: %{type: find, char: input}}
       end
     end}
  end

  defp from_g(count, input) do
    case input do
      "j" ->
        {{:idle}, fn ctx ->
          cursor = %{text: ctx.text, offset: ctx.offset}
          target = Motions.resolve_motion("gj", cursor, count)
          %{ctx | new_offset: target.offset}
        end}

      "k" ->
        {{:idle}, fn ctx ->
          cursor = %{text: ctx.text, offset: ctx.offset}
          target = Motions.resolve_motion("gk", cursor, count)
          %{ctx | new_offset: target.offset}
        end}

      "g" ->
        {{:idle},
         fn ctx ->
           lines = String.split(ctx.text, "\n")

           if count > 1 do
             target_line = min(count - 1, length(lines) - 1)
             off = line_start_offset(lines, target_line)
             %{ctx | new_offset: off}
           else
             %{ctx | new_offset: 0}
           end
         end}

      _ ->
        {{:idle}, nil}
    end
  end

  defp from_operator_g(op, count, input) do
    case input do
      dir when dir in ["j", "k"] ->
        {{:idle}, fn ctx -> Operators.execute_operator_motion(op, "g#{dir}", count, ctx) end}

      "g" ->
        {{:idle}, fn ctx -> Operators.execute_operator_gg(op, count, ctx) end}

      _ ->
        {{:idle}, nil}
    end
  end

  defp from_replace(count, input) do
    if input == "" do
      {{:idle}, nil}
    else
      {{:idle}, fn ctx -> Operators.execute_replace(input, count, ctx) end}
    end
  end

  defp from_indent(dir, count, input) do
    if input == Atom.to_string(dir) do
      {{:idle}, fn ctx -> Operators.execute_indent(dir, count, ctx) end}
    else
      {{:idle}, nil}
    end
  end

  # ── Private: text helpers ──────────────────────────────────────────────────

  defp line_start_offset(lines, line_idx) do
    lines
    |> Enum.take(line_idx)
    |> Enum.map(&(byte_size(&1) + 1))
    |> Enum.sum()
  end

  defp start_of_logical_line_offset(text, offset) do
    case :binary.matches(binary_part(text, 0, min(offset, byte_size(text))), "\n") do
      [] -> 0
      matches -> elem(List.last(matches), 0) + 1
    end
  end

  defp end_of_logical_line_offset(text, offset) do
    case :binary.match(text, "\n", scope: {offset, byte_size(text) - offset}) do
      {pos, _} -> pos
      :nomatch -> byte_size(text)
    end
  end

  defp first_non_blank_offset(text, offset) do
    line_start = start_of_logical_line_offset(text, offset)
    line_end = end_of_logical_line_offset(text, line_start)
    line = binary_part(text, line_start, line_end - line_start)

    whitespace_len =
      line
      |> String.graphemes()
      |> Enum.take_while(&(&1 in [" ", "\t"]))
      |> Enum.map(&byte_size/1)
      |> Enum.sum()

    line_start + whitespace_len
  end

  defp grapheme_byte_length(text, offset) do
    rest = binary_part(text, offset, byte_size(text) - offset)

    case String.next_grapheme(rest) do
      {g, _} -> byte_size(g)
      nil -> 1
    end
  end

  defp find_character_offset(text, offset, char, find_type, count) do
    case find_type do
      :f -> find_forward(text, offset + 1, char, count, false)
      :F -> find_backward(text, offset - 1, char, count, false)
      :t -> find_forward(text, offset + 1, char, count, true)
      :T -> find_backward(text, offset - 1, char, count, true)
    end
  end

  defp find_forward(text, start, char, count, before) do
    offsets =
      start..(byte_size(text) - 1)
      |> Enum.filter(fn i ->
        i < byte_size(text) and binary_part(text, i, byte_size(char)) == char
      end)

    case Enum.at(offsets, count - 1) do
      nil -> nil
      off -> if before, do: off - 1, else: off
    end
  end

  defp find_backward(text, start, char, count, after_char) do
    offsets =
      Enum.filter(0..start, fn i ->
        i >= 0 and i + byte_size(char) <= byte_size(text) and
          binary_part(text, i, byte_size(char)) == char
      end)
      |> Enum.reverse()

    case Enum.at(offsets, count - 1) do
      nil -> nil
      off -> if after_char, do: off + 1, else: off
    end
  end
end
