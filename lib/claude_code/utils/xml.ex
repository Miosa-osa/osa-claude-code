defmodule ClaudeCode.Utils.XML do
  @moduledoc """
  XML/HTML escaping helpers for safe string interpolation.

  Ported from: src/utils/xml.ts

  ## Overview

  Provides minimal XML escaping for inserting untrusted strings into XML/HTML
  element content and attribute values.  These functions do NOT parse or
  generate XML — they only escape special characters.

  ## Key Functions

    * `escape/1` — Escapes `& < >` for element text content.
    * `escape_attr/1` — Also escapes `"` and `'` for attribute values.
  """

  @doc """
  Escapes `&`, `<`, and `>` in `s` for safe use in XML/HTML element text content.

  Use when placing untrusted data between tags: `<tag>{escape(data)}</tag>`.

  ## Examples

      iex> ClaudeCode.Utils.XML.escape("<b>Hello & World</b>")
      "&lt;b&gt;Hello &amp; World&lt;/b&gt;"
  """
  @spec escape(String.t()) :: String.t()
  def escape(s) when is_binary(s) do
    s
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  @doc """
  Escapes `&`, `<`, `>`, `"`, and `'` for safe use in quoted attribute values.

  Use for: `<tag attr="{escape_attr(data)}">`.

  ## Examples

      iex> ClaudeCode.Utils.XML.escape_attr("She said \\"hello\\"")
      "She said &quot;hello&quot;"
  """
  @spec escape_attr(String.t()) :: String.t()
  def escape_attr(s) when is_binary(s) do
    s
    |> escape()
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
