defmodule ClaudeCode.Utils.ComputerUse.Gates do
  @moduledoc """
  Feature-gate helpers for the computer-use (Chicago) MCP surface.

  Ported from: src/utils/computerUse/gates.ts

  ## Overview

  The computer-use feature is gated on:

    1. A dynamic GrowthBook config (`tengu_malort_pedway`)
    2. A Max/Pro subscription (or `USER_TYPE=ant` bypass)
    3. An anti-dogfooding guard for Anthropic employees running from
       a monorepo dev environment

  ## Sub-gates (`CuSubGates`)

  Individual behaviour flags within a CU session:

    * `:pixel_validation`       — enable pixel-patch validation before clicks
    * `:clipboard_paste_multiline` — use clipboard for multi-line paste
    * `:mouse_animation`        — animate mouse movement between actions
    * `:hide_before_action`     — hide windows before performing actions
    * `:auto_target_display`    — auto-select the target display
    * `:clipboard_guard`        — guard clipboard contents before CU writes

  ## Coordinate mode

  `:pixels` (absolute screen coordinates) or `:normalized` (0.0–1.0 relative
  to the screen). Frozen on first read — coordinate mode must not change
  mid-session.
  """

  @type coordinate_mode :: :pixels | :normalized

  @type sub_gates :: %{
          pixel_validation: boolean(),
          clipboard_paste_multiline: boolean(),
          mouse_animation: boolean(),
          hide_before_action: boolean(),
          auto_target_display: boolean(),
          clipboard_guard: boolean()
        }

  @defaults %{
    enabled: false,
    pixel_validation: false,
    clipboard_paste_multiline: true,
    mouse_animation: true,
    hide_before_action: true,
    auto_target_display: true,
    clipboard_guard: true,
    coordinate_mode: :pixels
  }

  # ETS key for the frozen coordinate mode
  @coord_mode_key :cu_frozen_coordinate_mode
  @cache_table :claude_cu_gates_cache

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns `true` when computer-use is enabled for the current session.

  Disabled for Anthropic employees whose shell inherited monorepo dev config
  (`MONOREPO_ROOT_DIR` set) unless `ALLOW_ANT_COMPUTER_USE_MCP=1` overrides.
  """
  @spec chicago_enabled?() :: boolean()
  def chicago_enabled? do
    user_type = System.get_env("USER_TYPE")
    monorepo_dir = System.get_env("MONOREPO_ROOT_DIR")
    allow_ant = System.get_env("ALLOW_ANT_COMPUTER_USE_MCP") in ["1", "true"]

    if user_type == "ant" and monorepo_dir != nil and not allow_ant do
      false
    else
      has_required_subscription?() and read_config().enabled
    end
  end

  @doc """
  Return the sub-gate flags for the current session.
  """
  @spec sub_gates() :: sub_gates()
  def sub_gates do
    cfg = read_config()

    %{
      pixel_validation: cfg.pixel_validation,
      clipboard_paste_multiline: cfg.clipboard_paste_multiline,
      mouse_animation: cfg.mouse_animation,
      hide_before_action: cfg.hide_before_action,
      auto_target_display: cfg.auto_target_display,
      clipboard_guard: cfg.clipboard_guard
    }
  end

  @doc """
  Return the coordinate mode. Frozen on first read to prevent mid-session
  changes from desynchronising the model's understanding of coordinates.
  """
  @spec coordinate_mode() :: coordinate_mode()
  def coordinate_mode do
    ensure_cache()

    case :ets.lookup(@cache_table, @coord_mode_key) do
      [{_, mode}] ->
        mode

      [] ->
        mode = read_config().coordinate_mode
        :ets.insert(@cache_table, {@coord_mode_key, mode})
        mode
    end
  end

  @doc "Clear the frozen coordinate mode (for testing only)."
  @spec reset_coordinate_mode() :: :ok
  def reset_coordinate_mode do
    ensure_cache()
    :ets.delete(@cache_table, @coord_mode_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp has_required_subscription? do
    user_type = System.get_env("USER_TYPE")

    if user_type == "ant" do
      true
    else
      # Read subscription tier from auth config
      tier = subscription_type()
      tier in ["max", "pro"]
    end
  end

  # Read subscription type from the credentials store.
  defp subscription_type do
    case ClaudeCode.Utils.SecureStorage.get("subscription_type") do
      {:ok, tier} when is_binary(tier) -> tier
      _ -> "free"
    end
  rescue
    _ -> "free"
  end

  # Merge dynamic config over defaults. GrowthBook config is read from the
  # application environment (`config :claude_code, :growthbook_overrides`).
  defp read_config do
    dynamic =
      Application.get_env(:claude_code, :growthbook_overrides, %{})
      |> Map.get("tengu_malort_pedway", %{})

    @defaults
    |> Map.merge(normalize_dynamic(dynamic))
  end

  defp normalize_dynamic(m) when is_map(m) do
    Enum.reduce(m, %{}, fn {k, v}, acc ->
      try do
        key = k |> to_string() |> Macro.underscore() |> String.to_existing_atom()
        Map.put(acc, key, v)
      rescue
        ArgumentError -> acc
      end
    end)
  end

  defp normalize_dynamic(_), do: %{}

  defp ensure_cache do
    case :ets.whereis(@cache_table) do
      :undefined ->
        :ets.new(@cache_table, [:set, :public, :named_table])
        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end
end
