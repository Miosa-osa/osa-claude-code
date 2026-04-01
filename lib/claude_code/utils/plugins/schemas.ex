defmodule ClaudeCode.Utils.Plugins.Schemas do
  @moduledoc """
  Schema definitions and validation helpers for the plugin system.

  Mirrors `plugins/schemas.ts`.

  Defines the types and runtime validation rules for:
  * Plugin manifests (`plugin.json`)
  * Marketplace manifests (`marketplace.json`)
  * Marketplace source locations
  * Plugin source locations
  * Plugin IDs, dependency references, and installed-plugin metadata

  Validation in Elixir is implemented as pattern-matching + guard functions
  rather than Zod schemas.
  """

  # ---------------------------------------------------------------------------
  # Official marketplace names (reserved for Anthropic use)
  # ---------------------------------------------------------------------------

  @allowed_official_marketplace_names MapSet.new([
    "claude-code-marketplace",
    "claude-code-plugins",
    "claude-plugins-official",
    "anthropic-marketplace",
    "anthropic-plugins",
    "agent-skills",
    "life-sciences",
    "knowledge-work-plugins"
  ])

  @no_auto_update_official_marketplaces MapSet.new(["knowledge-work-plugins"])

  @doc "Set of marketplace names reserved for official Anthropic use."
  @spec allowed_official_marketplace_names() :: MapSet.t()
  def allowed_official_marketplace_names, do: @allowed_official_marketplace_names

  @doc """
  Check whether auto-update is enabled for a marketplace.

  * If `auto_update` is explicitly set in the entry, use that value.
  * Otherwise, official marketplaces (except `knowledge-work-plugins`) default
    to `true`; all others default to `false`.
  """
  @spec marketplace_auto_update?(String.t(), map()) :: boolean()
  def marketplace_auto_update?(marketplace_name, entry) do
    name = String.downcase(marketplace_name)

    Map.get(entry, :auto_update) ||
      Map.get(entry, "autoUpdate") ||
      (MapSet.member?(@allowed_official_marketplace_names, name) and
         not MapSet.member?(@no_auto_update_official_marketplaces, name))
  end

  # ---------------------------------------------------------------------------
  # Blocked official name detection
  # ---------------------------------------------------------------------------

  @blocked_official_name_pattern ~r/(?:official[^a-z0-9]*(anthropic|claude)|(?:anthropic|claude)[^a-z0-9]*official|^(?:anthropic|claude)[^a-z0-9]*(marketplace|plugins|official))/i
  @non_ascii_pattern ~r/[^\x{0020}-\x{007E}]/u

  @doc "True if `name` impersonates an official Anthropic/Claude marketplace."
  @spec blocked_official_name?(String.t()) :: boolean()
  def blocked_official_name?(name) do
    lower = String.downcase(name)

    cond do
      MapSet.member?(@allowed_official_marketplace_names, lower) -> false
      Regex.match?(@non_ascii_pattern, name) -> true
      Regex.match?(@blocked_official_name_pattern, name) -> true
      true -> false
    end
  end

  @official_github_org "anthropics"

  @doc "Validate that a marketplace with a reserved name comes from the official source."
  @spec validate_official_name_source(String.t(), map()) :: :ok | {:error, String.t()}
  def validate_official_name_source(name, source) do
    lower = String.downcase(name)

    if MapSet.member?(@allowed_official_marketplace_names, lower) do
      case Map.get(source, :source) || Map.get(source, "source") do
        "github" ->
          repo = Map.get(source, :repo) || Map.get(source, "repo") || ""

          if String.starts_with?(String.downcase(repo), "#{@official_github_org}/") do
            :ok
          else
            {:error,
             "The name '#{name}' is reserved for official Anthropic marketplaces. " <>
               "Only repositories from 'github.com/#{@official_github_org}/' can use this name."}
          end

        "git" ->
          url = String.downcase(Map.get(source, :url) || Map.get(source, "url") || "")

          if String.contains?(url, "github.com/anthropics/") or
               String.contains?(url, "git@github.com:anthropics/") do
            :ok
          else
            {:error,
             "The name '#{name}' is reserved for official Anthropic marketplaces and can only be used " <>
               "with GitHub sources from the '#{@official_github_org}' organization."}
          end

        _ ->
          {:error,
           "The name '#{name}' is reserved for official Anthropic marketplaces and can only be used " <>
             "with GitHub sources from the '#{@official_github_org}' organization."}
      end
    else
      :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Plugin ID format
  # ---------------------------------------------------------------------------

  @plugin_id_regex ~r/^[a-z0-9][-a-z0-9._]*@[a-z0-9][-a-z0-9._]*$/i

  @doc "Validate a plugin ID string (format: `name@marketplace`)."
  @spec valid_plugin_id?(String.t()) :: boolean()
  def valid_plugin_id?(id) when is_binary(id), do: Regex.match?(@plugin_id_regex, id)
  def valid_plugin_id?(_), do: false

  # ---------------------------------------------------------------------------
  # Git SHA
  # ---------------------------------------------------------------------------

  @git_sha_regex ~r/^[a-f0-9]{40}$/

  @doc "Validate a 40-character lowercase git commit SHA."
  @spec valid_git_sha?(String.t()) :: boolean()
  def valid_git_sha?(sha) when is_binary(sha), do: Regex.match?(@git_sha_regex, sha)
  def valid_git_sha?(_), do: false

  # ---------------------------------------------------------------------------
  # Plugin source type helpers
  # ---------------------------------------------------------------------------

  @doc """
  True when `source` is a local relative path (string starting with `./`).

  Distinguishes local-marketplace plugins from external (npm, git, github…)
  plugins.
  """
  @spec local_plugin_source?(term()) :: boolean()
  def local_plugin_source?(source)
      when is_binary(source) and binary_part(source, 0, 2) == "./",
      do: true

  def local_plugin_source?(_), do: false

  @doc """
  True when `source` is a local filesystem marketplace source (`file` or
  `directory`).  These live outside the plugins cache and are read-only.
  """
  @spec local_marketplace_source?(map()) :: boolean()
  def local_marketplace_source?(%{"source" => s}) when s in ["file", "directory"], do: true
  def local_marketplace_source?(%{source: s}) when s in [:file, :directory], do: true
  def local_marketplace_source?(_), do: false

  # ---------------------------------------------------------------------------
  # Plugin scopes
  # ---------------------------------------------------------------------------

  @type plugin_scope :: :managed | :user | :project | :local

  @doc "Valid plugin installation scopes."
  @spec plugin_scopes() :: [plugin_scope()]
  def plugin_scopes, do: [:managed, :user, :project, :local]

  # ---------------------------------------------------------------------------
  # Marketplace name validation
  # ---------------------------------------------------------------------------

  @doc "Validate a marketplace name, returning `:ok` or `{:error, message}`."
  @spec validate_marketplace_name(String.t()) :: :ok | {:error, String.t()}
  def validate_marketplace_name(name) when is_binary(name) do
    cond do
      String.length(name) == 0 ->
        {:error, "Marketplace must have a name"}

      String.contains?(name, " ") ->
        {:error,
         ~S|Marketplace name cannot contain spaces. Use kebab-case (e.g., "my-marketplace")|}

      String.contains?(name, "/") or String.contains?(name, "\\") or
          String.contains?(name, "..") or name == "." ->
        {:error,
         ~S|Marketplace name cannot contain path separators (/ or \), ".." sequences, or be "."|}

      blocked_official_name?(name) ->
        {:error, "Marketplace name impersonates an official Anthropic/Claude marketplace"}

      String.downcase(name) == "inline" ->
        {:error, ~S|Marketplace name "inline" is reserved for --plugin-dir session plugins|}

      String.downcase(name) == "builtin" ->
        {:error, ~S|Marketplace name "builtin" is reserved for built-in plugins|}

      true ->
        :ok
    end
  end

  def validate_marketplace_name(_), do: {:error, "Marketplace name must be a string"}

  # ---------------------------------------------------------------------------
  # Manifest validation helpers
  # ---------------------------------------------------------------------------

  @doc "Validate a plugin manifest map, returning `{:ok, manifest}` or `{:error, errors}`."
  @spec validate_plugin_manifest(map()) :: {:ok, map()} | {:error, [String.t()]}
  def validate_plugin_manifest(data) when is_map(data) do
    errors = []

    errors =
      case Map.get(data, "name") || Map.get(data, :name) do
        nil -> ["Plugin name is required" | errors]
        "" -> ["Plugin name cannot be empty" | errors]
        name when is_binary(name) ->
          if String.contains?(name, " "),
            do: ["Plugin name cannot contain spaces" | errors],
            else: errors

        _ -> ["Plugin name must be a string" | errors]
      end

    if errors == [] do
      {:ok, data}
    else
      {:error, Enum.reverse(errors)}
    end
  end

  def validate_plugin_manifest(_), do: {:error, ["Plugin manifest must be a map"]}

  @doc "Validate a marketplace manifest map."
  @spec validate_marketplace_manifest(map()) :: {:ok, map()} | {:error, [String.t()]}
  def validate_marketplace_manifest(data) when is_map(data) do
    errors = []

    name = Map.get(data, "name") || Map.get(data, :name)

    errors =
      case validate_marketplace_name(name || "") do
        :ok -> errors
        {:error, msg} -> [msg | errors]
      end

    if errors == [] do
      {:ok, data}
    else
      {:error, Enum.reverse(errors)}
    end
  end

  def validate_marketplace_manifest(_), do: {:error, ["Marketplace manifest must be a map"]}

  # ---------------------------------------------------------------------------
  # Dependency reference parsing
  # ---------------------------------------------------------------------------

  @dep_ref_regex ~r/^[a-z0-9][-a-z0-9._]*(@[a-z0-9][-a-z0-9._]*)?(@\^[^@]*)?$/i

  @doc """
  Normalise a dependency reference to a plain `name` or `name@marketplace` string.

  Accepts:
  * `"plugin"` — bare name
  * `"plugin@marketplace"` — qualified
  * `"plugin@mkt@^1.2"` — trailing `@^version` is stripped
  * `%{name: ..., marketplace: ...}` — object form (version fields ignored)
  """
  @spec normalize_dependency_ref(String.t() | map()) ::
          {:ok, String.t()} | {:error, String.t()}
  def normalize_dependency_ref(ref) when is_binary(ref) do
    if Regex.match?(@dep_ref_regex, ref) do
      # Strip trailing @^version
      normalized = Regex.replace(~r/@\^[^@]*$/, ref, "")
      {:ok, normalized}
    else
      {:error, "Dependency must be a plugin name, optionally qualified with @marketplace"}
    end
  end

  def normalize_dependency_ref(%{} = ref) do
    name = Map.get(ref, :name) || Map.get(ref, "name")
    mkt = Map.get(ref, :marketplace) || Map.get(ref, "marketplace")

    if is_binary(name) and name != "" do
      result = if is_binary(mkt) and mkt != "", do: "#{name}@#{mkt}", else: name
      {:ok, result}
    else
      {:error, "Dependency object must have a non-empty name field"}
    end
  end

  def normalize_dependency_ref(_), do: {:error, "Dependency must be a string or object"}
end
