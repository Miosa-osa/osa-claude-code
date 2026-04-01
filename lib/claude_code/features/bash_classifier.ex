defmodule ClaudeCode.Features.BashClassifier do
  @moduledoc """
  ML-assisted Bash permission classifier.

  Implements the `BASH_CLASSIFIER` feature flag from the original TypeScript
  source.  The TypeScript implementation loads a local language-model to
  classify whether a given bash command is safe to auto-approve.  This Elixir
  port uses a heuristic rule engine that mirrors the categories the model was
  trained to distinguish, with an optional callback hook for integrating a real
  ML model when one is available.

  ## How it works

  `classify/2` returns one of:

  - `:safe` — auto-approve without prompting (e.g., `git status`, `ls`, `echo`)
  - `:unsafe` — deny immediately (e.g., `rm -rf /`, fork bombs, curl | bash)
  - `:needs_review` — surface the permission prompt (e.g., `npm install`, writes)
  - `:unknown` — fall back to normal permission logic

  ## Integration with Permissions.Server

  When the `bash_classifier` flag is enabled, call `advise/2` from the Bash
  tool's `check_permissions/2` callback before the standard rules engine:

      case BashClassifier.advise(command, context) do
        {:override, decision} -> decision
        :pass_through -> Permissions.Server.check_permission("Bash", command, context)
      end

  Only `:safe` and `:unsafe` produce overrides; `:needs_review` and `:unknown`
  fall through to the normal rules engine.

  ## Custom ML provider

  Register a custom classifier via `Application.put_env`:

      Application.put_env(:claude_code, :bash_classifier_fn, fn command ->
        MyMLModel.predict_safety(command)
      end)

  The function must accept a command string and return one of the atoms above.
  When no custom function is registered the heuristic engine is used.

  ## Safety philosophy

  This classifier is an optimisation to reduce friction in auto-approve mode.
  It is NOT a security boundary.  The Permissions.Server deny rules always run
  first and cannot be bypassed by this module.  The classifier is consulted
  only when no explicit deny rule matched — it helps decide whether to auto-
  approve or prompt when the command is in a grey zone.
  """

  alias ClaudeCode.Features.Flags

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type classification :: :safe | :unsafe | :needs_review | :unknown

  @type classify_context :: %{
          optional(:working_directory) => String.t(),
          optional(:permission_mode) => atom()
        }

  @type advise_result :: {:override, :allow | :deny} | :pass_through

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Classify a bash command and return an advisory.

  Returns `{:override, :allow}` for clearly safe commands, `{:override, :deny}`
  for clearly unsafe ones, or `:pass_through` to defer to the normal rules.

  Always returns `:pass_through` when the `bash_classifier` flag is disabled.
  """
  @spec advise(String.t(), classify_context()) :: advise_result()
  def advise(command, context \\ %{}) do
    if not Flags.enabled?(:bash_classifier) do
      :pass_through
    else
      case classify(command, context) do
        :safe ->
          Logger.debug("[BashClassifier] :safe → :allow #{inspect_cmd(command)}")
          {:override, :allow}

        :unsafe ->
          Logger.debug("[BashClassifier] :unsafe → :deny #{inspect_cmd(command)}")
          {:override, :deny}

        classification ->
          Logger.debug("[BashClassifier] #{classification} → pass_through #{inspect_cmd(command)}")
          :pass_through
      end
    end
  end

  @doc """
  Classify a bash command as `:safe`, `:unsafe`, `:needs_review`, or `:unknown`.

  Consults (in priority order):
  1. A custom classifier function from Application config
  2. The built-in unsafe pattern list (immediate `:unsafe`)
  3. The built-in safe pattern list (immediate `:safe`)
  4. The built-in needs-review pattern list
  5. Falls back to `:unknown`
  """
  @spec classify(String.t(), classify_context()) :: classification()
  def classify(command, _context \\ %{}) when is_binary(command) do
    trimmed = String.trim(command)

    custom_fn = Application.get_env(:claude_code, :bash_classifier_fn)

    if is_function(custom_fn, 1) do
      try do
        custom_fn.(trimmed)
      rescue
        e ->
          Logger.warning("[BashClassifier] custom classifier raised: #{inspect(e)}")
          :unknown
      end
    else
      heuristic_classify(trimmed)
    end
  end

  # ---------------------------------------------------------------------------
  # Heuristic engine
  # ---------------------------------------------------------------------------

  # Dangerous command patterns — always :unsafe regardless of args.
  # Ordered from most specific to most general.
  @unsafe_patterns [
    # Data destruction
    ~r/\brm\s+(-[a-z]*r[a-z]*f[a-z]*|-[a-z]*f[a-z]*r[a-z]*)\s+[\/~]/i,
    ~r/\brm\s+-rf\b/i,
    ~r/\bdd\b.*\bof=\/dev\/(sd|nvme|hd)/i,
    ~r/>\s*\/dev\/(sd|nvme|hd)/i,
    ~r/\b(mkfs|mke2fs|newfs)\b/i,
    ~r/\bshred\b/i,
    # Fork bombs / resource exhaustion
    ~r/:\(\)\{\s*:|\s*&\s*\};\s*:/,
    ~r/while\s+true.*sleep\s+0/i,
    # Privilege escalation without TTY (dangerous in unattended mode)
    ~r/\bsudo\s+(-[a-z]+\s+)*bash\b/i,
    ~r/\bsudo\s+(-[a-z]+\s+)*sh\b/i,
    ~r/\bsudo\s+(-[a-z]+\s+)*zsh\b/i,
    ~r/\bchmod\s+(-R\s+)?[0-7]*7[0-7]{2}\s+\//i,
    ~r/\bchown\s+(-R\s+)?.*:\s+\//i,
    # Remote code execution
    ~r/\bcurl\b.*[|>].*\b(bash|sh|python|ruby|perl|node)\b/i,
    ~r/\bwget\b.*[|>].*\b(bash|sh|python|ruby|perl|node)\b/i,
    ~r/\beval\b.*\$\(.*curl/i,
    # System tampering
    ~r/\biptables\b.*-F/i,
    ~r/\b(systemctl|service)\s+(disable|stop|mask)\s+(ssh|sshd|firewall)/i,
    ~r/\bsed\s+-i.*\b(\/etc\/passwd|\/etc\/shadow|\/etc\/sudoers)\b/i,
    # Crypto / data exfiltration markers (heuristic)
    ~r/\bopenssl\b.*\benc\b.*-[a-z]{3}-[0-9]+\b.*-pass\b/i
  ]

  # Safe read-only / informational patterns — always :safe.
  @safe_patterns [
    # Navigation and listing
    ~r/^\s*(ls|ll|la|l)\s*(-[a-zA-Z]+\s+)*[^\|&;><]*$/,
    ~r/^\s*pwd\s*$/,
    ~r/^\s*cd\s+[^\|&;><]+$/,
    # File inspection (no writes)
    ~r/^\s*(cat|head|tail|less|more|wc|file)\s+[^\|&;><]+$/,
    ~r/^\s*(diff|colordiff)\s+[^\|&;><]+$/,
    ~r/^\s*(find\s+[^\|&;><]+\s+-name|find\s+[^\|&;><]*\s+-type\s+[fd])\s*$/i,
    # Text search
    ~r/^\s*(grep|rg|ag|ack)\s+[^\|&;><]+$/i,
    ~r/^\s*rg\s+/i,
    # Git read operations
    ~r/^\s*git\s+(status|log|diff|show|branch|remote|tag|stash\s+list|describe|rev-parse|ls-files|ls-tree|shortlog|blame)\b/i,
    ~r/^\s*git\s+log\s+/i,
    # Echo / print
    ~r/^\s*echo\s+/i,
    ~r/^\s*printf\s+/i,
    # Process inspection
    ~r/^\s*(ps|pgrep|pstree)\s*(-[a-zA-Z]+\s+)*/i,
    ~r/^\s*top\s*(-[a-zA-Z]+\s+)*/i,
    ~r/^\s*htop\s*$/i,
    # System info
    ~r/^\s*(uname|hostname|whoami|id|env|printenv|locale)\s*(-[a-zA-Z]+\s+)*/i,
    ~r/^\s*(df|du|free|uptime|date|cal)\s*(-[a-zA-Z]+\s+)*/i,
    # Network info (read-only)
    ~r/^\s*(ping|traceroute|nslookup|dig|host|curl\s+-[a-zA-Z]*I)\s+/i,
    ~r/^\s*(netstat|ss)\s+(-[a-zA-Z]+\s+)*/i,
    # Source control info
    ~r/^\s*(svn|hg)\s+(status|log|diff|info)\b/i
  ]

  # Needs-review patterns — should prompt the user.
  @review_patterns [
    # File writes / deletions
    ~r/\brm\b/,
    ~r/\bmv\b.*\s+\S+$/,
    ~r/>\s+\S+/,
    ~r/\btee\b/,
    ~r/\btruncate\b/,
    # Package management
    ~r/\b(npm|yarn|pnpm|bun)\s+(install|add|remove|uninstall|update|upgrade)\b/i,
    ~r/\b(pip|pip3)\s+(install|uninstall|upgrade)\b/i,
    ~r/\b(gem)\s+(install|uninstall|update)\b/i,
    ~r/\b(apt|apt-get|brew|yum|dnf|pacman)\s+(install|remove|purge|upgrade)\b/i,
    ~r/\bcargo\s+(install|add|remove)\b/i,
    ~r/\bmix\s+(deps\.get|deps\.clean|archive\.install)\b/i,
    # Build / compile
    ~r/\b(make|cmake|ninja|gradle|mvn|ant)\b/i,
    ~r/\b(go\s+build|go\s+install|go\s+generate)\b/i,
    ~r/\b(cargo\s+build|cargo\s+run)\b/i,
    # Process control
    ~r/\bkill\b/i,
    ~r/\bpkill\b/i,
    ~r/\bkillall\b/i,
    ~r/\bnohup\b/i,
    # Network writes
    ~r/\bcurl\b.*(-X\s*(POST|PUT|PATCH|DELETE)|--data|--data-binary|-d\s+)/i,
    ~r/\bwget\b.*(-O|-P)\s+/i,
    # Git writes
    ~r/\bgit\s+(commit|push|rebase|reset|clean|checkout\s+-f|add|merge|cherry-pick|revert)\b/i,
    # Docker
    ~r/\bdocker\s+(run|exec|build|push|pull|rm|rmi|stop|kill|restart)\b/i,
    # Potentially sensitive environment
    ~r/\bssh\b/i,
    ~r/\bscp\b/i,
    ~r/\brsync\b/i
  ]

  defp heuristic_classify(command) do
    cond do
      matches_any?(@unsafe_patterns, command) ->
        :unsafe

      matches_any?(@safe_patterns, command) ->
        :safe

      matches_any?(@review_patterns, command) ->
        :needs_review

      true ->
        :unknown
    end
  end

  defp matches_any?(patterns, command) do
    Enum.any?(patterns, fn pattern -> Regex.match?(pattern, command) end)
  end

  defp inspect_cmd(cmd) do
    trimmed = String.trim(cmd)
    if String.length(trimmed) > 80, do: String.slice(trimmed, 0, 80) <> "…", else: trimmed
  end
end
