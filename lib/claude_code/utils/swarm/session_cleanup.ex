defmodule ClaudeCode.Utils.Swarm.SessionCleanup do
  @moduledoc """
  Session-end cleanup registry for multi-agent teams.

  Tracks team names that were created during the current Elixir session so they
  can be removed from disk when the node terminates — even if the caller never
  explicitly called `TeamDelete`.

  This mirrors the TypeScript helpers `registerTeamForSessionCleanup` and
  `unregisterTeamForSessionCleanup` in `src/utils/swarm/teamHelpers.ts`.

  ## Usage

  - `TeamCreate` calls `register/1` immediately after writing the team file.
  - `TeamDelete` calls `unregister/1` after successfully cleaning up, so the
    cleanup is not attempted a second time on shutdown.
  - The application supervisor (or a `:init.stop` callback) calls
    `cleanup_all/0` at shutdown.

  ## Storage

  Team names are kept in an ETS table (`:claude_session_cleanup_teams`) named by
  this module.  The table is created lazily on first access; in a supervised
  application it should be created by the supervisor that owns
  `ClaudeCode.Application` so the table outlives individual GenServer crashes.
  """

  require Logger

  @table :claude_session_cleanup_teams

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Register `team_name` for cleanup on session exit."
  @spec register(String.t()) :: :ok
  def register(team_name) when is_binary(team_name) do
    ensure_table()
    :ets.insert(@table, {team_name, true})
    :ok
  rescue
    _ -> :ok
  end

  @doc "Unregister `team_name` — cleanup has already been performed."
  @spec unregister(String.t()) :: :ok
  def unregister(team_name) when is_binary(team_name) do
    ensure_table()
    :ets.delete(@table, team_name)
    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Return all currently registered team names.
  """
  @spec registered() :: [String.t()]
  def registered do
    ensure_table()
    :ets.tab2list(@table) |> Enum.map(&elem(&1, 0))
  rescue
    _ -> []
  end

  @doc """
  Clean up all registered teams by delegating to
  `ClaudeCode.Utils.Swarm.TeamFile.cleanup_directories/1`.

  Called at session exit.  Errors are logged and skipped so that one broken
  team does not prevent others from being cleaned up.
  """
  @spec cleanup_all() :: :ok
  def cleanup_all do
    for team_name <- registered() do
      Logger.debug("[SessionCleanup] Cleaning up team #{team_name} at session exit")

      case ClaudeCode.Utils.Swarm.TeamFile.cleanup_directories(team_name) do
        :ok ->
          Logger.debug("[SessionCleanup] Cleaned #{team_name}")

        {:error, reason} ->
          Logger.warning(
            "[SessionCleanup] Failed to clean team #{team_name}: #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp ensure_table do
    unless :ets.whereis(@table) != :undefined do
      :ets.new(@table, [:named_table, :public, :set])
    end
  rescue
    # Race — table already created by another process
    _ -> :ok
  end
end
