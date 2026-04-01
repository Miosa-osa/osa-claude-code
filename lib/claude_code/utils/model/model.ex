defmodule ClaudeCode.Utils.Model.Model do
  @moduledoc """
  Model selection and resolution logic.

  Ported from: src/utils/model/model.ts

  ## Responsibilities

  - Resolve model aliases (`"sonnet"`, `"opus"`, `"haiku"`, `"best"`, `"opusplan"`) to
    actual model ID strings.
  - Determine which model to use for the main loop based on user settings,
    environment variables, and subscription tier.
  - Produce human-readable display strings for model IDs.
  - Normalise model strings before sending to the API (strip `[1m]` / `[2m]`
    context suffixes that are not understood by the API).

  ## Legacy model remapping

  On the first-party API, Opus 4.0 and 4.1 are remapped to the current Opus
  default unless `CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP` is set.

  ## `[1m]` context suffix

  A `[1m]` suffix on an alias (e.g., `"sonnet[1m]"`) requests the 1M-context
  window variant.  The suffix is preserved through resolution and stripped only
  when calling `normalize_model_string_for_api/1` before sending to the API.
  """

  alias ClaudeCode.Utils.Model.Aliases
  alias ClaudeCode.Utils.Model.ModelStrings
  alias ClaudeCode.Utils.Model.Providers

  # ── Types ──────────────────────────────────────────────────────────────

  @type model_short_name :: String.t()
  @type model_name :: String.t()
  @type model_setting :: model_name() | nil

  # ── Permission mode atom (mirrors PermissionMode.ts) ──────────────────

  @type permission_mode :: :default | :plan | :accept_edits | :bypass_permissions

  # ── Small fast model ──────────────────────────────────────────────────

  @doc "Return the small, fast model for lightweight tasks."
  @spec get_small_fast_model() :: model_name()
  def get_small_fast_model do
    System.get_env("ANTHROPIC_SMALL_FAST_MODEL") || get_default_haiku_model()
  end

  @doc "Return true if the model is one of the non-custom Opus models."
  @spec is_non_custom_opus_model?(model_name()) :: boolean()
  def is_non_custom_opus_model?(model) do
    strings = ModelStrings.get_model_strings()

    model == strings[:opus40] ||
      model == strings[:opus41] ||
      model == strings[:opus45] ||
      model == strings[:opus46]
  end

  # ── Default models ────────────────────────────────────────────────────

  @doc "Return the default Opus model string."
  @spec get_default_opus_model() :: model_name()
  def get_default_opus_model do
    case System.get_env("ANTHROPIC_DEFAULT_OPUS_MODEL") do
      nil ->
        # Both first-party and 3P currently resolve to opus46; branches kept
        # separate because they will diverge at next model launch.
        ModelStrings.get_model_strings()[:opus46]

      override ->
        override
    end
  end

  @doc "Return the default Sonnet model string."
  @spec get_default_sonnet_model() :: model_name()
  def get_default_sonnet_model do
    case System.get_env("ANTHROPIC_DEFAULT_SONNET_MODEL") do
      nil ->
        strings = ModelStrings.get_model_strings()

        if Providers.get_api_provider() != :first_party do
          # 3P providers may not have Sonnet 4.6 yet
          strings[:sonnet45]
        else
          strings[:sonnet46]
        end

      override ->
        override
    end
  end

  @doc "Return the default Haiku model string."
  @spec get_default_haiku_model() :: model_name()
  def get_default_haiku_model do
    case System.get_env("ANTHROPIC_DEFAULT_HAIKU_MODEL") do
      nil ->
        # Haiku 4.5 is available on all platforms
        ModelStrings.get_model_strings()[:haiku45]

      override ->
        override
    end
  end

  @doc "Return the best (most capable) model."
  @spec get_best_model() :: model_name()
  def get_best_model, do: get_default_opus_model()

  # ── User-specified model setting ──────────────────────────────────────

  @doc """
  Return the model the user has configured, or `nil` if none.

  Priority:
  1. Session model override (from /model command) — stored in app env
  2. `ANTHROPIC_MODEL` environment variable
  3. `:model` key in settings
  """
  @spec get_user_specified_model_setting() :: model_setting() | nil
  def get_user_specified_model_setting do
    specified =
      case Application.get_env(:claude_code, :main_loop_model_override) do
        nil ->
          settings = Application.get_env(:claude_code, :settings, %{})
          System.get_env("ANTHROPIC_MODEL") || Map.get(settings, :model)

        override ->
          override
      end

    # Ignore the user-specified model if it is not in the allowlist.
    alias ClaudeCode.Utils.Model.ModelAllowlist

    if specified && !ModelAllowlist.is_model_allowed?(specified) do
      nil
    else
      specified
    end
  end

  # ── Main loop model ───────────────────────────────────────────────────

  @doc "Return the main loop model for the current session."
  @spec get_main_loop_model() :: model_name()
  def get_main_loop_model do
    case get_user_specified_model_setting() do
      nil -> get_default_main_loop_model()
      model -> parse_user_specified_model(model)
    end
  end

  @doc """
  Return the runtime main loop model, applying alias overrides for plan mode.

  - `"opusplan"` resolves to Opus in plan mode, Sonnet otherwise.
  - `"haiku"` resolves to Sonnet when in plan mode (minimum quality floor).
  """
  @spec get_runtime_main_loop_model(%{
          permission_mode: permission_mode(),
          main_loop_model: String.t(),
          exceeds_200k_tokens: boolean()
        }) :: model_name()
  def get_runtime_main_loop_model(%{
        permission_mode: permission_mode,
        main_loop_model: main_loop_model,
        exceeds_200k_tokens: exceeds_200k_tokens
      }) do
    cond do
      get_user_specified_model_setting() == "opusplan" &&
          permission_mode == :plan && !exceeds_200k_tokens ->
        get_default_opus_model()

      get_user_specified_model_setting() == "haiku" && permission_mode == :plan ->
        get_default_sonnet_model()

      true ->
        main_loop_model
    end
  end

  @doc "Convenience overload with default `exceeds_200k_tokens: false`."
  @spec get_runtime_main_loop_model(%{
          permission_mode: permission_mode(),
          main_loop_model: String.t()
        }) :: model_name()
  def get_runtime_main_loop_model(%{
        permission_mode: permission_mode,
        main_loop_model: main_loop_model
      }) do
    get_runtime_main_loop_model(%{
      permission_mode: permission_mode,
      main_loop_model: main_loop_model,
      exceeds_200k_tokens: false
    })
  end

  @doc "Return the default main loop model setting (before parsing aliases)."
  @spec get_default_main_loop_model_setting() :: model_name() | String.t()
  def get_default_main_loop_model_setting do
    # Max users get Opus as default
    if is_max_subscriber?() || is_team_premium_subscriber?() do
      get_default_opus_model() <> if(is_opus_1m_merge_enabled?(), do: "[1m]", else: "")
    else
      # PAYG, Enterprise, Team Standard, Pro get Sonnet as default
      get_default_sonnet_model()
    end
  end

  @doc "Return the default main loop model as a fully resolved model name."
  @spec get_default_main_loop_model() :: model_name()
  def get_default_main_loop_model do
    parse_user_specified_model(get_default_main_loop_model_setting())
  end

  # ── Subscription helpers (stubs — wire to real auth module when available) ──

  defp is_max_subscriber? do
    Application.get_env(:claude_code, :subscription_type) == :max
  end

  defp is_team_premium_subscriber? do
    Application.get_env(:claude_code, :subscription_type) == :team_premium
  end

  defp is_claude_ai_subscriber? do
    sub = Application.get_env(:claude_code, :subscription_type)
    sub != nil && sub != :payg
  end

  defp get_subscription_type do
    Application.get_env(:claude_code, :subscription_type)
  end

  defp is_pro_subscriber? do
    Application.get_env(:claude_code, :subscription_type) == :pro
  end

  @doc "Return true if the Opus 1M merge is enabled for this session."
  @spec is_opus_1m_merge_enabled?() :: boolean()
  def is_opus_1m_merge_enabled? do
    cond do
      is_1m_context_disabled?() -> false
      is_pro_subscriber?() -> false
      Providers.get_api_provider() != :first_party -> false
      # Fail closed when subscriber type is unknown
      is_claude_ai_subscriber?() && get_subscription_type() == nil -> false
      true -> true
    end
  end

  defp is_1m_context_disabled? do
    env_val = System.get_env("CLAUDE_CODE_DISABLE_1M_CONTEXT")
    env_val in ["1", "true", "TRUE"]
  end

  # ── Model alias resolution ────────────────────────────────────────────

  @doc """
  Resolve a user-specified model alias or name to a full model string.

  Supports the `[1m]` suffix on any alias to request the 1M context variant.
  Performs legacy Opus 4.0/4.1 remapping on the first-party API.
  """
  @spec parse_user_specified_model(model_name() | String.t()) :: model_name()
  def parse_user_specified_model(model_input) do
    model_trimmed = String.trim(model_input)
    normalized = String.downcase(model_trimmed)

    has_1m = has_1m_context?(normalized)

    model_string =
      if has_1m,
        do: String.trim(Regex.replace(~r/\[1m\]$/i, normalized, "")),
        else: normalized

    if Aliases.is_model_alias?(model_string) do
      resolve_alias(model_string, has_1m)
    else
      cond do
        # Legacy Opus remap on first-party API
        Providers.get_api_provider() == :first_party &&
            is_legacy_opus_first_party?(model_string) &&
            is_legacy_model_remap_enabled?() ->
          get_default_opus_model() <> if(has_1m, do: "[1m]", else: "")

        # Preserve original case for custom model names; only strip [1m] suffix
        has_1m ->
          String.trim(Regex.replace(~r/\[1m\]$/i, model_trimmed, "")) <> "[1m]"

        true ->
          model_trimmed
      end
    end
  end

  defp resolve_alias(alias_str, has_1m) do
    suffix = if has_1m, do: "[1m]", else: ""

    case alias_str do
      "opusplan" ->
        # Sonnet is default; Opus is used in plan mode
        get_default_sonnet_model() <> suffix

      "sonnet" ->
        get_default_sonnet_model() <> suffix

      "haiku" ->
        get_default_haiku_model() <> suffix

      "opus" ->
        get_default_opus_model() <> suffix

      "best" ->
        get_best_model()

      _ ->
        alias_str
    end
  end

  @doc """
  Resolve a skill's model frontmatter against the current model.

  If the skill model does not already carry a `[1m]` suffix but the current
  model has one, and the target model supports 1M context, the suffix is
  carried over.  This prevents unexpected autocompact when invoking a skill
  from a 1M-context session.
  """
  @spec resolve_skill_model_override(String.t(), String.t()) :: String.t()
  def resolve_skill_model_override(skill_model, current_model) do
    if has_1m_context?(skill_model) || !has_1m_context?(current_model) do
      skill_model
    else
      resolved = parse_user_specified_model(skill_model)

      if model_supports_1m?(resolved) do
        skill_model <> "[1m]"
      else
        skill_model
      end
    end
  end

  # ── Name canonicalisation ─────────────────────────────────────────────

  @doc """
  Strip date / provider suffixes from a first-party model ID to produce a
  short canonical name.

  Examples:
  - `"claude-3-7-sonnet-20250219"` → `"claude-3-7-sonnet"`
  - `"us.anthropic.claude-opus-4-6-v1:0"` → `"claude-opus-4-6"`
  """
  @spec first_party_name_to_canonical(model_name()) :: model_short_name()
  def first_party_name_to_canonical(name) do
    name = String.downcase(name)

    cond do
      String.contains?(name, "claude-opus-4-6") -> "claude-opus-4-6"
      String.contains?(name, "claude-opus-4-5") -> "claude-opus-4-5"
      String.contains?(name, "claude-opus-4-1") -> "claude-opus-4-1"
      String.contains?(name, "claude-opus-4") -> "claude-opus-4"
      String.contains?(name, "claude-sonnet-4-6") -> "claude-sonnet-4-6"
      String.contains?(name, "claude-sonnet-4-5") -> "claude-sonnet-4-5"
      String.contains?(name, "claude-sonnet-4") -> "claude-sonnet-4"
      String.contains?(name, "claude-haiku-4-5") -> "claude-haiku-4-5"
      String.contains?(name, "claude-3-7-sonnet") -> "claude-3-7-sonnet"
      String.contains?(name, "claude-3-5-sonnet") -> "claude-3-5-sonnet"
      String.contains?(name, "claude-3-5-haiku") -> "claude-3-5-haiku"
      String.contains?(name, "claude-3-opus") -> "claude-3-opus"
      String.contains?(name, "claude-3-sonnet") -> "claude-3-sonnet"
      String.contains?(name, "claude-3-haiku") -> "claude-3-haiku"
      true ->
        case Regex.run(~r/(claude-(\d+-\d+-)?\w+)/, name) do
          [_, match | _] -> match
          _ -> name
        end
    end
  end

  @doc "Map a full model string to a short canonical name unified across providers."
  @spec get_canonical_name(model_name()) :: model_short_name()
  def get_canonical_name(full_model_name) do
    first_party_name_to_canonical(ModelStrings.resolve_overridden_model(full_model_name))
  end

  # ── Display names ─────────────────────────────────────────────────────

  @doc "Return the human-readable display name for a public model, or nil."
  @spec get_public_model_display_name(model_name()) :: String.t() | nil
  def get_public_model_display_name(model) do
    strings = ModelStrings.get_model_strings()

    cond do
      model == strings[:opus46] -> "Opus 4.6"
      model == strings[:opus46] <> "[1m]" -> "Opus 4.6 (1M context)"
      model == strings[:opus45] -> "Opus 4.5"
      model == strings[:opus41] -> "Opus 4.1"
      model == strings[:opus40] -> "Opus 4"
      model == strings[:sonnet46] <> "[1m]" -> "Sonnet 4.6 (1M context)"
      model == strings[:sonnet46] -> "Sonnet 4.6"
      model == strings[:sonnet45] <> "[1m]" -> "Sonnet 4.5 (1M context)"
      model == strings[:sonnet45] -> "Sonnet 4.5"
      model == strings[:sonnet40] -> "Sonnet 4"
      model == strings[:sonnet40] <> "[1m]" -> "Sonnet 4 (1M context)"
      model == strings[:sonnet37] -> "Sonnet 3.7"
      model == strings[:sonnet35] -> "Sonnet 3.5"
      model == strings[:haiku45] -> "Haiku 4.5"
      model == strings[:haiku35] -> "Haiku 3.5"
      true -> nil
    end
  end

  @doc "Return a display string for a model, masking unknown/internal names."
  @spec render_model_name(model_name()) :: String.t()
  def render_model_name(model) do
    case get_public_model_display_name(model) do
      nil -> model
      name -> name
    end
  end

  @doc """
  Return the default model description shown to Claude.ai subscribers.
  """
  @spec get_claude_ai_user_default_model_description(boolean()) :: String.t()
  def get_claude_ai_user_default_model_description(fast_mode \\ false) do
    _ = fast_mode

    if is_max_subscriber?() || is_team_premium_subscriber?() do
      if is_opus_1m_merge_enabled?() do
        "Opus 4.6 with 1M context · Most capable for complex work"
      else
        "Opus 4.6 · Most capable for complex work"
      end
    else
      "Sonnet 4.6 · Best for everyday tasks"
    end
  end

  @doc "Render the default model setting as a human-readable string."
  @spec render_default_model_setting(model_name() | String.t()) :: String.t()
  def render_default_model_setting(setting) do
    if setting == "opusplan" do
      "Opus 4.6 in plan mode, else Sonnet 4.6"
    else
      render_model_name(parse_user_specified_model(setting))
    end
  end

  @doc "Return a human-readable string for a model setting option."
  @spec render_model_setting(model_name() | String.t()) :: String.t()
  def render_model_setting(setting) do
    cond do
      setting == "opusplan" -> "Opus Plan"
      Aliases.is_model_alias?(setting) -> capitalize(setting)
      true -> render_model_name(setting)
    end
  end

  @doc """
  Return a marketing name for a model ID (e.g., `"Opus 4.6"`), or nil if
  not recognized.  Always returns nil for Foundry since deployment IDs are
  user-defined and have no relation to the actual model.
  """
  @spec get_marketing_name_for_model(String.t()) :: String.t() | nil
  def get_marketing_name_for_model(model_id) do
    if Providers.get_api_provider() == :foundry do
      nil
    else
      has_1m = String.downcase(model_id) |> String.contains?("[1m]")
      canonical = get_canonical_name(model_id)

      cond do
        String.contains?(canonical, "claude-opus-4-6") ->
          if has_1m, do: "Opus 4.6 (with 1M context)", else: "Opus 4.6"

        String.contains?(canonical, "claude-opus-4-5") ->
          "Opus 4.5"

        String.contains?(canonical, "claude-opus-4-1") ->
          "Opus 4.1"

        String.contains?(canonical, "claude-opus-4") ->
          "Opus 4"

        String.contains?(canonical, "claude-sonnet-4-6") ->
          if has_1m, do: "Sonnet 4.6 (with 1M context)", else: "Sonnet 4.6"

        String.contains?(canonical, "claude-sonnet-4-5") ->
          if has_1m, do: "Sonnet 4.5 (with 1M context)", else: "Sonnet 4.5"

        String.contains?(canonical, "claude-sonnet-4") ->
          if has_1m, do: "Sonnet 4 (with 1M context)", else: "Sonnet 4"

        String.contains?(canonical, "claude-3-7-sonnet") ->
          "Claude 3.7 Sonnet"

        String.contains?(canonical, "claude-3-5-sonnet") ->
          "Claude 3.5 Sonnet"

        String.contains?(canonical, "claude-haiku-4-5") ->
          "Haiku 4.5"

        String.contains?(canonical, "claude-3-5-haiku") ->
          "Claude 3.5 Haiku"

        true ->
          nil
      end
    end
  end

  @doc """
  Return a safe author name for git commit trailers.
  Returns `"Claude {ModelName}"` for known models, or `"Claude ({model})"` for unknown ones.
  """
  @spec get_public_model_name(model_name()) :: String.t()
  def get_public_model_name(model) do
    case get_public_model_display_name(model) do
      nil -> "Claude (#{model})"
      name -> "Claude #{name}"
    end
  end

  @doc """
  Return a display string for a `model_setting` value.

  `nil` means "use the default" and produces a description like
  `"Default (Sonnet 4.6)"`.
  """
  @spec model_display_string(model_setting()) :: String.t()
  def model_display_string(nil) do
    "Default (#{get_default_main_loop_model()})"
  end

  def model_display_string(model) do
    resolved = parse_user_specified_model(model)
    if model == resolved, do: resolved, else: "#{model} (#{resolved})"
  end

  # ── API normalisation ─────────────────────────────────────────────────

  @doc """
  Strip `[1m]` / `[2m]` context suffixes before sending the model string to
  the Anthropic API, which does not understand these suffixes.
  """
  @spec normalize_model_string_for_api(String.t()) :: String.t()
  def normalize_model_string_for_api(model) do
    Regex.replace(~r/\[(1|2)m\]/i, model, "")
  end

  # ── Legacy model detection ────────────────────────────────────────────

  @legacy_opus_first_party [
    "claude-opus-4-20250514",
    "claude-opus-4-1-20250805",
    "claude-opus-4-0",
    "claude-opus-4-1"
  ]

  defp is_legacy_opus_first_party?(model), do: model in @legacy_opus_first_party

  @doc "Return true unless `CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP` is set."
  @spec is_legacy_model_remap_enabled?() :: boolean()
  def is_legacy_model_remap_enabled? do
    env = System.get_env("CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP")
    env not in ["1", "true", "TRUE"]
  end

  # ── Context window helpers ────────────────────────────────────────────

  @doc "Return true if the model string carries a `[1m]` context suffix."
  @spec has_1m_context?(String.t()) :: boolean()
  def has_1m_context?(model) do
    String.match?(model, ~r/\[1m\]$/i)
  end

  @doc "Return true if the model supports a 1M context window."
  @spec model_supports_1m?(model_name()) :: boolean()
  def model_supports_1m?(model) do
    canonical = get_canonical_name(model)
    String.contains?(canonical, "claude-opus") || String.contains?(canonical, "claude-sonnet-4")
  end

  # ── String utilities ──────────────────────────────────────────────────

  defp capitalize(str) when is_binary(str) and byte_size(str) > 0 do
    String.upcase(String.slice(str, 0, 1)) <> String.slice(str, 1..-1//1)
  end

  defp capitalize(str), do: str
end
