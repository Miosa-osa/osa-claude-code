defmodule ClaudeCode.Commands.Model do
  @moduledoc """
  `/model [model]` — select or display the active AI model.

  Ported from:
    src/commands/model/index.ts
    src/commands/model/model.tsx

  ## Behaviour

  | Args              | Action                                               |
  |-------------------|------------------------------------------------------|
  | (none)            | Return `:show_picker` with current model             |
  | `"default"`       | Reset model to the configured default                |
  | `"status"` / `"current"` | Return current model info without picker      |
  | known alias       | Set model immediately                                |
  | arbitrary string  | Validate via API then set if valid                   |

  If fast mode is enabled and the new model does not support it, fast mode
  is automatically turned off (but not persisted — the user didn't explicitly
  disable it).

  If the new model is billed as extra usage (Opus 1M, fast mode on), an
  informational note is appended to the confirmation message.

  ## 1M context gating

  Attempting to select `*[1m]` variants without access returns an error
  message with the docs URL.

  ## Related modules

  * `ClaudeCode.Utils.Model` — model resolution, name rendering, default
  * `ClaudeCode.Utils.FastMode` — fast mode helpers
  * `ClaudeCode.State.Store` — app state mutations
  """

  alias ClaudeCode.State.Store
  alias ClaudeCode.Utils.FastMode
  alias ClaudeCode.Utils.Model

  @name "model"
  @argument_hint "[model]"
  @type_tag :local_jsx

  # Args that mean "show me the current model"
  @info_args ~w(status current info show)

  # Args that mean "show help"
  @help_args ~w(help -h --help)

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @doc "Dynamic description showing the currently active model."
  @spec description() :: String.t()
  def description do
    model = Model.main_loop_model()
    "Set the AI model for Claude Code (currently #{Model.render_name(model)})"
  end

  @spec argument_hint() :: String.t()
  def argument_hint, do: @argument_hint

  @spec type() :: atom()
  def type, do: @type_tag

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the model command.

  Returns one of:
    * `{:ok, :show_picker, current_model, session_model}` — show interactive picker
    * `{:ok, :show_info, message}` — display current model info
    * `{:ok, :help, message}` — display help text
    * `{:ok, :applied, message}` — model was changed
    * `{:error, String.t()}` — invalid model or access error
  """
  @spec call(String.t(), keyword()) ::
          {:ok, :show_picker, String.t() | nil, String.t() | nil}
          | {:ok, :show_info, String.t()}
          | {:ok, :help, String.t()}
          | {:ok, :applied, String.t()}
          | {:error, String.t()}
  def call(args \\ "", _opts \\ []) do
    trimmed = String.trim(args || "")

    cond do
      trimmed in @info_args ->
        show_current_model()

      trimmed in @help_args ->
        {:ok, :help,
         "Run /model to open the model selection menu, or /model [modelName] to set the model."}

      trimmed == "" ->
        state = Store.get_state()
        {:ok, :show_picker, state.main_loop_model, state.main_loop_model_for_session}

      true ->
        apply_model(trimmed)
    end
  end

  # ── Show current model ─────────────────────────────────────────────────────

  @spec show_current_model() :: {:ok, :show_info, String.t()}
  defp show_current_model do
    state = Store.get_state()
    main_model = state.main_loop_model
    session_model = state.main_loop_model_for_session
    effort = Map.get(state, :effort_value)

    display = render_model_label(main_model)
    effort_info = if effort, do: " (effort: #{effort})", else: ""

    message =
      if session_model do
        "Current model: **#{render_model_label(session_model)}** (session override from plan mode)\nBase model: #{display}#{effort_info}"
      else
        "Current model: #{display}#{effort_info}"
      end

    {:ok, :show_info, message}
  end

  # ── Apply a model ──────────────────────────────────────────────────────────

  @spec apply_model(String.t()) :: {:ok, :applied, String.t()} | {:error, String.t()}
  defp apply_model("default") do
    set_model(nil)
  end

  defp apply_model(model_string) do
    cond do
      not Model.model_allowed?(model_string) ->
        {:error,
         "Model '#{model_string}' is not available. Your organization restricts model selection."}

      opus_1m_unavailable?(model_string) ->
        {:error,
         "Opus 4.6 with 1M context is not available for your account. Learn more: https://code.claude.com/docs/en/model-config#extended-context-with-1m"}

      sonnet_1m_unavailable?(model_string) ->
        {:error,
         "Sonnet 4.6 with 1M context is not available for your account. Learn more: https://code.claude.com/docs/en/model-config#extended-context-with-1m"}

      Model.known_alias?(model_string) ->
        set_model(model_string)

      true ->
        validate_and_set(model_string)
    end
  end

  @spec validate_and_set(String.t()) :: {:ok, :applied, String.t()} | {:error, String.t()}
  defp validate_and_set(model_string) do
    case Model.validate(model_string) do
      {:ok, true} ->
        set_model(model_string)

      {:ok, false} ->
        {:error, "Model '#{model_string}' not found"}

      {:error, reason} ->
        {:error, "Model '#{model_string}' not found: #{reason}"}

      {:validation_error, msg} ->
        {:error, msg}
    end
  end

  @spec set_model(String.t() | nil) :: {:ok, :applied, String.t()}
  defp set_model(model) do
    state = Store.get_state()
    is_fast_mode = Map.get(state, :fast_mode, false)

    Store.update_state(fn s ->
      %{s | main_loop_model: model, main_loop_model_for_session: nil}
    end)

    message = "Set model to **#{render_model_label(model)}**"

    {message, _} =
      if FastMode.enabled?() do
        FastMode.clear_cooldown()

        cond do
          not FastMode.supported_by_model?(model) and is_fast_mode ->
            # Automatically disable fast mode — not persisted (not user's choice)
            Store.update_state(fn s -> %{s | fast_mode: false} end)
            {message <> " · Fast mode OFF", false}

          FastMode.supported_by_model?(model) and FastMode.available?() and is_fast_mode ->
            {message <> " · Fast mode ON", true}

          true ->
            {message, nil}
        end
      else
        {message, nil}
      end

    # Extra usage note (1M / fast mode premium)
    message =
      if Model.billed_as_extra_usage?(model, is_fast_mode, Model.opus_1m_merge_enabled?()) do
        message <> " · Billed as extra usage"
      else
        message
      end

    {:ok, :applied, message}
  end

  # ── Access checks ──────────────────────────────────────────────────────────

  @spec opus_1m_unavailable?(String.t()) :: boolean()
  defp opus_1m_unavailable?(model) do
    m = String.downcase(model)

    not Model.check_opus_1m_access?() and
      not Model.opus_1m_merge_enabled?() and
      String.contains?(m, "opus") and
      String.contains?(m, "[1m]")
  end

  @spec sonnet_1m_unavailable?(String.t()) :: boolean()
  defp sonnet_1m_unavailable?(model) do
    m = String.downcase(model)

    not Model.check_sonnet_1m_access?() and
      (String.contains?(m, "sonnet[1m]") or String.contains?(m, "sonnet-4-6[1m]"))
  end

  # ── Label rendering ────────────────────────────────────────────────────────

  @spec render_model_label(String.t() | nil) :: String.t()
  defp render_model_label(nil) do
    default = Model.default_main_loop_model_setting()
    "#{Model.render_default_setting(default)} (default)"
  end

  defp render_model_label(model), do: Model.render_default_setting(model)
end
