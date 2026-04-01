defmodule ClaudeCode.Commands.PrivacySettings do
  @moduledoc """
  `/privacy-settings` — view and update privacy settings.

  Ported from:
    src/commands/privacy-settings/index.ts
    src/commands/privacy-settings/privacy-settings.tsx

  ## Behaviour

  1. If the user is not qualified for Grove (the Anthropic training-data
     consent feature), return the fallback URL message immediately.
  2. Fetch current Grove settings and the Grove notice config in parallel.
  3. If settings cannot be fetched, return the fallback message.
  4. If `grove_enabled` is non-nil (user has already accepted terms), show the
     `PrivacySettingsDialog` — a toggle for the setting.
  5. Otherwise show the `GroveDialog` — the initial opt-in notice.

  In this Elixir port there is no React renderer.  `call/1` returns a
  structured result that the CLI layer turns into text or an interactive
  prompt.

  ## Availability

  The command is only enabled for consumer subscribers.  `is_enabled?/0`
  replicates the TS `isEnabled` callback.

  ## Grove API

  Delegates to `ClaudeCode.Services.Api.Grove` for all HTTP calls.
  """

  alias ClaudeCode.Services.Api.Grove
  alias ClaudeCode.Utils.Auth

  @name "privacy-settings"
  @description "View and update your privacy settings"
  @type_tag :local_jsx
  @fallback_message "Review and manage your privacy settings at https://claude.ai/settings/data-privacy-controls"

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec description() :: String.t()
  def description, do: @description

  @spec type() :: atom()
  def type, do: @type_tag

  @doc "Returns `true` only for consumer (claude.ai) subscribers."
  @spec is_enabled?() :: boolean()
  def is_enabled? do
    Auth.consumer_subscriber?()
  end

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the privacy-settings command.

  Returns one of:
    * `{:ok, :fallback, message}` — user is not qualified; show URL message
    * `{:ok, :show_grove_dialog}` — show the Grove opt-in notice (first time)
    * `{:ok, :show_privacy_settings, settings, domain_excluded}` — show the
      privacy settings toggle dialog
    * `{:error, String.t()}` — unrecoverable error
  """
  @spec call(keyword()) ::
          {:ok, :fallback, String.t()}
          | {:ok, :show_grove_dialog}
          | {:ok, :show_privacy_settings, map(), boolean() | nil}
          | {:error, String.t()}
  def call(_opts \\ []) do
    case Grove.qualified?() do
      false ->
        {:ok, :fallback, @fallback_message}

      true ->
        fetch_and_dispatch()

      {:error, _} ->
        {:ok, :fallback, @fallback_message}
    end
  end

  @doc """
  Toggle the `grove_enabled` setting.

  Called by the CLI layer after the user confirms a change.  Logs an
  analytics event when the setting changes.  Returns the updated value
  or an error string.
  """
  @spec set_grove_enabled(boolean()) :: {:ok, boolean()} | {:error, String.t()}
  def set_grove_enabled(enabled) when is_boolean(enabled) do
    case Grove.update_settings(%{grove_enabled: enabled}) do
      {:ok, updated} ->
        {:ok, Map.get(updated, :grove_enabled, enabled)}

      {:error, reason} ->
        {:error, "Unable to update privacy settings: #{inspect(reason)}"}
    end
  end

  @doc """
  Re-fetch settings and return the current `grove_enabled` value.

  Used after the user dismisses the dialog (mirrors `onDoneWithSettingsCheck`
  in the TS source).
  """
  @spec fetch_current_grove_status() :: {:ok, String.t()} | {:error, String.t()}
  def fetch_current_grove_status do
    case Grove.get_settings() do
      {:ok, settings} ->
        value = if settings[:grove_enabled], do: "true", else: "false"
        {:ok, ~s("Help improve Claude" set to #{value}.)}

      {:error, _} ->
        {:error, "Unable to retrieve updated privacy settings"}
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec fetch_and_dispatch() ::
          {:ok, :fallback, String.t()}
          | {:ok, :show_grove_dialog}
          | {:ok, :show_privacy_settings, map(), boolean() | nil}
  defp fetch_and_dispatch do
    # Parallel fetch of settings and config (mirrors Promise.all in TS)
    settings_task = Task.async(fn -> Grove.get_settings() end)
    config_task = Task.async(fn -> Grove.get_notice_config() end)

    settings_result = Task.await(settings_task, 10_000)
    config_result = Task.await(config_task, 10_000)

    case settings_result do
      {:error, _} ->
        {:ok, :fallback, @fallback_message}

      {:ok, settings} ->
        domain_excluded =
          case config_result do
            {:ok, config} -> config[:domain_excluded]
            _ -> nil
          end

        if settings[:grove_enabled] != nil do
          # User has already seen / responded to the opt-in notice.
          {:ok, :show_privacy_settings, settings, domain_excluded}
        else
          # First time — show the GroveDialog opt-in notice.
          {:ok, :show_grove_dialog}
        end
    end
  end
end
