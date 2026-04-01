defmodule ClaudeCode.Utils.Shell.ReadOnlyCommandValidation do
  @moduledoc """
  Shared command validation maps and flag validation utilities for shell tools.

  Ported from `src/utils/shell/readOnlyCommandValidation.ts`.

  Exports:
  * `@git_read_only_commands` — complete map of git subcommands with safe flags
  * `@gh_read_only_commands` — ant-only gh CLI commands (network-dependent)
  * `@docker_read_only_commands` — docker inspect/logs read-only commands
  * `@ripgrep_read_only_commands` — rg (ripgrep) read-only search
  * `@pyright_read_only_commands` — pyright static type checker
  * `@external_readonly_commands` — cross-shell read-only commands (bash + PowerShell)
  * `validate_flags/3` — flag-walking loop for command validation
  * `validate_flag_argument/2` — validate a single flag argument value
  * `contains_vulnerable_unc_path/1` — UNC path detection (Windows only)

  ## Security

  This module is security-critical. The flag validation logic faithfully ports
  the TypeScript parser-differential protections:

  * `--flag=` (empty inline value) must NOT consume the next token
  * Bundled short flags (`-rI`) must ALL be `none`-type; arg-taking flags in
    a bundle are rejected
  * xargs special handling: stop at target command
  * `respectsDoubleDash: false` (pyright) keeps validating after `--`
  * git numeric shorthand (`-5` = `-n 5`)
  * grep/rg attached numeric (`-A20` = `-A 20`)
  * `--sort` for git allows `-` prefix (reverse sort)
  """

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type flag_arg_type :: :none | :number | :string | :char | :braces | :eof

  @type external_command_config :: %{
          required(:safe_flags) => %{String.t() => flag_arg_type()},
          optional(:additional_command_is_dangerous_callback) =>
            (String.t(), [String.t()] -> boolean()),
          optional(:respects_double_dash) => boolean()
        }

  # ---------------------------------------------------------------------------
  # Shared git flag groups
  # ---------------------------------------------------------------------------

  @git_ref_selection_flags %{
    "--all" => :none,
    "--branches" => :none,
    "--tags" => :none,
    "--remotes" => :none
  }

  @git_date_filter_flags %{
    "--since" => :string,
    "--after" => :string,
    "--until" => :string,
    "--before" => :string
  }

  @git_log_display_flags %{
    "--oneline" => :none,
    "--graph" => :none,
    "--decorate" => :none,
    "--no-decorate" => :none,
    "--date" => :string,
    "--relative-date" => :none
  }

  @git_count_flags %{
    "--max-count" => :number,
    "-n" => :number
  }

  @git_stat_flags %{
    "--stat" => :none,
    "--numstat" => :none,
    "--shortstat" => :none,
    "--name-only" => :none,
    "--name-status" => :none
  }

  @git_color_flags %{
    "--color" => :none,
    "--no-color" => :none
  }

  @git_patch_flags %{
    "--patch" => :none,
    "-p" => :none,
    "--no-patch" => :none,
    "--no-ext-diff" => :none,
    "-s" => :none
  }

  @git_author_filter_flags %{
    "--author" => :string,
    "--committer" => :string,
    "--grep" => :string
  }

  # ---------------------------------------------------------------------------
  # GIT_READ_ONLY_COMMANDS
  # ---------------------------------------------------------------------------

  # ---------------------------------------------------------------------------
  # Private: git tag/branch callbacks
  # ---------------------------------------------------------------------------

  @doc false
  def git_tag_is_dangerous(_raw, args) do
    flags_with_args = MapSet.new(["--contains", "--no-contains", "--merged", "--no-merged",
                                   "--points-at", "--sort", "--format", "-n"])
    do_git_tag_loop(args, 0, false, false, flags_with_args)
  end

  defp do_git_tag_loop(args, i, seen_list, seen_dash_dash, flags_with_args) do
    case Enum.at(args, i) do
      nil ->
        false

      "" ->
        do_git_tag_loop(args, i + 1, seen_list, seen_dash_dash, flags_with_args)

      "--" when not seen_dash_dash ->
        do_git_tag_loop(args, i + 1, seen_list, true, flags_with_args)

      token ->
        if not seen_dash_dash and String.starts_with?(token, "-") do
          new_seen_list =
            seen_list or token == "--list" or token == "-l" or
              (String.length(token) > 2 and not String.starts_with?(token, "--") and
                 not String.contains?(token, "=") and
                 String.contains?(String.slice(token, 1, 100), "l"))

          next_i =
            if String.contains?(token, "=") do
              i + 1
            else
              if MapSet.member?(flags_with_args, token), do: i + 2, else: i + 1
            end

          do_git_tag_loop(args, next_i, new_seen_list, seen_dash_dash, flags_with_args)
        else
          if not seen_list, do: true, else: do_git_tag_loop(args, i + 1, seen_list, seen_dash_dash, flags_with_args)
        end
    end
  end

  @doc false
  def git_branch_is_dangerous(_raw, args) do
    flags_with_args = MapSet.new(["--contains", "--no-contains", "--points-at", "--sort"])
    flags_with_optional_args = MapSet.new(["--merged", "--no-merged"])
    do_git_branch_loop(args, 0, "", false, false, flags_with_args, flags_with_optional_args)
  end

  defp do_git_branch_loop(args, i, last_flag, seen_list, seen_dash_dash, flags_with_args, flags_with_optional_args) do
    case Enum.at(args, i) do
      nil ->
        false

      "" ->
        do_git_branch_loop(args, i + 1, last_flag, seen_list, seen_dash_dash, flags_with_args, flags_with_optional_args)

      "--" when not seen_dash_dash ->
        do_git_branch_loop(args, i + 1, "", seen_list, true, flags_with_args, flags_with_optional_args)

      token ->
        if not seen_dash_dash and String.starts_with?(token, "-") do
          new_seen_list =
            seen_list or token == "--list" or token == "-l" or
              (String.length(token) > 2 and not String.starts_with?(token, "--") and
                 not String.contains?(token, "=") and
                 String.contains?(String.slice(token, 1, 100), "l"))

          {new_last_flag, next_i} =
            cond do
              String.contains?(token, "=") -> {String.split(token, "=") |> List.first() || "", i + 1}
              MapSet.member?(flags_with_args, token) -> {token, i + 2}
              true -> {token, i + 1}
            end

          do_git_branch_loop(args, next_i, new_last_flag, new_seen_list, seen_dash_dash,
            flags_with_args, flags_with_optional_args)
        else
          last_flag_optional = MapSet.member?(flags_with_optional_args, last_flag)
          if not seen_list and not last_flag_optional do
            true
          else
            do_git_branch_loop(args, i + 1, last_flag, seen_list, seen_dash_dash,
              flags_with_args, flags_with_optional_args)
          end
        end
    end
  end

  defp git_read_only_commands_map do
    %{
    "git diff" => %{
      safe_flags:
        Map.merge(@git_stat_flags, Map.merge(@git_color_flags, %{
          "--dirstat" => :none,
          "--summary" => :none,
          "--patch-with-stat" => :none,
          "--word-diff" => :none,
          "--word-diff-regex" => :string,
          "--color-words" => :none,
          "--no-renames" => :none,
          "--no-ext-diff" => :none,
          "--check" => :none,
          "--ws-error-highlight" => :string,
          "--full-index" => :none,
          "--binary" => :none,
          "--abbrev" => :number,
          "--break-rewrites" => :none,
          "--find-renames" => :none,
          "--find-copies" => :none,
          "--find-copies-harder" => :none,
          "--irreversible-delete" => :none,
          "--diff-algorithm" => :string,
          "--histogram" => :none,
          "--patience" => :none,
          "--minimal" => :none,
          "--ignore-space-at-eol" => :none,
          "--ignore-space-change" => :none,
          "--ignore-all-space" => :none,
          "--ignore-blank-lines" => :none,
          "--inter-hunk-context" => :number,
          "--function-context" => :none,
          "--exit-code" => :none,
          "--quiet" => :none,
          "--cached" => :none,
          "--staged" => :none,
          "--pickaxe-regex" => :none,
          "--pickaxe-all" => :none,
          "--no-index" => :none,
          "--relative" => :string,
          "--diff-filter" => :string,
          "-p" => :none,
          "-u" => :none,
          "-s" => :none,
          "-M" => :none,
          "-C" => :none,
          "-B" => :none,
          "-D" => :none,
          "-l" => :none,
          "-S" => :string,
          "-G" => :string,
          "-O" => :string,
          "-R" => :none
        }))
    },
    "git log" => %{
      safe_flags:
        @git_log_display_flags
        |> Map.merge(@git_ref_selection_flags)
        |> Map.merge(@git_date_filter_flags)
        |> Map.merge(@git_count_flags)
        |> Map.merge(@git_stat_flags)
        |> Map.merge(@git_color_flags)
        |> Map.merge(@git_patch_flags)
        |> Map.merge(@git_author_filter_flags)
        |> Map.merge(%{
          "--abbrev-commit" => :none,
          "--full-history" => :none,
          "--dense" => :none,
          "--sparse" => :none,
          "--simplify-merges" => :none,
          "--ancestry-path" => :none,
          "--source" => :none,
          "--first-parent" => :none,
          "--merges" => :none,
          "--no-merges" => :none,
          "--reverse" => :none,
          "--walk-reflogs" => :none,
          "--skip" => :number,
          "--max-age" => :number,
          "--min-age" => :number,
          "--no-min-parents" => :none,
          "--no-max-parents" => :none,
          "--follow" => :none,
          "--no-walk" => :none,
          "--left-right" => :none,
          "--cherry-mark" => :none,
          "--cherry-pick" => :none,
          "--boundary" => :none,
          "--topo-order" => :none,
          "--date-order" => :none,
          "--author-date-order" => :none,
          "--pretty" => :string,
          "--format" => :string,
          "--diff-filter" => :string,
          "-S" => :string,
          "-G" => :string,
          "--pickaxe-regex" => :none,
          "--pickaxe-all" => :none
        })
    },
    "git show" => %{
      safe_flags:
        @git_log_display_flags
        |> Map.merge(@git_stat_flags)
        |> Map.merge(@git_color_flags)
        |> Map.merge(@git_patch_flags)
        |> Map.merge(%{
          "--abbrev-commit" => :none,
          "--word-diff" => :none,
          "--word-diff-regex" => :string,
          "--color-words" => :none,
          "--pretty" => :string,
          "--format" => :string,
          "--first-parent" => :none,
          "--raw" => :none,
          "--diff-filter" => :string,
          "-m" => :none,
          "--quiet" => :none
        })
    },
    "git shortlog" => %{
      safe_flags:
        @git_ref_selection_flags
        |> Map.merge(@git_date_filter_flags)
        |> Map.merge(%{
          "-s" => :none,
          "--summary" => :none,
          "-n" => :none,
          "--numbered" => :none,
          "-e" => :none,
          "--email" => :none,
          "-c" => :none,
          "--committer" => :none,
          "--group" => :string,
          "--format" => :string,
          "--no-merges" => :none,
          "--author" => :string
        })
    },
    "git reflog" => %{
      safe_flags:
        @git_log_display_flags
        |> Map.merge(@git_ref_selection_flags)
        |> Map.merge(@git_date_filter_flags)
        |> Map.merge(@git_count_flags)
        |> Map.merge(@git_author_filter_flags),
      additional_command_is_dangerous_callback: fn _raw_command, args ->
        # Block `git reflog expire` / `git reflog delete` / `git reflog exists`
        dangerous = MapSet.new(["expire", "delete", "exists"])
        Enum.reduce_while(args, false, fn token, _acc ->
          if is_nil(token) or String.starts_with?(token, "-") do
            {:cont, false}
          else
            if MapSet.member?(dangerous, token), do: {:halt, true}, else: {:halt, false}
          end
        end)
      end
    },
    "git stash list" => %{
      safe_flags:
        @git_log_display_flags
        |> Map.merge(@git_ref_selection_flags)
        |> Map.merge(@git_count_flags)
    },
    "git ls-remote" => %{
      safe_flags: %{
        "--branches" => :none,
        "-b" => :none,
        "--tags" => :none,
        "-t" => :none,
        "--heads" => :none,
        "-h" => :none,
        "--refs" => :none,
        "--quiet" => :none,
        "-q" => :none,
        "--exit-code" => :none,
        "--get-url" => :none,
        "--symref" => :none,
        "--sort" => :string
        # NOTE: --server-option and -o INTENTIONALLY EXCLUDED (network write)
      }
    },
    "git status" => %{
      safe_flags: %{
        "--short" => :none,
        "-s" => :none,
        "--branch" => :none,
        "-b" => :none,
        "--porcelain" => :none,
        "--long" => :none,
        "--verbose" => :none,
        "-v" => :none,
        "--untracked-files" => :string,
        "-u" => :string,
        "--ignored" => :none,
        "--ignore-submodules" => :string,
        "--column" => :none,
        "--no-column" => :none,
        "--ahead-behind" => :none,
        "--no-ahead-behind" => :none,
        "--renames" => :none,
        "--no-renames" => :none,
        "--find-renames" => :string,
        "-M" => :string
      }
    },
    "git blame" => %{
      safe_flags:
        @git_color_flags
        |> Map.merge(%{
          "-L" => :string,
          "--porcelain" => :none,
          "-p" => :none,
          "--line-porcelain" => :none,
          "--incremental" => :none,
          "--root" => :none,
          "--show-stats" => :none,
          "--show-name" => :none,
          "--show-number" => :none,
          "-n" => :none,
          "--show-email" => :none,
          "-e" => :none,
          "-f" => :none,
          "--date" => :string,
          "-w" => :none,
          "--ignore-rev" => :string,
          "--ignore-revs-file" => :string,
          "-M" => :none,
          "-C" => :none,
          "--score-debug" => :none,
          "--abbrev" => :number,
          "-s" => :none,
          "-l" => :none,
          "-t" => :none
        })
    },
    "git ls-files" => %{
      safe_flags: %{
        "--cached" => :none,
        "-c" => :none,
        "--deleted" => :none,
        "-d" => :none,
        "--modified" => :none,
        "-m" => :none,
        "--others" => :none,
        "-o" => :none,
        "--ignored" => :none,
        "-i" => :none,
        "--stage" => :none,
        "-s" => :none,
        "--killed" => :none,
        "-k" => :none,
        "--unmerged" => :none,
        "-u" => :none,
        "--directory" => :none,
        "--no-empty-directory" => :none,
        "--eol" => :none,
        "--full-name" => :none,
        "--abbrev" => :number,
        "--debug" => :none,
        "-z" => :none,
        "-t" => :none,
        "-v" => :none,
        "-f" => :none,
        "--exclude" => :string,
        "-x" => :string,
        "--exclude-from" => :string,
        "-X" => :string,
        "--exclude-per-directory" => :string,
        "--exclude-standard" => :none,
        "--error-unmatch" => :none,
        "--recurse-submodules" => :none
      }
    },
    "git config --get" => %{
      safe_flags: %{
        "--local" => :none,
        "--global" => :none,
        "--system" => :none,
        "--worktree" => :none,
        "--default" => :string,
        "--type" => :string,
        "--bool" => :none,
        "--int" => :none,
        "--bool-or-int" => :none,
        "--path" => :none,
        "--expiry-date" => :none,
        "-z" => :none,
        "--null" => :none,
        "--name-only" => :none,
        "--show-origin" => :none,
        "--show-scope" => :none
      }
    },
    # NOTE: 'git remote show' must come BEFORE 'git remote'
    "git remote show" => %{
      safe_flags: %{"-n" => :none},
      additional_command_is_dangerous_callback: fn _raw, args ->
        positional = Enum.filter(args, fn a -> a != "-n" end)
        if length(positional) != 1 do
          true
        else
          not Regex.match?(~r/^[a-zA-Z0-9_-]+$/, List.first(positional))
        end
      end
    },
    "git remote" => %{
      safe_flags: %{"-v" => :none, "--verbose" => :none},
      additional_command_is_dangerous_callback: fn _raw, args ->
        Enum.any?(args, fn a -> a != "-v" and a != "--verbose" end)
      end
    },
    "git merge-base" => %{
      safe_flags: %{
        "--is-ancestor" => :none,
        "--fork-point" => :none,
        "--octopus" => :none,
        "--independent" => :none,
        "--all" => :none
      }
    },
    "git rev-parse" => %{
      safe_flags: %{
        "--verify" => :none,
        "--short" => :string,
        "--abbrev-ref" => :none,
        "--symbolic" => :none,
        "--symbolic-full-name" => :none,
        "--show-toplevel" => :none,
        "--show-cdup" => :none,
        "--show-prefix" => :none,
        "--git-dir" => :none,
        "--git-common-dir" => :none,
        "--absolute-git-dir" => :none,
        "--show-superproject-working-tree" => :none,
        "--is-inside-work-tree" => :none,
        "--is-inside-git-dir" => :none,
        "--is-bare-repository" => :none,
        "--is-shallow-repository" => :none,
        "--is-shallow-update" => :none,
        "--path-prefix" => :none
      }
    },
    "git rev-list" => %{
      safe_flags:
        @git_ref_selection_flags
        |> Map.merge(@git_date_filter_flags)
        |> Map.merge(@git_count_flags)
        |> Map.merge(@git_author_filter_flags)
        |> Map.merge(%{
          "--count" => :none,
          "--reverse" => :none,
          "--first-parent" => :none,
          "--ancestry-path" => :none,
          "--merges" => :none,
          "--no-merges" => :none,
          "--min-parents" => :number,
          "--max-parents" => :number,
          "--no-min-parents" => :none,
          "--no-max-parents" => :none,
          "--skip" => :number,
          "--max-age" => :number,
          "--min-age" => :number,
          "--walk-reflogs" => :none,
          "--oneline" => :none,
          "--abbrev-commit" => :none,
          "--pretty" => :string,
          "--format" => :string,
          "--abbrev" => :number,
          "--full-history" => :none,
          "--dense" => :none,
          "--sparse" => :none,
          "--source" => :none,
          "--graph" => :none
        })
    },
    "git describe" => %{
      safe_flags: %{
        "--tags" => :none,
        "--match" => :string,
        "--exclude" => :string,
        "--long" => :none,
        "--abbrev" => :number,
        "--always" => :none,
        "--contains" => :none,
        "--first-match" => :none,
        "--exact-match" => :none,
        "--candidates" => :number,
        "--dirty" => :none,
        "--broken" => :none
      }
    },
    "git cat-file" => %{
      safe_flags: %{
        "-t" => :none,
        "-s" => :none,
        "-p" => :none,
        "-e" => :none,
        "--batch-check" => :none,
        "--allow-undetermined-type" => :none
      }
    },
    "git for-each-ref" => %{
      safe_flags: %{
        "--format" => :string,
        "--sort" => :string,
        "--count" => :number,
        "--contains" => :string,
        "--no-contains" => :string,
        "--merged" => :string,
        "--no-merged" => :string,
        "--points-at" => :string
      }
    },
    "git grep" => %{
      safe_flags: %{
        "-e" => :string,
        "-E" => :none,
        "--extended-regexp" => :none,
        "-G" => :none,
        "--basic-regexp" => :none,
        "-F" => :none,
        "--fixed-strings" => :none,
        "-P" => :none,
        "--perl-regexp" => :none,
        "-i" => :none,
        "--ignore-case" => :none,
        "-v" => :none,
        "--invert-match" => :none,
        "-w" => :none,
        "--word-regexp" => :none,
        "-n" => :none,
        "--line-number" => :none,
        "-c" => :none,
        "--count" => :none,
        "-l" => :none,
        "--files-with-matches" => :none,
        "-L" => :none,
        "--files-without-match" => :none,
        "-h" => :none,
        "-H" => :none,
        "--heading" => :none,
        "--break" => :none,
        "--full-name" => :none,
        "--color" => :none,
        "--no-color" => :none,
        "-o" => :none,
        "--only-matching" => :none,
        "-A" => :number,
        "--after-context" => :number,
        "-B" => :number,
        "--before-context" => :number,
        "-C" => :number,
        "--context" => :number,
        "--and" => :none,
        "--or" => :none,
        "--not" => :none,
        "--max-depth" => :number,
        "--untracked" => :none,
        "--no-index" => :none,
        "--recurse-submodules" => :none,
        "--cached" => :none,
        "--threads" => :number,
        "-q" => :none,
        "--quiet" => :none
      }
    },
    "git stash show" => %{
      safe_flags:
        @git_stat_flags
        |> Map.merge(@git_color_flags)
        |> Map.merge(@git_patch_flags)
        |> Map.merge(%{
          "--word-diff" => :none,
          "--word-diff-regex" => :string,
          "--diff-filter" => :string,
          "--abbrev" => :number
        })
    },
    "git worktree list" => %{
      safe_flags: %{
        "--porcelain" => :none,
        "-v" => :none,
        "--verbose" => :none,
        "--expire" => :string
      }
    },
    "git tag" => %{
      safe_flags: %{
        "-l" => :none,
        "--list" => :none,
        "-n" => :number,
        "--contains" => :string,
        "--no-contains" => :string,
        "--merged" => :string,
        "--no-merged" => :string,
        "--sort" => :string,
        "--format" => :string,
        "--points-at" => :string,
        "--column" => :none,
        "--no-column" => :none,
        "-i" => :none,
        "--ignore-case" => :none
      },
      additional_command_is_dangerous_callback: :git_tag_is_dangerous
    },
    "git branch" => %{
      safe_flags: %{
        "-l" => :none,
        "--list" => :none,
        "-a" => :none,
        "--all" => :none,
        "-r" => :none,
        "--remotes" => :none,
        "-v" => :none,
        "-vv" => :none,
        "--verbose" => :none,
        "--color" => :none,
        "--no-color" => :none,
        "--column" => :none,
        "--no-column" => :none,
        "--abbrev" => :number,
        "--no-abbrev" => :none,
        "--contains" => :string,
        "--no-contains" => :string,
        "--merged" => :none,
        "--no-merged" => :none,
        "--points-at" => :string,
        "--sort" => :string,
        "--show-current" => :none,
        "-i" => :none,
        "--ignore-case" => :none
      },
      additional_command_is_dangerous_callback: :git_branch_is_dangerous
    }
  }
  end

  # ---------------------------------------------------------------------------
  # gh callbacks
  # ---------------------------------------------------------------------------

  defp gh_is_dangerous_callback(_raw_command, args) do
    Enum.any?(args, fn token ->
      if is_nil(token), do: false, else: check_gh_token(token)
    end)
  end

  defp check_gh_token(token) do
    value =
      if String.starts_with?(token, "-") do
        case :binary.match(token, "=") do
          :nomatch -> nil
          {idx, _len} ->
            val = binary_part(token, idx + 1, byte_size(token) - idx - 1)
            if val == "", do: nil, else: val
        end
      else
        token
      end

    case value do
      nil -> false
      v ->
        not (not String.contains?(v, "/") and not String.contains?(v, "://") and
               not String.contains?(v, "@")) and
          check_dangerous_value(v)
    end
  end

  defp check_dangerous_value(value) do
    cond do
      String.contains?(value, "://") -> true
      String.contains?(value, "@") -> true
      true ->
        # Count slashes — 2+ means HOST/OWNER/REPO (3+ segments)
        slash_count = value |> String.graphemes() |> Enum.count(fn c -> c == "/" end)
        slash_count >= 2
    end
  end

  # ---------------------------------------------------------------------------
  # GH_READ_ONLY_COMMANDS
  # ---------------------------------------------------------------------------

  defp gh_read_only_commands_map do
    %{
    "gh pr view" => %{
      safe_flags: %{"--json" => :string, "--comments" => :none, "--repo" => :string, "-R" => :string},
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh pr list" => %{
      safe_flags: %{
        "--state" => :string, "-s" => :string, "--author" => :string, "--assignee" => :string,
        "--label" => :string, "--limit" => :number, "-L" => :number, "--base" => :string,
        "--head" => :string, "--search" => :string, "--json" => :string, "--draft" => :none,
        "--app" => :string, "--repo" => :string, "-R" => :string
      },
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh pr diff" => %{
      safe_flags: %{"--color" => :string, "--name-only" => :none, "--patch" => :none, "--repo" => :string, "-R" => :string},
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh pr checks" => %{
      safe_flags: %{
        "--watch" => :none, "--required" => :none, "--fail-fast" => :none,
        "--json" => :string, "--interval" => :number, "--repo" => :string, "-R" => :string
      },
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh issue view" => %{
      safe_flags: %{"--json" => :string, "--comments" => :none, "--repo" => :string, "-R" => :string},
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh issue list" => %{
      safe_flags: %{
        "--state" => :string, "-s" => :string, "--assignee" => :string, "--author" => :string,
        "--label" => :string, "--limit" => :number, "-L" => :number, "--milestone" => :string,
        "--search" => :string, "--json" => :string, "--app" => :string, "--repo" => :string, "-R" => :string
      },
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh repo view" => %{
      safe_flags: %{"--json" => :string},
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh run list" => %{
      safe_flags: %{
        "--branch" => :string, "-b" => :string, "--status" => :string, "-s" => :string,
        "--workflow" => :string, "-w" => :string, "--limit" => :number, "-L" => :number,
        "--json" => :string, "--repo" => :string, "-R" => :string, "--event" => :string,
        "-e" => :string, "--user" => :string, "-u" => :string, "--created" => :string,
        "--commit" => :string, "-c" => :string
      },
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh run view" => %{
      safe_flags: %{
        "--log" => :none, "--log-failed" => :none, "--exit-status" => :none,
        "--verbose" => :none, "-v" => :none, "--json" => :string, "--repo" => :string,
        "-R" => :string, "--job" => :string, "-j" => :string, "--attempt" => :number, "-a" => :number
      },
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh auth status" => %{
      safe_flags: %{
        "--active" => :none, "-a" => :none, "--hostname" => :string, "-h" => :string, "--json" => :string
      },
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh pr status" => %{
      safe_flags: %{"--conflict-status" => :none, "-c" => :none, "--json" => :string, "--repo" => :string, "-R" => :string},
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh issue status" => %{
      safe_flags: %{"--json" => :string, "--repo" => :string, "-R" => :string},
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh release list" => %{
      safe_flags: %{
        "--exclude-drafts" => :none, "--exclude-pre-releases" => :none, "--json" => :string,
        "--limit" => :number, "-L" => :number, "--order" => :string, "-O" => :string,
        "--repo" => :string, "-R" => :string
      },
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh release view" => %{
      safe_flags: %{"--json" => :string, "--repo" => :string, "-R" => :string},
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh workflow list" => %{
      safe_flags: %{
        "--all" => :none, "-a" => :none, "--json" => :string, "--limit" => :number,
        "-L" => :number, "--repo" => :string, "-R" => :string
      },
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh workflow view" => %{
      safe_flags: %{
        "--ref" => :string, "-r" => :string, "--yaml" => :none, "-y" => :none,
        "--repo" => :string, "-R" => :string
      },
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh label list" => %{
      safe_flags: %{
        "--json" => :string, "--limit" => :number, "-L" => :number, "--order" => :string,
        "--search" => :string, "-S" => :string, "--sort" => :string, "--repo" => :string, "-R" => :string
      },
      additional_command_is_dangerous_callback: :gh_is_dangerous_callback
    },
    "gh search repos" => %{
      safe_flags: %{
        "--archived" => :none, "--created" => :string, "--followers" => :string, "--forks" => :string,
        "--good-first-issues" => :string, "--help-wanted-issues" => :string, "--include-forks" => :string,
        "--json" => :string, "--language" => :string, "--license" => :string, "--limit" => :number,
        "-L" => :number, "--match" => :string, "--number-topics" => :string, "--order" => :string,
        "--owner" => :string, "--size" => :string, "--sort" => :string, "--stars" => :string,
        "--topic" => :string, "--updated" => :string, "--visibility" => :string
      }
    },
    "gh search issues" => %{
      safe_flags: %{
        "--app" => :string, "--assignee" => :string, "--author" => :string, "--closed" => :string,
        "--commenter" => :string, "--comments" => :string, "--created" => :string, "--include-prs" => :none,
        "--interactions" => :string, "--involves" => :string, "--json" => :string, "--label" => :string,
        "--language" => :string, "--limit" => :number, "-L" => :number, "--locked" => :none,
        "--match" => :string, "--mentions" => :string, "--milestone" => :string, "--no-assignee" => :none,
        "--no-label" => :none, "--no-milestone" => :none, "--no-project" => :none, "--order" => :string,
        "--owner" => :string, "--project" => :string, "--reactions" => :string, "--repo" => :string,
        "-R" => :string, "--sort" => :string, "--state" => :string, "--team-mentions" => :string,
        "--updated" => :string, "--visibility" => :string
      }
    },
    "gh search prs" => %{
      safe_flags: %{
        "--app" => :string, "--assignee" => :string, "--author" => :string, "--base" => :string,
        "-B" => :string, "--checks" => :string, "--closed" => :string, "--commenter" => :string,
        "--comments" => :string, "--created" => :string, "--draft" => :none, "--head" => :string,
        "-H" => :string, "--interactions" => :string, "--involves" => :string, "--json" => :string,
        "--label" => :string, "--language" => :string, "--limit" => :number, "-L" => :number,
        "--locked" => :none, "--match" => :string, "--mentions" => :string, "--merged" => :none,
        "--merged-at" => :string, "--milestone" => :string, "--no-assignee" => :none, "--no-label" => :none,
        "--no-milestone" => :none, "--no-project" => :none, "--order" => :string, "--owner" => :string,
        "--project" => :string, "--reactions" => :string, "--repo" => :string, "-R" => :string,
        "--review" => :string, "--review-requested" => :string, "--reviewed-by" => :string,
        "--sort" => :string, "--state" => :string, "--team-mentions" => :string, "--updated" => :string,
        "--visibility" => :string
      }
    },
    "gh search commits" => %{
      safe_flags: %{
        "--author" => :string, "--author-date" => :string, "--author-email" => :string,
        "--author-name" => :string, "--committer" => :string, "--committer-date" => :string,
        "--committer-email" => :string, "--committer-name" => :string, "--hash" => :string,
        "--json" => :string, "--limit" => :number, "-L" => :number, "--merge" => :none,
        "--order" => :string, "--owner" => :string, "--parent" => :string, "--repo" => :string,
        "-R" => :string, "--sort" => :string, "--tree" => :string, "--visibility" => :string
      }
    },
    "gh search code" => %{
      safe_flags: %{
        "--extension" => :string, "--filename" => :string, "--json" => :string, "--language" => :string,
        "--limit" => :number, "-L" => :number, "--match" => :string, "--owner" => :string,
        "--repo" => :string, "-R" => :string, "--size" => :string
      }
    }
  }
  end

  # ---------------------------------------------------------------------------
  # DOCKER_READ_ONLY_COMMANDS
  # ---------------------------------------------------------------------------

  defp docker_read_only_commands_map do
    %{
    "docker logs" => %{
      safe_flags: %{
        "--follow" => :none, "-f" => :none, "--tail" => :string, "-n" => :string,
        "--timestamps" => :none, "-t" => :none, "--since" => :string, "--until" => :string, "--details" => :none
      }
    },
    "docker inspect" => %{
      safe_flags: %{
        "--format" => :string, "-f" => :string, "--type" => :string, "--size" => :none, "-s" => :none
      }
    }
  }
  end

  # ---------------------------------------------------------------------------
  # RIPGREP_READ_ONLY_COMMANDS
  # ---------------------------------------------------------------------------

  defp ripgrep_read_only_commands_map do
    %{
    "rg" => %{
      safe_flags: %{
        "-e" => :string, "--regexp" => :string, "-f" => :string, "-i" => :none,
        "--ignore-case" => :none, "-S" => :none, "--smart-case" => :none, "-F" => :none,
        "--fixed-strings" => :none, "-w" => :none, "--word-regexp" => :none, "-v" => :none,
        "--invert-match" => :none, "-c" => :none, "--count" => :none, "-l" => :none,
        "--files-with-matches" => :none, "--files-without-match" => :none, "-n" => :none,
        "--line-number" => :none, "-o" => :none, "--only-matching" => :none, "-A" => :number,
        "--after-context" => :number, "-B" => :number, "--before-context" => :number,
        "-C" => :number, "--context" => :number, "-H" => :none, "-h" => :none,
        "--heading" => :none, "--no-heading" => :none, "-q" => :none, "--quiet" => :none,
        "--column" => :none, "-g" => :string, "--glob" => :string, "-t" => :string,
        "--type" => :string, "-T" => :string, "--type-not" => :string, "--type-list" => :none,
        "--hidden" => :none, "--no-ignore" => :none, "-u" => :none, "-m" => :number,
        "--max-count" => :number, "-d" => :number, "--max-depth" => :number, "-a" => :none,
        "--text" => :none, "-z" => :none, "-L" => :none, "--follow" => :none,
        "--color" => :string, "--json" => :none, "--stats" => :none, "--help" => :none,
        "--version" => :none, "--debug" => :none, "--" => :none
      }
    }
  }
  end

  # ---------------------------------------------------------------------------
  # PYRIGHT_READ_ONLY_COMMANDS
  # ---------------------------------------------------------------------------

  defp pyright_read_only_commands_map do
    %{
      "pyright" => %{
        respects_double_dash: false,
        safe_flags: %{
          "--outputjson" => :none, "--project" => :string, "-p" => :string,
          "--pythonversion" => :string, "--pythonplatform" => :string, "--typeshedpath" => :string,
          "--venvpath" => :string, "--level" => :string, "--stats" => :none, "--verbose" => :none,
          "--version" => :none, "--dependencies" => :none, "--warnings" => :none
        },
        additional_command_is_dangerous_callback: fn _raw, args ->
          Enum.any?(args, fn t -> t == "--watch" or t == "-w" end)
        end
      }
    }
  end

  # ---------------------------------------------------------------------------
  # EXTERNAL_READONLY_COMMANDS
  # ---------------------------------------------------------------------------

  @external_readonly_commands ["docker ps", "docker images"]

  # ---------------------------------------------------------------------------
  # Public API: accessors
  # ---------------------------------------------------------------------------

  # Accessors use Module.get_attribute at compile time to avoid the
  # "cannot escape anonymous function in @attribute" restriction.
  # The maps contain fn callbacks so they cannot be injected with @.

  @doc "Map of all git read-only command configs."
  @spec git_read_only_commands() :: %{String.t() => external_command_config()}
  def git_read_only_commands do
    :persistent_term.get({__MODULE__, :git}, nil) ||
      (val = build_git_read_only_commands(); :persistent_term.put({__MODULE__, :git}, val); val)
  end

  @doc "Map of all gh read-only command configs."
  @spec gh_read_only_commands() :: %{String.t() => external_command_config()}
  def gh_read_only_commands do
    :persistent_term.get({__MODULE__, :gh}, nil) ||
      (val = build_gh_read_only_commands(); :persistent_term.put({__MODULE__, :gh}, val); val)
  end

  @doc "Map of docker read-only command configs."
  @spec docker_read_only_commands() :: %{String.t() => external_command_config()}
  def docker_read_only_commands do
    :persistent_term.get({__MODULE__, :docker}, nil) ||
      (val = build_docker_read_only_commands(); :persistent_term.put({__MODULE__, :docker}, val); val)
  end

  @doc "Map of ripgrep read-only command configs."
  @spec ripgrep_read_only_commands() :: %{String.t() => external_command_config()}
  def ripgrep_read_only_commands do
    :persistent_term.get({__MODULE__, :rg}, nil) ||
      (val = build_ripgrep_read_only_commands(); :persistent_term.put({__MODULE__, :rg}, val); val)
  end

  @doc "Map of pyright read-only command configs."
  @spec pyright_read_only_commands() :: %{String.t() => external_command_config()}
  def pyright_read_only_commands do
    :persistent_term.get({__MODULE__, :pyright}, nil) ||
      (val = build_pyright_read_only_commands(); :persistent_term.put({__MODULE__, :pyright}, val); val)
  end

  @doc "List of cross-shell read-only command strings."
  @spec external_readonly_commands() :: [String.t()]
  def external_readonly_commands, do: @external_readonly_commands

  # Builders — delegate to the defp map functions
  defp build_git_read_only_commands, do: git_read_only_commands_map()
  defp build_gh_read_only_commands, do: gh_read_only_commands_map()
  defp build_docker_read_only_commands, do: docker_read_only_commands_map()
  defp build_ripgrep_read_only_commands, do: ripgrep_read_only_commands_map()
  defp build_pyright_read_only_commands, do: pyright_read_only_commands_map()

  # ---------------------------------------------------------------------------
  # Public API: UNC path detection
  # ---------------------------------------------------------------------------

  @doc """
  Check if a path or command contains a UNC path that could trigger network
  requests (NTLM/Kerberos credential leakage, WebDAV attacks). Windows-only.
  """
  @spec contains_vulnerable_unc_path(String.t()) :: boolean()
  def contains_vulnerable_unc_path(path_or_command) do
    if get_platform() != :windows do
      false
    else
      do_contains_unc(path_or_command)
    end
  end

  # ---------------------------------------------------------------------------
  # Public API: flag validation
  # ---------------------------------------------------------------------------

  @doc """
  Regex pattern matching valid flag names (letters, digits, underscores, hyphens).
  """
  @flag_pattern ~r/^-[a-zA-Z0-9_-]/

  @doc """
  Validate the value of a single flag argument.
  """
  @spec validate_flag_argument(String.t(), flag_arg_type()) :: boolean()
  def validate_flag_argument(_value, :none), do: false
  def validate_flag_argument(value, :number), do: Regex.match?(~r/^\d+$/, value)
  def validate_flag_argument(_value, :string), do: true
  def validate_flag_argument(value, :char), do: String.length(value) == 1
  def validate_flag_argument(value, :braces), do: value == "{}"
  def validate_flag_argument(value, :eof), do: value == "EOF"
  def validate_flag_argument(_value, _), do: false

  @doc """
  Validate the flags/arguments portion of a tokenized command against a config.

  `tokens` is the full token list. `start_index` is where to start (after the
  command tokens). Returns `true` if all tokens are valid.

  Options:
  * `:command_name` — enables git numeric shorthand and grep/rg attached numeric
  * `:raw_command` — passed to `additional_command_is_dangerous_callback`
  * `:xargs_target_commands` — if given, enables xargs-style target detection
  """
  @spec validate_flags([String.t()], non_neg_integer(), external_command_config(), keyword()) ::
          boolean()
  def validate_flags(tokens, start_index, config, opts \\ []) do
    command_name = Keyword.get(opts, :command_name)
    raw_command = Keyword.get(opts, :raw_command, "")
    xargs_targets = Keyword.get(opts, :xargs_target_commands)

    result = do_validate_flags(tokens, start_index, config, command_name, xargs_targets)

    if result and Map.has_key?(config, :additional_command_is_dangerous_callback) do
      args = Enum.drop(tokens, start_index)
      cb = config.additional_command_is_dangerous_callback

      dangerous? =
        case cb do
          f when is_function(f, 2) -> f.(raw_command, args)
          :git_tag_is_dangerous -> git_tag_is_dangerous(raw_command, args)
          :git_branch_is_dangerous -> git_branch_is_dangerous(raw_command, args)
          :gh_is_dangerous_callback -> gh_is_dangerous_callback(raw_command, args)
        end

      not dangerous?
    else
      result
    end
  end

  # ---------------------------------------------------------------------------
  # Private: flag-walking loop
  # ---------------------------------------------------------------------------

  defp do_validate_flags(tokens, i, config, command_name, xargs_targets)
       when i >= length(tokens),
       do: true

  defp do_validate_flags(tokens, i, config, command_name, xargs_targets) do
    token = Enum.at(tokens, i)

    if is_nil(token) do
      do_validate_flags(tokens, i + 1, config, command_name, xargs_targets)
    else
      # xargs special handling
      if xargs_targets != nil and command_name == "xargs" and
           (not String.starts_with?(token, "-") or token == "--") do
        t =
          if token == "--" and i + 1 < length(tokens) do
            {Enum.at(tokens, i + 1), i + 1}
          else
            {token, i}
          end

        case t do
          {nil, _} -> false
          {tok, _} -> if tok in xargs_targets, do: true, else: false
        end
      else
        handle_flag_token(tokens, i, token, config, command_name, xargs_targets)
      end
    end
  end

  defp handle_flag_token(tokens, i, "--", config, command_name, xargs_targets) do
    if Map.get(config, :respects_double_dash) != false do
      # Everything after -- is args; all valid
      true
    else
      do_validate_flags(tokens, i + 1, config, command_name, xargs_targets)
    end
  end

  defp handle_flag_token(tokens, i, token, config, command_name, xargs_targets) do
    if String.starts_with?(token, "-") and String.length(token) > 1 and
         Regex.match?(@flag_pattern, token) do
      process_flag_token(tokens, i, token, config, command_name, xargs_targets)
    else
      # Non-flag positional — allowed
      do_validate_flags(tokens, i + 1, config, command_name, xargs_targets)
    end
  end

  defp process_flag_token(tokens, i, token, config, command_name, xargs_targets) do
    has_equals = String.contains?(token, "=")
    [flag_part | value_parts] = String.split(token, "=", parts: 2)
    inline_value = Enum.join(value_parts, "=")
    flag = flag_part

    case Map.get(config.safe_flags, flag) do
      nil ->
        handle_unknown_flag(tokens, i, token, flag, config, command_name, xargs_targets)

      flag_arg_type ->
        validate_known_flag(tokens, i, flag, flag_arg_type, has_equals, inline_value, config,
          command_name, xargs_targets)
    end
  end

  defp validate_known_flag(tokens, i, flag, :none, has_equals, _inline_value, config,
         command_name, xargs_targets) do
    if has_equals do
      false
    else
      do_validate_flags(tokens, i + 1, config, command_name, xargs_targets)
    end
  end

  defp validate_known_flag(tokens, i, flag, flag_arg_type, has_equals, inline_value, config,
         command_name, xargs_targets) do
    {arg_value, next_i} =
      if has_equals do
        {inline_value, i + 1}
      else
        # Check if next token is the arg
        next_tok = Enum.at(tokens, i + 1)
        next_is_flag = next_tok && String.starts_with?(next_tok, "-") &&
          String.length(next_tok) > 1 && Regex.match?(@flag_pattern, next_tok)

        if i + 1 >= length(tokens) or next_is_flag do
          {"__MISSING__", i}
        else
          {next_tok || "", i + 2}
        end
      end

    if arg_value == "__MISSING__" do
      false
    else
      # Defense-in-depth: reject string args starting with '-' (except git --sort)
      if flag_arg_type == :string and String.starts_with?(arg_value, "-") do
        if flag == "--sort" and command_name == "git" and
             Regex.match?(~r/^-[a-zA-Z]/, arg_value) do
          if validate_flag_argument(arg_value, flag_arg_type) do
            do_validate_flags(tokens, next_i, config, command_name, xargs_targets)
          else
            false
          end
        else
          false
        end
      else
        if validate_flag_argument(arg_value, flag_arg_type) do
          do_validate_flags(tokens, next_i, config, command_name, xargs_targets)
        else
          false
        end
      end
    end
  end

  defp handle_unknown_flag(tokens, i, token, flag, config, command_name, xargs_targets) do
    cond do
      # git numeric shorthand: -5 == -n 5
      command_name == "git" and Regex.match?(~r/^-\d+$/, flag) ->
        do_validate_flags(tokens, i + 1, config, command_name, xargs_targets)

      # grep/rg attached numeric: -A20 == -A 20
      command_name in ["grep", "rg"] and not String.starts_with?(flag, "--") and
          String.length(flag) > 2 ->
        potential_flag = String.slice(flag, 0, 2)
        potential_value = String.slice(flag, 2, String.length(flag) - 2)

        if Map.has_key?(config.safe_flags, potential_flag) and
             Regex.match?(~r/^\d+$/, potential_value) do
          fat = Map.get(config.safe_flags, potential_flag)

          if fat in [:number, :string] and validate_flag_argument(potential_value, fat) do
            do_validate_flags(tokens, i + 1, config, command_name, xargs_targets)
          else
            false
          end
        else
          check_bundled_flags(tokens, i, flag, config, command_name, xargs_targets)
        end

      # Bundled single-letter flags: -nr == -n -r (all must be :none)
      not String.starts_with?(flag, "--") and String.length(flag) > 2 ->
        check_bundled_flags(tokens, i, flag, config, command_name, xargs_targets)

      true ->
        false
    end
  end

  defp check_bundled_flags(tokens, i, flag, config, command_name, xargs_targets) do
    chars = String.slice(flag, 1, String.length(flag) - 1) |> String.graphemes()

    all_valid =
      Enum.all?(chars, fn c ->
        ft = Map.get(config.safe_flags, "-" <> c)
        ft == :none
      end)

    if all_valid do
      do_validate_flags(tokens, i + 1, config, command_name, xargs_targets)
    else
      false
    end
  end

  # ---------------------------------------------------------------------------
  # Private: UNC path detection
  # ---------------------------------------------------------------------------

  defp unc_patterns do
    [
      Regex.compile!("\\\\\\\\[^\\s\\\\/]+(?:@(?:\\d+|ssl))?(?:[/\\\\]|$|\\s)", "i"),
      Regex.compile!("(?<!:)//[^\\s\\\\/]+(?:@(?:\\d+|ssl))?(?:[/\\\\]|$|\\s)", "i"),
      Regex.compile!("/\\\\{2,}[^\\s\\\\/]"),
      Regex.compile!("\\\\{2,}/[^\\s\\\\/]"),
      Regex.compile!("@SSL@\\d+", "i"),
      Regex.compile!("@\\d+@SSL", "i"),
      Regex.compile!("DavWWWRoot", "i"),
      Regex.compile!("^\\\\\\\\(\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}\\.\\d{1,3})[/\\\\]"),
      Regex.compile!("^//(\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}\\.\\d{1,3})[/\\\\]"),
    ]
  end

  defp do_contains_unc(s) do
    cond do
      Enum.any?(unc_patterns(), &Regex.match?(&1, s)) -> true
      Regex.match?(Regex.compile!("^\\\\\\\\(\\[[\\da-fA-F:]+\\])[/\\\\]"), s) -> true
      Regex.match?(Regex.compile!("^//(\\[[\\da-fA-F:]+\\])[/\\\\]"), s) -> true
      true -> false
    end
  end

  defp get_platform do
    case :os.type() do
      {:win32, _} -> :windows
      {:unix, :darwin} -> :macos
      {:unix, _} -> :linux
    end
  end
end
