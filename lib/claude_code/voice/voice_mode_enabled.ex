defmodule ClaudeCode.Voice.VoiceModeEnabled do
  @moduledoc """
  Voice mode availability checks.

  Ported from: src/voice/voiceModeEnabled.ts

  Provides three public functions that together determine whether voice mode
  is available for the current user:

  * `voice_growthbook_enabled?/1` – kill-switch check via GrowthBook flag
    (`tengu_amber_quartz_disabled`). Defaults to `true` (enabled) when no
    flag value is provided, matching the TypeScript default of `false` for
    the "disabled" flag.

  * `has_voice_auth?/1` – checks whether the user has a valid Anthropic OAuth
    access token. Voice requires claude.ai OAuth; API keys, Bedrock, Vertex,
    and Foundry are not supported.

  * `voice_mode_enabled?/2` – full check: both auth and GrowthBook kill-switch.
  """

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Kill-switch check for voice mode.

  Returns `true` unless the GrowthBook flag `tengu_amber_quartz_disabled` is
  `true`. The `disabled_flag` parameter should be the resolved value of that
  flag (default `false`, meaning "not killed").

  Mirrors `isVoiceGrowthBookEnabled` in `src/voice/voiceModeEnabled.ts`.
  """
  @spec voice_growthbook_enabled?(boolean()) :: boolean()
  def voice_growthbook_enabled?(disabled_flag \\ false) do
    not disabled_flag
  end

  @doc """
  Auth-only check for voice mode.

  Returns `true` when `auth_provider` is `:anthropic_oauth` and `access_token`
  is a non-empty string.

  In the TypeScript source this calls `isAnthropicAuthEnabled()` and
  `getClaudeAIOAuthTokens()`. In Elixir these values are passed explicitly to
  keep the function pure and testable.

  Mirrors `hasVoiceAuth` in `src/voice/voiceModeEnabled.ts`.
  """
  @spec has_voice_auth?(term(), String.t() | nil) :: boolean()
  def has_voice_auth?(auth_provider, access_token \\ nil)

  def has_voice_auth?(:anthropic_oauth, access_token) when is_binary(access_token) do
    access_token != ""
  end

  def has_voice_auth?(_provider, _token), do: false

  @doc """
  Full runtime check: auth + GrowthBook kill-switch.

  Returns `true` when both `has_voice_auth?/2` and
  `voice_growthbook_enabled?/1` return `true`.

  Mirrors `isVoiceModeEnabled` in `src/voice/voiceModeEnabled.ts`.
  """
  @spec voice_mode_enabled?(term(), String.t() | nil, boolean()) :: boolean()
  def voice_mode_enabled?(auth_provider, access_token \\ nil, disabled_flag \\ false) do
    has_voice_auth?(auth_provider, access_token) and voice_growthbook_enabled?(disabled_flag)
  end
end
