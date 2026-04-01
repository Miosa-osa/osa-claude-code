defmodule ClaudeCode.Utils.Settings.Mdm.RawRead do
  @moduledoc """
  Minimal module for firing MDM subprocess reads without blocking the main
  process.

  Mirrors `mdm/rawRead.ts`.  Two usage patterns:

  1. **Startup** — `start_mdm_raw_read/0` fires during application startup;
     results are consumed later via `get_mdm_raw_read_result/0`.
  2. **Poll / fallback** — `fire_raw_read/0` creates a fresh Task on demand.

  Raw output is parsed by `Mdm.Settings` via `consume_raw_read_result/1`.
  """

  alias ClaudeCode.Utils.Settings.Mdm.Constants

  @type raw_read_result :: %{
          plist_stdouts: [%{stdout: String.t(), label: String.t()}] | nil,
          hklm_stdout: String.t() | nil,
          hkcu_stdout: String.t() | nil
        }

  # Agent/persistent-term key for the startup task
  @pt_key {__MODULE__, :startup_result}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Fire raw subprocess reads for MDM settings and return the raw output.

  * macOS: spawns `plutil` for each plist path in parallel, picks the first
    success (highest priority wins).
  * Windows: spawns `reg query` for HKLM and HKCU in parallel.
  * Linux: returns empty immediately (no MDM equivalent).
  """
  @spec fire_raw_read() :: {:ok, raw_read_result()} | {:error, term()}
  def fire_raw_read do
    case :os.type() do
      {:unix, :darwin} ->
        read_macos_plist()

      {:win32, _} ->
        read_windows_registry()

      _ ->
        {:ok, %{plist_stdouts: nil, hklm_stdout: nil, hkcu_stdout: nil}}
    end
  end

  @doc """
  Fire the startup raw read asynchronously once.  Results are stored in a
  persistent term and retrieved via `get_mdm_raw_read_result/0`.
  """
  @spec start_mdm_raw_read() :: :ok
  def start_mdm_raw_read do
    if :persistent_term.get(@pt_key, nil) == nil do
      task = Task.async(fn -> fire_raw_read() end)
      :persistent_term.put(@pt_key, task)
    end

    :ok
  end

  @doc """
  Await and return the startup raw-read result.  Returns `nil` if
  `start_mdm_raw_read/0` was never called.
  """
  @spec get_mdm_raw_read_result() :: raw_read_result() | nil
  def get_mdm_raw_read_result do
    case :persistent_term.get(@pt_key, nil) do
      nil ->
        nil

      %Task{} = task ->
        timeout = Constants.mdm_subprocess_timeout_ms() + 1_000

        case Task.yield(task, timeout) || Task.shutdown(task) do
          {:ok, {:ok, result}} -> result
          _ -> nil
        end

      result when is_map(result) ->
        result
    end
  end

  @doc "Clear the cached startup result (for testing)."
  @spec reset_for_testing() :: :ok
  def reset_for_testing do
    :persistent_term.erase(@pt_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Platform implementations
  # ---------------------------------------------------------------------------

  defp read_macos_plist do
    timeout = Constants.mdm_subprocess_timeout_ms()
    plist_paths = Constants.get_macos_plist_paths()

    tasks =
      Enum.map(plist_paths, fn %{path: path, label: label} ->
        Task.async(fn ->
          if File.exists?(path) do
            case exec_file(Constants.plutil_path(), Constants.plutil_args_prefix() ++ [path], timeout) do
              {:ok, stdout} when stdout != "" ->
                %{stdout: stdout, label: label, ok: true}

              _ ->
                %{stdout: "", label: label, ok: false}
            end
          else
            %{stdout: "", label: label, ok: false}
          end
        end)
      end)

    results = Task.await_many(tasks, timeout + 500)
    winner = Enum.find(results, fn r -> r.ok end)

    stdouts =
      case winner do
        nil -> []
        w -> [%{stdout: w.stdout, label: w.label}]
      end

    {:ok, %{plist_stdouts: stdouts, hklm_stdout: nil, hkcu_stdout: nil}}
  end

  defp read_windows_registry do
    timeout = Constants.mdm_subprocess_timeout_ms()

    hklm_task =
      Task.async(fn ->
        exec_file("reg", [
          "query",
          Constants.windows_registry_key_path_hklm(),
          "/v",
          Constants.windows_registry_value_name()
        ], timeout)
      end)

    hkcu_task =
      Task.async(fn ->
        exec_file("reg", [
          "query",
          Constants.windows_registry_key_path_hkcu(),
          "/v",
          Constants.windows_registry_value_name()
        ], timeout)
      end)

    [hklm_result, hkcu_result] = Task.await_many([hklm_task, hkcu_task], timeout + 500)

    hklm_stdout =
      case hklm_result do
        {:ok, out} -> out
        _ -> nil
      end

    hkcu_stdout =
      case hkcu_result do
        {:ok, out} -> out
        _ -> nil
      end

    {:ok, %{plist_stdouts: nil, hklm_stdout: hklm_stdout, hkcu_stdout: hkcu_stdout}}
  end

  # ---------------------------------------------------------------------------
  # Subprocess helper
  # ---------------------------------------------------------------------------

  defp exec_file(cmd, args, timeout_ms) do
    opts = [stderr_to_stdout: true, timeout: timeout_ms]

    try do
      case System.cmd(cmd, args, opts) do
        {output, 0} -> {:ok, output}
        {_output, _code} -> {:error, :nonzero}
      end
    rescue
      e -> {:error, e}
    catch
      :exit, _ -> {:error, :timeout}
    end
  end
end
