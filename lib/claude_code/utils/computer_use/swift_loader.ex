defmodule ClaudeCode.Utils.ComputerUse.SwiftLoader do
  @moduledoc """
  Process-lifetime loader for the `@ant/computer-use-swift` native module.

  Ported from: src/utils/computerUse/swiftLoader.ts

  ## Background

  The four `@MainActor` methods (`captureExcluding`, `captureRegion`,
  `apps.listInstalled`, `resolvePrepareCapture`) dispatch to
  `DispatchQueue.main`. Call sites wrap these in `DrainRunLoop.drain_run_loop/1`
  to drain the main queue.

  ## Elixir port

  Elixir doesn't use NAPI modules. This module provides a stub API surface
  that matches the TypeScript shape and can be swapped for a real NIF/Port-based
  implementation when the native binding is available.

  The module is macOS-only. Calling `require_computer_use_swift/0` on a
  non-macOS platform raises `RuntimeError`.
  """

  @type api :: module() | map()

  # Process dictionary key for the loaded module reference
  @cache_key :cu_swift_loaded

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Load and return the computer-use Swift API.

  Raises if not on macOS or if the native module is unavailable.
  Cached for the process lifetime.
  """
  @spec require_computer_use_swift() :: api()
  def require_computer_use_swift do
    unless :os.type() == {:unix, :darwin} do
      raise RuntimeError, "@ant/computer-use-swift is macOS-only"
    end

    case Process.get(@cache_key) do
      nil ->
        api = load_native_module()
        Process.put(@cache_key, api)
        api

      cached ->
        cached
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  # Attempt to load the NIF/Port based native binding.
  # Falls back to a stub module when unavailable so the rest of the codebase
  # can compile on non-macOS.
  defp load_native_module do
    nif_module = :"Elixir.ClaudeCode.Native.ComputerUseSwift"

    if Code.ensure_loaded?(nif_module) do
      nif_module
    else
      __MODULE__.Stub
    end
  end

  # ---------------------------------------------------------------------------
  # Stub implementation — used on non-macOS and when native module is absent
  # ---------------------------------------------------------------------------

  defmodule Stub do
    @moduledoc false

    def capture_excluding(_bundle_ids), do: {:error, :unsupported}
    def capture_region(_rect), do: {:error, :unsupported}
    def resolve_prepare_capture(_opts), do: {:error, :unsupported}

    def list_installed_apps, do: {:ok, []}

    def drain_main_run_loop, do: :ok

    def hotkey, do: __MODULE__.HotkeyStub
    def tcc, do: __MODULE__.TccStub

    defmodule HotkeyStub do
      @moduledoc false
      def register_escape(_callback), do: false
      def unregister, do: :ok
      def notify_expected_escape, do: :ok
    end

    defmodule TccStub do
      @moduledoc false
      def check_accessibility, do: false
      def check_screen_recording, do: false
    end
  end
end
