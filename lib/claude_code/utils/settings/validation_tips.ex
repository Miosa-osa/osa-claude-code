defmodule ClaudeCode.Utils.Settings.ValidationTips do
  @moduledoc """
  Contextual tips and documentation links shown alongside validation errors.

  Mirrors `validationTips.ts`.  Tips are matched against a `TipContext` that
  describes the failing field path, error code, expected/received types, and
  enum values.
  """

  @documentation_base "https://code.claude.com/docs/en"

  @type tip_context :: %{
          path: String.t(),
          code: String.t(),
          expected: String.t() | nil,
          received: term() | nil,
          enum_values: [String.t()] | nil,
          message: String.t() | nil,
          value: term() | nil
        }

  @type validation_tip :: %{
          suggestion: String.t() | nil,
          doc_link: String.t() | nil
        }

  @doc "Return a contextual tip for the given validation error context, or `nil`."
  @spec get_validation_tip(tip_context()) :: validation_tip() | nil
  def get_validation_tip(ctx) do
    case find_tip(ctx) do
      nil ->
        nil

      tip ->
        tip = maybe_add_enum_suggestion(tip, ctx)
        maybe_add_path_doc_link(tip, ctx)
    end
  end

  # ---------------------------------------------------------------------------
  # Tip matcher table
  # ---------------------------------------------------------------------------

  defp find_tip(%{path: "permissions.defaultMode", code: "invalid_value"}) do
    %{
      suggestion:
        ~s|Valid modes: "acceptEdits" (ask before file changes), "plan" (analysis only), "bypassPermissions" (auto-accept all), or "default" (standard behavior)|,
      doc_link: "#{@documentation_base}/iam#permission-modes"
    }
  end

  defp find_tip(%{path: "apiKeyHelper", code: "invalid_type"}) do
    %{
      suggestion:
        "Provide a shell command that outputs your API key to stdout. The script should output only the API key. Example: \"/bin/generate_temp_api_key.sh\"",
      doc_link: nil
    }
  end

  defp find_tip(%{path: "cleanupPeriodDays", code: "too_small", expected: "0"}) do
    %{
      suggestion:
        "Must be 0 or greater. Set a positive number for days to retain transcripts (default is 30). Setting 0 disables session persistence entirely: no transcripts are written and existing transcripts are deleted at startup.",
      doc_link: nil
    }
  end

  defp find_tip(%{code: "invalid_type"} = ctx) when is_binary(ctx.path) do
    cond do
      String.starts_with?(ctx.path, "env.") ->
        %{
          suggestion:
            "Environment variables must be strings. Wrap numbers and booleans in quotes. Example: \"DEBUG\": \"true\", \"PORT\": \"3000\"",
          doc_link: "#{@documentation_base}/settings#environment-variables"
        }

      ctx.path in ["permissions.allow", "permissions.deny"] and ctx.expected == "array" ->
        %{
          suggestion:
            ~s|Permission rules must be in an array. Format: ["Tool(specifier)"]. Examples: ["Bash(npm run build)", "Edit(docs/**)", "Read(~/.zshrc)"]. Use * for wildcards.|,
          doc_link: nil
        }

      String.contains?(ctx.path, "hooks") ->
        %{
          suggestion:
            "Hooks use a matcher + hooks array. The matcher is a string: a tool name (\"Bash\"), pipe-separated list (\"Edit|Write\"), or empty to match all. Example: {\"PostToolUse\": [{\"matcher\": \"Edit|Write\", \"hooks\": [{\"type\": \"command\", \"command\": \"echo Done\"}]}]}",
          doc_link: nil
        }

      ctx.expected == "boolean" ->
        %{
          suggestion:
            ~s|Use true or false without quotes. Example: "includeCoAuthoredBy": true|,
          doc_link: nil
        }

      ctx.expected == "object" and ctx.received == "null" and ctx.path == "" ->
        %{
          suggestion:
            "Check for missing commas, unmatched brackets, or trailing commas. Use a JSON validator to identify the exact syntax error.",
          doc_link: nil
        }

      ctx.path == "permissions.additionalDirectories" ->
        %{
          suggestion:
            "Must be an array of directory paths. Example: [\"~/projects\", \"/tmp/workspace\"]. You can also use --add-dir flag or /add-dir command",
          doc_link: "#{@documentation_base}/iam#working-directories"
        }

      true ->
        nil
    end
  end

  defp find_tip(%{code: "unrecognized_keys"}) do
    %{
      suggestion: "Check for typos or refer to the documentation for valid fields",
      doc_link: "#{@documentation_base}/settings"
    }
  end

  defp find_tip(%{code: "invalid_value", enum_values: ev}) when is_list(ev) do
    %{suggestion: nil, doc_link: nil}
  end

  defp find_tip(_), do: nil

  # ---------------------------------------------------------------------------
  # Post-processing helpers
  # ---------------------------------------------------------------------------

  defp maybe_add_enum_suggestion(%{suggestion: nil} = tip, %{code: "invalid_value", enum_values: ev})
       when is_list(ev) do
    values = ev |> Enum.map(&~s|"#{&1}"|) |> Enum.join(", ")
    %{tip | suggestion: "Valid values: #{values}"}
  end

  defp maybe_add_enum_suggestion(tip, _), do: tip

  @path_doc_links %{
    "permissions" => "/iam#configuring-permissions",
    "env" => "/settings#environment-variables",
    "hooks" => "/hooks"
  }

  defp maybe_add_path_doc_link(%{doc_link: nil} = tip, %{path: path}) when is_binary(path) do
    prefix = path |> String.split(".") |> hd()

    case Map.get(@path_doc_links, prefix) do
      nil -> tip
      suffix -> %{tip | doc_link: @documentation_base <> suffix}
    end
  end

  defp maybe_add_path_doc_link(tip, _), do: tip
end
