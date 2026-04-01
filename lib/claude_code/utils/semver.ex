defmodule ClaudeCode.Utils.Semver do
  @moduledoc """
  Semantic versioning comparison utilities.

  Ported from: src/utils/semver.ts

  ## Overview

  Provides `gt/2`, `gte/2`, `lt/2`, `lte/2`, `satisfies/2`, and `order/2`
  for comparing semver version strings.

  The Elixir implementation delegates to `Version` from the standard library,
  which supports the full semver 2.0.0 specification.

  ## Usage

      iex> ClaudeCode.Utils.Semver.gt("1.2.0", "1.1.0")
      true

      iex> ClaudeCode.Utils.Semver.satisfies("1.5.0", "~> 1.4")
      true
  """

  @doc """
  Returns true when `a > b`.
  """
  @spec gt(String.t(), String.t()) :: boolean()
  def gt(a, b), do: compare(a, b) == :gt

  @doc """
  Returns true when `a >= b`.
  """
  @spec gte(String.t(), String.t()) :: boolean()
  def gte(a, b), do: compare(a, b) in [:gt, :eq]

  @doc """
  Returns true when `a < b`.
  """
  @spec lt(String.t(), String.t()) :: boolean()
  def lt(a, b), do: compare(a, b) == :lt

  @doc """
  Returns true when `a <= b`.
  """
  @spec lte(String.t(), String.t()) :: boolean()
  def lte(a, b), do: compare(a, b) in [:lt, :eq]

  @doc """
  Returns true when `version` satisfies the given requirement `range`.

  The `range` follows Mix requirement syntax (e.g., `"~> 1.4"`, `">= 2.0.0"`).
  """
  @spec satisfies(String.t(), String.t()) :: boolean()
  def satisfies(version, range) do
    case Version.parse(normalize(version)) do
      {:ok, v} ->
        case Version.parse_requirement(range) do
          {:ok, req} -> Version.match?(v, req)
          :error -> false
        end

      :error ->
        false
    end
  end

  @doc """
  Compares two version strings.

  Returns `-1` when `a < b`, `0` when `a == b`, and `1` when `a > b`.
  """
  @spec order(String.t(), String.t()) :: -1 | 0 | 1
  def order(a, b) do
    case compare(a, b) do
      :lt -> -1
      :eq -> 0
      :gt -> 1
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec compare(String.t(), String.t()) :: :lt | :eq | :gt
  defp compare(a, b) do
    with {:ok, va} <- Version.parse(normalize(a)),
         {:ok, vb} <- Version.parse(normalize(b)) do
      Version.compare(va, vb)
    else
      _ ->
        # Fall back to string comparison for non-semver version strings
        cond do
          a < b -> :lt
          a > b -> :gt
          true -> :eq
        end
    end
  end

  # Normalise a version string to have three components (major.minor.patch)
  # so that strings like "1.2" parse correctly.
  @spec normalize(String.t()) :: String.t()
  defp normalize(version) do
    parts = String.split(version, ".")
    padded = parts ++ List.duplicate("0", max(0, 3 - length(parts)))
    Enum.take(padded, 3) |> Enum.join(".")
  end
end
