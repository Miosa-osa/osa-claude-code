defmodule ClaudeCode.Tools.FileWrite do
  @moduledoc """
  Write or create a file on the local filesystem.

  Ported from: src/tools/FileWriteTool/FileWriteTool.ts

  Key behaviours:
  - Writes `content` verbatim to `file_path`, creating or overwriting the file.
  - Parent directories are created automatically when they do not exist.
  - Symlinks in the path are resolved to their real targets before any writes.
  - Writes to sensitive paths (`.env`, private keys, `~/.ssh`, etc.) are blocked
    at the validation stage.
  - In `:plan` permission mode the operation is refused.
  """

  use ClaudeCode.Tool

  # Patterns that identify paths that must not be written without explicit consent.
  @sensitive_path_patterns [
    # Environment files
    ~r/\.env$/,
    ~r/\.env\./,
    ~r/\/\.env$/,
    # SSH
    ~r/\/\.ssh\//,
    ~r/\/\.ssh$/,
    # AWS credentials
    ~r/\/\.aws\//,
    # GPG keyring
    ~r/\/\.gnupg\//,
    # netrc / generic credential stores
    ~r/\/\.netrc$/,
    ~r/credentials\.json$/,
    ~r/credentials\.yml$/,
    ~r/credentials\.yaml$/,
    ~r/secrets\.json$/,
    ~r/secrets\.yml$/,
    ~r/secrets\.yaml$/,
    # TLS / private keys
    ~r/\.pem$/,
    ~r/\.key$/,
    ~r/\.p12$/,
    ~r/\.pfx$/,
    # Git credential helpers
    ~r/\/\.git-credentials$/,
    # macOS Keychain
    ~r/\/Library\/Keychains\//
  ]

  # ── Required callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "Write"

  @impl ClaudeCode.Tool
  def description do
    """
    Writes a file to the local filesystem.

    Usage:
    - This tool will overwrite the existing file if there is one at the provided path.
    - If this is an existing file, you MUST use the Read tool first to read the file's \
    contents. This tool will fail if you did not read the file first.
    - Prefer the Edit tool for modifying existing files — it only sends the diff. Only \
    use this tool to create new files or for complete rewrites.
    - NEVER create documentation files (*.md) or README files unless explicitly \
    requested by the User.
    - Only use emojis if the user explicitly requests it. Avoid writing emojis to files \
    unless asked.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "file_path" => %{
          "type" => "string",
          "description" =>
            "The absolute path to the file to write (must be absolute, not relative)"
        },
        "content" => %{
          "type" => "string",
          "description" => "The content to write to the file"
        }
      },
      "required" => ["file_path", "content"]
    }
  end

  @impl ClaudeCode.Tool
  def execute(params, _context) do
    file_path =
      (Map.get(params, "file_path") || Map.get(params, :file_path, ""))
      |> Path.expand()

    content = Map.get(params, "content") || Map.get(params, :content, "")

    existed_before = File.exists?(file_path)
    resolved = resolve_symlinks(file_path)

    with :ok <- ensure_parent_dir(resolved),
         :ok <- write_file(resolved, content) do
      msg =
        if existed_before do
          "The file #{file_path} has been updated successfully."
        else
          "File created successfully at: #{file_path}"
        end

      {:ok, ClaudeCode.Tool.ok_result(msg)}
    end
  end

  # ── Optional overrides ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def validate_input(params, _context) do
    file_path = Map.get(params, "file_path") || Map.get(params, :file_path, "")
    content = Map.get(params, "content")

    cond do
      !is_binary(file_path) or file_path == "" ->
        {:error, "file_path is required", 1}

      !is_binary(content) ->
        {:error, "content is required and must be a string", 2}

      sensitive_path?(Path.expand(file_path)) ->
        {:error,
         "Writing to #{file_path} is blocked. " <>
           "This path matches a sensitive file pattern " <>
           "(credentials, private keys, SSH config, etc.).",
         3}

      true ->
        :ok
    end
  end

  @impl ClaudeCode.Tool
  def check_permissions(params, context) do
    file_path =
      (Map.get(params, "file_path") || Map.get(params, :file_path, ""))
      |> Path.expand()

    permission_ctx = Map.get(context, :tool_permission_context, %{})
    mode = Map.get(permission_ctx, :mode, :default)

    cond do
      mode == :plan ->
        :deny

      mode == :bypass_permissions ->
        :allow

      sensitive_path?(file_path) ->
        {:ask,
         "Writing to #{file_path} may expose sensitive data. " <>
           "Confirm this is intentional."}

      true ->
        {:ask, "Write to #{file_path}?"}
    end
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: false

  @impl ClaudeCode.Tool
  def destructive?(_params), do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "create files, overwrite files, write content to disk"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"file_path" => path, "content" => content}) do
    "#{path}: #{content}"
  end

  def to_auto_classifier_input(%{"file_path" => path}), do: path
  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def get_path(%{"file_path" => path}), do: Path.expand(path)
  def get_path(_), do: nil

  @impl ClaudeCode.Tool
  def strict?, do: true

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp sensitive_path?(path) do
    Enum.any?(@sensitive_path_patterns, &Regex.match?(&1, path))
  end

  defp resolve_symlinks(path) do
    case File.read_link(path) do
      {:ok, target} ->
        resolved =
          if Path.type(target) == :absolute do
            target
          else
            Path.join(Path.dirname(path), target) |> Path.expand()
          end

        resolve_symlinks(resolved)

      {:error, _} ->
        path
    end
  end

  defp ensure_parent_dir(path) do
    dir = Path.dirname(path)

    case File.mkdir_p(dir) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         "Failed to create parent directory #{dir}: #{:file.format_error(reason)}"}
    end
  end

  defp write_file(path, content) do
    case File.write(path, content) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "Failed to write #{path}: #{:file.format_error(reason)}"}
    end
  end
end
