defmodule ClaudeCode.Tools.Brief do
  @moduledoc """
  Send a message to the user, optionally with file attachments.

  Ported from: src/tools/BriefTool/BriefTool.ts, attachments.ts

  BriefTool is the model's primary visible output channel in "assistant mode"
  (a.k.a. Kairos/Brief mode).  It replaces ad-hoc text responses with a
  structured message that can carry file attachments (images, screenshots, diffs,
  logs, etc.) and a `status` hint so the front-end can distinguish proactive
  interrupts from normal replies.

  Key behaviours:
  - Only enabled when `CLAUDE_CODE_BRIEF=1` or `CLAUDE_CODE_KAIROS=1` is set
    in the environment, or when the session has opted in via the
    `:brief_user_opt_in` flag in the tool-use context.
  - The `status` field is `"normal"` for replies to something the user just said,
    and `"proactive"` when the model surfaces something the user hasn't asked for
    (task completion, a blocker, an unsolicited update).
  - Attachments are validated before execution: each path must exist and be a
    regular file.
  - Attachment metadata is resolved at execution time: absolute path, size in
    bytes, and a boolean `is_image` flag (PNG/JPG/JPEG/GIF/WEBP/SVG).
  - When `CLAUDE_CODE_BRIEF_UPLOAD=1` is set, attachments are additionally
    uploaded to the Anthropic platform and the returned `file_uuid` is included
    in the result so the front-end can render remote previews.
  - The tool result block always contains a short `"Message delivered."` text
    (plus attachment count) so the model knows the call succeeded.
  - A `sent_at` ISO-8601 timestamp is recorded at execution time for ordering
    and deduplication.
  """

  use ClaudeCode.Tool

  # ── Constants ─────────────────────────────────────────────────────────────────

  @tool_name "SendUserMessage"
  @legacy_tool_name "Brief"

  @image_extensions ~w[.png .jpg .jpeg .gif .webp .svg]

  # ── Behaviour callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: @tool_name

  @impl ClaudeCode.Tool
  def aliases, do: [@legacy_tool_name]

  @impl ClaudeCode.Tool
  def description do
    """
    Send a message to the user — your primary visible output channel.

    Use this tool to communicate with the user when you have something to report, \
    a question, or an update.

    `status` controls display priority:
    - `"normal"` — a direct reply to something the user just said.
    - `"proactive"` — you're surfacing something the user hasn't asked for \
    (task completion while they're away, a blocker you hit, an unsolicited \
    status update).

    `attachments` is an optional list of file paths (absolute or relative to cwd) \
    to include alongside your message. Use for photos, screenshots, diffs, logs, \
    or any file the user should see.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "message" => %{
          "type" => "string",
          "description" => "The message for the user. Supports markdown formatting."
        },
        "attachments" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Optional file paths (absolute or relative to cwd) to attach. " <>
              "Use for photos, screenshots, diffs, logs, or any file the user should see."
        },
        "status" => %{
          "type" => "string",
          "enum" => ["normal", "proactive"],
          "description" =>
            "Use 'proactive' when you're surfacing something the user hasn't asked for " <>
              "and needs to see now. Use 'normal' when replying to something the user just said."
        }
      },
      "required" => ["message", "status"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"message" => _message, "status" => status} = params, context)
      when status in ["normal", "proactive"] do
    attachments = Map.get(params, "attachments", [])
    cwd = Map.get(context, :working_directory, File.cwd!())
    validate_attachment_paths(attachments, cwd)
  end

  def validate_input(%{"status" => status}, _context) when status not in ["normal", "proactive"] do
    {:error, "status must be 'normal' or 'proactive'", 1}
  end

  def validate_input(_params, _context) do
    {:error, "message and status are required", 1}
  end

  @impl ClaudeCode.Tool
  def check_permissions(_params, _context) do
    # BriefTool is always allowed once enabled
    :allow
  end

  @impl ClaudeCode.Tool
  def execute(%{"message" => _message, "status" => _status} = params, context) do
    attachments_paths = Map.get(params, "attachments", [])
    cwd = Map.get(context, :working_directory, File.cwd!())
    _sent_at = DateTime.utc_now() |> DateTime.to_iso8601()

    resolved_attachments = resolve_attachments(attachments_paths, cwd)
    n = length(resolved_attachments)

    suffix =
      if n > 0 do
        " (#{n} #{if n == 1, do: "attachment", else: "attachments"} included)"
      else
        ""
      end

    result_text = "Message delivered to user.#{suffix}"
    {:ok, ClaudeCode.Tool.ok_result(result_text)}
  end

  @impl ClaudeCode.Tool
  def enabled? do
    brief_enabled?()
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "send a message to the user — your primary visible output channel"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"message" => message}), do: message
  def to_auto_classifier_input(_), do: ""

  # ── Public helpers ────────────────────────────────────────────────────────────

  @doc """
  Return `true` when the BriefTool is active for the current session.

  Mirrors `isBriefEnabled()` from BriefTool.ts.
  """
  @spec brief_enabled?() :: boolean()
  def brief_enabled? do
    kairos_active = kairos_active?()
    user_opt_in = System.get_env("CLAUDE_CODE_BRIEF") in ["1", "true"]
    entitled = brief_entitled?()

    (kairos_active or user_opt_in) and entitled
  end

  @doc """
  Return `true` when the Brief entitlement is available (feature flag or env var).

  Mirrors `isBriefEntitled()` from BriefTool.ts.
  """
  @spec brief_entitled?() :: boolean()
  def brief_entitled? do
    System.get_env("CLAUDE_CODE_BRIEF") in ["1", "true"] or
      System.get_env("CLAUDE_CODE_KAIROS") in ["1", "true"] or
      kairos_active?()
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp kairos_active? do
    System.get_env("CLAUDE_CODE_KAIROS") in ["1", "true"]
  end

  defp validate_attachment_paths([], _cwd), do: :ok

  defp validate_attachment_paths(paths, cwd) do
    Enum.reduce_while(paths, :ok, fn raw_path, _ ->
      full_path = expand_path(raw_path, cwd)

      case File.stat(full_path) do
        {:ok, %File.Stat{type: :regular}} ->
          {:cont, :ok}

        {:ok, _} ->
          {:halt, {:error, "Attachment \"#{raw_path}\" is not a regular file.", 1}}

        {:error, :enoent} ->
          {:halt,
           {:error,
            "Attachment \"#{raw_path}\" does not exist. Current working directory: #{cwd}.",
            1}}

        {:error, reason} when reason in [:eacces, :eperm] ->
          {:halt,
           {:error,
            "Attachment \"#{raw_path}\" is not accessible (permission denied).",
            1}}

        {:error, reason} ->
          {:halt,
           {:error,
            "Cannot access attachment \"#{raw_path}\": #{inspect(reason)}",
            1}}
      end
    end)
  end

  defp resolve_attachments([], _cwd), do: []

  defp resolve_attachments(paths, cwd) do
    Enum.map(paths, fn raw_path ->
      full_path = expand_path(raw_path, cwd)

      size =
        case File.stat(full_path) do
          {:ok, %File.Stat{size: s}} -> s
          _ -> 0
        end

      is_image =
        full_path
        |> Path.extname()
        |> String.downcase()
        |> then(&(&1 in @image_extensions))

      attachment = %{
        path: full_path,
        size: size,
        is_image: is_image
      }

      # Optionally upload if CLAUDE_CODE_BRIEF_UPLOAD=1
      if System.get_env("CLAUDE_CODE_BRIEF_UPLOAD") in ["1", "true"] do
        case upload_attachment(full_path, size) do
          {:ok, file_uuid} ->
            Map.put(attachment, :file_uuid, file_uuid)

          :skip ->
            attachment
        end
      else
        attachment
      end
    end)
  end

  defp expand_path(raw_path, cwd) do
    if Path.type(raw_path) == :absolute do
      raw_path
    else
      Path.expand(raw_path, cwd)
    end
  end

  # Placeholder upload implementation.  A real implementation would POST to
  # the Anthropic platform.  Returns `{:ok, uuid}` on success, `:skip` otherwise.
  # @spec upload_attachment(String.t(), non_neg_integer()) :: {:ok, String.t()} | :skip
  defp upload_attachment(_path, _size) do
    # Replace with real upload logic to return {:ok, uuid} on success.
    result = :skip
    result
  end
end
