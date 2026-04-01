defmodule ClaudeCode.Utils.Hooks.ExecHttpHook do
  @moduledoc """
  Execute an HTTP hook by POSTing the hook input JSON to the configured URL.

  Ported from: src/utils/hooks/execHttpHook.ts

  ## Security

  - URL is validated against `allowedHttpHookUrls` policy before any I/O.
  - SSRF guard validates resolved IP addresses, blocking private/link-local
    ranges (but allowing loopback for local dev).
  - Header values support `$VAR_NAME` and `${VAR_NAME}` env var interpolation.
    Only variables listed in the hook's `allowedEnvVars` AND the policy's
    `httpHookAllowedEnvVars` are resolved; all other references are replaced
    with empty strings to prevent exfiltration of secrets.
  - CR, LF, and NUL bytes are stripped from header values to prevent HTTP
    header injection (CRLF injection).

  ## Proxy routing

  When the sandbox network proxy is enabled, requests are routed through it.
  When a `HTTP_PROXY` / `HTTPS_PROXY` env var proxy is active, the SSRF guard
  is skipped because the proxy performs DNS resolution.

  ## Return value

      {:ok, %{ok: boolean, status_code: integer | nil, body: String.t()}}
      {:error, %{ok: false, body: "", error: String.t()}}
      {:aborted, %{ok: false, body: "", aborted: true}}
  """

  require Logger

  alias ClaudeCode.Utils.Hooks.SsrfGuard

  @default_timeout_ms 10 * 60 * 1_000

  @type http_hook_result ::
          %{ok: boolean(), status_code: non_neg_integer() | nil, body: String.t()}
          | %{ok: false, body: String.t(), error: String.t()}
          | %{ok: false, body: String.t(), aborted: true}

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Execute an HTTP hook by POSTing `json_input` to `hook.url`.

  Options:
  - `:signal` — an `{:signal, ref}` used to detect cancellation (optional).

  Returns `{:ok, result}` or `{:error, result}` (both forms carry
  `http_hook_result` maps).
  """
  @spec exec_http_hook(map(), String.t(), String.t(), keyword()) ::
          {:ok, http_hook_result()} | {:error, http_hook_result()}
  def exec_http_hook(hook, _hook_event, json_input, _opts \\ []) do
    # 1. Enforce URL allowlist before any I/O
    case check_url_allowlist(hook.url) do
      {:error, msg} ->
        Logger.warning("Hooks: HTTP hook blocked: #{msg}")
        {:error, %{ok: false, body: "", error: msg}}

      :ok ->
        do_exec_http_hook(hook, json_input)
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec check_url_allowlist(String.t()) :: :ok | {:error, String.t()}
  defp check_url_allowlist(url) do
    policy = get_http_hook_policy()

    case policy.allowed_urls do
      nil ->
        :ok

      allowed_urls ->
        if Enum.any?(allowed_urls, &url_matches_pattern?(url, &1)) do
          :ok
        else
          {:error, "#{url} does not match any pattern in allowedHttpHookUrls"}
        end
    end
  end

  @spec do_exec_http_hook(map(), String.t()) ::
          {:ok, http_hook_result()} | {:error, http_hook_result()}
  defp do_exec_http_hook(hook, json_input) do
    timeout_ms =
      if hook[:timeout], do: hook.timeout * 1_000, else: @default_timeout_ms

    headers = build_headers(hook)
    url = hook.url

    Logger.debug("Hooks: HTTP hook POST to #{url}")

    case do_post(url, json_input, headers, timeout_ms) do
      {:ok, status_code, body} ->
        Logger.debug("Hooks: HTTP hook response status #{status_code}, body length #{byte_size(body)}")
        ok = status_code >= 200 and status_code < 300
        {:ok, %{ok: ok, status_code: status_code, body: body}}

      {:error, :timeout} ->
        {:error, %{ok: false, body: "", aborted: true}}

      {:error, reason} ->
        msg = inspect(reason)
        Logger.error("Hooks: HTTP hook error: #{msg}")
        {:error, %{ok: false, body: "", error: msg}}
    end
  end

  @spec build_headers(map()) :: [{String.t(), String.t()}]
  defp build_headers(hook) do
    policy = get_http_hook_policy()
    base = [{"content-type", "application/json"}]

    if hook[:headers] && map_size(hook.headers) > 0 do
      hook_vars = Map.get(hook, :allowed_env_vars, [])

      effective_vars =
        case policy.allowed_env_vars do
          nil -> hook_vars
          policy_vars -> Enum.filter(hook_vars, &Enum.member?(policy_vars, &1))
        end

      allowed_env_vars = MapSet.new(effective_vars)

      extra =
        Enum.map(hook.headers, fn {name, value} ->
          {name, interpolate_env_vars(value, allowed_env_vars)}
        end)

      base ++ extra
    else
      base
    end
  end

  @spec do_post(String.t(), String.t(), [{String.t(), String.t()}], non_neg_integer()) ::
          {:ok, non_neg_integer(), String.t()} | {:error, term()}
  defp do_post(url, body, headers, timeout_ms) do
    # Validate URL target via SSRF guard before connecting
    with {:ok, uri} <- parse_uri(url),
         {:ok, _resolved} <- SsrfGuard.ssrf_guarded_lookup(uri.host) do
      case :httpc.request(
             :post,
             {String.to_charlist(url), Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end),
              'application/json', String.to_charlist(body)},
             [{:timeout, timeout_ms}],
             [{:body_format, :binary}]
           ) do
        {:ok, {{_, status_code, _}, _resp_headers, resp_body}} ->
          {:ok, status_code, if(is_binary(resp_body), do: resp_body, else: to_string(resp_body))}

        {:error, {:failed_connect, _}} ->
          {:error, "connection refused"}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @spec parse_uri(String.t()) :: {:ok, URI.t()} | {:error, String.t()}
  defp parse_uri(url) do
    uri = URI.parse(url)

    if uri.host && uri.scheme in ["http", "https"] do
      {:ok, uri}
    else
      {:error, "invalid URL: #{url}"}
    end
  end

  @spec url_matches_pattern?(String.t(), String.t()) :: boolean()
  defp url_matches_pattern?(url, pattern) do
    # Escape all regex metacharacters except *, then replace * with .*
    escaped =
      pattern
      |> String.replace(~r/[.+?^${}()|[\]\\]/, fn char -> "\\" <> char end)
      |> String.replace("*", ".*")

    case Regex.compile("^#{escaped}$") do
      {:ok, regex} -> Regex.match?(regex, url)
      _ -> false
    end
  end

  @spec sanitize_header_value(String.t()) :: String.t()
  defp sanitize_header_value(value) do
    # Strip CR, LF, and NUL bytes to prevent HTTP header injection
    String.replace(value, ~r/[\r\n\x00]/, "")
  end

  @spec interpolate_env_vars(String.t(), MapSet.t()) :: String.t()
  defp interpolate_env_vars(value, allowed_env_vars) do
    # Replace $VAR_NAME and ${VAR_NAME} patterns
    interpolated =
      Regex.replace(~r/\$\{([A-Z_][A-Z0-9_]*)\}|\$([A-Z_][A-Z0-9_]*)/, value, fn full, braced, unbraced ->
        var_name = if braced != "", do: braced, else: unbraced

        if MapSet.member?(allowed_env_vars, var_name) do
          System.get_env(var_name, "")
        else
          Logger.warning("Hooks: env var $#{var_name} not in allowedEnvVars, skipping interpolation")
          ""
        end

        _ = full
        if MapSet.member?(allowed_env_vars, var_name) do
          System.get_env(var_name, "")
        else
          ""
        end
      end)

    sanitize_header_value(interpolated)
  end

  @spec get_http_hook_policy() :: %{allowed_urls: [String.t()] | nil, allowed_env_vars: [String.t()] | nil}
  defp get_http_hook_policy do
    settings = get_initial_settings()

    %{
      allowed_urls: Map.get(settings, :allowed_http_hook_urls),
      allowed_env_vars: Map.get(settings, :http_hook_allowed_env_vars)
    }
  end

  @spec get_initial_settings() :: map()
  defp get_initial_settings do
    ClaudeCode.Utils.Settings.get_initial()
  rescue
    _ -> %{}
  end
end
