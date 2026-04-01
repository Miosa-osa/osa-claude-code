defmodule ClaudeCode.Bridge.InboundAttachments do
  @moduledoc """
  Resolve file_uuid attachments on inbound bridge user messages.

  Ported from: src/bridge/inboundAttachments.ts

  Web composer uploads via cookie-authed /api/{org}/upload and sends a
  `file_uuid` alongside the message. Here we fetch each via
  `GET /api/oauth/files/{uuid}/content` (OAuth-authed) and write to
  `~/.claude/uploads/{session_id}/`, then return `@"<path>"` refs to
  prepend. Claude's Read tool takes it from there.

  Best-effort: any failure (no token, network, non-2xx, disk) logs debug
  and skips that attachment. The message still reaches Claude, just without
  the `@"path"` prefix.
  """

  require Logger

  @download_timeout_ms 30_000

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type attachment :: %{file_uuid: String.t(), file_name: String.t()}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Extract `file_attachments` from a loosely-typed inbound message.

  Returns an empty list if the field is absent or malformed.
  """
  @spec extract_inbound_attachments(any()) :: [attachment()]
  def extract_inbound_attachments(msg) when is_map(msg) do
    case msg["file_attachments"] do
      nil ->
        []

      attachments when is_list(attachments) ->
        Enum.flat_map(attachments, fn att ->
          case att do
            %{"file_uuid" => uuid, "file_name" => name}
            when is_binary(uuid) and is_binary(name) ->
              [%{file_uuid: uuid, file_name: name}]

            _ ->
              []
          end
        end)

      _ ->
        []
    end
  end

  def extract_inbound_attachments(_), do: []

  @doc """
  Resolve all attachments on an inbound message to a prefix string of
  `@"path"` refs. Returns `""` if none resolve.
  """
  @spec resolve_inbound_attachments([attachment()], String.t()) :: String.t()
  def resolve_inbound_attachments([], _session_id), do: ""

  def resolve_inbound_attachments(attachments, session_id) do
    debug("resolving #{length(attachments)} attachment(s)")

    paths =
      attachments
      |> Task.async_stream(&resolve_one(&1, session_id), timeout: @download_timeout_ms + 5_000)
      |> Enum.flat_map(fn
        {:ok, {:ok, path}} -> [path]
        _ -> []
      end)

    if paths == [] do
      ""
    else
      Enum.map_join(paths, " ", fn p -> ~s(@"#{p}") end) <> " "
    end
  end

  @doc """
  Prepend `@"path"` refs to content, whichever form it's in.

  Targets the LAST text block so `processUserInputBase` can find it.
  """
  @spec prepend_path_refs(String.t() | list(), String.t()) :: String.t() | list()
  def prepend_path_refs(content, ""), do: content

  def prepend_path_refs(content, prefix) when is_binary(content) do
    prefix <> content
  end

  def prepend_path_refs(content, prefix) when is_list(content) do
    # Find the LAST text block
    last_text_idx =
      content
      |> Enum.with_index()
      |> Enum.filter(fn {block, _idx} -> is_map(block) and block["type"] == "text" end)
      |> List.last()
      |> case do
        {_block, idx} -> idx
        nil -> nil
      end

    if last_text_idx do
      List.update_at(content, last_text_idx, fn block ->
        %{block | "text" => prefix <> block["text"]}
      end)
    else
      # No text block — append one at the end so it's last
      content ++ [%{"type" => "text", "text" => String.trim_trailing(prefix)}]
    end
  end

  @doc """
  Convenience: extract + resolve + prepend. No-op when the message has no
  `file_attachments` field (fast path — no network, returns same reference).
  """
  @spec resolve_and_prepend(any(), String.t() | list(), String.t()) ::
          String.t() | list()
  def resolve_and_prepend(msg, content, session_id) do
    attachments = extract_inbound_attachments(msg)

    if attachments == [] do
      content
    else
      prefix = resolve_inbound_attachments(attachments, session_id)
      prepend_path_refs(content, prefix)
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp resolve_one(%{file_uuid: uuid, file_name: name}, session_id) do
    token = ClaudeCode.Bridge.Config.get_access_token()

    if is_nil(token) do
      debug("skip: no oauth token")
      {:error, :no_token}
    else
      base_url = ClaudeCode.Bridge.Config.get_base_url()
      url = "#{base_url}/api/oauth/files/#{URI.encode(uuid)}/content"

      case download(url, token) do
        {:ok, data} ->
          write_attachment(uuid, name, data, session_id)

        {:error, reason} ->
          debug("fetch #{uuid} failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp download(url, token) do
    headers = [{"Authorization", "Bearer #{token}"}]

    case :httpc.request(
           :get,
           {String.to_charlist(url),
            Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)},
           [{:timeout, @download_timeout_ms}],
           [{:body_format, :binary}]
         ) do
      {:ok, {{_proto, 200, _reason}, _resp_headers, body}} ->
        {:ok, body}

      {:ok, {{_proto, status, _reason}, _resp_headers, _body}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, {:network_error, reason}}
    end
  end

  defp write_attachment(uuid, name, data, session_id) do
    safe_name = sanitize_file_name(name)
    prefix = String.slice(uuid, 0, 8) |> String.replace(~r/[^a-zA-Z0-9_-]/, "_")
    dir = uploads_dir(session_id)
    out_path = Path.join(dir, "#{prefix}-#{safe_name}")

    case File.mkdir_p(dir) do
      :ok ->
        case File.write(out_path, data) do
          :ok ->
            debug("resolved #{uuid} → #{out_path} (#{byte_size(data)} bytes)")
            {:ok, out_path}

          {:error, reason} ->
            debug("write #{out_path} failed: #{inspect(reason)}")
            {:error, {:write_failed, reason}}
        end

      {:error, reason} ->
        debug("mkdir #{dir} failed: #{inspect(reason)}")
        {:error, {:mkdir_failed, reason}}
    end
  end

  defp sanitize_file_name(name) do
    base = Path.basename(name)
    cleaned = String.replace(base, ~r/[^a-zA-Z0-9._-]/, "_")
    if cleaned == "", do: "attachment", else: cleaned
  end

  defp uploads_dir(session_id) do
    Path.join([
      ClaudeCode.Env.claude_config_home_dir(),
      "uploads",
      session_id
    ])
  end

  defp debug(msg), do: Logger.debug("[bridge:inbound-attach] #{msg}")
end
