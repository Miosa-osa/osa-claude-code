defmodule ClaudeCode.Utils.AutoUpdater do
  @moduledoc """
  Auto-update system: check for new versions and install them.

  Ported from: src/utils/autoUpdater.ts

  ## Overview

  Checks the GCS distribution bucket for a newer version of the package and
  installs it if found. The update is applied via the system package manager
  (`npm`, `pip`, or a direct binary replacement depending on the install method).

  ## Version Comparison

  Versions use SemVer with optional build-metadata suffix (`X.X.X+SHA`).
  For update detection the full version string is compared (including SHA) so
  any new build is offered. For minimum-version enforcement the build metadata
  is ignored (SemVer spec §10).

  ## Max-Version Kill Switch

  A server-side flag can set a maximum allowed version to pause auto-updates
  during incidents. When the running version exceeds the max the user sees a
  warning banner but updates are not installed.

  ## Release Channels

    * `:stable` — standard release track
    * `:beta`   — pre-release track
    * `:canary` — daily dev builds (internal only)
  """

  require Logger

  @gcs_bucket_url "https://storage.googleapis.com/claude-code-dist-86c565f3-f756-42ad-8dfa-d59b1c096819/claude-code-releases"
  @version_manifest_path "latest.json"
  @update_check_timeout_ms 10_000
  @default_channel :stable

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type release_channel :: :stable | :beta | :canary

  @type install_status ::
          :success
          | :no_permissions
          | :install_failed
          | :in_progress
          | :up_to_date
          | :max_version_exceeded

  @type auto_updater_result :: %{
          version: String.t() | nil,
          status: install_status(),
          notifications: [String.t()]
        }

  @type version_manifest :: %{
          version: String.t(),
          sha: String.t() | nil,
          download_url: String.t(),
          checksum: String.t() | nil,
          min_node_version: String.t() | nil
        }

  @type max_version_config :: %{
          external: String.t() | nil,
          ant: String.t() | nil,
          external_message: String.t() | nil,
          ant_message: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Return the current installed version string.

  Reads from the mix.exs / package metadata. Returns `"0.0.0"` if unknown.
  """
  @spec current_version() :: String.t()
  def current_version do
    case :application.get_key(:claude_code, :vsn) do
      {:ok, vsn} -> to_string(vsn)
      _ -> System.get_env("CLAUDE_CODE_VERSION") || "0.0.0"
    end
  end

  @doc """
  Check whether a newer version is available.

  Makes a network request to the GCS distribution bucket. Returns
  `{:ok, manifest}` when an update is available, `{:ok, :up_to_date}` when
  already on the latest version, or `{:error, reason}` on failure.
  """
  @spec check_for_update(release_channel()) ::
          {:ok, version_manifest()} | {:ok, :up_to_date} | {:error, term()}
  def check_for_update(channel \\ @default_channel) do
    url = manifest_url(channel)

    case fetch_json(url) do
      {:ok, manifest_data} ->
        latest_version = Map.get(manifest_data, "version")
        current = current_version()

        if latest_version && version_newer?(latest_version, current) do
          manifest = %{
            version: latest_version,
            sha: Map.get(manifest_data, "sha"),
            download_url: Map.get(manifest_data, "download_url", ""),
            checksum: Map.get(manifest_data, "checksum"),
            min_node_version: Map.get(manifest_data, "min_node_version")
          }

          {:ok, manifest}
        else
          {:ok, :up_to_date}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Perform a full update check and install.

  Returns an `auto_updater_result()` map with status and optional
  notifications (e.g. max-version warnings).
  """
  @spec perform_update(keyword()) :: {:ok, auto_updater_result()} | {:error, term()}
  def perform_update(opts \\ []) do
    channel = Keyword.get(opts, :channel, @default_channel)

    notifications = []

    # Check max version kill switch
    case check_max_version() do
      {:ok, :exceeded, message} ->
        result = %{
          version: nil,
          status: :max_version_exceeded,
          notifications: [message | notifications]
        }

        {:ok, result}

      _ ->
        case check_for_update(channel) do
          {:ok, :up_to_date} ->
            {:ok, %{version: current_version(), status: :up_to_date, notifications: notifications}}

          {:ok, manifest} ->
            case install_update(manifest) do
              {:ok, installed_version} ->
                {:ok,
                 %{
                   version: installed_version,
                   status: :success,
                   notifications: notifications
                 }}

              {:error, :no_permissions} ->
                {:ok, %{version: nil, status: :no_permissions, notifications: notifications}}

              {:error, _reason} ->
                {:ok, %{version: nil, status: :install_failed, notifications: notifications}}
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc """
  Assert that the current version meets the minimum required version.

  Returns `:ok` or `{:error, {:version_too_old, current, minimum}}`.
  Does NOT terminate the process (unlike the TS source); callers decide
  how to handle the error.
  """
  @spec assert_min_version(String.t()) ::
          :ok | {:error, {:version_too_old, String.t(), String.t()}}
  def assert_min_version(min_version) when is_binary(min_version) do
    current = current_version()

    if version_meets_minimum?(current, min_version) do
      :ok
    else
      {:error, {:version_too_old, current, min_version}}
    end
  end

  @doc """
  Check whether the current version exceeds the configured maximum.

  Returns `{:ok, :ok}`, `{:ok, :exceeded, message}`, or `{:error, reason}`.
  """
  @spec check_max_version() ::
          {:ok, :ok} | {:ok, :exceeded, String.t()} | {:error, term()}
  def check_max_version do
    # No remote config in Elixir port; always OK unless overridden by env
    case System.get_env("CLAUDE_CODE_MAX_VERSION") do
      nil ->
        {:ok, :ok}

      max ->
        current = current_version()

        if version_newer?(current, max) do
          message =
            System.get_env("CLAUDE_CODE_MAX_VERSION_MESSAGE") ||
              "Your version (#{current}) exceeds the maximum allowed version (#{max}). Please downgrade."

          {:ok, :exceeded, message}
        else
          {:ok, :ok}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec manifest_url(release_channel()) :: String.t()
  defp manifest_url(:stable), do: "#{@gcs_bucket_url}/#{@version_manifest_path}"
  defp manifest_url(:beta), do: "#{@gcs_bucket_url}/beta/#{@version_manifest_path}"
  defp manifest_url(:canary), do: "#{@gcs_bucket_url}/canary/#{@version_manifest_path}"

  @spec fetch_json(String.t()) :: {:ok, map()} | {:error, term()}
  defp fetch_json(url) do
    case System.find_executable("curl") do
      nil ->
        {:error, :curl_not_found}

      curl ->
        case System.cmd(
               curl,
               ["-s", "-f", "--max-time", to_string(div(@update_check_timeout_ms, 1000)), url],
               stderr_to_stdout: false
             ) do
          {output, 0} ->
            Jason.decode(output)

          {_err, _code} ->
            {:error, :fetch_failed}
        end
    end
  rescue
    e -> {:error, {:fetch_error, Exception.message(e)}}
  end

  @spec install_update(version_manifest()) ::
          {:ok, String.t()} | {:error, term()}
  defp install_update(manifest) do
    # Detect install method from environment
    case detect_install_method() do
      :npm ->
        install_via_npm(manifest)

      :pip ->
        install_via_pip(manifest)

      :binary ->
        install_binary(manifest)

      :unknown ->
        Logger.warning("[AutoUpdater] Cannot determine install method; skipping update")
        {:error, :unknown_install_method}
    end
  end

  @spec detect_install_method() :: :npm | :pip | :binary | :unknown
  defp detect_install_method do
    cond do
      System.get_env("CLAUDE_INSTALL_METHOD") == "npm" -> :npm
      System.get_env("CLAUDE_INSTALL_METHOD") == "pip" -> :pip
      System.find_executable("npm") != nil -> :npm
      true -> :unknown
    end
  end

  @spec install_via_npm(version_manifest()) ::
          {:ok, String.t()} | {:error, term()}
  defp install_via_npm(manifest) do
    package = "@anthropic-ai/claude-code@#{manifest.version}"

    case System.cmd("npm", ["install", "-g", package], stderr_to_stdout: true) do
      {_output, 0} ->
        Logger.info("[AutoUpdater] Updated to #{manifest.version} via npm")
        {:ok, manifest.version}

      {err, code} ->
        if String.contains?(err, "EACCES") or String.contains?(err, "permission denied") do
          {:error, :no_permissions}
        else
          {:error, {:npm_install_failed, code, String.slice(err, 0, 500)}}
        end
    end
  rescue
    e -> {:error, {:npm_failed, Exception.message(e)}}
  end

  @spec install_via_pip(version_manifest()) ::
          {:ok, String.t()} | {:error, term()}
  defp install_via_pip(manifest) do
    package = "claude-code==#{manifest.version}"

    case System.cmd("pip", ["install", "--upgrade", package], stderr_to_stdout: true) do
      {_output, 0} ->
        {:ok, manifest.version}

      {_err, _code} ->
        {:error, :pip_install_failed}
    end
  rescue
    e -> {:error, {:pip_failed, Exception.message(e)}}
  end

  @spec install_binary(version_manifest()) ::
          {:ok, String.t()} | {:error, term()}
  defp install_binary(%{download_url: url, version: version}) when is_binary(url) do
    tmp_path = Path.join(System.tmp_dir!(), "claude-code-#{version}")
    current_exe = System.find_executable("claude") || "claude"

    with {_, 0} <- System.cmd("curl", ["-s", "-f", "-o", tmp_path, url], stderr_to_stdout: true),
         :ok <- File.chmod(tmp_path, 0o755),
         {:ok, _} <- File.copy(tmp_path, current_exe),
         :ok <- File.rm(tmp_path) do
      {:ok, version}
    else
      _ -> {:error, :binary_install_failed}
    end
  end

  defp install_binary(_), do: {:error, :no_download_url}

  @doc """
  Compare two SemVer strings.

  Returns `true` when `candidate` is strictly newer than `current`.
  Build metadata (+SHA) is significant for exact equality checks.
  """
  @spec version_newer?(String.t(), String.t()) :: boolean()
  def version_newer?(candidate, current) when is_binary(candidate) and is_binary(current) do
    # If they differ at all (including SHA), candidate may be newer
    if candidate == current do
      false
    else
      compare_semver(candidate, current) == :gt
    end
  end

  @doc """
  Check that `version` satisfies `min_version` (ignoring build metadata).
  """
  @spec version_meets_minimum?(String.t(), String.t()) :: boolean()
  def version_meets_minimum?(version, min_version) do
    # Strip build metadata before comparison
    v = strip_build_metadata(version)
    min = strip_build_metadata(min_version)
    compare_semver(v, min) != :lt
  end

  # ---------------------------------------------------------------------------
  # SemVer comparison (no external dep)
  # ---------------------------------------------------------------------------

  @spec compare_semver(String.t(), String.t()) :: :lt | :eq | :gt
  defp compare_semver(a, b) do
    parse_semver(a) |> compare_parts(parse_semver(b))
  end

  @spec parse_semver(String.t()) :: {integer(), integer(), integer()}
  defp parse_semver(version) do
    # Strip pre-release and build metadata
    clean = version |> strip_build_metadata() |> String.split("-") |> hd()

    case String.split(clean, ".") do
      [major, minor, patch | _] ->
        {
          String.to_integer(major),
          String.to_integer(minor),
          String.to_integer(patch)
        }

      [major, minor] ->
        {String.to_integer(major), String.to_integer(minor), 0}

      [major] ->
        {String.to_integer(major), 0, 0}

      _ ->
        {0, 0, 0}
    end
  rescue
    _ -> {0, 0, 0}
  end

  @spec compare_parts(
          {integer(), integer(), integer()},
          {integer(), integer(), integer()}
        ) :: :lt | :eq | :gt
  defp compare_parts({ma, mi, pa}, {mb, mi2, pb}) do
    cond do
      ma > mb -> :gt
      ma < mb -> :lt
      mi > mi2 -> :gt
      mi < mi2 -> :lt
      pa > pb -> :gt
      pa < pb -> :lt
      true -> :eq
    end
  end

  @spec strip_build_metadata(String.t()) :: String.t()
  defp strip_build_metadata(version) do
    version |> String.split("+") |> hd()
  end
end
