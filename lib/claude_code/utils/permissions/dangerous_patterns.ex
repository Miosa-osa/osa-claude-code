defmodule ClaudeCode.Utils.Permissions.DangerousPatterns do
  @moduledoc """
  Pattern lists for dangerous shell-tool allow-rule prefixes.

  Ported from: src/utils/permissions/dangerousPatterns.ts

  An allow rule like `Bash(python:*)` or `PowerShell(node:*)` lets the model
  run arbitrary code via that interpreter, bypassing the auto-mode classifier.
  These lists feed the `isDangerousBashPermission` / `isDangerousPowerShellPermission`
  predicates in `permissionSetup.ts`, which strip such rules at auto-mode entry.

  ## Cross-platform code-execution entry points

  Present on both Unix and Windows; shared to prevent the two lists drifting
  apart when new interpreters are added.
  """

  @cross_platform_code_exec [
    # Interpreters
    "python",
    "python3",
    "python2",
    "node",
    "deno",
    "tsx",
    "ruby",
    "perl",
    "php",
    "lua",
    # Package runners
    "npx",
    "bunx",
    "npm run",
    "yarn run",
    "pnpm run",
    "bun run",
    # Shells reachable from both (Git Bash / WSL on Windows, native on Unix)
    "bash",
    "sh",
    # Remote arbitrary-command wrapper (native OpenSSH on Win10+)
    "ssh"
  ]

  @dangerous_bash_patterns @cross_platform_code_exec ++
                               [
                                 "zsh",
                                 "fish",
                                 "eval",
                                 "exec",
                                 "env",
                                 "xargs",
                                 "sudo"
                               ]

  @doc "Cross-platform code-execution patterns shared between Bash and PowerShell."
  @spec cross_platform_code_exec() :: [String.t()]
  def cross_platform_code_exec, do: @cross_platform_code_exec

  @doc "All dangerous Bash command patterns (superset of cross-platform)."
  @spec dangerous_bash_patterns() :: [String.t()]
  def dangerous_bash_patterns, do: @dangerous_bash_patterns
end
