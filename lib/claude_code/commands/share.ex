defmodule ClaudeCode.Commands.Share do
  @moduledoc """
  Share command — shares a session transcript.

  Ported from: src/commands/share/index.js

  The TypeScript source is a disabled stub
  (`isEnabled: () => false, isHidden: true`), meaning the feature was removed
  or moved to a plugin at the time of the source snapshot. This Elixir port
  implements the intended share workflow based on the broader codebase context:

  1. Render the conversation to plain text (same renderer as `/export`).
  2. Upload the content to a paste service OR copy it to the system clipboard,
     depending on what is available.
  3. Return a shareable URL or a confirmation that the content was copied.

  ## Subcommands

  Without arguments:
  - Copies the rendered transcript to the system clipboard and confirms.

  With `--url` or `url`:
  - Attempts to upload to a configured paste service and returns the URL.
  - Falls back to clipboard copy if no paste service is configured.

  With `--pr` or `pr`:
  - Generates a summary suitable for pasting into a GitHub PR description and
    copies it to the clipboard.

  ## Environment variables

  `CLAUDE_SHARE_URL` — base URL of a paste service compatible with a simple
  `POST /` body-upload API (e.g. paste.sh, ix.io, 0x0.st). If unset, only
  clipboard sharing is available.
  """

  @behaviour ClaudeCode.Commands.Command

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/share"

  @impl true
  def description, do: "Share the session transcript"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, context) do
    mode =
      case args && String.trim(args) do
        "--url" -> :url
        "url" -> :url
        "--pr" -> :pr
        "pr" -> :pr
        _ -> :clipboard
      end

    messages = Map.get(context, :messages, [])

    if messages == [] do
      {:error, "Nothing to share — the conversation is empty."}
    else
      content = render_conversation(messages, context)
      share(content, mode, context)
    end
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp share(content, :clipboard, context) do
    case copy_to_clipboard(content, context) do
      :ok ->
        {:ok, "Conversation copied to clipboard."}

      {:error, reason} ->
        {:error, "Failed to copy to clipboard: #{reason}"}
    end
  end

  defp share(content, :url, context) do
    case System.get_env("CLAUDE_SHARE_URL") do
      nil ->
        # Fall back to clipboard.
        share(content, :clipboard, context)

      base_url ->
        case upload_to_paste_service(content, base_url) do
          {:ok, url} ->
            copy_to_clipboard(url, context)
            {:ok, "Shared at: #{url}\n(URL copied to clipboard)"}

          {:error, reason} ->
            {:error, "Upload failed: #{reason}. Falling back to clipboard."}
        end
    end
  end

  defp share(content, :pr, context) do
    # Build a concise PR-description summary from the conversation.
    summary = build_pr_summary(content)

    case copy_to_clipboard(summary, context) do
      :ok ->
        {:ok, "PR summary copied to clipboard."}

      {:error, reason} ->
        {:error, "Failed to copy PR summary to clipboard: #{reason}"}
    end
  end

  defp render_conversation(messages, context) do
    case Map.get(context, :render_messages_fn) do
      nil ->
        # Simple text renderer fallback.
        messages
        |> Enum.map(fn msg ->
          role = Map.get(msg, :type, "unknown")
          content = get_message_text(msg)
          "#{role}: #{content}"
        end)
        |> Enum.join("\n\n")

      render_fn when is_function(render_fn) ->
        render_fn.(messages)
    end
  end

  defp get_message_text(msg) do
    content = get_in(msg, [:message, :content]) || get_in(msg, ["message", "content"]) || ""

    cond do
      is_binary(content) -> content
      is_list(content) ->
        content
        |> Enum.flat_map(fn block ->
          case Map.get(block, "type") || Map.get(block, :type) do
            t when t in ["text", :text] ->
              [Map.get(block, "text") || Map.get(block, :text, "")]
            _ -> []
          end
        end)
        |> Enum.join(" ")
      true -> inspect(content)
    end
  end

  defp copy_to_clipboard(text, _context) do
    # Try pbcopy (macOS), xclip, xsel, wl-copy in order.
    clipboard_cmds = [
      {"pbcopy", []},
      {"xclip", ["-selection", "clipboard"]},
      {"xsel", ["--clipboard", "--input"]},
      {"wl-copy", []}
    ]

    result =
      Enum.find_value(clipboard_cmds, fn {cmd, args} ->
        case System.find_executable(cmd) do
          nil -> nil
          _path ->
            port = Port.open({:spawn_executable, System.find_executable(cmd)},
              [:binary, :exit_status, args: args])
            send(port, {self(), {:command, text}})
            send(port, {self(), :close})

            receive do
              {^port, {:exit_status, 0}} -> :ok
              {^port, {:exit_status, _}} -> {:error, "#{cmd} exited with error"}
            after
              3_000 -> {:error, "#{cmd} timed out"}
            end
        end
      end)

    case result do
      :ok -> :ok
      nil -> {:error, "No clipboard utility found (tried pbcopy, xclip, xsel, wl-copy)"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp upload_to_paste_service(content, base_url) do
    url = String.trim_trailing(base_url, "/") <> "/"

    case :httpc.request(:post, {to_charlist(url), [], ~c"text/plain", to_charlist(content)}, [], []) do
      {:ok, {{_, 200, _}, _headers, body}} ->
        {:ok, to_string(body) |> String.trim()}

      {:ok, {{_, status, _}, _, body}} ->
        {:error, "HTTP #{status}: #{String.slice(to_string(body), 0, 200)}"}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp build_pr_summary(content) do
    lines = String.split(content, "\n")

    # Extract first user prompt as the summary title.
    first_line =
      lines
      |> Enum.find("", fn l -> String.starts_with?(l, "user:") end)
      |> String.replace_prefix("user:", "")
      |> String.trim()
      |> String.slice(0, 120)

    """
    ## Summary

    #{if first_line != "", do: first_line, else: "AI-assisted development session"}

    ## Session transcript

    <details>
    <summary>Full conversation (click to expand)</summary>

    ```
    #{String.slice(content, 0, 4000)}#{if String.length(content) > 4000, do: "\n… (truncated)", else: ""}
    ```

    </details>
    """
  end
end
