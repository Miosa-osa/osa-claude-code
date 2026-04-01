defmodule ClaudeCode.Utils.ToolResultStorage do
  @moduledoc """
  Persist large tool results to disk instead of truncating them.

  Ported from: src/utils/toolResultStorage.ts

  ## Overview

  When a tool produces more output than fits in the context window the result
  is written to a per-session file. The API message is replaced with a compact
  reference:

      <persisted-output>
      File: /path/to/result.txt
      Size: 42 KB (10,800 chars)
      Preview: first 2000 chars here…
      </persisted-output>

  The model can subsequently read the file with the Read tool if it needs the
  full content.

  ## Storage Layout

      ~/.claude/projects/<sanitized_cwd>/<session_id>/tool-results/<id>.<ext>

  `<id>` is the tool-use ID from the API. Extension is `.json` for structured
  results, `.txt` otherwise.

  ## Threshold

  The effective persistence threshold is determined per-tool:

    * If `declared_max_result_size_chars` is `:infinity`, tool output is never
      persisted (e.g. the FileRead tool reading its own output back would be
      circular).
    * Otherwise the effective threshold is
      `min(declared_max, DEFAULT_MAX_RESULT_SIZE_CHARS)`.
  """

  require Logger

  @tool_results_subdir "tool-results"
  @persisted_output_tag "<persisted-output>"
  @persisted_output_closing_tag "</persisted-output>"
  @tool_result_cleared_message "[Old tool result content cleared]"
  @default_max_result_size_chars 50_000
  @preview_size_bytes 2_000
  @max_tool_result_bytes 1_048_576

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type persisted_tool_result :: %{
          filepath: String.t(),
          original_size: non_neg_integer(),
          is_json: boolean(),
          preview: String.t(),
          has_more: boolean()
        }

  @type persist_error :: %{error: String.t()}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Compute the effective persistence threshold for a tool.

  Returns `:infinity` when `declared_max` is `:infinity` (opt-out).
  Otherwise returns `min(declared_max, DEFAULT_MAX_RESULT_SIZE_CHARS)`.
  """
  @spec get_persistence_threshold(String.t(), :infinity | non_neg_integer()) ::
          :infinity | non_neg_integer()
  def get_persistence_threshold(_tool_name, :infinity), do: :infinity

  def get_persistence_threshold(_tool_name, declared_max) when is_integer(declared_max) do
    min(declared_max, @default_max_result_size_chars)
  end

  @doc """
  Persist a tool result to disk if it exceeds the threshold.

  Returns `{:ok, %{persisted: persisted_tool_result()}}` when the result was
  stored, `{:ok, %{persisted: nil}}` when it fits within the threshold, or
  `{:error, reason}` on failure.
  """
  @spec maybe_persist_result(
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          String.t(),
          String.t()
        ) :: {:ok, persisted_tool_result() | nil} | {:error, term()}
  def maybe_persist_result(tool_use_id, tool_name, content, threshold, cwd, session_id)
      when is_binary(content) do
    size = String.length(content)

    if size <= threshold do
      {:ok, nil}
    else
      persist_result(tool_use_id, tool_name, content, cwd, session_id)
    end
  end

  @doc """
  Persist a result unconditionally.
  """
  @spec persist_result(String.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, persisted_tool_result()} | {:error, term()}
  def persist_result(tool_use_id, _tool_name, content, cwd, session_id) do
    tool_results_dir = get_tool_results_dir(cwd, session_id)

    {is_json, normalized_content} =
      case Jason.decode(content) do
        {:ok, _} ->
          {true, content}

        {:error, _} ->
          {false, content}
      end

    filepath = get_tool_result_path(tool_results_dir, tool_use_id, is_json)
    original_size = String.length(content)

    with :ok <- File.mkdir_p(tool_results_dir),
         :ok <- File.write(filepath, normalized_content) do
      preview = String.slice(content, 0, @preview_size_bytes)
      has_more = original_size > @preview_size_bytes

      {:ok,
       %{
         filepath: filepath,
         original_size: original_size,
         is_json: is_json,
         preview: preview,
         has_more: has_more
       }}
    end
  end

  @doc """
  Build the reference message to inject into the conversation in place of
  the full tool result.
  """
  @spec build_persisted_reference(persisted_tool_result()) :: String.t()
  def build_persisted_reference(%{
        filepath: filepath,
        original_size: original_size,
        preview: preview,
        has_more: has_more
      }) do
    size_str = format_file_size(original_size)
    preview_note = if has_more, do: "\n\n[... #{size_str} total, showing first #{@preview_size_bytes} chars ...]", else: ""

    """
    #{@persisted_output_tag}
    File: #{filepath}
    Size: #{size_str} (#{original_size} chars)
    Preview: #{preview}#{preview_note}
    #{@persisted_output_closing_tag}
    """
  end

  @doc """
  Check whether a tool result content string represents a persisted reference.
  """
  @spec persisted_reference?(String.t()) :: boolean()
  def persisted_reference?(content) when is_binary(content) do
    String.contains?(content, @persisted_output_tag)
  end

  @doc """
  Extract the file path from a persisted reference string.

  Returns `{:ok, path}` or `{:error, :not_a_reference}`.
  """
  @spec extract_filepath_from_reference(String.t()) ::
          {:ok, String.t()} | {:error, :not_a_reference}
  def extract_filepath_from_reference(content) when is_binary(content) do
    case Regex.run(~r/File: (.+)\n/, content) do
      [_, path] -> {:ok, String.trim(path)}
      _ -> {:error, :not_a_reference}
    end
  end

  @doc """
  Read the full content from a persisted tool result file.
  """
  @spec read_persisted_result(String.t()) :: {:ok, String.t()} | {:error, term()}
  def read_persisted_result(filepath) do
    File.read(filepath)
  end

  @doc """
  Return the directory path for tool results in this session.
  """
  @spec get_tool_results_dir(String.t(), String.t()) :: String.t()
  def get_tool_results_dir(cwd, session_id) do
    config_home =
      System.get_env("CLAUDE_CONFIG_HOME") ||
        Path.join(System.user_home!(), ".claude")

    sanitized_cwd = sanitize_path(cwd)
    Path.join([config_home, "projects", sanitized_cwd, session_id, @tool_results_subdir])
  end

  @doc """
  Clear old tool results from messages in a conversation to free context.

  Replaces the content of each tool result block that is not in
  `keep_ids` with `@tool_result_cleared_message`.

  Returns the updated message list.
  """
  @spec clear_old_tool_results([map()], MapSet.t(String.t())) :: [map()]
  def clear_old_tool_results(messages, keep_ids) when is_list(messages) do
    Enum.map(messages, fn message ->
      case message do
        %{"role" => "user", "content" => content} when is_list(content) ->
          updated_content =
            Enum.map(content, fn block ->
              case block do
                %{"type" => "tool_result", "tool_use_id" => id} = tr
                when not is_nil(id) ->
                  if not MapSet.member?(keep_ids, id) do
                    %{tr | "content" => @tool_result_cleared_message}
                  else
                    tr
                  end

                other ->
                  other
              end
            end)

          %{message | "content" => updated_content}

        other ->
          other
      end
    end)
  end

  @doc """
  Return the cleared-message sentinel constant.
  """
  @spec cleared_message() :: String.t()
  def cleared_message, do: @tool_result_cleared_message

  @doc """
  Return the max tool result bytes constant.
  """
  @spec max_tool_result_bytes() :: non_neg_integer()
  def max_tool_result_bytes, do: @max_tool_result_bytes

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec get_tool_result_path(String.t(), String.t(), boolean()) :: String.t()
  defp get_tool_result_path(dir, id, is_json) do
    ext = if is_json, do: "json", else: "txt"
    # Sanitize the ID to be safe as a filename.
    safe_id = Regex.replace(~r/[^a-zA-Z0-9_-]/, id, "_")
    Path.join(dir, "#{safe_id}.#{ext}")
  end

  @spec sanitize_path(String.t()) :: String.t()
  defp sanitize_path(path) do
    path
    |> String.replace("/", "-")
    |> String.replace("\\", "-")
    |> String.trim_leading("-")
    |> case do
      "" -> "root"
      s -> s
    end
  end

  @spec format_file_size(non_neg_integer()) :: String.t()
  defp format_file_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_file_size(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_file_size(bytes), do: "#{Float.round(bytes / (1024 * 1024), 1)} MB"
end
