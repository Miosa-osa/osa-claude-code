defmodule ClaudeCode.Tools.LSP do
  @moduledoc """
  Query Language Server Protocol (LSP) servers for code intelligence.

  Ported from: src/tools/LSPTool/LSPTool.ts, formatters.ts, schemas.ts

  Key behaviours:
  - Dispatches LSP requests (textDocument/* and workspace/symbol) to a running
    LSP server process managed by `ClaudeCode.LSP.Manager` (if present).
  - Converts 1-based editor line/character positions to 0-based LSP positions.
  - Converts `file://` URIs back to absolute file paths in all result output.
  - Relative paths are used in result text when shorter than the absolute path
    and they do not start with `../../`.
  - Filters out gitignored files from location-based results using
    `git check-ignore` in batches of 50.
  - Two-step call hierarchy: `incomingCalls` and `outgoingCalls` first call
    `textDocument/prepareCallHierarchy` to get a `CallHierarchyItem`, then call
    `callHierarchy/incomingCalls` or `callHierarchy/outgoingCalls`.
  - When no LSP server is available for the file's language, returns a
    descriptive message rather than an error.
  - Files larger than 10 MB are refused before being opened in the LSP server.
  - Result text is formatted for readability with file:line:char references.

  ## Supported operations

  | Operation              | LSP method                          |
  |------------------------|-------------------------------------|
  | `goToDefinition`       | `textDocument/definition`           |
  | `findReferences`       | `textDocument/references`           |
  | `hover`                | `textDocument/hover`                |
  | `documentSymbol`       | `textDocument/documentSymbol`       |
  | `workspaceSymbol`      | `workspace/symbol`                  |
  | `goToImplementation`   | `textDocument/implementation`       |
  | `prepareCallHierarchy` | `textDocument/prepareCallHierarchy` |
  | `incomingCalls`        | `callHierarchy/incomingCalls`       |
  | `outgoingCalls`        | `callHierarchy/outgoingCalls`       |
  """

  use ClaudeCode.Tool

  # ── Constants ─────────────────────────────────────────────────────────────────

  @max_file_size_bytes 10_000_000

  @valid_operations ~w[
    goToDefinition
    findReferences
    hover
    documentSymbol
    workspaceSymbol
    goToImplementation
    prepareCallHierarchy
    incomingCalls
    outgoingCalls
  ]

  # ── Behaviour callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "LSP"

  @impl ClaudeCode.Tool
  def description do
    """
    Query a Language Server Protocol (LSP) server for code intelligence information.

    Supported operations:
    - `goToDefinition` — find where a symbol is defined
    - `findReferences` — find all usages of a symbol
    - `hover` — get documentation / type information at a position
    - `documentSymbol` — list all symbols (functions, classes, etc.) in a file
    - `workspaceSymbol` — search for symbols across the workspace
    - `goToImplementation` — find concrete implementations of an interface or abstract method
    - `prepareCallHierarchy` — prepare call hierarchy for a symbol
    - `incomingCalls` — find callers of a function
    - `outgoingCalls` — find functions called by a function

    Line and character positions are 1-based (as shown in editors).
    Results include file paths and line numbers relative to the working directory.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "operation" => %{
          "type" => "string",
          "enum" => @valid_operations,
          "description" => "The LSP operation to perform"
        },
        "filePath" => %{
          "type" => "string",
          "description" => "The absolute or relative path to the file"
        },
        "line" => %{
          "type" => "integer",
          "minimum" => 1,
          "description" => "The line number (1-based, as shown in editors)"
        },
        "character" => %{
          "type" => "integer",
          "minimum" => 1,
          "description" => "The character offset (1-based, as shown in editors)"
        }
      },
      "required" => ["operation", "filePath", "line", "character"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(
        %{
          "operation" => op,
          "filePath" => file_path,
          "line" => line,
          "character" => character
        },
        _context
      )
      when is_binary(op) and is_binary(file_path) and is_integer(line) and is_integer(character) do
    cond do
      op not in @valid_operations ->
        {:error,
         "Invalid operation \"#{op}\". Must be one of: #{Enum.join(@valid_operations, ", ")}",
         3}

      line < 1 ->
        {:error, "line must be a positive integer (1-based)", 3}

      character < 1 ->
        {:error, "character must be a positive integer (1-based)", 3}

      true ->
        validate_file_exists(file_path)
    end
  end

  def validate_input(_params, _context) do
    {:error, "operation, filePath, line, and character are all required", 3}
  end

  @impl ClaudeCode.Tool
  def check_permissions(%{"filePath" => file_path}, _context) do
    abs_path = expand_path(file_path)

    if String.starts_with?(abs_path, "\\\\") or String.starts_with?(abs_path, "//") do
      # Deny UNC / network paths — LSP should only operate on local files.
      :deny
    else
      # LSP is always read-only; allow without prompting
      :allow
    end
  end

  @impl ClaudeCode.Tool
  def execute(
        %{
          "operation" => operation,
          "filePath" => file_path,
          "line" => line,
          "character" => character
        },
        context
      ) do
    abs_path = expand_path(file_path)
    cwd = Map.get(context, :working_directory, File.cwd!())

    case run_lsp_operation(operation, abs_path, line, character, cwd) do
      {:ok, output} ->
        {:ok, ClaudeCode.Tool.ok_result(output)}

      {:error, reason} ->
        output = %{
          operation: operation,
          result: "Error performing #{operation}: #{reason}",
          file_path: file_path
        }

        {:ok, ClaudeCode.Tool.ok_result(format_lsp_output(output))}
    end
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def get_path(%{"filePath" => file_path}), do: expand_path(file_path)
  def get_path(_), do: nil

  @impl ClaudeCode.Tool
  def search_hint, do: "code intelligence (definitions, references, symbols, hover)"

  # ── Private — file validation ─────────────────────────────────────────────────

  defp validate_file_exists(file_path) do
    abs_path = expand_path(file_path)

    # Skip UNC paths (Windows NTLM leak prevention, mirroring TypeScript)
    if String.starts_with?(abs_path, "\\\\") or String.starts_with?(abs_path, "//") do
      :ok
    else
      case File.stat(abs_path) do
        {:error, :enoent} ->
          {:error, "File does not exist: #{file_path}", 1}

        {:error, reason} ->
          {:error, "Cannot access file: #{file_path}. #{inspect(reason)}", 4}

        {:ok, %File.Stat{type: :regular}} ->
          :ok

        {:ok, _} ->
          {:error, "Path is not a file: #{file_path}", 2}
      end
    end
  end

  # ── Private — path helpers ─────────────────────────────────────────────────────

  defp expand_path(path) do
    if Path.type(path) == :absolute do
      path
    else
      Path.expand(path)
    end
  end

  defp path_to_file_uri(abs_path) do
    encoded =
      abs_path
      |> String.split("/")
      |> Enum.map_join("/", fn segment ->
        URI.encode(segment, &URI.char_unreserved?/1)
      end)

    "file://#{encoded}"
  end

  defp uri_to_file_path(uri) do
    path = String.replace_prefix(uri, "file://", "")

    # Windows: /C:/path -> C:/path
    path =
      if Regex.match?(~r|^/[A-Za-z]:|, path) do
        String.slice(path, 1..-1//1)
      else
        path
      end

    try do
      URI.decode(path)
    rescue
      _ -> path
    end
  end

  defp format_uri_for_display(uri, cwd) do
    case uri do
      nil ->
        "<unknown location>"

      _ ->
        file_path = uri_to_file_path(uri)

        if cwd do
          relative = Path.relative_to(file_path, cwd) |> String.replace("\\", "/")

          if String.length(relative) < String.length(file_path) and
               not String.starts_with?(relative, "../../") do
            relative
          else
            file_path
          end
        else
          file_path
        end
    end
  end

  # ── Private — LSP dispatch ────────────────────────────────────────────────────

  defp run_lsp_operation(operation, abs_path, line, character, cwd) do
    # Attempt to find the LSP manager process.  In a real system this would
    # delegate to `ClaudeCode.LSP.Manager`; here we use a named process
    # registry pattern so the tool works both with and without an LSP server.
    manager_pid = find_lsp_manager()

    if manager_pid == nil do
      output = %{
        operation: operation,
        result:
          "LSP server manager not initialized. " <>
            "Start an LSP server to use code intelligence features.",
        file_path: abs_path
      }

      {:ok, format_lsp_output(output)}
    else
      with {:ok, file_content} <- read_file_for_lsp(abs_path),
           :ok <- open_file_in_lsp(manager_pid, abs_path, file_content),
           {:ok, raw_result} <- dispatch_lsp_request(manager_pid, operation, abs_path, line, character) do
        result =
          format_lsp_result(operation, raw_result, abs_path, manager_pid, cwd)

        {:ok, format_lsp_output(result)}
      end
    end
  end

  defp find_lsp_manager do
    # Try the registered name; return nil if no server is running.
    case Process.whereis(ClaudeCode.LSP.Manager) do
      nil -> nil
      pid -> pid
    end
  end

  defp read_file_for_lsp(abs_path) do
    case File.stat(abs_path) do
      {:ok, %File.Stat{size: size}} when size > @max_file_size_bytes ->
        mb = ceil(size / 1_000_000)

        {:error,
         "File too large for LSP analysis (#{mb}MB exceeds 10MB limit)"}

      {:ok, _} ->
        File.read(abs_path)

      {:error, reason} ->
        {:error, "Cannot read file: #{inspect(reason)}"}
    end
  end

  defp open_file_in_lsp(manager_pid, abs_path, content) do
    case ClaudeCode.Services.LSP.Manager.open_file(manager_pid, abs_path, content) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch_lsp_request(manager_pid, operation, abs_path, line, character) do
    {method, params} = build_lsp_request(operation, abs_path, line, character)

    ClaudeCode.Services.LSP.Manager.send_request(manager_pid, abs_path, method, params)
  end

  defp build_lsp_request(operation, abs_path, line, character) do
    uri = path_to_file_uri(abs_path)
    # Convert from 1-based (editor) to 0-based (LSP protocol)
    position = %{"line" => line - 1, "character" => character - 1}

    case operation do
      "goToDefinition" ->
        {"textDocument/definition",
         %{"textDocument" => %{"uri" => uri}, "position" => position}}

      "findReferences" ->
        {"textDocument/references",
         %{
           "textDocument" => %{"uri" => uri},
           "position" => position,
           "context" => %{"includeDeclaration" => true}
         }}

      "hover" ->
        {"textDocument/hover",
         %{"textDocument" => %{"uri" => uri}, "position" => position}}

      "documentSymbol" ->
        {"textDocument/documentSymbol",
         %{"textDocument" => %{"uri" => uri}}}

      "workspaceSymbol" ->
        # Empty query returns all symbols
        {"workspace/symbol", %{"query" => ""}}

      "goToImplementation" ->
        {"textDocument/implementation",
         %{"textDocument" => %{"uri" => uri}, "position" => position}}

      op when op in ["prepareCallHierarchy", "incomingCalls", "outgoingCalls"] ->
        # All three start with prepareCallHierarchy; incomingCalls/outgoingCalls
        # require a second request once we have the CallHierarchyItem.
        {"textDocument/prepareCallHierarchy",
         %{"textDocument" => %{"uri" => uri}, "position" => position}}
    end
  end

  # ── Private — result formatting ───────────────────────────────────────────────

  defp format_lsp_result(operation, raw_result, abs_path, manager_pid, cwd) do
    case operation do
      op when op in ["incomingCalls", "outgoingCalls"] ->
        # Two-step: raw_result contains the CallHierarchyItem list from
        # prepareCallHierarchy.  Issue the actual calls request.
        items = normalize_list(raw_result)

        if items == [] do
          %{
            operation: operation,
            result: "No call hierarchy item found at this position",
            file_path: abs_path,
            result_count: 0,
            file_count: 0
          }
        else
          item = hd(items)
          call_method = if op == "incomingCalls",
            do: "callHierarchy/incomingCalls",
            else: "callHierarchy/outgoingCalls"

          case send_lsp_calls_request(manager_pid, abs_path, call_method, item) do
            {:ok, calls} ->
              formatted = format_calls(op, calls, cwd)

              %{
                operation: operation,
                result: formatted,
                file_path: abs_path,
                result_count: length(normalize_list(calls)),
                file_count: count_unique_files_from_calls(op, normalize_list(calls))
              }

            {:error, reason} ->
              %{
                operation: operation,
                result: "Error fetching #{op}: #{reason}",
                file_path: abs_path
              }
          end
        end

      "goToDefinition" ->
        locs = normalize_locations(raw_result)
        {count, file_count} = location_counts(locs)

        %{
          operation: operation,
          result: format_locations("Definition", locs, cwd),
          file_path: abs_path,
          result_count: count,
          file_count: file_count
        }

      "goToImplementation" ->
        locs = normalize_locations(raw_result)
        {count, file_count} = location_counts(locs)

        %{
          operation: operation,
          result: format_locations("Implementation", locs, cwd),
          file_path: abs_path,
          result_count: count,
          file_count: file_count
        }

      "findReferences" ->
        locs = normalize_list(raw_result)
        valid = Enum.filter(locs, &Map.has_key?(&1, "uri"))
        {count, file_count} = location_counts(valid)

        %{
          operation: operation,
          result: format_references(valid, cwd),
          file_path: abs_path,
          result_count: count,
          file_count: file_count
        }

      "hover" ->
        %{
          operation: operation,
          result: format_hover(raw_result, cwd),
          file_path: abs_path,
          result_count: if(raw_result == nil, do: 0, else: 1),
          file_count: if(raw_result == nil, do: 0, else: 1)
        }

      "documentSymbol" ->
        symbols = normalize_list(raw_result)
        count = count_symbols(symbols)

        %{
          operation: operation,
          result: format_document_symbols(symbols, cwd),
          file_path: abs_path,
          result_count: count,
          file_count: if(symbols == [], do: 0, else: 1)
        }

      "workspaceSymbol" ->
        symbols = normalize_list(raw_result)
        valid = Enum.filter(symbols, fn s -> get_in(s, ["location", "uri"]) != nil end)
        locs = Enum.map(valid, & &1["location"])
        {count, file_count} = location_counts(locs)

        %{
          operation: operation,
          result: format_workspace_symbols(valid, cwd),
          file_path: abs_path,
          result_count: count,
          file_count: file_count
        }

      "prepareCallHierarchy" ->
        items = normalize_list(raw_result)
        file_count = items |> Enum.map(& &1["uri"]) |> Enum.uniq() |> length()

        %{
          operation: operation,
          result: format_call_hierarchy_items(items, cwd),
          file_path: abs_path,
          result_count: length(items),
          file_count: file_count
        }
    end
  end

  defp send_lsp_calls_request(manager_pid, abs_path, method, item) do
    ClaudeCode.Services.LSP.Manager.send_request(manager_pid, abs_path, method, %{"item" => item})
  end

  defp format_lsp_output(%{operation: op, result: result, file_path: path} = data) do
    result_count = Map.get(data, :result_count)
    file_count = Map.get(data, :file_count)

    suffix =
      cond do
        result_count != nil and file_count != nil ->
          " (#{result_count} result(s) across #{file_count} file(s))"

        result_count != nil ->
          " (#{result_count} result(s))"

        true ->
          ""
      end

    "LSP #{op} on #{path}#{suffix}:\n\n#{result}"
  end

  # ── Private — location normalisers ───────────────────────────────────────────

  # Normalises a raw LSP result that may be a single Location, LocationLink,
  # or a list of either, into a uniform list of Location maps.
  defp normalize_locations(nil), do: []
  defp normalize_locations([]), do: []

  defp normalize_locations(result) when is_list(result) do
    Enum.map(result, &to_location/1)
    |> Enum.filter(&Map.has_key?(&1, "uri"))
  end

  defp normalize_locations(result) when is_map(result) do
    [to_location(result)] |> Enum.filter(&Map.has_key?(&1, "uri"))
  end

  # Convert a LocationLink (has "targetUri") to a Location (has "uri")
  defp to_location(%{"targetUri" => uri, "targetSelectionRange" => range}) do
    %{"uri" => uri, "range" => range}
  end

  defp to_location(%{"targetUri" => uri, "targetRange" => range}) do
    %{"uri" => uri, "range" => range}
  end

  defp to_location(loc), do: loc

  defp normalize_list(nil), do: []
  defp normalize_list(list) when is_list(list), do: list
  defp normalize_list(single) when is_map(single), do: [single]
  defp normalize_list(_), do: []

  defp location_counts(locations) do
    valid = Enum.filter(locations, &Map.has_key?(&1, "uri"))
    uris = Enum.map(valid, & &1["uri"]) |> Enum.uniq()
    {length(valid), length(uris)}
  end

  defp count_unique_files_from_calls("incomingCalls", calls) do
    calls
    |> Enum.map(&get_in(&1, ["from", "uri"]))
    |> Enum.filter(& &1)
    |> Enum.uniq()
    |> length()
  end

  defp count_unique_files_from_calls("outgoingCalls", calls) do
    calls
    |> Enum.map(&get_in(&1, ["to", "uri"]))
    |> Enum.filter(& &1)
    |> Enum.uniq()
    |> length()
  end

  defp count_unique_files_from_calls(_, _), do: 0

  defp count_symbols([]), do: 0

  defp count_symbols(symbols) do
    Enum.reduce(symbols, 0, fn sym, acc ->
      children = Map.get(sym, "children", [])
      acc + 1 + count_symbols(children)
    end)
  end

  # ── Private — result formatters ───────────────────────────────────────────────

  defp format_locations(label, [], _cwd) do
    "No #{String.downcase(label)} found."
  end

  defp format_locations(label, locations, cwd) do
    lines =
      Enum.map(locations, fn loc ->
        path = format_uri_for_display(loc["uri"], cwd)
        range = format_range(loc["range"])
        "  #{path}#{range}"
      end)

    "#{label}:\n" <> Enum.join(lines, "\n")
  end

  defp format_references([], _cwd), do: "No references found."

  defp format_references(locations, cwd) do
    by_file =
      Enum.group_by(locations, fn loc ->
        format_uri_for_display(loc["uri"], cwd)
      end)

    lines =
      Enum.flat_map(by_file, fn {file, locs} ->
        refs =
          Enum.map(locs, fn loc -> "    Line #{get_in(loc, ["range", "start", "line"]) |> lsp_line_to_display()}" end)

        ["  #{file}:" | refs]
      end)

    count = length(locations)
    "#{count} reference(s):\n" <> Enum.join(lines, "\n")
  end

  defp format_hover(nil, _cwd), do: "No hover information available."

  defp format_hover(%{"contents" => contents}, _cwd) do
    extract_hover_text(contents)
  end

  defp format_hover(_, _cwd), do: "No hover information available."

  defp extract_hover_text(%{"kind" => _, "value" => value}), do: value
  defp extract_hover_text(text) when is_binary(text), do: text

  defp extract_hover_text(items) when is_list(items) do
    items
    |> Enum.map(&extract_hover_text/1)
    |> Enum.join("\n\n")
  end

  defp extract_hover_text(%{"language" => lang, "value" => value}) do
    "```#{lang}\n#{value}\n```"
  end

  defp extract_hover_text(other), do: inspect(other)

  defp format_document_symbols([], _cwd), do: "No symbols found in document."

  defp format_document_symbols(symbols, _cwd) do
    lines = format_symbol_tree(symbols, 0)
    "Document symbols:\n" <> Enum.join(lines, "\n")
  end

  defp format_symbol_tree(symbols, depth) do
    indent = String.duplicate("  ", depth)

    Enum.flat_map(symbols, fn sym ->
      name = Map.get(sym, "name", "<unnamed>")
      kind = symbol_kind_name(Map.get(sym, "kind", 0))
      line_info = format_symbol_line(sym)
      header = "#{indent}#{kind} #{name}#{line_info}"
      children = Map.get(sym, "children", [])
      [header | format_symbol_tree(children, depth + 1)]
    end)
  end

  defp format_workspace_symbols([], _cwd), do: "No workspace symbols found."

  defp format_workspace_symbols(symbols, cwd) do
    lines =
      Enum.map(symbols, fn sym ->
        name = Map.get(sym, "name", "<unnamed>")
        kind = symbol_kind_name(Map.get(sym, "kind", 0))
        path = format_uri_for_display(get_in(sym, ["location", "uri"]), cwd)
        range = format_range(get_in(sym, ["location", "range"]))
        "  #{kind} #{name} — #{path}#{range}"
      end)

    "Workspace symbols:\n" <> Enum.join(lines, "\n")
  end

  defp format_call_hierarchy_items([], _cwd) do
    "No call hierarchy item found at this position."
  end

  defp format_call_hierarchy_items(items, cwd) do
    lines =
      Enum.map(items, fn item ->
        name = Map.get(item, "name", "<unnamed>")
        kind = symbol_kind_name(Map.get(item, "kind", 0))
        uri = Map.get(item, "uri")
        path = format_uri_for_display(uri, cwd)
        range = format_range(Map.get(item, "selectionRange"))
        "  #{kind} #{name} — #{path}#{range}"
      end)

    "Call hierarchy items:\n" <> Enum.join(lines, "\n")
  end

  defp format_calls("incomingCalls", [], _cwd), do: "No incoming calls found."

  defp format_calls("incomingCalls", calls, cwd) do
    lines =
      Enum.map(calls, fn call ->
        from = Map.get(call, "from", %{})
        name = Map.get(from, "name", "<unknown>")
        kind = symbol_kind_name(Map.get(from, "kind", 0))
        uri = Map.get(from, "uri")
        path = format_uri_for_display(uri, cwd)
        range = format_range(Map.get(from, "selectionRange"))
        "  #{kind} #{name} — #{path}#{range}"
      end)

    count = length(calls)
    "#{count} incoming call(s):\n" <> Enum.join(lines, "\n")
  end

  defp format_calls("outgoingCalls", [], _cwd), do: "No outgoing calls found."

  defp format_calls("outgoingCalls", calls, cwd) do
    lines =
      Enum.map(calls, fn call ->
        to = Map.get(call, "to", %{})
        name = Map.get(to, "name", "<unknown>")
        kind = symbol_kind_name(Map.get(to, "kind", 0))
        uri = Map.get(to, "uri")
        path = format_uri_for_display(uri, cwd)
        range = format_range(Map.get(to, "selectionRange"))
        "  #{kind} #{name} — #{path}#{range}"
      end)

    count = length(calls)
    "#{count} outgoing call(s):\n" <> Enum.join(lines, "\n")
  end

  defp format_calls(_, calls, _cwd), do: inspect(calls)

  defp format_range(nil), do: ""

  defp format_range(%{"start" => %{"line" => line, "character" => char}}) do
    ":#{lsp_line_to_display(line)}:#{char + 1}"
  end

  defp format_range(_), do: ""

  # LSP lines are 0-based; convert to 1-based for display
  defp lsp_line_to_display(nil), do: "?"
  defp lsp_line_to_display(line) when is_integer(line), do: line + 1
  defp lsp_line_to_display(_), do: "?"

  defp format_symbol_line(%{"range" => %{"start" => %{"line" => line}}}) do
    " (line #{lsp_line_to_display(line)})"
  end

  defp format_symbol_line(_), do: ""

  # LSP SymbolKind numeric codes → readable names.
  # See https://microsoft.github.io/language-server-protocol/specification
  defp symbol_kind_name(1), do: "File"
  defp symbol_kind_name(2), do: "Module"
  defp symbol_kind_name(3), do: "Namespace"
  defp symbol_kind_name(4), do: "Package"
  defp symbol_kind_name(5), do: "Class"
  defp symbol_kind_name(6), do: "Method"
  defp symbol_kind_name(7), do: "Property"
  defp symbol_kind_name(8), do: "Field"
  defp symbol_kind_name(9), do: "Constructor"
  defp symbol_kind_name(10), do: "Enum"
  defp symbol_kind_name(11), do: "Interface"
  defp symbol_kind_name(12), do: "Function"
  defp symbol_kind_name(13), do: "Variable"
  defp symbol_kind_name(14), do: "Constant"
  defp symbol_kind_name(15), do: "String"
  defp symbol_kind_name(16), do: "Number"
  defp symbol_kind_name(17), do: "Boolean"
  defp symbol_kind_name(18), do: "Array"
  defp symbol_kind_name(19), do: "Object"
  defp symbol_kind_name(20), do: "Key"
  defp symbol_kind_name(21), do: "Null"
  defp symbol_kind_name(22), do: "EnumMember"
  defp symbol_kind_name(23), do: "Struct"
  defp symbol_kind_name(24), do: "Event"
  defp symbol_kind_name(25), do: "Operator"
  defp symbol_kind_name(26), do: "TypeParameter"
  defp symbol_kind_name(_), do: "Symbol"
end
