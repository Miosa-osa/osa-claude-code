defmodule ClaudeCode.Commands.RemoteEnv do
  @moduledoc """
  /remote-env command — view and manage Claude Code on the Web (CCR) remote
  environments.

  Ported from: src/commands/remote-env/remote-env.tsx and the
  `RemoteEnvironmentDialog` component it delegates to.

  ## What this shows

  Remote environments are compute instances managed by the CCR (Claude Code
  Remote) backend. Each environment has:
    - A unique `id`
    - A display `name` (typically a repo name)
    - A `status` (`:active`, `:stopped`, `:creating`, `:error`, etc.)
    - A `session_url` if an active session is running

  This command fetches the list of environments and returns it so a TUI can
  display them. It also provides actions: stop, restart, delete.

  ## Eligibility

  The command requires the user to be signed in (`/login`). If not signed in
  it returns a `{:ok, :not_signed_in}` result.
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Types ─────────────────────────────────────────────────────────────────

  @type environment :: %{
          id: String.t(),
          name: String.t(),
          status: :active | :stopped | :creating | :error | String.t(),
          session_url: String.t() | nil,
          created_at: String.t() | nil
        }

  @type call_result ::
          {:ok, :environments, [environment()]}
          | {:ok, :not_signed_in}
          | {:error, String.t()}

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Return the list of remote environments for the current user.
  """
  @spec call() :: call_result()
  def call do
    if not signed_in?() do
      {:ok, :not_signed_in}
    else
      Analytics.log_event("tengu_remote_env_viewed", %{})

      case fetch_environments() do
        {:ok, envs} ->
          {:ok, :environments, Enum.map(envs, &normalize_env/1)}

        {:error, :not_signed_in} ->
          {:ok, :not_signed_in}

        {:error, reason} ->
          {:error, "Failed to load remote environments: #{inspect(reason)}"}
      end
    end
  end

  @doc """
  Stop a remote environment by ID.
  """
  @spec stop_environment(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def stop_environment(env_id) do
    case env_action(env_id, :stop) do
      :ok ->
        Analytics.log_event("tengu_remote_env_stopped", %{env_id: env_id})
        {:ok, "Environment #{env_id} stopped."}

      {:error, reason} ->
        {:error, "Failed to stop environment: #{inspect(reason)}"}
    end
  end

  @doc """
  Delete a remote environment by ID.
  """
  @spec delete_environment(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def delete_environment(env_id) do
    case env_action(env_id, :delete) do
      :ok ->
        Analytics.log_event("tengu_remote_env_deleted", %{env_id: env_id})
        {:ok, "Environment #{env_id} deleted."}

      {:error, reason} ->
        {:error, "Failed to delete environment: #{inspect(reason)}"}
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp signed_in? do
    case Application.get_env(:claude_code, :is_signed_in_fn) do
      f when is_function(f, 0) -> f.()
      _ -> false
    end
  end

  defp fetch_environments do
    case Application.get_env(:claude_code, :fetch_environments_fn) do
      f when is_function(f, 0) -> f.()
      _ -> {:ok, []}
    end
  end

  defp env_action(env_id, action) do
    case Application.get_env(:claude_code, :env_action_fn) do
      f when is_function(f, 2) -> f.(env_id, action)
      _ -> {:error, :not_configured}
    end
  end

  defp normalize_env(env) when is_map(env) do
    %{
      id: env[:id] || env["id"] || "",
      name: env[:name] || env["name"] || "",
      status: env[:status] || env["status"] || :unknown,
      session_url: env[:session_url] || env["session_url"],
      created_at: env[:created_at] || env["created_at"]
    }
  end
end
