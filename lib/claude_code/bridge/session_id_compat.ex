defmodule ClaudeCode.Bridge.SessionIdCompat do
  @moduledoc """
  Session ID tag translation helpers for the CCR v2 compat layer.

  Ported from: src/bridge/sessionIdCompat.ts

  Worker endpoints (`/v1/code/sessions/{id}/worker/*`) want `cse_*` IDs;
  client-facing compat endpoints (`/v1/sessions/{id}`, `.../archive`,
  `.../events`) want `session_*` — `compat/convert.go:27` validates
  `TagSession`. Same UUID, different prefix.

  The `isCseShimEnabled` kill switch is injected via `set_shim_gate/1` so
  that the SDK bundle (which doesn't import `BridgeEnabled`) still has a
  safe default (shim active).
  """

  use Agent

  @doc "Start the compat state agent."
  def start_link(_opts \\ []) do
    Agent.start_link(fn -> nil end, name: __MODULE__)
  end

  @doc """
  Register the GrowthBook gate for the `cse_` shim.

  Called from bridge init code that already imports `BridgeEnabled`.
  The gate is a zero-arity function returning `true` (shim active) or `false`.
  """
  @spec set_shim_gate((() -> boolean())) :: :ok
  def set_shim_gate(gate) when is_function(gate, 0) do
    Agent.update(__MODULE__, fn _state -> gate end)
  end

  @doc """
  Re-tag a `cse_*` session ID to `session_*` for use with the v1 compat API.

  No-op for IDs that aren't `cse_*`.
  """
  @spec to_compat_session_id(String.t()) :: String.t()
  def to_compat_session_id(id) when is_binary(id) do
    if String.starts_with?(id, "cse_") and shim_enabled?() do
      "session_" <> String.slice(id, 4, byte_size(id))
    else
      id
    end
  end

  @doc """
  Re-tag a `session_*` session ID to `cse_*` for infrastructure-layer calls.

  Inverse of `to_compat_session_id/1`. No-op for IDs that aren't `session_*`.
  """
  @spec to_infra_session_id(String.t()) :: String.t()
  def to_infra_session_id(id) when is_binary(id) do
    if String.starts_with?(id, "session_") do
      "cse_" <> String.slice(id, 8, byte_size(id))
    else
      id
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp shim_enabled? do
    gate = Agent.get(__MODULE__, & &1)

    case gate do
      nil -> true
      f when is_function(f, 0) -> f.()
    end
  end
end
