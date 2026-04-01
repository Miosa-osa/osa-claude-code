defmodule ClaudeCode.Commands.Registry do
  @moduledoc """
  Command registry — a GenServer that maintains a lookup table of all
  registered slash commands, resolves commands by name or alias, and
  provides a listing of available commands.

  ## Usage

      # Start (usually done via the application supervisor)
      {:ok, pid} = ClaudeCode.Commands.Registry.start_link([])

      # Resolve a command by name
      {:ok, mod} = ClaudeCode.Commands.Registry.resolve("/commit")

      # Resolve by alias
      {:ok, mod} = ClaudeCode.Commands.Registry.resolve("/reset")   # → Clear

      # List all available commands
      commands = ClaudeCode.Commands.Registry.list()
      # => [%{name: "/clear", description: "…", aliases: ["reset", "new"], module: …}, …]

      # Execute a command directly
      result = ClaudeCode.Commands.Registry.execute("/commit", nil, context)

  ## Registration

  Modules are registered at startup. The full built-in set is defined in
  `@builtin_commands`. Additional modules can be registered at runtime with
  `register/1`.

  ## Name resolution rules

  1. The canonical name is tried first (e.g. `"/commit"`).
  2. If not found, all aliases are checked (e.g. `"/reset"` resolves to
     `ClaudeCode.Commands.Clear`).
  3. Case-insensitive matching is used for both names and aliases.
  4. If no match is found, `{:error, :not_found}` is returned.
  """

  use GenServer

  require Logger

  alias ClaudeCode.Commands.Command

  @builtin_commands [
    # Git commands
    ClaudeCode.Commands.Commit,
    ClaudeCode.Commands.CommitPushPr,
    ClaudeCode.Commands.Branch,
    ClaudeCode.Commands.Diff,
    ClaudeCode.Commands.Review,
    ClaudeCode.Commands.SecurityReview,
    ClaudeCode.Commands.AutofixPr,
    ClaudeCode.Commands.PrComments,
    ClaudeCode.Commands.Rewind,
    # Session commands
    ClaudeCode.Commands.Clear,
    ClaudeCode.Commands.Compact,
    ClaudeCode.Commands.Resume,
    ClaudeCode.Commands.Session,
    ClaudeCode.Commands.Rename,
    ClaudeCode.Commands.Share,
    ClaudeCode.Commands.Export,
    ClaudeCode.Commands.Tag,
    ClaudeCode.Commands.Summary
  ]

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc "Starts the Registry GenServer. Registered under `ClaudeCode.Commands.Registry` by default."
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Resolves a command name or alias to its implementing module.

  Returns `{:ok, module}` or `{:error, :not_found}`.
  """
  @spec resolve(String.t()) :: {:ok, module()} | {:error, :not_found}
  def resolve(name) when is_binary(name) do
    GenServer.call(__MODULE__, {:resolve, normalize_name(name)})
  end

  @doc """
  Registers an additional command module at runtime.

  If any of the module's names collide with an existing registration the
  new module takes precedence and a warning is logged.
  """
  @spec register(module()) :: :ok
  def register(module) when is_atom(module) do
    GenServer.call(__MODULE__, {:register, module})
  end

  @doc """
  Returns a list of all registered commands sorted alphabetically by name.

  Each entry is a map:
  ```
  %{
    name:        String.t(),
    description: String.t(),
    aliases:     [String.t()],
    module:      module()
  }
  ```
  """
  @spec list() :: [map()]
  def list do
    GenServer.call(__MODULE__, :list)
  end

  @doc """
  Executes a command by name, forwarding `args` and `context`.

  Returns the command's result tuple or `{:error, :not_found}`.
  """
  @spec execute(String.t(), Command.args(), Command.context()) :: Command.result() | {:error, :not_found}
  def execute(name, args, context) when is_binary(name) do
    case resolve(name) do
      {:ok, module} ->
        try do
          module.execute(args, context)
        rescue
          e ->
            Logger.error("Command #{name} raised: #{inspect(e)}\n#{Exception.format_stacktrace(__STACKTRACE__)}")
            {:error, "Command #{name} failed: #{Exception.message(e)}"}
        end

      {:error, :not_found} ->
        {:error, :not_found}
    end
  end

  @doc """
  Returns `true` if the given name resolves to a registered command.
  """
  @spec known?(String.t()) :: boolean()
  def known?(name) when is_binary(name) do
    match?({:ok, _}, resolve(name))
  end

  # ── GenServer callbacks ────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    state = %{
      # name (normalized, lowercase) → module
      index: %{},
      # ordered list of canonical command info for listing
      commands: []
    }

    state = Enum.reduce(@builtin_commands, state, &register_module/2)
    {:ok, state}
  end

  @impl true
  def handle_call({:resolve, name}, _from, state) do
    result =
      case Map.get(state.index, name) do
        nil -> {:error, :not_found}
        module -> {:ok, module}
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:register, module}, _from, state) do
    state = register_module(module, state)
    {:reply, :ok, state}
  end

  @impl true
  def handle_call(:list, _from, state) do
    sorted =
      state.commands
      |> Enum.sort_by(fn %{name: n} -> n end)

    {:reply, sorted, state}
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp register_module(module, state) do
    canonical = module.name()
    aliases = (function_exported?(module, :aliases, 0) && module.aliases()) || []
    description = module.description()

    all_names = [canonical | aliases]

    # Warn on collisions.
    Enum.each(all_names, fn name ->
      norm = normalize_name(name)
      if existing = Map.get(state.index, norm) do
        Logger.warning(
          "Command name collision: #{inspect(norm)} was registered by #{inspect(existing)}, " <>
            "overriding with #{inspect(module)}"
        )
      end
    end)

    new_index =
      Enum.reduce(all_names, state.index, fn name, idx ->
        Map.put(idx, normalize_name(name), module)
      end)

    # Remove the old entry for this module if it was previously registered.
    new_commands =
      state.commands
      |> Enum.reject(fn entry -> entry.module == module end)
      |> then(fn cmds ->
        [
          %{
            name: canonical,
            description: description,
            aliases: aliases,
            module: module
          }
          | cmds
        ]
      end)

    %{state | index: new_index, commands: new_commands}
  end

  # Normalize: ensure leading slash, lowercase.
  defp normalize_name("/" <> _ = name), do: String.downcase(name)
  defp normalize_name(name), do: String.downcase("/" <> name)
end
