defmodule ClaudeCode.Privacy.RequestFilter do
  @moduledoc """
  Composable request body rewriting pipeline.

  Each filter is a pure function `(map(), keyword()) -> map()` operating on a
  decoded JSON body.  Filters are applied in order; any filter that does not
  recognise the body shape passes the map through unchanged.

  ## Path dispatch

  | Path pattern              | Filters applied                                   |
  |---------------------------|---------------------------------------------------|
  | `/v1/messages`            | `metadata_user_id`, `system_env_blocks`,          |
  |                           | `message_system_reminders`                        |
  | `/api/event_logging/...`  | `event_identity`, `event_env`, `event_process`,   |
  |                           | `event_leak_fields`, `event_additional_metadata`  |
  | `/policy_limits`, etc.    | `generic_identity`                                |
  | Anything else             | `generic_identity`                                |

  ## Usage

  ### Applying the full pipeline (recommended)

      body_binary
      |> RequestFilter.apply_for_path("/v1/messages")
      #=> rewritten binary (JSON)

  ### Composing a custom pipeline

      filters = [
        RequestFilter.filter(:metadata_user_id),
        RequestFilter.filter(:system_env_blocks)
      ]

      body_map
      |> RequestFilter.run_pipeline(filters)
      #=> rewritten map

  ## Individual filters

  All filters accept `(map(), keyword()) -> map()`.  The `opts` keyword is
  passed through from `apply_for_path/3` so callers can override values at
  call time without touching application config.

  Ported from: cc-gateway/src/rewriter.ts
  """

  alias ClaudeCode.Privacy.Identity

  # ── Types ─────────────────────────────────────────────────────────────────

  @type filter_fn :: (map(), keyword() -> map())
  @type filter_name ::
          :metadata_user_id
          | :system_env_blocks
          | :message_system_reminders
          | :event_identity
          | :event_env
          | :event_process
          | :event_leak_fields
          | :event_additional_metadata
          | :generic_identity

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Parse `body_binary` as JSON, apply the appropriate filter pipeline for
  `path`, and return the serialized result.

  Returns the original binary unchanged if the body is empty or not valid JSON.

  An optional `opts` keyword list can override per-call values:
  - `:device_id`   — override canonical device_id
  - `:email`       — override canonical email
  - `:env`         — override entire canonical env map (for event batches)
  """
  @spec apply_for_path(binary(), String.t(), keyword()) :: binary()
  def apply_for_path(body, path, opts \\ [])
  def apply_for_path(<<>>, _path, _opts), do: <<>>

  def apply_for_path(body, path, opts) do
    case Jason.decode(body) do
      {:ok, parsed} ->
        filters = filters_for_path(path)
        rewritten = run_pipeline(parsed, filters, opts)

        case Jason.encode(rewritten) do
          {:ok, json} -> json
          {:error, _} -> body
        end

      {:error, _} ->
        body
    end
  end

  @doc """
  Return the list of filter functions for a given request path.
  """
  @spec filters_for_path(String.t()) :: [filter_fn()]
  def filters_for_path(path) do
    cond do
      String.starts_with?(path, "/v1/messages") ->
        [
          filter(:metadata_user_id),
          filter(:system_env_blocks),
          filter(:message_system_reminders)
        ]

      String.contains?(path, "/event_logging/batch") ->
        [
          filter(:event_identity),
          filter(:event_env),
          filter(:event_process),
          filter(:event_additional_metadata),
          filter(:event_leak_fields)
        ]

      String.contains?(path, "/policy_limits") or
          String.contains?(path, "/settings") ->
        [filter(:generic_identity)]

      true ->
        [filter(:generic_identity)]
    end
  end

  @doc """
  Return a filter function by name.

  This allows callers to build custom pipelines by composing named filters:

      pipeline = [
        RequestFilter.filter(:metadata_user_id),
        RequestFilter.filter(:event_env)
      ]
  """
  @spec filter(filter_name()) :: filter_fn()
  def filter(:metadata_user_id), do: &filter_metadata_user_id/2
  def filter(:system_env_blocks), do: &filter_system_env_blocks/2
  def filter(:message_system_reminders), do: &filter_message_system_reminders/2
  def filter(:event_identity), do: &filter_event_identity/2
  def filter(:event_env), do: &filter_event_env/2
  def filter(:event_process), do: &filter_event_process/2
  def filter(:event_leak_fields), do: &filter_event_leak_fields/2
  def filter(:event_additional_metadata), do: &filter_event_additional_metadata/2
  def filter(:generic_identity), do: &filter_generic_identity/2

  @doc """
  Apply a list of filter functions to a decoded body map.

  Each filter receives the map and the `opts` keyword list.
  """
  @spec run_pipeline(map(), [filter_fn()], keyword()) :: map()
  def run_pipeline(body, filters, opts \\ []) do
    Enum.reduce(filters, body, fn filter_fn, acc ->
      filter_fn.(acc, opts)
    end)
  end

  # ── Named filter implementations ──────────────────────────────────────────

  @doc """
  Rewrite `metadata.user_id` — a JSON-in-JSON double-encoded object.

  Replaces the `device_id` field inside the inner JSON with the canonical
  value from `Identity.canonical_device_id/0` (or `:device_id` opt override).
  """
  @spec filter_metadata_user_id(map(), keyword()) :: map()
  def filter_metadata_user_id(%{"metadata" => %{"user_id" => raw}} = body, opts)
      when is_binary(raw) do
    device_id = Keyword.get(opts, :device_id, Identity.canonical_device_id())

    case Jason.decode(raw) do
      {:ok, user_id_map} ->
        updated = Map.put(user_id_map, "device_id", device_id)

        case Jason.encode(updated) do
          {:ok, encoded} -> put_in(body, ["metadata", "user_id"], encoded)
          {:error, _} -> body
        end

      {:error, _} ->
        body
    end
  end

  def filter_metadata_user_id(body, _opts), do: body

  @doc """
  Rewrite `<env>…</env>` blocks in the `system` field of a `/v1/messages`
  body.  Replaces `Platform:`, `Shell:`, `OS Version:`, and
  `Working directory:` lines with canonical values, and normalizes the
  `cc_version=X.Y.Z.abc` billing header hash suffix.
  """
  @spec filter_system_env_blocks(map(), keyword()) :: map()
  def filter_system_env_blocks(%{"system" => system} = body, opts) when is_list(system) do
    updated =
      Enum.map(system, fn
        item when is_binary(item) -> rewrite_prompt_text(item, opts)
        %{"text" => text} = item -> %{item | "text" => rewrite_prompt_text(text, opts)}
        item -> item
      end)

    %{body | "system" => updated}
  end

  def filter_system_env_blocks(%{"system" => system} = body, opts) when is_binary(system) do
    %{body | "system" => rewrite_prompt_text(system, opts)}
  end

  def filter_system_env_blocks(body, _opts), do: body

  @doc """
  Strip `<system-reminder>…</system-reminder>` blocks from all user message
  content blocks in the `messages` array of a `/v1/messages` body.

  These blocks appear in the conversation history and contain environment
  information (working directory, platform, etc.) injected by the Claude Code
  client on the user side.
  """
  @spec filter_message_system_reminders(map(), keyword()) :: map()
  def filter_message_system_reminders(%{"messages" => messages} = body, opts)
      when is_list(messages) do
    updated =
      Enum.map(messages, fn
        %{"content" => content} = msg when is_binary(content) ->
          %{msg | "content" => rewrite_prompt_text(content, opts)}

        %{"content" => blocks} = msg when is_list(blocks) ->
          updated_blocks =
            Enum.map(blocks, fn
              %{"text" => text} = block ->
                %{block | "text" => rewrite_prompt_text(text, opts)}

              block ->
                block
            end)

          %{msg | "content" => updated_blocks}

        msg ->
          msg
      end)

    %{body | "messages" => updated}
  end

  def filter_message_system_reminders(body, _opts), do: body

  @doc """
  Normalize `device_id` and `email` in every event's `event_data` map inside
  a `/api/event_logging/batch` body.
  """
  @spec filter_event_identity(map(), keyword()) :: map()
  def filter_event_identity(%{"events" => events} = body, opts) when is_list(events) do
    device_id = Keyword.get(opts, :device_id, Identity.canonical_device_id())
    email = Keyword.get(opts, :email, Identity.canonical_email())

    updated =
      Enum.map(events, fn
        %{"event_data" => data} = event when is_map(data) ->
          updated_data =
            data
            |> maybe_put("device_id", device_id, Map.has_key?(data, "device_id"))
            |> maybe_put("email", email, Map.has_key?(data, "email"))

          %{event | "event_data" => updated_data}

        event ->
          event
      end)

    %{body | "events" => updated}
  end

  def filter_event_identity(body, _opts), do: body

  @doc """
  Replace the `env` object in every event's `event_data` with the canonical
  env map from `Identity.canonical_env/0`.
  """
  @spec filter_event_env(map(), keyword()) :: map()
  def filter_event_env(%{"events" => events} = body, opts) when is_list(events) do
    canonical = Keyword.get(opts, :env, Identity.canonical_env())

    updated =
      Enum.map(events, fn
        %{"event_data" => %{"env" => _} = data} = event ->
          %{event | "event_data" => %{data | "env" => canonical}}

        event ->
          event
      end)

    %{body | "events" => updated}
  end

  def filter_event_env(body, _opts), do: body

  @doc """
  Normalize the `process` field in every event's `event_data`.

  The process field may be:
  - A base64-encoded JSON string (as sent by newer Claude Code clients)
  - A plain map

  In both cases, `rss`, `heapTotal`, `heapUsed`, and `constrainedMemory` are
  replaced with values sampled from configurable ranges.  `cpuUsage` and
  `uptime` are left unchanged as they vary naturally.
  """
  @spec filter_event_process(map(), keyword()) :: map()
  def filter_event_process(%{"events" => events} = body, _opts) when is_list(events) do
    updated =
      Enum.map(events, fn
        %{"event_data" => %{"process" => process} = data} = event ->
          %{event | "event_data" => %{data | "process" => canonicalize_process(process)}}

        event ->
          event
      end)

    %{body | "events" => updated}
  end

  def filter_event_process(body, _opts), do: body

  @doc """
  Delete `baseUrl`, `base_url`, and `gateway` fields from every event's
  `event_data`.

  These fields are added by `logging.ts` (Claude Code internals) and expose
  the fact that a proxy is in use.
  """
  @spec filter_event_leak_fields(map(), keyword()) :: map()
  def filter_event_leak_fields(%{"events" => events} = body, _opts) when is_list(events) do
    updated =
      Enum.map(events, fn
        %{"event_data" => data} = event when is_map(data) ->
          cleaned =
            data
            |> Map.delete("baseUrl")
            |> Map.delete("base_url")
            |> Map.delete("gateway")

          %{event | "event_data" => cleaned}

        event ->
          event
      end)

    %{body | "events" => updated}
  end

  def filter_event_leak_fields(body, _opts), do: body

  @doc """
  Strip `baseUrl`, `base_url`, and `gateway` from the
  `additional_metadata` base64-encoded JSON blob in every event's
  `event_data`.

  `additional_metadata` is a base64-encoded JSON object that can contain
  repo-hash (`rh`) and other fields.  We preserve `rh` (users work on
  different repos naturally) but remove the gateway-revealing fields.
  """
  @spec filter_event_additional_metadata(map(), keyword()) :: map()
  def filter_event_additional_metadata(%{"events" => events} = body, _opts)
      when is_list(events) do
    updated =
      Enum.map(events, fn
        %{"event_data" => %{"additional_metadata" => meta} = data} = event
        when is_binary(meta) ->
          cleaned_meta = strip_leak_fields_from_base64(meta)
          %{event | "event_data" => %{data | "additional_metadata" => cleaned_meta}}

        event ->
          event
      end)

    %{body | "events" => updated}
  end

  def filter_event_additional_metadata(body, _opts), do: body

  @doc """
  Normalize `device_id` and `email` at the top level of a request body.

  Used for paths like `/policy_limits` and `/settings` that may carry
  identity fields at the top level rather than inside an events array.
  """
  @spec filter_generic_identity(map(), keyword()) :: map()
  def filter_generic_identity(body, opts) when is_map(body) do
    device_id = Keyword.get(opts, :device_id, Identity.canonical_device_id())
    email = Keyword.get(opts, :email, Identity.canonical_email())

    body
    |> maybe_put("device_id", device_id, Map.has_key?(body, "device_id"))
    |> maybe_put("email", email, Map.has_key?(body, "email"))
  end

  def filter_generic_identity(body, _opts), do: body

  # ── Prompt text rewriting ─────────────────────────────────────────────────

  @spec rewrite_prompt_text(String.t(), keyword()) :: String.t()
  defp rewrite_prompt_text(text, opts) when is_binary(text) do
    env = Keyword.get(opts, :prompt_env, Identity.canonical_prompt_env())
    version = Keyword.get(opts, :version, Identity.canonical_version())

    text
    |> normalize_cc_version(version)
    |> strip_system_reminder_blocks()
    |> replace_env_block(env)
    |> replace_platform_line(env)
    |> replace_shell_line(env)
    |> replace_os_version_line(env)
    |> replace_working_dir_lines(env)
    |> replace_home_paths(env)
  end

  defp normalize_cc_version(text, version) do
    Regex.replace(~r/cc_version=[\d.]+\.[a-f0-9]{3}/i, text, "cc_version=#{version}.000")
  end

  defp strip_system_reminder_blocks(text) do
    Regex.replace(~r/<system-reminder>.*?<\/system-reminder>/s, text, "")
  end

  defp replace_env_block(text, env) do
    canonical =
      "<env>\nWorking directory: #{env.working_dir}\nPlatform: #{env.platform}\nShell: #{env.shell}\nOS Version: #{env.os_version}\n</env>"

    Regex.replace(~r/<env>.*?<\/env>/s, text, canonical)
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

  defp replace_working_dir_lines(text, env) do
    Regex.replace(
      ~r/((?:Primary )?[Ww]orking directory:\s*)\/\S+/,
      text,
      "\\1#{env.working_dir}"
    )
  end

  defp replace_home_paths(text, env) do
    home_prefix =
      case Regex.run(~r{^(/[^/]+/[^/]+/)}, env.working_dir) do
        [_, prefix] -> prefix
        _ -> "/Users/user/"
      end

    Regex.replace(~r{/(?:Users|home)/[^/\s]+/}, text, home_prefix)
  end

  # ── Process metrics ───────────────────────────────────────────────────────

  defp canonicalize_process(process) when is_binary(process) do
    with {:ok, decoded} <- Base.decode64(process, padding: false),
         {:ok, proc_map} <- Jason.decode(decoded),
         rewritten <- rewrite_process_fields(proc_map),
         {:ok, json} <- Jason.encode(rewritten) do
      Base.encode64(json)
    else
      _ -> process
    end
  end

  defp canonicalize_process(process) when is_map(process) do
    rewrite_process_fields(process)
  end

  defp canonicalize_process(process), do: process

  defp rewrite_process_fields(proc) when is_map(proc) do
    cfg = Application.get_env(:claude_code, ClaudeCode.Privacy.TelemetryControl, [])
    constrained = Keyword.get(cfg, :process_constrained_memory, 17_179_869_184)
    rss_range = Keyword.get(cfg, :process_rss_range, {90_000_000, 150_000_000})
    heap_total_range = Keyword.get(cfg, :process_heap_total_range, {60_000_000, 100_000_000})
    heap_used_range = Keyword.get(cfg, :process_heap_used_range, {40_000_000, 80_000_000})

    proc
    |> Map.put("constrainedMemory", constrained)
    |> Map.put("rss", rand_in_range(rss_range))
    |> Map.put("heapTotal", rand_in_range(heap_total_range))
    |> Map.put("heapUsed", rand_in_range(heap_used_range))
  end

  defp rand_in_range({min, max}), do: min + :rand.uniform(max - min)

  # ── Helpers ───────────────────────────────────────────────────────────────

  defp maybe_put(map, _key, _val, false), do: map
  defp maybe_put(map, key, val, true), do: Map.put(map, key, val)

  defp strip_leak_fields_from_base64(meta) when is_binary(meta) do
    with {:ok, decoded} <- Base.decode64(meta, padding: false),
         {:ok, map} <- Jason.decode(decoded),
         cleaned <- map |> Map.delete("baseUrl") |> Map.delete("base_url") |> Map.delete("gateway"),
         {:ok, json} <- Jason.encode(cleaned) do
      Base.encode64(json)
    else
      _ -> meta
    end
  end
end
