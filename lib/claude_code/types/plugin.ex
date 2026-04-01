defmodule ClaudeCode.Types.Plugin do
  @moduledoc """
  Plugin type definitions.

  Ported from src/types/plugin.ts.

  This module contains type declarations for every plugin-related type in
  the TypeScript source, including `LoadedPlugin`, `PluginError` (a rich
  discriminated union), `PluginLoadResult`, and the helper
  `plugin_error_message/1`.
  """

  # ---------------------------------------------------------------------------
  # Plugin repository
  # ---------------------------------------------------------------------------

  @typedoc "Git repository metadata for a loaded plugin."
  @type plugin_repository :: %{
          url: String.t(),
          branch: String.t(),
          last_updated: String.t() | nil,
          commit_sha: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Plugin config
  # ---------------------------------------------------------------------------

  @typedoc "Top-level plugin configuration (repositories map)."
  @type plugin_config :: %{
          repositories: %{String.t() => plugin_repository()}
        }

  # ---------------------------------------------------------------------------
  # Plugin component types
  # ---------------------------------------------------------------------------

  @typedoc "Component categories that a plugin can contribute."
  @type plugin_component :: :commands | :agents | :skills | :hooks | :output_styles

  # ---------------------------------------------------------------------------
  # Loaded plugin
  # ---------------------------------------------------------------------------

  @typedoc """
  A fully-loaded plugin with all resolved paths and metadata.
  """
  @type loaded_plugin :: %{
          name: String.t(),
          manifest: map(),
          path: String.t(),
          source: String.t(),
          repository: String.t(),
          enabled: boolean() | nil,
          is_builtin: boolean() | nil,
          sha: String.t() | nil,
          commands_path: String.t() | nil,
          commands_paths: [String.t()] | nil,
          commands_metadata: map() | nil,
          agents_path: String.t() | nil,
          agents_paths: [String.t()] | nil,
          skills_path: String.t() | nil,
          skills_paths: [String.t()] | nil,
          output_styles_path: String.t() | nil,
          output_styles_paths: [String.t()] | nil,
          hooks_config: map() | nil,
          mcp_servers: map() | nil,
          lsp_servers: map() | nil,
          settings: map() | nil
        }

  # ---------------------------------------------------------------------------
  # Built-in plugin definition
  # ---------------------------------------------------------------------------

  @typedoc """
  Definition for a built-in plugin that ships with the CLI.
  """
  @type builtin_plugin_definition :: %{
          name: String.t(),
          description: String.t(),
          version: String.t() | nil,
          skills: [map()] | nil,
          hooks: map() | nil,
          mcp_servers: map() | nil,
          is_available: (-> boolean()) | nil,
          default_enabled: boolean() | nil
        }

  # ---------------------------------------------------------------------------
  # Plugin error discriminated union
  # ---------------------------------------------------------------------------

  @typedoc """
  Discriminated union of plugin error types.

  Each variant carries specific contextual data for debugging and user
  guidance.

  Currently used in production:
  - `:generic_error` — various plugin loading failures
  - `:plugin_not_found` — plugin not found in marketplace

  The remaining variants are planned for future use and provide a clear
  roadmap for improving error specificity.
  """
  @type plugin_error ::
          %{type: :path_not_found, source: String.t(), plugin: String.t() | nil, path: String.t(), component: plugin_component()}
          | %{type: :git_auth_failed, source: String.t(), plugin: String.t() | nil, git_url: String.t(), auth_type: :ssh | :https}
          | %{type: :git_timeout, source: String.t(), plugin: String.t() | nil, git_url: String.t(), operation: :clone | :pull}
          | %{type: :network_error, source: String.t(), plugin: String.t() | nil, url: String.t(), details: String.t() | nil}
          | %{type: :manifest_parse_error, source: String.t(), plugin: String.t() | nil, manifest_path: String.t(), parse_error: String.t()}
          | %{type: :manifest_validation_error, source: String.t(), plugin: String.t() | nil, manifest_path: String.t(), validation_errors: [String.t()]}
          | %{type: :plugin_not_found, source: String.t(), plugin_id: String.t(), marketplace: String.t()}
          | %{type: :marketplace_not_found, source: String.t(), marketplace: String.t(), available_marketplaces: [String.t()]}
          | %{type: :marketplace_load_failed, source: String.t(), marketplace: String.t(), reason: String.t()}
          | %{type: :mcp_config_invalid, source: String.t(), plugin: String.t(), server_name: String.t(), validation_error: String.t()}
          | %{type: :mcp_server_suppressed_duplicate, source: String.t(), plugin: String.t(), server_name: String.t(), duplicate_of: String.t()}
          | %{type: :lsp_config_invalid, source: String.t(), plugin: String.t(), server_name: String.t(), validation_error: String.t()}
          | %{type: :hook_load_failed, source: String.t(), plugin: String.t(), hook_path: String.t(), reason: String.t()}
          | %{type: :component_load_failed, source: String.t(), plugin: String.t(), component: plugin_component(), path: String.t(), reason: String.t()}
          | %{type: :mcpb_download_failed, source: String.t(), plugin: String.t(), url: String.t(), reason: String.t()}
          | %{type: :mcpb_extract_failed, source: String.t(), plugin: String.t(), mcpb_path: String.t(), reason: String.t()}
          | %{type: :mcpb_invalid_manifest, source: String.t(), plugin: String.t(), mcpb_path: String.t(), validation_error: String.t()}
          | %{type: :lsp_server_start_failed, source: String.t(), plugin: String.t(), server_name: String.t(), reason: String.t()}
          | %{type: :lsp_server_crashed, source: String.t(), plugin: String.t(), server_name: String.t(), exit_code: integer() | nil, signal: String.t() | nil}
          | %{type: :lsp_request_timeout, source: String.t(), plugin: String.t(), server_name: String.t(), method: String.t(), timeout_ms: non_neg_integer()}
          | %{type: :lsp_request_failed, source: String.t(), plugin: String.t(), server_name: String.t(), method: String.t(), error: String.t()}
          | %{type: :marketplace_blocked_by_policy, source: String.t(), plugin: String.t() | nil, marketplace: String.t(), blocked_by_blocklist: boolean() | nil, allowed_sources: [String.t()]}
          | %{type: :dependency_unsatisfied, source: String.t(), plugin: String.t(), dependency: String.t(), reason: :not_enabled | :not_found}
          | %{type: :plugin_cache_miss, source: String.t(), plugin: String.t(), install_path: String.t()}
          | %{type: :generic_error, source: String.t(), plugin: String.t() | nil, error: String.t()}

  # ---------------------------------------------------------------------------
  # Plugin load result
  # ---------------------------------------------------------------------------

  @typedoc "The result of loading all plugins."
  @type plugin_load_result :: %{
          enabled: [loaded_plugin()],
          disabled: [loaded_plugin()],
          errors: [plugin_error()]
        }

  # ---------------------------------------------------------------------------
  # Error message helper
  # ---------------------------------------------------------------------------

  @doc """
  Returns a human-readable display message for any `plugin_error()`.

  Useful for logging and simple error displays.
  """
  @spec plugin_error_message(plugin_error()) :: String.t()
  def plugin_error_message(%{type: :generic_error, error: e}), do: e

  def plugin_error_message(%{type: :path_not_found, path: p, component: c}),
    do: "Path not found: #{p} (#{c})"

  def plugin_error_message(%{type: :git_auth_failed, auth_type: t, git_url: u}),
    do: "Git authentication failed (#{t}): #{u}"

  def plugin_error_message(%{type: :git_timeout, operation: op, git_url: u}),
    do: "Git #{op} timeout: #{u}"

  def plugin_error_message(%{type: :network_error, url: u, details: nil}),
    do: "Network error: #{u}"

  def plugin_error_message(%{type: :network_error, url: u, details: d}),
    do: "Network error: #{u} - #{d}"

  def plugin_error_message(%{type: :manifest_parse_error, parse_error: e}),
    do: "Manifest parse error: #{e}"

  def plugin_error_message(%{type: :manifest_validation_error, validation_errors: errs}),
    do: "Manifest validation failed: #{Enum.join(errs, ", ")}"

  def plugin_error_message(%{type: :plugin_not_found, plugin_id: id, marketplace: m}),
    do: "Plugin #{id} not found in marketplace #{m}"

  def plugin_error_message(%{type: :marketplace_not_found, marketplace: m}),
    do: "Marketplace #{m} not found"

  def plugin_error_message(%{type: :marketplace_load_failed, marketplace: m, reason: r}),
    do: "Marketplace #{m} failed to load: #{r}"

  def plugin_error_message(%{type: :mcp_config_invalid, server_name: s, validation_error: e}),
    do: "MCP server #{s} invalid: #{e}"

  def plugin_error_message(%{type: :mcp_server_suppressed_duplicate, server_name: s, duplicate_of: dup}) do
    dup_desc =
      case dup do
        "plugin:" <> plugin_name -> ~s(server provided by plugin "#{plugin_name}")
        other -> ~s(already-configured "#{other}")
      end

    ~s(MCP server "#{s}" skipped — same command/URL as #{dup_desc})
  end

  def plugin_error_message(%{type: :hook_load_failed, reason: r}),
    do: "Hook load failed: #{r}"

  def plugin_error_message(%{type: :component_load_failed, component: c, path: p, reason: r}),
    do: "#{c} load failed from #{p}: #{r}"

  def plugin_error_message(%{type: :mcpb_download_failed, url: u, reason: r}),
    do: "Failed to download MCPB from #{u}: #{r}"

  def plugin_error_message(%{type: :mcpb_extract_failed, mcpb_path: p, reason: r}),
    do: "Failed to extract MCPB #{p}: #{r}"

  def plugin_error_message(%{type: :mcpb_invalid_manifest, mcpb_path: p, validation_error: e}),
    do: "MCPB manifest invalid at #{p}: #{e}"

  def plugin_error_message(%{type: :lsp_config_invalid, plugin: pl, server_name: s, validation_error: e}),
    do: ~s(Plugin "#{pl}" has invalid LSP server config for "#{s}": #{e})

  def plugin_error_message(%{type: :lsp_server_start_failed, plugin: pl, server_name: s, reason: r}),
    do: ~s(Plugin "#{pl}" failed to start LSP server "#{s}": #{r})

  def plugin_error_message(%{type: :lsp_server_crashed, plugin: pl, server_name: s, signal: sig})
      when not is_nil(sig),
      do: ~s(Plugin "#{pl}" LSP server "#{s}" crashed with signal #{sig})

  def plugin_error_message(%{type: :lsp_server_crashed, plugin: pl, server_name: s, exit_code: code}),
    do: ~s(Plugin "#{pl}" LSP server "#{s}" crashed with exit code #{code || "unknown"})

  def plugin_error_message(%{type: :lsp_request_timeout, plugin: pl, server_name: s, method: m, timeout_ms: t}),
    do: ~s(Plugin "#{pl}" LSP server "#{s}" timed out on #{m} request after #{t}ms)

  def plugin_error_message(%{type: :lsp_request_failed, plugin: pl, server_name: s, method: m, error: e}),
    do: ~s(Plugin "#{pl}" LSP server "#{s}" #{m} request failed: #{e})

  def plugin_error_message(%{type: :marketplace_blocked_by_policy, marketplace: m, blocked_by_blocklist: true}),
    do: "Marketplace '#{m}' is blocked by enterprise policy"

  def plugin_error_message(%{type: :marketplace_blocked_by_policy, marketplace: m}),
    do: "Marketplace '#{m}' is not in the allowed marketplace list"

  def plugin_error_message(%{type: :dependency_unsatisfied, dependency: dep, reason: :not_enabled}),
    do: ~s(Dependency "#{dep}" is disabled — enable it or remove the dependency)

  def plugin_error_message(%{type: :dependency_unsatisfied, dependency: dep}),
    do: ~s(Dependency "#{dep}" is not found in any configured marketplace)

  def plugin_error_message(%{type: :plugin_cache_miss, plugin: pl, install_path: p}),
    do: ~s(Plugin "#{pl}" not cached at #{p} — run /plugins to refresh)
end
