defmodule ClaudeCode.Utils.Settings.Validation do
  @moduledoc """
  Runtime validation for Claude Code settings.

  Mirrors `validation.ts` — translates schema-level errors into human-readable
  `ValidationError` maps, and provides helpers for filtering bad permission
  rules before full schema parsing.

  Unlike the TypeScript implementation (which uses Zod), Elixir validation is
  implemented as explicit pattern-matching over the decoded JSON map.  The goal
  is functional equivalence: the same inputs produce the same diagnostic
  messages.
  """

  alias ClaudeCode.Utils.Settings.PermissionValidation
  alias ClaudeCode.Utils.Settings.ValidationTips

  @type validation_error :: %{
          file: String.t() | nil,
          path: String.t(),
          message: String.t(),
          expected: String.t() | nil,
          invalid_value: term() | nil,
          suggestion: String.t() | nil,
          doc_link: String.t() | nil
        }

  @type settings_with_errors :: %{settings: map(), errors: [validation_error()]}

  # ---------------------------------------------------------------------------
  # Top-level settings validation
  # ---------------------------------------------------------------------------

  @doc """
  Validate a decoded settings map.

  Returns `{:ok, cleaned_settings}` when the map is structurally valid, or
  `{:error, errors}` when hard failures prevent safe use of the settings.

  Soft warnings (e.g. unrecognised keys, non-fatal value issues) are not
  surfaced here — they are handled by `filter_invalid_permission_rules/2` and
  the per-field checkers called by `parse_settings_file/1`.
  """
  @spec validate_settings(map()) :: {:ok, map()} | {:error, [validation_error()]}
  def validate_settings(data) when is_map(data) do
    errors = validate_fields(data, "")

    if Enum.any?(errors, &fatal?/1) do
      {:error, errors}
    else
      {:ok, data}
    end
  end

  def validate_settings(nil) do
    error = build_error("", "Invalid or malformed JSON", nil, nil, nil)
    {:error, [error]}
  end

  def validate_settings(_other) do
    error = build_error("", "Expected object at root", nil, nil, nil)
    {:error, [error]}
  end

  # ---------------------------------------------------------------------------
  # Field-level validation
  # ---------------------------------------------------------------------------

  defp fatal?(%{message: "Invalid or malformed JSON"}), do: true
  defp fatal?(_), do: false

  defp validate_fields(data, _prefix) do
    []
    |> validate_env(data)
    |> validate_cleanup_period_days(data)
    |> validate_permissions(data)
    |> validate_boolean_fields(data)
  end

  defp validate_env(errors, %{"env" => env}) when not is_map(env) do
    e = build_error("env", "Expected object, but received #{type_of(env)}", "object", env, nil)
    [e | errors]
  end

  defp validate_env(errors, %{"env" => env}) when is_map(env) do
    non_string_keys =
      env
      |> Enum.filter(fn {_k, v} -> not is_binary(v) and not is_number(v) end)
      |> Enum.map(fn {k, v} ->
        ctx = %{path: "env.#{k}", code: "invalid_type", expected: "string", received: type_of(v), enum_values: nil, message: nil, value: v}
        tip = ValidationTips.get_validation_tip(ctx)
        build_error("env.#{k}", "Expected string, but received #{type_of(v)}", "string", v, tip)
      end)

    non_string_keys ++ errors
  end

  defp validate_env(errors, _), do: errors

  defp validate_cleanup_period_days(errors, %{"cleanupPeriodDays" => days})
       when is_number(days) and days < 0 do
    ctx = %{path: "cleanupPeriodDays", code: "too_small", expected: "0", received: days, enum_values: nil, message: nil, value: days}
    tip = ValidationTips.get_validation_tip(ctx)
    e = build_error("cleanupPeriodDays", "Number must be greater than or equal to 0", "0", days, tip)
    [e | errors]
  end

  defp validate_cleanup_period_days(errors, %{"cleanupPeriodDays" => days})
       when not is_number(days) do
    e = build_error("cleanupPeriodDays", "Expected number, but received #{type_of(days)}", "number", days, nil)
    [e | errors]
  end

  defp validate_cleanup_period_days(errors, _), do: errors

  defp validate_permissions(errors, %{"permissions" => perms}) when not is_map(perms) do
    e = build_error("permissions", "Expected object, but received #{type_of(perms)}", "object", perms, nil)
    [e | errors]
  end

  defp validate_permissions(errors, %{"permissions" => perms}) when is_map(perms) do
    for key <- ["allow", "deny", "ask"],
        Map.has_key?(perms, key),
        not is_list(perms[key]) do
      ctx = %{path: "permissions.#{key}", code: "invalid_type", expected: "array", received: type_of(perms[key]), enum_values: nil, message: nil, value: perms[key]}
      tip = ValidationTips.get_validation_tip(ctx)
      build_error("permissions.#{key}", "Expected array, but received #{type_of(perms[key])}", "array", perms[key], tip)
    end
    |> Kernel.++(errors)
  end

  defp validate_permissions(errors, _), do: errors

  @boolean_fields ~w[includeCoAuthoredBy includeGitInstructions disableAllHooks
                      allowManagedHooksOnly allowManagedPermissionRulesOnly
                      allowManagedMcpServersOnly enableAllProjectMcpServers
                      skipWebFetchPreflight]

  defp validate_boolean_fields(errors, data) do
    Enum.reduce(@boolean_fields, errors, fn field, acc ->
      case Map.get(data, field) do
        nil -> acc
        v when is_boolean(v) -> acc
        v ->
          ctx = %{path: field, code: "invalid_type", expected: "boolean", received: type_of(v), enum_values: nil, message: nil, value: v}
          tip = ValidationTips.get_validation_tip(ctx)
          [build_error(field, "Expected boolean, but received #{type_of(v)}", "boolean", v, tip) | acc]
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Permission rule filtering
  # ---------------------------------------------------------------------------

  @doc """
  Remove invalid permission rules from a raw decoded data map *before* full
  schema validation so one bad rule doesn't reject the entire file.

  Returns a list of `ValidationError` maps for each rule that was removed.

  **Mutates** the `data` map's `permissions.allow/deny/ask` arrays in place
  (replaces with filtered lists).
  """
  @spec filter_invalid_permission_rules(map(), String.t()) :: {map(), [validation_error()]}
  def filter_invalid_permission_rules(data, file_path)
      when is_map(data) do
    perms = get_in(data, ["permissions"])

    if is_map(perms) do
      {updated_perms, warnings} =
        Enum.reduce(["allow", "deny", "ask"], {perms, []}, fn key, {p, warns} ->
          case Map.get(p, key) do
            rules when is_list(rules) ->
              {good, bad} = filter_rules(rules, key, file_path)
              {Map.put(p, key, good), bad ++ warns}

            _ ->
              {p, warns}
          end
        end)

      updated_data = Map.put(data, "permissions", updated_perms)
      {updated_data, warnings}
    else
      {data, []}
    end
  end

  def filter_invalid_permission_rules(data, _), do: {data, []}

  defp filter_rules(rules, key, file_path) do
    Enum.reduce(rules, {[], []}, fn rule, {good, bad} ->
      cond do
        not is_binary(rule) ->
          warn =
            %{
              file: file_path,
              path: "permissions.#{key}",
              message: "Non-string value in #{key} array was removed",
              expected: nil,
              invalid_value: rule,
              suggestion: nil,
              doc_link: nil
            }

          {good, [warn | bad]}

        true ->
          result = PermissionValidation.validate_permission_rule(rule)

          if result.valid do
            {[rule | good], bad}
          else
            msg =
              "Invalid permission rule #{inspect(rule)} was skipped"
              |> maybe_append(result.error)
              |> maybe_append(result.suggestion)

            warn = %{
              file: file_path,
              path: "permissions.#{key}",
              message: msg,
              expected: nil,
              invalid_value: rule,
              suggestion: nil,
              doc_link: nil
            }

            {good, [warn | bad]}
          end
      end
    end)
    |> then(fn {good, bad} -> {Enum.reverse(good), Enum.reverse(bad)} end)
  end

  defp maybe_append(str, nil), do: str
  defp maybe_append(str, suffix), do: str <> ": " <> suffix

  # ---------------------------------------------------------------------------
  # Settings file content validation (for edit-tool guard)
  # ---------------------------------------------------------------------------

  @doc """
  Validate the JSON text of a settings file.

  Returns `{:ok}` when valid, or `{:error, %{error: message, full_schema: schema_json}}`.
  """
  @spec validate_settings_file_content(String.t()) ::
          {:ok} | {:error, %{error: String.t(), full_schema: String.t()}}
  def validate_settings_file_content(content) when is_binary(content) do
    case Jason.decode(content) do
      {:error, reason} ->
        {:error,
         %{
           error: "Invalid JSON: #{Exception.message(reason)}",
           full_schema: generate_settings_json_schema()
         }}

      {:ok, data} ->
        case validate_settings(data) do
          {:ok, _} ->
            {:ok}

          {:error, errors} ->
            lines =
              Enum.map(errors, fn e -> "- #{e.path}: #{e.message}" end)
              |> Enum.join("\n")

            {:error,
             %{
               error: "Settings validation failed:\n#{lines}",
               full_schema: generate_settings_json_schema()
             }}
        end
    end
  end

  @doc """
  Generate a JSON Schema string for the settings file (simplified).
  """
  @spec generate_settings_json_schema() :: String.t()
  def generate_settings_json_schema do
    # Simplified schema — full Zod-to-JSON-Schema conversion would be done at
    # build time in production; this provides a best-effort runtime schema.
    Jason.encode!(
      %{
        "$schema" => "http://json-schema.org/draft-07/schema#",
        "title" => "Claude Code Settings",
        "type" => "object",
        "additionalProperties" => true
      },
      pretty: true
    )
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp build_error(path, message, expected, invalid_value, tip) do
    %{
      file: nil,
      path: path,
      message: message,
      expected: expected,
      invalid_value: invalid_value,
      suggestion: tip && tip.suggestion,
      doc_link: tip && tip.doc_link
    }
  end

  defp type_of(nil), do: "null"
  defp type_of(v) when is_binary(v), do: "string"
  defp type_of(v) when is_boolean(v), do: "boolean"
  defp type_of(v) when is_number(v), do: "number"
  defp type_of(v) when is_list(v), do: "array"
  defp type_of(v) when is_map(v), do: "object"
  defp type_of(_), do: "unknown"
end
