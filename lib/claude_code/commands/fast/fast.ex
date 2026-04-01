defmodule ClaudeCode.Commands.Fast do
  @moduledoc """
  `/fast [on|off]` — toggle fast mode.

  Ported from:
    src/commands/fast/index.ts
    src/commands/fast/fast.tsx

  ## Behaviour

  Fast mode enables a high-speed, premium-rate inference mode for
  supported models (currently `claude-opus-4-6`).

  | Args      | Action                                                   |
  |-----------|----------------------------------------------------------|
  | (none)    | Show interactive picker with current state               |
  | `"on"`    | Enable fast mode immediately                             |
  | `"off"`   | Disable fast mode immediately                            |

  ## Model switching

  If fast mode is turned ON and the current model does not support it, the
  model is automatically switched to `FastMode.model()`.

  ## Org restrictions

  The org may have fast mode disabled via a feature flag.  In that case the
  command returns an error and ensures fast mode is off in app state.

  ## Availability

  * The command is disabled when `FastMode.enabled?/0` returns `false`
    (e.g. feature flag not set for this account).
  * `is_visible?/0` mirrors `isHidden`.

  ## Related modules

  * `ClaudeCode.Utils.FastMode` — fast mode helpers, model, pricing
  * `ClaudeCode.State.Store` — app state mutations
  * `ClaudeCode.Utils.Config` — persisting `fastMode` setting
  """

  alias ClaudeCode.State.Store
  alias ClaudeCode.Utils.FastMode
  alias ClaudeCode.Utils.Model

  @name "fast"
  @argument_hint "[on|off]"
  @type_tag :local_jsx
  @availability [:claude_ai, :console]

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @doc "Dynamic description including the fast-mode model display name."
  @spec description() :: String.t()
  def description, do: "Toggle fast mode (#{FastMode.model_display()} only)"

  @spec argument_hint() :: String.t()
  def argument_hint, do: @argument_hint

  @spec type() :: atom()
  def type, do: @type_tag

  @spec availability() :: [atom()]
  def availability, do: @availability

  @doc "Returns `false` when fast mode is not available for this account."
  @spec is_enabled?() :: boolean()
  def is_enabled?, do: FastMode.enabled?()

  @doc "Hidden from help when fast mode is not enabled."
  @spec is_visible?() :: boolean()
  def is_visible?, do: FastMode.enabled?()

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the fast command.

  Returns one of:
    * `{:ok, :show_picker, unavailable_reason}` — show interactive picker
    * `{:ok, :applied, message}` — mode was toggled via inline arg
    * `{:error, String.t()}` — fast mode not enabled for this account
  """
  @spec call(String.t(), keyword()) ::
          {:ok, :show_picker, String.t() | nil}
          | {:ok, :applied, String.t()}
          | {:error, String.t()}
  def call(args \\ "", _opts \\ []) do
    unless FastMode.enabled?() do
      {:error, "Fast mode is not available for this account."}
    else
      # Prefetch org fast-mode status before proceeding
      FastMode.prefetch_status()

      arg = String.trim(args || "") |> String.downcase()

      case arg do
        "on" ->
          handle_shortcut(true)

        "off" ->
          handle_shortcut(false)

        _ ->
          unavailable_reason = FastMode.unavailable_reason()
          {:ok, :show_picker, unavailable_reason}
      end
    end
  end

  @doc """
  Apply fast mode directly (no picker).

  Used by both the inline `/fast on|off` handler and the picker's confirm
  action.

  Returns `{:ok, message}` or `{:error, reason}`.
  """
  @spec apply_fast_mode(boolean()) :: {:ok, String.t()} | {:error, String.t()}
  def apply_fast_mode(enable) do
    FastMode.clear_cooldown()

    # Persist setting
    if enable do
      ClaudeCode.Utils.Config.save_global_config(fn c -> Map.put(c, :fast_mode, true) end)
    else
      ClaudeCode.Utils.Config.save_global_config(fn c -> Map.delete(c, :fast_mode) end)
    end

    # Update app state
    state = Store.get_state()

    if enable do
      needs_switch = not FastMode.supported_by_model?(state.main_loop_model)

      Store.update_state(fn s ->
        updates = %{fast_mode: true}

        updates =
          if needs_switch do
            Map.merge(updates, %{
              main_loop_model: FastMode.model(),
              main_loop_model_for_session: nil
            })
          else
            updates
          end

        Map.merge(s, updates)
      end)

      model_note =
        if needs_switch do
          " · model set to #{FastMode.model_display()}"
        else
          ""
        end

      pricing = FastMode.format_pricing()
      {:ok, "⚡ Fast mode ON#{model_note} · #{pricing}"}
    else
      Store.update_state(fn s -> Map.put(s, :fast_mode, false) end)
      {:ok, "Fast mode OFF"}
    end
  end

  # ── Shortcut handler (on/off arg) ─────────────────────────────────────────

  @spec handle_shortcut(boolean()) :: {:ok, :applied, String.t()} | {:error, String.t()}
  defp handle_shortcut(enable) do
    unavailable = FastMode.unavailable_reason()

    if unavailable && enable do
      {:error, "Fast mode unavailable: #{unavailable}"}
    else
      case apply_fast_mode(enable) do
        {:ok, message} -> {:ok, :applied, message}
        {:error, reason} -> {:error, reason}
      end
    end
  end
end
