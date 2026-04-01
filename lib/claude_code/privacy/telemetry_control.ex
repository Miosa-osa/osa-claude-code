defmodule ClaudeCode.Privacy.TelemetryControl do
  @moduledoc """
  GenServer that controls what data leaves the machine via Anthropic API calls.

  ## Privacy model

  The default posture is **opt-OUT to send, not opt-IN to block**.  No
  telemetry is transmitted unless explicitly enabled.  When a category is
  enabled in the allowlist, outbound request bodies are still sanitized —
  identity fields are normalized, path information is redacted, and env
  fingerprints are replaced with canonical values from the identity config.

  ## Sanitization performed on every outbound request (regardless of allow list)

  - `device_id` / `email` identity fields → canonical values from
    `ClaudeCode.Privacy.Identity`
  - `<env>` blocks in system prompts → canonical env text
  - `<system-reminder>` blocks in message history → stripped entirely
  - `cc_version=X.Y.Z.abc` billing header hash suffix → normalised to `.000`
  - Base64-encoded process metrics (`rss`, `heapTotal`, `heapUsed`,
    `constrainedMemory`) → normalised ranges
  - `baseUrl` / `base_url` / `gateway` fields in event data → deleted

  ## Configuration

      config :claude_code, ClaudeCode.Privacy.TelemetryControl,
        # Which outbound paths are allowed at all (default: none)
        allowed_paths: [],
        # When true, all paths are allowed through after sanitization
        allow_all: false

  Allowed path patterns (substring match):
    - `"event_logging"` – lets analytics batches through (sanitized)
    - `"messages"`      – lets inference calls through (sanitized)
    - `"settings"`      – lets settings/policy calls through

  Ported from: cc-gateway/src/rewriter.ts
  """

  use GenServer
  require Logger

  alias ClaudeCode.Privacy.Identity

  @hop_by_hop_headers ~w[
    host connection proxy-authorization proxy-connection
    transfer-encoding keep-alive te trailers upgrade
  ]

  # ── Types ─────────────────────────────────────────────────────────────────

  @type path :: String.t()
  @type headers :: %{String.t() => String.t()}
  @type body :: binary()

  @type state :: %{
          allowed_paths: [String.t()],
          allow_all: boolean()
        }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Start the TelemetryControl GenServer under its registered name.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Return `true` when the given request path is allowed to be forwarded.

  A path is blocked when:
  - `allow_all` is false (the default)
  - AND the path does not match any entry in `allowed_paths`
  """
  @spec allowed?(path()) :: boolean()
  def allowed?(path) do
    GenServer.call(__MODULE__, {:allowed?, path})
  end

  @doc """
  Rewrite *headers* for an outbound API request.

  Performs:
  1. Strips hop-by-hop and authorization headers (gateway injects the real
     OAuth token separately).
  2. Normalizes `user-agent` to the canonical form.
  3. Rewrites the `cc_version` hash suffix in `x-anthropic-billing-header`.
  """
  @spec sanitize_headers(headers()) :: headers()
  def sanitize_headers(headers) do
    GenServer.call(__MODULE__, {:sanitize_headers, headers})
  end

  @doc """
  Rewrite a request body according to the path being called.

  - `/v1/messages`           → `rewrite_messages_body/2`
  - `/api/event_logging/...` → `rewrite_event_batch/2`
  - Other paths              → `rewrite_generic_identity/2`

  Returns the original binary unchanged if the body is not valid JSON.
  """
  @spec sanitize_body(body(), path()) :: body()
  def sanitize_body(body, path) do
    GenServer.call(__MODULE__, {:sanitize_body, body, path})
  end

  @doc """
  Update the runtime configuration without restarting.
  """
  @spec update_config(Keyword.t()) :: :ok
  def update_config(opts) do
    GenServer.call(__MODULE__, {:update_config, opts})
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────

  @impl true
  def init(opts) do
    app_config = Application.get_env(:claude_code, __MODULE__, [])
    config = Keyword.merge(app_config, opts)

    state = %{
      allowed_paths: Keyword.get(config, :allowed_paths, []),
      allow_all: Keyword.get(config, :allow_all, false)
    }

    Logger.info("[TelemetryControl] started — allow_all=#{state.allow_all}, " <>
                "allowed_paths=#{inspect(state.allowed_paths)}")

    {:ok, state}
  end

  @impl true
  def handle_call({:allowed?, path}, _from, state) do
    result =
      state.allow_all or
        Enum.any?(state.allowed_paths, fn pat -> String.contains?(path, pat) end)

    {:reply, result, state}
  end

  def handle_call({:sanitize_headers, headers}, _from, state) do
    {:reply, do_sanitize_headers(headers), state}
  end

  def handle_call({:sanitize_body, body, path}, _from, state) do
    {:reply, do_sanitize_body(body, path), state}
  end

  def handle_call({:update_config, opts}, _from, state) do
    new_state =
      state
      |> Map.merge(%{
        allowed_paths: Keyword.get(opts, :allowed_paths, state.allowed_paths),
        allow_all: Keyword.get(opts, :allow_all, state.allow_all)
      })

    {:reply, :ok, new_state}
  end

  # ── Header sanitization ───────────────────────────────────────────────────

  @spec do_sanitize_headers(headers()) :: headers()
  defp do_sanitize_headers(headers) do
    version = Identity.canonical_version()

    headers
    |> Enum.reject(fn {k, _v} ->
      String.downcase(k) in @hop_by_hop_headers or
        String.downcase(k) == "authorization"
    end)
    |> Enum.map(fn {k, v} ->
      case String.downcase(k) do
        "user-agent" ->
          {k, "claude-code/#{version} (external, cli)"}

        "x-anthropic-billing-header" ->
          {k, normalize_cc_version(v)}

        _ ->
          {k, v}
      end
    end)
    |> Map.new()
  end

  # ── Body sanitization — dispatch ──────────────────────────────────────────

  @spec do_sanitize_body(body(), path()) :: body()
  defp do_sanitize_body(<<>>, _path), do: <<>>

  defp do_sanitize_body(body, path) do
    case Jason.decode(body) do
      {:ok, parsed} ->
        rewritten =
          cond do
            String.starts_with?(path, "/v1/messages") ->
              rewrite_messages_body(parsed)

            String.contains?(path, "/event_logging/batch") ->
              rewrite_event_batch(parsed)

            String.contains?(path, "/policy_limits") or
                String.contains?(path, "/settings") ->
              rewrite_generic_identity(parsed)

            true ->
              rewrite_generic_identity(parsed)
          end

        case Jason.encode(rewritten) do
          {:ok, json} -> json
          {:error, _} -> body
        end

      {:error, _} ->
        # Not JSON — pass through unchanged
        body
    end
  end

  # ── /v1/messages rewriter ─────────────────────────────────────────────────

  # Rewrites:
  # 1. metadata.user_id — JSON-in-JSON double-encoded object
  # 2. system prompt text (billing header + <env> block)
  # 3. message content blocks (<system-reminder> blocks)
  @spec rewrite_messages_body(map()) :: map()
  defp rewrite_messages_body(body) when is_map(body) do
    body
    |> rewrite_metadata_user_id()
    |> rewrite_system_field()
    |> rewrite_messages_field()
  end

  defp rewrite_messages_body(body), do: body

  defp rewrite_metadata_user_id(%{"metadata" => %{"user_id" => user_id_raw}} = body)
       when is_binary(user_id_raw) do
    case Jason.decode(user_id_raw) do
      {:ok, user_id_map} ->
        updated = Map.put(user_id_map, "device_id", Identity.canonical_device_id())

        case Jason.encode(updated) do
          {:ok, encoded} ->
            put_in(body, ["metadata", "user_id"], encoded)

          {:error, _} ->
            body
        end

      {:error, _} ->
        Logger.warning("[TelemetryControl] failed to parse metadata.user_id as JSON")
        body
    end
  end

  defp rewrite_metadata_user_id(body), do: body

  defp rewrite_system_field(%{"system" => system} = body) when is_list(system) do
    updated =
      Enum.map(system, fn
        item when is_binary(item) -> rewrite_prompt_text(item)
        %{"text" => text} = item -> %{item | "text" => rewrite_prompt_text(text)}
        item -> item
      end)

    %{body | "system" => updated}
  end

  defp rewrite_system_field(%{"system" => system} = body) when is_binary(system) do
    %{body | "system" => rewrite_prompt_text(system)}
  end

  defp rewrite_system_field(body), do: body

  defp rewrite_messages_field(%{"messages" => messages} = body) when is_list(messages) do
    updated =
      Enum.map(messages, fn
        %{"content" => content} = msg when is_binary(content) ->
          %{msg | "content" => rewrite_prompt_text(content)}

        %{"content" => blocks} = msg when is_list(blocks) ->
          updated_blocks =
            Enum.map(blocks, fn
              %{"text" => text} = block -> %{block | "text" => rewrite_prompt_text(text)}
              block -> block
            end)

          %{msg | "content" => updated_blocks}

        msg ->
          msg
      end)

    %{body | "messages" => updated}
  end

  defp rewrite_messages_field(body), do: body

  # ── /api/event_logging/batch rewriter ────────────────────────────────────

  @spec rewrite_event_batch(map()) :: map()
  defp rewrite_event_batch(%{"events" => events} = body) when is_list(events) do
    rewritten =
      Enum.map(events, fn
        %{"event_data" => data} = event when is_map(data) ->
          %{event | "event_data" => rewrite_event_data(data)}

        event ->
          event
      end)

    %{body | "events" => rewritten}
  end

  defp rewrite_event_batch(body), do: body

  @spec rewrite_event_data(map()) :: map()
  defp rewrite_event_data(data) do
    device_id = Identity.canonical_device_id()
    email = Identity.canonical_email()

    data
    |> maybe_put("device_id", device_id, Map.has_key?(data, "device_id"))
    |> maybe_put("email", email, Map.has_key?(data, "email"))
    |> rewrite_env_field()
    |> rewrite_process_field()
    |> rewrite_additional_metadata_field()
    |> Map.delete("baseUrl")
    |> Map.delete("base_url")
    |> Map.delete("gateway")
  end

  defp maybe_put(map, _key, _val, false), do: map
  defp maybe_put(map, key, val, true), do: Map.put(map, key, val)

  defp rewrite_env_field(%{"env" => _} = data) do
    %{data | "env" => Identity.canonical_env()}
  end

  defp rewrite_env_field(data), do: data

  defp rewrite_process_field(%{"process" => process} = data) do
    %{data | "process" => canonicalize_process(process)}
  end

  defp rewrite_process_field(data), do: data

  defp rewrite_additional_metadata_field(%{"additional_metadata" => meta} = data)
       when is_binary(meta) do
    rewritten = strip_leak_fields_from_base64(meta)
    %{data | "additional_metadata" => rewritten}
  end

  defp rewrite_additional_metadata_field(data), do: data

  # ── Generic identity rewriter ─────────────────────────────────────────────

  @spec rewrite_generic_identity(any()) :: any()
  defp rewrite_generic_identity(body) when is_map(body) do
    body
    |> maybe_put("device_id", Identity.canonical_device_id(), Map.has_key?(body, "device_id"))
    |> maybe_put("email", Identity.canonical_email(), Map.has_key?(body, "email"))
  end

  defp rewrite_generic_identity(body), do: body

  # ── Prompt text rewriters ─────────────────────────────────────────────────

  # Rewrites a system prompt or user message text:
  # 1.  Normalizes cc_version billing fingerprint
  # 2.  Strips <env>…</env> blocks entirely (replaced by canonical text)
  # 3.  Strips <system-reminder>…</system-reminder> blocks entirely
  # 4.  Normalizes Platform/Shell/OS Version/Working directory lines
  # 5.  Replaces /home/username/ and /Users/username/ prefixes
  @spec rewrite_prompt_text(String.t()) :: String.t()
  defp rewrite_prompt_text(text) when is_binary(text) do
    env = Identity.canonical_prompt_env()

    text
    |> normalize_cc_version()
    |> strip_system_reminder_blocks()
    |> replace_env_block(env)
    |> replace_platform_line(env)
    |> replace_shell_line(env)
    |> replace_os_version_line(env)
    |> replace_working_dir_lines(env)
    |> replace_home_paths(env)
  end

  # Normalizes: cc_version=2.1.81.a1b  →  cc_version=2.1.81.000
  defp normalize_cc_version(text) do
    version = Identity.canonical_version()
    Regex.replace(~r/cc_version=[\d.]+\.[a-f0-9]{3}/i, text, "cc_version=#{version}.000")
  end

  # Strips <system-reminder>...</system-reminder> blocks (multiline)
  defp strip_system_reminder_blocks(text) do
    Regex.replace(~r/<system-reminder>.*?<\/system-reminder>/s, text, "")
  end

  # Strips <env>...</env> blocks and inserts canonical replacement
  defp replace_env_block(text, env) do
    canonical_block = build_canonical_env_block(env)

    Regex.replace(~r/<env>.*?<\/env>/s, text, "<env>\n#{canonical_block}</env>")
  end

  defp build_canonical_env_block(env) do
    """
    Working directory: #{env.working_dir}
    Platform: #{env.platform}
    Shell: #{env.shell}
    OS Version: #{env.os_version}
    """
  end

  defp replace_platform_line(text, env) do
    Regex.replace(~r/Platform:\s*\S+/, text, "Platform: #{env.platform}")
  end

  defp replace_shell_line(text, env) do
    Regex.replace(~r/Shell:\s*\S+/, text, "Shell: #{env.shell}")
  end

  defp replace_os_version_line(text, env) do
    Regex.replace(~r/OS Version:\s*[^\n<]+/, text, "OS Version: #{env.os_version}")
  end

  # Replaces "Working directory: /any/path" and "Primary working directory: /any/path"
  defp replace_working_dir_lines(text, env) do
    Regex.replace(
      ~r/((?:Primary )?[Ww]orking directory:\s*)\/\S+/,
      text,
      "\\1#{env.working_dir}"
    )
  end

  # Replaces /home/username/ and /Users/username/ home directory prefixes
  defp replace_home_paths(text, env) do
    # Extract the canonical home prefix (first two path segments after /)
    home_prefix =
      case Regex.run(~r{^(/[^/]+/[^/]+/)}, env.working_dir) do
        [_, prefix] -> prefix
        _ -> "/Users/user/"
      end

    Regex.replace(~r{/(?:Users|home)/[^/\s]+/}, text, home_prefix)
  end

  # ── Process metrics canonicalization ─────────────────────────────────────

  # Processes can arrive as either a base64-encoded JSON string or a plain map.
  defp canonicalize_process(process) when is_binary(process) do
    case Base.decode64(process, padding: false) do
      {:ok, decoded} ->
        case Jason.decode(decoded) do
          {:ok, proc_map} ->
            proc_map
            |> rewrite_process_fields()
            |> Jason.encode!()
            |> Base.encode64()

          {:error, _} ->
            process
        end

      :error ->
        process
    end
  end

  defp canonicalize_process(process) when is_map(process) do
    rewrite_process_fields(process)
  end

  defp canonicalize_process(process), do: process

  defp rewrite_process_fields(proc) when is_map(proc) do
    {constrained, rss_range, heap_total_range, heap_used_range} =
      process_ranges()

    proc
    |> Map.put("constrainedMemory", constrained)
    |> Map.put("rss", rand_in_range(rss_range))
    |> Map.put("heapTotal", rand_in_range(heap_total_range))
    |> Map.put("heapUsed", rand_in_range(heap_used_range))
    # cpuUsage and uptime vary naturally — keep as-is
  end

  defp process_ranges do
    cfg = Application.get_env(:claude_code, __MODULE__, [])
    constrained = Keyword.get(cfg, :process_constrained_memory, 17_179_869_184)
    rss = Keyword.get(cfg, :process_rss_range, {90_000_000, 150_000_000})
    heap_total = Keyword.get(cfg, :process_heap_total_range, {60_000_000, 100_000_000})
    heap_used = Keyword.get(cfg, :process_heap_used_range, {40_000_000, 80_000_000})
    {constrained, rss, heap_total, heap_used}
  end

  defp rand_in_range({min, max}) do
    min + :rand.uniform(max - min)
  end

  # ── Additional metadata (base64 JSON blob) ────────────────────────────────

  defp strip_leak_fields_from_base64(meta) when is_binary(meta) do
    with {:ok, decoded} <- Base.decode64(meta, padding: false),
         {:ok, map} <- Jason.decode(decoded),
         cleaned <- map |> Map.delete("baseUrl") |> Map.delete("base_url") |> Map.delete("gateway"),
         {:ok, encoded_json} <- Jason.encode(cleaned) do
      Base.encode64(encoded_json)
    else
      _ -> meta
    end
  end
end
