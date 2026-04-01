defmodule ClaudeCode.Utils.Bash.Ast do
  @moduledoc """
  AST-based bash command analysis.

  Ported from `src/utils/bash/ast.ts`.

  Replaces the shell-quote + hand-rolled char-walker approach with a tree-sitter
  parse tree walk using an EXPLICIT allowlist of node types. Any node type NOT in
  the allowlist causes the entire command to be classified as `:too_complex`, which
  means it goes through the normal permission prompt flow.

  ## Key design property: FAIL-CLOSED

  We never interpret structure we don't understand. If the parser produces a node
  we haven't explicitly allowlisted, we refuse to extract argv and the caller must
  ask the user.

  This is NOT a sandbox. It does not prevent dangerous commands from running.
  It answers exactly one question: "Can we produce a trustworthy argv[] for each
  simple command in this string?" If yes, downstream code can match argv[0] against
  permission rules and flag allowlists. If no, ask the user.

  ## Return types

  * `{:simple, [simple_command()]}` — parse succeeded, commands extracted
  * `{:too_complex, reason, node_type}` — parsed but contains disallowed structure
  * `:parse_unavailable` — parser not loaded / feature disabled
  """

  alias ClaudeCode.Utils.Bash.Node
  alias ClaudeCode.Utils.Bash.Parser, as: BashParser
  alias ClaudeCode.Utils.Bash.BashParser, as: RawParser

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type redirect_op ::
          :gt | :gtgt | :lt | :ltlt | :gtamp | :gtpipe | :ltamp | :ampgt | :ampgtgt | :ltltlt

  @type redirect :: %{
          op: redirect_op(),
          target: String.t(),
          fd: non_neg_integer() | nil
        }

  @type simple_command :: %{
          argv: [String.t()],
          env_vars: [%{name: String.t(), value: String.t()}],
          redirects: [redirect()],
          text: String.t()
        }

  @type parse_for_security_result ::
          {:simple, [simple_command()]}
          | {:too_complex, String.t(), String.t() | nil}
          | :parse_unavailable

  @type semantic_check_result :: :ok | {:error, String.t()}

  # ---------------------------------------------------------------------------
  # Constants
  # ---------------------------------------------------------------------------

  @structural_types ~w(program list pipeline redirected_statement)

  @separator_types ~w(&& || | ; & |& \n)

  @cmdsub_placeholder "__CMDSUB_OUTPUT__"
  @var_placeholder "__TRACKED_VAR__"

  @dangerous_types ~w(
    command_substitution process_substitution expansion simple_expansion
    brace_expression subshell compound_statement for_statement while_statement
    until_statement if_statement case_statement function_definition test_command
    ansi_c_string translated_string herestring_redirect heredoc_redirect
  )

  @redirect_ops %{
    ">" => :gt,
    ">>" => :gtgt,
    "<" => :lt,
    ">&" => :gtamp,
    "<&" => :ltamp,
    ">|" => :gtpipe,
    "&>" => :ampgt,
    "&>>" => :ampgtgt,
    "<<<" => :ltltlt
  }

  # Brace expansion: {a,b} or {a..b}
  @brace_expansion_re ~r/\{[^{}\s]*(,|\.\.)[^{}\s]*\}/

  # Control characters (bash drops these, causing tree-sitter/bash disagreement)
  @control_char_re ~r/[\x00-\x08\x0B-\x1F\x7F]/

  # Unicode whitespace beyond ASCII — invisible in terminals but literal to bash
  # Uses actual Unicode codepoints (Elixir PCRE does not support \uXXXX escapes)
  @unicode_whitespace_re ~r/[\x{00A0}\x{1680}\x{2000}-\x{200B}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}\x{FEFF}]/u

  # Backslash before whitespace — tree-sitter and bash disagree on word boundaries
  @backslash_whitespace_re ~r/\\[ \t]|[^ \t\n\\]\\\n/

  # Zsh ~[ dynamic named directory expansion
  @zsh_tilde_bracket_re ~r/~\[/

  # Zsh =cmd equals expansion (word-initial = followed by command-name char)
  @zsh_equals_expansion_re ~r/(?:^|[\s;&|])=[a-zA-Z_]/

  # Brace with quote char — obfuscation pattern
  @brace_with_quote_re ~r/\{[^}]*['"]/

  # /proc/*/environ path
  @proc_environ_re ~r/\/proc\/.*\/environ/

  # Newline followed by # (can hide args from path validation)
  @newline_hash_re ~r/\n[ \t]*#/

  # Arithmetic leaf nodes in $((…))
  @arith_leaf_re ~r/^(?:[0-9]+|0[xX][0-9a-fA-F]+|[0-9]+#[0-9a-zA-Z]+|[-+*\/%^&|~!<>=?:(),]+|<<|>>|\*\*|&&|\|\||[<>=!]=|\$\(\(|\)\))$/

  # Unsafe chars for bare (unquoted) variable reference
  @bare_var_unsafe_re ~r/[ \t\n*?[]/

  @safe_env_vars ~w(
    HOME PWD OLDPWD USER LOGNAME SHELL PATH HOSTNAME UID EUID PPID RANDOM
    SECONDS LINENO TMPDIR BASH_VERSION BASHPID SHLVL HISTFILE IFS
  )

  @special_var_names ~w(? $ ! # 0 -)

  @zsh_dangerous_builtins ~w(
    zmodload emulate sysopen sysread syswrite sysseek zpty ztcp zsocket
    zf_rm zf_mv zf_ln zf_chmod zf_chown zf_mkdir zf_rmdir zf_chgrp
  )

  @eval_like_builtins ~w(
    eval source . exec command builtin fc coproc noglob nocorrect
    trap enable mapfile readarray hash bind complete compgen alias let
  )

  @bare_subscript_name_builtins ~w(read unset)

  @read_data_flags ~w(-p -d -n -N -t -u -i)

  @subscript_eval_flags %{
    "test" => ~w(-v -R),
    "[" => ~w(-v -R),
    "[[" => ~w(-v -R),
    "printf" => ~w(-v),
    "read" => ~w(-a),
    "unset" => ~w(-v),
    "wait" => ~w(-p)
  }

  @test_arith_cmp_ops ~w(-eq -ne -lt -le -gt -ge)

  # stdbuf flag patterns
  @stdbuf_short_sep_re ~r/^-[ioe]$/
  @stdbuf_short_fused_re ~r/^-[ioe]./
  @stdbuf_long_re ~r/^--(input|output|error)=/

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Parse a bash command string and extract a flat list of simple commands.

  Returns `:parse_unavailable` if the parser module is not loaded.
  Returns `{:too_complex, reason, node_type}` if the command uses any shell
  feature that cannot be statically analyzed.
  Returns `{:simple, commands}` on success.
  """
  @spec parse_for_security(String.t()) :: parse_for_security_result()
  def parse_for_security(""), do: {:simple, []}

  def parse_for_security(cmd) do
    case BashParser.parse_command_raw(cmd) do
      nil -> :parse_unavailable
      root -> parse_for_security_from_ast(cmd, root)
    end
  end

  @doc """
  Same as `parse_for_security/1` but takes a pre-parsed AST root.

  The pre-checks still run on `cmd` — they catch tree-sitter/bash differentials
  that a successful parse doesn't.
  """
  @spec parse_for_security_from_ast(String.t(), Node.t() | :parse_aborted) ::
          parse_for_security_result()
  def parse_for_security_from_ast(cmd, root) do
    cond do
      Regex.match?(@control_char_re, cmd) ->
        {:too_complex, "Contains control characters", nil}

      Regex.match?(@unicode_whitespace_re, cmd) ->
        {:too_complex, "Contains Unicode whitespace", nil}

      Regex.match?(@backslash_whitespace_re, cmd) ->
        {:too_complex, "Contains backslash-escaped whitespace", nil}

      Regex.match?(@zsh_tilde_bracket_re, cmd) ->
        {:too_complex, "Contains zsh ~[ dynamic directory syntax", nil}

      Regex.match?(@zsh_equals_expansion_re, cmd) ->
        {:too_complex, "Contains zsh =cmd equals expansion", nil}

      Regex.match?(@brace_with_quote_re, mask_braces_in_quoted_contexts(cmd)) ->
        {:too_complex, "Contains brace with quote character (expansion obfuscation)", nil}

      true ->
        trimmed = String.trim(cmd)

        if trimmed == "" do
          {:simple, []}
        else
          case root do
            :parse_aborted ->
              {:too_complex,
               "Parser aborted (timeout or resource limit) — possible adversarial input",
               "PARSE_ABORT"}

            root_node ->
              walk_program(root_node)
          end
        end
    end
  end

  @doc """
  Map a node type string to a numeric ID (for analytics).

  `0` = unknown/other, `-1` = ERROR, `-2` = nil/pre-check.
  """
  @spec node_type_id(String.t() | nil) :: integer()
  def node_type_id(nil), do: -2
  def node_type_id("ERROR"), do: -1

  def node_type_id(node_type) do
    case Enum.find_index(@dangerous_types, &(&1 == node_type)) do
      nil -> 0
      idx -> idx + 1
    end
  end

  @doc """
  Post-argv semantic checks. Run after `parse_for_security/1` returns `{:simple, ...}`.

  Catches commands that tokenize fine but are dangerous by name or argument content.
  Returns `:ok` or `{:error, reason}`.
  """
  @spec check_semantics([simple_command()]) :: semantic_check_result()
  def check_semantics(commands) do
    Enum.reduce_while(commands, :ok, fn cmd, _acc ->
      case check_command_semantics(cmd) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Private: walk_program
  # ---------------------------------------------------------------------------

  defp walk_program(root) do
    var_scope = %{}
    commands = []

    case collect_commands(root, commands, var_scope) do
      {:error, result} -> result
      {:ok, collected_commands, _scope} -> {:simple, Enum.reverse(collected_commands)}
    end
  end

  # ---------------------------------------------------------------------------
  # Private: collect_commands
  # ---------------------------------------------------------------------------

  # Returns {:ok, commands, scope} or {:error, result}
  defp collect_commands(%Node{type: "command"} = node, commands, var_scope) do
    case walk_command(node, [], commands, var_scope) do
      {:simple, new_cmds} ->
        {:ok, new_cmds ++ commands, var_scope}

      err ->
        {:error, err}
    end
  end

  defp collect_commands(%Node{type: "redirected_statement"} = node, commands, var_scope) do
    walk_redirected_statement(node, commands, var_scope)
  end

  defp collect_commands(%Node{type: "comment"}, commands, var_scope) do
    {:ok, commands, var_scope}
  end

  defp collect_commands(%Node{type: type} = node, commands, var_scope)
       when type in @structural_types do
    is_pipeline = type == "pipeline"

    needs_snapshot =
      if not is_pipeline do
        Enum.any?(node.children, fn c ->
          c != nil and (c.type == "||" or c.type == "&")
        end)
      else
        false
      end

    snapshot = if needs_snapshot, do: var_scope, else: nil
    scope = if is_pipeline, do: var_scope, else: var_scope

    result =
      Enum.reduce_while(node.children, {:ok, commands, scope}, fn child, {:ok, cmds, sc} ->
        if child == nil do
          {:cont, {:ok, cmds, sc}}
        else
          if child.type in @separator_types do
            new_sc =
              if child.type in ["||", "|", "|&", "&"] do
                snapshot || var_scope
              else
                sc
              end

            {:cont, {:ok, cmds, new_sc}}
          else
            case collect_commands(child, cmds, sc) do
              {:ok, new_cmds, new_sc} -> {:cont, {:ok, new_cmds, new_sc}}
              {:error, err} -> {:halt, {:error, err}}
            end
          end
        end
      end)

    case result do
      {:ok, new_cmds, _} -> {:ok, new_cmds, var_scope}
      {:error, _} = err -> err
    end
  end

  defp collect_commands(%Node{type: "negated_command"} = node, commands, var_scope) do
    Enum.reduce_while(node.children, {:ok, commands, var_scope}, fn child, {:ok, cmds, sc} ->
      if child == nil or child.type == "!" do
        {:cont, {:ok, cmds, sc}}
      else
        case collect_commands(child, cmds, sc) do
          {:ok, new_cmds, new_sc} -> {:halt, {:ok, new_cmds, new_sc}}
          {:error, _} = err -> {:halt, err}
        end
      end
    end)
  end

  defp collect_commands(%Node{type: "declaration_command"} = node, commands, var_scope) do
    declaration_keywords = ~w(export declare typeset readonly local)
    argv = []

    result =
      Enum.reduce_while(node.children, {:ok, argv, commands, var_scope}, fn child,
                                                                              {:ok, av, cmds, sc} ->
        if child == nil do
          {:cont, {:ok, av, cmds, sc}}
        else
          case child.type do
            kw when kw in ["export", "local", "readonly", "declare", "typeset"] ->
              {:cont, {:ok, av ++ [child.text], cmds, sc}}

            t when t in ["word", "number", "raw_string", "string", "concatenation"] ->
              case walk_argument(child, cmds, sc) do
                {:error, _} = err ->
                  {:halt, err}

                arg when is_binary(arg) ->
                  cmd0 = List.first(av)

                  cond do
                    cmd0 in ["declare", "typeset", "local"] and
                        Regex.match?(~r/^-[a-zA-Z]*[niaA]/, arg) ->
                      {:halt,
                       {:error,
                        {:too_complex,
                         "declare flag #{arg} changes assignment semantics (nameref/integer/array)",
                         "declaration_command"}}}

                    cmd0 in ["declare", "typeset", "local"] and
                      not String.starts_with?(arg, "-") and
                        Regex.match?(~r/^[^=]*\[/, arg) ->
                      {:halt,
                       {:error,
                        {:too_complex,
                         "declare positional '#{arg}' contains array subscript — bash evaluates $(cmd) in subscripts",
                         "declaration_command"}}}

                    true ->
                      {:cont, {:ok, av ++ [arg], cmds, sc}}
                  end
              end

            "variable_assignment" ->
              case walk_variable_assignment(child, cmds, sc) do
                {:error, _} = err ->
                  {:halt, err}

                %{name: name, value: value, is_append: _} = ev ->
                  new_sc = apply_var_to_scope(sc, ev)
                  {:cont, {:ok, av ++ ["#{name}=#{value}"], cmds, new_sc}}
              end

            "variable_name" ->
              {:cont, {:ok, av ++ [child.text], cmds, sc}}

            _ ->
              {:halt, {:error, too_complex(child)}}
          end
        end
      end)

    case result do
      {:ok, final_argv, final_cmds, final_sc} ->
        cmd = %{argv: final_argv, env_vars: [], redirects: [], text: node.text}
        {:ok, [cmd | final_cmds], final_sc}

      {:error, {:error, r}} ->
        {:error, r}

      {:error, _} = err ->
        err
    end
  end

  defp collect_commands(%Node{type: "variable_assignment"} = node, commands, var_scope) do
    case walk_variable_assignment(node, commands, var_scope) do
      {:error, _} = err -> err
      ev -> {:ok, commands, apply_var_to_scope(var_scope, ev)}
    end
  end

  defp collect_commands(%Node{type: "for_statement"} = node, commands, var_scope) do
    {loop_var, do_group, err} =
      Enum.reduce_while(
        node.children,
        {nil, nil, nil},
        fn child, {lv, dg, _err} ->
          if child == nil do
            {:cont, {lv, dg, nil}}
          else
            case child.type do
              "variable_name" ->
                {:cont, {child.text, dg, nil}}

              "do_group" ->
                {:cont, {lv, child, nil}}

              t when t in ["for", "in", "select", ";"] ->
                {:cont, {lv, dg, nil}}

              "command_substitution" ->
                case collect_command_substitution(child, commands, var_scope) do
                  {:ok, _, _} -> {:cont, {lv, dg, nil}}
                  {:error, e} -> {:halt, {lv, dg, e}}
                end

              _ ->
                case walk_argument(child, commands, var_scope) do
                  {:error, e} -> {:halt, {lv, dg, e}}
                  _ -> {:cont, {lv, dg, nil}}
                end
            end
          end
        end
      )

    cond do
      err != nil ->
        {:error, err}

      loop_var == nil or do_group == nil ->
        {:error, too_complex(node)}

      loop_var in ["PS4", "IFS"] ->
        {:error,
         {:too_complex, "#{loop_var} as loop variable bypasses assignment validation",
          "for_statement"}}

      true ->
        new_scope = Map.put(var_scope, loop_var, @var_placeholder)
        body_scope = new_scope

        result =
          Enum.reduce_while(
            do_group.children,
            {:ok, commands, body_scope},
            fn child, {:ok, cmds, sc} ->
              if child == nil or child.type in ["do", "done", ";"] do
                {:cont, {:ok, cmds, sc}}
              else
                case collect_commands(child, cmds, sc) do
                  {:ok, new_cmds, new_sc} -> {:cont, {:ok, new_cmds, new_sc}}
                  {:error, e} -> {:halt, {:error, e}}
                end
              end
            end
          )

        case result do
          {:ok, new_cmds, _} -> {:ok, new_cmds, new_scope}
          {:error, _} = err -> err
        end
    end
  end

  defp collect_commands(
         %Node{type: type} = node,
         commands,
         var_scope
       )
       when type in ["if_statement", "while_statement"] do
    seen_then = false

    result =
      Enum.reduce_while(
        node.children,
        {:ok, commands, var_scope, seen_then},
        fn child, {:ok, cmds, sc, st} ->
          if child == nil do
            {:cont, {:ok, cmds, sc, st}}
          else
            case child.type do
              t when t in ["if", "fi", "else", "elif", "while", "until", ";"] ->
                {:cont, {:ok, cmds, sc, st}}

              "then" ->
                {:cont, {:ok, cmds, sc, true}}

              "do_group" ->
                body_scope = sc

                inner =
                  Enum.reduce_while(
                    child.children,
                    {:ok, cmds, body_scope},
                    fn c, {:ok, ic, isc} ->
                      if c == nil or c.type in ["do", "done", ";"] do
                        {:cont, {:ok, ic, isc}}
                      else
                        case collect_commands(c, ic, isc) do
                          {:ok, nc, nsc} -> {:cont, {:ok, nc, nsc}}
                          {:error, e} -> {:halt, {:error, e}}
                        end
                      end
                    end
                  )

                case inner do
                  {:ok, new_cmds, _} -> {:cont, {:ok, new_cmds, sc, st}}
                  {:error, _} = err -> {:halt, err}
                end

              t when t in ["elif_clause", "else_clause"] ->
                branch_scope = sc

                inner =
                  Enum.reduce_while(
                    child.children,
                    {:ok, cmds, branch_scope},
                    fn c, {:ok, ic, isc} ->
                      if c == nil or c.type in ["elif", "else", "then", ";"] do
                        {:cont, {:ok, ic, isc}}
                      else
                        case collect_commands(c, ic, isc) do
                          {:ok, nc, nsc} -> {:cont, {:ok, nc, nsc}}
                          {:error, e} -> {:halt, {:error, e}}
                        end
                      end
                    end
                  )

                case inner do
                  {:ok, new_cmds, _} -> {:cont, {:ok, new_cmds, sc, st}}
                  {:error, _} = err -> {:halt, err}
                end

              _ ->
                target_scope = if st, do: sc, else: sc
                before_count = length(cmds)

                case collect_commands(child, cmds, target_scope) do
                  {:error, e} ->
                    {:halt, {:error, e}}

                  {:ok, new_cmds, new_sc} ->
                    final_sc =
                      if not st do
                        # Track `read VAR` from condition into real scope
                        new_read_cmds = Enum.drop(new_cmds, length(cmds))
                        track_read_vars(new_read_cmds, new_sc, before_count, type)
                      else
                        {:ok, new_sc}
                      end

                    case final_sc do
                      {:ok, fs} -> {:cont, {:ok, new_cmds, fs, st}}
                      {:error, e} -> {:halt, {:error, e}}
                    end
                end
            end
          end
        end
      )

    case result do
      {:ok, new_cmds, sc, _} -> {:ok, new_cmds, sc}
      {:error, _} = err -> err
    end
  end

  defp collect_commands(%Node{type: "subshell"} = node, commands, var_scope) do
    inner_scope = var_scope

    result =
      Enum.reduce_while(
        node.children,
        {:ok, commands, inner_scope},
        fn child, {:ok, cmds, sc} ->
          if child == nil or child.type in ["(", ")"] do
            {:cont, {:ok, cmds, sc}}
          else
            case collect_commands(child, cmds, sc) do
              {:ok, new_cmds, new_sc} -> {:cont, {:ok, new_cmds, new_sc}}
              {:error, e} -> {:halt, {:error, e}}
            end
          end
        end
      )

    case result do
      {:ok, new_cmds, _} -> {:ok, new_cmds, var_scope}
      {:error, _} = err -> err
    end
  end

  defp collect_commands(%Node{type: "test_command"} = node, commands, var_scope) do
    argv = ["[["]

    result =
      Enum.reduce_while(
        node.children,
        {:ok, argv, commands},
        fn child, {:ok, av, cmds} ->
          if child == nil or child.type in ["[[", "]]", "[", "]"] do
            {:cont, {:ok, av, cmds}}
          else
            case walk_test_expr(child, av, cmds, var_scope) do
              {:ok, new_av, new_cmds} -> {:cont, {:ok, new_av, new_cmds}}
              {:error, _} = err -> {:halt, err}
            end
          end
        end
      )

    case result do
      {:ok, final_argv, final_cmds} ->
        cmd = %{argv: final_argv, env_vars: [], redirects: [], text: node.text}
        {:ok, [cmd | final_cmds], var_scope}

      {:error, e} ->
        {:error, e}
    end
  end

  defp collect_commands(%Node{type: "unset_command"} = node, commands, var_scope) do
    result =
      Enum.reduce_while(
        node.children,
        {:ok, [], commands, var_scope},
        fn child, {:ok, av, cmds, sc} ->
          if child == nil do
            {:cont, {:ok, av, cmds, sc}}
          else
            case child.type do
              "unset" ->
                {:cont, {:ok, av ++ [child.text], cmds, sc}}

              "variable_name" ->
                new_sc = Map.delete(sc, child.text)
                {:cont, {:ok, av ++ [child.text], cmds, new_sc}}

              "word" ->
                case walk_argument(child, cmds, sc) do
                  {:error, _} = err -> {:halt, err}
                  arg -> {:cont, {:ok, av ++ [arg], cmds, sc}}
                end

              _ ->
                {:halt, {:error, too_complex(child)}}
            end
          end
        end
      )

    case result do
      {:ok, final_argv, final_cmds, final_sc} ->
        cmd = %{argv: final_argv, env_vars: [], redirects: [], text: node.text}
        {:ok, [cmd | final_cmds], final_sc}

      {:error, _} = err ->
        err
    end
  end

  defp collect_commands(%Node{} = node, _commands, _var_scope) do
    {:error, too_complex(node)}
  end

  # ---------------------------------------------------------------------------
  # Private: walk_test_expr
  # ---------------------------------------------------------------------------

  defp walk_test_expr(%Node{type: type} = node, argv, inner_commands, var_scope)
       when type in [
              "unary_expression",
              "binary_expression",
              "negated_expression",
              "parenthesized_expression"
            ] do
    Enum.reduce_while(
      node.children,
      {:ok, argv, inner_commands},
      fn child, {:ok, av, cmds} ->
        if child == nil do
          {:cont, {:ok, av, cmds}}
        else
          case walk_test_expr(child, av, cmds, var_scope) do
            {:ok, new_av, new_cmds} -> {:cont, {:ok, new_av, new_cmds}}
            {:error, _} = err -> {:halt, err}
          end
        end
      end
    )
  end

  defp walk_test_expr(%Node{type: type} = node, argv, inner_commands, _var_scope)
       when type in [
              "test_operator",
              "!",
              "(",
              ")",
              "&&",
              "||",
              "==",
              "=",
              "!=",
              "<",
              ">",
              "=~",
              "regex",
              "extglob_pattern"
            ] do
    {:ok, argv ++ [node.text], inner_commands}
  end

  defp walk_test_expr(%Node{} = node, argv, inner_commands, var_scope) do
    case walk_argument(node, inner_commands, var_scope) do
      {:error, _} = err -> err
      arg -> {:ok, argv ++ [arg], inner_commands}
    end
  end

  # ---------------------------------------------------------------------------
  # Private: walk_redirected_statement
  # ---------------------------------------------------------------------------

  defp walk_redirected_statement(%Node{} = node, commands, var_scope) do
    {redirects, inner_command, error} =
      Enum.reduce_while(
        node.children,
        {[], nil, nil},
        fn child, {redirs, ic, _err} ->
          if child == nil do
            {:cont, {redirs, ic, nil}}
          else
            case child.type do
              "file_redirect" ->
                case walk_file_redirect(child, commands, var_scope) do
                  {:error, e} -> {:halt, {redirs, ic, e}}
                  redir -> {:cont, {redirs ++ [redir], ic, nil}}
                end

              "heredoc_redirect" ->
                case walk_heredoc_redirect(child) do
                  nil -> {:cont, {redirs, ic, nil}}
                  err -> {:halt, {redirs, ic, err}}
                end

              t
              when t in [
                     "command",
                     "pipeline",
                     "list",
                     "negated_command",
                     "declaration_command",
                     "unset_command"
                   ] ->
                {:cont, {redirs, child, nil}}

              _ ->
                {:halt, {redirs, ic, too_complex(child)}}
            end
          end
        end
      )

    cond do
      error != nil ->
        {:error, error}

      inner_command == nil ->
        cmd = %{argv: [], env_vars: [], redirects: redirects, text: node.text}
        {:ok, [cmd | commands], var_scope}

      true ->
        case collect_commands(inner_command, commands, var_scope) do
          {:error, _} = err ->
            err

          {:ok, new_cmds, new_sc} ->
            final_cmds =
              if length(new_cmds) > length(commands) and redirects != [] do
                [last | rest] = new_cmds
                [%{last | redirects: last.redirects ++ redirects} | rest]
              else
                new_cmds
              end

            {:ok, final_cmds, new_sc}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: walk_file_redirect
  # ---------------------------------------------------------------------------

  defp walk_file_redirect(%Node{} = node, inner_commands, var_scope) do
    result =
      Enum.reduce_while(
        node.children,
        {:ok, nil, nil, nil},
        fn child, {:ok, op, target, fd} ->
          if child == nil do
            {:cont, {:ok, op, target, fd}}
          else
            case child.type do
              "file_descriptor" ->
                {:cont, {:ok, op, target, String.to_integer(child.text)}}

              t when is_map_key(@redirect_ops, t) ->
                {:cont, {:ok, Map.get(@redirect_ops, t), target, fd}}

              t when t in ["word", "number"] ->
                if length(child.children) > 0 do
                  {:halt, {:error, too_complex(child)}}
                else
                  if Regex.match?(@brace_expansion_re, child.text) do
                    {:halt, {:error, too_complex(child)}}
                  else
                    unescaped = Regex.replace(~r/\\(.)/, child.text, "\\1")
                    {:cont, {:ok, op, unescaped, fd}}
                  end
                end

              "raw_string" ->
                {:cont, {:ok, op, strip_raw_string(child.text), fd}}

              "string" ->
                case walk_string(child, inner_commands, var_scope) do
                  {:error, _} = err -> {:halt, err}
                  s -> {:cont, {:ok, op, s, fd}}
                end

              "concatenation" ->
                case walk_argument(child, inner_commands, var_scope) do
                  {:error, _} = err -> {:halt, err}
                  s -> {:cont, {:ok, op, s, fd}}
                end

              _ ->
                {:halt, {:error, too_complex(child)}}
            end
          end
        end
      )

    case result do
      {:ok, op, target, fd} when op != nil and target != nil ->
        %{op: op, target: target, fd: fd}

      {:ok, _, _, _} ->
        {:too_complex, "Unrecognized redirect shape", node.type}

      {:error, e} ->
        {:error, e}
    end
  end

  # ---------------------------------------------------------------------------
  # Private: walk_heredoc_redirect
  # ---------------------------------------------------------------------------

  defp walk_heredoc_redirect(%Node{} = node) do
    {start_text, body, error} =
      Enum.reduce_while(
        node.children,
        {nil, nil, nil},
        fn child, {st, b, _err} ->
          if child == nil do
            {:cont, {st, b, nil}}
          else
            case child.type do
              "heredoc_start" ->
                {:cont, {child.text, b, nil}}

              "heredoc_body" ->
                {:cont, {st, child, nil}}

              t when t in ["<<", "<<-", "heredoc_end", "file_descriptor"] ->
                {:cont, {st, b, nil}}

              _ ->
                {:halt, {st, b, too_complex(child)}}
            end
          end
        end
      )

    cond do
      error != nil ->
        error

      true ->
        is_quoted =
          start_text != nil and
            ((String.starts_with?(start_text, "'") and String.ends_with?(start_text, "'")) or
               (String.starts_with?(start_text, "\"") and String.ends_with?(start_text, "\"")) or
               String.starts_with?(start_text, "\\"))

        if not is_quoted do
          {:too_complex, "Heredoc with unquoted delimiter undergoes shell expansion",
           "heredoc_redirect"}
        else
          if body != nil do
            bad =
              Enum.find(body.children, fn c ->
                c != nil and c.type != "heredoc_content"
              end)

            if bad != nil do
              too_complex(bad)
            else
              nil
            end
          else
            nil
          end
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: walk_herestring_redirect
  # ---------------------------------------------------------------------------

  defp walk_herestring_redirect(%Node{} = node, inner_commands, var_scope) do
    Enum.reduce_while(
      node.children,
      nil,
      fn child, _acc ->
        if child == nil or child.type == "<<<" do
          {:cont, nil}
        else
          case walk_argument(child, inner_commands, var_scope) do
            {:error, e} ->
              {:halt, {:error, e}}

            content ->
              if Regex.match?(@newline_hash_re, content) do
                {:halt, too_complex(child)}
              else
                {:halt, nil}
              end
          end
        end
      end
    )
  end

  # ---------------------------------------------------------------------------
  # Private: walk_command
  # ---------------------------------------------------------------------------

  defp walk_command(%Node{} = node, extra_redirects, inner_commands, var_scope) do
    initial = {:ok, [], [], List.wrap(extra_redirects), inner_commands}

    result =
      Enum.reduce_while(
        node.children,
        initial,
        fn child, {:ok, argv, env_vars, redirects, cmds} ->
          if child == nil do
            {:cont, {:ok, argv, env_vars, redirects, cmds}}
          else
            case child.type do
              "variable_assignment" ->
                case walk_variable_assignment(child, cmds, var_scope) do
                  {:error, _} = err ->
                    {:halt, err}

                  ev ->
                    {:cont,
                     {:ok, argv,
                      env_vars ++ [%{name: ev.name, value: ev.value}], redirects, cmds}}
                end

              "command_name" ->
                actual = List.first(child.children) || child

                case walk_argument(actual, cmds, var_scope) do
                  {:error, _} = err -> {:halt, err}
                  arg -> {:cont, {:ok, argv ++ [arg], env_vars, redirects, cmds}}
                end

              t when t in ["word", "number", "raw_string", "string", "concatenation",
                           "arithmetic_expansion"] ->
                case walk_argument(child, cmds, var_scope) do
                  {:error, _} = err -> {:halt, err}
                  arg -> {:cont, {:ok, argv ++ [arg], env_vars, redirects, cmds}}
                end

              "simple_expansion" ->
                case resolve_simple_expansion(child, var_scope, false) do
                  {:error, _} = err -> {:halt, err}
                  v -> {:cont, {:ok, argv ++ [v], env_vars, redirects, cmds}}
                end

              "file_redirect" ->
                case walk_file_redirect(child, cmds, var_scope) do
                  {:error, _} = err -> {:halt, err}
                  r -> {:cont, {:ok, argv, env_vars, redirects ++ [r], cmds}}
                end

              "herestring_redirect" ->
                case walk_herestring_redirect(child, cmds, var_scope) do
                  nil -> {:cont, {:ok, argv, env_vars, redirects, cmds}}
                  {:error, e} -> {:halt, {:error, e}}
                  err -> {:halt, {:error, err}}
                end

              _ ->
                {:halt, {:error, too_complex(child)}}
            end
          end
        end
      )

    case result do
      {:ok, argv, env_vars, redirects, _cmds} ->
        # Rebuild .text if node.text contains $VAR expansions or newlines
        text =
          if Regex.match?(~r/\$[A-Za-z_]/, node.text) or String.contains?(node.text, "\n") do
            argv
            |> Enum.map(&shell_escape/1)
            |> Enum.join(" ")
          else
            node.text
          end

        {:simple, [%{argv: argv, env_vars: env_vars, redirects: redirects, text: text}]}

      {:error, e} ->
        e
    end
  end

  # ---------------------------------------------------------------------------
  # Private: collect_command_substitution
  # ---------------------------------------------------------------------------

  defp collect_command_substitution(%Node{} = cs_node, inner_commands, var_scope) do
    inner_scope = var_scope

    result =
      Enum.reduce_while(
        cs_node.children,
        {:ok, inner_commands, inner_scope},
        fn child, {:ok, cmds, sc} ->
          if child == nil or child.type in ["$(", "`", ")"] do
            {:cont, {:ok, cmds, sc}}
          else
            case collect_commands(child, cmds, sc) do
              {:ok, new_cmds, new_sc} -> {:cont, {:ok, new_cmds, new_sc}}
              {:error, e} -> {:halt, {:error, e}}
            end
          end
        end
      )

    case result do
      {:ok, new_cmds, _} -> {:ok, new_cmds, var_scope}
      {:error, _} = err -> err
    end
  end

  # ---------------------------------------------------------------------------
  # Private: walk_argument
  # ---------------------------------------------------------------------------

  defp walk_argument(nil, _inner_commands, _var_scope) do
    {:too_complex, "Null argument node", nil}
  end

  defp walk_argument(%Node{type: "word"} = node, _inner_commands, _var_scope) do
    if Regex.match?(@brace_expansion_re, node.text) do
      {:too_complex, "Word contains brace expansion syntax", "word"}
    else
      Regex.replace(~r/\\(.)/, node.text, "\\1")
    end
  end

  defp walk_argument(%Node{type: "number"} = node, _inner_commands, _var_scope) do
    if length(node.children) > 0 do
      {:too_complex, "Number node contains expansion (NN# arithmetic base syntax)",
       hd(node.children).type}
    else
      node.text
    end
  end

  defp walk_argument(%Node{type: "raw_string"} = node, _inner_commands, _var_scope) do
    strip_raw_string(node.text)
  end

  defp walk_argument(%Node{type: "string"} = node, inner_commands, var_scope) do
    walk_string(node, inner_commands, var_scope)
  end

  defp walk_argument(%Node{type: "concatenation"} = node, inner_commands, var_scope) do
    if Regex.match?(@brace_expansion_re, node.text) do
      {:too_complex, "Brace expansion", "concatenation"}
    else
      Enum.reduce_while(
        node.children,
        "",
        fn child, acc ->
          if child == nil do
            {:cont, acc}
          else
            case walk_argument(child, inner_commands, var_scope) do
              {:error, _} = err -> {:halt, err}
              {:too_complex, _, _} = tc -> {:halt, tc}
              part -> {:cont, acc <> part}
            end
          end
        end
      )
    end
  end

  defp walk_argument(%Node{type: "arithmetic_expansion"} = node, _inner_commands, _var_scope) do
    case walk_arithmetic(node) do
      nil -> node.text
      err -> err
    end
  end

  defp walk_argument(%Node{type: "simple_expansion"} = node, _inner_commands, var_scope) do
    resolve_simple_expansion(node, var_scope, false)
  end

  defp walk_argument(%Node{} = node, _inner_commands, _var_scope) do
    too_complex(node)
  end

  # ---------------------------------------------------------------------------
  # Private: walk_string
  # ---------------------------------------------------------------------------

  defp walk_string(%Node{} = node, inner_commands, var_scope) do
    initial = {:ok, "", -1, false, false}

    result =
      Enum.reduce_while(
        node.children,
        initial,
        fn child, {:ok, result, cursor, saw_dynamic, saw_literal} ->
          if child == nil do
            {:cont, {:ok, result, cursor, saw_dynamic, saw_literal}}
          else
            # Fill in newlines for index gaps (tree-sitter quirk)
            {new_result, new_saw_literal} =
              if cursor != -1 and child.start_index > cursor and child.type != "\"" do
                gap_newlines = String.duplicate("\n", child.start_index - cursor)
                {result <> gap_newlines, true}
              else
                {result, saw_literal}
              end

            new_cursor = child.end_index

            case child.type do
              "\"" ->
                {:cont, {:ok, new_result, new_cursor, saw_dynamic, new_saw_literal}}

              "string_content" ->
                # Inside "...", only escape $, `, ", \
                content = Regex.replace(~r/\\([$`"\\])/, child.text, "\\1")
                {:cont, {:ok, new_result <> content, new_cursor, saw_dynamic, true}}

              "$" ->
                {:cont, {:ok, new_result <> "$", new_cursor, saw_dynamic, true}}

              "command_substitution" ->
                case extract_safe_cat_heredoc(child) do
                  "DANGEROUS" ->
                    {:halt, {:error, too_complex(child)}}

                  body when is_binary(body) ->
                    trimmed = Regex.replace(~r/\n+$/, body, "")

                    if String.contains?(trimmed, "\n") do
                      {:cont, {:ok, new_result, new_cursor, saw_dynamic, true}}
                    else
                      {:cont, {:ok, new_result <> trimmed, new_cursor, saw_dynamic, true}}
                    end

                  nil ->
                    case collect_command_substitution(child, inner_commands, var_scope) do
                      {:error, e} ->
                        {:halt, {:error, e}}

                      {:ok, _, _} ->
                        {:cont,
                         {:ok, new_result <> @cmdsub_placeholder, new_cursor, true,
                          new_saw_literal}}
                    end
                end

              "simple_expansion" ->
                case resolve_simple_expansion(child, var_scope, true) do
                  {:error, _} = err ->
                    {:halt, err}

                  v ->
                    {new_dyn, new_lit} =
                      if v == @var_placeholder do
                        {true, new_saw_literal}
                      else
                        {saw_dynamic, true}
                      end

                    {:cont, {:ok, new_result <> v, new_cursor, new_dyn, new_lit}}
                end

              "arithmetic_expansion" ->
                case walk_arithmetic(child) do
                  nil ->
                    {:cont, {:ok, new_result <> child.text, new_cursor, saw_dynamic, true}}

                  err ->
                    {:halt, {:error, err}}
                end

              _ ->
                {:halt, {:error, too_complex(child)}}
            end
          end
        end
      )

    case result do
      {:ok, str, _, saw_dynamic, saw_literal} ->
        cond do
          saw_dynamic and not saw_literal ->
            too_complex(node)

          not saw_literal and not saw_dynamic and String.length(node.text) > 2 ->
            too_complex(node)

          true ->
            str
        end

      {:error, e} ->
        e
    end
  end

  # ---------------------------------------------------------------------------
  # Private: walk_arithmetic
  # ---------------------------------------------------------------------------

  defp walk_arithmetic(%Node{} = node) do
    Enum.reduce_while(
      node.children,
      nil,
      fn child, _acc ->
        if child == nil do
          {:cont, nil}
        else
          if length(child.children) == 0 do
            if Regex.match?(@arith_leaf_re, child.text) do
              {:cont, nil}
            else
              {:halt,
               {:too_complex,
                "Arithmetic expansion references variable or non-literal: #{child.text}",
                "arithmetic_expansion"}}
            end
          else
            case child.type do
              t
              when t in [
                     "binary_expression",
                     "unary_expression",
                     "ternary_expression",
                     "parenthesized_expression"
                   ] ->
                case walk_arithmetic(child) do
                  nil -> {:cont, nil}
                  err -> {:halt, err}
                end

              _ ->
                {:halt, too_complex(child)}
            end
          end
        end
      end
    )
  end

  # ---------------------------------------------------------------------------
  # Private: extract_safe_cat_heredoc
  # ---------------------------------------------------------------------------

  defp extract_safe_cat_heredoc(%Node{} = sub_node) do
    stmt =
      Enum.reduce_while(
        sub_node.children,
        nil,
        fn child, acc ->
          if child == nil or child.type in ["$(", ")"] do
            {:cont, acc}
          else
            if child.type == "redirected_statement" and acc == nil do
              {:cont, child}
            else
              {:halt, :not_single}
            end
          end
        end
      )

    case stmt do
      nil -> nil
      :not_single -> nil
      stmt_node ->
        {saw_cat, body} =
          Enum.reduce_while(
            stmt_node.children,
            {false, nil},
            fn child, {sc, b} ->
              if child == nil do
                {:cont, {sc, b}}
              else
                case child.type do
                  "command" ->
                    real_children = Enum.filter(child.children, &(&1 != nil))

                    if length(real_children) != 1 do
                      {:halt, {false, nil}}
                    else
                      name_node = hd(real_children)

                      if name_node.type == "command_name" and name_node.text == "cat" do
                        {:cont, {true, b}}
                      else
                        {:halt, {false, nil}}
                      end
                    end

                  "heredoc_redirect" ->
                    if walk_heredoc_redirect(child) != nil do
                      {:halt, {sc, nil}}
                    else
                      body_text =
                        Enum.find_value(child.children, fn c ->
                          if c != nil and c.type == "heredoc_body", do: c.text
                        end)

                      {:cont, {sc, body_text}}
                    end

                  _ ->
                    {:halt, {false, nil}}
                end
              end
            end
          )

        if saw_cat and body != nil do
          if Regex.match?(@proc_environ_re, body) do
            "DANGEROUS"
          else
            if Regex.match?(~r/\bsystem\s*\(/, body) do
              "DANGEROUS"
            else
              body
            end
          end
        else
          nil
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: walk_variable_assignment
  # ---------------------------------------------------------------------------

  defp walk_variable_assignment(%Node{} = node, inner_commands, var_scope) do
    result =
      Enum.reduce_while(
        node.children,
        {:ok, nil, "", false},
        fn child, {:ok, name, value, is_append} ->
          if child == nil do
            {:cont, {:ok, name, value, is_append}}
          else
            case child.type do
              "variable_name" ->
                {:cont, {:ok, child.text, value, is_append}}

              "=" ->
                {:cont, {:ok, name, value, false}}

              "+=" ->
                {:cont, {:ok, name, value, true}}

              "command_substitution" ->
                case collect_command_substitution(child, inner_commands, var_scope) do
                  {:error, e} -> {:halt, {:error, e}}
                  _ -> {:cont, {:ok, name, @cmdsub_placeholder, is_append}}
                end

              "simple_expansion" ->
                case resolve_simple_expansion(child, var_scope, true) do
                  {:error, _} = err -> {:halt, err}
                  v -> {:cont, {:ok, name, v, is_append}}
                end

              _ ->
                case walk_argument(child, inner_commands, var_scope) do
                  {:error, _} = err -> {:halt, err}
                  {:too_complex, _, _} = tc -> {:halt, {:error, tc}}
                  v -> {:cont, {:ok, name, v, is_append}}
                end
            end
          end
        end
      )

    case result do
      {:ok, nil, _, _} ->
        {:too_complex, "Variable assignment without name", "variable_assignment"}

      {:ok, name, value, is_append} ->
        validate_variable_assignment(name, value, is_append)

      {:error, e} ->
        {:error, e}
    end
  end

  defp validate_variable_assignment(name, value, is_append) do
    cond do
      not Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, name) ->
        {:too_complex, "Invalid variable name (bash treats as command): #{name}",
         "variable_assignment"}

      name == "IFS" ->
        {:too_complex,
         "IFS assignment changes word-splitting — cannot model statically",
         "variable_assignment"}

      name == "PS4" ->
        validate_ps4_assignment(value, is_append)

      String.contains?(value, "~") ->
        {:too_complex,
         "Tilde in assignment value — bash may expand at assignment time",
         "variable_assignment"}

      true ->
        %{name: name, value: value, is_append: is_append}
    end
  end

  defp validate_ps4_assignment(value, is_append) do
    cond do
      is_append ->
        {:too_complex,
         "PS4 += cannot be statically verified — combine into a single PS4= assignment",
         "variable_assignment"}

      contains_any_placeholder(value) ->
        {:too_complex, "PS4 value derived from cmdsub/variable — runtime unknowable",
         "variable_assignment"}

      not Regex.match?(
        ~r/^[A-Za-z0-9 _+:.\/=\[\]-]*$/,
        Regex.replace(~r/\$\{[A-Za-z_][A-Za-z0-9_]*\}/, value, "")
      ) ->
        {:too_complex,
         "PS4 value outside safe charset — only ${VAR} refs and [A-Za-z0-9 _+:.=/[]-] allowed",
         "variable_assignment"}

      true ->
        %{name: "PS4", value: value, is_append: false}
    end
  end

  # ---------------------------------------------------------------------------
  # Private: resolve_simple_expansion
  # ---------------------------------------------------------------------------

  defp resolve_simple_expansion(%Node{} = node, var_scope, inside_string) do
    {var_name, is_special} =
      Enum.find_value(node.children, {nil, false}, fn c ->
        cond do
          c == nil -> nil
          c.type == "variable_name" -> {c.text, false}
          c.type == "special_variable_name" -> {c.text, true}
          true -> nil
        end
      end)

    if var_name == nil do
      too_complex(node)
    else
      case Map.get(var_scope, var_name) do
        nil ->
          # Not in scope — check safe env vars and special vars
          if inside_string do
            cond do
              var_name in @safe_env_vars ->
                @var_placeholder

              is_special and
                  (var_name in @special_var_names or Regex.match?(~r/^[0-9]+$/, var_name)) ->
                @var_placeholder

              true ->
                too_complex(node)
            end
          else
            too_complex(node)
          end

        tracked_value ->
          if contains_any_placeholder(tracked_value) do
            if not inside_string do
              too_complex(node)
            else
              @var_placeholder
            end
          else
            # Pure literal — return directly
            if not inside_string do
              cond do
                tracked_value == "" -> too_complex(node)
                Regex.match?(@bare_var_unsafe_re, tracked_value) -> too_complex(node)
                true -> tracked_value
              end
            else
              tracked_value
            end
          end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: apply_var_to_scope
  # ---------------------------------------------------------------------------

  defp apply_var_to_scope(var_scope, %{name: name, value: value, is_append: is_append}) do
    existing = Map.get(var_scope, name, "")
    combined = if is_append, do: existing <> value, else: value
    final = if contains_any_placeholder(combined), do: @var_placeholder, else: combined
    Map.put(var_scope, name, final)
  end

  # ---------------------------------------------------------------------------
  # Private: check_command_semantics
  # ---------------------------------------------------------------------------

  defp check_command_semantics(cmd) do
    # Strip safe wrapper commands
    a = strip_safe_wrappers(cmd.argv)

    case a do
      [] -> :ok
      [name | _rest] ->
        check_name_and_args(name, a, cmd)
    end
  end

  defp strip_safe_wrappers(argv) do
    case argv do
      ["time" | rest] -> strip_safe_wrappers(rest)
      ["nohup" | rest] -> strip_safe_wrappers(rest)
      ["timeout" | rest] -> strip_timeout_args(rest)
      ["nice" | rest] -> strip_nice_args(rest)
      ["env" | rest] -> strip_env_args(rest)
      ["stdbuf" | rest] -> strip_stdbuf_args(rest)
      _ -> argv
    end
  end

  defp strip_timeout_args(args) do
    case do_strip_timeout_flags(args, 0) do
      {:ok, i} ->
        case Enum.at(args, i) do
          nil -> args
          arg ->
            if Regex.match?(~r/^\d+(?:\.\d+)?[smhd]?$/, arg) do
              strip_safe_wrappers(Enum.drop(args, i + 1))
            else
              # Unrecognized duration — fail closed, return sentinel
              [:timeout_unanalyzable]
            end
        end

      {:error, _} ->
        [:timeout_unanalyzable]
    end
  end

  defp do_strip_timeout_flags(args, i) do
    arg = Enum.at(args, i)

    cond do
      arg == nil ->
        {:ok, i}

      arg in ["--foreground", "--preserve-status", "--verbose"] ->
        do_strip_timeout_flags(args, i + 1)

      Regex.match?(~r/^--(?:kill-after|signal)=[A-Za-z0-9_.+-]+$/, arg) ->
        do_strip_timeout_flags(args, i + 1)

      (arg == "--kill-after" or arg == "--signal") and
          Enum.at(args, i + 1) != nil and
          Regex.match?(~r/^[A-Za-z0-9_.+-]+$/, Enum.at(args, i + 1)) ->
        do_strip_timeout_flags(args, i + 2)

      String.starts_with?(arg, "--") ->
        {:error, "Unknown long flag: #{arg}"}

      arg == "-v" ->
        do_strip_timeout_flags(args, i + 1)

      (arg == "-k" or arg == "-s") and
          Enum.at(args, i + 1) != nil and
          Regex.match?(~r/^[A-Za-z0-9_.+-]+$/, Enum.at(args, i + 1)) ->
        do_strip_timeout_flags(args, i + 2)

      Regex.match?(~r/^-[ks][A-Za-z0-9_.+-]+$/, arg) ->
        do_strip_timeout_flags(args, i + 1)

      String.starts_with?(arg, "-") ->
        {:error, "Unknown flag: #{arg}"}

      true ->
        {:ok, i}
    end
  end

  defp strip_nice_args(args) do
    case args do
      ["-n", n | rest] when is_binary(n) ->
        if Regex.match?(~r/^-?\d+$/, n) do
          strip_safe_wrappers(rest)
        else
          if Regex.match?(~r/[$(`]/, n) do
            [:nice_unanalyzable]
          else
            strip_safe_wrappers(args)
          end
        end

      [n | rest] when is_binary(n) ->
        cond do
          Regex.match?(~r/^-\d+$/, n) ->
            strip_safe_wrappers(rest)

          Regex.match?(~r/[$(`]/, n) ->
            [:nice_unanalyzable]

          true ->
            strip_safe_wrappers(args)
        end

      _ ->
        args
    end
  end

  defp strip_env_args(args) do
    case do_strip_env_flags(args, 0) do
      {:ok, i} ->
        remaining = Enum.drop(args, i)
        if remaining == [], do: args, else: strip_safe_wrappers(remaining)

      {:error, _} ->
        [:env_unanalyzable]
    end
  end

  defp do_strip_env_flags(args, i) do
    arg = Enum.at(args, i)

    cond do
      arg == nil ->
        {:ok, i}

      String.contains?(arg, "=") and not String.starts_with?(arg, "-") ->
        do_strip_env_flags(args, i + 1)

      arg in ["-i", "-0", "-v"] ->
        do_strip_env_flags(args, i + 1)

      arg == "-u" and Enum.at(args, i + 1) != nil ->
        do_strip_env_flags(args, i + 2)

      String.starts_with?(arg, "-") ->
        {:error, "Unsafe env flag: #{arg}"}

      true ->
        {:ok, i}
    end
  end

  defp strip_stdbuf_args(args) do
    case do_strip_stdbuf_flags(args, 0) do
      {:ok, i} when i > 0 ->
        strip_safe_wrappers(Enum.drop(args, i))

      {:ok, _} ->
        args

      {:error, _} ->
        [:stdbuf_unanalyzable]
    end
  end

  defp do_strip_stdbuf_flags(args, i) do
    arg = Enum.at(args, i)

    cond do
      arg == nil ->
        {:ok, i}

      Regex.match?(@stdbuf_short_sep_re, arg) and Enum.at(args, i + 1) != nil ->
        do_strip_stdbuf_flags(args, i + 2)

      Regex.match?(@stdbuf_short_fused_re, arg) ->
        do_strip_stdbuf_flags(args, i + 1)

      Regex.match?(@stdbuf_long_re, arg) ->
        do_strip_stdbuf_flags(args, i + 1)

      String.starts_with?(arg, "-") ->
        {:error, "Unknown stdbuf flag: #{arg}"}

      true ->
        {:ok, i}
    end
  end

  defp check_name_and_args(name, _a, _cmd)
       when name in [:timeout_unanalyzable, :nice_unanalyzable,
                     :env_unanalyzable, :stdbuf_unanalyzable] do
    {:error, "Wrapper command argument cannot be statically analyzed"}
  end

  defp check_name_and_args("", _a, _cmd) do
    {:error, "Empty command name — argv[0] may not reflect what bash runs"}
  end

  defp check_name_and_args(name, a, cmd) when is_binary(name) do
    cond do
      String.contains?(name, @cmdsub_placeholder) or String.contains?(name, @var_placeholder) ->
        {:error, "Command name is runtime-determined (placeholder argv[0])"}

      String.starts_with?(name, "-") or String.starts_with?(name, "|") or
          String.starts_with?(name, "&") ->
        {:error, "Command appears to be an incomplete fragment"}

      true ->
        do_check_name_and_args(name, a, cmd)
    end
  end

  defp check_name_and_args(_name, _a, _cmd), do: :ok

  defp do_check_name_and_args(name, a, cmd) do
    with :ok <- check_subscript_eval_flags(name, a),
         :ok <- check_test_arith_cmp(name, a),
         :ok <- check_bare_subscript_names(name, a),
         :ok <- check_shell_keywords(name),
         :ok <- check_newline_hash(cmd),
         :ok <- check_jq(name, a),
         :ok <- check_zsh_builtins(name),
         :ok <- check_eval_like(name, a),
         :ok <- check_proc_environ(cmd) do
      :ok
    end
  end

  defp check_subscript_eval_flags(name, a) do
    case Map.get(@subscript_eval_flags, name) do
      nil ->
        :ok

      danger_flags ->
        result =
          Enum.reduce_while(
            Enum.with_index(a, 0),
            :ok,
            fn {arg, i}, _acc ->
              # Separate form: -v then NAME
              if arg in danger_flags and
                   (Enum.at(a, i + 1) || "") |> String.contains?("[") do
                {:halt,
                 {:error,
                  "'#{name} #{arg}' operand contains array subscript — bash evaluates $(cmd) in subscripts"}}
              else
                # Combined short flags
                combined_issue =
                  if String.length(arg) > 2 and String.starts_with?(arg, "-") and
                       String.at(arg, 1) != "-" and not String.contains?(arg, "[") do
                    Enum.find_value(danger_flags, nil, fn flag ->
                      if String.length(flag) == 2 and String.contains?(arg, String.at(flag, 1)) do
                        next = Enum.at(a, i + 1) || ""

                        if String.contains?(next, "[") do
                          "'#{name} #{flag}' (combined in '#{arg}') operand contains array subscript"
                        end
                      end
                    end)
                  end

                if combined_issue do
                  {:halt, {:error, combined_issue}}
                else
                  # Fused form: -vNAME
                  fused_issue =
                    Enum.find_value(danger_flags, nil, fn flag ->
                      if String.length(flag) == 2 and String.starts_with?(arg, flag) and
                           String.length(arg) > 2 and String.contains?(arg, "[") do
                        "'#{name} #{flag}' (fused) operand contains array subscript"
                      end
                    end)

                  if fused_issue do
                    {:halt, {:error, fused_issue}}
                  else
                    {:cont, :ok}
                  end
                end
              end
            end
          )

        result
    end
  end

  defp check_test_arith_cmp(name, a) when name == "[[" do
    result =
      a
      |> Enum.with_index()
      |> Enum.drop(2)
      |> Enum.reduce_while(:ok, fn {arg, i}, _acc ->
        if arg in @test_arith_cmp_ops do
          prev = Enum.at(a, i - 1) || ""
          next = Enum.at(a, i + 1) || ""

          if String.contains?(prev, "[") or String.contains?(next, "[") do
            {:halt,
             {:error,
              "'[[ ... #{arg} ... ]]' operand contains array subscript — bash arithmetically evaluates $(cmd) in subscripts"}}
          else
            {:cont, :ok}
          end
        else
          {:cont, :ok}
        end
      end)

    result
  end

  defp check_test_arith_cmp(_name, _a), do: :ok

  defp check_bare_subscript_names(name, a) when name in @bare_subscript_name_builtins do
    {result, _} =
      Enum.reduce_while(
        Enum.drop(a, 1),
        {:ok, false},
        fn arg, {_acc, skip_next} ->
          if skip_next do
            {:cont, {:ok, false}}
          else
            if String.starts_with?(arg, "-") do
              new_skip =
                if name == "read" do
                  if arg in @read_data_flags do
                    true
                  else
                    if String.length(arg) > 2 and String.at(arg, 1) != "-" do
                      # Combined short flags — check if last char is a data flag
                      arg_chars =
                        String.slice(arg, 1, String.length(arg) - 1) |> String.graphemes()

                      Enum.reduce_while(arg_chars, false, fn c, _acc ->
                        if "-#{c}" in @read_data_flags do
                          {:cont, true}
                        else
                          {:cont, false}
                        end
                      end)
                    else
                      false
                    end
                  end
                else
                  false
                end

              {:cont, {:ok, new_skip}}
            else
              if String.contains?(arg, "[") do
                {:halt,
                 {:error,
                  "'#{name}' positional NAME '#{arg}' contains array subscript — bash evaluates $(cmd) in subscripts"}}
              else
                {:cont, {:ok, false}}
              end
            end
          end
        end
      )

    result
  end

  defp check_bare_subscript_names(_name, _a), do: :ok

  defp check_shell_keywords(name) do
    shell_kws = RawParser.shell_keywords()

    if MapSet.member?(shell_kws, name) do
      {:error, "Shell keyword '#{name}' as command name — tree-sitter mis-parse"}
    else
      :ok
    end
  end

  defp check_newline_hash(cmd) do
    argv_issue =
      Enum.find_value(cmd.argv, nil, fn arg ->
        if String.contains?(arg, "\n") and Regex.match?(@newline_hash_re, arg) do
          "Newline followed by # inside a quoted argument can hide arguments from path validation"
        end
      end)

    env_issue =
      unless argv_issue do
        Enum.find_value(cmd.env_vars, nil, fn ev ->
          if String.contains?(ev.value, "\n") and Regex.match?(@newline_hash_re, ev.value) do
            "Newline followed by # inside an env var value can hide arguments from path validation"
          end
        end)
      end

    redirect_issue =
      unless argv_issue or env_issue do
        Enum.find_value(cmd.redirects, nil, fn r ->
          if String.contains?(r.target, "\n") and Regex.match?(@newline_hash_re, r.target) do
            "Newline followed by # inside a redirect target can hide arguments from path validation"
          end
        end)
      end

    issue = argv_issue || env_issue || redirect_issue

    if issue, do: {:error, issue}, else: :ok
  end

  defp check_jq("jq", a) do
    system_issue =
      Enum.find_value(a, nil, fn arg ->
        if Regex.match?(~r/\bsystem\s*\(/, arg) do
          "jq command contains system() function which executes arbitrary commands"
        end
      end)

    file_issue =
      unless system_issue do
        file_flag_re = ~r/^(?:-[fL](?:$|[^A-Za-z])|--(?:from-file|rawfile|slurpfile|library-path)(?:$|=))/

        if Enum.any?(a, &Regex.match?(file_flag_re, &1)) do
          "jq command contains dangerous flags that could execute code or read arbitrary files"
        end
      end

    issue = system_issue || file_issue
    if issue, do: {:error, issue}, else: :ok
  end

  defp check_jq(_name, _a), do: :ok

  defp check_zsh_builtins(name) do
    if name in @zsh_dangerous_builtins do
      {:error, "Zsh builtin '#{name}' can bypass security checks"}
    else
      :ok
    end
  end

  defp check_eval_like(name, a) do
    if name in @eval_like_builtins do
      cond do
        name == "command" and (Enum.at(a, 1) == "-v" or Enum.at(a, 1) == "-V") ->
          :ok

        name == "fc" and
            not Enum.any?(Enum.drop(a, 1), &Regex.match?(~r/^-[^-]*[es]/, &1)) ->
          :ok

        name == "compgen" and
            not Enum.any?(Enum.drop(a, 1), &Regex.match?(~r/^-[^-]*[CFW]/, &1)) ->
          :ok

        true ->
          {:error, "'#{name}' evaluates arguments as shell code"}
      end
    else
      :ok
    end
  end

  defp check_proc_environ(cmd) do
    argv_issue =
      Enum.find_value(cmd.argv, nil, fn arg ->
        if String.contains?(arg, "/proc/") and Regex.match?(@proc_environ_re, arg) do
          "Accesses /proc/*/environ which may expose secrets"
        end
      end)

    redirect_issue =
      unless argv_issue do
        Enum.find_value(cmd.redirects, nil, fn r ->
          if String.contains?(r.target, "/proc/") and Regex.match?(@proc_environ_re, r.target) do
            "Accesses /proc/*/environ which may expose secrets"
          end
        end)
      end

    issue = argv_issue || redirect_issue
    if issue, do: {:error, issue}, else: :ok
  end

  # ---------------------------------------------------------------------------
  # Private: helpers
  # ---------------------------------------------------------------------------

  defp track_read_vars(new_commands, var_scope, _before_count, _node_type) do
    # Track variables assigned by `read` in condition position
    result =
      Enum.reduce_while(new_commands, {:ok, var_scope}, fn cmd, {:ok, sc} ->
        if cmd.argv != [] and hd(cmd.argv) == "read" do
          new_sc =
            Enum.reduce_while(tl(cmd.argv), {:ok, sc}, fn arg, {:ok, inner_sc} ->
              if not String.starts_with?(arg, "-") and
                   Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, arg) do
                existing = Map.get(inner_sc, arg)

                if existing != nil and not contains_any_placeholder(existing) do
                  {:halt, {:error, "read #{arg} in condition may overwrite tracked literal"}}
                else
                  {:cont, {:ok, Map.put(inner_sc, arg, @var_placeholder)}}
                end
              else
                {:cont, {:ok, inner_sc}}
              end
            end)

          case new_sc do
            {:ok, updated} -> {:cont, {:ok, updated}}
            {:error, _} = err -> {:halt, err}
          end
        else
          {:cont, {:ok, sc}}
        end
      end)

    case result do
      {:ok, sc} -> {:ok, sc}
      {:error, reason} -> {:error, {:too_complex, reason, "if_statement"}}
    end
  end

  defp too_complex(%Node{type: type}) do
    reason =
      cond do
        type == "ERROR" -> "Parse error"
        type in @dangerous_types -> "Contains #{type}"
        true -> "Unhandled node type: #{type}"
      end

    {:too_complex, reason, type}
  end

  defp strip_raw_string(text) do
    String.slice(text, 1, String.length(text) - 2)
  end

  defp contains_any_placeholder(value) do
    String.contains?(value, @cmdsub_placeholder) or String.contains?(value, @var_placeholder)
  end

  defp mask_braces_in_quoted_contexts(cmd) do
    if not String.contains?(cmd, "{") do
      cmd
    else
      do_mask_braces(cmd, 0, false, false, [])
    end
  end

  defp do_mask_braces(cmd, i, in_single, in_double, acc) do
    if i >= String.length(cmd) do
      IO.iodata_to_binary(Enum.reverse(acc))
    else
      c = String.at(cmd, i)

      cond do
        in_single ->
          if c == "'" do
            do_mask_braces(cmd, i + 1, false, in_double, [c | acc])
          else
            do_mask_braces(cmd, i + 1, in_single, in_double, [
              (if c == "{", do: " ", else: c) | acc
            ])
          end

        in_double ->
          next = String.at(cmd, i + 1)

          if c == "\\" and (next == "\"" or next == "\\") do
            do_mask_braces(cmd, i + 2, in_single, in_double, [next, c | acc])
          else
            if c == "\"" do
              do_mask_braces(cmd, i + 1, in_single, false, [c | acc])
            else
              do_mask_braces(cmd, i + 1, in_single, in_double, [
                (if c == "{", do: " ", else: c) | acc
              ])
            end
          end

        true ->
          next = String.at(cmd, i + 1)

          if c == "\\" and next != nil do
            do_mask_braces(cmd, i + 2, in_single, in_double, [next, c | acc])
          else
            if c == "'" do
              do_mask_braces(cmd, i + 1, true, in_double, [c | acc])
            else
              if c == "\"" do
                do_mask_braces(cmd, i + 1, in_single, true, [c | acc])
              else
                do_mask_braces(cmd, i + 1, in_single, in_double, [c | acc])
              end
            end
          end
      end
    end
  end

  defp shell_escape(arg) do
    if arg == "" or Regex.match?(~r/["'\\ \t\n$`;|&<>(){}*?[\]~#]/, arg) do
      "'#{String.replace(arg, "'", "'\\''")}'"
    else
      arg
    end
  end
end
