defmodule ClaudeCode.Utils.Hooks.PostSamplingHooks do
  @moduledoc """
  Registry for post-sampling hooks.

  Ported from: src/utils/hooks/postSamplingHooks.ts

  Post-sampling hooks are called after the model completes sampling.
  They are internal — not exposed through `settings.json` — and are
  registered programmatically (e.g., by the skill-improvement module).

  ## Usage

  ```elixir
  PostSamplingHooks.register(fn context ->
    # do something with the REPL hook context
    :ok
  end)

  PostSamplingHooks.execute(context)
  ```

  ## REPLHookContext

  ```elixir
  %{
    messages: [message],
    system_prompt: system_prompt,
    user_context: %{String.t() => String.t()},
    system_context: %{String.t() => String.t()},
    tool_use_context: tool_use_context,
    query_source: String.t() | nil
  }
  ```
  """

  use Agent

  require Logger

  @name __MODULE__

  # ── Types ─────────────────────────────────────────────────────────────────

  @type repl_hook_context :: %{
          messages: [map()],
          system_prompt: term(),
          user_context: %{String.t() => String.t()},
          system_context: %{String.t() => String.t()},
          tool_use_context: map(),
          query_source: String.t() | nil
        }

  @type post_sampling_hook :: (repl_hook_context() -> :ok | {:ok, term()} | term())

  # ── Agent ─────────────────────────────────────────────────────────────────

  @doc "Starts the post-sampling hooks agent."
  @spec start_link(term()) :: Agent.on_start()
  def start_link(_opts) do
    Agent.start_link(fn -> [] end, name: @name)
  end

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Registers a post-sampling hook that will be called after model sampling
  completes.  This is an internal API not exposed through settings.
  """
  @spec register(post_sampling_hook()) :: :ok
  def register(hook) when is_function(hook, 1) do
    Agent.update(@name, fn hooks -> hooks ++ [hook] end)
    :ok
  end

  @doc "Clears all registered post-sampling hooks (for testing)."
  @spec clear() :: :ok
  def clear do
    Agent.update(@name, fn _ -> [] end)
    :ok
  end

  @doc """
  Executes all registered post-sampling hooks with the given context.

  Hook errors are logged but do not prevent subsequent hooks from running.
  """
  @spec execute(
          [map()],
          term(),
          %{String.t() => String.t()},
          %{String.t() => String.t()},
          map(),
          String.t() | nil
        ) :: :ok
  def execute(messages, system_prompt, user_context, system_context, tool_use_context, query_source \\ nil) do
    hooks = Agent.get(@name, & &1)

    context = %{
      messages: messages,
      system_prompt: system_prompt,
      user_context: user_context,
      system_context: system_context,
      tool_use_context: tool_use_context,
      query_source: query_source
    }

    Enum.each(hooks, fn hook ->
      try do
        hook.(context)
      rescue
        error ->
          Logger.error("Post-sampling hook error: #{Exception.message(error)}")
      catch
        kind, reason ->
          Logger.error("Post-sampling hook error (#{kind}): #{inspect(reason)}")
      end
    end)

    :ok
  end
end
