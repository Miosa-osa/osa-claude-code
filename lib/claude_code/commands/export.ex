defmodule ClaudeCode.Commands.Export do
  @moduledoc """
  Export command — exports the current conversation to a file or clipboard.

  Ported from:
    src/commands/export/index.ts  (metadata)
    src/commands/export/export.tsx (implementation)

  ## Behaviour

  With a filename argument (`/export my-session.txt`):
  - Renders the conversation to plain text.
  - Forces a `.txt` extension (strips any existing extension and appends
    `.txt`).
  - Writes the file to the current working directory.
  - Returns `{:ok, "Conversation exported to: /path/to/file.txt"}`.

  Without arguments (`/export`):
  - Generates a default filename:
    1. Uses the first user message (first line only, max 50 chars) to produce
       a slug: lower-cased, special chars removed, spaces replaced with
       hyphens, consecutive hyphens collapsed, leading/trailing hyphens
       stripped.
    2. Prefixes the slug with a timestamp: `YYYY-MM-DD-HHmmss`.
    3. If no first user message exists, falls back to
       `conversation-<timestamp>.txt`.
  - Returns `{:export_dialog, %{content, default_filename}}` so the calling
    layer can display a file-picker or confirmation dialog.

  ## Helpers (exported for testing)

  - `extract_first_prompt/1` — extracts the first line of the first user
    message from a message list, capped at 50 chars.
  - `sanitize_filename/1`  — slugifies a string for use as a filename.
  - `format_timestamp/1`   — formats a `DateTime` as `YYYY-MM-DD-HHmmss`.
  """

  @behaviour ClaudeCode.Commands.Command

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/export"

  @impl true
  def description, do: "Export the current conversation to a file or clipboard"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, context) do
    messages = Map.get(context, :messages, [])
    content = render_messages(messages, context)
    cwd = Map.get(context, :cwd, File.cwd!())

    case args && String.trim(args) do
      filename when is_binary(filename) and filename != "" ->
        write_to_file(filename, content, cwd)

      _ ->
        first_prompt = extract_first_prompt(messages)
        timestamp = format_timestamp(DateTime.utc_now())

        default_filename =
          if first_prompt != "" do
            slug = sanitize_filename(first_prompt)
            if slug != "", do: "#{timestamp}-#{slug}.txt", else: "conversation-#{timestamp}.txt"
          else
            "conversation-#{timestamp}.txt"
          end

        {:export_dialog, %{content: content, default_filename: default_filename}}
    end
  end

  # ── Public helpers ────────────────────────────────────────────────────────

  @doc """
  Extracts the first non-empty line of the first user message, capped at 50
  characters. Returns an empty string when no user message is found.
  """
  @spec extract_first_prompt([map()]) :: String.t()
  def extract_first_prompt(messages) do
    first_user =
      Enum.find(messages, fn msg ->
        Map.get(msg, :type) == :user || Map.get(msg, "type") == "user"
      end)

    content =
      get_in(first_user || %{}, [:message, :content]) ||
        get_in(first_user || %{}, ["message", "content"])

    raw =
      cond do
        is_binary(content) -> String.trim(content)
        is_list(content) ->
          case Enum.find(content, fn b ->
                 Map.get(b, "type") == "text" || Map.get(b, :type) == :text
               end) do
            nil -> ""
            block -> String.trim(Map.get(block, "text") || Map.get(block, :text, ""))
          end
        true -> ""
      end

    first_line = raw |> String.split("\n") |> List.first("") |> String.trim()

    if String.length(first_line) > 50 do
      String.slice(first_line, 0, 49) <> "…"
    else
      first_line
    end
  end

  @doc """
  Converts a string into a safe filename slug:
  - Lower-cased
  - Non-alphanumeric / non-space / non-hyphen characters removed
  - Spaces replaced with hyphens
  - Multiple consecutive hyphens collapsed to one
  - Leading and trailing hyphens stripped
  """
  @spec sanitize_filename(String.t()) :: String.t()
  def sanitize_filename(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9\s-]/, "")
    |> String.replace(~r/\s+/, "-")
    |> String.replace(~r/-+/, "-")
    |> String.replace(~r/^-|-$/, "")
  end

  @doc """
  Formats a `DateTime` as `YYYY-MM-DD-HHmmss` (matches the TypeScript
  `formatTimestamp` helper).
  """
  @spec format_timestamp(DateTime.t()) :: String.t()
  def format_timestamp(%DateTime{} = dt) do
    year = dt.year |> Integer.to_string() |> String.pad_leading(4, "0")
    month = dt.month |> Integer.to_string() |> String.pad_leading(2, "0")
    day = dt.day |> Integer.to_string() |> String.pad_leading(2, "0")
    hour = dt.hour |> Integer.to_string() |> String.pad_leading(2, "0")
    minute = dt.minute |> Integer.to_string() |> String.pad_leading(2, "0")
    second = dt.second |> Integer.to_string() |> String.pad_leading(2, "0")

    "#{year}-#{month}-#{day}-#{hour}#{minute}#{second}"
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp render_messages(messages, context) do
    case Map.get(context, :render_messages_fn) do
      nil ->
        messages
        |> Enum.map(fn msg ->
          role = Map.get(msg, :type) || Map.get(msg, "type") || "unknown"
          content_text = get_message_text(msg)
          "#{role}: #{content_text}"
        end)
        |> Enum.join("\n\n")

      render_fn when is_function(render_fn) ->
        render_fn.(messages)
    end
  end

  defp get_message_text(msg) do
    content =
      get_in(msg, [:message, :content]) || get_in(msg, ["message", "content"]) || ""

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

  defp write_to_file(filename, content, cwd) do
    # Force .txt extension.
    final_filename =
      if String.ends_with?(filename, ".txt") do
        filename
      else
        Regex.replace(~r/\.[^.]+$/, filename, "") <> ".txt"
      end

    filepath = Path.join(cwd, final_filename)

    case File.write(filepath, content) do
      :ok ->
        {:ok, "Conversation exported to: #{filepath}"}

      {:error, reason} ->
        {:error, "Failed to export conversation: #{:file.format_error(reason)}"}
    end
  end
end
