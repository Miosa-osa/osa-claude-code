defmodule ClaudeCode.Utils.Plugins.FetchTelemetry do
  @moduledoc """
  Telemetry for plugin/marketplace fetches that hit the network.

  Mirrors `plugins/fetchTelemetry.ts`.

  Added for inc-5046 (GitHub complained about claude-plugins-official load).
  Surfaces what's hitting GitHub vs GCS vs user-hosted so we can see the GCS
  migration take effect and catch future hot-path regressions.

  Volume: fires at startup (install-counts 24h-TTL) and on explicit user
  action (install/update). NOT per-interaction.
  """

  @official_marketplace_name "claude-plugins-official"

  # Allowlist of public hosts we report by name. Anything else (enterprise
  # git, self-hosted, internal) is bucketed as 'other' — we don't want
  # internal hostnames (git.mycorp.internal) landing in telemetry.
  @known_public_hosts MapSet.new([
    "github.com",
    "raw.githubusercontent.com",
    "objects.githubusercontent.com",
    "gist.githubusercontent.com",
    "gitlab.com",
    "bitbucket.org",
    "codeberg.org",
    "dev.azure.com",
    "ssh.dev.azure.com",
    "storage.googleapis.com"
  ])

  @type plugin_fetch_source ::
          :install_counts
          | :marketplace_clone
          | :marketplace_pull
          | :marketplace_url
          | :plugin_clone
          | :mcpb

  @type plugin_fetch_outcome :: :success | :failure | :cache_hit

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Log a plugin fetch event with telemetry.

  String values are bounded enums / hostname-only — no code, no paths,
  no raw error messages.
  """
  @spec log_plugin_fetch(
          plugin_fetch_source(),
          String.t() | nil,
          plugin_fetch_outcome(),
          non_neg_integer(),
          String.t() | nil
        ) :: :ok
  def log_plugin_fetch(source, url_or_spec, outcome, duration_ms, error_kind \\ nil) do
    host = if url_or_spec, do: extract_host(url_or_spec), else: "unknown"
    is_official = if url_or_spec, do: official_repo?(url_or_spec), else: false

    payload =
      %{
        source: Atom.to_string(source),
        host: host,
        is_official: is_official,
        outcome: Atom.to_string(outcome),
        duration_ms: round(duration_ms)
      }
      |> then(fn p ->
        if error_kind, do: Map.put(p, :error_kind, error_kind), else: p
      end)

    if Code.ensure_loaded?(ClaudeCode.Services.Analytics) do
      ClaudeCode.Services.Analytics.log_event("tengu_plugin_remote_fetch", payload)
    end

    :ok
  end

  @doc """
  Classify an error into a stable bucket for the `error_kind` field.

  Keeps cardinality bounded — raw error messages would explode dashboard
  grouping.

  Handles both HTTP error objects (Node-style error codes like ENOTFOUND)
  and git stderr strings (human phrases like "Could not resolve host").

  DNS checked BEFORE timeout because gitClone's error enhancement rewrites
  DNS failures to include the word "timeout" — ordering the other way would
  misclassify git DNS as timeout.
  """
  @spec classify_fetch_error(term()) :: String.t()
  def classify_fetch_error(error) do
    msg = error_to_string(error)

    cond do
      Regex.match?(
        ~r/ENOTFOUND|ECONNREFUSED|EAI_AGAIN|Could not resolve host|Connection refused/i,
        msg
      ) ->
        "dns_or_refused"

      Regex.match?(~r/ETIMEDOUT|timed out|timeout/i, msg) ->
        "timeout"

      Regex.match?(
        ~r/ECONNRESET|socket hang up|Connection reset by peer|remote end hung up/i,
        msg
      ) ->
        "conn_reset"

      Regex.match?(~r/403|401|authentication|permission denied/i, msg) ->
        "auth"

      Regex.match?(~r/404|not found|repository not found/i, msg) ->
        "not_found"

      Regex.match?(~r/certificate|SSL|TLS|unable to get local issuer/i, msg) ->
        "tls"

      Regex.match?(~r/Invalid response format|Invalid marketplace schema/i, msg) ->
        "invalid_schema"

      true ->
        "other"
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @doc false
  @spec extract_host(String.t()) :: String.t()
  def extract_host(url_or_spec) do
    host =
      case Regex.run(~r/^[^@\/]+@([^:\/]+):/, url_or_spec) do
        [_, h] ->
          h

        _ ->
          case URI.parse(url_or_spec) do
            %URI{host: h} when is_binary(h) and h != "" -> h
            _ -> nil
          end
      end

    case host do
      nil ->
        "unknown"

      h ->
        normalized = String.downcase(h)
        if MapSet.member?(@known_public_hosts, normalized), do: normalized, else: "other"
    end
  end

  defp official_repo?(url_or_spec) do
    String.contains?(url_or_spec, "anthropics/#{@official_marketplace_name}")
  end

  defp error_to_string(error) when is_binary(error), do: error
  defp error_to_string(error) when is_exception(error), do: Exception.message(error)

  defp error_to_string(error) when is_map(error) do
    case Map.get(error, :message) || Map.get(error, "message") do
      nil -> inspect(error)
      msg -> to_string(msg)
    end
  end

  defp error_to_string(error), do: inspect(error)
end
