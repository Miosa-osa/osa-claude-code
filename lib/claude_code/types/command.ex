defmodule ClaudeCode.Types.Command do
  @moduledoc """
  Command type definitions.

  Ported from src/types/command.ts.

  Commands are the building blocks of the Claude Code slash-command system.
  Each command has a base set of shared fields (`CommandBase`) plus a
  discriminated implementation variant (`PromptCommand`, `LocalCommand`, or
  `LocalJSXCommand`).

  This module is types-only: it contains `@type` declarations and small
  pure guard/helper functions.
  """

  # ---------------------------------------------------------------------------
  # Local command result
  # ---------------------------------------------------------------------------

  @typedoc """
  Result returned by a local (non-JSX) command implementation.

  - `{:text, value}` — plain text to display.
  - `{:compact, result, display_text}` — trigger a compact operation.
  - `:skip` — suppress any output for this command.
  """
  @type local_command_result ::
          {:text, String.t()}
          | {:compact, map(), String.t() | nil}
          | :skip

  # ---------------------------------------------------------------------------
  # Command availability
  # ---------------------------------------------------------------------------

  @typedoc """
  Which auth/provider environments a command is available in.

  - `:claude_ai` — claude.ai OAuth subscriber (Pro/Max/Team/Enterprise).
  - `:console` — Console API key user (direct api.anthropic.com).

  Commands without an `availability` field are available everywhere.
  """
  @type command_availability :: :claude_ai | :console

  # ---------------------------------------------------------------------------
  # Where a command was loaded from
  # ---------------------------------------------------------------------------

  @typedoc "Source from which the command was loaded."
  @type loaded_from ::
          :commands_deprecated
          | :skills
          | :plugin
          | :managed
          | :bundled
          | :mcp

  # ---------------------------------------------------------------------------
  # Resume entrypoints
  # ---------------------------------------------------------------------------

  @typedoc "Entrypoints for resuming a session."
  @type resume_entrypoint ::
          :cli_flag
          | :slash_command_picker
          | :slash_command_session_id
          | :slash_command_title
          | :fork

  # ---------------------------------------------------------------------------
  # Command result display modes
  # ---------------------------------------------------------------------------

  @typedoc """
  How to display a local command result.

  - `:skip` — suppress output entirely.
  - `:system` — display as a system message.
  - `:user` — display as a user message (default).
  """
  @type command_result_display :: :skip | :system | :user

  # ---------------------------------------------------------------------------
  # Prompt command
  # ---------------------------------------------------------------------------

  @typedoc """
  A prompt-based command (skill).

  The prompt content is resolved lazily via `get_prompt_for_command`.
  """
  @type prompt_command :: %{
          type: :prompt,
          progress_message: String.t(),
          content_length: non_neg_integer(),
          arg_names: [String.t()] | nil,
          allowed_tools: [String.t()] | nil,
          model: String.t() | nil,
          source: :user_settings | :project_settings | :local_settings | :builtin | :mcp | :plugin | :bundled,
          plugin_info:
            %{
              plugin_manifest: map(),
              repository: String.t()
            }
            | nil,
          disable_non_interactive: boolean() | nil,
          hooks: map() | nil,
          skill_root: String.t() | nil,
          context: :inline | :fork | nil,
          agent: String.t() | nil,
          effort: String.t() | nil,
          paths: [String.t()] | nil,
          get_prompt_for_command: (String.t(), map() -> {:ok, [map()]} | {:error, term()})
        }

  # ---------------------------------------------------------------------------
  # Local command
  # ---------------------------------------------------------------------------

  @typedoc """
  A locally-implemented command (no LLM involved).

  The implementation is loaded lazily via `load`.
  """
  @type local_command :: %{
          type: :local,
          supports_non_interactive: boolean(),
          load: (-> {:ok, (String.t(), map() -> {:ok, local_command_result()} | {:error, term()})} | {:error, term()})
        }

  # ---------------------------------------------------------------------------
  # Local JSX command
  # ---------------------------------------------------------------------------

  @typedoc """
  A locally-implemented command that returns a UI component (React/Ink on
  the TypeScript side; a rendered string or structured map on the Elixir
  side).
  """
  @type local_jsx_command :: %{
          type: :local_jsx,
          load: (-> {:ok, map()} | {:error, term()})
        }

  # ---------------------------------------------------------------------------
  # Command base fields
  # ---------------------------------------------------------------------------

  @typedoc """
  Fields common to all command types.
  """
  @type command_base :: %{
          availability: [command_availability()] | nil,
          description: String.t(),
          has_user_specified_description: boolean() | nil,
          is_enabled: (-> boolean()) | nil,
          is_hidden: boolean() | nil,
          name: String.t(),
          aliases: [String.t()] | nil,
          is_mcp: boolean() | nil,
          argument_hint: String.t() | nil,
          when_to_use: String.t() | nil,
          version: String.t() | nil,
          disable_model_invocation: boolean() | nil,
          user_invocable: boolean() | nil,
          loaded_from: loaded_from() | nil,
          kind: :workflow | nil,
          immediate: boolean() | nil,
          is_sensitive: boolean() | nil,
          user_facing_name: (-> String.t()) | nil
        }

  # ---------------------------------------------------------------------------
  # Full command type
  # ---------------------------------------------------------------------------

  @typedoc """
  A fully-typed command — base fields merged with one of the three
  implementation variants.

  In TypeScript this is expressed as `CommandBase & (PromptCommand | LocalCommand |
  LocalJSXCommand)`. Elixir does not have intersection types, so the full
  union of fields is represented as a plain map type.
  """
  @type t :: map()

  # ---------------------------------------------------------------------------
  # Pure helpers
  # ---------------------------------------------------------------------------

  @doc """
  Returns the user-visible name for a command.

  Falls back to `cmd.name` when `user_facing_name` is not set.
  """
  @spec command_name(map()) :: String.t()
  def command_name(%{user_facing_name: f} = _cmd) when is_function(f, 0), do: f.()
  def command_name(%{name: name}), do: name

  @doc """
  Returns whether a command is currently enabled.

  Defaults to `true` when `is_enabled` is not set.
  """
  @spec command_enabled?(map()) :: boolean()
  def command_enabled?(%{is_enabled: f}) when is_function(f, 0), do: f.()
  def command_enabled?(_), do: true
end
