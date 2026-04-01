defmodule ClaudeCode.Utils.Bash.TreeSitterAnalysis do
  @moduledoc """
  Tree-sitter AST analysis utilities for bash command security validation.

  Ported from `src/utils/bash/treeSitterAnalysis.ts`.

  Extracts security-relevant information from bash parse trees, providing
  more accurate analysis than regex/shell-quote parsing.

  Each function takes a root `Node.t()` and optional command string, and
  returns structured data used by security validators.

  ## Key functions

  * `extract_quote_context/2` — produce three views of the command with
    different quote levels removed
  * `extract_compound_structure/2` — detect `&&`, `||`, `;`, pipelines,
    subshells, and command groups
  * `has_actual_operator_nodes/1` — distinguish `\\;` (word arg) from `;` (operator)
  * `extract_dangerous_patterns/1` — detect `$()`, `<()`, heredocs, comments
  * `analyze_command/2` — run all analyses in one pass
  """

  alias ClaudeCode.Utils.Bash.Node

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type quote_context :: %{
          with_double_quotes: String.t(),
          fully_unquoted: String.t(),
          unquoted_keep_quote_chars: String.t()
        }

  @type compound_structure :: %{
          has_compound_operators: boolean(),
          has_pipeline: boolean(),
          has_subshell: boolean(),
          has_command_group: boolean(),
          operators: [String.t()],
          segments: [String.t()]
        }

  @type dangerous_patterns :: %{
          has_command_substitution: boolean(),
          has_process_substitution: boolean(),
          has_parameter_expansion: boolean(),
          has_heredoc: boolean(),
          has_comment: boolean()
        }

  @type tree_sitter_analysis :: %{
          quote_context: quote_context(),
          compound_structure: compound_structure(),
          has_actual_operator_nodes: boolean(),
          dangerous_patterns: dangerous_patterns()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Perform complete tree-sitter analysis of a command in a single pass.
  """
  @spec analyze_command(Node.t(), String.t()) :: tree_sitter_analysis()
  def analyze_command(root_node, command) do
    %{
      quote_context: extract_quote_context(root_node, command),
      compound_structure: extract_compound_structure(root_node, command),
      has_actual_operator_nodes: has_actual_operator_nodes(root_node),
      dangerous_patterns: extract_dangerous_patterns(root_node)
    }
  end

  @doc """
  Extract quote context from the AST.

  Returns three views of the command:
  * `with_double_quotes` — single-quoted content removed, double-quoted preserved
  * `fully_unquoted` — all quoted content removed
  * `unquoted_keep_quote_chars` — content removed but quote chars preserved
  """
  @spec extract_quote_context(Node.t(), String.t()) :: quote_context()
  def extract_quote_context(root_node, command) do
    spans = %{raw: [], ansi_c: [], double: [], heredoc: []}
    spans = collect_quote_spans(root_node, spans, false)

    single_quote_spans = spans.raw
    ansi_c_spans = spans.ansi_c
    double_quote_spans = spans.double
    quoted_heredoc_spans = spans.heredoc

    all_quote_spans = single_quote_spans ++ ansi_c_spans ++ double_quote_spans ++ quoted_heredoc_spans

    # Build position sets for withDoubleQuotes
    single_quote_positions =
      build_position_set(single_quote_spans ++ ansi_c_spans ++ quoted_heredoc_spans)

    double_quote_delim_positions =
      double_quote_spans
      |> Enum.reduce(MapSet.new(), fn {start, end_idx}, acc ->
        acc |> MapSet.put(start) |> MapSet.put(end_idx - 1)
      end)

    with_double_quotes =
      command
      |> String.graphemes()
      |> Enum.with_index()
      |> Enum.reject(fn {_c, i} ->
        MapSet.member?(single_quote_positions, i) or
          MapSet.member?(double_quote_delim_positions, i)
      end)
      |> Enum.map(fn {c, _} -> c end)
      |> Enum.join()

    fully_unquoted = remove_spans(command, all_quote_spans)

    # Build spans with quote chars for unquotedKeepQuoteChars
    spans_with_chars =
      Enum.map(single_quote_spans, fn {s, e} -> {s, e, "'", "'"} end) ++
        Enum.map(ansi_c_spans, fn {s, e} -> {s, e, "$'", "'"} end) ++
        Enum.map(double_quote_spans, fn {s, e} -> {s, e, "\"", "\""} end) ++
        Enum.map(quoted_heredoc_spans, fn {s, e} -> {s, e, "", ""} end)

    unquoted_keep_quote_chars = replace_spans_keep_quotes(command, spans_with_chars)

    %{
      with_double_quotes: with_double_quotes,
      fully_unquoted: fully_unquoted,
      unquoted_keep_quote_chars: unquoted_keep_quote_chars
    }
  end

  @doc """
  Extract compound command structure from the AST.

  Detects `&&`, `||`, `;`, pipelines, subshells, and command groups.
  """
  @spec extract_compound_structure(Node.t(), String.t()) :: compound_structure()
  def extract_compound_structure(root_node, command) do
    {operators, segments, has_subshell, has_command_group, has_pipeline} =
      walk_top_level(root_node, [], [], false, false, false)

    segments = if segments == [], do: [command], else: segments

    %{
      has_compound_operators: operators != [],
      has_pipeline: has_pipeline,
      has_subshell: has_subshell,
      has_command_group: has_command_group,
      operators: operators,
      segments: segments
    }
  end

  @doc """
  Check whether the AST contains actual operator nodes (`;`, `&&`, `||`).

  Tree-sitter parses `\\;` (as in `find -exec {} \\;`) as part of a `word` node,
  NOT as a `;` operator. This function lets callers skip compound-operator checks
  when no actual operators exist in the tree.
  """
  @spec has_actual_operator_nodes(Node.t()) :: boolean()
  def has_actual_operator_nodes(root_node) do
    do_has_operators(root_node)
  end

  @doc """
  Extract dangerous pattern information from the AST.
  """
  @spec extract_dangerous_patterns(Node.t()) :: dangerous_patterns()
  def extract_dangerous_patterns(root_node) do
    initial = %{
      has_command_substitution: false,
      has_process_substitution: false,
      has_parameter_expansion: false,
      has_heredoc: false,
      has_comment: false
    }

    walk_for_dangerous(root_node, initial)
  end

  # ---------------------------------------------------------------------------
  # Private: collect_quote_spans
  # ---------------------------------------------------------------------------

  defp collect_quote_spans(%Node{type: "raw_string"} = node, spans, _in_double) do
    %{spans | raw: spans.raw ++ [{node.start_index, node.end_index}]}
  end

  defp collect_quote_spans(%Node{type: "ansi_c_string"} = node, spans, _in_double) do
    %{spans | ansi_c: spans.ansi_c ++ [{node.start_index, node.end_index}]}
  end

  defp collect_quote_spans(%Node{type: "string"} = node, spans, in_double) do
    new_spans =
      if not in_double do
        %{spans | double: spans.double ++ [{node.start_index, node.end_index}]}
      else
        spans
      end

    Enum.reduce(node.children, new_spans, fn child, acc ->
      if child, do: collect_quote_spans(child, acc, true), else: acc
    end)
  end

  defp collect_quote_spans(%Node{type: "heredoc_redirect"} = node, spans, _in_double) do
    is_quoted =
      Enum.any?(node.children, fn child ->
        child != nil and child.type == "heredoc_start" and
          (String.starts_with?(child.text, "'") or
             String.starts_with?(child.text, "\"") or
             String.starts_with?(child.text, "\\"))
      end)

    if is_quoted do
      %{spans | heredoc: spans.heredoc ++ [{node.start_index, node.end_index}]}
    else
      # Unquoted heredoc — recurse to find inner quotes
      Enum.reduce(node.children, spans, fn child, acc ->
        if child, do: collect_quote_spans(child, acc, false), else: acc
      end)
    end
  end

  defp collect_quote_spans(%Node{} = node, spans, in_double) do
    Enum.reduce(node.children, spans, fn child, acc ->
      if child, do: collect_quote_spans(child, acc, in_double), else: acc
    end)
  end

  # ---------------------------------------------------------------------------
  # Private: span manipulation
  # ---------------------------------------------------------------------------

  defp build_position_set(spans) do
    spans
    |> Enum.reduce(MapSet.new(), fn {start, end_idx}, acc ->
      start..(end_idx - 1)
      |> Enum.reduce(acc, &MapSet.put(&2, &1))
    end)
  end

  defp drop_contained_spans(spans) do
    Enum.filter(spans, fn {s_start, s_end} ->
      not Enum.any?(spans, fn {o_start, o_end} ->
        {o_start, o_end} != {s_start, s_end} and
          o_start <= s_start and o_end >= s_end and
          (o_start < s_start or o_end > s_end)
      end)
    end)
  end

  defp remove_spans(command, spans) do
    if spans == [] do
      command
    else
      sorted =
        drop_contained_spans(spans)
        |> Enum.sort_by(fn {start, _} -> -start end)

      Enum.reduce(sorted, command, fn {start, end_idx}, acc ->
        byte_start = string_index_to_byte_offset(acc, start)
        byte_end = string_index_to_byte_offset(acc, end_idx)

        if byte_start >= 0 and byte_end >= 0 and byte_end <= byte_size(acc) do
          :binary.part(acc, 0, byte_start) <> :binary.part(acc, byte_end, byte_size(acc) - byte_end)
        else
          acc
        end
      end)
    end
  end

  defp replace_spans_keep_quotes(command, spans) do
    if spans == [] do
      command
    else
      sorted =
        drop_contained_spans(Enum.map(spans, fn {s, e, _o, _c} -> {s, e} end))
        |> Enum.map(fn {s, e} ->
          {_, _, open, close} =
            Enum.find(spans, fn {os, oe, _, _} -> os == s and oe == e end)

          {s, e, open, close}
        end)
        |> Enum.sort_by(fn {s, _, _, _} -> -s end)

      Enum.reduce(sorted, command, fn {start, end_idx, open, close}, acc ->
        byte_start = string_index_to_byte_offset(acc, start)
        byte_end = string_index_to_byte_offset(acc, end_idx)

        if byte_start >= 0 and byte_end >= 0 and byte_end <= byte_size(acc) do
          :binary.part(acc, 0, byte_start) <>
            open <>
            close <>
            :binary.part(acc, byte_end, byte_size(acc) - byte_end)
        else
          acc
        end
      end)
    end
  end

  # Convert a character (grapheme) index to a byte offset in the string
  # For ASCII-only strings, they are equal. For multi-byte UTF-8, they differ.
  defp string_index_to_byte_offset(str, char_index) do
    str
    |> String.graphemes()
    |> Enum.take(char_index)
    |> Enum.join()
    |> byte_size()
  end

  # ---------------------------------------------------------------------------
  # Private: walk_top_level (for compound structure)
  # ---------------------------------------------------------------------------

  defp walk_top_level(%Node{} = node, ops, segs, has_sub, has_cg, has_pl) do
    Enum.reduce(
      node.children,
      {ops, segs, has_sub, has_cg, has_pl},
      fn child, {o, s, hs, hcg, hp} ->
        if child == nil do
          {o, s, hs, hcg, hp}
        else
          case child.type do
            "list" ->
              process_list_children(child, o, s, hs, hcg, hp)

            ";" ->
              {o ++ [";"], s, hs, hcg, hp}

            "pipeline" ->
              {o, s ++ [child.text], hs, hcg, true}

            "subshell" ->
              {o, s ++ [child.text], true, hcg, hp}

            "compound_statement" ->
              {o, s ++ [child.text], hs, true, hp}

            t when t in ["command", "declaration_command", "variable_assignment"] ->
              {o, s ++ [child.text], hs, hcg, hp}

            "redirected_statement" ->
              # Recurse into inner structure, skip file_redirect children
              inner_children =
                Enum.filter(child.children, fn c ->
                  c != nil and c.type != "file_redirect"
                end)

              if inner_children == [] do
                {o, s ++ [child.text], hs, hcg, hp}
              else
                fake_node = %Node{child | children: inner_children}
                walk_top_level(fake_node, o, s, hs, hcg, hp)
              end

            "negated_command" ->
              new_segs = s ++ [child.text]
              walk_top_level(child, o, new_segs, hs, hcg, hp)

            t
            when t in [
                   "if_statement",
                   "while_statement",
                   "for_statement",
                   "case_statement",
                   "function_definition"
                 ] ->
              new_segs = s ++ [child.text]
              walk_top_level(child, o, new_segs, hs, hcg, hp)

            _ ->
              {o, s, hs, hcg, hp}
          end
        end
      end
    )
  end

  defp process_list_children(%Node{} = list_node, ops, segs, has_sub, has_cg, has_pl) do
    Enum.reduce(
      list_node.children,
      {ops, segs, has_sub, has_cg, has_pl},
      fn child, {o, s, hs, hcg, hp} ->
        if child == nil do
          {o, s, hs, hcg, hp}
        else
          case child.type do
            t when t in ["&&", "||"] ->
              {o ++ [t], s, hs, hcg, hp}

            t when t in ["list", "redirected_statement"] ->
              # Nested list or redirected_statement — recurse
              fake_node = %Node{list_node | children: [child]}
              walk_top_level(fake_node, o, s, hs, hcg, hp)

            "pipeline" ->
              {o, s ++ [child.text], hs, hcg, true}

            "subshell" ->
              {o, s ++ [child.text], true, hcg, hp}

            "compound_statement" ->
              {o, s ++ [child.text], hs, true, hp}

            _ ->
              {o, s ++ [child.text], hs, hcg, hp}
          end
        end
      end
    )
  end

  # ---------------------------------------------------------------------------
  # Private: operator detection
  # ---------------------------------------------------------------------------

  defp do_has_operators(%Node{type: type}) when type in [";", "&&", "||", "list"] do
    true
  end

  defp do_has_operators(%Node{children: children}) do
    Enum.any?(children, fn child ->
      child != nil and do_has_operators(child)
    end)
  end

  # ---------------------------------------------------------------------------
  # Private: dangerous pattern detection
  # ---------------------------------------------------------------------------

  defp walk_for_dangerous(%Node{type: type} = node, acc) do
    new_acc =
      case type do
        "command_substitution" -> %{acc | has_command_substitution: true}
        "process_substitution" -> %{acc | has_process_substitution: true}
        "expansion" -> %{acc | has_parameter_expansion: true}
        "heredoc_redirect" -> %{acc | has_heredoc: true}
        "comment" -> %{acc | has_comment: true}
        _ -> acc
      end

    Enum.reduce(node.children, new_acc, fn child, a ->
      if child, do: walk_for_dangerous(child, a), else: a
    end)
  end
end
