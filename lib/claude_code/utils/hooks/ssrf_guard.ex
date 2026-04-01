defmodule ClaudeCode.Utils.Hooks.SsrfGuard do
  use Bitwise
  @moduledoc """
  SSRF guard for HTTP hooks.

  Ported from: src/utils/hooks/ssrfGuard.ts

  Blocks private, link-local, and other non-routable address ranges to prevent
  project-configured HTTP hooks from reaching cloud metadata endpoints
  (169.254.169.254) or internal infrastructure.

  ## Allowed

  - `127.0.0.0/8` — loopback (local dev policy servers)
  - `::1` — IPv6 loopback

  ## Blocked IPv4

  | Range              | Description                              |
  |--------------------|------------------------------------------|
  | `0.0.0.0/8`        | "this" network                           |
  | `10.0.0.0/8`       | private                                  |
  | `100.64.0.0/10`    | shared address space / CGNAT             |
  | `169.254.0.0/16`   | link-local (cloud metadata)              |
  | `172.16.0.0/12`    | private                                  |
  | `192.168.0.0/16`   | private                                  |

  ## Blocked IPv6

  | Range              | Description                              |
  |--------------------|------------------------------------------|
  | `::`               | unspecified                              |
  | `fc00::/7`         | unique local                             |
  | `fe80::/10`        | link-local                               |
  | `::ffff:<v4>`      | IPv4-mapped in a blocked range           |

  ## DNS resolution

  `ssrf_guarded_lookup/1` resolves a hostname via `:inet.getaddrs/2` and
  validates all returned addresses.  IP literals are validated directly
  without a DNS round-trip.  Returns `{:ok, address}` or `{:error, reason}`.

  When a global proxy or the sandbox network proxy is in use, the guard should
  be bypassed for the target host since the proxy performs DNS resolution.
  """

  require Logger

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Returns `true` if the address is in a range that HTTP hooks should not reach.
  """
  @spec blocked_address?(String.t()) :: boolean()
  def blocked_address?(address) do
    cond do
      ipv4?(address) -> blocked_v4?(address)
      ipv6?(address) -> blocked_v6?(address)
      true -> false
    end
  end

  @doc """
  Resolves a hostname, validates all resulting IP addresses, and returns the
  first valid address or an error if any address is blocked.

  Returns `{:ok, address_string}` or `{:error, reason_string}`.
  """
  @spec ssrf_guarded_lookup(String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def ssrf_guarded_lookup(hostname) do
    # If hostname is already an IP literal, validate it directly
    case classify_ip(hostname) do
      :ipv4 ->
        if blocked_address?(hostname) do
          {:error, ssrf_error_message(hostname, hostname)}
        else
          {:ok, hostname}
        end

      :ipv6 ->
        if blocked_address?(hostname) do
          {:error, ssrf_error_message(hostname, hostname)}
        else
          {:ok, hostname}
        end

      :not_ip ->
        case :inet.getaddrs(String.to_charlist(hostname), :inet) do
          {:ok, addrs} ->
            addresses = Enum.map(addrs, &:inet.ntoa/1)

            blocked = Enum.find(addresses, &blocked_address?/1)

            if blocked do
              {:error, ssrf_error_message(hostname, blocked)}
            else
              case addresses do
                [first | _] -> {:ok, first}
                [] -> {:error, "ENOTFOUND #{hostname}"}
              end
            end

          {:error, reason} ->
            {:error, "DNS lookup failed for #{hostname}: #{reason}"}
        end
    end
  end

  # ── Private – IPv4 ───────────────────────────────────────────────────────────

  @spec ipv4?(String.t()) :: boolean()
  defp ipv4?(address) do
    case :inet.parse_ipv4_address(String.to_charlist(address)) do
      {:ok, _} -> true
      _ -> false
    end
  end

  @spec ipv6?(String.t()) :: boolean()
  defp ipv6?(address) do
    case :inet.parse_ipv6_address(String.to_charlist(address)) do
      {:ok, _} -> true
      _ -> false
    end
  end

  @spec classify_ip(String.t()) :: :ipv4 | :ipv6 | :not_ip
  defp classify_ip(address) do
    cond do
      ipv4?(address) -> :ipv4
      ipv6?(address) -> :ipv6
      true -> :not_ip
    end
  end

  @spec blocked_v4?(String.t()) :: boolean()
  defp blocked_v4?(address) do
    case String.split(address, ".") |> Enum.map(&Integer.parse/1) do
      [{a, ""}, {b, ""}, _c, _d] ->
        cond do
          # Loopback explicitly allowed
          a == 127 -> false
          # 0.0.0.0/8
          a == 0 -> true
          # 10.0.0.0/8
          a == 10 -> true
          # 169.254.0.0/16 — link-local, cloud metadata
          a == 169 and b == 254 -> true
          # 172.16.0.0/12
          a == 172 and b >= 16 and b <= 31 -> true
          # 100.64.0.0/10 — shared address space (CGNAT)
          a == 100 and b >= 64 and b <= 127 -> true
          # 192.168.0.0/16
          a == 192 and b == 168 -> true
          true -> false
        end

      _ ->
        false
    end
  end

  @spec blocked_v6?(String.t()) :: boolean()
  defp blocked_v6?(address) do
    lower = String.downcase(address)

    cond do
      # ::1 loopback explicitly allowed
      lower == "::1" -> false
      # :: unspecified
      lower == "::" -> true
      # Check for IPv4-mapped IPv6
      mapped_v4 = extract_mapped_ipv4(lower) ->
        blocked_v4?(mapped_v4)
      # fc00::/7 — unique local addresses (fc00:: through fdff::)
      String.starts_with?(lower, "fc") or String.starts_with?(lower, "fd") -> true
      # fe80::/10 — link-local
      first_hextet_in_range?(lower) -> true
      true -> false
    end
  end

  @spec first_hextet_in_range?(String.t()) :: boolean()
  defp first_hextet_in_range?(lower_addr) do
    case String.split(lower_addr, ":") do
      [first | _] when byte_size(first) == 4 ->
        first >= "fe80" and first <= "febf"

      _ ->
        false
    end
  end

  @spec extract_mapped_ipv4(String.t()) :: String.t() | nil
  defp extract_mapped_ipv4(lower_addr) do
    case expand_ipv6_groups(lower_addr) do
      {:ok, [0, 0, 0, 0, 0, 0xFFFF, g6, g7]} ->
        "#{g6 >>> 8}.#{g6 &&& 0xFF}.#{g7 >>> 8}.#{g7 &&& 0xFF}"

      _ ->
        nil
    end
  end

  @spec expand_ipv6_groups(String.t()) :: {:ok, [non_neg_integer()]} | :error
  defp expand_ipv6_groups(addr) do
    # Handle trailing dotted-decimal IPv4 (e.g. ::ffff:169.254.169.254)
    {addr, tail_hextets} =
      if String.contains?(addr, ".") do
        last_colon = String.length(addr) - 1 - (addr |> String.reverse() |> String.split(":", parts: 2) |> hd() |> String.length())
        v4_part = String.slice(addr, (last_colon + 1)..-1//1)
        rest = String.slice(addr, 0..last_colon)

        with [a, b, c, d] <- String.split(v4_part, ".") |> Enum.map(&Integer.parse/1),
             {a, ""} <- List.first([a]),
             {b, ""} <- List.first([b]),
             {c, ""} <- List.first([c]),
             {d, ""} <- List.first([d]),
             true <- Enum.all?([a, b, c, d], &(&1 >= 0 and &1 <= 255)) do
          {rest, [(a <<< 8) ||| b, (c <<< 8) ||| d]}
        else
          _ -> {addr, []}
        end
      else
        {addr, []}
      end

    target = 8 - length(tail_hextets)

    case String.split(addr, "::") do
      [single] ->
        hex_groups = String.split(single, ":")
        if length(hex_groups) + length(tail_hextets) == 8 do
          parse_hex_groups(hex_groups ++ Enum.map(tail_hextets, &Integer.to_string(&1, 16)), 8)
        else
          :error
        end

      [head_str, tail_str] ->
        head = if head_str == "", do: [], else: String.split(head_str, ":")
        tail = if tail_str == "", do: [], else: String.split(tail_str, ":")
        fill = target - length(head) - length(tail)

        if fill < 0 do
          :error
        else
          all_groups =
            head ++
              List.duplicate("0", fill) ++
              tail ++
              Enum.map(tail_hextets, &Integer.to_string(&1, 16))

          parse_hex_groups(all_groups, 8)
        end

      _ ->
        :error
    end
  end

  @spec parse_hex_groups([String.t()], non_neg_integer()) :: {:ok, [non_neg_integer()]} | :error
  defp parse_hex_groups(groups, expected_count) do
    if length(groups) != expected_count do
      :error
    else
      parsed =
        Enum.map(groups, fn g ->
          case Integer.parse(g, 16) do
            {n, ""} when n >= 0 and n <= 0xFFFF -> {:ok, n}
            _ -> :error
          end
        end)

      if Enum.all?(parsed, &match?({:ok, _}, &1)) do
        {:ok, Enum.map(parsed, fn {:ok, n} -> n end)}
      else
        :error
      end
    end
  end

  @spec ssrf_error_message(String.t(), String.t()) :: String.t()
  defp ssrf_error_message(hostname, address) do
    "HTTP hook blocked: #{hostname} resolves to #{address} (private/link-local address). Loopback (127.0.0.1, ::1) is allowed for local dev."
  end
end
