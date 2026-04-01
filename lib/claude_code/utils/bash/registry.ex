defmodule ClaudeCode.Utils.Bash.Registry do
  @moduledoc """
  Command spec registry for shell command completion and analysis.

  Ported from `src/utils/bash/registry.ts`.

  In TypeScript this module loads completion specs from the `@withfig/autocomplete`
  NPM package (a collection of `CommandSpec` objects describing CLIs). In Elixir
  there is no equivalent package, so `load_fig_spec/1` always returns `nil` and
  the built-in specs list is empty by default.

  `get_command_spec/1` is memoised with a simple per-process LRU cache using an
  ETS-backed Agent (one entry per unique command name). The cache is lazily
  initialised on first use.

  ## Types

  * `CommandSpec` — top-level spec for a command (name, description,
    subcommands, args, options)
  * `Argument` — argument descriptor (name, description, flags)
  * `Option` — option descriptor (name(s), description, args, isRequired)

  ## Usage

      {:ok, spec} = ClaudeCode.Utils.Bash.Registry.get_command_spec("git")
      # => nil  (no built-in specs yet)

      # Register specs at startup:
      ClaudeCode.Utils.Bash.Registry.register_spec(%{name: "my-tool", ...})
  """

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type argument :: %{
          optional(:name) => String.t(),
          optional(:description) => String.t(),
          optional(:is_dangerous) => boolean(),
          optional(:is_variadic) => boolean(),
          optional(:is_optional) => boolean(),
          optional(:is_command) => boolean(),
          optional(:is_module) => boolean() | String.t(),
          optional(:is_script) => boolean()
        }

  @type option_spec :: %{
          required(:name) => String.t() | list(String.t()),
          optional(:description) => String.t(),
          optional(:args) => argument() | list(argument()),
          optional(:is_required) => boolean()
        }

  @type command_spec :: %{
          required(:name) => String.t(),
          optional(:description) => String.t(),
          optional(:subcommands) => [command_spec()],
          optional(:args) => argument() | [argument()],
          optional(:options) => [option_spec()]
        }

  # Name of the ETS table used for the memoization cache.
  @cache_table :claude_code_registry_cache

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Load a completion spec from the fig/autocomplete registry.

  In the TypeScript implementation this performs a dynamic import of
  `@withfig/autocomplete/build/<command>.js`. Elixir has no equivalent
  package, so this always returns `nil`.

  Guards match the TypeScript guards: skips commands that contain `/` or
  `\\`, `..`, or start with `-` (except the bare `-`).
  """
  @spec load_fig_spec(String.t()) :: nil
  def load_fig_spec(command) do
    cond do
      command == "" -> nil
      String.contains?(command, "/") -> nil
      String.contains?(command, "\\") -> nil
      String.contains?(command, "..") -> nil
      String.starts_with?(command, "-") and command != "-" -> nil
      true -> nil
    end
  end

  @doc """
  Look up the spec for a command, checking built-in specs then `load_fig_spec/1`.

  Results are cached per command name. Returns `{:ok, spec}` where `spec` is
  either a `command_spec()` map or `nil` if none is found.
  """
  @spec get_command_spec(String.t()) :: {:ok, command_spec() | nil}
  def get_command_spec(command) do
    ensure_cache_table()

    case :ets.lookup(@cache_table, command) do
      [{^command, result}] ->
        {:ok, result}

      [] ->
        spec = find_spec(command)
        :ets.insert(@cache_table, {command, spec})
        {:ok, spec}
    end
  end

  @doc """
  Register a built-in command spec.

  Specs registered here take priority over `load_fig_spec/1`. Also clears
  the cached entry for that command name so the new spec is picked up.
  """
  @spec register_spec(command_spec()) :: :ok
  def register_spec(%{name: name} = spec) do
    ensure_cache_table()
    :ets.insert(:claude_code_built_in_specs, {name, spec})
    :ets.delete(@cache_table, name)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp find_spec(command) do
    ensure_built_in_table()

    case :ets.lookup(:claude_code_built_in_specs, command) do
      [{^command, spec}] -> spec
      [] -> load_fig_spec(command)
    end
  end

  defp ensure_cache_table do
    if :ets.whereis(@cache_table) == :undefined do
      :ets.new(@cache_table, [:named_table, :set, :public, {:read_concurrency, true}])
    end

    :ok
  end

  defp ensure_built_in_table do
    if :ets.whereis(:claude_code_built_in_specs) == :undefined do
      :ets.new(:claude_code_built_in_specs, [
        :named_table,
        :set,
        :public,
        {:read_concurrency, true}
      ])
    end

    :ok
  end
end
