defmodule ClaudeCode.Utils.Plugins.DependencyResolver do
  @moduledoc """
  Plugin dependency resolution — pure functions, no I/O.

  Mirrors `plugins/dependencyResolver.ts`.

  Semantics are `apt`-style: a dependency is a *presence guarantee*, not a
  module graph. Plugin A depending on Plugin B means "B's namespaced
  components (MCP servers, commands, agents) must be available when A runs."

  Two entry points:
  - `resolve_dependency_closure/4` — install-time DFS walk, cycle detection
  - `verify_and_demote/1` — load-time fixed-point check, demotes plugins
    with unsatisfied deps (session-local, does NOT write settings)
  """

  alias ClaudeCode.Utils.Plugins.PluginIdentifier

  # Synthetic marketplace sentinel for `--plugin-dir` plugins.
  # Not a real marketplace — bare deps from these plugins cannot inherit it.
  @inline_marketplace "inline"

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type plugin_id :: String.t()

  @type dependency_lookup_result :: %{optional(:dependencies) => [String.t()]}

  @type resolution_result ::
          {:ok, [plugin_id()]}
          | {:error, :cycle, chain :: [plugin_id()]}
          | {:error, :not_found, missing :: plugin_id(), required_by :: plugin_id()}
          | {:error, :cross_marketplace, dependency :: plugin_id(), required_by :: plugin_id()}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Normalize a dependency reference to fully-qualified "name@marketplace" form.

  Bare names (no @) inherit the marketplace of the declaring plugin.
  Cross-marketplace deps are blocked anyway, so the @-suffix is boilerplate
  in the common case.

  EXCEPTION: if the declaring plugin is @inline, bare deps are returned
  unchanged. `inline` is a synthetic sentinel, not a real marketplace.
  """
  @spec qualify_dependency(String.t(), String.t()) :: String.t()
  def qualify_dependency(dep, declaring_plugin_id) do
    if PluginIdentifier.parse_plugin_identifier(dep).marketplace do
      dep
    else
      mkt = PluginIdentifier.parse_plugin_identifier(declaring_plugin_id).marketplace

      if is_nil(mkt) or mkt == @inline_marketplace do
        dep
      else
        "#{dep}@#{mkt}"
      end
    end
  end

  @doc """
  Walk the transitive dependency closure of `root_id` via DFS.

  The returned closure ALWAYS contains `root_id`, plus every transitive
  dependency that is NOT in `already_enabled`. Already-enabled deps are
  skipped (not recursed into) — this avoids surprise settings writes when
  a dep is already installed at a different scope.

  Cross-marketplace dependencies are BLOCKED by default. Two escapes:
  1. Install the cross-mkt dep yourself first (already-enabled, skipped).
  2. The ROOT marketplace's `allow_cross_marketplace_dependencies_on` allowlist.

  The `lookup` function receives a plugin_id and must return
  `{:ok, %{dependencies: [...]}}` or `{:ok, nil}` if not found.
  """
  @spec resolve_dependency_closure(
          plugin_id(),
          (plugin_id() -> {:ok, dependency_lookup_result() | nil}),
          MapSet.t(),
          MapSet.t()
        ) :: resolution_result()
  def resolve_dependency_closure(
        root_id,
        lookup,
        already_enabled,
        allowed_cross_marketplaces \\ MapSet.new()
      ) do
    root_marketplace = PluginIdentifier.parse_plugin_identifier(root_id).marketplace
    state = %{closure: [], visited: MapSet.new(), stack: []}

    case do_walk(root_id, root_id, root_marketplace, already_enabled, allowed_cross_marketplaces, lookup, state) do
      {:ok, %{closure: closure}} ->
        {:ok, closure}

      {:error, _} = err ->
        err
    end
  end

  defp do_walk(id, required_by, root_marketplace, already_enabled, allowed_cross, lookup, state) do
    # Skip already-enabled DEPENDENCIES (not the root)
    if id != hd(state.stack ++ [id]) == false and
         id != required_by and
         MapSet.member?(already_enabled, id) do
      {:ok, state}
    else
      do_walk_unchecked(id, required_by, root_marketplace, already_enabled, allowed_cross, lookup, state)
    end
  end

  defp do_walk_unchecked(id, required_by, root_marketplace, already_enabled, allowed_cross, lookup, state) do
    # For non-root IDs, check already_enabled skip
    root_id = get_root_id(state)
    skip = id != root_id and MapSet.member?(already_enabled, id)

    if skip do
      {:ok, state}
    else
      id_marketplace = PluginIdentifier.parse_plugin_identifier(id).marketplace

      # Cross-marketplace check
      cross_mkt_blocked =
        id_marketplace != root_marketplace and
          not (is_binary(id_marketplace) and MapSet.member?(allowed_cross, id_marketplace))

      cond do
        cross_mkt_blocked ->
          {:error, :cross_marketplace, id, required_by}

        Enum.member?(state.stack, id) ->
          {:error, :cycle, state.stack ++ [id]}

        MapSet.member?(state.visited, id) ->
          {:ok, state}

        true ->
          state = %{state | visited: MapSet.put(state.visited, id), stack: state.stack ++ [id]}

          case lookup.(id) do
            {:ok, nil} ->
              {:error, :not_found, id, required_by}

            {:ok, entry} ->
              deps = Map.get(entry, :dependencies) || Map.get(entry, "dependencies") || []

              case walk_deps(deps, id, root_marketplace, already_enabled, allowed_cross, lookup, state) do
                {:ok, state} ->
                  # Pop the stack and add to closure
                  state = %{
                    state
                    | stack: Enum.drop(state.stack, -1),
                      closure: state.closure ++ [id]
                  }

                  {:ok, state}

                err ->
                  err
              end
          end
      end
    end
  end

  defp get_root_id(%{stack: []}), do: nil
  defp get_root_id(%{stack: [first | _]}), do: first

  defp walk_deps([], _declaring, _root_mkt, _already, _allowed, _lookup, state), do: {:ok, state}

  defp walk_deps([raw_dep | rest], declaring, root_marketplace, already_enabled, allowed_cross, lookup, state) do
    dep = qualify_dependency(raw_dep, declaring)

    case do_walk_unchecked(dep, declaring, root_marketplace, already_enabled, allowed_cross, lookup, state) do
      {:ok, state} ->
        walk_deps(rest, declaring, root_marketplace, already_enabled, allowed_cross, lookup, state)

      err ->
        err
    end
  end

  @doc """
  Load-time safety net: for each enabled plugin, verify all manifest
  dependencies are also in the enabled set. Demote any that fail.

  Fixed-point loop: demoting plugin A may break plugin B that depends on A,
  so we iterate until nothing changes.

  Returns `{demoted, errors}` where `demoted` is a MapSet of plugin IDs to
  demote and `errors` is a list of plugin error maps. Does NOT mutate input.
  """
  @spec verify_and_demote([map()]) :: %{demoted: MapSet.t(), errors: [map()]}
  def verify_and_demote(plugins) when is_list(plugins) do
    known = MapSet.new(plugins, & &1.source)
    enabled_set = plugins |> Enum.filter(& &1.enabled) |> MapSet.new(& &1.source)

    # Name-only indexes for bare deps from --plugin-dir (@inline) plugins
    known_by_name = MapSet.new(plugins, fn p -> PluginIdentifier.parse_plugin_identifier(p.source).name end)

    enabled_by_name =
      Enum.reduce(enabled_set, %{}, fn id, acc ->
        name = PluginIdentifier.parse_plugin_identifier(id).name
        Map.update(acc, name, 1, &(&1 + 1))
      end)

    {final_enabled, _enabled_by_name, errors} =
      iterate_until_stable(plugins, enabled_set, enabled_by_name, known, known_by_name, [])

    demoted =
      plugins
      |> Enum.filter(fn p -> p.enabled and not MapSet.member?(final_enabled, p.source) end)
      |> MapSet.new(& &1.source)

    %{demoted: demoted, errors: errors}
  end

  defp iterate_until_stable(plugins, enabled, enabled_by_name, known, known_by_name, errors) do
    {new_enabled, new_ebn, new_errors, changed} =
      Enum.reduce(plugins, {enabled, enabled_by_name, errors, false}, fn p, {en, ebn, errs, ch} ->
        if not MapSet.member?(en, p.source) do
          {en, ebn, errs, ch}
        else
          deps = p.manifest[:dependencies] || p.manifest["dependencies"] || []

          case find_unsatisfied_dep(deps, p.source, en, ebn) do
            nil ->
              {en, ebn, errs, ch}

            {dep, is_bare} ->
              new_en = MapSet.delete(en, p.source)
              name = PluginIdentifier.parse_plugin_identifier(p.source).name
              count = Map.get(ebn, name, 0)

              new_ebn =
                if count <= 1,
                  do: Map.delete(ebn, name),
                  else: Map.put(ebn, name, count - 1)

              reason =
                if (is_bare and MapSet.member?(known_by_name, dep)) or
                     (not is_bare and MapSet.member?(known, dep)),
                   do: "not-enabled",
                   else: "not-found"

              err = %{
                type: "dependency-unsatisfied",
                source: p.source,
                plugin: p.name,
                dependency: dep,
                reason: reason
              }

              {new_en, new_ebn, errs ++ [err], true}
          end
        end
      end)

    if changed do
      iterate_until_stable(plugins, new_enabled, new_ebn, known, known_by_name, new_errors)
    else
      {new_enabled, new_ebn, new_errors}
    end
  end

  defp find_unsatisfied_dep([], _plugin_source, _enabled, _enabled_by_name), do: nil

  defp find_unsatisfied_dep([raw_dep | rest], plugin_source, enabled, enabled_by_name) do
    dep = qualify_dependency(raw_dep, plugin_source)
    is_bare = is_nil(PluginIdentifier.parse_plugin_identifier(dep).marketplace)

    satisfied =
      if is_bare,
        do: Map.get(enabled_by_name, dep, 0) > 0,
        else: MapSet.member?(enabled, dep)

    if not satisfied do
      {dep, is_bare}
    else
      find_unsatisfied_dep(rest, plugin_source, enabled, enabled_by_name)
    end
  end

  @doc """
  Find all enabled plugins that declare `plugin_id` as a dependency.

  Used to warn on uninstall/disable ("required by: X, Y").
  Returns names of plugins that will break if `plugin_id` goes away.
  """
  @spec find_reverse_dependents(plugin_id(), [map()]) :: [String.t()]
  def find_reverse_dependents(plugin_id, plugins) do
    %{name: target_name} = PluginIdentifier.parse_plugin_identifier(plugin_id)

    plugins
    |> Enum.filter(fn p ->
      p.enabled and
        p.source != plugin_id and
        (p.manifest[:dependencies] || p.manifest["dependencies"] || [])
        |> Enum.any?(fn d ->
          qualified = qualify_dependency(d, p.source)

          if PluginIdentifier.parse_plugin_identifier(qualified).marketplace do
            qualified == plugin_id
          else
            qualified == target_name
          end
        end)
    end)
    |> Enum.map(& &1.name)
  end

  @doc """
  Build the set of plugin IDs currently enabled at a given settings scope.

  Matches `true` (plain enable) AND list values (version constraints).
  """
  @spec get_enabled_plugin_ids_for_scope(atom()) :: MapSet.t()
  def get_enabled_plugin_ids_for_scope(setting_source) do
    settings =
      if Code.ensure_loaded?(ClaudeCode.Utils.Settings.Settings) do
        ClaudeCode.Utils.Settings.Settings.get_settings_for_source(setting_source)
      else
        nil
      end

    enabled_plugins =
      (settings && (Map.get(settings, "enabledPlugins") || Map.get(settings, :enabled_plugins))) ||
        %{}

    enabled_plugins
    |> Enum.filter(fn {_k, v} -> v == true or is_list(v) end)
    |> Enum.map(fn {k, _} -> k end)
    |> MapSet.new()
  end

  @doc """
  Format the "(+ N dependencies)" suffix for install success messages.
  Returns empty string when `installed_deps` is empty.
  """
  @spec format_dependency_count_suffix([String.t()]) :: String.t()
  def format_dependency_count_suffix([]), do: ""

  def format_dependency_count_suffix(installed_deps) do
    n = length(installed_deps)
    label = if n == 1, do: "dependency", else: "dependencies"
    " (+ #{n} #{label})"
  end

  @doc """
  Format the "warning: required by X, Y" suffix for uninstall/disable results.
  Returns empty string when no dependents.
  """
  @spec format_reverse_dependents_suffix([String.t()] | nil) :: String.t()
  def format_reverse_dependents_suffix(nil), do: ""
  def format_reverse_dependents_suffix([]), do: ""

  def format_reverse_dependents_suffix(rdeps) do
    " \u2014 warning: required by #{Enum.join(rdeps, ", ")}"
  end
end
