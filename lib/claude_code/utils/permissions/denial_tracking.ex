defmodule ClaudeCode.Utils.Permissions.DenialTracking do
  @moduledoc """
  Denial-tracking state for permission classifiers.

  Ported from: src/utils/permissions/denialTracking.ts

  Tracks consecutive and total denials from the auto-mode classifier.  When
  either limit is exceeded the system falls back to interactive prompting,
  preventing infinite-loop scenarios where the classifier keeps blocking the
  same action.

  ## Limits

  | Counter            | Limit |
  |--------------------|-------|
  | Consecutive denials | 3    |
  | Total denials       | 20   |
  """

  @type t :: %__MODULE__{
          consecutive_denials: non_neg_integer(),
          total_denials: non_neg_integer()
        }

  @max_consecutive 3
  @max_total 20

  defstruct consecutive_denials: 0, total_denials: 0

  @doc "Creates a fresh denial-tracking state."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Records a denial, incrementing both counters."
  @spec record_denial(t()) :: t()
  def record_denial(%__MODULE__{} = state) do
    %{state | consecutive_denials: state.consecutive_denials + 1, total_denials: state.total_denials + 1}
  end

  @doc "Records a success, resetting the consecutive counter."
  @spec record_success(t()) :: t()
  def record_success(%__MODULE__{consecutive_denials: 0} = state), do: state

  def record_success(%__MODULE__{} = state) do
    %{state | consecutive_denials: 0}
  end

  @doc """
  Returns true when the classifier should stop deciding and fall back to the
  interactive permission prompt.
  """
  @spec should_fallback_to_prompting?(t()) :: boolean()
  def should_fallback_to_prompting?(%__MODULE__{} = state) do
    state.consecutive_denials >= @max_consecutive or
      state.total_denials >= @max_total
  end

  @doc "Returns the maximum consecutive denials allowed before fallback."
  @spec max_consecutive() :: non_neg_integer()
  def max_consecutive, do: @max_consecutive

  @doc "Returns the maximum total denials allowed before fallback."
  @spec max_total() :: non_neg_integer()
  def max_total, do: @max_total
end
