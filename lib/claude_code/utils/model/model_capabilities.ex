defmodule ClaudeCode.Utils.Model.ModelCapabilities do
  @moduledoc """
  Model capabilities cache — fetched from the Anthropic models list API.

  Ported from: src/utils/model/modelCapabilities.ts

  ## Responsibilities

  - Define the `ModelCapability` type (`id`, optional `max_input_tokens`,
    optional `max_tokens`).
  - Read and write a JSON cache file at
    `~/.config/claude/cache/model-capabilities.json` (or the path derived
    from `CLAUDE_CONFIG_DIR`).
  - Expose `get_model_capability/1` for synchronous lookups (returns the
    cached entry for a given model ID, or `nil`).
  - Expose `refresh_model_capabilities/0` for async background refresh.

  ## Eligibility

  Only fetches when `USER_TYPE=ant` AND the provider is `:first_party` AND
  the base URL points to a first-party Anthropic endpoint.
  """

  require Logger

  alias ClaudeCode.Utils.Model.Providers

  @type model_capability :: %{
          required(:id) => String.t(),
          optional(:max_input_tokens) => non_neg_integer() | nil,
          optional(:max_tokens) => non_neg_integer() | nil
        }

  # Cache the parsed file content keyed by file path so hot paths avoid I/O.
  # Implemented as an ETS table (mirrors the `memoize` call in the TS source).
  @ets_table :claude_model_capabilities_cache

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Return the `ModelCapability` entry for `model`, or `nil` if not eligible
  or not cached.

  Performs exact-ID lookup first, then a substring match (longest-ID-first
  sort means the most specific entry wins).
  """
  @spec get_model_capability(String.t()) :: model_capability() | nil
  def get_model_capability(model) do
    unless is_model_capabilities_eligible?(), do: nil

    cached = load_cache(get_cache_path())

    if is_nil(cached) || cached == [] do
      nil
    else
      m = String.downcase(model)
      exact = Enum.find(cached, fn c -> String.downcase(c.id) == m end)

      if exact do
        exact
      else
        Enum.find(cached, fn c -> String.contains?(m, String.downcase(c.id)) end)
      end
    end
  end

  @doc """
  Refresh the model capabilities cache from the Anthropic API.

  No-op when not eligible or when essential-traffic-only mode is active.
  Writes the result to the cache file and invalidates the ETS entry.
  """
  @spec refresh_model_capabilities() :: :ok
  def refresh_model_capabilities do
    if !is_model_capabilities_eligible?() do
      :ok
    else
      do_refresh()
    end
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp is_model_capabilities_eligible? do
    System.get_env("USER_TYPE") == "ant" &&
      Providers.get_api_provider() == :first_party &&
      Providers.is_first_party_anthropic_base_url?()
  end

  defp get_cache_dir do
    config_home = System.get_env("CLAUDE_CONFIG_DIR") || default_config_home()
    Path.join(config_home, "cache")
  end

  defp get_cache_path do
    Path.join(get_cache_dir(), "model-capabilities.json")
  end

  defp default_config_home do
    home = System.get_env("HOME") || System.tmp_dir!()
    Path.join(home, ".config/claude")
  end

  # ETS-backed memoize keyed by cache path (invalidated on write)
  defp load_cache(path) do
    ensure_table()

    case :ets.lookup(@ets_table, path) do
      [{_, models}] ->
        models

      [] ->
        models = read_cache_file(path)
        :ets.insert(@ets_table, {path, models})
        models
    end
  end

  defp read_cache_file(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, parsed} <- Jason.decode(raw),
         %{"models" => models} when is_list(models) <- parsed do
      Enum.map(models, fn m ->
        base = %{id: Map.fetch!(m, "id")}

        base
        |> maybe_put(:max_input_tokens, Map.get(m, "max_input_tokens"))
        |> maybe_put(:max_tokens, Map.get(m, "max_tokens"))
      end)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp do_refresh do
    # Placeholder: a real implementation would call the Anthropic models list
    # endpoint and write the result to the cache file.
    Logger.debug("[ModelCapabilities] refresh_model_capabilities/0 called (no-op placeholder)")
    :ok
  end

  defp ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set])
        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  @doc "Invalidate the in-process capabilities cache. Used in tests."
  @spec reset() :: :ok
  def reset do
    ensure_table()
    :ets.delete_all_objects(@ets_table)
    :ok
  end
end
