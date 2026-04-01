defmodule ClaudeCode.Utils.Model.ModelOptions do
  @moduledoc """
  Model picker option builders.

  Ported from: src/utils/model/modelOptions.ts

  Produces the list of `ModelOption` structs shown to the user in the `/model`
  picker.  The list varies by subscription tier (Max/Team-Premium, Pro/Standard,
  PAYG 1P, PAYG 3P, and Ant-internal users).
  """

  alias ClaudeCode.Utils.Model.Model
  alias ClaudeCode.Utils.Model.ModelAllowlist
  alias ClaudeCode.Utils.Model.ModelStrings
  alias ClaudeCode.Utils.Model.Providers

  @type model_option :: %{
          required(:value) => String.t() | nil,
          required(:label) => String.t(),
          required(:description) => String.t(),
          optional(:description_for_model) => String.t()
        }

  # ── Public API ─────────────────────────────────────────────────────────

  @doc "Return the model picker options for the current user/provider context."
  @spec get_model_options(boolean()) :: [model_option()]
  def get_model_options(fast_mode \\ false) do
    options = get_model_options_base(fast_mode)

    options =
      case System.get_env("ANTHROPIC_CUSTOM_MODEL_OPTION") do
        nil ->
          options

        env_custom when is_binary(env_custom) ->
          if Enum.any?(options, fn o -> o[:value] == env_custom end) do
            options
          else
            label = System.get_env("ANTHROPIC_CUSTOM_MODEL_OPTION_NAME") || env_custom
            description = System.get_env("ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION") ||
              "Custom model (#{env_custom})"
            options ++ [%{value: env_custom, label: label, description: description}]
          end
      end

    # Append any additional model options from global config cache
    additional = Application.get_env(:claude_code, :additional_model_options_cache, [])

    options =
      Enum.reduce(additional, options, fn opt, acc ->
        if Enum.any?(acc, fn o -> o[:value] == opt[:value] end) do
          acc
        else
          acc ++ [opt]
        end
      end)

    # Add custom model from current or initial model setting if not already listed
    current_model = Model.get_user_specified_model_setting()
    initial_model = Application.get_env(:claude_code, :initial_main_loop_model)

    custom_model =
      cond do
        current_model != nil -> current_model
        initial_model != nil -> initial_model
        true -> nil
      end

    options =
      cond do
        is_nil(custom_model) ->
          options

        Enum.any?(options, fn o -> o[:value] == custom_model end) ->
          options

        custom_model == "opusplan" ->
          options ++ [get_opus_plan_option()]

        custom_model == "opus" && Providers.get_api_provider() == :first_party ->
          options ++ [get_max_opus_option(fast_mode)]

        custom_model == "opus[1m]" && Providers.get_api_provider() == :first_party ->
          options ++ [get_merged_opus_1m_option(fast_mode)]

        true ->
          known = get_known_model_option(custom_model)

          if known do
            options ++ [known]
          else
            options ++ [%{value: custom_model, label: custom_model, description: "Custom model"}]
          end
      end

    filter_model_options_by_allowlist(options)
  end

  # ── Default option ────────────────────────────────────────────────────

  @spec get_default_option_for_user(boolean()) :: model_option()
  def get_default_option_for_user(fast_mode \\ false) do
    _ = fast_mode

    if is_claude_ai_subscriber?() do
      %{
        value: nil,
        label: "Default (recommended)",
        description: Model.get_claude_ai_user_default_model_description(fast_mode)
      }
    else
      is_3p = Providers.get_api_provider() != :first_party

      current = Model.render_default_model_setting(Model.get_default_main_loop_model_setting())

      %{
        value: nil,
        label: "Default (recommended)",
        description:
          "Use the default model (currently #{current})#{if is_3p, do: "", else: ""}"
      }
    end
  end

  # ── 1M accessor helpers ───────────────────────────────────────────────

  @spec get_sonnet46_1m_option() :: model_option()
  def get_sonnet46_1m_option do
    is_3p = Providers.get_api_provider() != :first_party
    strings = ModelStrings.get_model_strings()

    %{
      value: if(is_3p, do: strings[:sonnet46] <> "[1m]", else: "sonnet[1m]"),
      label: "Sonnet (1M context)",
      description: "Sonnet 4.6 for long sessions",
      description_for_model:
        "Sonnet 4.6 with 1M context window - for long sessions with large codebases"
    }
  end

  @spec get_opus46_1m_option(boolean()) :: model_option()
  def get_opus46_1m_option(fast_mode \\ false) do
    _ = fast_mode
    is_3p = Providers.get_api_provider() != :first_party
    strings = ModelStrings.get_model_strings()

    %{
      value: if(is_3p, do: strings[:opus46] <> "[1m]", else: "opus[1m]"),
      label: "Opus (1M context)",
      description: "Opus 4.6 for long sessions",
      description_for_model:
        "Opus 4.6 with 1M context window - for long sessions with large codebases"
    }
  end

  @spec get_max_sonnet46_1m_option() :: model_option()
  def get_max_sonnet46_1m_option do
    is_3p = Providers.get_api_provider() != :first_party
    billing_info = if is_claude_ai_subscriber?(), do: " · Billed as extra usage", else: ""

    %{
      value: "sonnet[1m]",
      label: "Sonnet (1M context)",
      description:
        "Sonnet 4.6 with 1M context#{billing_info}#{if is_3p, do: "", else: ""}"
    }
  end

  @spec get_max_opus46_1m_option(boolean()) :: model_option()
  def get_max_opus46_1m_option(fast_mode \\ false) do
    _ = fast_mode
    billing_info = if is_claude_ai_subscriber?(), do: " · Billed as extra usage", else: ""

    %{
      value: "opus[1m]",
      label: "Opus (1M context)",
      description: "Opus 4.6 with 1M context#{billing_info}"
    }
  end

  # ── Private option builders ───────────────────────────────────────────

  defp get_sonnet46_option do
    is_3p = Providers.get_api_provider() != :first_party
    strings = ModelStrings.get_model_strings()

    %{
      value: if(is_3p, do: strings[:sonnet46], else: "sonnet"),
      label: "Sonnet",
      description: "Sonnet 4.6 · Best for everyday tasks",
      description_for_model:
        "Sonnet 4.6 - best for everyday tasks. Generally recommended for most coding tasks"
    }
  end

  defp get_opus46_option(_fast_mode \\ false) do
    is_3p = Providers.get_api_provider() != :first_party
    strings = ModelStrings.get_model_strings()

    %{
      value: if(is_3p, do: strings[:opus46], else: "opus"),
      label: "Opus",
      description: "Opus 4.6 · Most capable for complex work",
      description_for_model: "Opus 4.6 - most capable for complex work"
    }
  end

  defp get_opus41_option do
    %{
      value: "opus",
      label: "Opus 4.1",
      description: "Opus 4.1 · Legacy",
      description_for_model: "Opus 4.1 - legacy version"
    }
  end

  defp get_haiku45_option do
    is_3p = Providers.get_api_provider() != :first_party

    %{
      value: "haiku",
      label: "Haiku",
      description: "Haiku 4.5 · Fastest for quick answers#{if is_3p, do: "", else: ""}",
      description_for_model:
        "Haiku 4.5 - fastest for quick answers. Lower cost but less capable than Sonnet 4.6."
    }
  end

  defp get_haiku35_option do
    is_3p = Providers.get_api_provider() != :first_party

    %{
      value: "haiku",
      label: "Haiku",
      description: "Haiku 3.5 for simple tasks#{if is_3p, do: "", else: ""}",
      description_for_model:
        "Haiku 3.5 - faster and lower cost, but less capable than Sonnet. Use for simple tasks."
    }
  end

  defp get_haiku_option do
    strings = ModelStrings.get_model_strings()

    if Model.get_default_haiku_model() == strings[:haiku45] do
      get_haiku45_option()
    else
      get_haiku35_option()
    end
  end

  defp get_max_opus_option(_fast_mode \\ false) do
    %{
      value: "opus",
      label: "Opus",
      description: "Opus 4.6 · Most capable for complex work"
    }
  end

  defp get_merged_opus_1m_option(_fast_mode \\ false) do
    is_3p = Providers.get_api_provider() != :first_party
    strings = ModelStrings.get_model_strings()

    %{
      value: if(is_3p, do: strings[:opus46] <> "[1m]", else: "opus[1m]"),
      label: "Opus (1M context)",
      description: "Opus 4.6 with 1M context · Most capable for complex work",
      description_for_model: "Opus 4.6 with 1M context - most capable for complex work"
    }
  end

  defp get_opus_plan_option do
    %{
      value: "opusplan",
      label: "Opus Plan Mode",
      description: "Use Opus 4.6 in plan mode, Sonnet 4.6 otherwise"
    }
  end

  defp get_custom_sonnet_option do
    is_3p = Providers.get_api_provider() != :first_party
    custom = System.get_env("ANTHROPIC_DEFAULT_SONNET_MODEL")

    if is_3p && custom do
      is_1m = Model.has_1m_context?(custom)

      %{
        value: "sonnet",
        label: System.get_env("ANTHROPIC_DEFAULT_SONNET_MODEL_NAME") || custom,
        description:
          System.get_env("ANTHROPIC_DEFAULT_SONNET_MODEL_DESCRIPTION") ||
            "Custom Sonnet model#{if is_1m, do: " (1M context)", else: ""}",
        description_for_model:
          "#{System.get_env("ANTHROPIC_DEFAULT_SONNET_MODEL_DESCRIPTION") || "Custom Sonnet model#{if is_1m, do: " with 1M context", else: ""}"} (#{custom})"
      }
    else
      nil
    end
  end

  defp get_custom_opus_option do
    is_3p = Providers.get_api_provider() != :first_party
    custom = System.get_env("ANTHROPIC_DEFAULT_OPUS_MODEL")

    if is_3p && custom do
      is_1m = Model.has_1m_context?(custom)

      %{
        value: "opus",
        label: System.get_env("ANTHROPIC_DEFAULT_OPUS_MODEL_NAME") || custom,
        description:
          System.get_env("ANTHROPIC_DEFAULT_OPUS_MODEL_DESCRIPTION") ||
            "Custom Opus model#{if is_1m, do: " (1M context)", else: ""}",
        description_for_model:
          "#{System.get_env("ANTHROPIC_DEFAULT_OPUS_MODEL_DESCRIPTION") || "Custom Opus model#{if is_1m, do: " with 1M context", else: ""}"} (#{custom})"
      }
    else
      nil
    end
  end

  defp get_custom_haiku_option do
    is_3p = Providers.get_api_provider() != :first_party
    custom = System.get_env("ANTHROPIC_DEFAULT_HAIKU_MODEL")

    if is_3p && custom do
      %{
        value: "haiku",
        label: System.get_env("ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME") || custom,
        description:
          System.get_env("ANTHROPIC_DEFAULT_HAIKU_MODEL_DESCRIPTION") || "Custom Haiku model",
        description_for_model:
          "#{System.get_env("ANTHROPIC_DEFAULT_HAIKU_MODEL_DESCRIPTION") || "Custom Haiku model"} (#{custom})"
      }
    else
      nil
    end
  end

  # ── Top-level option list builder ─────────────────────────────────────

  defp get_model_options_base(fast_mode) do
    provider = Providers.get_api_provider()

    cond do
      is_claude_ai_subscriber?() && (is_max_subscriber?() || is_team_premium_subscriber?()) ->
        # Max and Team Premium: Opus is default
        base = [get_default_option_for_user(fast_mode)]

        base =
          if !Model.is_opus_1m_merge_enabled?() && check_opus_1m_access?() do
            base ++ [get_max_opus46_1m_option(fast_mode)]
          else
            base
          end

        max_sonnet = %{value: "sonnet", label: "Sonnet", description: "Sonnet 4.6 · Best for everyday tasks"}
        max_haiku = %{value: "haiku", label: "Haiku", description: "Haiku 4.5 · Fastest for quick answers"}

        base =
          base ++
            [max_sonnet] ++
            if(check_sonnet_1m_access?(), do: [get_max_sonnet46_1m_option()], else: []) ++
            [max_haiku]

        base

      is_claude_ai_subscriber?() ->
        # Pro/Team Standard/Enterprise: Sonnet is default
        base = [get_default_option_for_user(fast_mode)]

        base =
          if check_sonnet_1m_access?() do
            base ++ [get_max_sonnet46_1m_option()]
          else
            base
          end

        base =
          if Model.is_opus_1m_merge_enabled?() do
            base ++ [get_merged_opus_1m_option(fast_mode)]
          else
            base ++
              [get_max_opus_option(fast_mode)] ++
              if(check_opus_1m_access?(), do: [get_max_opus46_1m_option(fast_mode)], else: [])
          end

        max_haiku = %{value: "haiku", label: "Haiku", description: "Haiku 4.5 · Fastest for quick answers"}
        base ++ [max_haiku]

      provider == :first_party ->
        # PAYG 1P: Default (Sonnet) + Sonnet 1M + Opus 4.6 + Opus 1M + Haiku
        base = [get_default_option_for_user(fast_mode)]

        base =
          if check_sonnet_1m_access?() do
            base ++ [get_sonnet46_1m_option()]
          else
            base
          end

        base =
          if Model.is_opus_1m_merge_enabled?() do
            base ++ [get_merged_opus_1m_option(fast_mode)]
          else
            base ++
              [get_opus46_option(fast_mode)] ++
              if(check_opus_1m_access?(), do: [get_opus46_1m_option(fast_mode)], else: [])
          end

        base ++ [get_haiku45_option()]

      true ->
        # PAYG 3P
        base = [get_default_option_for_user(fast_mode)]

        custom_sonnet = get_custom_sonnet_option()

        base =
          if custom_sonnet do
            base ++ [custom_sonnet]
          else
            base ++
              [get_sonnet46_option()] ++
              if(check_sonnet_1m_access?(), do: [get_sonnet46_1m_option()], else: [])
          end

        custom_opus = get_custom_opus_option()

        base =
          if custom_opus do
            base ++ [custom_opus]
          else
            base ++
              [get_opus41_option(), get_opus46_option(fast_mode)] ++
              if(check_opus_1m_access?(), do: [get_opus46_1m_option(fast_mode)], else: [])
          end

        custom_haiku = get_custom_haiku_option()

        if custom_haiku do
          base ++ [custom_haiku]
        else
          base ++ [get_haiku_option()]
        end
    end
  end

  # ── Allowlist filtering ───────────────────────────────────────────────

  defp filter_model_options_by_allowlist(options) do
    settings = Application.get_env(:claude_code, :settings, %{})

    if Map.get(settings, :available_models) do
      Enum.filter(options, fn opt ->
        is_nil(opt[:value]) || ModelAllowlist.is_model_allowed?(opt[:value])
      end)
    else
      options
    end
  end

  # ── Known model option with upgrade hint ─────────────────────────────

  defp get_known_model_option(model) do
    marketing = Model.get_marketing_name_for_model(model)

    if is_nil(marketing) do
      nil
    else
      family_info = get_model_family_info(model)

      if is_nil(family_info) do
        %{value: model, label: marketing, description: model}
      else
        if marketing != family_info.current_version_name do
          %{
            value: model,
            label: marketing,
            description:
              "Newer version available · select #{family_info.alias} for #{family_info.current_version_name}"
          }
        else
          %{value: model, label: marketing, description: model}
        end
      end
    end
  end

  defp get_model_family_info(model) do
    canonical = Model.get_canonical_name(model)

    cond do
      String.contains?(canonical, "claude-sonnet-4") ||
          String.contains?(canonical, "claude-3-7-sonnet") ||
          String.contains?(canonical, "claude-3-5-sonnet") ->
        current = Model.get_marketing_name_for_model(Model.get_default_sonnet_model())
        if current, do: %{alias: "Sonnet", current_version_name: current}, else: nil

      String.contains?(canonical, "claude-opus-4") ->
        current = Model.get_marketing_name_for_model(Model.get_default_opus_model())
        if current, do: %{alias: "Opus", current_version_name: current}, else: nil

      String.contains?(canonical, "claude-haiku") ||
          String.contains?(canonical, "claude-3-5-haiku") ->
        current = Model.get_marketing_name_for_model(Model.get_default_haiku_model())
        if current, do: %{alias: "Haiku", current_version_name: current}, else: nil

      true ->
        nil
    end
  end

  # ── Subscription stubs ────────────────────────────────────────────────

  defp is_claude_ai_subscriber? do
    sub = Application.get_env(:claude_code, :subscription_type)
    sub != nil && sub != :payg
  end

  defp is_max_subscriber? do
    Application.get_env(:claude_code, :subscription_type) == :max
  end

  defp is_team_premium_subscriber? do
    Application.get_env(:claude_code, :subscription_type) == :team_premium
  end

  # Placeholder access checks — wire to real implementation when available
  defp check_opus_1m_access? do
    !is_1m_context_disabled?()
  end

  defp check_sonnet_1m_access? do
    !is_1m_context_disabled?()
  end

  defp is_1m_context_disabled? do
    System.get_env("CLAUDE_CODE_DISABLE_1M_CONTEXT") in ["1", "true", "TRUE"]
  end
end
