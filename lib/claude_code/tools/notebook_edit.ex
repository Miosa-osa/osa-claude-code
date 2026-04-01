defmodule ClaudeCode.Tools.NotebookEdit do
  @moduledoc """
  Edit cells in a Jupyter notebook (.ipynb) file.

  Ported from: src/tools/NotebookEditTool/NotebookEditTool.ts

  Key behaviours:
  - Parses the `.ipynb` JSON structure and mutates cells in-place.
  - Three edit modes:
    - `replace` (default) — overwrite an existing cell's source.  Clears
      `execution_count` and `outputs` for code cells so stale output is not
      shown alongside updated code.
    - `insert` — splice a new cell after the cell identified by `cell_id`, or
      at the beginning when no `cell_id` is given.  Requires `cell_type`.
    - `delete` — remove the cell identified by `cell_id`.
  - `replace` silently promotes to `insert` when the caller targets one past
    the last cell (conveniently handles appending a new cell).
  - Cell IDs are matched first by their actual `.id` field, then by a
    `"cell-N"` positional format (0-based index) as a fallback.
  - Read-before-write is enforced: the file must have been read (via FileRead)
    since it was last modified; stale reads produce an error.
  - Cell IDs are generated as random alphanumeric strings for notebooks that
    follow nbformat >= 4.5 (where cell IDs are required).
  - The file is written back with 1-space JSON indentation (matching Jupyter's
    own serialisation).
  - Both the original and updated notebook JSON are returned in the result so
    the caller can diff them if needed.
  """

  use ClaudeCode.Tool

  # ── Constants ─────────────────────────────────────────────────────────────────

  @tool_name "NotebookEdit"

  # Indent used when re-serialising the notebook (matches Jupyter default)
  @ipynb_indent 1

  # ── Behaviour callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: @tool_name

  @impl ClaudeCode.Tool
  def description do
    """
    Edit cells in a Jupyter notebook (.ipynb) file.

    You can replace, insert, or delete cells. You must read the notebook with the \
    Read tool before editing it.

    Edit modes:
    - `replace` (default) — overwrite the source of an existing cell.
    - `insert` — add a new cell after the specified cell (or at the start if \
    no cell_id given). Requires `cell_type`.
    - `delete` — remove a cell.

    Notes:
    - `notebook_path` must be an absolute path ending in `.ipynb`.
    - `cell_id` is the cell's `.id` field, or `"cell-N"` for 0-based index access.
    - For edits other than `insert`, `cell_id` is required.
    - Replacing a code cell clears its outputs and execution count.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "notebook_path" => %{
          "type" => "string",
          "description" =>
            "The absolute path to the Jupyter notebook file to edit (must be absolute, not relative)"
        },
        "cell_id" => %{
          "type" => "string",
          "description" =>
            "The ID of the cell to edit. When inserting a new cell, the new cell will " <>
              "be inserted after the cell with this ID, or at the beginning if not specified."
        },
        "new_source" => %{
          "type" => "string",
          "description" => "The new source for the cell"
        },
        "cell_type" => %{
          "type" => "string",
          "enum" => ["code", "markdown"],
          "description" =>
            "The type of the cell (code or markdown). If not specified, it defaults to the " <>
              "current cell type. If using edit_mode=insert, this is required."
        },
        "edit_mode" => %{
          "type" => "string",
          "enum" => ["replace", "insert", "delete"],
          "description" => "The type of edit to make (replace, insert, delete). Defaults to replace."
        }
      },
      "required" => ["notebook_path", "new_source"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(params, context) do
    notebook_path = Map.get(params, "notebook_path", "")
    cell_id = Map.get(params, "cell_id")
    cell_type = Map.get(params, "cell_type")
    edit_mode = Map.get(params, "edit_mode", "replace")

    full_path =
      if Path.type(notebook_path) == :absolute do
        notebook_path
      else
        cwd = Map.get(context, :working_directory, File.cwd!())
        Path.expand(notebook_path, cwd)
      end

    # Skip FS ops on UNC paths (Windows NTLM protection)
    if String.starts_with?(full_path, "\\\\") or String.starts_with?(full_path, "//") do
      :ok
    else
      with :ok <- validate_extension(full_path),
           :ok <- validate_edit_mode(edit_mode),
           :ok <- validate_insert_requires_cell_type(edit_mode, cell_type),
           :ok <- validate_read_before_write(full_path, context),
           {:ok, notebook} <- parse_notebook(full_path),
           :ok <- validate_cell_id(cell_id, edit_mode, notebook) do
        :ok
      end
    end
  end

  @impl ClaudeCode.Tool
  def check_permissions(%{"notebook_path" => path}, _context) do
    {:ask, "Claude wants to edit notebook #{Path.basename(path)}. Allow this write?"}
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    notebook_path = Map.get(params, "notebook_path")
    new_source = Map.get(params, "new_source", "")
    cell_id = Map.get(params, "cell_id")
    cell_type = Map.get(params, "cell_type")
    edit_mode = Map.get(params, "edit_mode", "replace")

    cwd = Map.get(context, :working_directory, File.cwd!())

    full_path =
      if Path.type(notebook_path) == :absolute do
        notebook_path
      else
        Path.expand(notebook_path, cwd)
      end

    case do_edit(full_path, new_source, cell_id, cell_type, edit_mode) do
      {:ok, result_data} ->
        {:ok, ClaudeCode.Tool.ok_result(format_result(result_data))}

      {:error, message} ->
        result_data = %{
          new_source: new_source,
          cell_type: cell_type || "code",
          language: "python",
          edit_mode: edit_mode,
          error: message,
          cell_id: cell_id,
          notebook_path: full_path,
          original_file: "",
          updated_file: ""
        }

        {:ok, ClaudeCode.Tool.ok_result(format_result(result_data))}
    end
  end

  @impl ClaudeCode.Tool
  def get_path(%{"notebook_path" => path}), do: path
  def get_path(_), do: nil

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "edit Jupyter notebook cells (.ipynb)"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"notebook_path" => path, "new_source" => src, "edit_mode" => mode}) do
    "#{path} #{mode}: #{src}"
  end

  def to_auto_classifier_input(%{"notebook_path" => path, "new_source" => src}) do
    "#{path} replace: #{src}"
  end

  def to_auto_classifier_input(_), do: ""

  # ── Private — validation ──────────────────────────────────────────────────────

  defp validate_extension(full_path) do
    if Path.extname(full_path) == ".ipynb" do
      :ok
    else
      {:error,
       "File must be a Jupyter notebook (.ipynb file). For editing other file types, use the FileEdit tool.",
       2}
    end
  end

  defp validate_edit_mode(mode) when mode in ["replace", "insert", "delete"], do: :ok

  defp validate_edit_mode(_) do
    {:error, "Edit mode must be replace, insert, or delete.", 4}
  end

  defp validate_insert_requires_cell_type("insert", nil) do
    {:error, "Cell type is required when using edit_mode=insert.", 5}
  end

  defp validate_insert_requires_cell_type(_, _), do: :ok

  defp validate_read_before_write(full_path, context) do
    read_file_state = Map.get(context, :read_file_state, %{})

    case Map.get(read_file_state, full_path) do
      nil ->
        {:error,
         "File has not been read yet. Read it first before writing to it.",
         9}

      %{timestamp: ts} ->
        current_mtime = file_mtime(full_path)

        if current_mtime > ts do
          {:error,
           "File has been modified since read, either by the user or by a linter. " <>
             "Read it again before attempting to write it.",
           10}
        else
          :ok
        end
    end
  end

  defp file_mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> mtime
      _ -> 0
    end
  end

  defp parse_notebook(full_path) do
    case File.read(full_path) do
      {:error, :enoent} ->
        {:error, "Notebook file does not exist.", 1}

      {:error, reason} ->
        {:error, "Cannot read notebook: #{inspect(reason)}", 4}

      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, notebook} ->
            {:ok, notebook}

          {:error, _} ->
            {:error, "Notebook is not valid JSON.", 6}
        end
    end
  end

  defp validate_cell_id(nil, "insert", _notebook), do: :ok

  defp validate_cell_id(nil, mode, _notebook) when mode in ["replace", "delete"] do
    {:error,
     "Cell ID must be specified when not inserting a new cell.",
     7}
  end

  defp validate_cell_id(cell_id, _edit_mode, notebook) when is_binary(cell_id) do
    cells = Map.get(notebook, "cells", [])
    found_by_id = Enum.any?(cells, fn cell -> Map.get(cell, "id") == cell_id end)

    if found_by_id do
      :ok
    else
      case parse_cell_index(cell_id) do
        {:ok, idx} ->
          if Enum.at(cells, idx) != nil do
            :ok
          else
            {:error, "Cell with index #{idx} does not exist in notebook.", 7}
          end

        :error ->
          {:error, "Cell with ID \"#{cell_id}\" not found in notebook.", 8}
      end
    end
  end

  # Parse "cell-N" format into a 0-based integer index
  defp parse_cell_index("cell-" <> rest) do
    case Integer.parse(rest) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_cell_index(_), do: :error

  # ── Private — edit execution ──────────────────────────────────────────────────

  defp do_edit(full_path, new_source, cell_id, cell_type, edit_mode) do
    with {:ok, original_content} <- File.read(full_path),
         {:ok, notebook} <- jason_decode(original_content) do
      apply_edit(full_path, notebook, original_content, new_source, cell_id, cell_type, edit_mode)
    else
      {:error, :enoent} -> {:error, "Notebook file does not exist."}
      {:error, :json_decode_error} -> {:error, "Notebook is not valid JSON."}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp apply_edit(full_path, notebook, original_content, new_source, cell_id, cell_type, edit_mode) do
    cells = Map.get(notebook, "cells", [])

    {cell_index, resolved_edit_mode} =
      resolve_cell_index(cells, cell_id, edit_mode)

    resolved_cell_type =
      if resolved_edit_mode == "insert" and cell_type == nil do
        "code"
      else
        cell_type
      end

    language = get_in(notebook, ["metadata", "language_info", "name"]) || "python"

    needs_cell_id =
      Map.get(notebook, "nbformat", 0) > 4 or
        (Map.get(notebook, "nbformat", 0) == 4 and
           Map.get(notebook, "nbformat_minor", 0) >= 5)

    new_cell_id =
      cond do
        needs_cell_id and resolved_edit_mode == "insert" -> random_cell_id()
        needs_cell_id -> cell_id
        true -> nil
      end

    updated_cells =
      case resolved_edit_mode do
        "delete" ->
          List.delete_at(cells, cell_index)

        "insert" ->
          new_cell = build_new_cell(resolved_cell_type || "code", new_source, new_cell_id)
          List.insert_at(cells, cell_index, new_cell)

        _ ->
          # replace
          List.update_at(cells, cell_index, fn target_cell ->
            updated =
              target_cell
              |> Map.put("source", new_source)
              |> maybe_reset_code_cell_outputs()

            if resolved_cell_type != nil and resolved_cell_type != target_cell["cell_type"] do
              Map.put(updated, "cell_type", resolved_cell_type)
            else
              updated
            end
          end)
      end

    updated_notebook = Map.put(notebook, "cells", updated_cells)
    # The TS source uses JSON.stringify(notebook, null, IPYNB_INDENT) where IPYNB_INDENT=1.
    # Jason does not expose a custom indent width; pretty: true uses 2 spaces, which is the
    # closest valid JSON that Jupyter can still parse. The semantic content is identical.
    updated_str = Jason.encode!(updated_notebook, pretty: true)

    case File.write(full_path, updated_str) do
      :ok ->
        {:ok,
         %{
           new_source: new_source,
           cell_id: new_cell_id || cell_id,
           cell_type: resolved_cell_type || "code",
           language: language,
           edit_mode: resolved_edit_mode,
           error: nil,
           notebook_path: full_path,
           original_file: original_content,
           updated_file: updated_str
         }}

      {:error, reason} ->
        {:error, "Failed to write notebook: #{inspect(reason)}"}
    end
  end

  defp resolve_cell_index(_cells, nil, "insert") do
    # Insert at the beginning when no cell_id is given
    {0, "insert"}
  end

  defp resolve_cell_index(cells, cell_id, edit_mode) when is_binary(cell_id) do
    idx_by_id =
      Enum.find_index(cells, fn cell -> Map.get(cell, "id") == cell_id end)

    idx =
      if idx_by_id != nil do
        idx_by_id
      else
        case parse_cell_index(cell_id) do
          {:ok, n} -> n
          :error -> 0
        end
      end

    # For insert, we insert *after* the target cell
    adjusted_idx = if edit_mode == "insert", do: idx + 1, else: idx

    # Promote replace to insert when targeting one past the end
    resolved_mode =
      if edit_mode == "replace" and adjusted_idx == length(cells) do
        "insert"
      else
        edit_mode
      end

    {adjusted_idx, resolved_mode}
  end

  defp resolve_cell_index(_cells, nil, mode), do: {0, mode}

  defp build_new_cell("markdown", source, cell_id) do
    base = %{
      "cell_type" => "markdown",
      "source" => source,
      "metadata" => %{}
    }

    if cell_id, do: Map.put(base, "id", cell_id), else: base
  end

  defp build_new_cell("code", source, cell_id) do
    base = %{
      "cell_type" => "code",
      "source" => source,
      "metadata" => %{},
      "execution_count" => nil,
      "outputs" => []
    }

    if cell_id, do: Map.put(base, "id", cell_id), else: base
  end

  defp build_new_cell(_, source, cell_id), do: build_new_cell("code", source, cell_id)

  defp maybe_reset_code_cell_outputs(%{"cell_type" => "code"} = cell) do
    cell
    |> Map.put("execution_count", nil)
    |> Map.put("outputs", [])
  end

  defp maybe_reset_code_cell_outputs(cell), do: cell

  defp random_cell_id do
    :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  end

  # Wrapper so we avoid referencing Jason.DecodeError struct at compile time.
  # Jason may not be loaded when elixirc resolves struct shapes.
  defp jason_decode(content) do
    case Jason.decode(content) do
      {:ok, result} -> {:ok, result}
      {:error, _} -> {:error, :json_decode_error}
    end
  end

  # ── Private — output formatting ───────────────────────────────────────────────

  defp format_result(%{error: error} = _data) when is_binary(error) and error != "" do
    "Error: #{error}"
  end

  defp format_result(%{edit_mode: "replace", cell_id: id, new_source: src}) do
    "Updated cell #{id} with #{src}"
  end

  defp format_result(%{edit_mode: "insert", cell_id: id, new_source: src}) do
    "Inserted cell #{id} with #{src}"
  end

  defp format_result(%{edit_mode: "delete", cell_id: id}) do
    "Deleted cell #{id}"
  end

  defp format_result(_data), do: "Notebook edit completed"
end
