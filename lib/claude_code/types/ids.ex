defmodule ClaudeCode.Types.Ids do
  @moduledoc """
  Branded ID types for session and agent identifiers.

  Ported from src/types/ids.ts.

  TypeScript uses structural branding (`string & { readonly __brand: 'X' }`)
  to prevent accidentally mixing up session IDs and agent IDs at compile
  time.  In Elixir we encode the same invariant as tagged tuples:

  - `{:session_id, String.t()}` — a `SessionId`
  - `{:agent_id, String.t()}`   — an `AgentId`

  This is idiomatic Elixir and provides the same accidental-confusion
  protection at the call site without requiring a separate compile step.

  ## Pattern

      # Creating
      session = ClaudeCode.Types.Ids.as_session_id("sess_abc")
      agent   = ClaudeCode.Types.Ids.as_agent_id("a-1234567890abcdef")

      # Matching
      {:session_id, raw} = session
      {:agent_id, raw}   = agent
  """

  @typedoc """
  A branded session ID.

  Uniquely identifies a Claude Code session.  Created via `as_session_id/1`.
  """
  @type session_id :: {:session_id, String.t()}

  @typedoc """
  A branded agent ID.

  Uniquely identifies a sub-agent within a session.  Created via
  `as_agent_id/1` or validated via `to_agent_id/1`.

  When present in a context struct, indicates the context belongs to a
  sub-agent rather than the main session.

  Format: `a` + optional `<label>-` + 16 lowercase hex characters.
  Example: `"a-1234567890abcdef"` or `"aresearch-1234567890abcdef"`.
  """
  @type agent_id :: {:agent_id, String.t()}

  @agent_id_pattern ~r/^a(?:.+-)?[0-9a-f]{16}$/

  @doc """
  Wraps a raw string as a `SessionId`.

  Use sparingly — prefer creating IDs through the session management
  functions when possible.
  """
  @spec as_session_id(String.t()) :: session_id()
  def as_session_id(id) when is_binary(id), do: {:session_id, id}

  @doc """
  Wraps a raw string as an `AgentId`.

  Use sparingly — prefer creating IDs through the agent management
  functions when possible.  No format validation is performed.
  """
  @spec as_agent_id(String.t()) :: agent_id()
  def as_agent_id(id) when is_binary(id), do: {:agent_id, id}

  @doc """
  Validates and wraps a string as an `AgentId`.

  Returns `{:ok, agent_id()}` when the string matches the expected format
  (`a` + optional label + 16 hex chars), or `:error` otherwise.

  Non-matching strings (e.g. teammate names, team-addressing) return
  `:error`.
  """
  @spec to_agent_id(String.t()) :: {:ok, agent_id()} | :error
  def to_agent_id(s) when is_binary(s) do
    if Regex.match?(@agent_id_pattern, s) do
      {:ok, {:agent_id, s}}
    else
      :error
    end
  end

  @doc """
  Extracts the raw string from a `SessionId` or `AgentId`.

      iex> ClaudeCode.Types.Ids.unwrap({:session_id, "sess_abc"})
      "sess_abc"

      iex> ClaudeCode.Types.Ids.unwrap({:agent_id, "a1234567890abcdef"})
      "a1234567890abcdef"
  """
  @spec unwrap(session_id() | agent_id()) :: String.t()
  def unwrap({:session_id, id}), do: id
  def unwrap({:agent_id, id}), do: id

  @doc """
  Returns `true` when the value is a valid `SessionId` tagged tuple.
  """
  @spec session_id?({:session_id, String.t()}) :: true
  @spec session_id?(term()) :: false
  def session_id?({:session_id, id}) when is_binary(id), do: true
  def session_id?(_), do: false

  @doc """
  Returns `true` when the value is a valid `AgentId` tagged tuple.
  """
  @spec agent_id?({:agent_id, String.t()}) :: true
  @spec agent_id?(term()) :: false
  def agent_id?({:agent_id, id}) when is_binary(id), do: true
  def agent_id?(_), do: false
end
