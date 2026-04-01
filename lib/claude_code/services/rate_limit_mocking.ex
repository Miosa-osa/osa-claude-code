defmodule ClaudeCode.Services.RateLimitMocking do
  @moduledoc """
  Facade for rate-limit header processing.

  Isolates mock logic from production code. All functions delegate to
  `MockRateLimits` for the actual state; this module provides a clean
  public API used by the API request pipeline.

  ## Functions

  - `process_rate_limit_headers/1` — returns the headers map as-is, or with
    mock overrides applied when `/mock-limits` is active.
  - `should_process_rate_limits?/1` — true when the caller is a subscriber OR
    the mock-limits command is active.
  - `check_mock_rate_limit_error/2` — returns a mock 429 error map (or `nil`)
    that the API client should treat as a real 429.
  - `mock_rate_limit_error?/1` — true when an error is a mock 429 that should
    not be retried.

  Ported from: src/services/rateLimitMocking.ts
  """

  alias ClaudeCode.Services.MockRateLimits

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Process headers, applying mocks if `/mock-limits` command is active.

  Returns the headers map unchanged for regular users. For Ant employees
  running `/mock-limits`, the mock headers are merged over the real ones.
  """
  @spec process_rate_limit_headers(headers :: map()) :: map()
  def process_rate_limit_headers(headers) when is_map(headers) do
    if MockRateLimits.should_process_mock_limits?() do
      MockRateLimits.apply_mock_headers(headers)
    else
      headers
    end
  end

  @doc """
  Return `true` when rate-limit headers should be processed.

  This is the case when the caller is a subscriber (`is_subscriber` is true)
  OR when the `/mock-limits` command is active for Ant employees.
  """
  @spec should_process_rate_limits?(is_subscriber :: boolean()) :: boolean()
  def should_process_rate_limits?(is_subscriber) when is_boolean(is_subscriber) do
    is_subscriber or MockRateLimits.should_process_mock_limits?()
  end

  @doc """
  Check whether the mock layer should synthesise a 429 error for this request.

  Returns a mock error map suitable for raising, or `nil` if no error is
  needed. The error map has the shape:
  ```
  %{
    status: 429,
    type: "rate_limit_error",
    message: String.t(),
    headers: map()
  }
  ```

  ## Parameters

  - `current_model` — the model being used (e.g. `"claude-opus-4-5"`).
    Opus-specific limits are only raised when the model contains `"opus"`.
  - `is_fast_mode_active` — whether fast mode is currently active.
    Defaults to `false` when not provided.
  """
  @spec check_mock_rate_limit_error(
          current_model :: String.t(),
          is_fast_mode_active :: boolean()
        ) :: map() | nil
  def check_mock_rate_limit_error(current_model, is_fast_mode_active \\ false) do
    unless MockRateLimits.should_process_mock_limits?() do
      nil
    else
      # 1. Check for a headerless 429 message first (highest priority)
      headerless_msg = MockRateLimits.get_mock_headerless_429_message()

      if headerless_msg do
        %{
          status: 429,
          type: "rate_limit_error",
          message: headerless_msg,
          headers: %{}
        }
      else
        mock_headers = MockRateLimits.get_mock_headers()

        if is_nil(mock_headers) do
          nil
        else
          status = mock_headers["anthropic-ratelimit-unified-status"]
          overage_status = mock_headers["anthropic-ratelimit-unified-overage-status"]
          rate_limit_type = mock_headers["anthropic-ratelimit-unified-representative-claim"]

          # Opus-specific limits only fire when actually using an Opus model
          is_opus_limit = rate_limit_type == "seven_day_opus"
          is_using_opus = String.contains?(current_model, "opus")

          if is_opus_limit and not is_using_opus do
            nil
          else
            # 2. Check for fast-mode rate-limit scenario
            if MockRateLimits.is_mock_fast_mode_rate_limit_scenario?() do
              fast_mode_headers = MockRateLimits.check_mock_fast_mode_rate_limit(is_fast_mode_active)

              if is_nil(fast_mode_headers) do
                nil
              else
                %{
                  status: 429,
                  type: "rate_limit_error",
                  message: "Rate limit exceeded",
                  headers: fast_mode_headers
                }
              end
            else
              # 3. Standard rejected-status 429
              should_throw =
                status == "rejected" and
                  (is_nil(overage_status) or overage_status == "rejected")

              if should_throw do
                %{
                  status: 429,
                  type: "rate_limit_error",
                  message: "Rate limit exceeded",
                  headers: mock_headers
                }
              else
                nil
              end
            end
          end
        end
      end
    end
  end

  @doc """
  Return `true` when `error` is a mock 429 that should not be retried.

  The API client calls this to distinguish real 429s (which may be retried
  after a delay) from mock 429s (which should surface immediately).
  """
  @spec mock_rate_limit_error?(error :: map()) :: boolean()
  def mock_rate_limit_error?(%{status: 429}) do
    MockRateLimits.should_process_mock_limits?()
  end

  def mock_rate_limit_error?(_error), do: false
end
