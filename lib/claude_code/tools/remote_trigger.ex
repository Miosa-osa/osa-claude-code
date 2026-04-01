defmodule ClaudeCode.Tools.RemoteTrigger do
  @moduledoc """
  Manage scheduled remote Claude Code agents (triggers) via the claude.ai CCR API.

  Ported from: src/tools/RemoteTriggerTool/RemoteTriggerTool.ts

  This tool calls the `https://api.claude.ai/v1/code/triggers` endpoint to
  create, list, retrieve, update, and run remote agent triggers.  Authentication
  is handled in-process via the stored OAuth token — the token is never exposed
  to the shell or to the model in plain text.

  ## Actions

  | Action   | HTTP    | Endpoint                                      |
  |----------|---------|-----------------------------------------------|
  | `list`   | GET     | `/v1/code/triggers`                           |
  | `get`    | GET     | `/v1/code/triggers/{trigger_id}`              |
  | `create` | POST    | `/v1/code/triggers`       (requires `body`)   |
  | `update` | POST    | `/v1/code/triggers/{trigger_id}` (req. `body`) |
  | `run`    | POST    | `/v1/code/triggers/{trigger_id}/run`          |

  ## Response

  Every call returns the raw HTTP status code and the JSON body as a string.

  ## Availability

  This tool is only available when the session has a valid claude.ai OAuth
  token *and* the `allow_remote_sessions` policy is active.  Attempting to
  call it when unauthenticated returns an error message instructing the user
  to run `/login`.
  """

  use ClaudeCode.Tool

  require Logger

  @tool_name "RemoteTrigger"
  @max_result_size_bytes 100_000
  @request_timeout_ms 20_000
  @triggers_beta_header "ccr-triggers-2026-01-30"

  # Base API URL — can be overridden via ANTHROPIC_API_URL env var
  @default_api_base "https://api.claude.ai"

  # ---------------------------------------------------------------------------
  # ClaudeCode.Tool behaviour
  # ---------------------------------------------------------------------------

  @impl ClaudeCode.Tool
  def name, do: @tool_name

  @impl ClaudeCode.Tool
  def description do
    "Manage scheduled remote Claude Code agents (triggers) via the claude.ai CCR API. " <>
      "Auth is handled in-process — the token never reaches the shell."
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "action" => %{
          "type" => "string",
          "enum" => ["list", "get", "create", "update", "run"],
          "description" => "The operation to perform."
        },
        "trigger_id" => %{
          "type" => "string",
          "description" => "Required for get, update, and run. Must be alphanumeric + hyphens.",
          "pattern" => "^[\\w-]+$"
        },
        "body" => %{
          "type" => "object",
          "description" => "JSON body for create and update.",
          "additionalProperties" => true
        }
      },
      "required" => ["action"],
      "additionalProperties" => false
    }
  end

  @impl ClaudeCode.Tool
  def max_result_size_bytes, do: @max_result_size_bytes

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def read_only?(%{"action" => action}) when action in ["list", "get"], do: true
  def read_only?(_params), do: false

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "manage scheduled remote agent triggers"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"action" => action, "trigger_id" => id}) do
    "RemoteTrigger #{action} #{id}"
  end

  def to_auto_classifier_input(%{"action" => action}) do
    "RemoteTrigger #{action}"
  end

  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def validate_input(params, _context) do
    action = Map.get(params, "action", "")
    trigger_id = Map.get(params, "trigger_id")
    body = Map.get(params, "body")

    cond do
      action not in ["list", "get", "create", "update", "run"] ->
        {:error, "action must be one of: list, get, create, update, run", 1}

      action in ["get", "update", "run"] and (is_nil(trigger_id) or trigger_id == "") ->
        {:error, "#{action} requires trigger_id", 2}

      action in ["create", "update"] and is_nil(body) ->
        {:error, "#{action} requires body", 3}

      is_binary(trigger_id) and not Regex.match?(~r/^[\w-]+$/, trigger_id) ->
        {:error, "trigger_id must be alphanumeric with hyphens only", 4}

      true ->
        :ok
    end
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    with {:ok, access_token} <- get_access_token(context),
         {:ok, org_uuid} <- get_org_uuid(context),
         {:ok, result} <- call_triggers_api(params, access_token, org_uuid, context) do
      {:ok, ClaudeCode.Tool.ok_result(result)}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp get_access_token(context) do
    # Check the context for a pre-resolved token (set by the session layer
    # after OAuth refresh), then fall back to the auth service.
    token =
      get_in(context, [:options, :oauth_access_token]) ||
        read_token_from_auth_service()

    if is_binary(token) and token != "" do
      {:ok, token}
    else
      {:error,
       "Not authenticated with a claude.ai account. Run /login and try again."}
    end
  end

  defp read_token_from_auth_service do
    # Delegate to ClaudeCode.Services.Auth if available, otherwise nil.
    auth_mod = Module.concat(ClaudeCode, Services.Auth)

    if function_exported?(auth_mod, :get_access_token, 0) do
      case auth_mod.get_access_token() do
        {:ok, token} -> token
        _ -> nil
      end
    else
      # Fall back to the environment variable used by the CLI.
      System.get_env("ANTHROPIC_API_KEY")
    end
  end

  defp get_org_uuid(context) do
    org =
      get_in(context, [:options, :org_uuid]) ||
        read_org_from_auth_service()

    if is_binary(org) and org != "" do
      {:ok, org}
    else
      # org_uuid is optional for the triggers API in some configurations.
      {:ok, nil}
    end
  end

  defp read_org_from_auth_service do
    auth_mod = Module.concat(ClaudeCode, Services.Auth)

    if function_exported?(auth_mod, :get_org_uuid, 0) do
      case auth_mod.get_org_uuid() do
        {:ok, uuid} -> uuid
        _ -> nil
      end
    else
      nil
    end
  end

  defp build_base_url do
    (System.get_env("ANTHROPIC_API_URL") || @default_api_base)
    |> String.trim_trailing("/")
  end

  defp call_triggers_api(params, access_token, org_uuid, context) do
    action = params["action"]
    trigger_id = params["trigger_id"]
    body = params["body"]

    base = "#{build_base_url()}/v1/code/triggers"

    {method, url, req_body} =
      case action do
        "list" -> {:get, base, nil}
        "get" -> {:get, "#{base}/#{trigger_id}", nil}
        "create" -> {:post, base, body}
        "update" -> {:post, "#{base}/#{trigger_id}", body}
        "run" -> {:post, "#{base}/#{trigger_id}/run", %{}}
      end

    headers = build_headers(access_token, org_uuid)

    perform_request(method, url, headers, req_body, context)
  end

  defp build_headers(access_token, org_uuid) do
    base = [
      {"Authorization", "Bearer #{access_token}"},
      {"Content-Type", "application/json"},
      {"anthropic-version", "2023-06-01"},
      {"anthropic-beta", @triggers_beta_header}
    ]

    if org_uuid do
      base ++ [{"x-organization-uuid", org_uuid}]
    else
      base
    end
  end

  defp perform_request(method, url, headers, body, _context) do
    req_body = if body, do: Jason.encode!(body), else: ""
    header_map = Map.new(headers)

    http_result =
      case method do
        :get ->
          :httpc.request(
            :get,
            {String.to_charlist(url), build_httpc_headers(header_map)},
            [{:timeout, @request_timeout_ms}],
            [{:body_format, :binary}]
          )

        :post ->
          :httpc.request(
            :post,
            {String.to_charlist(url), build_httpc_headers(header_map),
             ~c"application/json", req_body},
            [{:timeout, @request_timeout_ms}],
            [{:body_format, :binary}]
          )
      end

    case http_result do
      {:ok, {{_version, status, _phrase}, _resp_headers, resp_body}} ->
        body_str =
          case resp_body do
            b when is_binary(b) -> b
            b when is_list(b) -> List.to_string(b)
            _ -> inspect(resp_body)
          end

        {:ok, %{status: status, json: body_str}}

      {:error, reason} ->
        {:error, "HTTP request failed: #{inspect(reason)}"}
    end
  end

  defp build_httpc_headers(header_map) do
    Enum.map(header_map, fn {k, v} ->
      {String.to_charlist(k), String.to_charlist(v)}
    end)
  end
end
