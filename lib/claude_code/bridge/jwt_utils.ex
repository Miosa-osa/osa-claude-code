defmodule ClaudeCode.Bridge.JwtUtils do
  @moduledoc """
  JWT decode and token refresh scheduling utilities for the bridge.

  Ported from: src/bridge/jwtUtils.ts

  Provides:
  - `decode_jwt_payload/1`         — decode a JWT's payload segment without verifying the signature
  - `decode_jwt_expiry/1`          — decode the `exp` claim from a JWT
  - `create_token_refresh_scheduler/1` — proactive refresh before expiry
  """

  require Logger

  @token_refresh_buffer_ms 5 * 60 * 1_000
  @fallback_refresh_interval_ms 30 * 60 * 1_000
  @max_refresh_failures 3
  @refresh_retry_delay_ms 60_000

  # ---------------------------------------------------------------------------
  # JWT decoding
  # ---------------------------------------------------------------------------

  @doc """
  Decode a JWT's payload segment without verifying the signature.

  Strips the `sk-ant-si-` session-ingress prefix if present.
  Returns `{:ok, payload_map}` or `{:error, reason}`.
  """
  @spec decode_jwt_payload(String.t()) :: {:ok, map()} | {:error, :malformed}
  def decode_jwt_payload(token) when is_binary(token) do
    jwt = if String.starts_with?(token, "sk-ant-si-"), do: String.slice(token, 10, byte_size(token)), else: token

    case String.split(jwt, ".") do
      [_header, payload, _sig | _] ->
        case Base.url_decode64(payload, padding: false) do
          {:ok, decoded} ->
            case Jason.decode(decoded) do
              {:ok, map} -> {:ok, map}
              {:error, _} -> {:error, :malformed}
            end

          :error ->
            {:error, :malformed}
        end

      _ ->
        {:error, :malformed}
    end
  end

  @doc """
  Decode the `exp` (expiry) claim from a JWT without verifying the signature.

  Returns `{:ok, exp_unix_seconds}` or `{:error, reason}`.
  """
  @spec decode_jwt_expiry(String.t()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def decode_jwt_expiry(token) do
    case decode_jwt_payload(token) do
      {:ok, %{"exp" => exp}} when is_integer(exp) -> {:ok, exp}
      {:ok, _} -> {:error, :no_exp_claim}
      err -> err
    end
  end

  @doc """
  Compute how many milliseconds until the refresh should fire for `token`.

  Returns `{:ok, delay_ms}` where delay_ms may be 0 (refresh immediately)
  or `{:error, reason}` if the JWT is not decodable.
  """
  @spec milliseconds_until_refresh(String.t()) :: {:ok, integer()} | {:error, atom()}
  def milliseconds_until_refresh(token, buffer_ms \\ @token_refresh_buffer_ms) do
    case decode_jwt_expiry(token) do
      {:ok, exp} ->
        now_ms = System.system_time(:millisecond)
        delay_ms = exp * 1_000 - now_ms - buffer_ms
        {:ok, max(0, delay_ms)}

      err ->
        err
    end
  end

  # ---------------------------------------------------------------------------
  # Token refresh scheduler
  # ---------------------------------------------------------------------------

  @doc """
  Create a token refresh scheduler that proactively refreshes session tokens
  before they expire.

  Options:
  - `:get_access_token` — zero-arity function returning `String.t() | nil`
  - `:on_refresh`       — `fn(session_id, oauth_token) -> any()`
  - `:label`            — string for log messages (e.g. `"bridge"`)
  - `:refresh_buffer_ms`— how long before expiry to fire (default 5 min)

  Returns a map with four functions:
  - `:schedule`              — schedule refresh from a JWT token string
  - `:schedule_from_expires_in` — schedule from an explicit TTL in seconds
  - `:cancel`                — cancel refresh for one session
  - `:cancel_all`            — cancel all refreshes
  """
  @spec create_token_refresh_scheduler(keyword()) :: map()
  def create_token_refresh_scheduler(opts) do
    get_access_token = Keyword.fetch!(opts, :get_access_token)
    on_refresh = Keyword.fetch!(opts, :on_refresh)
    label = Keyword.get(opts, :label, "bridge")
    refresh_buffer_ms = Keyword.get(opts, :refresh_buffer_ms, @token_refresh_buffer_ms)

    # Use an Agent to hold mutable scheduler state
    {:ok, agent} =
      Agent.start_link(fn ->
        %{
          timers: %{},
          failure_counts: %{},
          generations: %{}
        }
      end)

    schedule = fn session_id, token ->
      case decode_jwt_expiry(token) do
        {:error, _} ->
          Logger.debug(
            "[#{label}:token] Could not decode JWT expiry for sessionId=#{session_id}, keeping existing timer"
          )

          :ok

        {:ok, exp} ->
          Agent.update(agent, fn state ->
            # Cancel existing timer
            state =
              case state.timers[session_id] do
                nil -> state
                tref ->
                  Process.cancel_timer(tref)
                  %{state | timers: Map.delete(state.timers, session_id)}
              end

            # Bump generation
            gen = (state.generations[session_id] || 0) + 1
            state = put_in(state, [:generations, session_id], gen)

            expiry_ms = exp * 1_000
            delay_ms = max(0, expiry_ms - System.system_time(:millisecond) - refresh_buffer_ms)

            expiry_date = DateTime.from_unix!(exp) |> DateTime.to_iso8601()
            Logger.debug("[#{label}:token] Scheduled token refresh for sessionId=#{session_id} in #{format_duration(delay_ms)} (expires=#{expiry_date})")

            tref =
              Process.send_after(
                self(),
                {:token_refresh, agent, session_id, gen, get_access_token, on_refresh, label,
                 refresh_buffer_ms},
                delay_ms
              )

            put_in(state, [:timers, session_id], tref)
          end)
      end
    end

    schedule_from_expires_in = fn session_id, expires_in_seconds ->
      Agent.update(agent, fn state ->
        state =
          case state.timers[session_id] do
            nil -> state
            tref ->
              Process.cancel_timer(tref)
              %{state | timers: Map.delete(state.timers, session_id)}
          end

        gen = (state.generations[session_id] || 0) + 1
        state = put_in(state, [:generations, session_id], gen)

        delay_ms = max(30_000, expires_in_seconds * 1_000 - refresh_buffer_ms)

        Logger.debug(
          "[#{label}:token] Scheduled token refresh for sessionId=#{session_id} in #{format_duration(delay_ms)} (expires_in=#{expires_in_seconds}s)"
        )

        tref =
          Process.send_after(
            self(),
            {:token_refresh, agent, session_id, gen, get_access_token, on_refresh, label,
             refresh_buffer_ms},
            delay_ms
          )

        put_in(state, [:timers, session_id], tref)
      end)
    end

    cancel = fn session_id ->
      Agent.update(agent, fn state ->
        gen = (state.generations[session_id] || 0) + 1
        state = put_in(state, [:generations, session_id], gen)

        case state.timers[session_id] do
          nil ->
            state

          tref ->
            Process.cancel_timer(tref)

            state
            |> Map.update!(:timers, &Map.delete(&1, session_id))
            |> Map.update!(:failure_counts, &Map.delete(&1, session_id))
        end
      end)
    end

    cancel_all = fn ->
      Agent.update(agent, fn state ->
        # Bump all generations
        new_gens = Map.new(state.generations, fn {k, v} -> {k, v + 1} end)

        # Cancel all timers
        Enum.each(Map.values(state.timers), &Process.cancel_timer/1)

        %{state | timers: %{}, failure_counts: %{}, generations: new_gens}
      end)
    end

    %{
      schedule: schedule,
      schedule_from_expires_in: schedule_from_expires_in,
      cancel: cancel,
      cancel_all: cancel_all,
      _agent: agent
    }
  end

  @doc "Handle a token_refresh message sent by the scheduler."
  def handle_token_refresh(
        agent,
        session_id,
        expected_gen,
        get_access_token,
        on_refresh,
        label,
        refresh_buffer_ms
      ) do
    state = Agent.get(agent, & &1)

    if state.generations[session_id] != expected_gen do
      Logger.debug(
        "[#{label}:token] doRefresh for sessionId=#{session_id} stale (gen #{expected_gen} vs #{state.generations[session_id]}), skipping"
      )
    else
      oauth_token =
        try do
          get_access_token.()
        rescue
          e ->
            Logger.error("[#{label}:token] getAccessToken threw for sessionId=#{session_id}: #{Exception.message(e)}")
            nil
        end

      if is_nil(oauth_token) do
        failures = (state.failure_counts[session_id] || 0) + 1
        Agent.update(agent, &put_in(&1, [:failure_counts, session_id], failures))

        Logger.error(
          "[#{label}:token] No OAuth token available for refresh, sessionId=#{session_id} (failure #{failures}/#{@max_refresh_failures})"
        )

        if failures < @max_refresh_failures do
          Process.send_after(
            self(),
            {:token_refresh, agent, session_id, expected_gen, get_access_token, on_refresh,
             label, refresh_buffer_ms},
            @refresh_retry_delay_ms
          )
        end
      else
        Agent.update(agent, &Map.update!(&1, :failure_counts, fn fc -> Map.delete(fc, session_id) end))

        Logger.debug(
          "[#{label}:token] Refreshing token for sessionId=#{session_id}: new token prefix=#{String.slice(oauth_token, 0, 15)}…"
        )

        on_refresh.(session_id, oauth_token)

        # Schedule follow-up refresh
        tref =
          Process.send_after(
            self(),
            {:token_refresh, agent, session_id, expected_gen, get_access_token, on_refresh,
             label, refresh_buffer_ms},
            @fallback_refresh_interval_ms
          )

        Agent.update(agent, &put_in(&1, [:timers, session_id], tref))

        Logger.debug(
          "[#{label}:token] Scheduled follow-up refresh for sessionId=#{session_id} in #{format_duration(@fallback_refresh_interval_ms)}"
        )
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp format_duration(ms) when ms < 60_000, do: "#{round(ms / 1_000)}s"

  defp format_duration(ms) do
    m = div(ms, 60_000)
    s = round(rem(ms, 60_000) / 1_000)
    if s > 0, do: "#{m}m #{s}s", else: "#{m}m"
  end
end
