defmodule ClaudeCode.Utils.Permissions.PermissionMode do
  @moduledoc """
  Permission mode definitions, configuration, and helper functions.

  Ported from: src/utils/permissions/PermissionMode.ts

  Permission modes control how Claude requests and receives authorization to
  use tools during a session.

  ## Modes

  - `:default` — standard mode, prompts on sensitive operations
  - `:plan` — plan-only mode, no write operations permitted
  - `:accept_edits` — automatically accepts file-edit operations inside the
    working directory
  - `:bypass_permissions` — skips all permission prompts (dangerous)
  - `:dont_ask` — never asks the user for permission
  - `:auto` — AI-driven classifier decides (Anthropic-internal only)
  - `:bubble` — permission decision bubbles up to parent agent (internal)

  ## External vs internal modes

  External-facing SDKs and API callers only see the "external" subset of
  modes. The `:auto` and `:bubble` modes are Anthropic-internal and map back
  to `:default` in external contexts.
  """

  @type permission_mode ::
          :default
          | :plan
          | :accept_edits
          | :bypass_permissions
          | :dont_ask
          | :auto
          | :bubble

  @type external_permission_mode ::
          :default
          | :plan
          | :accept_edits
          | :bypass_permissions
          | :dont_ask

  @type mode_color_key :: :text | :plan_mode | :permission | :auto_accept | :error | :warning

  @type permission_mode_config :: %{
          title: String.t(),
          short_title: String.t(),
          symbol: String.t(),
          color: mode_color_key(),
          external: external_permission_mode()
        }

  @permission_modes [
    :default,
    :plan,
    :accept_edits,
    :bypass_permissions,
    :dont_ask,
    :auto,
    :bubble
  ]

  @external_permission_modes [
    :default,
    :plan,
    :accept_edits,
    :bypass_permissions,
    :dont_ask
  ]

  # Pause icon unicode character
  @pause_icon "\u23F8"

  @permission_mode_config %{
    default: %{
      title: "Default",
      short_title: "Default",
      symbol: "",
      color: :text,
      external: :default
    },
    plan: %{
      title: "Plan Mode",
      short_title: "Plan",
      symbol: @pause_icon,
      color: :plan_mode,
      external: :plan
    },
    accept_edits: %{
      title: "Accept edits",
      short_title: "Accept",
      symbol: "\u23F5\u23F5",
      color: :auto_accept,
      external: :accept_edits
    },
    bypass_permissions: %{
      title: "Bypass Permissions",
      short_title: "Bypass",
      symbol: "\u23F5\u23F5",
      color: :error,
      external: :bypass_permissions
    },
    dont_ask: %{
      title: "Don't Ask",
      short_title: "DontAsk",
      symbol: "\u23F5\u23F5",
      color: :error,
      external: :dont_ask
    },
    auto: %{
      title: "Auto mode",
      short_title: "Auto",
      symbol: "\u23F5\u23F5",
      color: :warning,
      external: :default
    }
  }

  @doc "Returns all valid permission mode atoms."
  @spec permission_modes() :: [permission_mode()]
  def permission_modes, do: @permission_modes

  @doc "Returns all external-facing permission mode atoms."
  @spec external_permission_modes() :: [external_permission_mode()]
  def external_permission_modes, do: @external_permission_modes

  @doc """
  Returns true if the given mode is an external-facing permission mode.
  `:auto` and `:bubble` are Anthropic-internal and are not external modes.
  """
  @spec external_permission_mode?(permission_mode()) :: boolean()
  def external_permission_mode?(mode) do
    mode not in [:auto, :bubble]
  end

  @doc "Converts an internal mode to its external equivalent."
  @spec to_external_permission_mode(permission_mode()) :: external_permission_mode()
  def to_external_permission_mode(mode) do
    get_mode_config(mode).external
  end

  @doc """
  Parses a string into a permission mode atom. Falls back to `:default` for
  unrecognised values.
  """
  @spec permission_mode_from_string(String.t()) :: permission_mode()
  def permission_mode_from_string(str) do
    atom =
      str
      |> Macro.underscore()
      |> String.to_existing_atom()

    if atom in @permission_modes, do: atom, else: :default
  rescue
    ArgumentError -> :default
  end

  @doc "Returns the human-readable title for a permission mode."
  @spec permission_mode_title(permission_mode()) :: String.t()
  def permission_mode_title(mode) do
    get_mode_config(mode).title
  end

  @doc "Returns true if the mode is the default (`:default`) or nil."
  @spec default_mode?(permission_mode() | nil) :: boolean()
  def default_mode?(nil), do: true
  def default_mode?(:default), do: true
  def default_mode?(_), do: false

  @doc "Returns the short title for a permission mode."
  @spec permission_mode_short_title(permission_mode()) :: String.t()
  def permission_mode_short_title(mode) do
    get_mode_config(mode).short_title
  end

  @doc "Returns the display symbol for a permission mode."
  @spec permission_mode_symbol(permission_mode()) :: String.t()
  def permission_mode_symbol(mode) do
    get_mode_config(mode).symbol
  end

  @doc "Returns the color key for a permission mode."
  @spec get_mode_color(permission_mode()) :: mode_color_key()
  def get_mode_color(mode) do
    get_mode_config(mode).color
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec get_mode_config(permission_mode()) :: permission_mode_config()
  defp get_mode_config(mode) do
    Map.get(@permission_mode_config, mode, @permission_mode_config.default)
  end
end
