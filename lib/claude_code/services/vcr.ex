defmodule ClaudeCode.Services.VCR do
  @moduledoc """
  VCR (Video Cassette Recorder) — record and replay API calls for deterministic tests.

  When `should_use_vcr?/0` returns `true` (in test mode or when `FORCE_VCR=1`
  is set for Anthropic employees), API calls are intercepted:

  - On a **cache hit**: the stored fixture is returned without a network call.
  - On a **cache miss in CI**: an error is raised; fixtures must be committed.
  - On a **cache miss in dev**: the real API is called and the response is
    written to disk for future use.

  ## Fixture file naming

  Standard API fixtures (`with_vcr/2`):
  - Hash the message content (after dehydration) with SHA-1
  - Concatenate per-message 6-character hashes separated by `-`
  - Store at `fixtures/<hash>.json`

  Token-count fixtures (`with_token_count_vcr/3`):
  - Dehydrate + normalize the messages+tools JSON
  - SHA-1 hash the normalized string (first 12 chars)
  - Store at `fixtures/token-count-<hash>.json`

  Generic fixtures (`with_fixture/3`):
  - SHA-1 hash of JSON-serialized input
  - Store at `fixtures/<fixture_name>-<hash>.json`

  ## Dehydration / hydration

  `dehydrate_value/1` replaces environment-specific strings (cwd,
  config_home, UUIDs, timestamps) with stable placeholders so fixture
  hashes are reproducible across machines and sessions.

  `hydrate_value/1` restores the current-machine values when replaying.

  Ported from: src/services/vcr.ts
  """

  require Logger

  # Captured at compile time so Mix.env() is not called in production releases.
  @mix_env Mix.env()

  # ── Types ─────────────────────────────────────────────────────────────────

  @type message :: map()
  @type fixture_result :: {:ok, term()} | {:error, :not_found} | {:error, term()}

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Return `true` when VCR mode is active.

  Active in test environments (`MIX_ENV=test`) or when `FORCE_VCR=1` is
  set for Anthropic employees (`USER_TYPE=ant`).
  """
  @spec should_use_vcr?() :: boolean()
  def should_use_vcr? do
    @mix_env == :test or recording_enabled?()
  end

  @doc """
  Wrap a message API call with VCR fixture caching.

  `messages` is the list of conversation messages. Internally dehydrated for
  stable hashing. The returned messages are hydrated (UUIDs replaced with
  fresh random ones) on replay.

  If VCR mode is inactive, calls `f` directly.
  """
  @spec with_vcr(messages :: [message()], f :: (-> {:ok, [map()]} | {:error, term()})) ::
          {:ok, [map()]} | {:error, term()}
  def with_vcr(messages, f) do
    unless should_use_vcr?() do
      f.()
    else
      dehydrated_input = dehydrate_messages(messages)
      hash_parts = Enum.map(dehydrated_input, &sha1_hex(&1, 6))
      hash = Enum.join(hash_parts, "-")
      filename = fixture_path("#{hash}.json")

      case read_fixture(filename) do
        {:ok, %{"output" => output}} ->
          # Replay: hydrate values and assign fresh UUIDs
          hydrated =
            output
            |> Enum.with_index()
            |> Enum.map(fn {msg, idx} ->
              hydrate_message(msg, idx, generate_uuid())
            end)

          {:ok, hydrated}

        {:error, :not_found} ->
          if ci?() and not vcr_record?() do
            {:error,
             "Anthropic API fixture missing: #{filename}. Re-run tests with VCR_RECORD=1, then commit the result."}
          else
            case f.() do
              {:ok, results} = ok ->
                write_fixture(filename, %{
                  input: dehydrated_input,
                  output:
                    results
                    |> Enum.with_index()
                    |> Enum.map(fn {msg, idx} -> dehydrate_message(msg, idx) end)
                })

                ok

              err ->
                err
            end
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Wrap a streaming API call with VCR fixture caching.

  The stream is buffered on first run, stored as a fixture, and replayed on
  subsequent calls. If VCR mode is inactive, streams directly from `f`.

  Returns a `Stream` of message/event maps.
  """
  @spec with_streaming_vcr(
          messages :: [message()],
          f :: (-> Enumerable.t())
        ) :: Enumerable.t()
  def with_streaming_vcr(messages, f) do
    unless should_use_vcr?() do
      f.()
    else
      # Buffer the stream through with_vcr
      buffer_pid = self()
      buffer_ref = make_ref()

      result =
        with_vcr(messages, fn ->
          items = Enum.to_list(f.())
          send(buffer_pid, {buffer_ref, items})
          {:ok, items}
        end)

      case result do
        {:ok, items} ->
          # Check if we have buffered items from this run
          items_to_stream =
            receive do
              {^buffer_ref, buffered} -> buffered
            after
              0 -> items
            end

          Stream.unfold(items_to_stream, fn
            [] -> nil
            [h | t] -> {h, t}
          end)

        {:error, _} ->
          Stream.unfold([], fn _ -> nil end)
      end
    end
  end

  @doc """
  Wrap a token-count API call with VCR fixture caching.

  Input is dehydrated and normalized (UUIDs and timestamps replaced) before
  hashing so fixtures survive message-churn across test runs.

  Returns `{:ok, token_count | nil}`.
  """
  @spec with_token_count_vcr(
          messages :: [message()],
          tools :: [map()],
          f :: (-> {:ok, non_neg_integer() | nil})
        ) :: {:ok, non_neg_integer() | nil}
  def with_token_count_vcr(messages, tools, f) do
    unless should_use_vcr?() do
      f.()
    else
      cwd_slug = get_cwd() |> String.replace(~r/[^a-zA-Z0-9]/, "-")

      raw = Jason.encode!(%{messages: messages, tools: tools})

      dehydrated =
        raw
        |> dehydrate_value()
        |> to_string()
        |> String.replace(cwd_slug, "[CWD_SLUG]")
        |> String.replace(
          ~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i,
          "[UUID]"
        )
        |> String.replace(
          ~r/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z?/,
          "[TIMESTAMP]"
        )

      with_fixture_cached(dehydrated, "token-count", fn ->
        case f.() do
          {:ok, n} -> {:ok, %{token_count: n}}
          err -> err
        end
      end)
      |> case do
        {:ok, %{"token_count" => n}} -> {:ok, n}
        {:ok, %{token_count: n}} -> {:ok, n}
        _ -> {:ok, nil}
      end
    end
  end

  @doc """
  Dehydrate a string value by replacing environment-specific paths and IDs
  with stable placeholders.

  This is the canonical dehydration function used for all fixture hashing.
  """
  @spec dehydrate_value(value :: term()) :: term()
  def dehydrate_value(s) when is_binary(s) do
    cwd = get_cwd()
    config_home = get_config_home()

    s
    |> String.replace(~r/num_files="\d+"/, ~s(num_files="[NUM]"))
    |> String.replace(~r/duration_ms="\d+"/, ~s(duration_ms="[DURATION]"))
    |> String.replace(~r/cost_usd="\d+"/, ~s(cost_usd="[COST]"))
    |> String.replace(config_home, "[CONFIG_HOME]")
    |> String.replace(cwd, "[CWD]")
    |> String.replace(~r/Available commands:.+/, "Available commands: [COMMANDS]")
    |> normalize_path_placeholders()
    |> handle_files_modified()
  end

  def dehydrate_value(other), do: other

  @doc """
  Hydrate a dehydrated string by replacing placeholders with the current
  machine's actual values.
  """
  @spec hydrate_value(value :: term()) :: term()
  def hydrate_value(s) when is_binary(s) do
    s
    |> String.replace("[NUM]", "1")
    |> String.replace("[DURATION]", "100")
    |> String.replace("[CONFIG_HOME]", get_config_home())
    |> String.replace("[CWD]", get_cwd())
  end

  def hydrate_value(other), do: other

  # ── Private ────────────────────────────────────────────────────────────────

  defp with_fixture_cached(input, fixture_name, f) do
    hash = sha1_hex(input, 12)
    filename = fixture_path("#{fixture_name}-#{hash}.json")

    case read_fixture(filename) do
      {:ok, data} ->
        {:ok, data}

      {:error, :not_found} ->
        if ci?() and not vcr_record?() do
          {:error,
           "Fixture missing: #{filename}. Re-run tests with VCR_RECORD=1, then commit the result."}
        else
          case f.() do
            {:ok, result} ->
              write_fixture(filename, result)
              {:ok, result}

            err ->
              err
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp dehydrate_messages(messages) do
    Enum.map(messages, fn msg ->
      content = msg[:content] || msg["content"] || []

      dehydrated_content =
        cond do
          is_binary(content) ->
            dehydrate_value(content)

          is_list(content) ->
            Enum.map(content, &dehydrate_content_block/1)

          true ->
            content
        end

      Map.put(msg, :content, dehydrated_content)
    end)
  end

  defp dehydrate_content_block(block) when is_map(block) do
    type = block[:type] || block["type"]

    case type do
      "tool_result" ->
        content = block[:content] || block["content"]
        dehydrated = dehydrate_tool_result_content(content)
        Map.merge(block, %{content: dehydrated})

      "text" ->
        text = block[:text] || block["text"] || ""
        Map.merge(block, %{text: dehydrate_value(text)})

      "tool_use" ->
        input = block[:input] || block["input"] || %{}
        Map.merge(block, %{input: dehydrate_map_deep(input)})

      _ ->
        block
    end
  end

  defp dehydrate_content_block(other), do: other

  defp dehydrate_tool_result_content(content) when is_binary(content) do
    dehydrate_value(content)
  end

  defp dehydrate_tool_result_content(content) when is_list(content) do
    Enum.map(content, fn block ->
      type = (block[:type] || block["type"]) |> to_string()

      case type do
        "text" ->
          text = block[:text] || block["text"] || ""
          Map.merge(block, %{text: dehydrate_value(text)})

        _ ->
          block
      end
    end)
  end

  defp dehydrate_tool_result_content(other), do: other

  defp dehydrate_map_deep(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      dehydrated_v =
        cond do
          is_list(v) -> Enum.map(v, &dehydrate_map_deep/1)
          is_map(v) -> dehydrate_map_deep(v)
          is_binary(v) -> dehydrate_value(v)
          true -> v
        end

      {k, dehydrated_v}
    end)
  end

  defp dehydrate_map_deep(other), do: other

  defp dehydrate_message(message, index) do
    type = message[:type] || message["type"]

    if type == "assistant" do
      %{
        uuid: "UUID-#{index}",
        request_id: "REQUEST_ID",
        timestamp: message[:timestamp] || message["timestamp"],
        type: "assistant",
        message: dehydrate_assistant_content(message[:message] || message["message"] || %{})
      }
    else
      message
    end
  end

  defp dehydrate_assistant_content(msg_map) when is_map(msg_map) do
    content = msg_map[:content] || msg_map["content"] || []

    dehydrated =
      Enum.map(content, fn block ->
        type = (block[:type] || block["type"]) |> to_string()

        case type do
          "text" ->
            text = block[:text] || block["text"] || ""
            citations = block[:citations] || block["citations"] || []
            Map.merge(block, %{text: dehydrate_value(text), citations: citations})

          "tool_use" ->
            input = block[:input] || block["input"] || %{}
            Map.merge(block, %{input: dehydrate_map_deep(input)})

          _ ->
            block
        end
      end)

    Map.put(msg_map, :content, dehydrated)
  end

  defp hydrate_message(message, index, uuid) do
    type = message[:type] || message["type"]

    if type == "assistant" do
      %{
        uuid: uuid || "UUID-#{index}",
        request_id: "REQUEST_ID",
        timestamp: message[:timestamp] || message["timestamp"],
        type: "assistant",
        message: hydrate_assistant_content(message[:message] || message["message"] || %{})
      }
    else
      message
    end
  end

  defp hydrate_assistant_content(msg_map) when is_map(msg_map) do
    content = msg_map[:content] || msg_map["content"] || []

    hydrated =
      Enum.map(content, fn block ->
        type = (block[:type] || block["type"]) |> to_string()

        case type do
          "text" ->
            text = block[:text] || block["text"] || ""
            Map.merge(block, %{text: hydrate_value(text)})

          "tool_use" ->
            input = block[:input] || block["input"] || %{}
            Map.merge(block, %{input: hydrate_map_deep(input)})

          _ ->
            block
        end
      end)

    Map.put(msg_map, :content, hydrated)
  end

  defp hydrate_map_deep(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      hydrated_v =
        cond do
          is_list(v) -> Enum.map(v, &hydrate_map_deep/1)
          is_map(v) -> hydrate_map_deep(v)
          is_binary(v) -> hydrate_value(v)
          true -> v
        end

      {k, hydrated_v}
    end)
  end

  defp hydrate_map_deep(other), do: other

  defp normalize_path_placeholders(s) do
    s
    |> String.replace(~r/\[CWD\][^\s"'<>]*/, fn match ->
      match
      |> String.replace("\\\\", "/")
      |> String.replace("\\", "/")
    end)
    |> String.replace(~r/\[CONFIG_HOME\][^\s"'<>]*/, fn match ->
      match
      |> String.replace("\\\\", "/")
      |> String.replace("\\", "/")
    end)
  end

  defp handle_files_modified(s) do
    if String.contains?(s, "Files modified by user:") do
      "Files modified by user: [FILES]"
    else
      s
    end
  end

  defp read_fixture(path) do
    case File.read(path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, data} -> {:ok, data}
          {:error, reason} -> {:error, reason}
        end

      {:error, :enoent} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp write_fixture(path, data) do
    try do
      File.mkdir_p!(Path.dirname(path))

      content = Jason.encode!(data, pretty: true)
      File.write!(path, content)
      Logger.debug("[VCR] Wrote fixture: #{path}")
    rescue
      e -> Logger.warning("[VCR] Failed to write fixture #{path}: #{Exception.message(e)}")
    end
  end

  defp fixture_path(filename) do
    root =
      System.get_env("CLAUDE_CODE_TEST_FIXTURES_ROOT") ||
        get_cwd()

    Path.join([root, "fixtures", filename])
  end

  defp sha1_hex(input, length) do
    encoded = Jason.encode!(input)
    :crypto.hash(:sha, encoded) |> Base.encode16(case: :lower) |> String.slice(0, length)
  rescue
    _ ->
      :crypto.hash(:sha, to_string(input)) |> Base.encode16(case: :lower) |> String.slice(0, length)
  end

  defp generate_uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::30, e::48>> = :crypto.strong_rand_bytes(16)

    version = 4
    variant = 0b10

    <<a::32, b::16, version::4, c::12, variant::2, d::30, e::48>>
    |> Base.encode16(case: :lower)
    |> then(fn hex ->
      <<p1::8-bytes, p2::4-bytes, p3::4-bytes, p4::4-bytes, p5::12-bytes>> = hex
      "#{p1}-#{p2}-#{p3}-#{p4}-#{p5}"
    end)
  end

  # VCR recording via env vars is only permitted in dev/test; never in prod.
  # This prevents API request/response data from being written to disk in
  # shared or deployed environments even if someone sets USER_TYPE=ant + FORCE_VCR=1.
  defp recording_enabled? do
    @mix_env in [:dev, :test] and
      System.get_env("USER_TYPE") == "ant" and
      System.get_env("FORCE_VCR") in ["1", "true"]
  end

  defp ci? do
    System.get_env("CI") in ["1", "true"] or
      System.get_env("MIX_ENV") == "ci"
  end

  defp vcr_record? do
    System.get_env("VCR_RECORD") in ["1", "true"]
  end

  defp get_cwd do
    File.cwd!()
  end

  defp get_config_home do
    System.get_env("CLAUDE_CONFIG_HOME") ||
      Path.join(System.user_home!(), ".claude")
  end
end
