defmodule ClaudeCode.Skills.McpBuilder do
  @moduledoc """
  Write-once registry for the two skill-building functions that MCP skill
  discovery needs.

  Ported from: src/skills/mcpSkillBuilders.ts

  ## Why this module exists

  The TypeScript source needed a dependency-graph leaf to break a cycle:
  `client.ts → mcpSkills.ts → loadSkillsDir.ts → … → client.ts`.  The
  Elixir equivalent has the same structural problem: `McpSkills` wants to
  call `Loader.create_skill/1` and `Loader.parse_frontmatter_fields/3`, but
  `Loader` itself is loaded by the full skills pipeline which reaches
  `McpSkills`.  Keeping the two builder functions in a separate module that
  imports nothing from the rest of the skills subsystem breaks the cycle.

  ## Usage

  Registration happens once at application startup, typically called from
  `ClaudeCode.Skills.Loader` at module-init time (or via `Application.start`)
  before any MCP server connects.

      ClaudeCode.Skills.McpBuilder.register(%{
        create_skill: &ClaudeCode.Skills.Loader.create_skill/1,
        parse_frontmatter_fields: &ClaudeCode.Skills.Loader.parse_frontmatter_fields/3
      })

  MCP skill discovery then calls `ClaudeCode.Skills.McpBuilder.get!/0` to
  obtain the registered functions.

  ## Agent

  The registry is backed by an `:ets` table owned by a `GenServer` so that
  the registered value survives across multiple callers in the same node
  lifecycle without requiring process-linked storage.
  """

  use GenServer

  require Logger

  @table_name :claude_code_mcp_skill_builders

  @type builders :: %{
          create_skill: (map() -> map()),
          parse_frontmatter_fields: (map(), String.t(), String.t() -> map())
        }

  # ── Client API ────────────────────────────────────────────────────────────────

  @doc """
  Start the registry GenServer and create the backing ETS table.

  Normally called via the supervision tree. Safe to call multiple times —
  subsequent calls return `{:error, {:already_started, pid}}`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Register the two skill-builder functions.

  Registration is write-once: calling this a second time raises unless the
  registered value is identical.  This matches the TypeScript semantics where
  `builders` is a module-level singleton.

  Returns `:ok` or raises `RuntimeError` on a conflicting second registration.
  """
  @spec register(builders()) :: :ok
  def register(builders) when is_map(builders) do
    GenServer.call(__MODULE__, {:register, builders})
  end

  @doc """
  Return the registered builders, raising if they have not been registered yet.

  MCP skill discovery calls this after the skills pipeline has started.
  """
  @spec get!() :: builders()
  def get! do
    case :ets.lookup(@table_name, :builders) do
      [{:builders, b}] ->
        b

      [] ->
        raise RuntimeError,
              "MCP skill builders not registered — ClaudeCode.Skills.Loader has not been started yet"
    end
  end

  @doc """
  Return the registered builders as `{:ok, builders}` or `{:error, :not_registered}`.

  Non-raising alternative to `get!/0` for use in contexts where the registry
  may legitimately be absent (e.g., tests that do not start the full pipeline).
  """
  @spec fetch() :: {:ok, builders()} | {:error, :not_registered}
  def fetch do
    case :ets.lookup(@table_name, :builders) do
      [{:builders, b}] -> {:ok, b}
      [] -> {:error, :not_registered}
    end
  end

  @doc """
  Clear the registered builders.

  Intended for use in tests only.  Has no effect when the registry is not
  started.
  """
  @spec clear() :: :ok
  def clear do
    if GenServer.whereis(__MODULE__) do
      GenServer.call(__MODULE__, :clear)
    else
      :ok
    end
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────────

  @impl GenServer
  def init(_opts) do
    table = :ets.new(@table_name, [:named_table, :set, :public, read_concurrency: true])
    {:ok, %{table: table}}
  end

  @impl GenServer
  def handle_call({:register, builders}, _from, state) do
    case :ets.lookup(@table_name, :builders) do
      [] ->
        :ets.insert(@table_name, {:builders, builders})
        {:reply, :ok, state}

      [{:builders, existing}] when existing == builders ->
        # Idempotent re-registration of the same value.
        {:reply, :ok, state}

      [{:builders, _existing}] ->
        {:reply,
         {:error,
          "MCP skill builders already registered with a different value — " <>
            "double registration is not allowed"},
         state}
    end
  end

  @impl GenServer
  def handle_call(:clear, _from, state) do
    :ets.delete(@table_name, :builders)
    {:reply, :ok, state}
  end
end
