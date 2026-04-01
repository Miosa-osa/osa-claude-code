defmodule ClaudeCode.Utils.Plugins.Reconciler do
  @moduledoc """
  Marketplace reconciler — makes `known_marketplaces.json` consistent with
  declared intent in settings.

  Mirrors `plugins/reconciler.ts`.

  Two layers:
  - `diff_marketplaces/3` — pure comparison (resolves relative local paths for
    stable cross-worktree comparisons)
  - `reconcile_marketplaces/1` — diff + additive install/update (never deletes)

  ## Types

  A `MarketplaceDiff` is:

  ```elixir
  %{
    missing: [name],
    source_changed: [%{name:, declared_source:, materialized_source:}],
    up_to_date: [name]
  }
  ```

  A `ReconcileResult` is:

  ```elixir
  %{installed: [], updated: [], failed: [], up_to_date: [], skipped: []}
  ```
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Public API – diff
  # ---------------------------------------------------------------------------

  @doc """
  Compare declared intent (settings) against materialized state (known_marketplaces.json).

  Resolves relative `directory`/`file` paths in `declared` before comparing,
  so project settings with `./path` match the JSON's absolute path. Uses the
  canonical git root of `project_root` to stay stable across worktrees.

  Options:
  - `:project_root` — override the base directory for relative path resolution
  """
  @spec diff_marketplaces(map(), map(), keyword()) :: map()
  def diff_marketplaces(declared, materialized, opts \\ []) do
    project_root = Keyword.get(opts, :project_root, nil)

    Enum.reduce(declared, %{missing: [], source_changed: [], up_to_date: []}, fn
      {name, intent}, acc ->
        state = Map.get(materialized, name)
        normalized_intent = normalize_source(intent["source"] || intent[:source], project_root)

        cond do
          is_nil(state) ->
            Map.update!(acc, :missing, &[name | &1])

          intent["sourceIsFallback"] || intent[:source_is_fallback] ->
            # Fallback: presence suffices — don't compare sources
            Map.update!(acc, :up_to_date, &[name | &1])

          normalized_intent != (state["source"] || state[:source]) ->
            entry = %{
              name: name,
              declared_source: normalized_intent,
              materialized_source: state["source"] || state[:source]
            }
            Map.update!(acc, :source_changed, &[entry | &1])

          true ->
            Map.update!(acc, :up_to_date, &[name | &1])
        end
    end)
    |> then(fn diff ->
      %{
        missing: Enum.reverse(diff.missing),
        source_changed: Enum.reverse(diff.source_changed),
        up_to_date: Enum.reverse(diff.up_to_date)
      }
    end)
  end

  @doc """
  Make `known_marketplaces.json` consistent with declared intent.
  Idempotent. Additive only — never deletes existing entries.

  Options:
  - `:skip` — `fun(name, source) :: boolean()` — skip a declared marketplace
  - `:on_progress` — `fun(event) :: any()` — progress callback
    Events: `{:installing, name, action, index, total}`,
            `{:installed, name, already_materialized}`,
            `{:failed, name, error}`
  """
  @spec reconcile_marketplaces(keyword()) :: map()
  def reconcile_marketplaces(opts \\ []) do
    skip_fn = Keyword.get(opts, :skip, nil)
    on_progress = Keyword.get(opts, :on_progress, nil)
    empty = %{installed: [], updated: [], failed: [], up_to_date: [], skipped: []}

    declared = get_declared_marketplaces()

    if map_size(declared) == 0 do
      empty
    else
      materialized =
        case load_known_marketplaces_config() do
          {:ok, map} -> map
          _ -> %{}
        end

      project_root = get_original_cwd()
      diff = diff_marketplaces(declared, materialized, project_root: project_root)

      work =
        Enum.map(diff.missing, fn name ->
          source = normalize_source(get_in(declared, [name, "source"]) || get_in(declared, [name, :source]))
          %{name: name, source: source, action: :install}
        end) ++
        Enum.map(diff.source_changed, fn %{name: name, declared_source: decl_src} ->
          %{name: name, source: decl_src, action: :update}
        end)

      {skipped, to_process} =
        Enum.reduce(work, {[], []}, fn item, {skipped_acc, process_acc} ->
          cond do
            skip_fn && skip_fn.(item.name, item.source) ->
              {skipped_acc ++ [item.name], process_acc}

            item.action == :update and local_marketplace_source?(item.source) and
                not path_exists?(item.source["path"] || item.source[:path]) ->
              Logger.debug(
                "[reconcile] '#{item.name}' declared path does not exist; keeping materialized entry"
              )
              {skipped_acc ++ [item.name], process_acc}

            true ->
              {skipped_acc, process_acc ++ [item]}
          end
        end)

      if to_process == [] do
        %{empty | up_to_date: diff.up_to_date, skipped: skipped}
      else
        names_actions = Enum.map_join(to_process, ", ", &"#{&1.name}(#{&1.action})")
        Logger.debug("[reconcile] #{length(to_process)} marketplace(s): #{names_actions}")

        {installed, updated, failed} =
          to_process
          |> Enum.with_index(1)
          |> Enum.reduce({[], [], []}, fn {item, idx}, {inst, upd, fail} ->
            if on_progress do
              on_progress.({:installing, item.name, item.action, idx, length(to_process)})
            end

            case add_marketplace_source(item.source) do
              {:ok, result} ->
                if on_progress do
                  already = Map.get(result, :already_materialized, false)
                  on_progress.({:installed, item.name, already})
                end

                if item.action == :install do
                  {inst ++ [item.name], upd, fail}
                else
                  {inst, upd ++ [item.name], fail}
                end

              {:error, reason} ->
                error = inspect(reason)
                fail_entry = %{name: item.name, error: error}
                if on_progress, do: on_progress.({:failed, item.name, error})
                Logger.error("Failed to reconcile marketplace #{item.name}: #{error}")
                {inst, upd, fail ++ [fail_entry]}
            end
          end)

        %{
          installed: installed,
          updated: updated,
          failed: failed,
          up_to_date: diff.up_to_date,
          skipped: skipped
        }
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  # Normalize a marketplace source, resolving relative `directory`/`file` paths
  # against the canonical git root (stable across worktrees).
  defp normalize_source(nil), do: nil
  defp normalize_source(source), do: normalize_source(source, nil)

  defp normalize_source(nil, _project_root), do: nil

  defp normalize_source(source, project_root) when is_map(source) do
    src_type = source["source"] || source[:source]

    if src_type in ["directory", "file"] do
      path = source["path"] || source[:path] || ""

      if not Path.type(path) == :absolute do
        base = project_root || get_original_cwd()
        canonical_root = find_canonical_git_root(base) || base
        Map.put(source, "path", Path.expand(path, canonical_root))
      else
        source
      end
    else
      source
    end
  end

  defp normalize_source(source, _project_root), do: source

  defp local_marketplace_source?(source) when is_map(source) do
    src = source["source"] || source[:source]
    src in ["directory", "file"]
  end
  defp local_marketplace_source?(_), do: false

  defp path_exists?(nil), do: false
  defp path_exists?(path), do: File.exists?(path)

  defp get_declared_marketplaces do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.MarketplaceManager) and
         function_exported?(ClaudeCode.Utils.Plugins.MarketplaceManager, :get_declared_marketplaces, 0) do
      ClaudeCode.Utils.Plugins.MarketplaceManager.get_declared_marketplaces()
    else
      %{}
    end
  end

  defp load_known_marketplaces_config do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.MarketplaceManager) and
         function_exported?(ClaudeCode.Utils.Plugins.MarketplaceManager, :load_known_marketplaces_config, 0) do
      ClaudeCode.Utils.Plugins.MarketplaceManager.load_known_marketplaces_config()
    else
      {:ok, %{}}
    end
  end

  defp add_marketplace_source(source) do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.MarketplaceManager) and
         function_exported?(ClaudeCode.Utils.Plugins.MarketplaceManager, :add_marketplace_source, 1) do
      ClaudeCode.Utils.Plugins.MarketplaceManager.add_marketplace_source(source)
    else
      {:error, :not_available}
    end
  end

  defp get_original_cwd do
    if Code.ensure_loaded?(ClaudeCode.Bootstrap.State) and
         function_exported?(ClaudeCode.Bootstrap.State, :get_original_cwd, 0) do
      ClaudeCode.Bootstrap.State.get_original_cwd() || File.cwd!()
    else
      File.cwd!()
    end
  end

  defp find_canonical_git_root(path) do
    if Code.ensure_loaded?(ClaudeCode.Utils.Git) and
         function_exported?(ClaudeCode.Utils.Git, :find_canonical_git_root, 1) do
      ClaudeCode.Utils.Git.find_canonical_git_root(path)
    else
      nil
    end
  end
end
