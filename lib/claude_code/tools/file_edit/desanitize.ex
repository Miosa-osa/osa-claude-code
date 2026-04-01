defmodule ClaudeCode.Tools.FileEdit.Desanitize do
  @moduledoc """
  De-sanitisation of strings emitted by Claude in edit responses.

  Ported from: src/tools/FileEditTool/utils.ts
  """

  @desanitizations [
    {"<fnr>", "<function_results>"},
    {"<n>", "<name>"},
    {"</n>", "</name>"},
    {"<o>", "<output>"},
    {"</o>", "</output>"},
    {"<e>", "<error>"},
    {"</e>", "</error>"},
    {"<s>", "<system>"},
    {"</s>", "</system>"},
    {"<r>", "<result>"},
    {"</r>", "</result>"},
    {"< META_START >", "<META_START>"},
    {"< META_END >", "<META_END>"},
    {"< EOT >", "<EOT>"},
    {"< META >", "<META>"},
    {"< SOS >", "<SOS>"},
    {"\n\nH:", "\n\nHuman:"},
    {"\n\nA:", "\n\nAssistant:"}
  ]

  @doc """
  Attempt to de-sanitise old_string; if the result differs and is found
  in file_content, return {desanitised_old, desanitised_new, replacements}.
  Otherwise return :no_match.
  """
  @spec maybe_desanitize(String.t(), String.t(), String.t()) ::
          {:ok, String.t(), String.t()} | :no_match
  def maybe_desanitize(old_string, new_string, file_content) do
    {desanitized, replacements} = desanitize_match_string(old_string)

    if desanitized != old_string and String.contains?(file_content, desanitized) do
      desanitized_new =
        Enum.reduce(replacements, new_string, fn {from, to}, acc ->
          String.replace(acc, from, to)
        end)

      {:ok, desanitized, desanitized_new}
    else
      :no_match
    end
  end

  @doc """
  Apply all de-sanitisation replacements to the given string.
  Returns {result_string, list_of_applied_replacements}.
  """
  @spec desanitize_match_string(String.t()) :: {String.t(), [{String.t(), String.t()}]}
  def desanitize_match_string(input) do
    Enum.reduce(@desanitizations, {input, []}, fn {sanitised, original}, {str, applied} ->
      if String.contains?(str, sanitised) do
        {String.replace(str, sanitised, original), [{sanitised, original} | applied]}
      else
        {str, applied}
      end
    end)
  end
end
