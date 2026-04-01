defmodule ClaudeCode.Utils.Permissions.PathValidation do
  @moduledoc """
  Path validation and safety checks for file-system tool permissions.

  Ported from: src/utils/permissions/pathValidation.ts

  Provides a unified `validate_path/4` function used by file-read and
  file-write tools to determine whether a given path is allowed for the
  requested operation type.

  ## Security checks (in order)

  1. Strip surrounding quotes, expand `~`.
  2. Reject UNC paths (`\\\\server\\share`) — credential-leak vector.
  3. Reject tilde variants (`~user`, `~+`, `~-`) — TOCTOU gap.
  4. Reject shell expansion syntax (`$VAR`, `%VAR%`, `=cmd`) — TOCTOU gap.
  5. Block glob patterns in write/create operations.
  6. For read operations with glob patterns, validate the base directory.
  7. Resolve the path and delegate to `is_path_allowed?/4`.

  ## Operation types

  - `:read`   — path must be readable (deny rules, then working-dir or allow rules)
  - `:write`  — path must be writable (acceptEdits mode or explicit allow rule)
  - `:create` — same as `:write`
  """

  alias ClaudeCode.Permissions.Filesystem

  @type file_operation_type :: :read | :write | :create

  @type path_check_result :: %{
          allowed: boolean(),
          decision_reason: term() | nil
        }

  @type resolved_path_check_result :: path_check_result() | %{resolved_path: String.t()}

  @max_dirs_to_list 5

  # Regex to detect any glob character
  @glob_pattern_regex ~r/[*?[\]{}]/

  # Windows drive-root checks
  @windows_drive_root_regex ~r/^[A-Za-z]:\/?$/
  @windows_drive_child_regex ~r/^[A-Za-z]:\/[^\/]+$/

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Formats a list of directory paths for display in error messages.
  Truncates lists longer than 5 entries.
  """
  @spec format_directory_list([String.t()]) :: String.t()
  def format_directory_list(dirs) do
    count = length(dirs)

    if count <= @max_dirs_to_list do
      dirs |> Enum.map(&"'#{&1}'") |> Enum.join(", ")
    else
      first =
        dirs
        |> Enum.take(@max_dirs_to_list)
        |> Enum.map(&"'#{&1}'")
        |> Enum.join(", ")

      "#{first}, and #{count - @max_dirs_to_list} more"
    end
  end

  @doc """
  Extracts the base directory from a glob pattern.

  For example `"/path/to/*.txt"` → `"/path/to"`.
  """
  @spec get_glob_base_directory(String.t()) :: String.t()
  def get_glob_base_directory(path) do
    case Regex.run(@glob_pattern_regex, path, return: :index) do
      [{idx, _} | _] ->
        before_glob = String.slice(path, 0, idx)
        last_sep = max(
          find_last_char(before_glob, ?/),
          find_last_char(before_glob, ?\\)
        )

        if last_sep == -1 do
          "."
        else
          result = String.slice(before_glob, 0, last_sep)
          if result == "", do: "/", else: result
        end

      nil ->
        path
    end
  end

  @doc """
  Expands a leading `~` to the user's home directory.
  Only `~` and `~/` are expanded; `~user`, `~+`, `~-` are left unchanged
  (they are rejected in `validate_path/4`).
  """
  @spec expand_tilde(String.t()) :: String.t()
  def expand_tilde("~"), do: System.user_home!()
  def expand_tilde("~/" <> rest), do: Path.join(System.user_home!(), rest)

  def expand_tilde(path) do
    # On Windows, ~\rest should also expand
    if String.starts_with?(path, "~\\") do
      Path.join(System.user_home!(), String.slice(path, 2, byte_size(path) - 2))
    else
      path
    end
  end

  @doc """
  Returns true when the resolved path is considered dangerous for removal
  operations (rm / rmdir).

  Dangerous targets:
  - Wildcard `*` or paths ending in `/*`
  - Root directory `/`
  - Home directory `~`
  - Direct children of root (e.g. `/usr`, `/tmp`)
  - Windows drive roots (`C:\\`) and their direct children (`C:\\Windows`)
  """
  @spec dangerous_removal_path?(String.t()) :: boolean()
  def dangerous_removal_path?(resolved_path) do
    # Normalise slashes
    forward = String.replace(resolved_path, ~r{[/\\]+}, "/")

    cond do
      forward == "*" or String.ends_with?(forward, "/*") ->
        true

      forward == "/" ->
        true

      Regex.match?(@windows_drive_root_regex, forward) ->
        true

      forward == normalise_path(System.user_home!()) ->
        true

      # Direct child of root
      Path.dirname(forward) == "/" ->
        true

      Regex.match?(@windows_drive_child_regex, forward) ->
        true

      true ->
        false
    end
  end

  @doc """
  Checks whether a resolved path is allowed for the given operation type.

  Steps:
  1. Check deny rules.
  2. For write/create, check internal editable paths.
  3. For write/create, check comprehensive safety validations.
  4. Check if path is in allowed working directory.
  5. For read, check internal readable paths.
  6. Check allow rules.
  """
  @spec is_path_allowed?(String.t(), map(), file_operation_type()) :: path_check_result()
  def is_path_allowed?(resolved_path, context, operation_type) do
    permission_type = if operation_type == :read, do: :read, else: :edit

    # 1. Deny rules take precedence
    case Filesystem.matching_rule_for_input(resolved_path, context, permission_type, :deny) do
      nil ->
        check_after_deny(resolved_path, context, operation_type)

      deny_rule ->
        %{allowed: false, decision_reason: {:rule, deny_rule}}
    end
  end

  @doc """
  Validates a file-system path by performing security checks and delegating to
  `is_path_allowed?/3`.

  Returns a `resolved_path_check_result` that includes the resolved path for
  use in error messages.
  """
  @spec validate_path(String.t(), String.t(), map(), file_operation_type()) ::
          resolved_path_check_result()
  def validate_path(path, cwd, context, operation_type) do
    # Strip surrounding quotes and expand tilde
    clean_path = path |> String.replace(~r/^['"]|['"]$/, "") |> expand_tilde()

    cond do
      # UNC path check
      contains_vulnerable_unc_path?(clean_path) ->
        %{
          allowed: false,
          resolved_path: clean_path,
          decision_reason: {:other, "UNC network paths require manual approval"}
        }

      # Tilde variants — TOCTOU gap
      String.starts_with?(clean_path, "~") ->
        %{
          allowed: false,
          resolved_path: clean_path,
          decision_reason:
            {:other,
             "Tilde expansion variants (~user, ~+, ~-) in paths require manual approval"}
        }

      # Shell expansion syntax — TOCTOU gap
      String.contains?(clean_path, "$") or
        String.contains?(clean_path, "%") or
          String.starts_with?(clean_path, "=") ->
        %{
          allowed: false,
          resolved_path: clean_path,
          decision_reason:
            {:other, "Shell expansion syntax in paths requires manual approval"}
        }

      # Glob patterns
      Regex.match?(@glob_pattern_regex, clean_path) ->
        if operation_type in [:write, :create] do
          %{
            allowed: false,
            resolved_path: clean_path,
            decision_reason:
              {:other,
               "Glob patterns are not allowed in write operations. Please specify an exact file path."}
          }
        else
          validate_glob_pattern(clean_path, cwd, context, operation_type)
        end

      true ->
        # Resolve absolute path
        abs_path = if Path.type(clean_path) == :absolute, do: clean_path, else: Path.join(cwd, clean_path)
        resolved_path = safe_resolve_path(abs_path)
        result = is_path_allowed?(resolved_path, context, operation_type)

        Map.merge(result, %{resolved_path: resolved_path})
    end
  end

  @doc """
  Validates a glob pattern by checking its base directory against the allowed
  working paths.
  """
  @spec validate_glob_pattern(String.t(), String.t(), map(), file_operation_type()) ::
          resolved_path_check_result()
  def validate_glob_pattern(clean_path, cwd, context, operation_type) do
    if contains_path_traversal?(clean_path) do
      abs = if Path.type(clean_path) == :absolute, do: clean_path, else: Path.join(cwd, clean_path)
      resolved_path = safe_resolve_path(abs)
      result = is_path_allowed?(resolved_path, context, operation_type)
      Map.merge(result, %{resolved_path: resolved_path})
    else
      base = get_glob_base_directory(clean_path)
      abs_base = if Path.type(base) == :absolute, do: base, else: Path.join(cwd, base)
      resolved_path = safe_resolve_path(abs_base)
      result = is_path_allowed?(resolved_path, context, operation_type)
      Map.merge(result, %{resolved_path: resolved_path})
    end
  end

  # ── Private helpers ───────────────────────────────────────────────────────

  @spec check_after_deny(String.t(), map(), file_operation_type()) :: path_check_result()
  defp check_after_deny(resolved_path, context, operation_type) do
    # 2. For write/create, check internal editable paths
    if operation_type != :read do
      internal_edit = Filesystem.check_editable_internal_path(resolved_path, %{})

      if internal_edit.behavior == :allow do
        %{allowed: true, decision_reason: internal_edit.decision_reason}
      else
        check_safety_and_working_dir(resolved_path, context, operation_type)
      end
    else
      check_working_dir(resolved_path, context, operation_type)
    end
  end

  @spec check_safety_and_working_dir(String.t(), map(), file_operation_type()) ::
          path_check_result()
  defp check_safety_and_working_dir(resolved_path, context, operation_type) do
    # 3. Comprehensive safety checks for write/create
    safety = Filesystem.check_path_safety_for_auto_edit(resolved_path, nil)

    if not safety.safe do
      %{
        allowed: false,
        decision_reason:
          {:safety_check, safety.message, Map.get(safety, :classifier_approvable, false)}
      }
    else
      check_working_dir(resolved_path, context, operation_type)
    end
  end

  @spec check_working_dir(String.t(), map(), file_operation_type()) :: path_check_result()
  defp check_working_dir(resolved_path, context, operation_type) do
    # 4. Working directory check
    in_working_dir = Filesystem.path_in_allowed_working_path(resolved_path, context, nil)

    if in_working_dir do
      if operation_type == :read or context.mode == :accept_edits do
        %{allowed: true, decision_reason: nil}
      else
        # Write without acceptEdits — fall through to allow rules
        check_allow_rules(resolved_path, context, operation_type)
      end
    else
      # 3.5. For read, check internal readable paths
      if operation_type == :read do
        internal_read = Filesystem.check_readable_internal_path(resolved_path, %{})

        if internal_read.behavior == :allow do
          %{allowed: true, decision_reason: internal_read.decision_reason}
        else
          check_allow_rules(resolved_path, context, operation_type)
        end
      else
        check_allow_rules(resolved_path, context, operation_type)
      end
    end
  end

  @spec check_allow_rules(String.t(), map(), file_operation_type()) :: path_check_result()
  defp check_allow_rules(resolved_path, context, _operation_type) do
    permission_type = :edit

    case Filesystem.matching_rule_for_input(resolved_path, context, permission_type, :allow) do
      nil ->
        %{allowed: false, decision_reason: nil}

      allow_rule ->
        %{allowed: true, decision_reason: {:rule, allow_rule}}
    end
  end

  @spec safe_resolve_path(String.t()) :: String.t()
  defp safe_resolve_path(path) do
    case File.real_path(path) do
      {:ok, real} -> real
      {:error, _} -> Path.expand(path)
    end
  end

  @spec contains_path_traversal?(String.t()) :: boolean()
  defp contains_path_traversal?(path) do
    String.contains?(path, "..") or String.contains?(path, "./")
  end

  @spec contains_vulnerable_unc_path?(String.t()) :: boolean()
  defp contains_vulnerable_unc_path?(path) do
    String.starts_with?(path, "\\\\")
  end

  @spec find_last_char(String.t(), char()) :: integer()
  defp find_last_char(str, char) do
    str
    |> String.graphemes()
    |> Enum.with_index()
    |> Enum.reduce(-1, fn {ch, idx}, acc ->
      if :binary.first(ch) == char, do: idx, else: acc
    end)
  end

  @spec normalise_path(String.t()) :: String.t()
  defp normalise_path(path) do
    String.replace(path, ~r{[/\\]+}, "/")
  end
end
