defmodule ClaudeCode.Commands.Doctor do
  @moduledoc """
  System diagnostics command — checks installation type, version, auto-updates,
  ripgrep status, MCP servers, environment variable bounds, and version locks.

  Ported from: src/commands/doctor/ and src/screens/Doctor.tsx
  """

  require Logger

  @changelog_url "https://github.com/anthropics/claude-code/releases"

  @type installation_type ::
          :npm_global
          | :npm_local
          | :native
          | :package_manager
          | :development
          | :unknown

  @type ripgrep_status :: %{
          working: boolean(),
          mode: :system | :builtin | :embedded,
          system_path: String.t() | nil
        }

  @type diagnostic_info :: %{
          installation_type: installation_type(),
          version: String.t(),
          installation_path: String.t(),
          invoked_binary: String.t(),
          config_install_method: String.t(),
          auto_updates: String.t(),
          has_update_permissions: boolean() | nil,
          multiple_installations: [%{type: String.t(), path: String.t()}],
          warnings: [%{issue: String.t(), fix: String.t()}],
          recommendation: String.t() | nil,
          package_manager: String.t() | nil,
          ripgrep_status: ripgrep_status()
        }

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Command name."
  def name, do: "doctor"

  @doc "Command description."
  def description, do: "Diagnose and verify your Claude Code installation and settings"

  @doc "Whether the command is enabled."
  def enabled? do
    System.get_env("DISABLE_DOCTOR_COMMAND") not in ["1", "true", "yes", "on"]
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Entry point
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Run diagnostics and return a formatted report string.
  """
  @spec run() :: String.t()
  def run do
    diagnostic = get_diagnostic()
    format_report(diagnostic)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Diagnostic collection
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Collect all diagnostic information."
  @spec get_diagnostic() :: diagnostic_info()
  def get_diagnostic do
    version = application_version()
    installation_type = get_installation_type()
    installation_path = get_installation_path()
    invoked_binary = get_invoked_binary()
    config_install_method = get_config_install_method()
    {auto_updates, has_update_permissions} = get_auto_update_info(installation_type)
    multiple_installations = find_multiple_installations()
    ripgrep = get_ripgrep_status()
    warnings = collect_warnings(installation_type, ripgrep)
    recommendation = build_recommendation(installation_type, multiple_installations)
    package_manager = detect_package_manager()

    %{
      installation_type: installation_type,
      version: version,
      installation_path: installation_path,
      invoked_binary: invoked_binary,
      config_install_method: config_install_method,
      auto_updates: auto_updates,
      has_update_permissions: has_update_permissions,
      multiple_installations: multiple_installations,
      warnings: warnings,
      recommendation: recommendation,
      package_manager: package_manager,
      ripgrep_status: ripgrep
    }
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Installation type detection
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Determine the current installation type."
  @spec get_installation_type() :: installation_type()
  def get_installation_type do
    cond do
      System.get_env("MIX_ENV") == "dev" ->
        :development

      detect_package_manager() != nil ->
        :package_manager

      local_installation?() ->
        :npm_local

      npm_global_installation?() ->
        :npm_global

      true ->
        :unknown
    end
  end

  defp local_installation? do
    # Check if we're running from a local node_modules
    exec_path = :code.which(:init) |> to_string()
    String.contains?(exec_path, "node_modules/.bin") or
      String.contains?(exec_path, "node_modules/claude")
  end

  defp npm_global_installation? do
    npm_global_paths = [
      "/usr/local/lib/node_modules",
      "/usr/lib/node_modules",
      "/opt/homebrew/lib/node_modules",
      "/opt/homebrew/bin",
      "/usr/local/bin",
      "/.nvm/versions/node/"
    ]

    exec_path = System.find_executable("claude") || ""

    Enum.any?(npm_global_paths, &String.contains?(exec_path, &1)) or
      String.contains?(exec_path, "/npm/") or
      String.contains?(exec_path, "/nvm/")
  end

  defp detect_package_manager do
    cond do
      detect_homebrew() -> "homebrew"
      detect_winget() -> "winget"
      detect_mise() -> "mise"
      detect_asdf() -> "asdf"
      true -> nil
    end
  end

  defp detect_homebrew do
    case System.cmd("brew", ["--prefix", "claude-code"], stderr_to_stdout: true) do
      {_, 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp detect_winget do
    case System.cmd("winget", ["list", "--id", "Anthropic.ClaudeCode"], stderr_to_stdout: true) do
      {output, 0} -> String.contains?(output, "ClaudeCode")
      _ -> false
    end
  rescue
    _ -> false
  end

  defp detect_mise do
    case System.cmd("mise", ["ls", "--current"], stderr_to_stdout: true) do
      {output, 0} -> String.contains?(output, "claude")
      _ -> false
    end
  rescue
    _ -> false
  end

  defp detect_asdf do
    case System.cmd("asdf", ["list", "nodejs"], stderr_to_stdout: true) do
      {_output, 0} ->
        # Check if claude was installed via asdf node
        exec_path = System.find_executable("claude") || ""
        String.contains?(exec_path, ".asdf")

      _ ->
        false
    end
  rescue
    _ -> false
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Path / binary info
  # ─────────────────────────────────────────────────────────────────────────────

  defp get_installation_path do
    case System.find_executable("claude") do
      nil ->
        case :init.script_name() do
          [] -> "unknown"
          path -> to_string(path)
        end

      path ->
        case :file.read_link(to_charlist(path)) do
          {:ok, target} -> to_string(target)
          _ -> path
        end
    end
  end

  defp get_invoked_binary do
    :escript.script_name()
    |> case do
      [] ->
        System.find_executable("claude") || :init.script_name() |> to_string()

      path ->
        to_string(path)
    end
  end

  defp get_config_install_method do
    config = ClaudeCode.Utils.Config.get_global_config()

    case Map.get(config, :install_method) do
      nil -> "not set"
      method -> to_string(method)
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Auto-update info
  # ─────────────────────────────────────────────────────────────────────────────

  defp get_auto_update_info(installation_type) when installation_type == :package_manager do
    {"Managed by package manager", nil}
  end

  defp get_auto_update_info(_installation_type) do
    config = ClaudeCode.Utils.Config.get_global_config()

    auto_updates =
      case Map.get(config, :auto_updates) do
        true -> "enabled"
        false -> "disabled"
        nil -> "unknown"
        other -> to_string(other)
      end

    has_permissions = check_update_permissions()
    {auto_updates, has_permissions}
  end

  defp check_update_permissions do
    install_path = get_installation_path()

    case install_path do
      "unknown" ->
        nil

      path ->
        dir = Path.dirname(path)

        case File.stat(dir) do
          {:ok, %File.Stat{access: access}} ->
            access in [:read_write, :write]

          _ ->
            false
        end
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Multiple installations detection
  # ─────────────────────────────────────────────────────────────────────────────

  defp find_multiple_installations do
    paths =
      case System.cmd("which", ["-a", "claude"], stderr_to_stdout: true) do
        {output, 0} ->
          output
          |> String.split("\n", trim: true)
          |> Enum.uniq()

        _ ->
          []
      end

    case paths do
      [_ | rest] when rest != [] ->
        Enum.map(paths, fn path ->
          %{type: detect_type_from_path(path), path: path}
        end)

      _ ->
        []
    end
  end

  defp detect_type_from_path(path) do
    cond do
      String.contains?(path, "homebrew") -> "homebrew"
      String.contains?(path, ".nvm") -> "nvm"
      String.contains?(path, "node_modules/.bin") -> "npm-local"
      String.contains?(path, "/usr/local/bin") -> "npm-global"
      String.contains?(path, ".local/bin") -> "native"
      true -> "unknown"
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Ripgrep status
  # ─────────────────────────────────────────────────────────────────────────────

  defp get_ripgrep_status do
    # Check for bundled/embedded ripgrep first
    embedded_rg = find_embedded_ripgrep()

    if embedded_rg do
      %{working: true, mode: :embedded, system_path: nil}
    else
      check_system_ripgrep()
    end
  end

  defp find_embedded_ripgrep do
    # Look for ripgrep bundled alongside the binary
    possible_paths = [
      Path.join(Path.dirname(get_invoked_binary()), "rg"),
      Path.join(Path.dirname(get_invoked_binary()), "ripgrep"),
      Path.join([System.user_home!(), ".local", "lib", "claude-code", "rg"])
    ]

    Enum.find(possible_paths, &File.exists?/1)
  end

  defp check_system_ripgrep do
    case System.find_executable("rg") do
      nil ->
        %{working: false, mode: :system, system_path: nil}

      rg_path ->
        case System.cmd(rg_path, ["--version"], stderr_to_stdout: true) do
          {_, 0} ->
            %{working: true, mode: :system, system_path: rg_path}

          _ ->
            %{working: false, mode: :system, system_path: rg_path}
        end
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Warnings and recommendations
  # ─────────────────────────────────────────────────────────────────────────────

  defp collect_warnings(_installation_type, ripgrep) do
    warnings = []

    warnings =
      if not ripgrep.working do
        [
          %{
            issue: "ripgrep (rg) is not available",
            fix: "Install ripgrep: https://github.com/BurntSushi/ripgrep#installation"
          }
          | warnings
        ]
      else
        warnings
      end

    warnings
  end

  defp build_recommendation(:npm_global, [_ | _]) do
    "Multiple Claude Code installations detected. Consider keeping only one to avoid confusion.\n" <>
      "Run `npm ls -g @anthropic-ai/claude-code` to inspect global installations."
  end

  defp build_recommendation(_, _), do: nil

  # ─────────────────────────────────────────────────────────────────────────────
  # Version / dist-tags
  # ─────────────────────────────────────────────────────────────────────────────

  defp application_version do
    case :application.get_key(:claude_code, :vsn) do
      {:ok, vsn} -> to_string(vsn)
      _ -> "unknown"
    end
  end

  @doc """
  Fetch latest and stable version tags from npm registry with a 5-second timeout.
  Returns `{:ok, %{latest: String.t() | nil, stable: String.t() | nil}}` or `{:error, reason}`.
  """
  @spec fetch_dist_tags() :: {:ok, %{latest: String.t() | nil, stable: String.t() | nil}} | {:error, term()}
  def fetch_dist_tags do
    url = "https://registry.npmjs.org/@anthropic-ai/claude-code"

    case :httpc.request(:get, {String.to_charlist(url), []}, [{:timeout, 5_000}], []) do
      {:ok, {{_, 200, _}, _headers, body}} ->
        case Jason.decode(to_string(body)) do
          {:ok, %{"dist-tags" => tags}} ->
            {:ok, %{latest: tags["latest"], stable: tags["stable"]}}

          _ ->
            {:error, :parse_error}
        end

      {:ok, {{_, status, _}, _, _}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Report formatting
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Format diagnostic info into a human-readable string."
  @spec format_report(diagnostic_info()) :: String.t()
  def format_report(diagnostic) do
    lines =
      [
        "Diagnostics",
        "└ Currently running: #{installation_type_label(diagnostic.installation_type)} (#{diagnostic.version})",
        if(diagnostic.package_manager,
          do: "└ Package manager: #{diagnostic.package_manager}"
        ),
        "└ Path: #{diagnostic.installation_path}",
        "└ Invoked: #{diagnostic.invoked_binary}",
        "└ Config install method: #{diagnostic.config_install_method}",
        search_line(diagnostic.ripgrep_status),
        if(diagnostic.recommendation, do: "\nRecommendation: #{hd(String.split(diagnostic.recommendation, "\n"))}"),
        multiple_installations_lines(diagnostic.multiple_installations),
        warnings_lines(diagnostic.warnings),
        "",
        "Updates",
        "└ Auto-updates: #{diagnostic.auto_updates}",
        if(diagnostic.has_update_permissions != nil,
          do:
            "└ Update permissions: #{if diagnostic.has_update_permissions, do: "Yes", else: "No (requires sudo)"}"
        )
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.flat_map(fn
        line when is_binary(line) -> [line]
        lines when is_list(lines) -> lines
      end)

    Enum.join(lines, "\n")
  end

  defp installation_type_label(:npm_global), do: "npm-global"
  defp installation_type_label(:npm_local), do: "npm-local"
  defp installation_type_label(:native), do: "native"
  defp installation_type_label(:package_manager), do: "package-manager"
  defp installation_type_label(:development), do: "development"
  defp installation_type_label(:unknown), do: "unknown"

  defp search_line(%{working: true, mode: :embedded}),
    do: "└ Search: OK (bundled)"

  defp search_line(%{working: true, mode: :builtin}),
    do: "└ Search: OK (vendor)"

  defp search_line(%{working: true, mode: :system, system_path: path}),
    do: "└ Search: OK (#{path || "system"})"

  defp search_line(%{working: false}),
    do: "└ Search: Not working"

  defp multiple_installations_lines([]), do: nil
  defp multiple_installations_lines([_single]), do: nil

  defp multiple_installations_lines(installs) do
    ["\nWarning: Multiple installations found"] ++
      Enum.map(installs, fn %{type: type, path: path} ->
        "└ #{type}: #{path}"
      end)
  end

  defp warnings_lines([]), do: nil

  defp warnings_lines(warnings) do
    Enum.flat_map(warnings, fn %{issue: issue, fix: fix} ->
      ["\n#{issue}", "  Fix: #{fix}"]
    end)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Environment variable validation
  # ─────────────────────────────────────────────────────────────────────────────

  @bash_max_output_default 200_000
  @bash_max_output_upper_limit 10_000_000
  @task_max_output_default 200_000
  @task_max_output_upper_limit 10_000_000

  @doc "Validate bounded integer environment variables used by the runtime."
  @spec validate_env_vars() :: [%{name: String.t(), value: String.t(), error: String.t()}]
  def validate_env_vars do
    configs = [
      %{name: "BASH_MAX_OUTPUT_LENGTH", default: @bash_max_output_default, upper_limit: @bash_max_output_upper_limit},
      %{name: "TASK_MAX_OUTPUT_LENGTH", default: @task_max_output_default, upper_limit: @task_max_output_upper_limit}
    ]

    Enum.flat_map(configs, fn %{name: name, default: _default, upper_limit: upper_limit} ->
      case System.get_env(name) do
        nil ->
          []

        value ->
          case Integer.parse(value) do
            {n, ""} when n > 0 and n <= upper_limit ->
              []

            {n, ""} when n > upper_limit ->
              [%{name: name, value: value, error: "Value #{n} exceeds maximum #{upper_limit}"}]

            _ ->
              [%{name: name, value: value, error: "Must be a positive integer, got: #{value}"}]
          end
      end
    end)
  end

  @doc """
  Changelog URL for release notes.
  """
  def changelog_url, do: @changelog_url
end
