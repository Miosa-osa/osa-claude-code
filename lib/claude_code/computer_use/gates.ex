defmodule ClaudeCode.ComputerUse.Gates do
  @moduledoc """
  Feature gating for computer use ("Chicago").

  Controls whether the computer-use MCP tools are exposed to the model.
  Three gates must all pass for computer use to be enabled:

  1. **Subscription tier** — `max` or `pro` (or `ant` for internal testing)
  2. **Feature flag** — `tengu_malort_pedway` in GrowthBook / application config
  3. **Platform** — not running in a monorepo dev environment (ant bypass)

  ## Sub-gates (feature flags within computer use)

  Once the top-level gate passes, individual capabilities are controlled by
  sub-gates within the `tengu_malort_pedway` config object:

  | Sub-gate               | Default | Description                              |
  |------------------------|---------|------------------------------------------|
  | `pixel_validation`     | false   | Validate pixel coordinates before click  |
  | `clipboard_paste_multiline` | true | Use clipboard paste for multi-line type |
  | `mouse_animation`      | true    | Animated mouse movement for drag ops     |
  | `hide_before_action`   | true    | Hide unrelated windows before screenshot |
  | `auto_target_display`  | true    | Automatically target the active display  |
  | `clipboard_guard`      | true    | Guard clipboard restore after paste      |

  ## Coordinate mode

  `coordinate_mode` is frozen at first read so screenshots and click
  transforms stay coherent within a session. A mid-session GrowthBook flip
  would otherwise tell the model "pixels" while transforming clicks as
  normalized — which would misplace every click.
  """

  # ---------------------------------------------------------------------------
  # Config keys
  # ---------------------------------------------------------------------------

  @config_key :tengu_malort_pedway
  @subscription_key :subscription_type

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

  # Frozen at first read — see module doc.
  @coordinate_mode_key :__cu_frozen_coordinate_mode__

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns true if the computer-use feature should be exposed to the model.

  Checks subscription tier, monorepo exclusion, and the feature flag.
  """
  @spec chicago_enabled?() :: boolean()
  def chicago_enabled? do
    not monorepo_excluded?() and
      has_required_subscription?() and
      read_config().enabled
  end

  @doc """
  Returns the sub-gate configuration map (without the top-level `enabled`
  and `coordinate_mode` fields which are handled separately).
  """
  @spec sub_gates() :: map()
  def sub_gates do
    config = read_config()

    Map.take(config, [
      :pixel_validation,
      :clipboard_paste_multiline,
      :mouse_animation,
      :hide_before_action,
      :auto_target_display,
      :clipboard_guard
    ])
  end

  @doc """
  Return the coordinate mode. Frozen at first call so it stays coherent
  across a session even if the feature flag changes mid-session.
  """
  @spec coordinate_mode() :: :pixels | :normalized
  def coordinate_mode do
    case :persistent_term.get(@coordinate_mode_key, nil) do
      nil ->
        mode = read_config().coordinate_mode
        :persistent_term.put(@coordinate_mode_key, mode)
        mode

      frozen ->
        frozen
    end
  end

  @doc "Reset the frozen coordinate mode (for testing only)."
  @spec reset_coordinate_mode_for_testing() :: :ok
  def reset_coordinate_mode_for_testing do
    :persistent_term.erase(@coordinate_mode_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp read_config do
    base = @defaults

    overrides =
      Application.get_env(:claude_code, @config_key, %{})
      |> normalize_keys()

    Map.merge(base, overrides)
  end

  # Convert string keys from JSON config to atoms, ignoring unknown keys.
  defp normalize_keys(map) when is_map(map) do
    known_keys = Map.keys(@defaults) |> Enum.map(&Atom.to_string/1)

    map
    |> Enum.flat_map(fn {k, v} ->
      k_str = to_string(k)
      if k_str in known_keys do
        [{String.to_existing_atom(k_str), normalize_value(k_str, v)}]
      else
        []
      end
    end)
    |> Map.new()
  end

  defp normalize_keys(_), do: %{}

  defp normalize_value("coordinate_mode", "normalized"), do: :normalized
  defp normalize_value("coordinate_mode", _), do: :pixels
  defp normalize_value(_, v) when is_boolean(v), do: v
  defp normalize_value(_, v), do: v

  defp has_required_subscription? do
    # Internal users bypass the subscription check
    if System.get_env("USER_TYPE") == "ant" do
      true
    else
      tier = Application.get_env(:claude_code, @subscription_key, :free)
      tier in [:max, :pro]
    end
  end

  # Exclude ant users who have monorepo access (they use the desktop app instead).
  # ALLOW_ANT_COMPUTER_USE_MCP=1 overrides this exclusion for testing.
  defp monorepo_excluded? do
    System.get_env("USER_TYPE") == "ant" and
      System.get_env("MONOREPO_ROOT_DIR") != nil and
      System.get_env("ALLOW_ANT_COMPUTER_USE_MCP") not in ["1", "true"]
  end
end
