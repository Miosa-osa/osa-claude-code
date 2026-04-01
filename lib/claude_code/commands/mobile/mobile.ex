defmodule ClaudeCode.Commands.Mobile do
  @moduledoc """
  /mobile command — display QR codes for installing the Claude mobile apps.

  Ported from: src/commands/mobile/mobile.tsx

  The TS source renders a `<MobileQRCode>` component that generates QR codes
  for the iOS App Store and Google Play Store URLs and lets the user switch
  between platforms with Tab/arrow keys. This Elixir port returns the URLs
  and QR code text for both platforms so a TUI layer can render them.

  ## App Store URLs

  - iOS: https://apps.apple.com/app/claude-by-anthropic/id6473753684
  - Android: https://play.google.com/store/apps/details?id=com.anthropic.claude

  ## QR code generation

  QR code generation uses the optional `qrcode` Elixir library. When it is
  not available, the raw URLs are returned so the user can scan them
  manually.
  """

  @platforms %{
    ios: %{url: "https://apps.apple.com/app/claude-by-anthropic/id6473753684"},
    android: %{url: "https://play.google.com/store/apps/details?id=com.anthropic.claude"}
  }

  # ── Types ─────────────────────────────────────────────────────────────────

  @type platform_info :: %{
          url: String.t(),
          qr_code: String.t() | nil
        }

  @type result :: %{
          ios: platform_info(),
          android: platform_info()
        }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Return URLs and QR codes for both mobile platforms.
  """
  @spec call() :: {:ok, result()}
  def call do
    {:ok,
     %{
       ios: platform_info(:ios),
       android: platform_info(:android)
     }}
  end

  @doc """
  Return info for a specific platform.
  """
  @spec get_platform(:ios | :android) :: {:ok, platform_info()} | {:error, :unknown_platform}
  def get_platform(platform) when platform in [:ios, :android] do
    {:ok, platform_info(platform)}
  end

  def get_platform(_), do: {:error, :unknown_platform}

  # ── Private ──────────────────────────────────────────────────────────────

  defp platform_info(platform) do
    url = get_in(@platforms, [platform, :url])

    %{
      url: url,
      qr_code: generate_qr(url)
    }
  end

  defp generate_qr(url) do
    # Use the :qrcode library if available; fall back to nil gracefully.
    case Code.ensure_loaded(:qrcode) do
      {:module, :qrcode} ->
        # :qrcode returns a binary matrix; convert to UTF-8 block characters.
        url
        |> :qrcode.encode()
        |> qr_to_utf8()

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp qr_to_utf8(qr_data) when is_map(qr_data) do
    # Minimal rendering: use full-block (\u2588) for dark modules, space for light.
    modules = Map.get(qr_data, :matrix, [])

    modules
    |> Enum.map(fn row ->
      row
      |> Enum.map(fn
        1 -> "\u2588\u2588"
        _ -> "  "
      end)
      |> Enum.join()
    end)
    |> Enum.join("\n")
  end

  defp qr_to_utf8(_), do: nil
end
