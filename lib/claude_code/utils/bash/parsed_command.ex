defmodule ClaudeCode.Utils.Bash.ParsedCommand do
  @moduledoc """
  Parsed command interface and implementations.

  Ported from `src/utils/bash/ParsedCommand.ts`.

  Provides two implementations of the `IParsedCommand` behaviour:

  * `TreeSitterParsedCommand` — built from the native AST, supports accurate
    quote-aware pipe segment extraction and output redirection stripping.
  * `RegexParsedCommand` — legacy fallback using `Commands.split_command_with_operators/1`.

  The public API is the `ParsedCommand` module with a single function:
  `parse/1` — returns an `IParsedCommand` implementation or `nil`.

  ## Key design notes

  * Tree-sitter's `start_index`/`end_index` are UTF-8 **byte** offsets. String
    slicing uses byte-level operations (`:binary.part/3`) to correctly handle
    multibyte Unicode characters.
  * A 1-entry "last command" cache avoids redundant parses when callers invoke
    `parse/1` multiple times with the same string.
  * When tree-sitter is unavailable (parser returns `nil`), the legacy
    `RegexParsedCommand` is returned instead.

  ## Output redirections

  Only `>` and `>>` redirections targeting a `word` node (i.e. a file path)
  are extracted. `>&` and FD-to-FD redirections are ignored.
  """

  alias ClaudeCode.Utils.Bash.Commands
  alias ClaudeCode.Utils.Bash.Node
  alias ClaudeCode.Utils.Bash.Parser
  alias ClaudeCode.Utils.Bash.TreeSitterAnalysis

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type output_redirection :: %{
          target: String.t(),
          operator: :gt | :gtgt
        }

  @type t :: %{
          original_command: String.t(),
          impl: :tree_sitter | :regex
        }

  # ---------------------------------------------------------------------------
  # Public "namespace" API (matching TypeScript `ParsedCommand.parse(command)`)
  # ---------------------------------------------------------------------------

  defmodule IParsedCommand do
    @moduledoc """
    Behaviour for parsed shell command implementations.
    """

    @callback original_command(t :: term()) :: String.t()
    @callback to_string(t :: term()) :: String.t()
    @callback get_pipe_segments(t :: term()) :: [String.t()]
    @callback without_output_redirections(t :: term()) :: String.t()
    @callback get_output_redirections(t :: term()) :: [ClaudeCode.Utils.Bash.ParsedCommand.output_redirection()]
    @callback get_tree_sitter_analysis(t :: term()) ::
                ClaudeCode.Utils.Bash.TreeSitterAnalysis.tree_sitter_analysis() | nil
  end

  # Internal struct for tree-sitter implementation
  defmodule TreeSitterImpl do
    @moduledoc false

    defstruct [
      :original_command,
      :command_bytes,
      :pipe_positions,
      :redirection_nodes,
      :tree_sitter_analysis
    ]

    @type redirection_node :: %{
            start_index: non_neg_integer(),
            end_index: non_neg_integer(),
            target: String.t(),
            operator: :gt | :gtgt
          }

    @type t :: %__MODULE__{
            original_command: String.t(),
            command_bytes: binary(),
            pipe_positions: [non_neg_integer()],
            redirection_nodes: [redirection_node()],
            tree_sitter_analysis: map()
          }
  end

  # Internal struct for legacy regex implementation
  defmodule RegexImpl do
    @moduledoc false
    defstruct [:original_command]

    @type t :: %__MODULE__{
            original_command: String.t()
          }
  end

  # Union type for parsed command instances
  @type parsed_command_impl :: TreeSitterImpl.t() | RegexImpl.t()

  # ---------------------------------------------------------------------------
  # Module-level simple 1-entry LRU cache (process dictionary)
  # ---------------------------------------------------------------------------

  @doc """
  Parse a command string and return a parsed command implementation.

  Returns `nil` if the command string is empty.

  Uses a 1-entry cache: repeated calls with the same command string return
  the cached result without re-parsing.
  """
  @spec parse(String.t()) :: parsed_command_impl() | nil
  def parse(command) do
    case :persistent_term.get({__MODULE__, :last_cache}, nil) do
      {^command, result} ->
        result

      _ ->
        result = do_parse(command)
        :persistent_term.put({__MODULE__, :last_cache}, {command, result})
        result
    end
  end

  @doc """
  Build a `TreeSitterImpl` from a pre-parsed AST root node.

  Lets callers that already have the tree skip the redundant native parse.
  """
  @spec build_from_root(String.t(), Node.t()) :: TreeSitterImpl.t()
  def build_from_root(command, root_node) do
    pipe_positions = extract_pipe_positions(root_node)
    redirection_nodes = extract_redirection_nodes(root_node)
    analysis = TreeSitterAnalysis.analyze_command(root_node, command)
    command_bytes = command

    %TreeSitterImpl{
      original_command: command,
      command_bytes: command_bytes,
      pipe_positions: pipe_positions,
      redirection_nodes: redirection_nodes,
      tree_sitter_analysis: analysis
    }
  end

  # ---------------------------------------------------------------------------
  # Dispatch functions — work on either impl
  # ---------------------------------------------------------------------------

  @doc "Returns the original command string."
  @spec original_command(parsed_command_impl()) :: String.t()
  def original_command(%TreeSitterImpl{original_command: c}), do: c
  def original_command(%RegexImpl{original_command: c}), do: c

  @doc "Returns the original command string (same as `original_command/1`)."
  @spec to_string(parsed_command_impl()) :: String.t()
  def to_string(%TreeSitterImpl{original_command: c}), do: c
  def to_string(%RegexImpl{original_command: c}), do: c

  @doc "Split the command on `|` operators, returning each segment."
  @spec get_pipe_segments(parsed_command_impl()) :: [String.t()]
  def get_pipe_segments(%TreeSitterImpl{} = impl) do
    if impl.pipe_positions == [] do
      [impl.original_command]
    else
      bytes = impl.command_bytes
      {segments, last_start} =
        Enum.reduce(impl.pipe_positions, {[], 0}, fn pipe_pos, {segs, cur_start} ->
          seg =
            bytes
            |> binary_part(cur_start, pipe_pos - cur_start)
            |> String.trim()

          if seg != "", do: {segs ++ [seg], pipe_pos + 1}, else: {segs, pipe_pos + 1}
        end)

      last =
        bytes
        |> binary_part(last_start, byte_size(bytes) - last_start)
        |> String.trim()

      if last != "", do: segments ++ [last], else: segments
    end
  end

  def get_pipe_segments(%RegexImpl{original_command: command}) do
    try do
      parts = Commands.split_command_with_operators(command)

      {segments, current} =
        Enum.reduce(parts, {[], []}, fn part, {segs, current} ->
          if part == "|" do
            if current != [],
              do: {segs ++ [Enum.join(Enum.reverse(current), " ")], []},
              else: {segs, []}
          else
            {segs, [part | current]}
          end
        end)

      final_segments =
        if current != [],
          do: segments ++ [Enum.join(Enum.reverse(current), " ")],
          else: segments

      if final_segments != [], do: final_segments, else: [command]
    rescue
      _ -> [command]
    end
  end

  @doc "Return the command with output redirections (`>`, `>>`) removed."
  @spec without_output_redirections(parsed_command_impl()) :: String.t()
  def without_output_redirections(%TreeSitterImpl{} = impl) do
    if impl.redirection_nodes == [] do
      impl.original_command
    else
      sorted =
        Enum.sort_by(impl.redirection_nodes, fn rn -> -rn.start_index end)

      bytes =
        Enum.reduce(sorted, impl.command_bytes, fn rn, bytes ->
          :binary.part(bytes, 0, rn.start_index) <>
            :binary.part(bytes, rn.end_index, byte_size(bytes) - rn.end_index)
        end)

      bytes |> String.trim() |> Regex.replace(~r/\s+/, " ")
    end
  end

  def without_output_redirections(%RegexImpl{original_command: command}) do
    if not String.contains?(command, ">") do
      command
    else
      case Commands.extract_output_redirections(command) do
        %{command_without_redirections: stripped, redirections: [_ | _]} -> stripped
        _ -> command
      end
    end
  end

  @doc "Return the list of output redirections."
  @spec get_output_redirections(parsed_command_impl()) :: [output_redirection()]
  def get_output_redirections(%TreeSitterImpl{} = impl) do
    Enum.map(impl.redirection_nodes, fn rn ->
      %{target: rn.target, operator: rn.operator}
    end)
  end

  def get_output_redirections(%RegexImpl{original_command: command}) do
    case Commands.extract_output_redirections(command) do
      %{redirections: redirections} -> redirections
      _ -> []
    end
  end

  @doc "Return tree-sitter analysis data, or `nil` for the regex implementation."
  @spec get_tree_sitter_analysis(parsed_command_impl()) ::
          TreeSitterAnalysis.tree_sitter_analysis() | nil
  def get_tree_sitter_analysis(%TreeSitterImpl{tree_sitter_analysis: a}), do: a
  def get_tree_sitter_analysis(%RegexImpl{}), do: nil

  # ---------------------------------------------------------------------------
  # Private: parse dispatch
  # ---------------------------------------------------------------------------

  defp do_parse(""), do: nil
  defp do_parse(nil), do: nil

  defp do_parse(command) do
    case Parser.parse_command(command) do
      nil ->
        %RegexImpl{original_command: command}

      parsed ->
        case Map.get(parsed, :root_node) do
          nil -> %RegexImpl{original_command: command}
          root_node -> build_from_root(command, root_node)
        end
    end
  rescue
    _ -> %RegexImpl{original_command: command}
  end

  # ---------------------------------------------------------------------------
  # Private: AST traversal helpers
  # ---------------------------------------------------------------------------

  defp visit_nodes(node, visitor) when is_map(node) do
    visitor.(node)
    Enum.each(Map.get(node, :children, []), fn child ->
      if child, do: visit_nodes(child, visitor)
    end)
  end

  defp extract_pipe_positions(root) when is_map(root) do
    positions = :ets.new(:pipe_pos_tmp, [:set, :private])

    visit_nodes(root, fn node ->
      if node.type == "pipeline" do
        Enum.each(node.children, fn child ->
          if child && child.type == "|" do
            :ets.insert(positions, {child.start_index})
          end
        end)
      end
    end)

    result =
      :ets.tab2list(positions)
      |> Enum.map(fn {pos} -> pos end)
      |> Enum.sort()

    :ets.delete(positions)
    result
  end

  defp extract_redirection_nodes(root) when is_map(root) do
    nodes_acc = :ets.new(:redir_tmp, [:set, :private])

    visit_nodes(root, fn node ->
      if node.type == "file_redirect" do
        op = Enum.find(node.children, fn c -> c && c.type in [">", ">>"] end)
        target = Enum.find(node.children, fn c -> c && c.type == "word" end)

        if op && target do
          operator = if op.type == ">", do: :gt, else: :gtgt

          :ets.insert(nodes_acc, {
            node.start_index,
            %{
              start_index: node.start_index,
              end_index: node.end_index,
              target: target.text,
              operator: operator
            }
          })
        end
      end
    end)

    result =
      :ets.tab2list(nodes_acc)
      |> Enum.map(fn {_key, rn} -> rn end)

    :ets.delete(nodes_acc)
    result
  end
end
