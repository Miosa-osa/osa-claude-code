defmodule ClaudeCode.Commands.Brief do
  @moduledoc """
  Brief mode toggle command.

  Ported from: src/commands/brief.ts

  Toggles "brief-only mode" — a session mode where all model output is
  required to go through the `BriefTool` rather than being emitted as plain
  text.  This is designed for integrations (e.g. Kairos) where structured
  output is strictly required and free-form text would be invisible to the
  user.

  ## Behaviour

  | Current state | Result                                        |
  |---------------|-----------------------------------------------|
  | off           | Enable brief mode (if entitled)               |
  | on            | Disable brief mode (always allowed)           |

  ### Enabling

  1. Check `isBriefEntitled()` — if the account is not entitled, log the
     analytics event with `gated: true` and return an error message.  The
     mode is NOT enabled.

  2. Call `setUserMsgOptIn(true)` so the `BriefTool` becomes available in
     the active tool list (tool-list change invalidates the prompt cache).

  3. Update `app_state.is_brief_only = true`.

  4. Log `tengu_brief_mode_toggled` with `{enabled: true, gated: false,
     source: "slash_command"}`.

  5. If not in Kairos mode, inject a `<system-reminder>` meta-message into
     the next turn:

         Brief mode is now enabled. Use the <BRIEF_TOOL_NAME> tool for all
         user-facing output — plain text outside it is hidden from the
         user's view.

  6. Return `{:ok, "Brief-only mode enabled"}`.

  ### Disabling

  Steps 2–5 mirror the enable path with `false` / complementary strings, and
  the entitlement check is skipped (off is always allowed).

  ## Availability

  The command is only enabled when both:

  * The `KAIROS` or `KAIROS_BRIEF` feature flag is active, **and**
  * The `tengu_kairos_brief_config` GrowthBook flag has
    `enable_slash_command: true`.

  In this Elixir port these checks are delegated to the
  `ClaudeCode.Utils.BriefMode` helper module, which can be provided by the
  host application.  If no such module is available the command reports
  itself as disabled.

  ## Analytics

  Every invocation logs `tengu_brief_mode_toggled`:

  ```json
  { "enabled": <bool>, "gated": <bool>, "source": "slash_command" }
  ```

  ## Notes on Kairos

  When `getKairosActive()` returns `true`, the meta-message injection is
  skipped because:
  * `isBriefEnabled()` short-circuits on `getKairosActive()`, so the
    `BriefTool` never actually leaves the tool list.
  * The Kairos system prompt already mandates `SendUserMessage`, making the
    reminder redundant.
  """

  @behaviour ClaudeCode.Commands.Command

  require Logger

  @brief_tool_name "Brief"

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/brief"

  @impl true
  def description, do: "Toggle brief-only mode"

  @impl true
  def aliases, do: []

  @impl true
  def execute(_args, context) do
    unless enabled?() do
      {:error, "The brief command is not available for this account."}
    else
      current = get_in(context, [:app_state, :is_brief_only]) || false
      new_state = not current

      if new_state and not brief_entitled?() do
        log_analytics_event(false, true)
        {:ok, "Brief tool is not enabled for your account"}
      else
        apply_brief_mode(new_state, context)
      end
    end
  end

  # ── Availability ─────────────────────────────────────────────────────────

  @doc """
  Returns `true` when the brief slash command is available for this session.

  Delegates to `ClaudeCode.Utils.BriefMode.slash_command_enabled?/0` if
  that module is present; falls back to the `KAIROS_BRIEF_SLASH_COMMAND`
  environment variable otherwise.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    cond do
      brief_mode_module_available?() ->
        apply(brief_mode_module(), :slash_command_enabled?, [])

      System.get_env("KAIROS_BRIEF_SLASH_COMMAND") in ["1", "true", "yes"] ->
        true

      true ->
        false
    end
  end

  @doc "Hidden from help when not enabled."
  @spec hidden?() :: boolean()
  def hidden?, do: not enabled?()

  # ── Internal helpers ──────────────────────────────────────────────────────

  defp apply_brief_mode(new_state, context) do
    # Update opt-in flag (makes BriefTool appear/disappear in tool list).
    set_user_msg_opt_in(new_state)

    # Update app state.
    case Map.get(context, :set_app_state) do
      nil ->
        :ok

      set_fn when is_function(set_fn) ->
        set_fn.(fn prev ->
          if Map.get(prev, :is_brief_only) == new_state do
            prev
          else
            Map.put(prev, :is_brief_only, new_state)
          end
        end)
    end

    log_analytics_event(new_state, false)

    # Inject system reminder unless Kairos is active.
    meta_messages =
      if kairos_active?() do
        []
      else
        [build_reminder(new_state)]
      end

    message =
      if new_state,
        do: "Brief-only mode enabled",
        else: "Brief-only mode disabled"

    {:ok, %{message: message, meta_messages: meta_messages}}
  end

  defp build_reminder(true) do
    "<system-reminder>\n" <>
      "Brief mode is now enabled. Use the #{@brief_tool_name} tool for all " <>
      "user-facing output — plain text outside it is hidden from the user's view.\n" <>
      "</system-reminder>"
  end

  defp build_reminder(false) do
    "<system-reminder>\n" <>
      "Brief mode is now disabled. The #{@brief_tool_name} tool is no longer " <>
      "available — reply with plain text.\n" <>
      "</system-reminder>"
  end

  defp set_user_msg_opt_in(enabled) do
    if brief_mode_module_available?() and
         function_exported?(brief_mode_module(), :set_user_msg_opt_in, 1) do
      apply(brief_mode_module(), :set_user_msg_opt_in, [enabled])
    else
      :ok
    end
  end

  defp kairos_active? do
    if brief_mode_module_available?() and
         function_exported?(brief_mode_module(), :kairos_active?, 0) do
      apply(brief_mode_module(), :kairos_active?, [])
    else
      false
    end
  end

  defp brief_entitled? do
    if brief_mode_module_available?() and
         function_exported?(brief_mode_module(), :entitled?, 0) do
      apply(brief_mode_module(), :entitled?, [])
    else
      # Default: entitled when the slash command is enabled.
      enabled?()
    end
  end

  defp log_analytics_event(enabled, gated) do
    Logger.info(
      "tengu_brief_mode_toggled enabled=#{enabled} gated=#{gated} source=slash_command"
    )

    if analytics_module_available?() do
      apply(analytics_module(), :log_event, [
        "tengu_brief_mode_toggled",
        %{enabled: enabled, gated: gated, source: "slash_command"}
      ])
    end

    :ok
  end

  # ── Module availability guards ────────────────────────────────────────────

  defp brief_mode_module, do: ClaudeCode.Utils.BriefMode

  defp brief_mode_module_available? do
    Code.ensure_loaded?(brief_mode_module())
  end

  defp analytics_module, do: ClaudeCode.Services.Analytics

  defp analytics_module_available? do
    Code.ensure_loaded?(analytics_module())
  end
end
