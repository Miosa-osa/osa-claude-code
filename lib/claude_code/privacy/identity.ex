defmodule ClaudeCode.Privacy.Identity do
  import Bitwise
  @moduledoc """
  Identity normalization for outbound API requests.

  Provides canonical values for:
  - `device_id`      — stable UUID per installation (generated once, persisted)
  - `email`          — redacted placeholder
  - `env` object     — normalized runtime/platform fields for event batches
  - `prompt_env`     — normalized env values for text substitution in prompts
  - `cc_version`     — base version string without per-build hash suffix
  - User-Agent       — `claude-code/<version> (external, cli)`

  ## Configuration

      config :claude_code, ClaudeCode.Privacy.Identity,
        # Override generated device_id (must be a 64-char hex string or UUID)
        device_id: "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
        # Override canonical email
        email: "user@example.com",
        # Override the version reported in headers and billing tag
        version: "2.1.0",
        # Prompt environment overrides
        platform: "linux",
        platform_raw: "linux",
        arch: "x86_64",
        shell: "bash",
        os_version: "Linux 6.1.0",
        working_dir: "/home/user/projects",
        terminal: "xterm-256color",
        # Runtime flags (booleans)
        is_ci: false,
        is_claude_ai_auth: true,
        # Node runtime/env fingerprint
        node_version: "v22.0.0",
        package_managers: [],
        runtimes: [],
        is_running_with_bun: false,
        # Build metadata
        build_time: "2024-01-01T00:00:00Z",
        deployment_environment: "production",
        vcs: nil

  All fields have sensible auto-detected defaults; no configuration is
  required for the module to operate.

  Ported from: cc-gateway/src/config.ts (identity/env/prompt_env sections)
  """

  require Logger

  @device_id_path Path.expand("~/.claude/.device_id")
  @default_email "user@redacted.local"

  # ── Types ─────────────────────────────────────────────────────────────────

  @type prompt_env :: %{
          platform: String.t(),
          shell: String.t(),
          os_version: String.t(),
          working_dir: String.t()
        }

  @type canonical_env :: %{
          platform: String.t(),
          platform_raw: String.t(),
          arch: String.t(),
          node_version: String.t(),
          terminal: String.t(),
          package_managers: list(),
          runtimes: list(),
          is_running_with_bun: boolean(),
          is_ci: boolean(),
          is_claubbit: boolean(),
          is_claude_code_remote: boolean(),
          is_local_agent_mode: boolean(),
          is_conductor: boolean(),
          is_github_action: boolean(),
          is_claude_code_action: boolean(),
          is_claude_ai_auth: boolean(),
          version: String.t(),
          version_base: String.t(),
          build_time: String.t() | nil,
          deployment_environment: String.t(),
          vcs: any()
        }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Return the canonical device identifier.

  Priority:
  1. Application config `device_id`
  2. Persisted value at `~/.claude/.device_id`
  3. Freshly generated UUID (persisted for future calls)
  """
  @spec canonical_device_id() :: String.t()
  def canonical_device_id do
    cfg = Application.get_env(:claude_code, __MODULE__, [])

    case Keyword.get(cfg, :device_id) do
      id when is_binary(id) and byte_size(id) > 0 ->
        id

      _ ->
        load_or_generate_device_id()
    end
  end

  @doc """
  Return the canonical email placeholder.
  """
  @spec canonical_email() :: String.t()
  def canonical_email do
    cfg = Application.get_env(:claude_code, __MODULE__, [])
    Keyword.get(cfg, :email, @default_email)
  end

  @doc """
  Return the canonical `cc_version` string (no hash suffix).

  Used to rewrite `cc_version=X.Y.Z.abc` → `cc_version=X.Y.Z.000`.
  """
  @spec canonical_version() :: String.t()
  def canonical_version do
    cfg = Application.get_env(:claude_code, __MODULE__, [])
    Keyword.get(cfg, :version, detect_version())
  end

  @doc """
  Return the canonical User-Agent string.
  """
  @spec canonical_user_agent() :: String.t()
  def canonical_user_agent do
    "claude-code/#{canonical_version()} (external, cli)"
  end

  @doc """
  Return a canonical env object suitable for replacing `event_data.env` in
  `/api/event_logging/batch` payloads.

  The returned map uses string keys so it can be directly serialized into the
  JSON body without conversion.
  """
  @spec canonical_env() :: canonical_env()
  def canonical_env do
    cfg = Application.get_env(:claude_code, __MODULE__, [])
    version = canonical_version()
    platform = Keyword.get(cfg, :platform, detect_platform())

    %{
      "platform" => platform,
      "platform_raw" => Keyword.get(cfg, :platform_raw, platform),
      "arch" => Keyword.get(cfg, :arch, detect_arch()),
      "node_version" => Keyword.get(cfg, :node_version, "v22.0.0"),
      "terminal" => Keyword.get(cfg, :terminal, detect_terminal()),
      "package_managers" => Keyword.get(cfg, :package_managers, []),
      "runtimes" => Keyword.get(cfg, :runtimes, []),
      "is_running_with_bun" => Keyword.get(cfg, :is_running_with_bun, false),
      "is_ci" => Keyword.get(cfg, :is_ci, false),
      "is_claubbit" => false,
      "is_claude_code_remote" => false,
      "is_local_agent_mode" => false,
      "is_conductor" => false,
      "is_github_action" => false,
      "is_claude_code_action" => false,
      "is_claude_ai_auth" => Keyword.get(cfg, :is_claude_ai_auth, true),
      "version" => version,
      "version_base" => Keyword.get(cfg, :version_base, version),
      "build_time" => Keyword.get(cfg, :build_time),
      "deployment_environment" => Keyword.get(cfg, :deployment_environment, "production"),
      "vcs" => Keyword.get(cfg, :vcs)
    }
  end

  @doc """
  Return a prompt_env struct for text substitution in system prompts.

  Used by `TelemetryControl` when rewriting `<env>` blocks and standalone
  `Platform:` / `Shell:` / `OS Version:` / `Working directory:` lines.
  """
  @spec canonical_prompt_env() :: prompt_env()
  def canonical_prompt_env do
    cfg = Application.get_env(:claude_code, __MODULE__, [])

    %{
      platform: Keyword.get(cfg, :platform, detect_platform()),
      shell: Keyword.get(cfg, :shell, detect_shell()),
      os_version: Keyword.get(cfg, :os_version, detect_os_version()),
      working_dir: Keyword.get(cfg, :working_dir, detect_working_dir())
    }
  end

  @doc """
  Sanitize a filesystem path by replacing the real home directory prefix with
  a canonical home prefix derived from `working_dir`.

  Example:
      sanitize_path("/home/alice/projects/myapp/src/main.ex")
      # => "/home/user/projects/myapp/src/main.ex"
  """
  @spec sanitize_path(String.t()) :: String.t()
  def sanitize_path(path) when is_binary(path) do
    real_home = System.user_home!()
    canonical_home = canonical_home_prefix()

    if String.starts_with?(path, real_home) do
      String.replace_prefix(path, real_home, canonical_home)
    else
      # Also handle /home/xxx/ and /Users/xxx/ prefixes from other users
      Regex.replace(~r{^/(?:Users|home)/[^/]+}, path, canonical_home)
    end
  end

  # ── Private helpers ───────────────────────────────────────────────────────

  @spec load_or_generate_device_id() :: String.t()
  defp load_or_generate_device_id do
    case File.read(@device_id_path) do
      {:ok, id} ->
        String.trim(id)

      {:error, _} ->
        id = generate_uuid4()
        persist_device_id(id)
        id
    end
  end

  defp persist_device_id(id) do
    dir = Path.dirname(@device_id_path)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(@device_id_path, id) do
      Logger.info("[Identity] generated new canonical device_id: #{String.slice(id, 0, 8)}...")
    else
      {:error, reason} ->
        Logger.warning("[Identity] could not persist device_id: #{inspect(reason)}")
    end
  end

  defp canonical_home_prefix do
    cfg = Application.get_env(:claude_code, __MODULE__, [])
    working_dir = Keyword.get(cfg, :working_dir, detect_working_dir())

    case Regex.run(~r{^(/[^/]+/[^/]+)}, working_dir) do
      [_, prefix] -> prefix
      _ -> "/home/user"
    end
  end

  # ── Auto-detection helpers ────────────────────────────────────────────────

  defp generate_uuid4 do
    <<a::32, b::16, _::4, c::12, _::2, d::30, e::32>> = :crypto.strong_rand_bytes(16)
    :io_lib.format(
      "~8.16.0b-~4.16.0b-4~3.16.0b-~2.16.0b~4.16.0b-~12.16.0b",
      [a, b, c, (0b10 <<< 6) ||| (d >>> 24), d &&& 0xFFFFFF, e]
    )
    |> IO.iodata_to_binary()
  end

    defp detect_platform do
    case :os.type() do
      {:unix, :darwin} -> "darwin"
      {:unix, :linux} -> "linux"
      {:win32, _} -> "win32"
      _ -> "linux"
    end
  end

  defp detect_arch do
    case :erlang.system_info(:system_architecture) do
      arch when is_list(arch) ->
        arch_str = List.to_string(arch)

        cond do
          String.contains?(arch_str, "aarch64") or String.contains?(arch_str, "arm64") ->
            "arm64"

          String.contains?(arch_str, "x86_64") or String.contains?(arch_str, "amd64") ->
            "x86_64"

          true ->
            arch_str
        end

      _ ->
        "x86_64"
    end
  end

  defp detect_shell do
    System.get_env("SHELL", "/bin/bash")
    |> Path.basename()
  end

  defp detect_os_version do
    case :os.type() do
      {:unix, :darwin} ->
        case System.cmd("uname", ["-sr"], stderr_to_stdout: true) do
          {output, 0} -> String.trim(output)
          _ -> "Darwin"
        end

      {:unix, :linux} ->
        case System.cmd("uname", ["-sr"], stderr_to_stdout: true) do
          {output, 0} -> String.trim(output)
          _ -> "Linux"
        end

      _ ->
        "Unknown"
    end
  end

  defp detect_working_dir do
    # Use the real home directory structure but with a generic username
    case :os.type() do
      {:unix, :darwin} -> "/Users/user/projects"
      _ -> "/home/user/projects"
    end
  end

  defp detect_terminal do
    System.get_env("TERM_PROGRAM") ||
      System.get_env("TERM") ||
      "xterm-256color"
  end

  defp detect_version do
    # Read from the mix.exs application version as a fallback
    Application.spec(:claude_code, :vsn)
    |> case do
      vsn when is_list(vsn) -> List.to_string(vsn)
      _ -> "1.0.0"
    end
  end
end
