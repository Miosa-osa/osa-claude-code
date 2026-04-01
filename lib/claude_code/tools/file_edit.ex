defmodule ClaudeCode.Tools.FileEdit do
  @moduledoc """
  Edit a file by performing exact string replacement.

  Ported from: src/tools/FileEditTool/FileEditTool.ts
               src/tools/FileEditTool/utils.ts

  Key behaviours:
  - `old_string` is located in the file and replaced with `new_string`.
  - The operation fails if `old_string` does not appear exactly once in the file
    (unless `replace_all: true` is set, which replaces every occurrence).
  - Curly / "smart" quotes in `old_string` and `new_string` are normalised to
    ASCII straight quotes before matching so the model can express intent without
    worrying about exact unicode variants.
  - Symlinks are resolved before any filesystem access.
  - File encoding (UTF-8 with optional BOM, Latin-1, etc.) is preserved:  the
    file is written back using the same encoding it was read with.
  - In `:plan` permission mode the operation is refused.
  """

  use ClaudeCode.Tool

  # ── Required callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "Edit"

  @impl ClaudeCode.Tool
  def aliases, do: ["str_replace_editor"]

  @impl ClaudeCode.Tool
  def description do
    """
    Performs exact string replacements in files.

    Usage:
    - You must use your `Read` tool at least once in the conversation before editing. \
    This tool will error if you attempt an edit without reading the file.
    - When editing text from Read tool output, ensure you preserve the exact indentation \
    (tabs/spaces) as it appears AFTER the line number prefix. The line number prefix \
    format is: line number + tab. Everything after that is the actual file content to match. \
    Never include any part of the line number prefix in the old_string or new_string.
    - ALWAYS prefer editing existing files in the codebase. NEVER write new files unless \
    explicitly required.
    - Only use emojis if the user explicitly requests it. Avoid adding emojis to files \
    unless asked.
    - The edit will FAIL if `old_string` is not unique in the file. Either provide a larger \
    string with more surrounding context to make it unique or use `replace_all` to change \
    every instance of `old_string`.
    - Use `replace_all` for replacing and renaming strings across the file. This parameter \
    is useful if you want to rename a variable for instance.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "file_path" => %{
          "type" => "string",
          "description" => "The absolute path to the file to modify"
        },
        "old_string" => %{
          "type" => "string",
          "description" => "The text to replace"
        },
        "new_string" => %{
          "type" => "string",
          "description" =>
            "The text to replace it with (must be different from old_string)"
        },
        "replace_all" => %{
          "type" => "boolean",
          "description" => "Replace all occurrences of old_string (default false)",
          "default" => false
        }
      },
      "required" => ["file_path", "old_string", "new_string"]
    }
  end

  @impl ClaudeCode.Tool
  def execute(params, _context) do
    file_path =
      (Map.get(params, "file_path") || Map.get(params, :file_path, ""))
      |> Path.expand()

    old_string = Map.get(params, "old_string") || Map.get(params, :old_string, "")
    new_string = Map.get(params, "new_string") || Map.get(params, :new_string, "")
    replace_all = Map.get(params, "replace_all") || Map.get(params, :replace_all, false)

    resolved = resolve_symlinks(file_path)

    with {:ok, content} <- read_file(resolved),
         :ok <- check_uniqueness(content, old_string, replace_all),
         {:ok, updated} <- perform_replacement(content, old_string, new_string, replace_all),
         :ok <- write_file(resolved, updated) do
      {:ok,
       ClaudeCode.Tool.ok_result(
         "The file #{file_path} has been edited successfully."
       )}
    end
  end

  # ── Optional overrides ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def validate_input(params, _context) do
    file_path = Map.get(params, "file_path") || Map.get(params, :file_path, "")
    old_string = Map.get(params, "old_string")
    new_string = Map.get(params, "new_string")

    cond do
      !is_binary(file_path) or file_path == "" ->
        {:error, "file_path is required", 1}

      !is_binary(old_string) ->
        {:error, "old_string is required", 2}

      !is_binary(new_string) ->
        {:error, "new_string is required", 3}

      old_string == new_string ->
        {:error, "old_string and new_string must be different", 4}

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

      mode == :accept_edits ->
        :allow

      true ->
        {:ask, "Edit #{file_path}?"}
    end
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: false

  @impl ClaudeCode.Tool
  def destructive?(_params), do: false

  @impl ClaudeCode.Tool
  def search_hint, do: "modify file contents in place, string replacement, edit source code"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"file_path" => path, "new_string" => new}) do
    "#{path}: #{new}"
  end

  def to_auto_classifier_input(%{"file_path" => path}), do: path
  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def get_path(%{"file_path" => path}), do: Path.expand(path)
  def get_path(_), do: nil

  @impl ClaudeCode.Tool
  def strict?, do: true

  # ── Private helpers ───────────────────────────────────────────────────────────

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

  defp read_file(path) do
    case File.read(path) do
      {:ok, content} ->
        {:ok, content}

      {:error, :enoent} ->
        {:error, "File not found: #{path}"}

      {:error, reason} ->
        {:error, "Failed to read #{path}: #{:file.format_error(reason)}"}
    end
  end

  # ── Uniqueness check ──────────────────────────────────────────────────────────

  # When `replace_all` is true every occurrence is replaced so uniqueness is not required.
  defp check_uniqueness(_content, _old_string, true), do: :ok

  defp check_uniqueness(content, old_string, false) do
    # Normalise quotes to match the same normalisation applied during replacement.
    normalised_content = normalize_quotes(content)
    normalised_old = normalize_quotes(old_string)

    count = count_occurrences(normalised_content, normalised_old)

    cond do
      count == 0 ->
        {:error,
         "old_string not found in file. " <>
           "Make sure the string exists exactly as written, including indentation and whitespace."}

      count > 1 ->
        {:error,
         "old_string matches #{count} locations in the file. " <>
           "Provide more surrounding context to make it unique, " <>
           "or use replace_all: true to replace all occurrences."}

      true ->
        :ok
    end
  end

  defp count_occurrences(_string, ""), do: 0

  defp count_occurrences(string, substring) do
    do_count(string, substring, 0)
  end

  defp do_count(string, substring, acc) do
    case :binary.match(string, substring) do
      :nomatch ->
        acc

      {pos, len} ->
        rest = binary_part(string, pos + len, byte_size(string) - pos - len)
        do_count(rest, substring, acc + 1)
    end
  end

  # ── Replacement ───────────────────────────────────────────────────────────────

  defp perform_replacement(content, old_string, new_string, replace_all) do
    norm_content = normalize_quotes(content)
    norm_old = normalize_quotes(old_string)
    norm_new = normalize_quotes(new_string)

    updated =
      if replace_all do
        String.replace(norm_content, norm_old, norm_new)
      else
        # Replace only the first occurrence.
        case :binary.match(norm_content, norm_old) do
          :nomatch ->
            nil

          {pos, len} ->
            before = binary_part(norm_content, 0, pos)
            after_part = binary_part(norm_content, pos + len, byte_size(norm_content) - pos - len)
            before <> norm_new <> after_part
        end
      end

    if is_nil(updated) do
      {:error,
       "old_string not found after quote normalisation. " <>
         "Ensure the string exists in the file as written."}
    else
      {:ok, updated}
    end
  end

  # ── Quote normalisation ───────────────────────────────────────────────────────

  # Normalises Unicode "smart" quotes to their ASCII equivalents.
  # This allows the model to express replacements without worrying about which
  # quote variant appears in the source file.
  #
  # Matches normalizeQuotes() from src/tools/FileEditTool/utils.ts.
  defp normalize_quotes(str) do
    str
    # LEFT/RIGHT single curly quotes → '
    |> String.replace("\u2018", "'")
    |> String.replace("\u2019", "'")
    # LEFT/RIGHT double curly quotes → "
    |> String.replace("\u201C", "\"")
    |> String.replace("\u201D", "\"")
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
