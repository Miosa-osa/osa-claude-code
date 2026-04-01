defmodule ClaudeCode.Services.InternalLogging do
  @moduledoc """
  Internal (Anthropic-employee-only) structured logging utilities.

  Logs detailed context about the tool-permission environment to an internal
  analytics sink. Active only when `USER_TYPE=ant` is set in the environment.

  ## Functions

  - `log_permission_context_for_ants/2` — logs the full `ToolPermissionContext`
    along with Kubernetes namespace and OCI container ID metadata. The
    `moment` argument distinguishes between startup-time initialisation and
    post-query summaries so downstream analysis can correlate the two events.

  - `get_kubernetes_namespace/0` — returns the current namespace from the
    Kubernetes service account token file. Returns `nil` on laptops,
    `"namespace not found"` when running in a container without the file.

  - `get_container_id/0` — returns the OCI container ID by parsing
    `/proc/self/mountinfo`. Returns `nil` on non-container hosts.

  All three functions are memoized within the process lifetime because the
  namespace and container ID do not change at runtime.

  Ported from: src/services/internalLogging.ts
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Types ─────────────────────────────────────────────────────────────────

  @type moment :: :summary | :initialization

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Log the current tool-permission context for Anthropic-internal analysis.

  No-op when `USER_TYPE` is not `"ant"`.
  """
  @spec log_permission_context_for_ants(
          tool_permission_context :: map() | nil,
          moment :: moment()
        ) :: :ok
  def log_permission_context_for_ants(tool_permission_context, moment)
      when moment in [:summary, :initialization] do
    unless System.get_env("USER_TYPE") == "ant" do
      :ok
    else
      namespace = get_kubernetes_namespace()
      container_id = get_container_id()

      context_json =
        case Jason.encode(tool_permission_context) do
          {:ok, str} -> str
          _ -> inspect(tool_permission_context)
        end

      Analytics.log_event("tengu_internal_record_permission_context", %{
        moment: to_string(moment),
        namespace: namespace,
        tool_permission_context: context_json,
        container_id: container_id
      })

      :ok
    end
  end

  @doc """
  Return the current Kubernetes namespace, or `nil` on non-Kubernetes hosts.

  Reads `/var/run/secrets/kubernetes.io/serviceaccount/namespace`.
  Result is cached for the lifetime of the process (in the process
  dictionary, matching the `memoize` behaviour of the TS original).

  Returns:
  - `nil` when `USER_TYPE` is not `"ant"`
  - `nil` on laptops / local development
  - `"namespace not found"` when the serviceaccount directory is absent
  - the namespace string (e.g. `"default"`, `"ts"`) on devboxes
  """
  @spec get_kubernetes_namespace() :: String.t() | nil
  def get_kubernetes_namespace do
    unless System.get_env("USER_TYPE") == "ant" do
      nil
    else
      case Process.get(:__kubernetes_namespace__) do
        :not_cached ->
          nil

        cached when not is_nil(cached) ->
          cached

        nil ->
          result = read_kubernetes_namespace()
          Process.put(:__kubernetes_namespace__, result || :not_cached)
          result
      end
    end
  end

  @doc """
  Return the OCI container ID, or `nil` on non-container hosts.

  Parses `/proc/self/mountinfo` for Docker or containerd container IDs.
  Result is cached for the lifetime of the process.

  Returns:
  - `nil` when `USER_TYPE` is not `"ant"`
  - `nil` on laptops / non-Linux hosts
  - `"container ID not found"` when `/proc/self/mountinfo` is unreadable
  - `"container ID not found in mountinfo"` when no ID is found in the file
  - a 64-character hex string on containerised hosts
  """
  @spec get_container_id() :: String.t() | nil
  def get_container_id do
    unless System.get_env("USER_TYPE") == "ant" do
      nil
    else
      case Process.get(:__container_id__) do
        :not_cached ->
          nil

        cached when not is_nil(cached) ->
          cached

        nil ->
          result = read_container_id()
          Process.put(:__container_id__, result || :not_cached)
          result
      end
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp read_kubernetes_namespace do
    namespace_path = "/var/run/secrets/kubernetes.io/serviceaccount/namespace"

    case File.read(namespace_path) do
      {:ok, content} ->
        String.trim(content)

      {:error, :enoent} ->
        "namespace not found"

      {:error, _} ->
        "namespace not found"
    end
  end

  defp read_container_id do
    mountinfo_path = "/proc/self/mountinfo"

    case File.read(mountinfo_path) do
      {:ok, content} ->
        # Pattern to match both Docker and containerd/CRI-O container IDs:
        # Docker:     /docker/containers/<64-char-hex>
        # Containerd: /sandboxes/<64-char-hex>
        pattern = Regex.compile!("(?:/docker/containers/|/sandboxes/)([0-9a-f]{64})")

        case Regex.run(pattern, content, capture: :all_but_first) do
          [id] -> id
          _ -> "container ID not found in mountinfo"
        end

      {:error, :enoent} ->
        "container ID not found"

      {:error, _} ->
        "container ID not found"
    end
  end
end
