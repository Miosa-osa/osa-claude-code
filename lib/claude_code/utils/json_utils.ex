defmodule ClaudeCode.Utils.JsonUtils do
  @moduledoc """
  JSON and JSONL parsing helpers with BOM stripping and error resilience.

  Ported from: src/utils/json.ts

  ## Overview

  Provides `safe_parse_json/2` for error-safe JSON parsing, `parse_jsonl/1`
  for JSONL (newline-delimited JSON) parsing, and `read_jsonl_file/1` for
  reading large JSONL files efficiently.

  All functions skip malformed input gracefully rather than raising.

  ## Key Functions

    * `safe_parse_json/2` — Parses a JSON string, returning `nil` on error.
    * `parse_jsonl/1` — Parses a JSONL string or binary, skipping bad lines.
    * `read_jsonl_file/1` — Reads and parses a JSONL file (tails last 100 MB).
    * `add_item_to_jsonc_array/2` — Appends an item to a JSON(C) array string.
  """

  @max_jsonl_read_bytes 100 * 1024 * 1024  # 100 MB

  # ---------------------------------------------------------------------------
  # JSON parsing
  # ---------------------------------------------------------------------------

  @doc """
  Parses `json` (a string) returning the decoded term on success, or `nil`
  when the input is blank, `nil`, or malformed.

  ## Examples

      iex> ClaudeCode.Utils.JsonUtils.safe_parse_json(~S({"a":1}))
      %{"a" => 1}

      iex> ClaudeCode.Utils.JsonUtils.safe_parse_json("not json")
      nil

      iex> ClaudeCode.Utils.JsonUtils.safe_parse_json(nil)
      nil
  """
  @spec safe_parse_json(String.t() | nil, boolean()) :: term()
  def safe_parse_json(json, _log_errors \\ true)
  def safe_parse_json(nil, _), do: nil
  def safe_parse_json("", _), do: nil

  def safe_parse_json(json, _log_errors) when is_binary(json) do
    stripped = strip_bom(json)

    case Jason.decode(stripped) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # JSONL parsing
  # ---------------------------------------------------------------------------

  @doc """
  Parses JSONL data from `data` (a string or binary), skipping malformed lines.

  Returns a list of decoded terms in input order.

  ## Examples

      iex> ClaudeCode.Utils.JsonUtils.parse_jsonl(~s({"a":1}\\n{"b":2}))
      [%{"a" => 1}, %{"b" => 2}]
  """
  @spec parse_jsonl(String.t() | binary()) :: [term()]
  def parse_jsonl(data) when is_binary(data) do
    data
    |> strip_bom()
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      trimmed = String.trim(line)

      if trimmed == "" do
        []
      else
        case Jason.decode(trimmed) do
          {:ok, value} -> [value]
          {:error, _} -> []
        end
      end
    end)
  end

  @doc """
  Reads and parses a JSONL file at `file_path`.

  For files larger than 100 MB, reads and parses only the last 100 MB,
  skipping the first (potentially partial) line.

  Returns `{:ok, [term()]}` or `{:error, reason}`.
  """
  @spec read_jsonl_file(String.t()) :: {:ok, [term()]} | {:error, term()}
  def read_jsonl_file(file_path) when is_binary(file_path) do
    with {:ok, %{size: size}} <- File.stat(file_path) do
      if size <= @max_jsonl_read_bytes do
        case File.read(file_path) do
          {:ok, content} -> {:ok, parse_jsonl(content)}
          {:error, reason} -> {:error, reason}
        end
      else
        read_jsonl_tail(file_path, size)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # JSONC array manipulation
  # ---------------------------------------------------------------------------

  @doc """
  Appends `new_item` to a JSON array string `content`, preserving existing
  content and formatting where possible.

  If `content` is empty or blank, returns a new single-element array.
  If `content` is not a valid JSON array, replaces it with `[new_item]`.

  Returns the modified JSON string.
  """
  @spec add_item_to_jsonc_array(String.t(), term()) :: String.t()
  def add_item_to_jsonc_array(content, new_item) do
    if is_nil(content) or String.trim(content || "") == "" do
      Jason.encode!([new_item], pretty: true)
    else
      stripped = strip_bom(content)

      case Jason.decode(stripped) do
        {:ok, list} when is_list(list) ->
          Jason.encode!(list ++ [new_item], pretty: true)

        _ ->
          Jason.encode!([new_item], pretty: true)
      end
    end
  rescue
    _ -> Jason.encode!([new_item], pretty: true)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec strip_bom(binary()) :: binary()
  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(<<0xFF, 0xFE, rest::binary>>), do: rest
  defp strip_bom(<<0xFE, 0xFF, rest::binary>>), do: rest
  defp strip_bom(data), do: data

  @spec read_jsonl_tail(String.t(), non_neg_integer()) :: {:ok, [term()]} | {:error, term()}
  defp read_jsonl_tail(file_path, size) do
    offset = size - @max_jsonl_read_bytes

    with {:ok, fd} <- File.open(file_path, [:read, :binary]),
         :ok <- :file.position(fd, offset),
         {:ok, data} <- IO.binread(fd, @max_jsonl_read_bytes) |> wrap_read_result() do
      File.close(fd)

      # Skip the first (potentially partial) line
      result =
        case :binary.match(data, "\n") do
          {pos, _} ->
            rest = binary_part(data, pos + 1, byte_size(data) - pos - 1)
            parse_jsonl(rest)

          :nomatch ->
            parse_jsonl(data)
        end

      {:ok, result}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @spec wrap_read_result(binary() | :eof) :: {:ok, binary()} | {:error, :eof}
  defp wrap_read_result(:eof), do: {:error, :eof}
  defp wrap_read_result(data) when is_binary(data), do: {:ok, data}
end
