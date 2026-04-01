defmodule ClaudeCode.Utils.ComputerUse.HostAdapter do
  @moduledoc """
  Process-lifetime singleton `ComputerUseHostAdapter` for the CLI.

  Ported from: src/utils/computerUse/hostAdapter.ts

  ## Overview

  The host adapter wires together the CLI-specific implementations of the
  interfaces the `@ant/computer-use-mcp` package needs:

    * `server_name`           — `"computer-use"`
    * `logger`                — forwards to `Logger` at the appropriate level
    * `executor`              — platform screen-capture / input executor
    * `ensure_os_permissions` — checks macOS TCC permissions
    * `is_disabled`           — delegates to `Gates.chicago_enabled?/0`
    * `get_sub_gates`         — delegates to `Gates.sub_gates/0`
    * `get_auto_unhide_enabled` — always `true` (cleanup unhides at turn end)
    * `crop_raw_patch`        — synchronous pixel-validation crop; returns `nil`
      (skipped — see note below)

  ## `crop_raw_patch`

  The original Cowork adapter uses Electron's synchronous `nativeImage` to
  crop patches; our `image-processor-napi` equivalent is async-only. We return
  `nil` (validation skipped / `PixelCompareResult.skipped`) since the sub-gate
  defaults to `false` anyway.

  ## Caching

  The adapter is built once on first call and cached in the process dictionary.
  """

  alias ClaudeCode.Utils.ComputerUse.Common
  alias ClaudeCode.Utils.ComputerUse.Gates
  alias ClaudeCode.Utils.ComputerUse.SwiftLoader

  @cache_key :cu_host_adapter

  @type t :: %{
          server_name: String.t(),
          is_disabled: (() -> boolean()),
          get_sub_gates: (() -> Gates.sub_gates()),
          get_auto_unhide_enabled: (() -> boolean()),
          ensure_os_permissions: (() -> {:ok, :granted} | {:error, map()}),
          crop_raw_patch: (binary() -> nil),
          logger: module()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Return the process-lifetime host adapter singleton.

  Built lazily on first call; subsequent calls return the cached value.
  """
  @spec get() :: t()
  def get do
    case Process.get(@cache_key) do
      nil ->
        adapter = build()
        Process.put(@cache_key, adapter)
        adapter

      cached ->
        cached
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp build do
    %{
      server_name: Common.computer_use_mcp_server_name(),
      logger: __MODULE__.DebugLogger,
      is_disabled: fn -> not Gates.chicago_enabled?() end,
      get_sub_gates: &Gates.sub_gates/0,
      get_auto_unhide_enabled: fn -> true end,
      ensure_os_permissions: &check_os_permissions/0,
      # Synchronous pixel-validation crop — not supported async-only; skip.
      crop_raw_patch: fn _patch -> nil end
    }
  end

  defp check_os_permissions do
    if :os.type() == {:unix, :darwin} do
      try do
        cu = SwiftLoader.require_computer_use_swift()
        tcc = cu.tcc()

        accessibility = tcc.check_accessibility()
        screen_recording = tcc.check_screen_recording()

        if accessibility and screen_recording do
          {:ok, :granted}
        else
          {:error, %{accessibility: accessibility, screen_recording: screen_recording}}
        end
      rescue
        _ -> {:error, %{accessibility: false, screen_recording: false}}
      end
    else
      {:error, %{accessibility: false, screen_recording: false}}
    end
  end

  # ---------------------------------------------------------------------------
  # Logger
  # ---------------------------------------------------------------------------

  defmodule DebugLogger do
    @moduledoc false

    require Logger

    def silly(msg, args \\ []), do: Logger.debug(format(msg, args))
    def debug(msg, args \\ []), do: Logger.debug(format(msg, args))
    def info(msg, args \\ []), do: Logger.info(format(msg, args))
    def warn(msg, args \\ []), do: Logger.warning(format(msg, args))
    def error(msg, args \\ []), do: Logger.error(format(msg, args))

    defp format(msg, []), do: msg
    defp format(msg, args), do: :io_lib.format(msg, args) |> IO.chardata_to_string()
  end
end
