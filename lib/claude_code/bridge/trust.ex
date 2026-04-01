defmodule ClaudeCode.Bridge.Trust do
  @moduledoc """
  Device trust management for bridge (remote-control) sessions.

  Bridge sessions carry `SecurityTier=ELEVATED` on the server (CCR v2). The
  server can gate `ConnectBridgeWorker` on a trusted-device token. This module
  manages:

  1. Enrolling this device via `POST /auth/trusted_devices` immediately after
     login (enrollment is only allowed within 10 minutes of account session
     creation).
  2. Persisting the returned `device_token` to the application's secure store
     (backed by the OS keychain on macOS, a secrets file on Linux).
  3. Returning the stored token for inclusion as `X-Trusted-Device-Token` on
     every bridge API call when the feature gate is enabled.
  4. Clearing the cached token on logout so stale tokens from previous accounts
     are never sent.

  The gate `tengu_sessions_elevated_auth_enforcement` controls whether the
  header is sent at all. Two separate flags allow staged rollout: flip the
  client-side flag first (headers start flowing, server still no-ops), then
  flip the server-side flag.
  """

  use GenServer

  require Logger

  @trusted_device_gate "tengu_sessions_elevated_auth_enforcement"
  @token_key :trusted_device_token
  @env_override "CLAUDE_TRUSTED_DEVICE_TOKEN"

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Start the Trust GenServer under a supervisor."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Return the trusted device token to send as `X-Trusted-Device-Token`, or
  `nil` if the gate is disabled or no token is enrolled.

  Reads the env override first so CI/testing can inject tokens without
  touching the keychain. The gate check is live (not memoized) so a
  GrowthBook flag flip takes effect without restart.
  """
  @spec get_token() :: String.t() | nil
  def get_token do
    if gate_enabled?() do
      case System.get_env(@env_override) do
        token when is_binary(token) and token != "" -> token
        _ -> GenServer.call(__MODULE__, :get_stored_token)
      end
    else
      nil
    end
  end

  @doc """
  Enroll this device via POST /auth/trusted_devices.

  Must be called immediately after a successful login. The server rejects
  enrollment if the account session is older than 10 minutes. Best-effort:
  failure is logged but does not propagate to the caller — enrollment failure
  must not block the login flow.
  """
  @spec enroll(String.t(), String.t()) :: :ok
  def enroll(access_token, base_url) do
    GenServer.cast(__MODULE__, {:enroll, access_token, base_url})
  end

  @doc """
  Clear the stored trusted device token and its cache entry. Called before
  enrollment on login (to avoid sending a stale token for a different account
  while the async enrollment is in-flight) and on logout.
  """
  @spec clear() :: :ok
  def clear do
    GenServer.cast(__MODULE__, :clear)
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(_opts) do
    {:ok, %{token: load_persisted_token()}}
  end

  @impl GenServer
  def handle_call(:get_stored_token, _from, %{token: token} = state) do
    {:reply, token, state}
  end

  @impl GenServer
  def handle_cast({:enroll, access_token, base_url}, state) do
    case do_enroll(access_token, base_url) do
      {:ok, token} ->
        persist_token(token)
        Logger.debug("[trust] Device enrolled successfully")
        {:noreply, %{state | token: token}}

      {:error, reason} ->
        Logger.warning("[trust] Device enrollment failed: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_cast(:clear, state) do
    delete_persisted_token()
    {:noreply, %{state | token: nil}}
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp gate_enabled? do
    # Check the feature gate from the application environment.
    # In production this is refreshed from GrowthBook. For now we read
    # from Application config which can be toggled at runtime.
    Application.get_env(:claude_code, @trusted_device_gate, false)
  end

  defp do_enroll(access_token, base_url) do
    # Skip if env override is set — it always takes precedence over enrolled token.
    if System.get_env(@env_override) do
      Logger.debug("[trust] CLAUDE_TRUSTED_DEVICE_TOKEN set, skipping enrollment")
      {:error, :env_override_present}
    else
      url = String.trim_trailing(base_url, "/") <> "/api/auth/trusted_devices"
      hostname = :inet.gethostname() |> elem(1) |> to_string()
      platform = :os.type() |> format_platform()

      body = Jason.encode!(%{display_name: "Claude Code on #{hostname} · #{platform}"})

      headers = [
        {"Authorization", "Bearer #{access_token}"},
        {"Content-Type", "application/json"}
      ]

      case Req.post(url, body: body, headers: headers, receive_timeout: 10_000) do
        {:ok, %{status: status, body: body}} when status in [200, 201] ->
          case body do
            %{"device_token" => token} when is_binary(token) and token != "" ->
              {:ok, token}

            _ ->
              {:error, :missing_device_token}
          end

        {:ok, %{status: status}} ->
          {:error, {:http_error, status}}

        {:error, reason} ->
          {:error, {:request_failed, reason}}
      end
    end
  end

  defp format_platform({:unix, :darwin}), do: "darwin"
  defp format_platform({:unix, :linux}), do: "linux"
  defp format_platform({:win32, _}), do: "win32"
  defp format_platform(_), do: "unknown"

  # Persistence via application-level secure storage.
  # On Linux this writes to a protected config file; on macOS it would use
  # the keychain via a NIF. For portability we use ETS-backed persistent state
  # and optionally a file in the config home directory.

  defp config_dir do
    base =
      System.get_env("CLAUDE_HOME") ||
        Path.join(System.user_home!(), ".claude_code")

    Path.join(base, "trust")
  end

  defp token_path, do: Path.join(config_dir(), "device_token")

  defp load_persisted_token do
    path = token_path()

    case File.read(path) do
      {:ok, content} ->
        token = String.trim(content)
        if token == "", do: nil, else: token

      {:error, _} ->
        nil
    end
  end

  defp persist_token(token) do
    dir = config_dir()
    File.mkdir_p!(dir)
    # Write with restricted permissions (owner read/write only).
    path = token_path()
    File.write!(path, token)

    case :file.change_mode(String.to_charlist(path), 0o600) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("[trust] Could not chmod token file: #{inspect(reason)}")
    end
  end

  defp delete_persisted_token do
    path = token_path()
    File.rm(path)
    :ok
  end
end
