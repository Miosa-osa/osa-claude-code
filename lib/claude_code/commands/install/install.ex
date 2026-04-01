defmodule ClaudeCode.Commands.Install do
  @moduledoc """
  Installation helper command — installs or upgrades the native Claude Code
  binary to `~/.local/bin/claude`.

  Ported from: src/commands/install.tsx

  The TS source renders a React component that drives a multi-phase
  installation state machine:

    checking → cleaning-npm → installing → setting-up → set-up → success
                                                                ↘ error

  This Elixir port replicates all phases as plain functions returning
  `{:ok, result}` or `{:error, reason}` tuples. The caller (REPL or CLI)
  is responsible for surfacing progress messages.
  """

  require Logger

  @install_path_unix "~/.local/bin/claude"
  @install_path_windows "~\\AppData\\Local\\Programs\\claude\\claude.exe"

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "install"
  def description, do: "Install or upgrade the native Claude Code binary"

  # ─────────────────────────────────────────────────────────────────────────────
  # Types
  # ─────────────────────────────────────────────────────────────────────────────

  @type install_state ::
          :checking
          | :cleaning_npm
          | {:installing, version :: String.t()}
          | :setting_up
          | {:set_up, messages :: [String.t()]}
          | {:success, version :: String.t(), setup_messages :: [String.t()]}
          | {:error, message :: String.t(), warnings :: [String.t()]}

  @type install_opts :: %{
          optional(:force) => boolean(),
          optional(:target) => String.t() | nil
        }

  # ─────────────────────────────────────────────────────────────────────────────
  # Main entry point
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Run the installation flow.

  `opts` may include:
  - `:force` — overwrite even if already up to date
  - `:target` — target version string ("latest", "stable", or "1.2.3")

  Emits progress via the optional `on_state/1` callback, which receives
  `install_state()` values.
  """
  @spec run(install_opts(), (install_state() -> any())) ::
          {:ok, String.t()} | {:error, String.t()}
  def run(opts \\ %{}, on_state \\ fn _ -> :ok end) do
    force = Map.get(opts, :force, false)
    target = Map.get(opts, :target, "latest")

    on_state.(:checking)

    with {:ok, current_version} <- check_current_installation(),
         {:ok, target_version} <- resolve_target_version(target),
         :ok <- maybe_clean_npm(current_version, on_state),
         {:ok, setup_messages} <- perform_install(target_version, force, on_state) do
      on_state.({:success, target_version, setup_messages})
      {:ok, "Successfully installed Claude Code #{target_version}"}
    else
      {:error, message} ->
        on_state.({:error, message, []})
        {:error, message}
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Phase: check
  # ─────────────────────────────────────────────────────────────────────────────

  defp check_current_installation do
    install_path = expand_install_path()

    case File.exists?(install_path) do
      true ->
        case System.cmd(install_path, ["--version"], stderr_to_stdout: true) do
          {output, 0} ->
            version = String.trim(output)
            Logger.debug("[Install] Current version: #{version}")
            {:ok, version}

          _ ->
            {:ok, nil}
        end

      false ->
        {:ok, nil}
    end
  rescue
    _ -> {:ok, nil}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Phase: resolve target version
  # ─────────────────────────────────────────────────────────────────────────────

  defp resolve_target_version(nil), do: resolve_target_version("latest")
  defp resolve_target_version("stable"), do: fetch_dist_tag("stable")
  defp resolve_target_version("latest"), do: fetch_dist_tag("latest")

  defp resolve_target_version(version) when is_binary(version) do
    # Specific version string — validate format loosely (semver-ish)
    if Regex.match?(~r/^\d+\.\d+\.\d+/, version) do
      {:ok, version}
    else
      {:error, "Invalid version format: #{version}. Use 'latest', 'stable', or '1.2.3'."}
    end
  end

  defp fetch_dist_tag(tag) do
    url = "https://registry.npmjs.org/@anthropic-ai/claude-code"

    case :httpc.request(:get, {String.to_charlist(url), []}, [{:timeout, 10_000}], []) do
      {:ok, {{_, 200, _}, _, body}} ->
        case Jason.decode(to_string(body)) do
          {:ok, %{"dist-tags" => tags}} ->
            case Map.get(tags, tag) do
              nil -> {:error, "Version tag '#{tag}' not found in npm registry"}
              version -> {:ok, version}
            end

          _ ->
            {:error, "Failed to parse npm registry response"}
        end

      _ ->
        {:error, "Failed to fetch version from npm registry"}
    end
  rescue
    e -> {:error, "Network error: #{Exception.message(e)}"}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Phase: clean npm
  # ─────────────────────────────────────────────────────────────────────────────

  # If there are existing npm global installations, clean them up to avoid
  # conflicts between the native binary and the npm-installed shim.
  defp maybe_clean_npm(current_version, on_state) do
    npm_installations = find_npm_installations()

    if npm_installations != [] do
      on_state.(:cleaning_npm)

      Enum.each(npm_installations, fn path ->
        Logger.info("[Install] Removing npm installation at #{path}")
        File.rm(path)
      end)
    end

    _ = current_version
    :ok
  end

  defp find_npm_installations do
    case System.cmd("which", ["-a", "claude"], stderr_to_stdout: true) do
      {output, 0} ->
        output
        |> String.split("\n", trim: true)
        |> Enum.filter(fn path ->
          String.contains?(path, "node_modules") or
            String.contains?(path, "npm") or
            String.contains?(path, "nvm")
        end)

      _ ->
        []
    end
  rescue
    _ -> []
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Phase: install
  # ─────────────────────────────────────────────────────────────────────────────

  defp perform_install(version, _force, on_state) do
    on_state.({:installing, version})

    install_dir = Path.dirname(expand_install_path())
    File.mkdir_p!(install_dir)

    case download_binary(version, expand_install_path()) do
      :ok ->
        on_state.(:setting_up)

        setup_messages = run_post_install_setup()
        on_state.({:set_up, setup_messages})

        {:ok, setup_messages}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp download_binary(version, dest_path) do
    platform = platform_string()
    arch = arch_string()
    filename = "claude-#{version}-#{platform}-#{arch}"
    download_url = "https://github.com/anthropics/claude-code/releases/download/v#{version}/#{filename}"

    Logger.info("[Install] Downloading #{download_url}")

    case System.cmd("curl", ["-fsSL", "-o", dest_path, download_url],
           stderr_to_stdout: false
         ) do
      {_, 0} ->
        File.chmod(dest_path, 0o755)
        :ok

      {output, code} ->
        {:error, "Download failed (exit #{code}): #{output}"}
    end
  rescue
    e -> {:error, "Download error: #{Exception.message(e)}"}
  end

  defp run_post_install_setup do
    messages = []

    install_path = expand_install_path()
    shell_config_path = find_shell_config()

    messages =
      if shell_config_path do
        bin_dir = Path.dirname(install_path)

        if add_to_path?(shell_config_path, bin_dir) do
          ["Added #{bin_dir} to PATH in #{shell_config_path}" | messages]
        else
          messages
        end
      else
        messages
      end

    Enum.reverse(messages)
  end

  defp find_shell_config do
    home = System.user_home!()

    candidates = [
      Path.join(home, ".zshrc"),
      Path.join(home, ".bashrc"),
      Path.join(home, ".bash_profile"),
      Path.join(home, ".profile")
    ]

    Enum.find(candidates, &File.exists?/1)
  end

  defp add_to_path?(config_path, bin_dir) do
    case File.read(config_path) do
      {:ok, content} ->
        if String.contains?(content, bin_dir) do
          false
        else
          export_line = "\nexport PATH=\"#{bin_dir}:$PATH\"\n"

          case File.write(config_path, content <> export_line) do
            :ok -> true
            _ -> false
          end
        end

      _ ->
        false
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Platform helpers
  # ─────────────────────────────────────────────────────────────────────────────

  defp expand_install_path do
    home = System.user_home!()

    case :os.type() do
      {:win32, _} ->
        Path.join([home, "AppData", "Local", "Programs", "claude", "claude.exe"])

      _ ->
        Path.join([home, ".local", "bin", "claude"])
    end
  end

  @doc "Human-readable installation path (tilde-prefixed)."
  def installation_path_display do
    case :os.type() do
      {:win32, _} -> @install_path_windows
      _ -> @install_path_unix
    end
  end

  defp platform_string do
    case :os.type() do
      {:unix, :darwin} -> "darwin"
      {:unix, :linux} -> "linux"
      {:win32, _} -> "win32"
      _ -> "linux"
    end
  end

  defp arch_string do
    case :erlang.system_info(:system_architecture) do
      arch when is_list(arch) ->
        arch_str = to_string(arch)

        cond do
          String.contains?(arch_str, "aarch64") or String.contains?(arch_str, "arm64") ->
            "arm64"

          String.contains?(arch_str, "x86_64") or String.contains?(arch_str, "amd64") ->
            "x64"

          true ->
            "x64"
        end

      _ ->
        "x64"
    end
  end
end
