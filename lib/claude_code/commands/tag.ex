defmodule ClaudeCode.Commands.Tag do
  @moduledoc """
  Tag command — toggles a searchable tag on the current session.

  Ported from:
    src/commands/tag/index.ts  (metadata — enabled only for ant user type)
    src/commands/tag/tag.tsx   (implementation)

  ## Behaviour

  `/tag <tag-name>`:
  - Sanitises the tag name: trims whitespace, strips null bytes and other
    invisible characters (mirrors `recursivelySanitizeUnicode`).
  - If the session already has the same tag:
    - Returns `{:confirm_remove, tag_name}` so the calling layer can show a
      confirmation dialog.
    - When the caller confirms removal (via `confirm_remove/2`), the tag is
      replaced with an empty string in the JSONL file.
  - Otherwise:
    - Appends a new `tag` entry to the JSONL file.
    - Returns `{:ok, "Tagged session with #<tag-name>"}`.

  `/tag` (no argument) or `/tag --help`:
  - Returns `{:ok, <help_text>}`.

  ## Confirming tag removal

  The calling layer should handle `{:confirm_remove, tag_name}` by asking the
  user and then calling:

      ClaudeCode.Commands.Tag.confirm_remove(context, confirmed?)

  ## Note on enabled state

  The TypeScript source restricts this command to `USER_TYPE === "ant"`. This
  port exposes the command unconditionally; the application layer may gate it
  using `Map.get(context, :user_type) == "ant"` if desired.
  """

  @behaviour ClaudeCode.Commands.Command

  alias ClaudeCode.Utils.SessionStorage

  @help_text """
  Usage: /tag <tag-name>

  Toggle a searchable tag on the current session.
  Run the same command again to remove the tag.
  Tags are displayed after the branch name in /resume and can be searched with /.

  Examples:
    /tag bugfix        # Add tag
    /tag bugfix        # Remove tag (toggle)
    /tag feature-auth
    /tag wip
  """

  @info_args ["--help", "-h", "help", "--info", "-i", "info"]

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/tag"

  @impl true
  def description, do: "Toggle a searchable tag on the current session"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, context) do
    arg = (args && String.trim(args)) || ""

    if arg == "" || arg in @info_args do
      {:ok, String.trim(@help_text)}
    else
      apply_tag(arg, context)
    end
  end

  @doc """
  Called by the host layer after prompting the user to confirm tag removal.

  `confirmed` — `true` if the user confirmed removal, `false` to keep the tag.
  """
  @spec confirm_remove(map(), boolean()) :: {:ok, String.t()} | {:error, String.t()}
  def confirm_remove(context, confirmed) do
    tag_name = Map.get(context, :pending_tag_removal)

    if is_nil(tag_name) do
      {:error, "No pending tag removal in context."}
    else
      session_id = Map.fetch!(context, :session_id)
      transcript_path = Map.fetch!(context, :transcript_path)

      if confirmed do
        case SessionStorage.save_tag(session_id, "", transcript_path) do
          :ok -> {:ok, "Removed tag ##{tag_name}"}
          {:error, reason} -> {:error, "Failed to remove tag: #{inspect(reason)}"}
        end
      else
        {:ok, "Kept tag ##{tag_name}"}
      end
    end
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp apply_tag(raw_tag, context) do
    session_id = Map.get(context, :session_id)

    unless session_id do
      {:error, "No active session to tag"}
    else
      # Sanitise: remove invisible/control characters, trim whitespace.
      normalized_tag =
        raw_tag
        |> String.replace(~r/[[:cntrl:]]/u, "")
        |> String.trim()

      if normalized_tag == "" do
        {:error, "Tag name cannot be empty"}
      else
        transcript_path = Map.fetch!(context, :transcript_path)
        current_tag = SessionStorage.get_current_session_tag(session_id)

        if current_tag == normalized_tag do
          # Same tag exists — caller must confirm removal.
          {:confirm_remove, normalized_tag}
        else
          case SessionStorage.save_tag(session_id, normalized_tag, transcript_path) do
            :ok -> {:ok, "Tagged session with ##{normalized_tag}"}
            {:error, reason} -> {:error, "Failed to save tag: #{inspect(reason)}"}
          end
        end
      end
    end
  end
end
