defmodule ClaudeCode.Tools.SyntheticOutput do
  @moduledoc """
  Inject structured (JSON) output into the tool result stream.

  Ported from: src/tools/SyntheticOutputTool/SyntheticOutputTool.ts

  The SyntheticOutputTool is used in non-interactive (SDK/CLI) sessions to
  coerce the model's final response into a structured JSON object that conforms
  to a caller-supplied JSON Schema.  It is never shown to end-users — its sole
  purpose is to let workflow scripts receive typed output from agent runs.

  Key behaviours:
  - Only active in non-interactive sessions (`is_non_interactive_session: true`
    in the tool-use context options, or `CLAUDE_NON_INTERACTIVE=1` env var).
  - The tool name is `"StructuredOutput"` (matches the TypeScript source).
  - Input accepts any JSON object; validation against the caller-supplied schema
    is performed at execution time.
  - When created via `create_with_schema/1`, the input is validated against the
    provided JSON Schema before the tool result is emitted.  Invalid input
    produces an error message describing which fields failed.
  - The schema is accepted as a plain map (JSON Schema object).  Only `"object"`
    top-level types are useful since the tool always receives a JSON object.
  - The tool is always allowed (no permission prompt) — it only returns data,
    it never executes external operations.
  - `create_with_schema/1` returns `{:ok, module}` on success or
    `{:error, reason}` when the schema itself is invalid.

  ## Usage

      # Non-schema variant (passes through any object)
      ClaudeCode.Tools.SyntheticOutput.execute(%{"field" => "value"}, context)

      # Schema-validated variant (built at session start)
      {:ok, tool_mod} = ClaudeCode.Tools.SyntheticOutput.create_with_schema(%{
        "type" => "object",
        "properties" => %{
          "summary" => %{"type" => "string"},
          "score" => %{"type" => "number"}
        },
        "required" => ["summary", "score"]
      })

      # The returned module implements ClaudeCode.Tool and can be injected into
      # the tool registry alongside built-in tools.
      tool_mod.execute(%{"summary" => "ok", "score" => 0.9}, context)

  ## Schema validation

  Schema validation is implemented with a lightweight JSON Schema evaluator
  that covers the subset of JSON Schema Draft-07 features commonly used in
  workflow output schemas:

  - `type` (string, number, integer, boolean, object, array, null)
  - `properties` + `required`
  - `items` for arrays
  - `enum`
  - `minimum`, `maximum`, `minLength`, `maxLength`, `minItems`, `maxItems`
  - `additionalProperties: false`
  - `$ref` (intra-document only via `$defs`/`definitions`)
  """

  use ClaudeCode.Tool

  # ── Constants ─────────────────────────────────────────────────────────────────

  @tool_name "StructuredOutput"

  # ── Behaviour callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: @tool_name

  @impl ClaudeCode.Tool
  def description do
    """
    Return structured output in the requested format.

    Use this tool to return your final response in the requested structured format. \
    You MUST call this tool exactly once at the end of your response to provide the \
    structured output.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    # Passthrough schema — accepts any object since the actual schema is
    # provided by the caller and enforced at execute time.
    %{
      "type" => "object",
      "additionalProperties" => true
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(params, _context) when is_map(params), do: :ok

  def validate_input(_params, _context) do
    {:error, "input must be a JSON object", 1}
  end

  @impl ClaudeCode.Tool
  def check_permissions(input, _context) do
    {:allow, input}
  end

  @impl ClaudeCode.Tool
  def execute(_input, _context) do
    {:ok, ClaudeCode.Tool.ok_result("Structured output provided successfully")}
  end

  @impl ClaudeCode.Tool
  def enabled? do
    is_non_interactive?()
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "return the final response as structured JSON"

  # ── Schema-validated variant ──────────────────────────────────────────────────

  @doc """
  Create a schema-validated variant of `SyntheticOutputTool`.

  Returns `{:ok, module}` where the module is a dynamically-defined module that
  inherits all defaults from `ClaudeCode.Tools.SyntheticOutput` but overrides
  `execute/2` to validate the input against `json_schema` before returning.

  Returns `{:error, reason}` when `json_schema` is not a valid JSON Schema
  object.

  The returned module name is deterministic based on a hash of the schema so
  identical schemas reuse the same module (avoids atom table growth in long-
  running worker pools).
  """
  @spec create_with_schema(map()) :: {:ok, module()} | {:error, String.t()}
  def create_with_schema(json_schema) when is_map(json_schema) do
    case validate_schema_definition(json_schema) do
      :ok ->
        mod = module_for_schema(json_schema)

        unless Code.ensure_loaded?(mod) do
          define_schema_module(mod, json_schema)
        end

        {:ok, mod}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def create_with_schema(_) do
    {:error, "json_schema must be a map"}
  end

  # ── Public helpers ────────────────────────────────────────────────────────────

  @doc """
  Return `true` when the tool should be active for a given context.

  Mirrors `isSyntheticOutputToolEnabled()` from the TypeScript source.
  """
  @spec enabled_for_context?(ClaudeCode.Tool.tool_use_context()) :: boolean()
  def enabled_for_context?(context) do
    get_in(context, [:options, :is_non_interactive_session]) == true
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp is_non_interactive? do
    System.get_env("CLAUDE_NON_INTERACTIVE") in ["1", "true"]
  end

  # Build a deterministic module atom from the schema hash.
  defp module_for_schema(schema) do
    hash =
      schema
      |> Jason.encode!()
      |> then(&:crypto.hash(:md5, &1))
      |> Base.encode16(case: :lower)
      |> String.slice(0, 12)

    Module.concat([ClaudeCode.Tools.SyntheticOutput, :"Schema_#{hash}"])
  end

  # Dynamically define a module that wraps the base SyntheticOutput tool and
  # adds schema validation in execute/2.
  defp define_schema_module(mod, json_schema) do
    Module.create(
      mod,
      quote do
        use ClaudeCode.Tool

        @schema unquote(Macro.escape(json_schema))

        @impl ClaudeCode.Tool
        def name, do: unquote(@tool_name)

        @impl ClaudeCode.Tool
        def description, do: ClaudeCode.Tools.SyntheticOutput.description()

        @impl ClaudeCode.Tool
        def input_schema, do: @schema

        @impl ClaudeCode.Tool
        def validate_input(params, _context) when is_map(params), do: :ok
        def validate_input(_, _), do: {:error, "input must be a JSON object", 1}

        @impl ClaudeCode.Tool
        def check_permissions(input, _context), do: {:allow, input}

        @impl ClaudeCode.Tool
        def execute(input, _context) do
          case ClaudeCode.Tools.SyntheticOutput.validate_against_schema(input, @schema) do
            :ok ->
              {:ok, ClaudeCode.Tool.ok_result("Structured output provided successfully")}

            {:error, errors} ->
              {:error,
               "Output does not match required schema: #{Enum.join(errors, ", ")}"}
          end
        end

        @impl ClaudeCode.Tool
        def read_only?(_), do: true

        @impl ClaudeCode.Tool
        def concurrency_safe?(_), do: true

        @impl ClaudeCode.Tool
        def enabled?, do: true
      end,
      Macro.Env.location(__ENV__)
    )
  end

  # ── Schema definition validation ─────────────────────────────────────────────

  # Performs a shallow sanity check on the schema definition itself (is it a
  # plausible JSON Schema object?).  Full recursive validation is left to
  # `validate_against_schema/2` at call time.
  defp validate_schema_definition(schema) do
    cond do
      not is_map(schema) ->
        {:error, "schema must be a JSON object"}

      Map.get(schema, "type") not in [nil, "object", "array", "string", "number", "integer",
                                       "boolean"] ->
        {:error, "unsupported root schema type: #{Map.get(schema, "type")}"}

      true ->
        :ok
    end
  end

  # ── JSON Schema validator (subset) ───────────────────────────────────────────

  @doc false
  # Validate `data` against `schema`.  Returns `:ok` or `{:error, [error_msg]}`.
  # Public so the dynamically-defined schema modules can call it.
  @spec validate_against_schema(term(), map()) :: :ok | {:error, [String.t()]}
  def validate_against_schema(data, schema, path \\ "root") do
    errors = check_schema(data, schema, path, schema)

    if errors == [] do
      :ok
    else
      {:error, errors}
    end
  end

  defp check_schema(data, schema, path, root_schema) do
    []
    |> check_type(data, schema, path)
    |> check_enum(data, schema, path)
    |> check_object(data, schema, path, root_schema)
    |> check_array(data, schema, path, root_schema)
    |> check_string(data, schema, path)
    |> check_number(data, schema, path)
    |> check_ref(data, schema, path, root_schema)
  end

  defp check_type(errors, data, %{"type" => type}, path) do
    if matches_type?(data, type) do
      errors
    else
      errors ++ ["#{path}: expected #{type}, got #{json_type(data)}"]
    end
  end

  defp check_type(errors, _data, _schema, _path), do: errors

  defp matches_type?(v, "string"), do: is_binary(v)
  defp matches_type?(v, "number"), do: is_number(v)
  defp matches_type?(v, "integer"), do: is_integer(v)
  defp matches_type?(v, "boolean"), do: is_boolean(v)
  defp matches_type?(v, "null"), do: is_nil(v)
  defp matches_type?(v, "object"), do: is_map(v)
  defp matches_type?(v, "array"), do: is_list(v)
  defp matches_type?(_, _), do: true

  defp json_type(v) when is_binary(v), do: "string"
  defp json_type(v) when is_integer(v), do: "integer"
  defp json_type(v) when is_float(v), do: "number"
  defp json_type(v) when is_boolean(v), do: "boolean"
  defp json_type(nil), do: "null"
  defp json_type(v) when is_map(v), do: "object"
  defp json_type(v) when is_list(v), do: "array"
  defp json_type(_), do: "unknown"

  defp check_enum(errors, data, %{"enum" => allowed}, path) do
    if data in allowed do
      errors
    else
      errors ++ ["#{path}: value not in enum"]
    end
  end

  defp check_enum(errors, _data, _schema, _path), do: errors

  defp check_object(errors, data, schema, path, root_schema) when is_map(data) do
    props = Map.get(schema, "properties", %{})
    required = Map.get(schema, "required", [])
    additional_props = Map.get(schema, "additionalProperties", true)

    required_errors =
      Enum.flat_map(required, fn key ->
        if Map.has_key?(data, key) do
          []
        else
          ["#{path}: missing required property '#{key}'"]
        end
      end)

    property_errors =
      Enum.flat_map(props, fn {key, prop_schema} ->
        case Map.get(data, key) do
          nil ->
            []

          value ->
            check_schema(value, prop_schema, "#{path}/#{key}", root_schema)
        end
      end)

    additional_errors =
      if additional_props == false do
        known_keys = Map.keys(props)

        data
        |> Map.keys()
        |> Enum.flat_map(fn key ->
          if key in known_keys do
            []
          else
            ["#{path}: additional property '#{key}' not allowed"]
          end
        end)
      else
        []
      end

    errors ++ required_errors ++ property_errors ++ additional_errors
  end

  defp check_object(errors, _data, _schema, _path, _root), do: errors

  defp check_array(errors, data, schema, path, root_schema) when is_list(data) do
    item_schema = Map.get(schema, "items")
    min_items = Map.get(schema, "minItems")
    max_items = Map.get(schema, "maxItems")

    len_errors =
      cond do
        min_items != nil and length(data) < min_items ->
          ["#{path}: array length #{length(data)} < minItems #{min_items}"]

        max_items != nil and length(data) > max_items ->
          ["#{path}: array length #{length(data)} > maxItems #{max_items}"]

        true ->
          []
      end

    item_errors =
      if item_schema do
        data
        |> Enum.with_index()
        |> Enum.flat_map(fn {item, idx} ->
          check_schema(item, item_schema, "#{path}[#{idx}]", root_schema)
        end)
      else
        []
      end

    errors ++ len_errors ++ item_errors
  end

  defp check_array(errors, _data, _schema, _path, _root), do: errors

  defp check_string(errors, data, schema, path) when is_binary(data) do
    min_len = Map.get(schema, "minLength")
    max_len = Map.get(schema, "maxLength")
    len = String.length(data)

    cond do
      min_len != nil and len < min_len ->
        errors ++ ["#{path}: string length #{len} < minLength #{min_len}"]

      max_len != nil and len > max_len ->
        errors ++ ["#{path}: string length #{len} > maxLength #{max_len}"]

      true ->
        errors
    end
  end

  defp check_string(errors, _data, _schema, _path), do: errors

  defp check_number(errors, data, schema, path) when is_number(data) do
    minimum = Map.get(schema, "minimum")
    maximum = Map.get(schema, "maximum")

    cond do
      minimum != nil and data < minimum ->
        errors ++ ["#{path}: value #{data} < minimum #{minimum}"]

      maximum != nil and data > maximum ->
        errors ++ ["#{path}: value #{data} > maximum #{maximum}"]

      true ->
        errors
    end
  end

  defp check_number(errors, _data, _schema, _path), do: errors

  defp check_ref(errors, data, %{"$ref" => ref}, path, root_schema) do
    case resolve_ref(ref, root_schema) do
      {:ok, ref_schema} ->
        errors ++ check_schema(data, ref_schema, path, root_schema)

      :error ->
        errors ++ ["#{path}: unresolvable $ref: #{ref}"]
    end
  end

  defp check_ref(errors, _data, _schema, _path, _root), do: errors

  defp resolve_ref("#/definitions/" <> key, root_schema) do
    case get_in(root_schema, ["definitions", key]) do
      nil -> :error
      schema -> {:ok, schema}
    end
  end

  defp resolve_ref("#/$defs/" <> key, root_schema) do
    case get_in(root_schema, ["$defs", key]) do
      nil -> :error
      schema -> {:ok, schema}
    end
  end

  defp resolve_ref(_, _), do: :error
end
