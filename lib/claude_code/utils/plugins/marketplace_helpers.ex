defmodule ClaudeCode.Utils.Plugins.MarketplaceHelpers do
  @moduledoc """
  Marketplace helper utilities.

  Mirrors `plugins/marketplaceHelpers.ts`.

  Provides source comparison, policy enforcement, host/path extraction, and
  user-facing formatting functions used throughout the marketplace system.
  """

  require Logger

  alias ClaudeCode.Utils.Settings.Settings

  # ---------------------------------------------------------------------------
  # Failure formatting
  # ---------------------------------------------------------------------------

  @max_show 2

  @doc """
  Format plugin failure details for user display.

  `include_reasons: true` → `"plugin-a (reason); plugin-b (reason) and N more"`
  `include_reasons: false` → `"plugin-a, plugin-b and N more"`
  """
  @spec format_failure_details([%{name: String.t(), reason: String.t() | nil}], boolean()) ::
          String.t()
  def format_failure_details(failures, include_reasons?) do
    shown = Enum.take(failures, @max_show)

    details =
      shown
      |> Enum.map(fn f ->
        reason = f[:reason] || f[:error] || "unknown error"
        if include_reasons?, do: "#{f.name} (#{reason})", else: f.name
      end)
      |> Enum.join(if(include_reasons?, do: "; ", else: ", "))

    remaining = length(failures) - @max_show
    more = if remaining > 0, do: " and #{remaining} more", else: ""
    "#{details}#{more}"
  end

  @doc "Format marketplace loading failures into an appropriate user message."
  @spec format_marketplace_loading_errors(
          [%{name: String.t(), error: String.t()}],
          non_neg_integer()
        ) :: %{type: :warning | :error, message: String.t()} | nil
  def format_marketplace_loading_errors([], _success_count), do: nil

  def format_marketplace_loading_errors(failures, success_count) do
    if success_count > 0 do
      msg =
        case failures do
          [f] ->
            "Warning: Failed to load marketplace '#{f.name}': #{f.error}"

          _ ->
            names = failures |> Enum.map(& &1.name) |> Enum.join(", ")
            "Warning: Failed to load #{length(failures)} marketplaces: #{names}"
        end

      %{type: :warning, message: msg}
    else
      details = failures |> Enum.map(&"#{&1.name}: #{&1.error}") |> Enum.join("; ")
      %{type: :error, message: "Failed to load all marketplaces. Errors: #{details}"}
    end
  end

  # ---------------------------------------------------------------------------
  # Source display
  # ---------------------------------------------------------------------------

  @doc "Return a user-readable string for a marketplace source."
  @spec format_source_for_display(map()) :: String.t()
  def format_source_for_display(source) when is_map(source) do
    case Map.get(source, :source) || Map.get(source, "source") do
      "github" -> Map.get(source, :repo) || Map.get(source, "repo") || "unknown"
      "url" -> Map.get(source, :url) || Map.get(source, "url") || "unknown"
      "git" -> Map.get(source, :url) || Map.get(source, "url") || "unknown"
      "directory" -> Map.get(source, :path) || Map.get(source, "path") || "unknown"
      "file" -> Map.get(source, :path) || Map.get(source, "path") || "unknown"
      "settings" ->
        name = Map.get(source, :name) || Map.get(source, "name") || "unknown"
        "settings:#{name}"

      _ ->
        "Unknown source"
    end
  end

  @doc "Create a plugin ID from plugin name and marketplace name."
  @spec create_plugin_id(String.t(), String.t()) :: String.t()
  def create_plugin_id(plugin_name, marketplace_name), do: "#{plugin_name}@#{marketplace_name}"

  # ---------------------------------------------------------------------------
  # Policy: strict allowlist
  # ---------------------------------------------------------------------------

  @doc """
  Return the strict marketplace source allowlist from policy settings, or `nil`
  if no restriction is in place.
  """
  @spec get_strict_known_marketplaces() :: [map()] | nil
  def get_strict_known_marketplaces do
    policy = Settings.get_settings_for_source(:policy_settings) || %{}

    case Map.get(policy, "strictKnownMarketplaces") || Map.get(policy, :strict_known_marketplaces) do
      nil -> nil
      list when is_list(list) -> list
      _ -> nil
    end
  end

  @doc """
  Return the marketplace source blocklist from policy settings, or `nil` if no
  blocklist is in place.
  """
  @spec get_blocked_marketplaces() :: [map()] | nil
  def get_blocked_marketplaces do
    policy = Settings.get_settings_for_source(:policy_settings) || %{}

    case Map.get(policy, "blockedMarketplaces") || Map.get(policy, :blocked_marketplaces) do
      nil -> nil
      list when is_list(list) -> list
      _ -> nil
    end
  end

  @doc "Return the custom plugin trust message from policy settings, or `nil`."
  @spec get_plugin_trust_message() :: String.t() | nil
  def get_plugin_trust_message do
    policy = Settings.get_settings_for_source(:policy_settings) || %{}
    Map.get(policy, "pluginTrustMessage") || Map.get(policy, :plugin_trust_message)
  end

  # ---------------------------------------------------------------------------
  # Policy: allowlist / blocklist checks
  # ---------------------------------------------------------------------------

  @doc """
  True if `source` passes the policy allowlist check.

  If no allowlist is set, all sources are allowed.  If an allowlist is set,
  the source must match at least one entry.
  """
  @spec source_allowed_by_policy?(map()) :: boolean()
  def source_allowed_by_policy?(source) do
    case get_strict_known_marketplaces() do
      nil -> true
      allowed -> Enum.any?(allowed, &sources_match?(&1, source))
    end
  end

  @doc "True if `source` is blocked by the policy blocklist."
  @spec source_in_blocklist?(map()) :: boolean()
  def source_in_blocklist?(source) do
    case get_blocked_marketplaces() do
      nil -> false
      blocked -> Enum.any?(blocked, &sources_match?(&1, source))
    end
  end

  @doc """
  Get host-pattern entries from the allowlist.  Used for informational display
  of policy restrictions.
  """
  @spec get_host_patterns_from_allowlist() :: [map()]
  def get_host_patterns_from_allowlist do
    case get_strict_known_marketplaces() do
      nil -> []
      list -> Enum.filter(list, fn s -> (s["source"] || s[:source]) == "hostPattern" end)
    end
  end

  # ---------------------------------------------------------------------------
  # Source comparison
  # ---------------------------------------------------------------------------

  @doc "True if two marketplace source maps are logically equal."
  @spec sources_match?(map(), map()) :: boolean()
  def sources_match?(a, b) when is_map(a) and is_map(b) do
    source_a = Map.get(a, :source) || Map.get(a, "source")
    source_b = Map.get(b, :source) || Map.get(b, "source")

    if source_a != source_b do
      false
    else
      case source_a do
        "url" -> get_field(a, :url) == get_field(b, :url)

        "github" ->
          get_field(a, :repo) == get_field(b, :repo) and
            normalize_optional(get_field(a, :ref)) == normalize_optional(get_field(b, :ref)) and
            normalize_optional(get_field(a, :path)) == normalize_optional(get_field(b, :path))

        "git" ->
          get_field(a, :url) == get_field(b, :url) and
            normalize_optional(get_field(a, :ref)) == normalize_optional(get_field(b, :ref)) and
            normalize_optional(get_field(a, :path)) == normalize_optional(get_field(b, :path))

        "npm" -> get_field(a, :package) == get_field(b, :package)

        s when s in ["file", "directory"] ->
          get_field(a, :path) == get_field(b, :path)

        "settings" ->
          get_field(a, :name) == get_field(b, :name) and
            get_field(a, :plugins) == get_field(b, :plugins)

        "hostPattern" ->
          does_source_match_host_pattern?(b, get_field(a, :host_pattern) || get_field(a, "hostPattern"))

        "pathPattern" ->
          does_source_match_path_pattern?(b, get_field(a, :path_pattern) || get_field(a, "pathPattern"))

        _ ->
          false
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Host / path extraction for hostPattern matching
  # ---------------------------------------------------------------------------

  @doc """
  Extract the host/domain from a marketplace source for `hostPattern` matching.

  Returns `nil` for npm, file, directory sources (not supported for host matching).
  """
  @spec extract_host_from_source(map()) :: String.t() | nil
  def extract_host_from_source(source) when is_map(source) do
    case Map.get(source, :source) || Map.get(source, "source") do
      "github" ->
        "github.com"

      "git" ->
        url = Map.get(source, :url) || Map.get(source, "url") || ""
        extract_host_from_git_url(url)

      "url" ->
        url = Map.get(source, :url) || Map.get(source, "url") || ""
        extract_host_from_https_url(url)

      _ ->
        nil
    end
  end

  defp extract_host_from_git_url(url) do
    # SSH: git@HOST:path
    case Regex.run(~r/^[^@]+@([^:]+):/, url) do
      [_, host] ->
        host

      nil ->
        # HTTPS
        extract_host_from_https_url(url)
    end
  end

  defp extract_host_from_https_url(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) -> host
      _ -> nil
    end
  end

  defp does_source_match_host_pattern?(source, pattern) when is_binary(pattern) do
    case extract_host_from_source(source) do
      nil ->
        false

      host ->
        case Regex.compile(pattern) do
          {:ok, re} -> Regex.match?(re, host)
          {:error, _} ->
            Logger.error("Invalid hostPattern regex: #{pattern}")
            false
        end
    end
  end

  defp does_source_match_host_pattern?(_, _), do: false

  defp does_source_match_path_pattern?(source, pattern) when is_binary(pattern) do
    path =
      Map.get(source, :path) || Map.get(source, "path") ||
        case Map.get(source, :source) || Map.get(source, "source") do
          s when s in ["file", "directory"] -> ""
          _ -> nil
        end

    if is_binary(path) do
      case Regex.compile(pattern) do
        {:ok, re} -> Regex.match?(re, path)
        {:error, _} ->
          Logger.error("Invalid pathPattern regex: #{pattern}")
          false
      end
    else
      false
    end
  end

  defp does_source_match_path_pattern?(_, _), do: false

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp get_field(map, atom_key) when is_atom(atom_key) do
    Map.get(map, atom_key) || Map.get(map, Atom.to_string(atom_key))
  end

  defp normalize_optional(nil), do: nil
  defp normalize_optional(""), do: nil
  defp normalize_optional(v), do: v
end
