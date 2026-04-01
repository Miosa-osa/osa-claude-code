defmodule ClaudeCode.Skills.Registry do
  @moduledoc """
  Skill registry — stores and resolves skill definitions at runtime.

  Ported from: src/skills/bundledSkills.ts (registration side) and
  src/skills/loadSkillsDir.ts (discovery + memoization).

  ## What the registry does

  1. **Bundled skills** — registered at startup by `ClaudeCode.Skills.Bundled`
     calling `register_bundled/1`.  These are always available.

  2. **User / project skills** — loaded from disk the first time they are
     needed (lazy) by calling `load_from_disk!/1` with the project root.
     Subsequent calls within the same session return the cached list.

  3. **Lookups** — `get_by_name/1` searches bundled → disk-loaded in that
     order and returns the first match.

  ## Concurrency model

  A single `GenServer` owns the state.  All reads go through `:ets` (public
  table, `read_concurrency: true`) so they never block on the server process.
  Writes (registration, cache invalidation) go through `call/2` to guarantee
  consistency.

  ## Hot-reload

  Call `reload!/1` to clear the disk-loaded cache and re-discover skills from
  disk.  This does NOT clear bundled skills.
  """

  use GenServer

  require Logger

  alias ClaudeCode.Skills.Bundled
  alias ClaudeCode.Skills.Loader

  @table_name :claude_code_skills_registry

  # ── Types ─────────────────────────────────────────────────────────────────────

  @type skill :: Loader.skill()

  # ── Child spec / supervision ──────────────────────────────────────────────────

  @doc "Child spec for use in a supervision tree."
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent
    }
  end

  # ── Client API ────────────────────────────────────────────────────────────────

  @doc "Start the registry and pre-register all bundled skills."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Return all bundled skills.

  These are always available and do not require a project root.
  """
  @spec all_bundled() :: [skill()]
  def all_bundled do
    case :ets.lookup(@table_name, :bundled) do
      [{:bundled, skills}] -> skills
      [] -> []
    end
  end

  @doc """
  Return all disk-loaded skills for the given project root.

  Skills are loaded lazily and cached in ETS.  The cache key is `project_root`.
  """
  @spec all_disk_loaded(String.t()) :: [skill()]
  def all_disk_loaded(project_root) do
    key = {:disk, project_root}

    case :ets.lookup(@table_name, key) do
      [{^key, skills}] ->
        skills

      [] ->
        case GenServer.call(__MODULE__, {:load_from_disk, project_root}) do
          {:ok, skills} -> skills
          {:error, reason} ->
            Logger.warning("[Skills.Registry] disk load failed: #{inspect(reason)}")
            []
        end
    end
  end

  @doc """
  Return all skills visible to the user (bundled + disk-loaded), deduplicated
  by name.  Bundled skills take precedence over same-named disk skills.

  When `project_root` is `nil`, only bundled skills are returned.
  """
  @spec all(String.t() | nil) :: [skill()]
  def all(project_root \\ nil)
  def all(nil), do: all_bundled()

  def all(project_root) do
    bundled = all_bundled()
    disk = all_disk_loaded(project_root)

    bundled_names = MapSet.new(bundled, & &1.name)

    extra = Enum.reject(disk, fn s -> MapSet.member?(bundled_names, s.name) end)
    bundled ++ extra
  end

  @doc """
  Return all user-invocable skills (those callable via `/skill-name`).
  """
  @spec user_invocable(String.t() | nil) :: [skill()]
  def user_invocable(project_root \\ nil) do
    Enum.filter(all(project_root), & &1.user_invocable)
  end

  @doc """
  Look up a skill by its canonical name.

  Searches bundled skills first, then disk-loaded skills.
  Returns `{:ok, skill}` or `{:error, :not_found}`.
  """
  @spec get_by_name(String.t(), String.t() | nil) :: {:ok, skill()} | {:error, :not_found}
  def get_by_name(name, project_root \\ nil) do
    case Enum.find(all(project_root), fn s -> s.name == name end) do
      nil -> {:error, :not_found}
      skill -> {:ok, skill}
    end
  end

  @doc """
  Register a single bundled skill, appending it to the bundled list.

  Used by `ClaudeCode.Skills.Bundled` at startup.
  """
  @spec register_bundled(skill()) :: :ok
  def register_bundled(skill) when is_map(skill) do
    GenServer.call(__MODULE__, {:register_bundled, skill})
  end

  @doc """
  Register multiple bundled skills in one call.
  """
  @spec register_all_bundled([skill()]) :: :ok
  def register_all_bundled(skills) when is_list(skills) do
    GenServer.call(__MODULE__, {:register_all_bundled, skills})
  end

  @doc """
  Reload disk-loaded skills for the given project root.

  Clears the cached list and forces a fresh discovery on next access.
  Bundled skills are NOT affected.
  """
  @spec reload!(String.t()) :: :ok
  def reload!(project_root) do
    GenServer.call(__MODULE__, {:reload, project_root})
  end

  @doc """
  Clear all disk-loaded skill caches (all project roots).

  Useful in tests or after a global configuration change.
  """
  @spec clear_disk_cache() :: :ok
  def clear_disk_cache do
    GenServer.call(__MODULE__, :clear_disk_cache)
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────────

  @impl GenServer
  def init(_opts) do
    table = :ets.new(@table_name, [:named_table, :set, :public, read_concurrency: true])
    :ets.insert(table, {:bundled, []})

    # Pre-register all bundled skills.
    bundled = Bundled.all_skills()
    :ets.insert(table, {:bundled, bundled})

    Logger.debug("[Skills.Registry] registered #{length(bundled)} bundled skills")

    {:ok, %{table: table}}
  end

  @impl GenServer
  def handle_call({:register_bundled, skill}, _from, state) do
    [{:bundled, existing}] = :ets.lookup(@table_name, :bundled)

    # Replace if same name, else append.
    updated =
      case Enum.find_index(existing, fn s -> s.name == skill.name end) do
        nil -> existing ++ [skill]
        idx -> List.replace_at(existing, idx, skill)
      end

    :ets.insert(@table_name, {:bundled, updated})
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call({:register_all_bundled, skills}, _from, state) do
    [{:bundled, existing}] = :ets.lookup(@table_name, :bundled)

    updated =
      Enum.reduce(skills, existing, fn skill, acc ->
        case Enum.find_index(acc, fn s -> s.name == skill.name end) do
          nil -> acc ++ [skill]
          idx -> List.replace_at(acc, idx, skill)
        end
      end)

    :ets.insert(@table_name, {:bundled, updated})
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call({:load_from_disk, project_root}, _from, state) do
    key = {:disk, project_root}

    # Double-checked locking: another caller may have populated the cache while
    # this call was waiting in the mailbox.
    case :ets.lookup(@table_name, key) do
      [{^key, skills}] ->
        {:reply, {:ok, skills}, state}

      [] ->
        result =
          with {:ok, user_skills} <- Loader.load_user_skills(),
               {:ok, project_skills} <- Loader.load_project_skills(project_root) do
            combined =
              (user_skills ++ project_skills)
              |> Loader.deduplicate()

            Logger.debug(
              "[Skills.Registry] loaded #{length(combined)} disk skills for #{project_root}"
            )

            {:ok, combined}
          end

        case result do
          {:ok, skills} ->
            :ets.insert(@table_name, {key, skills})
            {:reply, {:ok, skills}, state}

          error ->
            {:reply, error, state}
        end
    end
  end

  @impl GenServer
  def handle_call({:reload, project_root}, _from, state) do
    :ets.delete(@table_name, {:disk, project_root})
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call(:clear_disk_cache, _from, state) do
    # Delete all keys matching {:disk, _}.
    :ets.foldl(
      fn
        {{:disk, _} = key, _}, _acc -> :ets.delete(@table_name, key)
        _other, _acc -> :ok
      end,
      :ok,
      @table_name
    )

    {:reply, :ok, state}
  end
end
