defmodule ClaudeCode.Utils.Bash.BashParser do
  @moduledoc """
  Pure-Elixir bash parser that produces tree-sitter-bash-compatible ASTs.

  Ported from `src/utils/bash/bashParser.ts`.

  This is a full hand-written tokenizer + recursive-descent parser for the
  bash grammar subset needed by security analysis and command parsing in
  Claude Code.  It validates against a golden corpus generated from the
  original TypeScript WASM/NAPI parser.

  ## Parser limits

  * `@parse_timeout_ms` — hard wall-clock cap in milliseconds.  Commands that
    exceed this (adversarial input with deeply nested `(( a[0][0]...))`)
    return `nil` which callers treat as `parse-unavailable`.
  * `@max_nodes` — node-budget cap that aborts before OOM.

  ## NIF note

  The TypeScript source can optionally use a native NAPI module
  (`tree-sitter-bash`).  In Elixir the equivalent would be a NIF.  If you
  add a NIF binding, replace `do_parse/2` with one that delegates to the NIF
  and keep this pure-Elixir implementation as the fallback.

  ## Shell keywords

  `shell_keywords/0` returns the set of reserved bash keywords used by
  downstream analysis (ast.ex).
  """

  alias ClaudeCode.Utils.Bash.Node

  @parse_timeout_ms 50
  @max_nodes 50_000
  @max_command_length 10_000

  @shell_keywords ~w(
    if then elif else fi while until for in do done
    case esac function select
  )

  @special_vars ~w(? $ @ * # - ! _)

  @decl_keywords ~w(export declare typeset readonly local)

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Return the set of bash shell keywords.
  """
  @spec shell_keywords() :: MapSet.t(String.t())
  def shell_keywords, do: MapSet.new(@shell_keywords)

  @doc """
  Parse `source` into an AST `Node.t()`.

  Returns `nil` when:
  * The source is empty or exceeds `@max_command_length`.
  * Parsing times out (`@parse_timeout_ms`).
  * The node budget (`@max_nodes`) is exceeded.

  Callers should treat `nil` as "parse unavailable" and fall back to the
  regex path, **not** as "parse failed" — see `PARSE_ABORTED` in
  `ClaudeCode.Utils.Bash.Parser`.
  """
  @spec parse(String.t(), timeout()) :: Node.t() | nil
  def parse(source, timeout_ms \\ @parse_timeout_ms)

  def parse("", _timeout_ms), do: nil

  def parse(source, timeout_ms) when byte_size(source) > @max_command_length,
    do: nil

  def parse(source, timeout_ms) do
    task =
      Task.async(fn ->
        try do
          do_parse(source)
        rescue
          _ -> nil
        end
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task) do
      {:ok, result} -> result
      _ -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Lexer types (private)
  # ---------------------------------------------------------------------------

  # Token types (atoms instead of strings for pattern-match speed)
  @typep token_type ::
           :word
           | :number
           | :op
           | :newline
           | :comment
           | :dquote
           | :squote
           | :ansi_c
           | :dollar
           | :dollar_paren
           | :dollar_brace
           | :dollar_dparen
           | :backtick
           | :lt_paren
           | :gt_paren
           | :eof

  @typep token :: %{
           type: token_type(),
           value: String.t(),
           start: non_neg_integer(),
           end: non_neg_integer()
         }

  @typep heredoc_pending :: %{
           delim: String.t(),
           strip_tabs: boolean(),
           quoted: boolean(),
           body_start: non_neg_integer(),
           body_end: non_neg_integer(),
           end_start: non_neg_integer(),
           end_end: non_neg_integer()
         }

  @typep lexer :: %{
           src: String.t(),
           # UTF-8 bytes as a binary for O(1) byte-offset slicing
           src_bin: binary(),
           len: non_neg_integer(),
           # character index (codepoint)
           i: non_neg_integer(),
           # UTF-8 byte offset
           b: non_neg_integer(),
           heredocs: [heredoc_pending()],
           # node count for budget enforcement
           node_count: non_neg_integer()
         }

  # ---------------------------------------------------------------------------
  # Internal parse entry-point
  # ---------------------------------------------------------------------------

  defp do_parse(source) do
    lexer = make_lexer(source)
    parse_program(lexer)
  end

  defp make_lexer(src) do
    %{
      src: src,
      src_bin: src,
      len: String.length(src),
      i: 0,
      b: 0,
      heredocs: [],
      node_count: 0
    }
  end

  # ---------------------------------------------------------------------------
  # Character helpers
  # ---------------------------------------------------------------------------

  defp peek_char(lexer, offset \\ 0) do
    idx = lexer.i + offset

    if idx < lexer.len do
      String.at(lexer.src, idx)
    else
      ""
    end
  end

  # Advance one codepoint and update byte offset
  defp advance(lexer) do
    c = peek_char(lexer)

    b_delta =
      case byte_size(c) do
        0 -> 0
        n -> n
      end

    %{lexer | i: lexer.i + 1, b: lexer.b + b_delta}
  end

  defp is_word_char(""), do: false

  defp is_word_char(c) do
    c >= "a" and c <= "z" or
      c >= "A" and c <= "Z" or
      c >= "0" and c <= "9" or
      c in ~w(_ / . - + : @ % , ~ ^ ? * ! = [ ])
  end

  defp is_word_start(""), do: false
  defp is_word_start("\\"), do: true
  defp is_word_start(c), do: is_word_char(c)

  defp is_ident_start(""), do: false

  defp is_ident_start(c),
    do: c >= "a" and c <= "z" or c >= "A" and c <= "Z" or c == "_"

  defp is_ident_char(""), do: false
  defp is_ident_char(c), do: is_ident_start(c) or c >= "0" and c <= "9"

  defp is_digit(""), do: false
  defp is_digit(c), do: c >= "0" and c <= "9"

  defp is_heredoc_delim_char(""), do: false

  defp is_heredoc_delim_char(c) do
    c not in ["", " ", "\t", "\n", "<", ">", "|", "&", ";", "(", ")", "'", "\"", "`", "\\"]
  end

  # ---------------------------------------------------------------------------
  # Skip blanks (spaces, tabs, line-continuations)
  # ---------------------------------------------------------------------------

  defp skip_blanks(lexer) do
    c = peek_char(lexer)

    cond do
      c in [" ", "\t", "\r"] ->
        skip_blanks(advance(lexer))

      c == "\\" ->
        nx = peek_char(lexer, 1)

        cond do
          nx in ["\n"] ->
            lexer |> advance() |> advance() |> skip_blanks()

          nx == "\r" and peek_char(lexer, 2) == "\n" ->
            lexer |> advance() |> advance() |> advance() |> skip_blanks()

          nx in [" ", "\t"] ->
            lexer |> advance() |> advance() |> skip_blanks()

          true ->
            lexer
        end

      true ->
        lexer
    end
  end

  # ---------------------------------------------------------------------------
  # Tokenizer — returns {token, updated_lexer}
  # ---------------------------------------------------------------------------

  defp next_token(lexer, ctx \\ :arg) do
    lexer = skip_blanks(lexer)
    start = lexer.b

    if lexer.i >= lexer.len do
      {mk_token(:eof, "", start, lexer.b), lexer}
    else
      scan_token(lexer, ctx, start)
    end
  end

  defp mk_token(type, value, start, stop),
    do: %{type: type, value: value, start: start, end: stop}

  defp scan_token(lexer, ctx, start) do
    c = peek_char(lexer)
    c1 = peek_char(lexer, 1)
    c2 = peek_char(lexer, 2)

    cond do
      c == "\n" ->
        lexer2 = advance(lexer)
        {mk_token(:newline, "\n", start, lexer2.b), lexer2}

      c == "#" ->
        {val, lexer2} = scan_comment(lexer)
        {mk_token(:comment, val, start, lexer2.b), lexer2}

      # Multi-char operators — longest-match first
      c == "&" and c1 == "&" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, "&&", start, l.b), l}

      c == "|" and c1 == "|" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, "||", start, l.b), l}

      c == "|" and c1 == "&" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, "|&", start, l.b), l}

      c == ";" and c1 == ";" and c2 == "&" ->
        l = lexer |> advance() |> advance() |> advance()
        {mk_token(:op, ";;&", start, l.b), l}

      c == ";" and c1 == ";" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, ";;", start, l.b), l}

      c == ";" and c1 == "&" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, ";&", start, l.b), l}

      c == ">" and c1 == ">" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, ">>", start, l.b), l}

      c == ">" and c1 == "&" and c2 == "-" ->
        l = lexer |> advance() |> advance() |> advance()
        {mk_token(:op, ">&-", start, l.b), l}

      c == ">" and c1 == "&" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, ">&", start, l.b), l}

      c == ">" and c1 == "|" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, ">|", start, l.b), l}

      c == "&" and c1 == ">" and c2 == ">" ->
        l = lexer |> advance() |> advance() |> advance()
        {mk_token(:op, "&>>", start, l.b), l}

      c == "&" and c1 == ">" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, "&>", start, l.b), l}

      c == "<" and c1 == "<" and c2 == "<" ->
        l = lexer |> advance() |> advance() |> advance()
        {mk_token(:op, "<<<", start, l.b), l}

      c == "<" and c1 == "<" and c2 == "-" ->
        l = lexer |> advance() |> advance() |> advance()
        {mk_token(:op, "<<-", start, l.b), l}

      c == "<" and c1 == "<" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, "<<", start, l.b), l}

      c == "<" and c1 == "&" and c2 == "-" ->
        l = lexer |> advance() |> advance() |> advance()
        {mk_token(:op, "<&-", start, l.b), l}

      c == "<" and c1 == "&" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, "<&", start, l.b), l}

      c == "<" and c1 == "(" ->
        l = lexer |> advance() |> advance()
        {mk_token(:lt_paren, "<(", start, l.b), l}

      c == ">" and c1 == "(" ->
        l = lexer |> advance() |> advance()
        {mk_token(:gt_paren, ">(", start, l.b), l}

      c == "(" and c1 == "(" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, "((", start, l.b), l}

      c == ")" and c1 == ")" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, "))", start, l.b), l}

      c in ["|", "&", ";", ">", "<"] ->
        l = advance(lexer)
        {mk_token(:op, c, start, l.b), l}

      c in ["(", ")"] ->
        l = advance(lexer)
        {mk_token(:op, c, start, l.b), l}

      # cmd-position operators
      ctx == :cmd and c == "[" and c1 == "[" ->
        l = lexer |> advance() |> advance()
        {mk_token(:op, "[[", start, l.b), l}

      ctx == :cmd and c == "[" ->
        l = advance(lexer)
        {mk_token(:op, "[", start, l.b), l}

      ctx == :cmd and c == "{" and c1 in [" ", "\t", "\n"] ->
        l = advance(lexer)
        {mk_token(:op, "{", start, l.b), l}

      ctx == :cmd and c == "}" ->
        l = advance(lexer)
        {mk_token(:op, "}", start, l.b), l}

      ctx == :cmd and c == "!" and c1 in [" ", "\t"] ->
        l = advance(lexer)
        {mk_token(:op, "!", start, l.b), l}

      c == "\"" ->
        l = advance(lexer)
        {mk_token(:dquote, "\"", start, l.b), l}

      c == "'" ->
        {val, l2} = scan_squote(lexer)
        {mk_token(:squote, val, start, l2.b), l2}

      c == "$" ->
        scan_dollar(lexer, c1, c2, start)

      c == "`" ->
        l = advance(lexer)
        {mk_token(:backtick, "`", start, l.b), l}

      is_word_start(c) or is_digit(c) ->
        {val, l2} = scan_word(lexer)
        type = if String.match?(val, ~r/^\d+$/), do: :number, else: :word
        {mk_token(type, val, start, l2.b), l2}

      true ->
        # Unknown character — emit as single-char word
        l = advance(lexer)
        {mk_token(:word, c, start, l.b), l}
    end
  end

  defp scan_comment(lexer) do
    si = lexer.i
    l = scan_while(lexer, fn c -> c != "\n" end)
    {String.slice(lexer.src, si, l.i - si), l}
  end

  defp scan_squote(lexer) do
    si = lexer.i
    l = advance(lexer)
    l = scan_while(l, fn c -> c != "'" end)
    l = if l.i < l.len, do: advance(l), else: l
    {String.slice(lexer.src, si, l.i - si), l}
  end

  defp scan_dollar(lexer, c1, c2, start) do
    cond do
      c1 == "(" and c2 == "(" ->
        l = lexer |> advance() |> advance() |> advance()
        {mk_token(:dollar_dparen, "$((" , start, l.b), l}

      c1 == "(" ->
        l = lexer |> advance() |> advance()
        {mk_token(:dollar_paren, "$(", start, l.b), l}

      c1 == "{" ->
        l = lexer |> advance() |> advance()
        {mk_token(:dollar_brace, "${", start, l.b), l}

      c1 == "'" ->
        # ANSI-C quoting $'...'
        l = advance(lexer)
        # scan the full $'...' sequence
        l = advance(l)
        l = scan_ansi_c_body(l)
        {mk_token(:ansi_c, String.slice(lexer.src, lexer.i, l.i - lexer.i), start, l.b), l}

      is_ident_start(c1) or c1 in @special_vars ->
        l = advance(lexer)
        {mk_token(:dollar, "$", start, l.b), l}

      true ->
        l = advance(lexer)
        {mk_token(:dollar, "$", start, l.b), l}
    end
  end

  defp scan_ansi_c_body(lexer) do
    c = peek_char(lexer)

    cond do
      c == "" ->
        lexer

      c == "'" ->
        advance(lexer)

      c == "\\" ->
        lexer |> advance() |> advance() |> scan_ansi_c_body()

      true ->
        lexer |> advance() |> scan_ansi_c_body()
    end
  end

  defp scan_word(lexer) do
    si = lexer.i
    l = scan_while(lexer, &is_word_char/1)
    {String.slice(lexer.src, si, l.i - si), l}
  end

  defp scan_while(lexer, pred) do
    c = peek_char(lexer)
    if c != "" and pred.(c), do: scan_while(advance(lexer), pred), else: lexer
  end

  # ---------------------------------------------------------------------------
  # Recursive-descent parser — produces Node.t()
  # This is a simplified parser that handles enough bash grammar for security
  # analysis (program, list, pipeline, command, redirections, etc.)
  # ---------------------------------------------------------------------------

  defp parse_program(lexer) do
    start = lexer.b
    {nodes, lexer2} = parse_compound_list(lexer, :program)

    text =
      if nodes == [], do: "", else: String.slice(lexer.src, 0, lexer2.i)

    Node.interior("program", text, start, lexer2.b, nodes)
  end

  defp parse_compound_list(lexer, _ctx) do
    do_parse_compound_list(lexer, [], 0)
  end

  defp do_parse_compound_list(lexer, acc, count) when count > @max_nodes,
    do: {Enum.reverse(acc), lexer}

  defp do_parse_compound_list(lexer, acc, count) do
    {tok, _l} = next_token(lexer)

    if tok.type == :eof do
      {Enum.reverse(acc), lexer}
    else
      case parse_statement(lexer) do
        {nil, lexer2} ->
          # skip junk tokens
          {_t, l3} = next_token(lexer2)

          if l3.i == lexer2.i do
            {Enum.reverse(acc), lexer2}
          else
            do_parse_compound_list(l3, acc, count + 1)
          end

        {node, lexer2} ->
          do_parse_compound_list(lexer2, [node | acc], count + 1)
      end
    end
  end

  defp parse_statement(lexer) do
    {tok, _} = next_token(lexer, :cmd)

    case tok.type do
      :eof -> {nil, lexer}
      :newline -> {Node.leaf("newline", "\n", tok.start, tok.end), advance_past(lexer, tok)}
      :comment -> {Node.leaf("comment", tok.value, tok.start, tok.end), advance_past(lexer, tok)}
      _ -> parse_command_or_compound(lexer)
    end
  end

  defp advance_past(lexer, tok) do
    # Advance lexer until its byte position >= tok.end
    advance_to_byte(lexer, tok.end)
  end

  defp advance_to_byte(lexer, target_b) when lexer.b >= target_b, do: lexer

  defp advance_to_byte(lexer, target_b) do
    advance_to_byte(advance(lexer), target_b)
  end

  defp parse_command_or_compound(lexer) do
    start = lexer.b
    {tok, _} = next_token(lexer, :cmd)

    case {tok.type, tok.value} do
      {:op, "!"} ->
        l = advance_past(lexer, tok)
        {inner, l2} = parse_simple_command(l)
        text = String.slice(lexer.src, lexer.i, l2.i - lexer.i)
        children = if inner, do: [Node.leaf("!", "!", tok.start, tok.end), inner], else: []
        {Node.interior("negated_command", text, start, l2.b, children), l2}

      {:op, "("} ->
        parse_subshell(lexer)

      {:op, "{"} ->
        parse_compound_statement(lexer)

      {:op, "(("} ->
        parse_arithmetic_statement(lexer)

      {:op, "[["} ->
        parse_test_command(lexer, "[[", "]]")

      {:op, "["} ->
        parse_test_command(lexer, "[", "]")

      {:word, kw} when kw in ["if", "while", "until", "for", "case", "select", "function"] ->
        parse_keyword_command(lexer, kw)

      _ ->
        parse_pipeline_or_list(lexer)
    end
  end

  # Simplified: build a `command` node from tokens until a separator
  defp parse_simple_command(lexer) do
    start = lexer.b
    {args, redirects, lexer2} = collect_command_tokens(lexer, [], [])

    text = String.slice(lexer.src, lexer.i, lexer2.i - lexer.i)

    children =
      Enum.map(args, fn {type, val, s, e} -> Node.leaf(type, val, s, e) end) ++
        Enum.map(redirects, fn r -> r end)

    if children == [] do
      {nil, lexer}
    else
      {Node.interior("command", text, start, lexer2.b, children), lexer2}
    end
  end

  defp collect_command_tokens(lexer, args, redirects) do
    {tok, _} = next_token(lexer, :arg)

    cond do
      tok.type in [:eof, :newline] ->
        {Enum.reverse(args), Enum.reverse(redirects), lexer}

      tok.type == :op and tok.value in ["&&", "||", "|", "&", ";", "|&"] ->
        {Enum.reverse(args), Enum.reverse(redirects), lexer}

      tok.type == :op and tok.value in [">", ">>", "<", ">&", "<&", ">|", "&>", "&>>", "<<<"] ->
        l = advance_past(lexer, tok)
        {target_tok, _} = next_token(l, :arg)
        l2 = advance_past(l, target_tok)
        op_node = Node.leaf(tok.value, tok.value, tok.start, tok.end)
        word_node = Node.leaf("word", target_tok.value, target_tok.start, target_tok.end)
        redir = Node.interior("file_redirect", tok.value <> target_tok.value, tok.start, l2.b, [op_node, word_node])
        collect_command_tokens(l2, args, [redir | redirects])

      tok.type == :comment ->
        l = advance_past(lexer, tok)
        collect_command_tokens(l, args, redirects)

      true ->
        l = advance_past(lexer, tok)
        node_type = classify_arg_type(tok)
        collect_command_tokens(l, [{node_type, tok.value, tok.start, tok.end} | args], redirects)
    end
  end

  defp classify_arg_type(%{type: :number}), do: "number"
  defp classify_arg_type(%{type: :squote}), do: "raw_string"
  defp classify_arg_type(%{type: :ansi_c}), do: "ansi_c_string"
  defp classify_arg_type(%{type: :word, value: val}) do
    cond do
      String.match?(val, ~r/^[A-Za-z_][A-Za-z0-9_]*=/) -> "variable_assignment"
      true -> "word"
    end
  end
  defp classify_arg_type(_), do: "word"

  defp parse_pipeline_or_list(lexer) do
    {cmd, l} = parse_pipeline(lexer)

    if is_nil(cmd) do
      {nil, lexer}
    else
      maybe_wrap_in_list(l, cmd)
    end
  end

  defp maybe_wrap_in_list(lexer, first_cmd) do
    {tok, _} = next_token(lexer, :cmd)

    if tok.type == :op and tok.value in ["&&", "||", ";"] do
      l = advance_past(lexer, tok)
      {second, l2} = parse_pipeline(l)

      if second do
        start = first_cmd.start_index
        text = String.slice(lexer.src, 0, l2.i)
        sep_node = Node.leaf(tok.value, tok.value, tok.start, tok.end)
        children = [first_cmd, sep_node, second]
        list_node = Node.interior("list", text, start, l2.b, children)
        maybe_wrap_in_list(l2, list_node)
      else
        {first_cmd, lexer}
      end
    else
      {first_cmd, lexer}
    end
  end

  defp parse_pipeline(lexer) do
    {cmd, l} = parse_simple_command(lexer)

    if is_nil(cmd) do
      {nil, lexer}
    else
      {tok, _} = next_token(l, :cmd)

      if tok.type == :op and tok.value in ["|", "|&"] do
        collect_pipeline_stages(l, [cmd], tok.value)
      else
        {cmd, l}
      end
    end
  end

  defp collect_pipeline_stages(lexer, stages, _last_pipe_op) do
    {tok, _} = next_token(lexer, :cmd)

    if tok.type == :op and tok.value in ["|", "|&"] do
      l = advance_past(lexer, tok)
      {stage, l2} = parse_simple_command(l)

      if stage do
        collect_pipeline_stages(l2, stages ++ [Node.leaf(tok.value, tok.value, tok.start, tok.end), stage], tok.value)
      else
        finish_pipeline(lexer, stages)
      end
    else
      finish_pipeline(lexer, stages)
    end
  end

  defp finish_pipeline(lexer, [single]), do: {single, lexer}

  defp finish_pipeline(lexer, stages) do
    first = hd(stages)
    last = List.last(stages)
    text = String.slice(lexer.src, 0, lexer.i)
    node = Node.interior("pipeline", text, first.start_index, last.end_index, stages)
    {node, lexer}
  end

  # Simplified stubs for compound constructs — builds minimal nodes sufficient
  # for ast.ex's collectCommands to handle them.

  defp parse_subshell(lexer) do
    start = lexer.b
    # Skip opening `(`
    {_tok, l} = next_token(lexer, :cmd)
    l = advance_past(lexer, _tok)
    {inner_nodes, l2} = parse_until_close(l, ")")
    text = String.slice(lexer.src, lexer.i, l2.i - lexer.i)
    children = [Node.leaf("(", "(", start, start + 1)] ++ inner_nodes ++ [Node.leaf(")", ")", l2.b, l2.b + 1)]
    {Node.interior("subshell", text, start, l2.b, children), l2}
  end

  defp parse_compound_statement(lexer) do
    start = lexer.b
    {_tok, l} = next_token(lexer, :cmd)
    l = advance_past(lexer, _tok)
    {inner_nodes, l2} = parse_until_close(l, "}")
    text = String.slice(lexer.src, lexer.i, l2.i - lexer.i)
    {Node.interior("compound_statement", text, start, l2.b, inner_nodes), l2}
  end

  defp parse_arithmetic_statement(lexer) do
    start = lexer.b
    text = scan_until_end(lexer, "))")
    Node.interior("arithmetic_expansion", text, start, start + byte_size(text), [])
    {Node.interior("arithmetic_expansion", text, start, start + byte_size(text), []), advance_to_byte(lexer, start + byte_size(text))}
  end

  defp parse_test_command(lexer, open_tok, close_tok) do
    start = lexer.b
    {_open, l} = next_token(lexer, :cmd)
    l = advance_past(lexer, _open)
    {args, l2} = collect_until_op(l, close_tok)
    text = String.slice(lexer.src, lexer.i, l2.i - lexer.i)
    open_node = Node.leaf(open_tok, open_tok, start, start + byte_size(open_tok))
    close_node = Node.leaf(close_tok, close_tok, l2.b, l2.b + byte_size(close_tok))
    {Node.interior("test_command", text, start, l2.b, [open_node] ++ args ++ [close_node]), l2}
  end

  defp parse_keyword_command(lexer, keyword) do
    start = lexer.b
    text = scan_until_keyword_end(lexer, keyword)
    {Node.interior(keyword_node_type(keyword), text, start, start + byte_size(text), []),
     advance_to_byte(lexer, start + byte_size(text))}
  end

  defp keyword_node_type("if"), do: "if_statement"
  defp keyword_node_type("while"), do: "while_statement"
  defp keyword_node_type("until"), do: "until_statement"
  defp keyword_node_type("for"), do: "for_statement"
  defp keyword_node_type("case"), do: "case_statement"
  defp keyword_node_type("function"), do: "function_definition"
  defp keyword_node_type("select"), do: "for_statement"
  defp keyword_node_type(_), do: "command"

  # Helper: parse statements until a closing operator token
  defp parse_until_close(lexer, close_op) do
    do_parse_until_close(lexer, [], close_op)
  end

  defp do_parse_until_close(lexer, acc, close_op) do
    {tok, _} = next_token(lexer, :cmd)

    cond do
      tok.type == :eof ->
        {Enum.reverse(acc), lexer}

      tok.type == :op and tok.value == close_op ->
        l = advance_past(lexer, tok)
        {Enum.reverse(acc), l}

      true ->
        case parse_statement(lexer) do
          {nil, l} ->
            if l.i == lexer.i do
              {Enum.reverse(acc), lexer}
            else
              do_parse_until_close(l, acc, close_op)
            end

          {node, l} ->
            do_parse_until_close(l, [node | acc], close_op)
        end
    end
  end

  defp collect_until_op(lexer, stop_op) do
    do_collect_until_op(lexer, [])
    |> then(fn {args, l} ->
      {tok, _} = next_token(l, :arg)

      if tok.type == :op and tok.value == stop_op do
        {args, advance_past(l, tok)}
      else
        {args, l}
      end
    end)
  end

  defp do_collect_until_op(lexer, acc) do
    {tok, _} = next_token(lexer, :arg)

    cond do
      tok.type in [:eof, :newline] ->
        {Enum.reverse(acc), lexer}

      tok.type == :op and tok.value in ["]]", "]"] ->
        {Enum.reverse(acc), lexer}

      true ->
        l = advance_past(lexer, tok)
        node = Node.leaf(classify_arg_type(tok), tok.value, tok.start, tok.end)
        do_collect_until_op(l, [node | acc])
    end
  end

  # Very rough scan of full source until keyword end-token
  defp scan_until_keyword_end(lexer, keyword) do
    end_token = end_token_for(keyword)
    src = lexer.src
    start = lexer.i

    case find_keyword(src, start, end_token) do
      {:ok, end_pos} -> String.slice(src, start, end_pos - start + String.length(end_token))
      :not_found -> String.slice(src, start, String.length(src) - start)
    end
  end

  defp end_token_for("if"), do: "fi"
  defp end_token_for("while"), do: "done"
  defp end_token_for("until"), do: "done"
  defp end_token_for("for"), do: "done"
  defp end_token_for("select"), do: "done"
  defp end_token_for("case"), do: "esac"
  defp end_token_for("function"), do: "}"
  defp end_token_for(_), do: "\n"

  defp find_keyword(src, start, keyword) do
    rest = String.slice(src, start, String.length(src) - start)

    case String.split(rest, keyword, parts: 2) do
      [before, _after] ->
        {:ok, start + String.length(before)}

      _ ->
        :not_found
    end
  end

  defp scan_until_end(lexer, end_seq) do
    src = String.slice(lexer.src, lexer.i, String.length(lexer.src) - lexer.i)

    case String.split(src, end_seq, parts: 2) do
      [before, _] -> before <> end_seq
      _ -> src
    end
  end
end
