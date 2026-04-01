defmodule ClaudeCode.Utils.Telemetry.PluginTelemetry do
  @moduledoc """
  Plugin telemetry helpers — shared field builders for plugin lifecycle events.

  Ported from: src/utils/telemetry/pluginTelemetry.ts

  Implements the twin-column privacy pattern: every user-defined-name field
  emits both a raw value and a redacted twin (real name if from an official
  marketplace, otherwise "third-party").

  `plugin_id_hash` provides an opaque per-plugin aggregation key (16 hex
  chars of SHA-256) with no privacy dependency.

  ## Scope taxonomy

  | Scope           | Meaning                                           |
  |-----------------|---------------------------------------------------|
  | `:official`     | Plugin from an allowlisted Anthropic marketplace  |
  | `:default_bundle` | Ships with the product (`@builtin`), auto-enabled |
  | `:org`          | Enterprise admin-pushed via managed settings      |
  | `:user_local`   | User-added marketplace or local plugin            |

  ## Enabled-via taxonomy

  | Value            | Meaning                     |
  |------------------|-----------------------------|
  | `:user_install`  | User explicitly installed   |
  | `:org_policy`    | Organisation pushed         |
  | `:default_enable`| Built-in, always on         |
  | `:seed_mount`    | Injected via seed directory |
  """

  alias ClaudeCode.Utils.Telemetry.Events

  # Fixed salt — never rotated; customers can compute the same hash to
  # reverse-match their own telemetry.
  @plugin_id_hash_salt "claude-plugin-telemetry-v1"

  @official_marketplace_names ~w[anthropic]

  @builtin_marketplace_name "builtin"

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Compute an opaque per-plugin aggregation key (16 hex chars of SHA-256).

  `name` is the plugin name, `marketplace` is the optional marketplace
  identifier.  The marketplace suffix is lowercased for reproducibility.
  """
  @spec hash_plugin_id(String.t(), String.t() | nil) :: String.t()
  def hash_plugin_id(name, marketplace \\ nil) do
    key = if marketplace, do: "#{name}@#{String.downcase(marketplace)}", else: name

    :crypto.hash(:sha256, key <> @plugin_id_hash_salt)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  @doc """
  Return the telemetry scope for a plugin.
  """
  @spec telemetry_plugin_scope(String.t(), String.t() | nil, MapSet.t() | nil) ::
          :official | :default_bundle | :org | :user_local
  def telemetry_plugin_scope(name, marketplace, managed_names \\ nil) do
    cond do
      marketplace == @builtin_marketplace_name -> :default_bundle
      official_marketplace?(marketplace) -> :official
      managed_names && MapSet.member?(managed_names, name) -> :org
      true -> :user_local
    end
  end

  @doc """
  Return how a plugin arrived in the session.
  """
  @spec enabled_via(map(), MapSet.t() | nil, [String.t()]) ::
          :user_install | :org_policy | :default_enable | :seed_mount
  def enabled_via(plugin, managed_names, seed_dirs) do
    cond do
      plugin[:is_builtin] ->
        :default_enable

      managed_names && MapSet.member?(managed_names, plugin[:name]) ->
        :org_policy

      Enum.any?(seed_dirs, fn dir ->
        path = plugin[:path] || ""
        dir_with_sep = if String.ends_with?(dir, "/"), do: dir, else: dir <> "/"
        String.starts_with?(path, dir_with_sep)
      end) ->
        :seed_mount

      true ->
        :user_install
    end
  end

  @doc """
  Build the common plugin telemetry fields for a given name + marketplace.

  Returns a map containing:
  - `plugin_id_hash`
  - `plugin_scope`
  - `plugin_name_redacted`
  - `marketplace_name_redacted`
  - `is_official_plugin`
  """
  @spec build_plugin_telemetry_fields(String.t(), String.t() | nil, MapSet.t() | nil) :: map()
  def build_plugin_telemetry_fields(name, marketplace, managed_names \\ nil) do
    scope = telemetry_plugin_scope(name, marketplace, managed_names)
    is_anthropic_controlled = scope in [:official, :default_bundle]

    %{
      plugin_id_hash: hash_plugin_id(name, marketplace),
      plugin_scope: scope,
      plugin_name_redacted: if(is_anthropic_controlled, do: name, else: "third-party"),
      marketplace_name_redacted:
        if(is_anthropic_controlled && marketplace, do: marketplace, else: "third-party"),
      is_official_plugin: is_anthropic_controlled
    }
  end

  @doc """
  Emit `tengu_plugin_enabled_for_session` for each plugin in `plugins`.
  """
  @spec log_plugins_enabled_for_session([map()], MapSet.t() | nil, [String.t()]) :: :ok
  def log_plugins_enabled_for_session(plugins, managed_names, seed_dirs) do
    Enum.each(plugins, fn plugin ->
      marketplace = parse_marketplace(plugin[:repository])

      fields = build_plugin_telemetry_fields(plugin[:name], marketplace, managed_names)

      meta =
        Map.merge(fields, %{
          "_PROTO_plugin_name" => plugin[:name],
          "enabled_via" => enabled_via(plugin, managed_names, seed_dirs),
          "skill_path_count" => count_paths(plugin, :skills),
          "command_path_count" => count_paths(plugin, :commands),
          "has_mcp" => not is_nil(get_in(plugin, [:manifest, :mcp_servers])),
          "has_hooks" => not is_nil(plugin[:hooks_config])
        })

      meta =
        if marketplace, do: Map.put(meta, "_PROTO_marketplace_name", marketplace), else: meta

      meta =
        case get_in(plugin, [:manifest, :version]) do
          nil -> meta
          v -> Map.put(meta, "version", v)
        end

      Events.log_otel_event("tengu_plugin_enabled_for_session", stringify_values(meta))
    end)

    :ok
  end

  @doc """
  Emit `tengu_plugin_load_failed` for each error in `errors`.
  """
  @spec log_plugin_load_errors([map()], MapSet.t() | nil) :: :ok
  def log_plugin_load_errors(errors, managed_names) do
    Enum.each(errors, fn err ->
      source = err[:source] || ""
      marketplace = parse_marketplace(source)
      name_from_source = parse_plugin_name(source)
      plugin_name = err[:plugin] || name_from_source

      fields = build_plugin_telemetry_fields(plugin_name, marketplace, managed_names)

      meta =
        Map.merge(fields, %{
          "error_category" => err[:type],
          "_PROTO_plugin_name" => plugin_name
        })

      meta =
        if marketplace, do: Map.put(meta, "_PROTO_marketplace_name", marketplace), else: meta

      Events.log_otel_event("tengu_plugin_load_failed", stringify_values(meta))
    end)

    :ok
  end

  @doc """
  Classify a plugin command error into a bounded-cardinality bucket.

  Returns one of: `:network`, `:not_found`, `:permission`, `:validation`,
  `:unknown`.
  """
  @spec classify_plugin_command_error(term()) ::
          :network | :not_found | :permission | :validation | :unknown
  def classify_plugin_command_error(error) do
    msg = error_message(error)

    cond do
      Regex.match?(
        ~r/ENOTFOUND|ECONNREFUSED|EAI_AGAIN|ETIMEDOUT|ECONNRESET|network|Could not resolve|Connection refused|timed out/i,
        msg
      ) ->
        :network

      Regex.match?(~r/\b404\b|not found|does not exist|no such plugin/i, msg) ->
        :not_found

      Regex.match?(~r/\b40[13]\b|EACCES|EPERM|permission denied|unauthorized/i, msg) ->
        :permission

      Regex.match?(~r/invalid|malformed|schema|validation|parse error/i, msg) ->
        :validation

      true ->
        :unknown
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────

  @spec official_marketplace?(String.t() | nil) :: boolean()
  defp official_marketplace?(nil), do: false
  defp official_marketplace?(name), do: String.downcase(name) in @official_marketplace_names

  @spec parse_marketplace(String.t() | nil) :: String.t() | nil
  defp parse_marketplace(nil), do: nil

  defp parse_marketplace(repository) do
    case String.split(repository, "@", parts: 2) do
      [_name, marketplace] -> marketplace
      _ -> nil
    end
  end

  @spec parse_plugin_name(String.t()) :: String.t()
  defp parse_plugin_name(source) do
    case String.split(source, "@", parts: 2) do
      [name | _] -> name
      _ -> source
    end
  end

  @spec count_paths(map(), :skills | :commands) :: non_neg_integer()
  defp count_paths(plugin, :skills) do
    base = if plugin[:skills_path], do: 1, else: 0
    extra = length(plugin[:skills_paths] || [])
    base + extra
  end

  defp count_paths(plugin, :commands) do
    base = if plugin[:commands_path], do: 1, else: 0
    extra = length(plugin[:commands_paths] || [])
    base + extra
  end

  @spec error_message(term()) :: String.t()
  defp error_message(error) when is_binary(error), do: error
  defp error_message(%{message: msg}), do: to_string(msg)
  defp error_message(error), do: inspect(error)

  @spec stringify_values(map()) :: map()
  defp stringify_values(map) do
    Map.new(map, fn {k, v} ->
      {to_string(k), if(is_atom(v), do: Atom.to_string(v), else: to_string(v))}
    end)
  end
end
