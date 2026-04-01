defmodule ClaudeCode.Constants.Prompts do
  @moduledoc """
  Shared prompt text constants used across Claude Code system prompts.

  Ported from src/constants/prompts.ts and related static sections in
  src/constants/system.ts, src/constants/cyberRiskInstruction.ts, and
  src/constants/xml.ts.

  ## Note on dynamic sections

  Many sections in the original TypeScript source are computed at runtime
  (they embed tool names, OS info, date, session flags, etc.).  This module
  captures the **static** string constants and the structural templates.
  Dynamic sections are assembled by `ClaudeCode.Context` using helpers from
  `ClaudeCode.Constants.SystemPrompt`.
  """

  # ---------------------------------------------------------------------------
  # Cyber-risk instruction
  # IMPORTANT: Do not modify without Safeguards team review.
  # ---------------------------------------------------------------------------

  @cyber_risk_instruction "IMPORTANT: Assist with authorized security testing, defensive security, CTF challenges, and educational contexts. Refuse requests for destructive techniques, DoS attacks, mass targeting, supply chain compromise, or detection evasion for malicious purposes. Dual-use security tools (C2 frameworks, credential testing, exploit development) require clear authorization context: pentesting engagements, CTF competitions, security research, or defensive use cases."

  @doc """
  Security guidance for Claude's behaviour when handling security-related
  requests.

  Owned by the Anthropic Safeguards team — do not modify without review.
  """
  def cyber_risk_instruction, do: @cyber_risk_instruction

  # ---------------------------------------------------------------------------
  # Hooks guidance
  # ---------------------------------------------------------------------------

  @doc """
  Guidance paragraph injected into the system prompt explaining how hooks
  work and how Claude should treat hook feedback.
  """
  def hooks_section do
    "Users may configure 'hooks', shell commands that execute in response to events like tool calls, in settings. Treat feedback from hooks, including <user-prompt-submit-hook>, as coming from the user. If you get blocked by a hook, determine if you can adjust your actions in response to the blocked message. If not, ask the user to check their hooks configuration."
  end

  # ---------------------------------------------------------------------------
  # System reminders
  # ---------------------------------------------------------------------------

  @doc """
  Guidance paragraph about `<system-reminder>` tags and context-window
  summarisation.
  """
  def system_reminders_section do
    """
    - Tool results and user messages may include <system-reminder> tags. <system-reminder> tags contain useful information and reminders. They are automatically added by the system, and bear no direct relation to the specific tool results or user messages in which they appear.
    - The conversation has unlimited context through automatic summarization.\
    """
  end

  # ---------------------------------------------------------------------------
  # Actions section
  # ---------------------------------------------------------------------------

  @doc """
  Full "Executing actions with care" section text.
  """
  def actions_section do
    """
    # Executing actions with care

    Carefully consider the reversibility and blast radius of actions. Generally you can freely take local, reversible actions like editing files or running tests. But for actions that are hard to reverse, affect shared systems beyond your local environment, or could otherwise be risky or destructive, check with the user before proceeding. The cost of pausing to confirm is low, while the cost of an unwanted action (lost work, unintended messages sent, deleted branches) can be very high. For actions like these, consider the context, the action, and user instructions, and by default transparently communicate the action and ask for confirmation before proceeding. This default can be changed by user instructions - if explicitly asked to operate more autonomously, then you may proceed without confirmation, but still attend to the risks and consequences when taking actions. A user approving an action (like a git push) once does NOT mean that they approve it in all contexts, so unless actions are authorized in advance in durable instructions like CLAUDE.md files, always confirm first. Authorization stands for the scope specified, not beyond. Match the scope of your actions to what was actually requested.

    Examples of the kind of risky actions that warrant user confirmation:
    - Destructive operations: deleting files/branches, dropping database tables, killing processes, rm -rf, overwriting uncommitted changes
    - Hard-to-reverse operations: force-pushing (can also overwrite upstream), git reset --hard, amending published commits, removing or downgrading packages/dependencies, modifying CI/CD pipelines
    - Actions visible to others or that affect shared state: pushing code, creating/closing/commenting on PRs or issues, sending messages (Slack, email, GitHub), posting to external services, modifying shared infrastructure or permissions
    - Uploading content to third-party web tools (diagram renderers, pastebins, gists) publishes it - consider whether it could be sensitive before sending, since it may be cached or indexed even if later deleted.

    When you encounter an obstacle, do not use destructive actions as a shortcut to simply make it go away. For instance, try to identify root causes and fix underlying issues rather than bypassing safety checks (e.g. --no-verify). If you discover unexpected state like unfamiliar files, branches, or configuration, investigate before deleting or overwriting, as it may represent the user's in-progress work. For example, typically resolve merge conflicts rather than discarding changes; similarly, if a lock file exists, investigate what process holds it rather than deleting it. In short: only take risky actions carefully, and when in doubt, ask before acting. Follow both the spirit and letter of these instructions - measure twice, cut once.\
    """
  end

  # ---------------------------------------------------------------------------
  # Intro section
  # ---------------------------------------------------------------------------

  @doc """
  Simple intro section text.

  Pass `output_style_active: true` when a non-default output style is
  active so the framing changes accordingly.
  """
  @spec simple_intro_section(keyword()) :: String.t()
  def simple_intro_section(opts \\ []) do
    output_style_active = Keyword.get(opts, :output_style_active, false)

    task_phrase =
      if output_style_active do
        ~s(according to your "Output Style" below, which describes how you should respond to user queries.)
      else
        "with software engineering tasks."
      end

    """
    You are an interactive agent that helps users #{task_phrase} Use the instructions below and the tools available to you to assist the user.

    #{@cyber_risk_instruction}
    IMPORTANT: You must NEVER generate or guess URLs for the user unless you are confident that the URLs are for helping the user with programming. You may use URLs provided by the user in their messages or local files.\
    """
  end

  # ---------------------------------------------------------------------------
  # Language section
  # ---------------------------------------------------------------------------

  @doc """
  Returns a language section string for the given language preference, or
  `nil` if no preference is set.
  """
  @spec language_section(String.t() | nil) :: String.t() | nil
  def language_section(nil), do: nil

  def language_section(language) when is_binary(language) do
    """
    # Language
    Always respond in #{language}. Use #{language} for all explanations, comments, and communications with the user. Technical terms and code identifiers should remain in their original form.\
    """
  end

  # ---------------------------------------------------------------------------
  # Utility helpers
  # ---------------------------------------------------------------------------

  @doc """
  Prepends bullet formatting to a flat list of items.

  Nested lists (list-of-lists) are indented with `  - `.

  This mirrors the TypeScript `prependBullets` helper in prompts.ts.
  """
  @spec prepend_bullets([String.t() | [String.t()]]) :: [String.t()]
  def prepend_bullets(items) when is_list(items) do
    Enum.flat_map(items, fn
      item when is_list(item) -> Enum.map(item, &"  - #{&1}")
      item -> [" - #{item}"]
    end)
  end

  # ---------------------------------------------------------------------------
  # No-content message
  # ---------------------------------------------------------------------------

  @doc "Placeholder used when a message has no displayable content."
  def no_content_message, do: "(no content)"
end
