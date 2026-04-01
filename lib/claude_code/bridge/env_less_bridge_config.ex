defmodule ClaudeCode.Bridge.EnvLessBridgeConfig do
  @moduledoc """
  Configuration for the env-less (v2) REPL bridge path.

  Ported from: src/bridge/envLessBridgeConfig.ts

  "Env-less" = no Environments API layer. Distinct from "CCR v2" (the
  `/worker/*` transport protocol). This file manages timing, retry, and
  JWT-refresh config for the env-less path.

  ## Usage

      config = EnvLessBridgeConfig.get()
      # or
      {:ok, config} = EnvLessBridgeConfig.check_min_version(current_version)
  """

  @type t :: %{
          init_retry_max_attempts: pos_integer(),
          init_retry_base_delay_ms: pos_integer(),
          init_retry_jitter_fraction: float(),
          init_retry_max_delay_ms: pos_integer(),
          http_timeout_ms: pos_integer(),
          uuid_dedup_buffer_size: pos_integer(),
          heartbeat_interval_ms: pos_integer(),
          heartbeat_jitter_fraction: float(),
          token_refresh_buffer_ms: pos_integer(),
          teardown_archive_timeout_ms: pos_integer(),
          connect_timeout_ms: pos_integer(),
          min_version: String.t(),
          should_show_app_upgrade_message: boolean()
        }

  @doc "Default env-less bridge configuration."
  @spec default() :: t()
  def default do
    %{
      init_retry_max_attempts: 3,
      init_retry_base_delay_ms: 500,
      init_retry_jitter_fraction: 0.25,
      init_retry_max_delay_ms: 4_000,
      http_timeout_ms: 10_000,
      uuid_dedup_buffer_size: 2_000,
      heartbeat_interval_ms: 20_000,
      heartbeat_jitter_fraction: 0.1,
      token_refresh_buffer_ms: 300_000,
      teardown_archive_timeout_ms: 1_500,
      connect_timeout_ms: 15_000,
      min_version: "0.0.0",
      should_show_app_upgrade_message: false
    }
  end

  @doc """
  Fetch the env-less bridge timing config from GrowthBook.

  Read once per `initEnvLessBridgeCore` call — config is fixed for the
  lifetime of a bridge session.
  """
  @spec get() :: t()
  def get do
    raw =
      ClaudeCode.GrowthBook.get_feature_value_blocking(
        "tengu_bridge_repl_v2_config",
        default()
      )

    case validate(raw) do
      {:ok, config} -> config
      {:error, _} -> default()
    end
  end

  @doc """
  Returns an error message if `current_version` is below the minimum
  required for the env-less (v2) bridge path, or `nil` if fine.
  """
  @spec check_min_version(String.t()) :: String.t() | nil
  def check_min_version(current_version) do
    cfg = get()
    min_ver = cfg.min_version

    if min_ver != "0.0.0" and ClaudeCode.Semver.lt?(current_version, min_ver) do
      "Your version of Claude Code (#{current_version}) is too old for Remote Control.\n" <>
        "Version #{min_ver} or higher is required. Run `claude update` to update."
    end
  end

  @doc """
  Whether to nudge users toward upgrading their claude.ai app.

  True only when the v2 bridge is active AND `should_show_app_upgrade_message`
  is set — lets ops roll the v2 bridge before the app ships the new
  session-list query.
  """
  @spec should_show_app_upgrade_message?() :: boolean()
  def should_show_app_upgrade_message? do
    if ClaudeCode.Bridge.Enabled.env_less_bridge_enabled?() do
      get().should_show_app_upgrade_message
    else
      false
    end
  end

  @doc "Validate a raw GrowthBook config map."
  @spec validate(any()) :: {:ok, t()} | {:error, String.t()}
  def validate(raw) when is_map(raw) do
    d = default()

    with {:ok, init_attempts} <- validate_int_range(raw, "init_retry_max_attempts", 1, 10, d),
         {:ok, init_base} <- validate_int_min(raw, "init_retry_base_delay_ms", 100, d),
         {:ok, init_jitter} <- validate_float_range(raw, "init_retry_jitter_fraction", 0.0, 1.0, d),
         {:ok, init_max} <- validate_int_min(raw, "init_retry_max_delay_ms", 500, d),
         {:ok, http_timeout} <- validate_int_min(raw, "http_timeout_ms", 2_000, d),
         {:ok, uuid_buf} <- validate_int_range(raw, "uuid_dedup_buffer_size", 100, 50_000, d),
         {:ok, hb_interval} <- validate_int_range(raw, "heartbeat_interval_ms", 5_000, 30_000, d),
         {:ok, hb_jitter} <- validate_float_range(raw, "heartbeat_jitter_fraction", 0.0, 0.5, d),
         {:ok, refresh_buf} <- validate_int_range(raw, "token_refresh_buffer_ms", 30_000, 1_800_000, d),
         {:ok, teardown} <- validate_int_range(raw, "teardown_archive_timeout_ms", 500, 2_000, d),
         {:ok, connect_to} <- validate_int_range(raw, "connect_timeout_ms", 5_000, 60_000, d),
         {:ok, min_ver} <- validate_version(raw, d),
         {:ok, upgrade_msg} <- validate_bool(raw, "should_show_app_upgrade_message", d) do
      {:ok,
       %{
         init_retry_max_attempts: init_attempts,
         init_retry_base_delay_ms: init_base,
         init_retry_jitter_fraction: init_jitter,
         init_retry_max_delay_ms: init_max,
         http_timeout_ms: http_timeout,
         uuid_dedup_buffer_size: uuid_buf,
         heartbeat_interval_ms: hb_interval,
         heartbeat_jitter_fraction: hb_jitter,
         token_refresh_buffer_ms: refresh_buf,
         teardown_archive_timeout_ms: teardown,
         connect_timeout_ms: connect_to,
         min_version: min_ver,
         should_show_app_upgrade_message: upgrade_msg
       }}
    end
  end

  def validate(_), do: {:error, "not a map"}

  # ---------------------------------------------------------------------------
  # Private validation helpers
  # ---------------------------------------------------------------------------

  defp get_val(raw, key, defaults) do
    Map.get(raw, key) || Map.get(raw, String.to_atom(key)) || defaults[String.to_atom(key)]
  end

  defp validate_int_min(raw, key, min_val, defaults) do
    val = get_val(raw, key, defaults)

    case val do
      v when is_integer(v) and v >= min_val -> {:ok, v}
      _ -> {:error, "#{key} must be integer >= #{min_val}"}
    end
  end

  defp validate_int_range(raw, key, min_val, max_val, defaults) do
    val = get_val(raw, key, defaults)

    case val do
      v when is_integer(v) and v >= min_val and v <= max_val -> {:ok, v}
      _ -> {:error, "#{key} must be integer in [#{min_val}, #{max_val}]"}
    end
  end

  defp validate_float_range(raw, key, min_val, max_val, defaults) do
    val = get_val(raw, key, defaults)

    case val do
      v when is_number(v) and v >= min_val and v <= max_val -> {:ok, v * 1.0}
      _ -> {:error, "#{key} must be float in [#{min_val}, #{max_val}]"}
    end
  end

  defp validate_bool(raw, key, defaults) do
    val = get_val(raw, key, defaults)

    case val do
      v when is_boolean(v) -> {:ok, v}
      _ -> {:error, "#{key} must be boolean"}
    end
  end

  defp validate_version(raw, defaults) do
    val = get_val(raw, "min_version", defaults)

    case val do
      v when is_binary(v) ->
        # Validate it's a parseable semver
        if valid_semver?(v) do
          {:ok, v}
        else
          {:error, "min_version must be a valid semver string"}
        end

      _ ->
        {:error, "min_version must be a string"}
    end
  end

  defp valid_semver?(v) do
    case Regex.run(~r/^\d+\.\d+\.\d+/, v) do
      [_] -> true
      _ -> false
    end
  end
end
