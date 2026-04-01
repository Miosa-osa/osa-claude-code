defmodule ClaudeCode.Utils.AgentId do
  @moduledoc """
  Deterministic agent ID formatting and parsing for the swarm/teammate system.

  Ported from: src/utils/agentId.ts

  ## ID Formats

  **Agent IDs**: `agentName@teamName`

    * Example: `team-lead@my-project`, `researcher@my-project`
    * The `@` symbol separates agent name from team name.

  **Request IDs**: `{requestType}-{timestamp}@{agentId}`

    * Example: `shutdown-1702500000000@researcher@my-project`
    * Used for shutdown requests, plan approvals, and similar orchestration
      messages.

  ## Why Deterministic IDs?

  1. **Reproducibility** — the same agent in the same team always gets the same
     ID, enabling reconnection after crashes and restarts.
  2. **Human-readable** — IDs are meaningful and debuggable.
  3. **Predictable** — team leads can compute a teammate's ID without a lookup.

  ## Constraints

  Agent names must NOT contain `@`.

  ## Key Functions

    * `format_agent_id/2` — Build `agentName@teamName`.
    * `parse_agent_id/1` — Decompose an agent ID, or `nil` on failure.
    * `generate_request_id/2` — Build a timestamped request ID.
    * `parse_request_id/1` — Decompose a request ID, or `nil` on failure.
  """

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @typedoc "Parsed agent ID components."
  @type agent_id_parts :: %{agent_name: String.t(), team_name: String.t()}

  @typedoc "Parsed request ID components."
  @type request_id_parts :: %{
          request_type: String.t(),
          timestamp: non_neg_integer(),
          agent_id: String.t()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Formats an agent ID as `agentName@teamName`.

  ## Examples

      iex> ClaudeCode.Utils.AgentId.format_agent_id("researcher", "my-project")
      "researcher@my-project"
  """
  @spec format_agent_id(String.t(), String.t()) :: String.t()
  def format_agent_id(agent_name, team_name)
      when is_binary(agent_name) and is_binary(team_name) do
    "#{agent_name}@#{team_name}"
  end

  @doc """
  Parses `agent_id` (`agentName@teamName`) into its components.

  Returns `nil` when the ID does not contain the `@` separator.

  ## Examples

      iex> ClaudeCode.Utils.AgentId.parse_agent_id("researcher@my-project")
      %{agent_name: "researcher", team_name: "my-project"}

      iex> ClaudeCode.Utils.AgentId.parse_agent_id("no-at-sign")
      nil
  """
  @spec parse_agent_id(String.t()) :: agent_id_parts() | nil
  def parse_agent_id(agent_id) when is_binary(agent_id) do
    case :binary.match(agent_id, "@") do
      :nomatch ->
        nil

      {at_index, _} ->
        %{
          agent_name: binary_part(agent_id, 0, at_index),
          team_name: binary_part(agent_id, at_index + 1, byte_size(agent_id) - at_index - 1)
        }
    end
  end

  @doc """
  Generates a timestamped request ID as `{requestType}-{timestamp_ms}@{agentId}`.

  ## Examples

      iex> id = ClaudeCode.Utils.AgentId.generate_request_id("shutdown", "agent@team")
      iex> String.starts_with?(id, "shutdown-")
      true
  """
  @spec generate_request_id(String.t(), String.t()) :: String.t()
  def generate_request_id(request_type, agent_id)
      when is_binary(request_type) and is_binary(agent_id) do
    timestamp = System.os_time(:millisecond)
    "#{request_type}-#{timestamp}@#{agent_id}"
  end

  @doc """
  Parses a request ID into its components.

  Returns `nil` when the format does not match `{type}-{timestamp}@{agentId}`.

  ## Examples

      iex> alias ClaudeCode.Utils.AgentId
      iex> id = AgentId.generate_request_id("shutdown", "agent@team")
      iex> parsed = AgentId.parse_request_id(id)
      iex> parsed.request_type
      "shutdown"
      iex> parsed.agent_id
      "agent@team"
  """
  @spec parse_request_id(String.t()) :: request_id_parts() | nil
  def parse_request_id(request_id) when is_binary(request_id) do
    case :binary.match(request_id, "@") do
      :nomatch ->
        nil

      {at_index, _} ->
        prefix = binary_part(request_id, 0, at_index)
        agent_id = binary_part(request_id, at_index + 1, byte_size(request_id) - at_index - 1)

        case :binary.match(prefix, "-", scope: {0, byte_size(prefix)}) do
          :nomatch ->
            nil

          _ ->
            # Find the LAST dash in prefix to split requestType and timestamp
            parts = String.split(prefix, "-")

            case parts do
              [_single] ->
                nil

              _ ->
                timestamp_str = List.last(parts)
                request_type = parts |> Enum.drop(-1) |> Enum.join("-")

                case Integer.parse(timestamp_str) do
                  {ts, ""} when ts >= 0 ->
                    %{request_type: request_type, timestamp: ts, agent_id: agent_id}

                  _ ->
                    nil
                end
            end
        end
    end
  end
end
