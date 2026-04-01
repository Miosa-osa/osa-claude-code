defmodule ClaudeCode.Utils.ComputerUse.InputLoader do
  @moduledoc """
  Process-lifetime loader for the `@ant/computer-use-input` native module.

  Ported from: src/utils/computerUse/inputLoader.ts

  ## Background

  The `key()`/`keys()` functions in the original package dispatch work to
  `DispatchQueue.main` via `dispatch2::run_on_main`, then block on a channel.
  Under libuv (Node/Bun) the main queue never drains and the promise hangs.
  The executor wraps these calls in `DrainRunLoop.drain_run_loop/1`.

  ## Elixir port

  Provides the same process-cached singleton pattern. The actual NAPI module is
  replaced by a NIF or Port-based binding (`ClaudeCode.Native.ComputerUseInput`)
  when available; otherwise a Stub is used so the codebase compiles everywhere.
  """

  @type api :: module() | map()

  @cache_key :cu_input_loaded

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Load and return the computer-use input API.

  Raises on unsupported platforms (non-macOS) or when the native module is
  absent and the platform would require it.

  Cached for the process lifetime.
  """
  @spec require_computer_use_input() :: api()
  def require_computer_use_input do
    case Process.get(@cache_key) do
      nil ->
        api = load_module()
        Process.put(@cache_key, api)
        api

      cached ->
        cached
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp load_module do
    nif_module = :"Elixir.ClaudeCode.Native.ComputerUseInput"

    if Code.ensure_loaded?(nif_module) do
      nif_module
    else
      if :os.type() != {:unix, :darwin} do
        raise RuntimeError, "@ant/computer-use-input is not supported on this platform"
      end

      __MODULE__.Stub
    end
  end

  # ---------------------------------------------------------------------------
  # Stub
  # ---------------------------------------------------------------------------

  defmodule Stub do
    @moduledoc false

    def key(_key_name), do: {:error, :unsupported}
    def keys(_key_names), do: {:error, :unsupported}
    def mouse_move(_x, _y), do: {:error, :unsupported}
    def mouse_click(_button), do: {:error, :unsupported}
    def mouse_scroll(_x, _y, _dx, _dy), do: {:error, :unsupported}
    def type_text(_text), do: {:error, :unsupported}
    def is_supported?, do: false
  end
end
