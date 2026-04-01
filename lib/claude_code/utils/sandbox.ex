defmodule ClaudeCode.Utils.Sandbox do
  @moduledoc """
  Sandbox adapter: Docker sandbox mode and host (no-sandbox) mode.

  Ported from: src/utils/sandbox/sandbox-adapter.ts

  ## Overview

  Claude Code can run tool invocations inside an isolated sandbox to prevent
  unintended filesystem, network, or process access. Two modes are supported:

    * `:docker` — tool commands are wrapped in `docker exec` calls against a
      pre-started container. Read/write restrictions are enforced by the Docker
      container's mount configuration.
    * `:host` — no sandbox; commands run directly on the host. All permission
      checking is policy-only (settings-file rules).

  ## Configuration

  Sandbox mode is configured via `settings.json`:

      {
        "sandbox": {
          "mode": "docker",         // "docker" | "host"
          "container_id": "...",    // required for docker mode
          "allowed_paths": [...],   // paths the sandbox can read/write
          "network_allowed": false  // whether network access is permitted
        }
      }

  Or via environment variable `CLAUDE_CODE_SANDBOX_MODE=docker|host`.

  ## Path Resolution

  Claude Code settings files use special path prefixes:
    * `//path` → absolute from filesystem root (`/path`)
    * `/path`  → relative to the settings file's directory
    * `~/path` → expanded with the user's home directory
    * `./path` → relative to the current working directory

  `resolve_path_pattern/2` handles this translation.
  """

  require Logger

  @docker_exec_timeout_ms 30_000

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type mode :: :docker | :host

  @type sandbox_config :: %{
          mode: mode(),
          container_id: String.t() | nil,
          allowed_read_paths: [String.t()],
          allowed_write_paths: [String.t()],
          network_allowed: boolean(),
          ignore_violations: boolean()
        }

  @type run_result :: %{
          exit_code: integer(),
          stdout: String.t(),
          stderr: String.t(),
          timed_out: boolean()
        }

  # ---------------------------------------------------------------------------
  # Configuration
  # ---------------------------------------------------------------------------

  @doc """
  Load the sandbox configuration from settings and environment.

  Environment variable `CLAUDE_CODE_SANDBOX_MODE` overrides the settings file.
  Returns a `sandbox_config()` map.
  """
  @spec load_config(map()) :: sandbox_config()
  def load_config(settings \\ %{}) do
    env_mode =
      case System.get_env("CLAUDE_CODE_SANDBOX_MODE") do
        "docker" -> :docker
        "host" -> :host
        _ -> nil
      end

    settings_mode =
      case get_in(settings, ["sandbox", "mode"]) do
        "docker" -> :docker
        "host" -> :host
        _ -> nil
      end

    mode = env_mode || settings_mode || :host

    sandbox_settings = Map.get(settings, "sandbox", %{})

    %{
      mode: mode,
      container_id:
        System.get_env("CLAUDE_CODE_SANDBOX_CONTAINER_ID") ||
          Map.get(sandbox_settings, "container_id"),
      allowed_read_paths:
        Map.get(sandbox_settings, "allowed_read_paths", []) |> normalize_paths(),
      allowed_write_paths:
        Map.get(sandbox_settings, "allowed_write_paths", []) |> normalize_paths(),
      network_allowed: Map.get(sandbox_settings, "network_allowed", false),
      ignore_violations: Map.get(sandbox_settings, "ignore_violations", false)
    }
  end

  @doc """
  Return whether sandbox mode is active.
  """
  @spec sandbox_active?(sandbox_config()) :: boolean()
  def sandbox_active?(%{mode: :docker}), do: true
  def sandbox_active?(_), do: false

  # ---------------------------------------------------------------------------
  # Command execution
  # ---------------------------------------------------------------------------

  @doc """
  Run a shell command, optionally inside the sandbox.

  In `:host` mode this is equivalent to a direct `System.cmd/3`.
  In `:docker` mode the command is prefixed with `docker exec <container_id>`.

  Returns `{:ok, run_result()}` or `{:error, term()}`.
  """
  @spec run_command(
          sandbox_config(),
          String.t(),
          [String.t()],
          keyword()
        ) :: {:ok, run_result()} | {:error, term()}
  def run_command(config, executable, args, opts \\ []) do
    cwd = Keyword.get(opts, :cwd, ".")
    timeout = Keyword.get(opts, :timeout, @docker_exec_timeout_ms)
    env = Keyword.get(opts, :env, [])

    case config.mode do
      :host ->
        run_host(executable, args, cwd, timeout, env)

      :docker ->
        run_docker(config, executable, args, cwd, timeout, env)
    end
  end

  @doc """
  Check whether a filesystem access for `path` would be allowed by the sandbox
  configuration.

  `access_type` is either `:read` or `:write`.
  """
  @spec access_allowed?(sandbox_config(), String.t(), :read | :write) :: boolean()
  def access_allowed?(%{mode: :host}, _path, _access_type), do: true

  def access_allowed?(%{ignore_violations: true}, _path, _access_type), do: true

  def access_allowed?(config, path, access_type) do
    expanded = Path.expand(path)
    allowed_list = if access_type == :read, do: config.allowed_read_paths, else: config.allowed_write_paths

    Enum.any?(allowed_list, fn allowed ->
      String.starts_with?(expanded, allowed) or expanded == allowed
    end)
  end

  # ---------------------------------------------------------------------------
  # Path resolution
  # ---------------------------------------------------------------------------

  @doc """
  Resolve a Claude Code path pattern to an absolute path.

  Handles the `//`, `/`, `~/`, and relative conventions used in settings files.
  `settings_dir` is the directory containing the settings file where the pattern
  was defined (needed to resolve `/`-relative patterns).
  """
  @spec resolve_path_pattern(String.t(), String.t()) :: String.t()
  def resolve_path_pattern(pattern, settings_dir) when is_binary(pattern) do
    cond do
      # `//path` → absolute from root
      String.starts_with?(pattern, "//") ->
        "/" <> String.slice(pattern, 2, byte_size(pattern))

      # `/path` → relative to settings directory
      String.starts_with?(pattern, "/") ->
        Path.join(settings_dir, String.slice(pattern, 1, byte_size(pattern)))

      # `~/path` → home-relative
      String.starts_with?(pattern, "~/") ->
        Path.expand(pattern)

      # Already absolute
      Path.type(pattern) == :absolute ->
        pattern

      # Relative → relative to cwd
      true ->
        Path.expand(pattern)
    end
  end

  # ---------------------------------------------------------------------------
  # Docker helpers
  # ---------------------------------------------------------------------------

  @doc """
  Check whether a Docker container with `container_id` is running.
  """
  @spec container_running?(String.t()) :: boolean()
  def container_running?(container_id) when is_binary(container_id) do
    case System.cmd(
           "docker",
           ["inspect", "--format", "{{.State.Running}}", container_id],
           stderr_to_stdout: true
         ) do
      {"true\n", 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  @doc """
  Start a Docker container for sandbox mode.

  Returns `{:ok, container_id}` on success.
  """
  @spec start_container(String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def start_container(image, opts \\ []) do
    mounts = Keyword.get(opts, :mounts, [])
    network = if Keyword.get(opts, :network, false), do: ["--network", "bridge"], else: ["--network", "none"]

    mount_args = Enum.flat_map(mounts, fn {src, dst} -> ["-v", "#{src}:#{dst}"] end)

    args = ["run", "--rm", "-d"] ++ network ++ mount_args ++ [image]

    case System.cmd("docker", args, stderr_to_stdout: false) do
      {container_id, 0} -> {:ok, String.trim(container_id)}
      {err, code} -> {:error, {:docker_run_failed, code, String.trim(err)}}
    end
  rescue
    e -> {:error, {:docker_unavailable, Exception.message(e)}}
  end

  @doc """
  Stop and remove a Docker container.
  """
  @spec stop_container(String.t()) :: :ok
  def stop_container(container_id) when is_binary(container_id) do
    System.cmd("docker", ["rm", "-f", container_id], stderr_to_stdout: true)
    :ok
  rescue
    _ -> :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec run_host(String.t(), [String.t()], String.t(), non_neg_integer(), [tuple()]) ::
          {:ok, run_result()} | {:error, term()}
  defp run_host(executable, args, cwd, timeout, env) do
    port_opts = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      {:cd, cwd},
      {:env, env},
      {:args, args}
    ]

    exe = System.find_executable(executable) || executable

    try do
      port = Port.open({:spawn_executable, exe}, port_opts)
      {output, exit_code, timed_out} = collect_output(port, timeout)

      {:ok,
       %{
         exit_code: exit_code,
         stdout: output,
         stderr: "",
         timed_out: timed_out
       }}
    rescue
      e -> {:error, {:spawn_failed, Exception.message(e)}}
    end
  end

  @spec run_docker(
          sandbox_config(),
          String.t(),
          [String.t()],
          String.t(),
          non_neg_integer(),
          [tuple()]
        ) :: {:ok, run_result()} | {:error, term()}
  defp run_docker(%{container_id: nil}, _exe, _args, _cwd, _timeout, _env) do
    {:error, :no_container_id}
  end

  defp run_docker(config, executable, args, cwd, timeout, _env) do
    docker_args = ["exec", "-w", cwd, config.container_id, executable] ++ args

    run_host("docker", docker_args, ".", timeout, [])
  end

  @spec collect_output(port(), non_neg_integer()) ::
          {String.t(), integer(), boolean()}
  defp collect_output(port, timeout) do
    collect_output(port, timeout, [])
  end

  defp collect_output(port, timeout, acc) do
    receive do
      {^port, {:data, data}} ->
        collect_output(port, timeout, [data | acc])

      {^port, {:exit_status, code}} ->
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), code, false}
    after
      timeout ->
        Port.close(port)
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), -1, true}
    end
  end

  @spec normalize_paths([String.t()]) :: [String.t()]
  defp normalize_paths(paths) when is_list(paths) do
    Enum.map(paths, &Path.expand/1)
  end

  defp normalize_paths(_), do: []
end
