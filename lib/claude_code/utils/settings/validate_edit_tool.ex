defmodule ClaudeCode.Utils.Settings.ValidateEditTool do
  @moduledoc """
  Validates settings file edits to ensure the result conforms to the settings
  schema.

  Mirrors `validateEditTool.ts`.

  Used by the file-edit tool to prevent accidentally writing invalid settings.
  The guard is opt-in — it only fires when `file_path` is a known Claude Code
  settings file path.
  """

  alias ClaudeCode.Utils.Settings.Validation

  @doc """
  Validate a proposed edit to a settings file.

  * If `file_path` is not a Claude Code settings file, returns `nil` (no guard).
  * If the **current** content is already invalid, returns `nil` (allow the edit
    — it cannot make things worse).
  * If the current content is valid but the **updated** content would be invalid,
    returns an error map.

  `get_updated_content` is a zero-arity function that produces the post-edit
  content.  It is called lazily — only when the pre-edit content is valid.

  Returns:
  * `nil`                     — no validation failure (edit is allowed)
  * `{:error, message}`       — edit would produce invalid settings
  """
  @spec validate_input_for_settings_file_edit(
          String.t(),
          String.t(),
          (-> String.t())
        ) :: nil | {:error, String.t()}
  def validate_input_for_settings_file_edit(file_path, original_content, get_updated_content)
      when is_binary(file_path) and is_binary(original_content) and
             is_function(get_updated_content, 0) do
    if is_claude_settings_path?(file_path) do
      case Validation.validate_settings_file_content(original_content) do
        {:error, _} ->
          # Current file is already invalid → allow the edit
          nil

        {:ok} ->
          # Current file is valid → ensure the update keeps it valid
          updated = get_updated_content.()

          case Validation.validate_settings_file_content(updated) do
            {:ok} ->
              nil

            {:error, %{error: msg, full_schema: schema}} ->
              full_msg =
                "Claude Code settings.json validation failed after edit:\n" <>
                  msg <>
                  "\n\nFull schema:\n" <>
                  schema <>
                  "\nIMPORTANT: Do not update the env unless explicitly instructed to do so."

              {:error, full_msg}
          end
      end
    else
      nil
    end
  end

  # ---------------------------------------------------------------------------
  # Path detection
  # ---------------------------------------------------------------------------

  @doc "Returns true if `path` is a recognised Claude Code settings file."
  @spec is_claude_settings_path?(String.t()) :: boolean()
  def is_claude_settings_path?(path) when is_binary(path) do
    basename = Path.basename(path)

    basename in [
      "settings.json",
      "settings.local.json",
      "cowork_settings.json",
      "managed-settings.json"
    ] or (String.starts_with?(path, ".claude") and String.ends_with?(path, ".json"))
  end
end
