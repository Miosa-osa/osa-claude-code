defmodule ClaudeCode.Utils.Permissions.ClassifierDecision do
  @moduledoc """
  Bash classifier (stub for external/community builds).

  Ported from: src/utils/permissions/bashClassifier.ts

  The semantic Bash classifier is Anthropic-internal (`BASH_CLASSIFIER` and
  `TRANSCRIPT_CLASSIFIER` feature flags).  This module provides the external
  stub that always returns `:not_enabled` so that external builds have a
  consistent public API without pulling in internal dependencies.

  The `PROMPT_PREFIX` constant and the `create_prompt_rule_content/1` helper
  are used by the shared permission rule parser even in external builds to
  round-trip prompt-based rules correctly.
  """

  @prompt_prefix "prompt:"

  @doc "The prefix that marks a rule content string as a prompt-based rule."
  @spec prompt_prefix() :: String.t()
  def prompt_prefix, do: @prompt_prefix

  @doc """
  Wraps a human-readable description in the prompt-rule content format.

  Example: `"deletes files"` → `"prompt: deletes files"`
  """
  @spec create_prompt_rule_content(String.t()) :: String.t()
  def create_prompt_rule_content(description) do
    "#{@prompt_prefix} #{String.trim(description)}"
  end

  @doc """
  Extracts the description from a prompt-rule content string.

  Returns `nil` if `rule_content` does not start with the prompt prefix, or
  when the `BASH_CLASSIFIER` / `TRANSCRIPT_CLASSIFIER` feature is disabled.
  """
  @spec extract_prompt_description(String.t() | nil) :: String.t() | nil
  def extract_prompt_description(nil), do: nil

  def extract_prompt_description(rule_content) do
    if String.starts_with?(rule_content, @prompt_prefix) do
      String.trim(String.slice(rule_content, byte_size(@prompt_prefix), byte_size(rule_content)))
    else
      nil
    end
  end

  @doc "Returns false — the classifier is disabled in external builds."
  @spec classifier_permissions_enabled?() :: boolean()
  def classifier_permissions_enabled?, do: false

  @doc "Returns an empty list — classifier is disabled."
  @spec get_bash_prompt_deny_descriptions(term()) :: []
  def get_bash_prompt_deny_descriptions(_context), do: []

  @doc "Returns an empty list — classifier is disabled."
  @spec get_bash_prompt_ask_descriptions(term()) :: []
  def get_bash_prompt_ask_descriptions(_context), do: []

  @doc "Returns an empty list — classifier is disabled."
  @spec get_bash_prompt_allow_descriptions(term()) :: []
  def get_bash_prompt_allow_descriptions(_context), do: []

  @doc """
  Always returns `{:ok, not_matches}` — classifier is disabled in external builds.
  """
  @spec classify_bash_command(String.t(), String.t(), [String.t()], atom()) ::
          {:ok, %{matches: false, confidence: :high, reason: String.t()}}
  def classify_bash_command(_command, _cwd, _descriptions, _behavior) do
    {:ok, %{matches: false, confidence: :high, reason: "This feature is disabled"}}
  end

  @doc "Returns the provided specific description, or nil."
  @spec generate_generic_description(String.t(), String.t() | nil) ::
          {:ok, String.t() | nil}
  def generate_generic_description(_command, specific_description) do
    {:ok, specific_description}
  end
end
