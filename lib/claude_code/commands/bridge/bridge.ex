defmodule ClaudeCode.Commands.Bridge do
  @moduledoc """
  /remote-control command — manage the bidirectional IDE bridge connection.

  Ported from: src/commands/bridge/bridge.tsx

  ## What the bridge does

  When enabled, `replBridgeEnabled` in AppState is set to `true`. The bridge
  layer (in the TS source: `useReplBridge` in REPL.tsx) then:
    1. Registers a remote environment with the claude.ai backend.
    2. Creates a session record containing the current conversation.
    3. Polls for work items (tool calls) from the web UI.
    4. Connects an ingress WebSocket for bidirectional messaging.

  ## Command variants

  - `/remote-control`          — enable (or disconnect if already active).
  - `/remote-control <name>`   — enable with a custom display name.

  ## Pre-flight checks

  Before enabling, the command verifies:
    1. Organisation policy permits remote control.
    2. The bridge feature flag is on and the installed CLI meets the minimum
       version for the active bridge variant (v1 env-based vs v2 env-less).
    3. A valid bridge access token exists (user has run /login).

  ## Disconnect dialog

  When the bridge is already active (and not in outbound-only / CCR mirror
  mode), the command shows a disconnect dialog instead of enabling again.

  In the Elixir port, `call/1` returns a tagged result that a TUI layer
  can act on:
    - `{:ok, :connect, session_name}` — start the bridge with given name.
    - `{:ok, :disconnect}` — stop the bridge.
    - `{:ok, :already_active, session_url}` — bridge is active, show status.
    - `{:ok, :show_first_time_dialog}` — user hasn't seen the remote callout.
    - `{:error, reason}` — pre-flight failure message.
  """

  require Logger

  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.State.AppState
  alias ClaudeCode.State.Store

  @remote_control_disconnected_msg "Remote Control disconnected."

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Handle the /remote-control command.

  `args` — optional display name for the remote session.

  Returns a tagged tuple that callers pattern-match on to drive the TUI.
  """
  @spec call(String.t()) ::
          {:ok, :connect, name :: String.t() | nil}
          | {:ok, :disconnect}
          | {:ok, :already_active, url :: String.t() | nil}
          | {:ok, :show_first_time_dialog, name :: String.t() | nil}
          | {:error, String.t()}
  def call(args \\ "") do
    name = if args && String.trim(args) != "", do: String.trim(args), else: nil
    app_state = Store.get()

    bridge_connected = app_state.repl_bridge_connected
    bridge_enabled = app_state.repl_bridge_enabled
    bridge_outbound_only = app_state.repl_bridge_outbound_only

    # If already in full bidirectional mode, show disconnect option.
    # Outbound-only (CCR mirror) does NOT count — we upgrade it instead.
    if (bridge_connected or bridge_enabled) and not bridge_outbound_only do
      session_url = app_state.repl_bridge_session_url || app_state.repl_bridge_connect_url
      {:ok, :already_active, session_url}
    else
      case check_bridge_prerequisites() do
        {:error, reason} ->
          Analytics.log_event("tengu_bridge_command", %{action: "preflight_failed"})
          {:error, reason}

        :ok ->
          # First-time remote callout check (mirrors shouldShowRemoteCallout())
          if should_show_remote_callout?() do
            {:ok, :show_first_time_dialog, name}
          else
            Analytics.log_event("tengu_bridge_command", %{action: "connect"})
            {:ok, :connect, name}
          end
      end
    end
  end

  @doc """
  Enable the bridge in AppState.

  Called by the TUI after the user confirms (either first-time dialog or
  direct enable). Sets `repl_bridge_enabled`, `repl_bridge_explicit`, clears
  outbound-only flag, and optionally stores the display name.
  """
  @spec enable(name :: String.t() | nil) :: :ok
  def enable(name \\ nil) do
    Store.update(fn state ->
      if state.repl_bridge_enabled and not state.repl_bridge_outbound_only do
        state
      else
        state
        |> Map.put(:repl_bridge_enabled, true)
        |> Map.put(:repl_bridge_explicit, true)
        |> Map.put(:repl_bridge_outbound_only, false)
        |> then(fn s ->
          if name, do: Map.put(s, :repl_bridge_initial_name, name), else: s
        end)
      end
    end)

    :ok
  end

  @doc """
  Disable the bridge in AppState.

  Called when the user confirms disconnection.
  """
  @spec disable() :: {:ok, String.t()}
  def disable do
    Store.update(fn state ->
      if not state.repl_bridge_enabled do
        state
      else
        state
        |> Map.put(:repl_bridge_enabled, false)
        |> Map.put(:repl_bridge_explicit, false)
        |> Map.put(:repl_bridge_outbound_only, false)
      end
    end)

    Analytics.log_event("tengu_bridge_command", %{action: "disconnect"})
    {:ok, @remote_control_disconnected_msg}
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp check_bridge_prerequisites do
    with :ok <- check_policy(),
         :ok <- check_feature_flags(),
         :ok <- check_access_token() do
      :ok
    end
  end

  defp check_policy do
    case Application.get_env(:claude_code, :check_policy_fn) do
      f when is_function(f, 1) ->
        if f.("allow_remote_control"),
          do: :ok,
          else: {:error, "Remote Control is disabled by your organization's policy."}

      _ ->
        :ok
    end
  end

  defp check_feature_flags do
    case Application.get_env(:claude_code, :get_bridge_disabled_reason_fn) do
      f when is_function(f, 0) ->
        case f.() do
          nil -> :ok
          reason -> {:error, reason}
        end

      _ ->
        :ok
    end
  end

  defp check_access_token do
    case Application.get_env(:claude_code, :get_bridge_access_token_fn) do
      f when is_function(f, 0) ->
        if f.(),
          do: :ok,
          else: {:error, "Remote Control requires /login. Run /login to sign in."}

      _ ->
        :ok
    end
  end

  defp should_show_remote_callout? do
    case Application.get_env(:claude_code, :should_show_remote_callout_fn) do
      f when is_function(f, 0) -> f.()
      _ -> false
    end
  end
end
