defmodule ClaudeCode.Commands.Copy do
  @moduledoc """
  Copy command — copies Claude's last response (or the Nth-latest) to the
  clipboard.

  Ported from: src/commands/copy/copy.tsx

  The TS source:
  1. Walks the message list newest-first, collecting text from assistant turns.
  2. Parses the selected response for markdown code blocks.
  3. If code blocks are found, presents a selection UI (full response vs.
     individual code blocks).
  4. Copies the selection to the clipboard via OSC52 escape sequence or the
     `pbcopy` / `xclip` / `xdotool` system command.
  5. Optionally writes the response to a temp file for full-response mode.

  Usage: `/copy` or `/copy N` (N = 1 for latest, 2 for second-latest, etc.)
  """

  require Logger

  @max_lookback 20
  @copy_dir Path.join(System.tmp_dir!(), "claude")
  @response_filename "response.md"

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "copy"
  def description, do: "Copy Claude's last response to clipboard (or /copy N for the Nth-latest)"

  # ─────────────────────────────────────────────────────────────────────────────
  # Types
  # ─────────────────────────────────────────────────────────────────────────────

  @type code_block :: %{code: String.t(), lang: String.t() | nil}

  @type copy_target ::
          {:full_response, text :: String.t()}
          | {:code_block, block :: code_block()}

  # ─────────────────────────────────────────────────────────────────────────────
  # Entry point
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Copy the Nth-latest assistant response to the clipboard.

  `args`     — raw argument string; blank = latest (N=1), or a number.
  `messages` — the full message history list.

  Returns `{:ok, message}` describing what was copied, or `{:error, reason}`.
  """
  @spec run(String.t(), [map()]) :: {:ok, String.t()} | {:error, String.t()}
  def run(args, messages) do
    index = parse_index(args)

    case collect_recent_assistant_texts(messages) |> Enum.at(index - 1) do
      nil ->
        {:error, "No assistant response found at position #{index}"}

      text ->
        copy_text(text)
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Message collection
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Walk `messages` newest-first, returning text from assistant turns that
  actually said something (skips tool-use-only turns and API errors).

  Index 0 = latest, 1 = second-to-latest, etc. Caps at `@max_lookback`.
  """
  @spec collect_recent_assistant_texts([map()]) :: [String.t()]
  def collect_recent_assistant_texts(messages) do
    messages
    |> Enum.reverse()
    |> Enum.reduce_while([], fn msg, acc ->
      if length(acc) >= @max_lookback do
        {:halt, acc}
      else
        role = Map.get(msg, :role, Map.get(msg, "role"))
        is_error = Map.get(msg, :is_api_error_message, Map.get(msg, "isApiErrorMessage", false))

        if role in ["assistant", :assistant] and not is_error do
          content = Map.get(msg, :content, Map.get(msg, "content", []))
          text = extract_text_content(content)

          if text && text != "" do
            {:cont, [text | acc]}
          else
            {:cont, acc}
          end
        else
          {:cont, acc}
        end
      end
    end)
    |> Enum.reverse()
  end

  defp extract_text_content(content) when is_binary(content), do: content

  defp extract_text_content(content) when is_list(content) do
    content
    |> Enum.filter(fn block ->
      case block do
        %{"type" => "text"} -> true
        %{type: :text} -> true
        _ -> false
      end
    end)
    |> Enum.map_join("\n\n", fn block ->
      Map.get(block, "text", Map.get(block, :text, ""))
    end)
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_text_content(_), do: nil

  # ─────────────────────────────────────────────────────────────────────────────
  # Code block extraction
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Extract fenced code blocks from a markdown string.

  Returns a list of `%{code: ..., lang: ...}` maps.
  """
  @spec extract_code_blocks(String.t()) :: [code_block()]
  def extract_code_blocks(text) do
    # Match ```lang\n...\n``` patterns
    pattern = ~r/```(?<lang>[^\n]*)\n(?<code>.*?)```/s

    Regex.scan(pattern, text, capture: :all_names)
    |> Enum.map(fn [lang, code] ->
      lang_val = if lang == "", do: nil, else: lang
      %{code: code, lang: lang_val}
    end)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Clipboard operations
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Copy text to the system clipboard."
  @spec copy_text(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def copy_text(text) do
    # Try OSC52 first (works in most modern terminals including SSH)
    case try_osc52(text) do
      :ok ->
        maybe_write_to_file(text)
        {:ok, "Copied #{byte_size(text)} bytes to clipboard"}

      :not_supported ->
        case try_system_clipboard(text) do
          :ok ->
            maybe_write_to_file(text)
            {:ok, "Copied #{byte_size(text)} bytes to clipboard"}

          {:error, reason} ->
            {:error, "Could not copy to clipboard: #{reason}"}
        end
    end
  end

  # OSC 52 clipboard escape sequence — write directly to the terminal.
  defp try_osc52(text) do
    # Only attempt if we have a controlling terminal.
    if IO.ANSI.enabled?() do
      encoded = Base.encode64(text)
      # \e]52;c;<base64>\a
      sequence = "\e]52;c;#{encoded}\a"

      case IO.write(:stdio, sequence) do
        :ok -> :ok
        _ -> :not_supported
      end
    else
      :not_supported
    end
  rescue
    _ -> :not_supported
  end

  defp try_system_clipboard(text) do
    candidates = [
      {"pbcopy", []},
      {"xclip", ["-selection", "clipboard"]},
      {"xsel", ["--clipboard", "--input"]},
      {"clip", []}
    ]

    result =
      Enum.find_value(candidates, fn {cmd, args} ->
        if System.find_executable(cmd) do
          case System.cmd(cmd, args, in: text, stderr_to_stdout: true) do
            {_, 0} -> {:ok, cmd}
            _ -> nil
          end
        end
      end)

    case result do
      nil -> {:error, "No clipboard command found (tried pbcopy, xclip, xsel, clip)"}
      {:ok, _cmd} -> :ok
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp maybe_write_to_file(text) do
    path = Path.join(@copy_dir, @response_filename)

    try do
      File.mkdir_p!(@copy_dir)
      File.write!(path, text)
      Logger.debug("[Copy] Response written to #{path}")
    rescue
      _ -> :ok
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Helpers
  # ─────────────────────────────────────────────────────────────────────────────

  defp parse_index(args) do
    case Integer.parse(String.trim(args)) do
      {n, ""} when n >= 1 -> n
      _ -> 1
    end
  end

  @doc "Path where the last copied response is written."
  def last_response_path, do: Path.join(@copy_dir, @response_filename)
end
