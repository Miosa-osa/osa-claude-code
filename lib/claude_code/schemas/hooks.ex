defmodule ClaudeCode.Schemas.Hooks do
  @moduledoc """
  Hook configuration schema validation.

  Ported from src/schemas/hooks.ts.

  This module provides `validate_hook_command/1`, `validate_hook_matcher/1`,
  and `validate_hooks/1` — the Elixir equivalents of the Zod schemas
  `HookCommandSchema`, `HookMatcherSchema`, and `HooksSchema` in the
  TypeScript source.

  ## Hook types

  | Type       | Description                                          |
  |------------|------------------------------------------------------|
  | `command`  | Shell command executed in a subprocess               |
  | `prompt`   | LLM prompt evaluated by a small/fast model           |
  | `agent`    | Agentic verifier hook (runs a full agent session)    |
  | `http`     | HTTP POST request to an external endpoint            |

  ## Shell types

  The `shell` field on command hooks may be `"bash"` or `"powershell"`.
  `"bash"` uses `$SHELL` (bash/zsh/sh); `"powershell"` uses pwsh.

  ## `if` condition syntax

  Hook conditions use permission-rule syntax (e.g. `"Bash(git *)"`) to
  filter before spawning. Only evaluated against the hook input's
  `tool_name` and `tool_input`.

  ## Validation result

  All validators return `{:ok, validated_map}` or `{:error, [String.t()]}`.
  """

  @valid_shell_types ["bash", "powershell"]
  @valid_hook_types ["command", "prompt", "agent", "http"]

  @doc "Returns the list of valid shell type strings."
  def shell_types, do: @valid_shell_types

  @doc "Returns the list of valid hook type strings."
  def hook_types, do: @valid_hook_types

  # ---------------------------------------------------------------------------
  # Inferred types (mirrors Zod infer<...>)
  # ---------------------------------------------------------------------------

  @typedoc """
  A validated bash command hook.
  """
  @type bash_command_hook :: %{
          type: :command,
          command: String.t(),
          if: String.t() | nil,
          shell: String.t() | nil,
          timeout: number() | nil,
          status_message: String.t() | nil,
          once: boolean() | nil,
          async: boolean() | nil,
          async_rewake: boolean() | nil
        }

  @typedoc """
  A validated LLM prompt hook.
  """
  @type prompt_hook :: %{
          type: :prompt,
          prompt: String.t(),
          if: String.t() | nil,
          timeout: number() | nil,
          model: String.t() | nil,
          status_message: String.t() | nil,
          once: boolean() | nil
        }

  @typedoc """
  A validated HTTP hook.
  """
  @type http_hook :: %{
          type: :http,
          url: String.t(),
          if: String.t() | nil,
          timeout: number() | nil,
          headers: %{String.t() => String.t()} | nil,
          allowed_env_vars: [String.t()] | nil,
          status_message: String.t() | nil,
          once: boolean() | nil
        }

  @typedoc """
  A validated agentic verifier hook.
  """
  @type agent_hook :: %{
          type: :agent,
          prompt: String.t(),
          if: String.t() | nil,
          timeout: number() | nil,
          model: String.t() | nil,
          status_message: String.t() | nil,
          once: boolean() | nil
        }

  @typedoc "Union of all validated hook command types."
  @type hook_command :: bash_command_hook() | prompt_hook() | http_hook() | agent_hook()

  @typedoc """
  A validated hook matcher — pairs an optional pattern with a list of hooks.
  """
  @type hook_matcher :: %{
          matcher: String.t() | nil,
          hooks: [hook_command()]
        }

  @typedoc """
  The top-level hooks configuration: a map from event name to a list of
  matchers.
  """
  @type hooks_settings :: %{optional(String.t()) => [hook_matcher()]}

  # ---------------------------------------------------------------------------
  # Validation entry points
  # ---------------------------------------------------------------------------

  @doc """
  Validates a raw map as a hook command.

  Returns `{:ok, hook_command()}` or `{:error, errors}`.
  """
  @spec validate_hook_command(map()) :: {:ok, hook_command()} | {:error, [String.t()]}
  def validate_hook_command(%{"type" => type} = input) do
    case type do
      "command" -> validate_bash_command_hook(input)
      "prompt" -> validate_prompt_hook(input)
      "agent" -> validate_agent_hook(input)
      "http" -> validate_http_hook(input)
      other -> {:error, ["Unknown hook type: #{inspect(other)}. Must be one of: #{Enum.join(@valid_hook_types, ", ")}"]}
    end
  end

  def validate_hook_command(%{type: _} = input) do
    # Support atom-keyed maps by stringifying
    input
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> validate_hook_command()
  end

  def validate_hook_command(input) when is_map(input) do
    {:error, ["Missing required field: type"]}
  end

  def validate_hook_command(_), do: {:error, ["Hook command must be a map"]}

  # ---------------------------------------------------------------------------
  # Per-type validators
  # ---------------------------------------------------------------------------

  defp validate_bash_command_hook(input) do
    with {:ok, command} <- require_string(input, "command"),
         {:ok, if_cond} <- optional_string(input, "if"),
         {:ok, shell} <- validate_optional_enum(input, "shell", @valid_shell_types),
         {:ok, timeout} <- optional_positive_number(input, "timeout"),
         {:ok, status_message} <- optional_string(input, "statusMessage"),
         {:ok, once} <- optional_boolean(input, "once"),
         {:ok, async} <- optional_boolean(input, "async"),
         {:ok, async_rewake} <- optional_boolean(input, "asyncRewake") do
      {:ok,
       %{
         type: :command,
         command: command,
         if: if_cond,
         shell: shell,
         timeout: timeout,
         status_message: status_message,
         once: once,
         async: async,
         async_rewake: async_rewake
       }}
    end
  end

  defp validate_prompt_hook(input) do
    with {:ok, prompt} <- require_string(input, "prompt"),
         {:ok, if_cond} <- optional_string(input, "if"),
         {:ok, timeout} <- optional_positive_number(input, "timeout"),
         {:ok, model} <- optional_string(input, "model"),
         {:ok, status_message} <- optional_string(input, "statusMessage"),
         {:ok, once} <- optional_boolean(input, "once") do
      {:ok,
       %{
         type: :prompt,
         prompt: prompt,
         if: if_cond,
         timeout: timeout,
         model: model,
         status_message: status_message,
         once: once
       }}
    end
  end

  defp validate_agent_hook(input) do
    with {:ok, prompt} <- require_string(input, "prompt"),
         {:ok, if_cond} <- optional_string(input, "if"),
         {:ok, timeout} <- optional_positive_number(input, "timeout"),
         {:ok, model} <- optional_string(input, "model"),
         {:ok, status_message} <- optional_string(input, "statusMessage"),
         {:ok, once} <- optional_boolean(input, "once") do
      {:ok,
       %{
         type: :agent,
         prompt: prompt,
         if: if_cond,
         timeout: timeout,
         model: model,
         status_message: status_message,
         once: once
       }}
    end
  end

  defp validate_http_hook(input) do
    with {:ok, url} <- require_url(input, "url"),
         {:ok, if_cond} <- optional_string(input, "if"),
         {:ok, timeout} <- optional_positive_number(input, "timeout"),
         {:ok, headers} <- optional_string_map(input, "headers"),
         {:ok, allowed_env_vars} <- optional_string_list(input, "allowedEnvVars"),
         {:ok, status_message} <- optional_string(input, "statusMessage"),
         {:ok, once} <- optional_boolean(input, "once") do
      {:ok,
       %{
         type: :http,
         url: url,
         if: if_cond,
         timeout: timeout,
         headers: headers,
         allowed_env_vars: allowed_env_vars,
         status_message: status_message,
         once: once
       }}
    end
  end

  # ---------------------------------------------------------------------------
  # Hook matcher validator
  # ---------------------------------------------------------------------------

  @doc """
  Validates a raw map as a hook matcher.

  Returns `{:ok, hook_matcher()}` or `{:error, [String.t()]}`.
  """
  @spec validate_hook_matcher(map()) :: {:ok, hook_matcher()} | {:error, [String.t()]}
  def validate_hook_matcher(input) when is_map(input) do
    with {:ok, matcher} <- optional_string(input, "matcher"),
         {:ok, raw_hooks} <- require_list(input, "hooks"),
         {:ok, hooks} <- validate_list_items(raw_hooks, &validate_hook_command/1, "hooks") do
      {:ok, %{matcher: matcher, hooks: hooks}}
    end
  end

  def validate_hook_matcher(_), do: {:error, ["Hook matcher must be a map"]}

  # ---------------------------------------------------------------------------
  # Top-level hooks config validator
  # ---------------------------------------------------------------------------

  @doc """
  Validates a raw map as a full hooks configuration.

  The keys must be known hook event names; the values must be lists of
  hook matchers.

  Returns `{:ok, hooks_settings()}` or `{:error, [String.t()]}`.
  """
  @spec validate_hooks(map()) :: {:ok, hooks_settings()} | {:error, [String.t()]}
  def validate_hooks(input) when is_map(input) do
    hook_events = ClaudeCode.Types.Hooks.hook_events()

    results =
      Enum.reduce(input, {%{}, []}, fn {key, value}, {acc_ok, acc_err} ->
        key_str = to_string(key)

        if key_str not in hook_events do
          {acc_ok, acc_err ++ ["Unknown hook event: #{inspect(key_str)}"]}
        else
          case validate_matcher_list(value, key_str) do
            {:ok, matchers} -> {Map.put(acc_ok, key_str, matchers), acc_err}
            {:error, errs} -> {acc_ok, acc_err ++ errs}
          end
        end
      end)

    case results do
      {ok_map, []} -> {:ok, ok_map}
      {_ok_map, errors} -> {:error, errors}
    end
  end

  def validate_hooks(_), do: {:error, ["Hooks configuration must be a map"]}

  defp validate_matcher_list(list, event_name) when is_list(list) do
    validate_list_items(list, &validate_hook_matcher/1, "#{event_name} matchers")
  end

  defp validate_matcher_list(_, event_name) do
    {:error, ["#{event_name}: value must be a list of matchers"]}
  end

  # ---------------------------------------------------------------------------
  # Field extraction helpers
  # ---------------------------------------------------------------------------

  defp require_string(map, key) do
    case Map.get(map, key) do
      nil -> {:error, ["Missing required field: #{key}"]}
      val when is_binary(val) -> {:ok, val}
      _ -> {:error, ["Field #{key} must be a string"]}
    end
  end

  defp require_url(map, key) do
    case require_string(map, key) do
      {:ok, url} ->
        uri = URI.parse(url)

        if uri.scheme in ["http", "https"] and is_binary(uri.host) do
          {:ok, url}
        else
          {:error, ["Field #{key} must be a valid http/https URL"]}
        end

      err ->
        err
    end
  end

  defp require_list(map, key) do
    case Map.get(map, key) do
      nil -> {:error, ["Missing required field: #{key}"]}
      val when is_list(val) -> {:ok, val}
      _ -> {:error, ["Field #{key} must be a list"]}
    end
  end

  defp optional_string(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      val when is_binary(val) -> {:ok, val}
      _ -> {:error, ["Field #{key} must be a string when present"]}
    end
  end

  defp optional_boolean(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      val when is_boolean(val) -> {:ok, val}
      _ -> {:error, ["Field #{key} must be a boolean when present"]}
    end
  end

  defp optional_positive_number(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      val when is_number(val) and val > 0 -> {:ok, val}
      val when is_number(val) -> {:error, ["Field #{key} must be a positive number"]}
      _ -> {:error, ["Field #{key} must be a number when present"]}
    end
  end

  defp validate_optional_enum(map, key, valid_values) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      val when is_binary(val) ->
        if val in valid_values do
          {:ok, val}
        else
          {:error, ["Field #{key} must be one of: #{Enum.join(valid_values, ", ")}"]}
        end
      _ -> {:error, ["Field #{key} must be a string when present"]}
    end
  end

  defp optional_string_map(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      val when is_map(val) ->
        if Enum.all?(val, fn {k, v} -> is_binary(k) and is_binary(v) end) do
          {:ok, val}
        else
          {:error, ["Field #{key} must be a map of string → string"]}
        end
      _ -> {:error, ["Field #{key} must be a map when present"]}
    end
  end

  defp optional_string_list(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      val when is_list(val) ->
        if Enum.all?(val, &is_binary/1) do
          {:ok, val}
        else
          {:error, ["Field #{key} must be a list of strings"]}
        end
      _ -> {:error, ["Field #{key} must be a list when present"]}
    end
  end

  defp validate_list_items(list, validator, context_name) do
    {ok_items, errors} =
      list
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {item, idx}, {oks, errs} ->
        case validator.(item) do
          {:ok, validated} -> {oks ++ [validated], errs}
          {:error, item_errs} -> {oks, errs ++ Enum.map(item_errs, &"#{context_name}[#{idx}]: #{&1}")}
        end
      end)

    if errors == [] do
      {:ok, ok_items}
    else
      {:error, errors}
    end
  end
end
