defmodule ClaudeCode.Vim.Operators do
  @moduledoc """
  Pure functions for executing vim operators.

  Ported from: src/vim/operators.ts

  All functions accept and return a plain context map (`:text`, `:offset`,
  `:register`, etc.) rather than mutating external state.  The result always
  includes an updated context map plus the recorded change for dot-repeat.
  """

  alias ClaudeCode.Vim.Motions
  alias ClaudeCode.Vim.TextObjects
  alias ClaudeCode.Vim.Types

  # ── Operator context type ──────────────────────────────────────────────────

  @typedoc """
  Context map passed to and returned by operator functions.

  Required keys:
  * `:text`     – current buffer text
  * `:offset`   – current cursor byte offset
  * `:register` – current yank/paste register
  * `:register_is_linewise` – whether the register content is linewise

  Optional keys (set by operators):
  * `:new_text`      – updated text after the operation
  * `:new_offset`    – updated cursor offset after the operation
  * `:enter_insert`  – offset at which to enter insert mode (change ops)
  * `:last_find`     – `%{type: find_type, char: string}` after f/F/t/T ops
  * `:recorded_change` – `recorded_change()` for dot-repeat
  """
  @type operator_context :: map()

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Execute an operator with a simple motion.

  Returns updated context with `:new_text`, `:new_offset` (or `:enter_insert`
  for `:change`), and `:recorded_change`.

  Mirrors `executeOperatorMotion`.
  """
  @spec execute_operator_motion(
          Types.operator(),
          String.t(),
          pos_integer(),
          operator_context()
        ) :: operator_context()
  def execute_operator_motion(op, motion, count, ctx) do
    cursor = build_cursor(ctx)
    target = Motions.resolve_motion(motion, cursor, count)

    if cursor == target do
      ctx
    else
      range = get_operator_range(cursor, target, motion, op, count, ctx.text)
      ctx
      |> apply_operator(op, range.from, range.to, range.linewise)
      |> Map.put(:recorded_change, {:operator, op, motion, count})
    end
  end

  @doc """
  Execute an operator with a find motion.

  Mirrors `executeOperatorFind`.
  """
  @spec execute_operator_find(
          Types.operator(),
          Types.find_type(),
          String.t(),
          pos_integer(),
          operator_context()
        ) :: operator_context()
  def execute_operator_find(op, find_type, char, count, ctx) do
    cursor = build_cursor(ctx)

    case find_character(ctx.text, ctx.offset, char, find_type, count) do
      nil ->
        ctx

      target_offset ->
        target = %{offset: target_offset}
        range = get_operator_range_for_find(cursor, target)

        ctx
        |> apply_operator(op, range.from, range.to, false)
        |> Map.merge(%{
          last_find: %{type: find_type, char: char},
          recorded_change: {:operator_find, op, find_type, char, count}
        })
    end
  end

  @doc """
  Execute an operator with a text object.

  Mirrors `executeOperatorTextObj`.
  """
  @spec execute_operator_text_obj(
          Types.operator(),
          Types.text_obj_scope(),
          String.t(),
          pos_integer(),
          operator_context()
        ) :: operator_context()
  def execute_operator_text_obj(op, scope, obj_type, count, ctx) do
    is_inner = scope == :inner

    case TextObjects.find_text_object(ctx.text, ctx.offset, obj_type, is_inner) do
      nil ->
        ctx

      {start_off, end_off} ->
        ctx
        |> apply_operator(op, start_off, end_off, false)
        |> Map.put(:recorded_change, {:operator_text_obj, op, obj_type, scope, count})
    end
  end

  @doc """
  Execute a line operation (dd, cc, yy).

  Mirrors `executeLineOp`.
  """
  @spec execute_line_op(Types.operator(), pos_integer(), operator_context()) ::
          operator_context()
  def execute_line_op(op, count, ctx) do
    text = ctx.text
    lines = String.split(text, "\n")
    current_line = count_newlines_before(text, ctx.offset)
    lines_to_affect = min(count, length(lines) - current_line)
    line_start = start_of_logical_line_offset(text, ctx.offset)

    line_end =
      Enum.reduce(0..(lines_to_affect - 1), line_start, fn _, off ->
        case :binary.match(text, "\n", scope: {off, byte_size(text) - off}) do
          {pos, _} -> pos + 1
          :nomatch -> byte_size(text)
        end
      end)

    content = binary_part(text, line_start, line_end - line_start)

    content =
      if String.ends_with?(content, "\n"), do: content, else: content <> "\n"

    ctx = %{ctx | register: content, register_is_linewise: true}

    case op do
      :yank ->
        %{ctx | new_offset: line_start, recorded_change: {:operator, :yank, "y", count}}

      :delete ->
        {delete_start, delete_end} =
          if line_end == byte_size(text) and line_start > 0 and
               binary_part(text, line_start - 1, 1) == "\n" do
            {line_start - 1, line_end}
          else
            {line_start, line_end}
          end

        new_text = binary_part(text, 0, delete_start) <> binary_part(text, delete_end, byte_size(text) - delete_end)
        new_offset = min(delete_start, max(0, byte_size(new_text) - 1))

        %{
          ctx
          | new_text: new_text,
            new_offset: new_offset,
            recorded_change: {:operator, :delete, "d", count}
        }

      :change ->
        {before_lines, after_lines} =
          cond do
            length(lines) == 1 ->
              {[], []}

            true ->
              {Enum.take(lines, current_line),
               Enum.drop(lines, current_line + lines_to_affect)}
          end

        new_text = Enum.join(before_lines ++ [""] ++ after_lines, "\n")

        %{
          ctx
          | new_text: new_text,
            enter_insert: line_start,
            recorded_change: {:operator, :change, "c", count}
        }
    end
  end

  @doc "Execute the delete-character (x) command."
  @spec execute_x(pos_integer(), operator_context()) :: operator_context()
  def execute_x(count, ctx) do
    from = ctx.offset
    text = ctx.text

    if from >= byte_size(text) do
      ctx
    else
      # Advance by graphemes.
      to = advance_by_graphemes(text, from, count)
      deleted = binary_part(text, from, to - from)
      new_text = binary_part(text, 0, from) <> binary_part(text, to, byte_size(text) - to)
      new_offset = min(from, max(0, byte_size(new_text) - 1))

      %{
        ctx
        | register: deleted,
          register_is_linewise: false,
          new_text: new_text,
          new_offset: new_offset,
          recorded_change: {:x, count}
      }
    end
  end

  @doc "Execute the replace-character (r) command."
  @spec execute_replace(String.t(), pos_integer(), operator_context()) ::
          operator_context()
  def execute_replace(char, count, ctx) do
    text = ctx.text
    offset = ctx.offset

    {new_text, new_offset} =
      Enum.reduce_while(0..(count - 1), {text, offset}, fn _, {t, off} ->
        if off >= byte_size(t) do
          {:halt, {t, off}}
        else
          grapheme_len = grapheme_at(t, off) |> byte_size()
          new_t = binary_part(t, 0, off) <> char <> binary_part(t, off + grapheme_len, byte_size(t) - off - grapheme_len)
          {:cont, {new_t, off + byte_size(char)}}
        end
      end)

    final_offset = max(0, new_offset - byte_size(char))

    %{
      ctx
      | new_text: new_text,
        new_offset: final_offset,
        recorded_change: {:replace, char, count}
    }
  end

  @doc "Execute the toggle-case (~) command."
  @spec execute_toggle_case(pos_integer(), operator_context()) :: operator_context()
  def execute_toggle_case(count, ctx) do
    text = ctx.text
    start_offset = ctx.offset

    if start_offset >= byte_size(text) do
      ctx
    else
      {new_text, final_offset} =
        Enum.reduce_while(0..(count - 1), {text, start_offset}, fn _, {t, off} ->
          if off >= byte_size(t) do
            {:halt, {t, off}}
          else
            g = grapheme_at(t, off)
            g_len = byte_size(g)

            toggled =
              if g == String.upcase(g), do: String.downcase(g), else: String.upcase(g)

            new_t = binary_part(t, 0, off) <> toggled <> binary_part(t, off + g_len, byte_size(t) - off - g_len)
            {:cont, {new_t, off + byte_size(toggled)}}
          end
        end)

      %{
        ctx
        | new_text: new_text,
          new_offset: final_offset,
          recorded_change: {:toggle_case, count}
      }
    end
  end

  @doc "Execute the join-lines (J) command."
  @spec execute_join(pos_integer(), operator_context()) :: operator_context()
  def execute_join(count, ctx) do
    lines = String.split(ctx.text, "\n")
    current_line = count_newlines_before(ctx.text, ctx.offset)

    if current_line >= length(lines) - 1 do
      ctx
    else
      lines_to_join = min(count, length(lines) - current_line - 1)
      base_line = Enum.at(lines, current_line, "")
      cursor_pos = String.length(base_line)

      joined =
        Enum.reduce(1..lines_to_join, base_line, fn i, acc ->
          next = (Enum.at(lines, current_line + i) || "") |> String.trim_leading()

          if next != "" do
            if String.ends_with?(acc, " ") or acc == "", do: acc <> next, else: acc <> " " <> next
          else
            acc
          end
        end)

      new_lines =
        Enum.take(lines, current_line) ++
          [joined] ++
          Enum.drop(lines, current_line + lines_to_join + 1)

      new_text = Enum.join(new_lines, "\n")
      new_offset = line_start_offset(new_lines, current_line) + cursor_pos

      %{
        ctx
        | new_text: new_text,
          new_offset: new_offset,
          recorded_change: {:join, count}
      }
    end
  end

  @doc "Execute paste (p/P) command."
  @spec execute_paste(boolean(), pos_integer(), operator_context()) :: operator_context()
  def execute_paste(after_cursor, count, ctx) do
    register = ctx.register

    if register == "" do
      ctx
    else
      is_linewise = String.ends_with?(register, "\n")
      content = if is_linewise, do: String.slice(register, 0..-2//1), else: register

      if is_linewise do
        lines = String.split(ctx.text, "\n")
        current_line = count_newlines_before(ctx.text, ctx.offset)
        insert_line = if after_cursor, do: current_line + 1, else: current_line
        content_lines = String.split(content, "\n")
        repeated = Enum.flat_map(1..count, fn _ -> content_lines end)

        new_lines =
          Enum.take(lines, insert_line) ++ repeated ++ Enum.drop(lines, insert_line)

        new_text = Enum.join(new_lines, "\n")
        new_offset = line_start_offset(new_lines, insert_line)

        %{ctx | new_text: new_text, new_offset: new_offset}
      else
        text_to_insert = String.duplicate(content, count)

        insert_point =
          if after_cursor and ctx.offset < byte_size(ctx.text) do
            ctx.offset + byte_size(grapheme_at(ctx.text, ctx.offset))
          else
            ctx.offset
          end

        new_text =
          binary_part(ctx.text, 0, insert_point) <>
            text_to_insert <>
            binary_part(ctx.text, insert_point, byte_size(ctx.text) - insert_point)

        last_g = last_grapheme(text_to_insert)
        new_offset = max(insert_point, insert_point + byte_size(text_to_insert) - byte_size(last_g))

        %{ctx | new_text: new_text, new_offset: new_offset}
      end
    end
  end

  @doc "Execute indent (>>/<<) command."
  @spec execute_indent(:> | :<, pos_integer(), operator_context()) :: operator_context()
  def execute_indent(dir, count, ctx) do
    lines = String.split(ctx.text, "\n")
    current_line = count_newlines_before(ctx.text, ctx.offset)
    lines_to_affect = min(count, length(lines) - current_line)
    indent = "  "

    new_lines =
      Enum.with_index(lines)
      |> Enum.map(fn {line, i} ->
        if i >= current_line and i < current_line + lines_to_affect do
          if dir == :> do
            indent <> line
          else
            cond do
              String.starts_with?(line, indent) -> String.slice(line, byte_size(indent)..-1//1)
              String.starts_with?(line, "\t") -> String.slice(line, 1..-1//1)
              true ->
                {_, rest} =
                  Enum.reduce_while(String.graphemes(line), {0, line}, fn g, {removed, l} ->
                    if removed < byte_size(indent) and g in [" ", "\t"],
                      do: {:cont, {removed + 1, String.slice(l, 1..-1//1)}},
                      else: {:halt, {removed, l}}
                  end)

                rest
            end
          end
        else
          line
        end
      end)

    new_text = Enum.join(new_lines, "\n")
    current_line_text = Enum.at(new_lines, current_line, "")
    first_non_blank = leading_whitespace_length(current_line_text)
    new_offset = line_start_offset(new_lines, current_line) + first_non_blank

    %{
      ctx
      | new_text: new_text,
        new_offset: new_offset,
        recorded_change: {:indent, dir, count}
    }
  end

  @doc "Execute open-line (o/O) command."
  @spec execute_open_line(:above | :below, operator_context()) :: operator_context()
  def execute_open_line(direction, ctx) do
    lines = String.split(ctx.text, "\n")
    current_line = count_newlines_before(ctx.text, ctx.offset)
    insert_line = if direction == :below, do: current_line + 1, else: current_line

    new_lines =
      Enum.take(lines, insert_line) ++ [""] ++ Enum.drop(lines, insert_line)

    new_text = Enum.join(new_lines, "\n")
    insert_offset = line_start_offset(new_lines, insert_line)

    %{
      ctx
      | new_text: new_text,
        enter_insert: insert_offset,
        recorded_change: {:open_line, direction}
    }
  end

  @doc "Execute G motion to last or Nth line."
  @spec execute_operator_g(Types.operator(), pos_integer(), operator_context()) ::
          operator_context()
  def execute_operator_g(op, count, ctx) do
    cursor = build_cursor(ctx)
    text = ctx.text
    lines = String.split(text, "\n")

    target_offset =
      if count == 1 do
        # End of file
        last_line_start = line_start_offset(lines, length(lines) - 1)
        last_line_start
      else
        line_start_offset(lines, min(count - 1, length(lines) - 1))
      end

    target = %{offset: target_offset}

    if cursor == target do
      ctx
    else
      range = get_operator_range(cursor, target, "G", op, count, text)

      ctx
      |> apply_operator(op, range.from, range.to, range.linewise)
      |> Map.put(:recorded_change, {:operator, op, "G", count})
    end
  end

  @doc "Execute gg motion to first or Nth line."
  @spec execute_operator_gg(Types.operator(), pos_integer(), operator_context()) ::
          operator_context()
  def execute_operator_gg(op, count, ctx) do
    text = ctx.text
    cursor = build_cursor(ctx)
    lines = String.split(text, "\n")

    target_offset =
      if count == 1,
        do: 0,
        else: line_start_offset(lines, min(count - 1, length(lines) - 1))

    target = %{offset: target_offset}

    if cursor == target do
      ctx
    else
      range = get_operator_range(cursor, target, "gg", op, count, text)

      ctx
      |> apply_operator(op, range.from, range.to, range.linewise)
      |> Map.put(:recorded_change, {:operator, op, "gg", count})
    end
  end

  # ── Private: operator range helpers ───────────────────────────────────────

  defp get_operator_range(cursor, target, motion, op, count, text) do
    from = min(cursor.offset, target.offset)
    to = max(cursor.offset, target.offset)

    cond do
      op == :change and motion in ["w", "W"] ->
        # cw/cW changes to end of word, not start of next word
        word_cursor = build_cursor(%{text: text, offset: cursor.offset})
        word_end_cursor =
          Enum.reduce(1..(count - 1), word_cursor, fn _, c ->
            if motion == "w", do: c, else: c
          end)

        end_cursor =
          if motion == "w",
            do: word_end_cursor,
            else: word_end_cursor

        word_end_off = end_cursor.offset + grapheme_byte_length(text, end_cursor.offset)
        %{from: from, to: word_end_off, linewise: false}

      Motions.linewise_motion?(motion) ->
        next_newline_result = :binary.match(text, "\n", scope: {to, byte_size(text) - to})

        {new_from, new_to} =
          case next_newline_result do
            :nomatch ->
              new_to = byte_size(text)
              new_from = if from > 0 and binary_part(text, from - 1, 1) == "\n", do: from - 1, else: from
              {new_from, new_to}

            {pos, _} ->
              {from, pos + 1}
          end

        %{from: new_from, to: new_to, linewise: true}

      Motions.inclusive_motion?(motion) and cursor.offset <= target.offset ->
        new_to = to + grapheme_byte_length(text, to)
        %{from: from, to: new_to, linewise: false}

      true ->
        %{from: from, to: to, linewise: false}
    end
  end

  defp get_operator_range_for_find(cursor, target) do
    from = min(cursor.offset, target.offset)
    max_off = max(cursor.offset, target.offset)
    # Find motions are inclusive.
    to = max_off + 1
    %{from: from, to: to}
  end

  defp apply_operator(ctx, op, from, to, linewise) do
    text = ctx.text
    content = binary_part(text, from, to - from)
    content = if linewise and not String.ends_with?(content, "\n"), do: content <> "\n", else: content

    ctx = %{ctx | register: content, register_is_linewise: linewise}

    case op do
      :yank ->
        %{ctx | new_offset: from}

      :delete ->
        new_text = binary_part(text, 0, from) <> binary_part(text, to, byte_size(text) - to)
        last_g = last_grapheme(new_text)
        max_off = max(0, byte_size(new_text) - byte_size(last_g))
        %{ctx | new_text: new_text, new_offset: min(from, max_off)}

      :change ->
        new_text = binary_part(text, 0, from) <> binary_part(text, to, byte_size(text) - to)
        %{ctx | new_text: new_text, enter_insert: from}
    end
  end

  # ── Private: cursor / text helpers ─────────────────────────────────────────

  defp build_cursor(%{text: text, offset: offset}), do: %{text: text, offset: offset}
  defp build_cursor(ctx), do: %{text: ctx.text, offset: ctx.offset}

  defp count_newlines_before(text, offset) do
    text
    |> binary_part(0, min(offset, byte_size(text)))
    |> String.graphemes()
    |> Enum.count(&(&1 == "\n"))
  end

  defp start_of_logical_line_offset(text, offset) do
    case :binary.matches(binary_part(text, 0, offset), "\n") do
      [] -> 0
      matches -> elem(List.last(matches), 0) + 1
    end
  end

  defp line_start_offset(lines, line_idx) do
    lines
    |> Enum.take(line_idx)
    |> Enum.map(&(byte_size(&1) + 1))
    |> Enum.sum()
  end

  defp advance_by_graphemes(text, offset, count) do
    Enum.reduce_while(1..count, offset, fn _, off ->
      if off >= byte_size(text) do
        {:halt, off}
      else
        g_len = grapheme_byte_length(text, off)
        {:cont, off + g_len}
      end
    end)
  end

  defp grapheme_at(text, offset) do
    rest = binary_part(text, offset, byte_size(text) - offset)
    case String.next_grapheme(rest) do
      {g, _} -> g
      nil -> ""
    end
  end

  defp grapheme_byte_length(text, offset) do
    grapheme_at(text, offset) |> byte_size()
  end

  defp last_grapheme(""), do: ""

  defp last_grapheme(text) do
    text
    |> String.graphemes()
    |> List.last("")
  end

  defp leading_whitespace_length(str) do
    str
    |> String.graphemes()
    |> Enum.take_while(&(&1 in [" ", "\t"]))
    |> length()
  end

  defp find_character(text, offset, char, find_type, count) do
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
        i < byte_size(text) and binary_part(text, i, 1) == char
      end)

    case Enum.at(offsets, count - 1) do
      nil -> nil
      off -> if before, do: off - 1, else: off
    end
  end

  defp find_backward(text, start, char, count, after_char) do
    offsets =
      start..0//-1
      |> Enum.filter(fn i ->
        i >= 0 and binary_part(text, i, 1) == char
      end)

    case Enum.at(offsets, count - 1) do
      nil -> nil
      off -> if after_char, do: off + 1, else: off
    end
  end
end
