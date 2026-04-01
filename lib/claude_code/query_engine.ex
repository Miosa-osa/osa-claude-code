defmodule ClaudeCode.QueryEngine do
  @moduledoc """
  Facade for the non-interactive query engine.

  `ClaudeCode.query/2` calls `run/2` here, which in turn delegates to
  `ClaudeCode.Query.Engine`.  This module exists so the top-level API can use
  the ergonomic `ClaudeCode.QueryEngine.run/2` name while all real logic lives
  in the `ClaudeCode.Query` namespace.

  ## Example

      stream = ClaudeCode.QueryEngine.run("What is 2+2?", model: "claude-sonnet-4-5")
      for message <- stream, do: IO.inspect(message)
  """

  alias ClaudeCode.Query.Engine
  alias ClaudeCode.Services.API.Auth

  @doc """
  Run a one-shot query and return a lazy stream of `Engine.sdk_message()` values.

  `opts` may include any key accepted by `ClaudeCode.Query.Engine.new/1`:

    * `:auth`                  — `Auth.t()` (default: `Auth.from_env/0`)
    * `:model`                 — model string (default: `"claude-sonnet-4-5"`)
    * `:tools`                 — list of tool definitions (default: `[]`)
    * `:custom_system_prompt`  — replaces the default system prompt
    * `:append_system_prompt`  — appended after the default system prompt
    * `:max_turns`             — hard limit on agentic loop iterations
    * `:max_budget_usd`        — stop when cumulative cost exceeds this amount
    * `:working_directory`     — cwd for tools that need filesystem access
    * `:verbose`               — log extra debug info

  Returns an `Enumerable` that is iterable with `Enum` or `Stream` functions.
  The final element is always `{:result, map()}`.

  Returns `{:error, reason}` immediately if the engine cannot be created.
  """
  @spec run(String.t() | [map()], keyword()) ::
          Enumerable.t(Engine.sdk_message()) | {:error, term()}
  def run(prompt, opts \\ []) do
    config = build_config(opts)

    case Engine.new(config) do
      {:ok, engine} ->
        Engine.submit_message(engine, prompt)

      {:error, _} = error ->
        error
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp build_config(opts) do
    %{
      auth: Keyword.get(opts, :auth, Auth.from_env()),
      model: Keyword.get(opts, :model, "claude-sonnet-4-5"),
      tools: Keyword.get(opts, :tools, [])
    }
    |> maybe_put(:custom_system_prompt, opts)
    |> maybe_put(:append_system_prompt, opts)
    |> maybe_put(:initial_messages, opts)
    |> maybe_put(:max_turns, opts)
    |> maybe_put(:max_budget_usd, opts)
    |> maybe_put(:working_directory, opts)
    |> maybe_put(:verbose, opts)
  end

  defp maybe_put(map, key, opts) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> Map.put(map, key, value)
      :error -> map
    end
  end
end
