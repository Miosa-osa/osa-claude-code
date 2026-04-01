defmodule ClaudeCode.Utils.Plugins.PluginLoader do
  @moduledoc """
  Plugin loader — discovers, fetches, validates, and loads Claude Code plugins.

  Mirrors `plugins/pluginLoader.ts`.

  Handles all plugin source types:
  - Local relative path (`"./path"`)
  - npm package
  - GitHub repository (`owner/repo`)
  - Generic git URL (https/ssh)
  - git-subdir (sparse checkout of a monorepo subdirectory)

  Cache layout:
  ```
  ~/.claude/plugins/
  ├── cache/
  │   ├── {marketplace}/
  │   │   └── {plugin}/
  │   │       └── {version}/     ← versioned dir (or .zip)
  │   └── temp_*/                ← ephemeral during fetch
  └── npm-cache/                 ← shared npm install prefix
  ```
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.PluginDirectories
  alias ClaudeCode.Utils.Plugins.PluginIdentifier
  alias ClaudeCode.Utils.Plugins.PluginVersioning
  alias ClaudeCode.Utils.Plugins.Schemas

  # ---------------------------------------------------------------------------
  # Cache path helpers
  # ---------------------------------------------------------------------------

  @doc "Return the path to the plugins cache root."
  @spec get_plugin_cache_path() :: String.t()
  def get_plugin_cache_path do
    Path.join(PluginDirectories.get_plugins_directory(), "cache")
  end

  @doc """
  Compute the versioned cache path under an arbitrary base plugins directory.

  Format: `{base_dir}/cache/{marketplace}/{plugin}/{version}/`
  All components are sanitized to `[a-zA-Z0-9\\-_]`.
  """
  @spec get_versioned_cache_path_in(String.t(), String.t(), String.t()) :: String.t()
  def get_versioned_cache_path_in(base_dir, plugin_id, version) do
    %{name: plugin_name, marketplace: marketplace} =
      PluginIdentifier.parse_plugin_identifier(plugin_id)

    sanitize = fn s -> Regex.replace(~r/[^a-zA-Z0-9\-_]/, s || "unknown", "-") end

    sanitized_marketplace = sanitize.(marketplace)
    sanitized_plugin = sanitize.(if plugin_name && plugin_name != "", do: plugin_name, else: plugin_id)
    sanitized_version = Regex.replace(~r/[^a-zA-Z0-9\-_.]/, version, "-")

    Path.join([base_dir, "cache", sanitized_marketplace, sanitized_plugin, sanitized_version])
  end

  @doc """
  Get the versioned cache path for a plugin under the primary plugins directory.

  Format: `~/.claude/plugins/cache/{marketplace}/{plugin}/{version}/`
  """
  @spec get_versioned_cache_path(String.t(), String.t()) :: String.t()
  def get_versioned_cache_path(plugin_id, version) do
    get_versioned_cache_path_in(PluginDirectories.get_plugins_directory(), plugin_id, version)
  end

  @doc "Get versioned ZIP cache path for a plugin (`.zip` variant)."
  @spec get_versioned_zip_cache_path(String.t(), String.t()) :: String.t()
  def get_versioned_zip_cache_path(plugin_id, version) do
    "#{get_versioned_cache_path(plugin_id, version)}.zip"
  end

  @doc """
  Get legacy (non-versioned) cache path for a plugin.

  Format: `~/.claude/plugins/cache/{plugin-name}/`
  Used for backward compatibility with existing installations.
  """
  @spec get_legacy_cache_path(String.t()) :: String.t()
  def get_legacy_cache_path(plugin_name) do
    cache_path = get_plugin_cache_path()
    sanitized = Regex.replace(~r/[^a-zA-Z0-9\-_]/, plugin_name, "-")
    Path.join(cache_path, sanitized)
  end

  # ---------------------------------------------------------------------------
  # Seed cache probing
  # ---------------------------------------------------------------------------

  @doc """
  Probe seed directories for a populated cache at this plugin version.

  Seeds are checked in precedence order; first non-empty directory hit wins.
  Returns `nil` if no seed is configured or none contains a populated
  directory at this version.
  """
  @spec probe_seed_cache(String.t(), String.t()) :: String.t() | nil
  def probe_seed_cache(plugin_id, version) do
    PluginDirectories.get_plugin_seed_dirs()
    |> Enum.find_value(fn seed_dir ->
      seed_path = get_versioned_cache_path_in(seed_dir, plugin_id, version)

      case File.ls(seed_path) do
        {:ok, entries} when entries != [] -> seed_path
        _ -> nil
      end
    end)
  end

  @doc """
  Probe seed directories when the computed version is `"unknown"`.

  Handles the first-boot chicken-and-egg: version is only known after cloning,
  but the seed already contains the clone.

  Per seed: only matches when exactly one version exists (the typical pre-baked
  case). Multiple versions within one seed → ambiguous → try next seed.
  Seeds are checked in precedence order; first match wins.
  """
  @spec probe_seed_cache_any_version(String.t()) :: String.t() | nil
  def probe_seed_cache_any_version(plugin_id) do
    PluginDirectories.get_plugin_seed_dirs()
    |> Enum.find_value(fn seed_dir ->
      # The parent of the version dir
      plugin_dir = get_versioned_cache_path_in(seed_dir, plugin_id, "_") |> Path.dirname()

      case File.ls(plugin_dir) do
        {:ok, [single_version]} ->
          version_dir = Path.join(plugin_dir, single_version)

          case File.ls(version_dir) do
            {:ok, entries} when entries != [] -> version_dir
            _ -> nil
          end

        _ -> nil
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Path resolution
  # ---------------------------------------------------------------------------

  @doc """
  Resolve plugin path with fallback to legacy location.

  Priority:
  1. Versioned path (when version is provided and exists on disk)
  2. Legacy path (for existing installations)
  3. Versioned path for new installations
  """
  @spec resolve_plugin_path(String.t(), String.t() | nil) :: String.t()
  def resolve_plugin_path(plugin_id, version \\ nil) do
    versioned_path = version && get_versioned_cache_path(plugin_id, version)

    cond do
      versioned_path && File.exists?(versioned_path) ->
        versioned_path

      true ->
        plugin_name = PluginIdentifier.parse_plugin_identifier(plugin_id).name || plugin_id
        legacy_path = get_legacy_cache_path(plugin_name)

        if File.exists?(legacy_path) do
          legacy_path
        else
          if version, do: versioned_path, else: legacy_path
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Directory copy
  # ---------------------------------------------------------------------------

  @doc """
  Recursively copy a directory, preserving symlinks relative to the source tree.
  """
  @spec copy_dir(String.t(), String.t()) :: :ok | {:error, term()}
  def copy_dir(src, dest) do
    with :ok <- File.mkdir_p(dest),
         {:ok, entries} <- File.ls(src) do
      Enum.reduce_while(entries, :ok, fn name, :ok ->
        src_path = Path.join(src, name)
        dest_path = Path.join(dest, name)

        result =
          cond do
            File.dir?(src_path) and not File.read_link(src_path) != {:error, :einval} ->
              # Check if symlink first
              copy_entry(src_path, dest_path, src, dest)

            true ->
              copy_entry(src_path, dest_path, src, dest)
          end

        case result do
          :ok -> {:cont, :ok}
          err -> {:halt, err}
        end
      end)
    end
  end

  defp copy_entry(src_path, dest_path, src_base, dest_base) do
    case File.read_link(src_path) do
      {:ok, link_target} ->
        # Resolve the real path to detect circular symlinks
        resolved_target =
          case File.realpath(src_path) do
            {:ok, p} -> p
            _ -> Path.join(Path.dirname(src_path), link_target)
          end

        resolved_src =
          case File.realpath(src_base) do
            {:ok, p} -> p
            _ -> src_base
          end

        src_prefix = if String.ends_with?(resolved_src, "/"), do: resolved_src, else: resolved_src <> "/"

        if String.starts_with?(resolved_target, src_prefix) or resolved_target == resolved_src do
          # Symlink target is within the source tree — preserve relative structure
          target_rel = Path.relative_to(resolved_target, resolved_src)
          dest_target = Path.join(dest_base, target_rel)
          rel_link = Path.relative_to(dest_target, Path.dirname(dest_path))
          File.ln_s(rel_link, dest_path)
        else
          # Outside source tree — use absolute resolved path
          File.ln_s(resolved_target, dest_path)
        end

      {:error, _} ->
        # Regular file or directory
        cond do
          File.dir?(src_path) ->
            copy_dir(src_path, dest_path)

          File.regular?(src_path) ->
            File.copy(src_path, dest_path)
            :ok

          true ->
            :ok
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Git URL validation
  # ---------------------------------------------------------------------------

  defp validate_git_url(url) do
    ssh_pattern = ~r/^git@[a-zA-Z0-9.\-]+:/

    if Regex.match?(ssh_pattern, url) do
      {:ok, url}
    else
      case URI.parse(url) do
        %URI{scheme: scheme} when scheme in ["https", "http", "file"] -> {:ok, url}
        _ ->
          if Regex.match?(ssh_pattern, url) do
            {:ok, url}
          else
            {:error, "Invalid git URL: #{url}"}
          end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # npm installation
  # ---------------------------------------------------------------------------

  @doc "Install an npm package into a target path using a shared npm cache."
  @spec install_from_npm(String.t(), String.t(), keyword()) :: :ok | {:error, String.t()}
  def install_from_npm(package_name, target_path, opts \\ []) do
    npm_cache_path = Path.join(PluginDirectories.get_plugins_directory(), "npm-cache")
    File.mkdir_p!(npm_cache_path)

    version = Keyword.get(opts, :version)
    registry = Keyword.get(opts, :registry)

    package_spec = if version, do: "#{package_name}@#{version}", else: package_name
    package_path = Path.join([npm_cache_path, "node_modules", package_name])

    needs_install = not File.exists?(package_path)

    if needs_install do
      Logger.debug("Installing npm package #{package_spec} to cache")

      args = ["install", package_spec, "--prefix", npm_cache_path]
      args = if registry, do: args ++ ["--registry", registry], else: args

      case System.cmd("npm", args, stderr_to_stdout: true) do
        {_, 0} -> :ok
        {stderr, _} -> {:error, "Failed to install npm package: #{stderr}"}
      end
    else
      :ok
    end
    |> case do
      :ok -> copy_dir(package_path, target_path)
      err -> err
    end
  end

  # ---------------------------------------------------------------------------
  # Git clone
  # ---------------------------------------------------------------------------

  @doc """
  Clone a git repository to `target_path`.

  Always starts with a shallow clone for efficiency.
  If `sha` is provided, fetches and checks out that specific commit after cloning.
  """
  @spec git_clone(String.t(), String.t(), String.t() | nil, String.t() | nil) ::
          :ok | {:error, String.t()}
  def git_clone(git_url, target_path, ref \\ nil, sha \\ nil) do
    args = ["clone", "--depth", "1", "--recurse-submodules", "--shallow-submodules"]
    args = if ref, do: args ++ ["--branch", ref], else: args
    args = if sha, do: args ++ ["--no-checkout"], else: args
    args = args ++ [git_url, target_path]

    case System.cmd("git", args, stderr_to_stdout: true) do
      {_, 0} ->
        if sha do
          checkout_sha(target_path, sha, git_url)
        else
          :ok
        end

      {stderr, _} ->
        {:error, "Failed to clone repository: #{stderr}"}
    end
  end

  defp checkout_sha(target_path, sha, git_url) do
    # Try shallow fetch first; fall back to unshallow
    fetch_result =
      System.cmd("git", ["fetch", "--depth", "1", "origin", sha],
        cd: target_path, stderr_to_stdout: true)

    fetch_ok =
      case fetch_result do
        {_, 0} -> true
        _ ->
          Logger.debug("Shallow fetch of SHA #{sha} failed, falling back to unshallow fetch")
          case System.cmd("git", ["fetch", "--unshallow"], cd: target_path, stderr_to_stdout: true) do
            {_, 0} -> true
            {stderr, _} ->
              throw({:git_error, "Failed to fetch commit #{sha}: #{stderr}"})
          end
      end

    if fetch_ok do
      case System.cmd("git", ["checkout", sha], cd: target_path, stderr_to_stdout: true) do
        {_, 0} -> :ok
        {stderr, _} -> {:error, "Failed to checkout commit #{sha}: #{stderr}"}
      end
    end
  catch
    {:git_error, msg} -> {:error, msg}
  end

  # ---------------------------------------------------------------------------
  # git-subdir sparse checkout
  # ---------------------------------------------------------------------------

  @doc """
  Install a plugin from a subdirectory of a git repository using sparse checkout.

  Uses `--filter=tree:0` partial clone + `sparse-checkout set --cone` so only
  the tree objects and blobs under the target path are downloaded. The clone
  is ephemeral — discarded after the subdir is extracted.

  Returns the resolved commit SHA (captured before the clone is discarded), or
  `nil` if rev-parse failed.
  """
  @spec install_from_git_subdir(
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          String.t() | nil
        ) :: {:ok, String.t() | nil} | {:error, String.t()}
  def install_from_git_subdir(url, target_path, subdir_path, ref \\ nil, sha \\ nil) do
    git_url = resolve_git_subdir_url(url)
    clone_dir = "#{target_path}.clone"

    clone_args =
      ["clone", "--depth", "1", "--filter=tree:0", "--no-checkout"]
      |> then(fn args -> if ref, do: args ++ ["--branch", ref], else: args end)
      |> Kernel.++([git_url, clone_dir])

    with {_, 0} <- System.cmd("git", clone_args, stderr_to_stdout: true),
         {_, 0} <-
           System.cmd("git", ["sparse-checkout", "set", "--cone", "--", subdir_path],
             cd: clone_dir, stderr_to_stdout: true) do
      try do
        resolved_sha = resolve_git_subdir_sha(clone_dir, sha, git_url)

        # Validate path and move subdir to target
        resolved_subdir = validate_path_within_base(clone_dir, subdir_path)

        case File.rename(resolved_subdir, target_path) do
          :ok ->
            {:ok, resolved_sha}

          {:error, :enoent} ->
            ref_msg = if ref, do: " (ref: #{ref})", else: ""
            {:error,
             "Subdirectory '#{subdir_path}' not found in repository #{git_url}#{ref_msg}. " <>
               "Check that the path is correct and exists at the specified ref/sha."}

          {:error, reason} ->
            {:error, "Failed to move subdir: #{inspect(reason)}"}
        end
      after
        File.rm_rf(clone_dir)
      end
    else
      {stderr, _} when is_binary(stderr) ->
        File.rm_rf(clone_dir)
        {:error, "Failed to setup git-subdir source: #{stderr}"}

      _ ->
        File.rm_rf(clone_dir)
        {:error, "git-subdir setup failed"}
    end
  end

  defp resolve_git_subdir_sha(clone_dir, sha, git_url) do
    if sha do
      fetch_result =
        System.cmd("git", ["fetch", "--depth", "1", "origin", sha],
          cd: clone_dir, stderr_to_stdout: true)

      case fetch_result do
        {_, 0} -> :ok
        _ ->
          Logger.debug("Shallow fetch of SHA #{sha} failed for git-subdir, falling back")
          case System.cmd("git", ["fetch", "--unshallow"], cd: clone_dir, stderr_to_stdout: true) do
            {_, 0} -> :ok
            {stderr, _} -> throw({:git_error, "Failed to fetch commit #{sha}: #{stderr}"})
          end
      end

      case System.cmd("git", ["checkout", sha], cd: clone_dir, stderr_to_stdout: true) do
        {_, 0} -> sha
        {stderr, _} -> throw({:git_error, "Failed to checkout commit #{sha}: #{stderr}"})
      end
    else
      # Run checkout HEAD and rev-parse HEAD in parallel
      checkout_task = Task.async(fn ->
        System.cmd("git", ["checkout", "HEAD"], cd: clone_dir, stderr_to_stdout: true)
      end)

      rev_parse_task = Task.async(fn ->
        System.cmd("git", ["rev-parse", "HEAD"], cd: clone_dir, stderr_to_stdout: true)
      end)

      checkout_result = Task.await(checkout_task, 60_000)
      rev_parse_result = Task.await(rev_parse_task, 60_000)

      case checkout_result do
        {_, 0} -> :ok
        {stderr, _} ->
          throw({:git_error, "git checkout after sparse-checkout failed: #{stderr}"})
      end

      case rev_parse_result do
        {stdout, 0} -> String.trim(stdout)
        _ -> nil
      end
    end
  catch
    {:git_error, msg} -> throw({:git_error, msg})
  end

  defp resolve_git_subdir_url(url) do
    github_shorthand = ~r/^[a-zA-Z0-9\-_.]+\/[a-zA-Z0-9\-_.]+$/

    if Regex.match?(github_shorthand, url) do
      if ClaudeCode.Utils.EnvUtils.env_truthy?("CLAUDE_CODE_REMOTE") do
        "https://github.com/#{url}.git"
      else
        "git@github.com:#{url}.git"
      end
    else
      case validate_git_url(url) do
        {:ok, valid_url} -> valid_url
        {:error, msg} -> throw({:git_error, msg})
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Local install
  # ---------------------------------------------------------------------------

  defp install_from_local(source_path, target_path) do
    if File.exists?(source_path) do
      copy_dir(source_path, target_path)
    else
      {:error, "Source path does not exist: #{source_path}"}
    end
  end

  # ---------------------------------------------------------------------------
  # Temporary cache name
  # ---------------------------------------------------------------------------

  @doc "Generate a temporary cache directory name for a plugin source."
  @spec generate_temporary_cache_name(term()) :: String.t()
  def generate_temporary_cache_name(source) do
    timestamp = System.system_time(:millisecond)
    random = :crypto.strong_rand_bytes(3) |> Base.encode16(case: :lower)

    prefix =
      cond do
        is_binary(source) -> "local"
        is_map(source) ->
          case Map.get(source, "source") || Map.get(source, :source) do
            "npm" -> "npm"
            "pip" -> "pip"
            "github" -> "github"
            "url" -> "git"
            "git-subdir" -> "subdir"
            _ -> "unknown"
          end
        true -> "unknown"
      end

    "temp_#{prefix}_#{timestamp}_#{random}"
  end

  # ---------------------------------------------------------------------------
  # cachePlugin — fetch source and copy to temp dir
  # ---------------------------------------------------------------------------

  @doc """
  Cache a plugin from an external source into the plugins cache.

  Returns `{:ok, %{path: path, manifest: manifest, git_commit_sha: sha | nil}}`
  or `{:error, message}`.
  """
  @spec cache_plugin(term(), keyword()) ::
          {:ok, %{path: String.t(), manifest: map(), git_commit_sha: String.t() | nil}}
          | {:error, String.t()}
  def cache_plugin(source, opts \\ []) do
    manifest_hint = Keyword.get(opts, :manifest)
    cache_path = get_plugin_cache_path()
    File.mkdir_p!(cache_path)

    temp_name = generate_temporary_cache_name(source)
    temp_path = Path.join(cache_path, temp_name)

    Logger.debug("Caching plugin from source to temporary path #{temp_path}")

    {fetch_result, git_commit_sha} = fetch_to_temp(source, temp_path)

    case fetch_result do
      {:error, reason} ->
        # Cleanup on failure
        if File.exists?(temp_path) do
          Logger.debug("Cleaning up failed installation at #{temp_path}")
          File.rm_rf(temp_path)
        end

        {:error, reason}

      :ok ->
        case load_manifest_from_cache(temp_path, temp_name, source, manifest_hint) do
          {:error, reason} ->
            File.rm_rf(temp_path)
            {:error, reason}

          {:ok, manifest} ->
            final_name = Regex.replace(~r/[^a-zA-Z0-9\-_]/, manifest["name"] || temp_name, "-")
            final_path = Path.join(cache_path, final_name)

            if File.exists?(final_path) do
              Logger.debug("Removing old cached version at #{final_path}")
              File.rm_rf(final_path)
            end

            case File.rename(temp_path, final_path) do
              :ok ->
                Logger.debug("Successfully cached plugin #{manifest["name"]} to #{final_path}")
                {:ok, %{path: final_path, manifest: manifest, git_commit_sha: git_commit_sha}}

              {:error, reason} ->
                {:error, "Failed to move plugin to cache: #{inspect(reason)}"}
            end
        end
    end
  end

  defp fetch_to_temp(source, temp_path) when is_binary(source) do
    {install_from_local(source, temp_path), nil}
  end

  defp fetch_to_temp(source, temp_path) when is_map(source) do
    case Map.get(source, "source") || Map.get(source, :source) do
      "npm" ->
        pkg = Map.get(source, "package") || Map.get(source, :package)
        registry = Map.get(source, "registry") || Map.get(source, :registry)
        ver = Map.get(source, "version") || Map.get(source, :version)
        result = install_from_npm(pkg, temp_path, registry: registry, version: ver)
        {result, nil}

      "github" ->
        repo = Map.get(source, "repo") || Map.get(source, :repo)
        ref = Map.get(source, "ref") || Map.get(source, :ref)
        sha = Map.get(source, "sha") || Map.get(source, :sha)
        result = install_from_github(repo, temp_path, ref, sha)
        {result, nil}

      "url" ->
        url = Map.get(source, "url") || Map.get(source, :url)
        ref = Map.get(source, "ref") || Map.get(source, :ref)
        sha = Map.get(source, "sha") || Map.get(source, :sha)
        result = install_from_git(url, temp_path, ref, sha)
        {result, nil}

      "git-subdir" ->
        url = Map.get(source, "url") || Map.get(source, :url)
        subdir = Map.get(source, "path") || Map.get(source, :path)
        ref = Map.get(source, "ref") || Map.get(source, :ref)
        sha = Map.get(source, "sha") || Map.get(source, :sha)

        case install_from_git_subdir(url, temp_path, subdir, ref, sha) do
          {:ok, resolved_sha} -> {:ok, resolved_sha}
          {:error, msg} -> {{:error, msg}, nil}
        end

      "pip" ->
        {{:error, "Python package plugins are not yet supported"}, nil}

      _ ->
        {{:error, "Unsupported plugin source type"}, nil}
    end
  end

  defp install_from_github(repo, target_path, ref, sha) do
    unless Regex.match?(~r/^[a-zA-Z0-9\-_.]+\/[a-zA-Z0-9\-_.]+$/, repo) do
      throw({:git_error, "Invalid GitHub repository format: #{repo}. Expected format: owner/repo"})
    end

    git_url =
      if ClaudeCode.Utils.EnvUtils.env_truthy?("CLAUDE_CODE_REMOTE") do
        "https://github.com/#{repo}.git"
      else
        "git@github.com:#{repo}.git"
      end

    install_from_git(git_url, target_path, ref, sha)
  end

  defp install_from_git(git_url, target_path, ref, sha) do
    case validate_git_url(git_url) do
      {:ok, safe_url} -> git_clone(safe_url, target_path, ref, sha)
      {:error, msg} -> {:error, msg}
    end
  end

  # ---------------------------------------------------------------------------
  # Manifest loading from cache
  # ---------------------------------------------------------------------------

  defp load_manifest_from_cache(temp_path, temp_name, source, manifest_hint) do
    canonical_manifest_path = Path.join([temp_path, ".claude-plugin", "plugin.json"])
    legacy_manifest_path = Path.join(temp_path, "plugin.json")

    cond do
      File.exists?(canonical_manifest_path) ->
        parse_manifest_file(canonical_manifest_path)

      File.exists?(legacy_manifest_path) ->
        parse_manifest_file(legacy_manifest_path)

      true ->
        source_desc =
          cond do
            is_binary(source) -> source
            is_map(source) -> to_string(Map.get(source, "source") || Map.get(source, :source))
            true -> "unknown"
          end

        default_manifest = %{
          "name" => temp_name,
          "description" => "Plugin cached from #{source_desc}"
        }

        if manifest_hint && is_map(manifest_hint) do
          {:ok, Map.merge(default_manifest, manifest_hint)}
        else
          {:ok, default_manifest}
        end
    end
  end

  defp parse_manifest_file(path) do
    with {:ok, content} <- File.read(path),
         {:ok, parsed} <- Jason.decode(content) do
      case Schemas.validate_plugin_manifest(parsed) do
        {:ok, _} ->
          {:ok, parsed}

        {:error, msgs} ->
          errors = Enum.join(msgs, ", ")
          {:error, "Plugin has an invalid manifest file at #{path}. Validation errors: #{errors}"}
      end
    else
      {:error, reason} when is_atom(reason) ->
        {:error, "Plugin has a corrupt manifest file at #{path}. Read error: #{inspect(reason)}"}

      {:error, %Jason.DecodeError{} = e} ->
        {:error, "Plugin has a corrupt manifest file at #{path}. JSON parse error: #{Exception.message(e)}"}
    end
  end

  # ---------------------------------------------------------------------------
  # loadPluginManifest — load or generate a plugin.json manifest
  # ---------------------------------------------------------------------------

  @doc """
  Load and validate a plugin manifest from `manifest_path`.

  Returns `{:ok, manifest}` or `{:error, message}`.
  If the file does not exist, returns a default minimal manifest.
  """
  @spec load_plugin_manifest(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def load_plugin_manifest(manifest_path, plugin_name, source) do
    if not File.exists?(manifest_path) do
      {:ok, %{"name" => plugin_name, "description" => "Plugin from #{source}"}}
    else
      with {:ok, content} <- File.read(manifest_path),
           {:ok, parsed} <- Jason.decode(content) do
        case Schemas.validate_plugin_manifest(parsed) do
          {:ok, _} ->
            {:ok, parsed}

          {:error, msgs} ->
            errors = Enum.join(msgs, ", ")
            {:error,
             "Plugin #{plugin_name} has an invalid manifest file at #{manifest_path}.\n\n" <>
               "Validation errors: #{errors}"}
        end
      else
        {:error, reason} when is_atom(reason) ->
          {:error,
           "Plugin #{plugin_name} has a corrupt manifest file at #{manifest_path}.\n\n" <>
             "Read error: #{inspect(reason)}"}

        {:error, %Jason.DecodeError{} = e} ->
          {:error,
           "Plugin #{plugin_name} has a corrupt manifest file at #{manifest_path}.\n\n" <>
             "JSON parse error: #{Exception.message(e)}"}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Copy to versioned cache
  # ---------------------------------------------------------------------------

  @doc """
  Copy plugin files to the versioned cache directory.

  For local plugins: resolves `entry.source` (single source of truth).
  For remote plugins: copies `source_path` (already downloaded content).

  Returns the path to the cached plugin directory (or `.zip` file).
  """
  @spec copy_plugin_to_versioned_cache(
          String.t(),
          String.t(),
          String.t(),
          map() | nil,
          String.t() | nil
        ) :: {:ok, String.t()} | {:error, String.t()}
  def copy_plugin_to_versioned_cache(source_path, plugin_id, version, entry \\ nil, marketplace_dir \\ nil) do
    cache_path = get_versioned_cache_path(plugin_id, version)

    # Check existing cache
    case check_existing_cache(cache_path) do
      {:hit, path} ->
        Logger.debug("Plugin #{plugin_id} version #{version} already cached at #{path}")
        {:ok, path}

      :miss ->
        # Try seed cache
        case probe_seed_cache(plugin_id, version) do
          nil ->
            do_copy_to_versioned_cache(source_path, plugin_id, version, cache_path, entry, marketplace_dir)

          seed_path ->
            Logger.debug("Using seed cache for #{plugin_id}@#{version} at #{seed_path}")
            {:ok, seed_path}
        end
    end
  end

  defp check_existing_cache(cache_path) do
    if File.exists?(cache_path) do
      case File.ls(cache_path) do
        {:ok, [_ | _]} -> {:hit, cache_path}
        {:ok, []} ->
          # Empty directory — remove it so we can recreate with content
          Logger.debug("Removing empty cache directory at #{cache_path}")
          File.rmdir(cache_path)
          :miss
        _ -> :miss
      end
    else
      :miss
    end
  end

  defp do_copy_to_versioned_cache(source_path, plugin_id, version, cache_path, entry, marketplace_dir) do
    File.mkdir_p!(Path.dirname(cache_path))

    copy_result =
      if entry && is_binary(Map.get(entry, "source")) && marketplace_dir do
        entry_source = Map.get(entry, "source")
        source_dir = validate_path_within_base(marketplace_dir, entry_source)
        Logger.debug("Copying source directory #{entry_source} for plugin #{plugin_id}")

        case copy_dir(source_dir, cache_path) do
          :ok -> :ok
          {:error, reason} ->
            if not File.exists?(source_dir) do
              {:error, "Plugin source directory not found: #{source_dir} (from entry.source: #{entry_source})"}
            else
              {:error, "Copy failed: #{inspect(reason)}"}
            end
        end
      else
        Logger.debug("Copying plugin #{plugin_id} to versioned cache (fallback)")
        copy_dir(source_path, cache_path)
      end

    case copy_result do
      {:error, reason} ->
        {:error, reason}

      :ok ->
        # Remove .git directory
        git_path = Path.join(cache_path, ".git")
        File.rm_rf(git_path)

        # Validate non-empty
        case File.ls(cache_path) do
          {:ok, []} ->
            {:error, "Failed to copy plugin #{plugin_id} to versioned cache: destination is empty after copy"}

          {:ok, _} ->
            Logger.debug("Successfully cached plugin #{plugin_id} at #{cache_path}")
            {:ok, cache_path}

          {:error, reason} ->
            {:error, "Cache validation failed: #{inspect(reason)}"}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Path traversal guard
  # ---------------------------------------------------------------------------

  @doc """
  Validate that a resolved path stays within a base directory.

  Prevents path traversal attacks. Returns the validated absolute path
  or raises `ArgumentError`.
  """
  @spec validate_path_within_base(String.t(), String.t()) :: String.t()
  def validate_path_within_base(base_path, relative_path) do
    resolved_path = Path.expand(Path.join(base_path, relative_path))
    normalized_base = Path.expand(base_path) <> "/"

    unless String.starts_with?(resolved_path, normalized_base) or
             resolved_path == Path.expand(base_path) do
      raise ArgumentError,
            "Path traversal detected: \"#{relative_path}\" would escape the base directory"
    end

    resolved_path
  end

  # ---------------------------------------------------------------------------
  # Plugin settings loading
  # ---------------------------------------------------------------------------

  # Keys plugins are allowed to contribute to settings (allowlist)
  @allowed_plugin_settings_keys ["agent"]

  defp parse_plugin_settings(raw) when is_map(raw) do
    filtered = Map.take(raw, @allowed_plugin_settings_keys)
    if map_size(filtered) == 0, do: nil, else: filtered
  end

  defp parse_plugin_settings(_), do: nil

  defp load_plugin_settings(plugin_path, manifest) do
    settings_json_path = Path.join(plugin_path, "settings.json")

    case File.read(settings_json_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, parsed} when is_map(parsed) ->
            case parse_plugin_settings(parsed) do
              nil -> load_manifest_settings(manifest)
              filtered ->
                Logger.debug("Loaded settings from settings.json for plugin #{Map.get(manifest, "name")}")
                filtered
            end

          _ -> load_manifest_settings(manifest)
        end

      _ ->
        # settings.json is optional — fall back to manifest
        load_manifest_settings(manifest)
    end
  end

  defp load_manifest_settings(manifest) do
    case Map.get(manifest, "settings") do
      nil -> nil
      settings when is_map(settings) ->
        case parse_plugin_settings(settings) do
          nil -> nil
          filtered ->
            Logger.debug("Loaded settings from manifest for plugin #{Map.get(manifest, "name")}")
            filtered
        end
      _ -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Hooks merging
  # ---------------------------------------------------------------------------

  defp merge_hooks_settings(nil, additional), do: additional

  defp merge_hooks_settings(base, additional) when is_map(base) and is_map(additional) do
    Map.merge(base, additional, fn _key, base_matchers, add_matchers ->
      base_list = if is_list(base_matchers), do: base_matchers, else: [base_matchers]
      add_list = if is_list(add_matchers), do: add_matchers, else: [add_matchers]
      base_list ++ add_list
    end)
  end

  # ---------------------------------------------------------------------------
  # createPluginFromPath — assemble a LoadedPlugin from a directory
  # ---------------------------------------------------------------------------

  @doc """
  Create a `LoadedPlugin` map from a plugin directory path.

  Scans the plugin directory for:
  - `.claude-plugin/plugin.json` — manifest (or generates a default)
  - `commands/` — command markdown files
  - `agents/` — agent markdown files
  - `skills/` — skill markdown files
  - `output-styles/` — output style markdown files
  - `hooks/hooks.json` — hook configuration

  Returns `{:ok, {plugin, errors}}` where `errors` is a list of non-fatal
  load issues (missing component files, hook load failures).
  """
  @spec create_plugin_from_path(String.t(), String.t(), boolean(), String.t(), boolean()) ::
          {:ok, {map(), [map()]}}
  def create_plugin_from_path(plugin_path, source, enabled, fallback_name, strict \\ true) do
    errors = []

    manifest_path = Path.join([plugin_path, ".claude-plugin", "plugin.json"])

    with {:ok, manifest} <- load_plugin_manifest(manifest_path, fallback_name, source) do
      plugin = %{
        name: Map.get(manifest, "name", fallback_name),
        manifest: manifest,
        path: plugin_path,
        source: source,
        repository: source,
        enabled: enabled
      }

      # Detect optional component directories in parallel
      {plugin, errors} = detect_components(plugin, manifest, plugin_path, source, errors)

      # Load hooks
      {plugin, errors} = load_all_hooks(plugin, manifest, plugin_path, source, errors, strict)

      # Load plugin settings
      plugin =
        case load_plugin_settings(plugin_path, manifest) do
          nil -> plugin
          settings -> Map.put(plugin, :settings, settings)
        end

      {:ok, {plugin, errors}}
    end
  end

  defp detect_components(plugin, manifest, plugin_path, source, errors) do
    # Auto-detect optional directories in parallel
    dirs_to_check = [
      {:commands, Path.join(plugin_path, "commands"), !Map.get(manifest, "commands")},
      {:agents, Path.join(plugin_path, "agents"), !Map.get(manifest, "agents")},
      {:skills, Path.join(plugin_path, "skills"), !Map.get(manifest, "skills")},
      {:output_styles, Path.join(plugin_path, "output-styles"), !Map.get(manifest, "outputStyles")}
    ]

    existence_checks =
      dirs_to_check
      |> Enum.filter(fn {_, _, should_check} -> should_check end)
      |> Task.async_stream(fn {key, path, _} -> {key, path, File.dir?(path)} end,
        max_concurrency: 4, timeout: 5_000)
      |> Enum.reduce(%{}, fn {:ok, {key, path, exists}}, acc ->
        Map.put(acc, key, {path, exists})
      end)

    plugin =
      Enum.reduce(existence_checks, plugin, fn
        {:commands, {path, true}}, p -> Map.put(p, :commands_path, path)
        {:agents, {path, true}}, p -> Map.put(p, :agents_path, path)
        {:skills, {path, true}}, p -> Map.put(p, :skills_path, path)
        {:output_styles, {path, true}}, p -> Map.put(p, :output_styles_path, path)
        _, p -> p
      end)

    # Process manifest-declared component paths
    plugin_name = Map.get(manifest, "name", "unknown")

    {plugin, errors} = process_manifest_commands(plugin, manifest, plugin_path, plugin_name, source, errors)
    {plugin, errors} = process_manifest_paths(plugin, manifest, plugin_path, plugin_name, source, errors, "agents", :agents_paths)
    {plugin, errors} = process_manifest_paths(plugin, manifest, plugin_path, plugin_name, source, errors, "skills", :skills_paths)
    {plugin, errors} = process_manifest_paths(plugin, manifest, plugin_path, plugin_name, source, errors, "outputStyles", :output_styles_paths)

    {plugin, errors}
  end

  defp process_manifest_commands(plugin, manifest, plugin_path, plugin_name, source, errors) do
    case Map.get(manifest, "commands") do
      nil -> {plugin, errors}
      commands ->
        if is_map(commands) and not is_list(commands) do
          process_commands_object(plugin, commands, plugin_path, plugin_name, source, errors)
        else
          cmd_paths = if is_list(commands), do: commands, else: [commands]
          process_commands_array(plugin, cmd_paths, plugin_path, plugin_name, source, errors)
        end
    end
  end

  defp process_commands_object(plugin, commands_map, plugin_path, plugin_name, source, errors) do
    entries = Map.to_list(commands_map)

    checks =
      Task.async_stream(entries, fn {cmd_name, metadata} ->
        if is_map(metadata) do
          cond do
            Map.has_key?(metadata, "source") ->
              full_path = Path.join(plugin_path, metadata["source"])
              {cmd_name, metadata, :source, full_path, File.exists?(full_path)}

            Map.has_key?(metadata, "content") ->
              {cmd_name, metadata, :content, nil, true}

            true ->
              {cmd_name, metadata, :skip, nil, false}
          end
        else
          {cmd_name, metadata, :skip, nil, false}
        end
      end, max_concurrency: 8, timeout: 5_000)

    {valid_paths, commands_metadata, errors} =
      Enum.reduce(checks, {[], %{}, errors}, fn {:ok, check}, {paths, metadata, errs} ->
        case check do
          {_, _, :skip, _, _} -> {paths, metadata, errs}
          {cmd_name, md, :content, _, _} -> {paths, Map.put(metadata, cmd_name, md), errs}
          {cmd_name, md, :source, full_path, true} ->
            {[full_path | paths], Map.put(metadata, cmd_name, md), errs}
          {cmd_name, md, :source, full_path, false} ->
            Logger.warning("Command #{cmd_name} path not found at #{full_path} for #{plugin_name}")
            err = %{type: "path-not-found", source: source, plugin: plugin_name, path: full_path, component: "commands"}
            {paths, metadata, [err | errs]}
        end
      end)

    plugin = if valid_paths != [], do: Map.put(plugin, :commands_paths, Enum.reverse(valid_paths)), else: plugin
    plugin = if map_size(commands_metadata) > 0, do: Map.put(plugin, :commands_metadata, commands_metadata), else: plugin

    {plugin, errors}
  end

  defp process_commands_array(plugin, cmd_paths, plugin_path, plugin_name, source, errors) do
    checks =
      cmd_paths
      |> Enum.filter(&is_binary/1)
      |> Task.async_stream(fn cmd_path ->
        full_path = Path.join(plugin_path, cmd_path)
        {cmd_path, full_path, File.exists?(full_path)}
      end, max_concurrency: 8, timeout: 5_000)

    {valid_paths, errors} =
      Enum.reduce(checks, {[], errors}, fn {:ok, {rel, full, exists}}, {paths, errs} ->
        if exists do
          {[full | paths], errs}
        else
          Logger.warning("Command path #{rel} not found at #{full} for #{plugin_name}")
          err = %{type: "path-not-found", source: source, plugin: plugin_name, path: full, component: "commands"}
          {paths, [err | errs]}
        end
      end)

    plugin = if valid_paths != [], do: Map.put(plugin, :commands_paths, Enum.reverse(valid_paths)), else: plugin
    {plugin, errors}
  end

  defp process_manifest_paths(plugin, manifest, plugin_path, plugin_name, source, errors, manifest_key, plugin_key) do
    case Map.get(manifest, manifest_key) do
      nil -> {plugin, errors}
      paths ->
        path_list = if is_list(paths), do: paths, else: [paths]
        string_paths = Enum.filter(path_list, &is_binary/1)

        checks =
          Task.async_stream(string_paths, fn rel_path ->
            full_path = Path.join(plugin_path, rel_path)
            {rel_path, full_path, File.exists?(full_path)}
          end, max_concurrency: 8, timeout: 5_000)

        {valid_paths, errors} =
          Enum.reduce(checks, {[], errors}, fn {:ok, {rel, full, exists}}, {vpaths, errs} ->
            if exists do
              {[full | vpaths], errs}
            else
              Logger.warning("#{manifest_key} path #{rel} not found at #{full} for #{plugin_name}")
              component = manifest_key |> Macro.underscore() |> String.replace("_", "-")
              err = %{type: "path-not-found", source: source, plugin: plugin_name, path: full, component: component}
              {vpaths, [err | errs]}
            end
          end)

        plugin = if valid_paths != [], do: Map.put(plugin, plugin_key, Enum.reverse(valid_paths)), else: plugin
        {plugin, errors}
    end
  end

  # ---------------------------------------------------------------------------
  # Hooks loading
  # ---------------------------------------------------------------------------

  defp load_all_hooks(plugin, manifest, plugin_path, source, errors, strict) do
    plugin_name = Map.get(manifest, "name", "unknown")
    loaded_hook_paths = MapSet.new()

    # Load from standard hooks/hooks.json
    standard_hooks_path = Path.join([plugin_path, "hooks", "hooks.json"])

    {merged_hooks, loaded_hook_paths, errors} =
      if File.exists?(standard_hooks_path) do
        case load_plugin_hooks_file(standard_hooks_path, plugin_name) do
          {:ok, hooks} ->
            real_path =
              case File.realpath(standard_hooks_path) do
                {:ok, p} -> p
                _ -> standard_hooks_path
              end

            Logger.debug("Loaded hooks from standard location for plugin #{plugin_name}: #{standard_hooks_path}")
            {hooks, MapSet.put(loaded_hook_paths, real_path), errors}

          {:error, msg} ->
            Logger.error("Failed to load hooks for #{plugin_name}: #{msg}")
            err = %{type: "hook-load-failed", source: source, plugin: plugin_name, hook_path: standard_hooks_path, reason: msg}
            {nil, loaded_hook_paths, [err | errors]}
        end
      else
        {nil, loaded_hook_paths, errors}
      end

    # Load manifest-declared hooks
    {merged_hooks, errors} =
      case Map.get(manifest, "hooks") do
        nil ->
          {merged_hooks, errors}

        hooks_spec ->
          hooks_list = if is_list(hooks_spec), do: hooks_spec, else: [hooks_spec]

          Enum.reduce(hooks_list, {merged_hooks, errors}, fn hook, {acc_hooks, acc_errs} ->
            cond do
              is_binary(hook) ->
                hook_file_path = Path.join(plugin_path, hook)
                load_manifest_hook_file(hook, hook_file_path, plugin_name, source, acc_hooks, loaded_hook_paths, strict, acc_errs)

              is_map(hook) ->
                {merge_hooks_settings(acc_hooks, hook), acc_errs}

              true ->
                {acc_hooks, acc_errs}
            end
          end)
      end

    plugin = if merged_hooks, do: Map.put(plugin, :hooks_config, merged_hooks), else: plugin
    {plugin, errors}
  end

  defp load_manifest_hook_file(hook_spec, hook_file_path, plugin_name, source, acc_hooks, loaded_hook_paths, strict, acc_errs) do
    if not File.exists?(hook_file_path) do
      Logger.error("Hooks file #{hook_spec} not found at #{hook_file_path} for #{plugin_name}")
      err = %{type: "path-not-found", source: source, plugin: plugin_name, path: hook_file_path, component: "hooks"}
      {acc_hooks, [err | acc_errs]}
    else
      normalized_path =
        case File.realpath(hook_file_path) do
          {:ok, p} -> p
          _ -> hook_file_path
        end

      if MapSet.member?(loaded_hook_paths, normalized_path) do
        Logger.debug("Skipping duplicate hooks file for plugin #{plugin_name}: #{hook_spec}")

        if strict do
          msg = "Duplicate hooks file detected: #{hook_spec} resolves to already-loaded file #{normalized_path}. The standard hooks/hooks.json is loaded automatically, so manifest.hooks should only reference additional hook files."
          err = %{type: "hook-load-failed", source: source, plugin: plugin_name, hook_path: hook_file_path, reason: msg}
          {acc_hooks, [err | acc_errs]}
        else
          {acc_hooks, acc_errs}
        end
      else
        case load_plugin_hooks_file(hook_file_path, plugin_name) do
          {:ok, additional_hooks} ->
            try do
              {merge_hooks_settings(acc_hooks, additional_hooks), acc_errs}
            rescue
              e ->
                msg = Exception.message(e)
                err = %{type: "hook-load-failed", source: source, plugin: plugin_name, hook_path: hook_file_path, reason: "Failed to merge: #{msg}"}
                {acc_hooks, [err | acc_errs]}
            end

          {:error, msg} ->
            Logger.error("Failed to load hooks from #{hook_spec} for #{plugin_name}: #{msg}")
            err = %{type: "hook-load-failed", source: source, plugin: plugin_name, hook_path: hook_file_path, reason: msg}
            {acc_hooks, [err | acc_errs]}
        end
      end
    end
  end

  defp load_plugin_hooks_file(hooks_config_path, plugin_name) do
    if not File.exists?(hooks_config_path) do
      {:error, "Hooks file not found at #{hooks_config_path} for plugin #{plugin_name}. If the manifest declares hooks, the file must exist."}
    else
      with {:ok, content} <- File.read(hooks_config_path),
           {:ok, raw} <- Jason.decode(content) do
        case Map.get(raw, "hooks") do
          nil -> {:error, "hooks.json must have a 'hooks' key"}
          hooks when is_map(hooks) -> {:ok, hooks}
          _ -> {:error, "'hooks' in hooks.json must be an object"}
        end
      else
        {:error, reason} ->
          {:error, "Failed to read hooks file: #{inspect(reason)}"}
      end
    end
  end
end
