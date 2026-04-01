defmodule ClaudeCode.Commands.AddDir do
  @moduledoc """
  Add working directory command — extends the list of directories that Claude
  Code is allowed to read and write files in.

  Ported from: src/commands/add-dir/

  The TS source pops up an `AddWorkspaceDirectory` React dialog that lets the
  user pick a directory and optionally persist it to local settings. The
  Elixir port replicates the same validation and permission logic without a
  UI component.

  Usage: `/add-dir <path>`
  """

  require Logger

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "add-dir"
  def description, do: "Add a new working directory"
  def argument_hint, do: "<path>"

  # ─────────────────────────────────────────────────────────────────────────────
  # Validation errors (mirrors validation.ts)
  # ─────────────────────────────────────────────────────────────────────────────

  @type validation_error ::
          :path_required
          | :not_absolute
          | :does_not_exist
          | :not_a_directory
          | :already_added
          | :parent_already_added

  @spec validation_error_message(validation_error(), String.t()) :: String.t()
  def validation_error_message(:path_required, _path) do
    "Usage: /add-dir <path>\n\n" <>
      "Adds a directory to your working set so Claude Code can read and write files in it.\n" <>
      "The path must be an absolute directory path."
  end

  def validation_error_message(:not_absolute, path) do
    "Path must be absolute: #{path}\n" <>
      "Example: /add-dir /home/user/projects/myproject"
  end

  def validation_error_message(:does_not_exist, path) do
    "Directory does not exist: #{path}"
  end

  def validation_error_message(:not_a_directory, path) do
    "Path is not a directory: #{path}"
  end

  def validation_error_message(:already_added, path) do
    "Directory is already in your working set: #{path}"
  end

  def validation_error_message(:parent_already_added, path) do
    "A parent directory of #{path} is already in your working set."
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @type add_dir_result ::
          {:ok, :added, path :: String.t(), persisted :: boolean()}
          | {:error, validation_error(), path :: String.t()}

  @doc """
  Add `path` to the working directory set for the current session.

  `remember` controls whether the directory is persisted to local settings.
  When `false` it is session-only and will not survive a restart.

  Returns:
  - `{:ok, :added, path, persisted}` on success
  - `{:error, reason, path}` on validation failure
  """
  @spec run(String.t(), boolean(), [String.t()]) :: add_dir_result()
  def run(path, remember \\ false, current_dirs \\ []) do
    path = String.trim(path)

    with :ok <- validate_path(path, current_dirs) do
      expanded = Path.expand(path)

      if remember do
        persist_directory(expanded)
      end

      {:ok, :added, expanded, remember}
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Validation
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Validate a candidate path, returning `:ok` or `{:error, reason, path}`."
  @spec validate_path(String.t(), [String.t()]) ::
          :ok | {:error, validation_error(), String.t()}
  def validate_path("", _current_dirs), do: {:error, :path_required, ""}

  def validate_path(path, current_dirs) do
    expanded = Path.expand(path)

    cond do
      not Path.type(path) == :absolute and not String.starts_with?(path, "/") ->
        {:error, :not_absolute, path}

      not File.exists?(expanded) ->
        {:error, :does_not_exist, expanded}

      not File.dir?(expanded) ->
        {:error, :not_a_directory, expanded}

      expanded in current_dirs ->
        {:error, :already_added, expanded}

      Enum.any?(current_dirs, &String.starts_with?(expanded, &1 <> "/")) ->
        {:error, :parent_already_added, expanded}

      true ->
        :ok
    end
  end

  @doc "Help text shown when no path is provided."
  def help_message do
    """
    Usage: /add-dir <path>

    Adds a directory to your working set so Claude Code can read and write
    files in it.

    Examples:
      /add-dir /home/user/projects/myproject
      /add-dir ~/work/other-repo

    The path must exist and be a directory. Use absolute paths or paths
    starting with ~. To make the addition permanent, confirm with
    "remember" when prompted.
    """
    |> String.trim()
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Persistence
  # ─────────────────────────────────────────────────────────────────────────────

  # Persist the directory to the project's local settings (.claude/settings.local.json).
  defp persist_directory(path) do
    project_path = ClaudeCode.Utils.Config.project_path_for_config()

    ClaudeCode.Utils.Config.save_project_config(project_path, fn proj_config ->
      current =
        Map.get(proj_config, :additional_directories, [])

      if path in current do
        proj_config
      else
        Map.put(proj_config, :additional_directories, current ++ [path])
      end
    end)
  rescue
    e ->
      Logger.warning("[AddDir] Failed to persist directory: #{Exception.message(e)}")
  end

  @doc "Format the success message for adding a directory."
  def success_message(path, _remember = true),
    do: "Added #{path} as a working directory and saved to local settings"

  def success_message(path, _remember = false),
    do: "Added #{path} as a working directory for this session"
end
