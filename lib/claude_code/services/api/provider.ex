defmodule ClaudeCode.Services.API.Provider do
  @moduledoc """
  Behaviour contract for all API provider implementations.

  Every provider must translate between the canonical Anthropic message format
  (which the rest of the codebase uses) and whatever wire format the backend
  actually speaks. Streaming responses must also emit canonical Anthropic SSE
  events so that `ClaudeCode.Services.API.Streaming` can process them without
  knowing which provider produced them.

  ## Implementing a provider

  1. `use ClaudeCode.Services.API.Provider` (pulls in default helpers)
  2. Implement every `@callback`
  3. Register the module in `ClaudeCode.Services.API.Router`

  ## Message format contract

  All callbacks receive messages and tools in canonical Anthropic format:

      messages :: [%{role: String.t(), content: String.t() | [content_block]}]
      tools    :: [%{name: String.t(), description: String.t(), input_schema: map()}]

  Providers are responsible for translating these to their backend's wire
  format and back.
  """

  alias ClaudeCode.Types

  # ── Callback definitions ───────────────────────────────────────────────

  @doc """
  Stream a message, invoking `callback` for each SSE event and returning
  `{:ok, response}` once the stream is complete.

  The callback contract is identical to `ClaudeCode.Services.API.Client.stream_message/3`:
    * `{:stream_event, type, data}` — raw (possibly translated) SSE event
    * `{:content_block, block}` — a completed content block
    * `{:done, response}` — final assembled response
    * `{:error, reason}` — terminal error
  """
  @callback stream_message(messages :: [map()], tools :: [map()], opts :: keyword()) ::
              {:ok, Types.api_response()} | {:error, term()}

  @doc """
  Create a message without streaming. Returns the complete response once
  the backend finishes.
  """
  @callback create_message(messages :: [map()], tools :: [map()], opts :: keyword()) ::
              {:ok, Types.api_response()} | {:error, term()}

  @doc """
  Human-readable provider name for logging and diagnostics.
  """
  @callback name() :: String.t()

  @doc """
  Returns true if the provider supports extended / interleaved thinking blocks.
  When false, thinking-related request fields are stripped before forwarding.
  """
  @callback supports_thinking?() :: boolean()

  @doc """
  Returns true if the provider supports tool use (function calling).
  When false, tools are not forwarded to the backend.
  """
  @callback supports_tools?() :: boolean()

  @doc """
  Returns the maximum number of output tokens the provider supports for the
  given model string. Used when `max_tokens` is not explicitly supplied by the
  caller.
  """
  @callback max_tokens(model :: String.t()) :: pos_integer()

  # ── __using__ macro ────────────────────────────────────────────────────

  @doc false
  defmacro __using__(_opts) do
    quote do
      @behaviour ClaudeCode.Services.API.Provider

      # Default implementations that providers can override.

      @impl ClaudeCode.Services.API.Provider
      def supports_thinking?, do: false

      @impl ClaudeCode.Services.API.Provider
      def supports_tools?, do: true

      @impl ClaudeCode.Services.API.Provider
      def max_tokens(_model), do: 4_096

      defoverridable supports_thinking?: 0, supports_tools?: 0, max_tokens: 1
    end
  end
end
