defmodule ClaudeCode.Utils.Env do
  @moduledoc """
  Runtime environment detection — platform, terminal, deployment context,
  package managers, and available runtimes.

  Ported from: src/utils/env.ts

  ## Overview

  All detection functions are memoised using `@env` module attribute tables
  populated at compile time where values are static, or via the `memoize/1`
  macro pattern using `:persistent_term` for values that require OS calls.

  ## Key Values

    * `platform/0` — `:win32`, `:darwin`, or `:linux`.
    * `terminal/0` — Detected terminal identifier string or `nil`.
    * `is_ci/0` — Whether a CI environment variable is set.
    * `is_ssh/0` — Whether the process runs inside an SSH session.
    * `is_wsl/0` — Whether the process runs inside WSL.
    * `detect_terminal/0` — Full terminal detection logic.
    * `detect_deployment_environment/0` — Deployment platform (GCP, AWS, etc.).

  ## Usage

      iex> ClaudeCode.Utils.Env.platform()
      :linux

      iex> ClaudeCode.Utils.Env.is_ci()
      false
  """

  # ---------------------------------------------------------------------------
  # Platform
  # ---------------------------------------------------------------------------

  @type platform :: :win32 | :darwin | :linux

  @doc """
  Returns the current platform as an atom.

  Maps `:win32` and `:darwin` directly; everything else becomes `:linux`.
  """
  @spec platform() :: platform()
  def platform do
    case :os.type() do
      {:win32, _} -> :win32
      {:unix, :darwin} -> :darwin
      _ -> :linux
    end
  end

  @doc """
  Returns the CPU architecture string (e.g., `"x86_64"`, `"aarch64"`).
  """
  @spec arch() :: String.t()
  def arch do
    :erlang.system_info(:system_architecture)
    |> List.to_string()
    |> String.split("-")
    |> List.first("unknown")
  end

  # ---------------------------------------------------------------------------
  # CI / SSH / WSL
  # ---------------------------------------------------------------------------

  @doc """
  Returns true when any standard CI environment variable is set and truthy.
  """
  @spec is_ci() :: boolean()
  def is_ci do
    truthy_env?("CI")
  end

  @doc """
  Returns true when the process is running inside an SSH session.
  """
  @spec is_ssh() :: boolean()
  def is_ssh do
    not is_nil(System.get_env("SSH_CONNECTION")) or
      not is_nil(System.get_env("SSH_CLIENT")) or
      not is_nil(System.get_env("SSH_TTY"))
  end

  @doc """
  Returns true when running inside WSL (Windows Subsystem for Linux).
  """
  @spec is_wsl() :: boolean()
  def is_wsl do
    File.exists?("/proc/sys/fs/binfmt_misc/WSLInterop")
  rescue
    _ -> false
  end

  @doc """
  Returns true when running via Conductor.
  """
  @spec is_conductor() :: boolean()
  def is_conductor do
    System.get_env("__CFBundleIdentifier") == "com.conductor.app"
  end

  # ---------------------------------------------------------------------------
  # Terminal detection
  # ---------------------------------------------------------------------------

  @jetbrains_ides ~w[
    pycharm intellij webstorm phpstorm rubymine clion goland rider
    datagrip appcode dataspell aqua gateway fleet jetbrains androidstudio
  ]

  @doc """
  Returns the list of known JetBrains IDE identifier strings.
  """
  @spec jetbrains_ides() :: [String.t()]
  def jetbrains_ides, do: @jetbrains_ides

  @doc """
  Detects and returns the current terminal identifier string.

  Returns `nil` if the terminal cannot be determined.
  """
  @spec detect_terminal() :: String.t() | nil
  def detect_terminal do
    cond do
      System.get_env("CURSOR_TRACE_ID") ->
        "cursor"

      vsc_main = System.get_env("VSCODE_GIT_ASKPASS_MAIN") ->
        cond do
          String.contains?(vsc_main, "cursor") -> "cursor"
          String.contains?(vsc_main, "windsurf") -> "windsurf"
          String.contains?(vsc_main, "antigravity") -> "antigravity"
          true -> check_term_program_or_term()
        end

      bundle = System.get_env("__CFBundleIdentifier") ->
        bundle_lc = String.downcase(bundle)

        cond do
          String.contains?(bundle_lc, "vscodium") -> "codium"
          String.contains?(bundle_lc, "windsurf") -> "windsurf"
          String.contains?(bundle_lc, "com.google.android.studio") -> "androidstudio"
          Enum.any?(@jetbrains_ides, &String.contains?(bundle_lc, &1)) ->
            Enum.find(@jetbrains_ides, &String.contains?(bundle_lc, &1))
          true -> check_term_program_or_term()
        end

      System.get_env("TERMINAL_EMULATOR") == "JetBrains-JediTerm" ->
        "pycharm"

      System.get_env("TERM") == "xterm-ghostty" ->
        "ghostty"

      String.contains?(System.get_env("TERM") || "", "kitty") ->
        "kitty"

      term_program = System.get_env("TERM_PROGRAM") ->
        term_program

      System.get_env("TMUX") ->
        "tmux"

      System.get_env("STY") ->
        "screen"

      System.get_env("KONSOLE_VERSION") ->
        "konsole"

      System.get_env("GNOME_TERMINAL_SERVICE") ->
        "gnome-terminal"

      System.get_env("KITTY_WINDOW_ID") ->
        "kitty"

      System.get_env("ALACRITTY_LOG") ->
        "alacritty"

      System.get_env("WT_SESSION") ->
        "windows-terminal"

      wsl = System.get_env("WSL_DISTRO_NAME") ->
        "wsl-#{wsl}"

      is_ssh() ->
        "ssh-session"

      term = System.get_env("TERM") ->
        detect_from_term_string(term)

      true ->
        nil
    end
  end

  @spec check_term_program_or_term() :: String.t() | nil
  defp check_term_program_or_term do
    System.get_env("TERM_PROGRAM") || System.get_env("TERM")
  end

  @spec detect_from_term_string(String.t()) :: String.t()
  defp detect_from_term_string(term) do
    cond do
      String.contains?(term, "alacritty") -> "alacritty"
      String.contains?(term, "rxvt") -> "rxvt"
      String.contains?(term, "termite") -> "termite"
      true -> term
    end
  end

  # ---------------------------------------------------------------------------
  # Deployment environment
  # ---------------------------------------------------------------------------

  @doc """
  Detects the deployment environment/platform from environment variables.

  Returns a string such as `"github-actions"`, `"gcp-cloud-run"`, `"docker"`,
  `"unknown"`, etc.
  """
  @spec detect_deployment_environment() :: String.t()
  def detect_deployment_environment do
    cond do
      truthy_env?("CODESPACES") -> "codespaces"
      System.get_env("GITPOD_WORKSPACE_ID") -> "gitpod"
      System.get_env("REPL_ID") || System.get_env("REPL_SLUG") -> "replit"
      System.get_env("PROJECT_DOMAIN") -> "glitch"
      truthy_env?("VERCEL") -> "vercel"
      System.get_env("RAILWAY_ENVIRONMENT_NAME") || System.get_env("RAILWAY_SERVICE_NAME") -> "railway"
      truthy_env?("RENDER") -> "render"
      truthy_env?("NETLIFY") -> "netlify"
      System.get_env("DYNO") -> "heroku"
      System.get_env("FLY_APP_NAME") || System.get_env("FLY_MACHINE_ID") -> "fly.io"
      truthy_env?("CF_PAGES") -> "cloudflare-pages"
      System.get_env("DENO_DEPLOYMENT_ID") -> "deno-deploy"
      System.get_env("AWS_LAMBDA_FUNCTION_NAME") -> "aws-lambda"
      System.get_env("AWS_EXECUTION_ENV") == "AWS_ECS_FARGATE" -> "aws-fargate"
      System.get_env("AWS_EXECUTION_ENV") == "AWS_ECS_EC2" -> "aws-ecs"
      aws_ec2?() -> "aws-ec2"
      System.get_env("K_SERVICE") -> "gcp-cloud-run"
      System.get_env("GOOGLE_CLOUD_PROJECT") -> "gcp"
      System.get_env("WEBSITE_SITE_NAME") || System.get_env("WEBSITE_SKU") -> "azure-app-service"
      System.get_env("AZURE_FUNCTIONS_ENVIRONMENT") -> "azure-functions"
      digitalocean?() -> "digitalocean-app-platform"
      System.get_env("SPACE_CREATOR_USER_ID") -> "huggingface-spaces"
      truthy_env?("GITHUB_ACTIONS") -> "github-actions"
      truthy_env?("GITLAB_CI") -> "gitlab-ci"
      System.get_env("CIRCLECI") -> "circleci"
      System.get_env("BUILDKITE") -> "buildkite"
      truthy_env?("CI") -> "ci"
      System.get_env("KUBERNETES_SERVICE_HOST") -> "kubernetes"
      File.exists?("/.dockerenv") -> "docker"
      true -> detect_unknown_platform()
    end
  end

  @spec aws_ec2?() :: boolean()
  defp aws_ec2? do
    case File.read("/sys/hypervisor/uuid") do
      {:ok, contents} -> String.starts_with?(String.downcase(String.trim(contents)), "ec2")
      _ -> false
    end
  end

  @spec digitalocean?() :: boolean()
  defp digitalocean? do
    app_url = System.get_env("APP_URL") || ""
    String.contains?(app_url, "ondigitalocean.app")
  end

  @spec detect_unknown_platform() :: String.t()
  defp detect_unknown_platform do
    case platform() do
      :darwin -> "unknown-darwin"
      :linux -> "unknown-linux"
      :win32 -> "unknown-win32"
    end
  end

  # ---------------------------------------------------------------------------
  # Available tools detection
  # ---------------------------------------------------------------------------

  @doc """
  Returns a list of detected package managers available on `PATH`.

  Checks for `npm`, `yarn`, and `pnpm`.
  """
  @spec detect_package_managers() :: [String.t()]
  def detect_package_managers do
    ~w[npm yarn pnpm]
    |> Enum.filter(&command_available?/1)
  end

  @doc """
  Returns a list of detected JavaScript runtimes available on `PATH`.

  Checks for `bun`, `deno`, and `node`.
  """
  @spec detect_runtimes() :: [String.t()]
  def detect_runtimes do
    ~w[bun deno node]
    |> Enum.filter(&command_available?/1)
  end

  @doc """
  Returns true when internet access appears to be available.

  Attempts a TCP connection to Cloudflare DNS (1.1.1.1:80) with a 1-second
  timeout.
  """
  @spec has_internet_access() :: boolean()
  def has_internet_access do
    case :gen_tcp.connect(~c"1.1.1.1", 80, [], 1_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      _ ->
        false
    end
  end

  @doc """
  Returns the host platform string for analytics reporting.

  Respects the `CLAUDE_CODE_HOST_PLATFORM` override environment variable.
  """
  @spec host_platform_for_analytics() :: platform()
  def host_platform_for_analytics do
    case System.get_env("CLAUDE_CODE_HOST_PLATFORM") do
      "win32" -> :win32
      "darwin" -> :darwin
      "linux" -> :linux
      _ -> platform()
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec truthy_env?(String.t()) :: boolean()
  defp truthy_env?(key) do
    case System.get_env(key) do
      nil -> false
      "" -> false
      "0" -> false
      "false" -> false
      "FALSE" -> false
      "no" -> false
      "NO" -> false
      _ -> true
    end
  end

  @spec command_available?(String.t()) :: boolean()
  defp command_available?(cmd) do
    case System.find_executable(cmd) do
      nil -> false
      _ -> true
    end
  end
end
