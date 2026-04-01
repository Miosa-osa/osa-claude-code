defmodule ClaudeCode.Commands.ExtraUsage do
  @moduledoc """
  `/extra-usage` — configure extra usage to keep working when limits are hit.

  Ported from:
    src/commands/extra-usage/index.ts
    src/commands/extra-usage/extra-usage-core.ts
    src/commands/extra-usage/extra-usage-noninteractive.ts

  ## Behaviour

  The command is gated behind `DISABLE_EXTRA_USAGE_COMMAND` and the
  `isOverageProvisioningAllowed()` auth check. When enabled it guides the
  user through one of three flows depending on their account type:

  ### Team / Enterprise users without billing access (non-admins)

  1. Fetch utilisation to check if extra usage is already unlimited.
     If so, return an informational message — no action needed.
  2. Check admin request eligibility. If the user is not allowed to
     request, return a "contact your admin" message.
  3. Check for existing pending or dismissed admin requests. If one
     already exists, inform the user.
  4. Otherwise, create a new `limit_increase` admin request and confirm.

  ### Everyone else (direct billing access)

  Open the claude.ai billing settings page:
  - Team/Enterprise: `https://claude.ai/admin-settings/usage`
  - Individual:      `https://claude.ai/settings/usage`

  ## Availability

  * Enabled when `DISABLE_EXTRA_USAGE_COMMAND` is not truthy **and**
    `Auth.overage_provisioning_allowed?/0` returns `true`.
  * Hidden for the help listing in non-interactive sessions (the
    `extra-usage` slot is registered twice — once for interactive and
    once for `--print` / piped output with `supportsNonInteractive: true`).
  """

  require Logger

  alias ClaudeCode.Services.API.AdminRequests
  alias ClaudeCode.Services.API.OverageGrant
  alias ClaudeCode.Services.API.Usage
  alias ClaudeCode.Utils.Auth

  # ── Types ─────────────────────────────────────────────────────────────────

  @type result ::
          {:message, String.t()}
          | {:browser_opened, %{url: String.t(), opened: boolean()}}

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: "extra-usage"

  @spec description() :: String.t()
  def description, do: "Configure extra usage to keep working when limits are hit"

  @doc "Returns `true` when extra usage provisioning is available."
  @spec enabled?() :: boolean()
  def enabled? do
    not env_disabled?() and Auth.overage_provisioning_allowed?()
  end

  @doc "Hidden in non-interactive sessions (handled by the noninteractive variant)."
  @spec hidden?() :: boolean()
  def hidden?, do: false

  # ── Execution ─────────────────────────────────────────────────────────────

  @doc """
  Execute the extra-usage command.

  Returns `{:ok, text}` with a message for the user or `{:error, reason}`.
  """
  @spec call(String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def call(_args \\ nil) do
    unless enabled?() do
      {:error, "The extra-usage command is not available."}
    else
      case run_extra_usage() do
        {:message, text} ->
          {:ok, text}

        {:browser_opened, %{opened: true, url: url}} ->
          {:ok, "Browser opened to manage extra usage. If it didn't open, visit: #{url}"}

        {:browser_opened, %{opened: false, url: url}} ->
          {:ok, "Please visit #{url} to manage extra usage."}
      end
    end
  end

  # ── Core Logic ────────────────────────────────────────────────────────────

  @doc """
  Run the extra-usage flow and return a result.

  Mirrors `runExtraUsage()` from `extra-usage-core.ts`.
  """
  @spec run_extra_usage() :: result()
  def run_extra_usage do
    # Mark first visit in global config
    ensure_visited_flag_set()

    # Invalidate the overage credit grant cache so the next read is fresh
    OverageGrant.invalidate_cache()

    subscription_type = Auth.get_subscription_type()
    is_team_or_enterprise = subscription_type in [:team, :enterprise]
    has_billing_access = Auth.has_claude_ai_billing_access?()

    if not has_billing_access and is_team_or_enterprise do
      handle_non_admin_team_flow()
    else
      open_billing_page(is_team_or_enterprise)
    end
  end

  # ── Non-admin team/enterprise flow ────────────────────────────────────────

  @spec handle_non_admin_team_flow() :: result()
  defp handle_non_admin_team_flow do
    # Step 1: check if extra usage is already unlimited
    extra_usage = fetch_extra_usage()

    if extra_usage_unlimited?(extra_usage) do
      {:message, "Your organization already has unlimited extra usage. No request needed."}
    else
      handle_admin_request_flow(extra_usage)
    end
  end

  @spec handle_admin_request_flow(map() | nil) :: result()
  defp handle_admin_request_flow(extra_usage) do
    # Step 2: check eligibility
    case check_eligibility() do
      {:not_allowed} ->
        {:message, "Please contact your admin to manage extra usage settings."}

      _ ->
        handle_pending_or_create(extra_usage)
    end
  end

  @spec handle_pending_or_create(map() | nil) :: result()
  defp handle_pending_or_create(extra_usage) do
    # Step 3: check for existing requests
    case fetch_pending_requests() do
      {:has_pending} ->
        {:message, "You have already submitted a request for extra usage to your admin."}

      _ ->
        create_admin_request(extra_usage)
    end
  end

  @spec create_admin_request(map() | nil) :: result()
  defp create_admin_request(extra_usage) do
    case AdminRequests.create(%{request_type: "limit_increase", details: nil}) do
      {:ok, _} ->
        message =
          if extra_usage && Map.get(extra_usage, :is_enabled) do
            "Request sent to your admin to increase extra usage."
          else
            "Request sent to your admin to enable extra usage."
          end

        {:message, message}

      {:error, reason} ->
        Logger.error("[ExtraUsage] Failed to create admin request: #{inspect(reason)}")
        {:message, "Please contact your admin to manage extra usage settings."}
    end
  end

  # ── Browser open ──────────────────────────────────────────────────────────

  @spec open_billing_page(boolean()) :: result()
  defp open_billing_page(is_team_or_enterprise) do
    url =
      if is_team_or_enterprise do
        "https://claude.ai/admin-settings/usage"
      else
        "https://claude.ai/settings/usage"
      end

    case open_browser(url) do
      {:ok, true} ->
        {:browser_opened, %{url: url, opened: true}}

      _ ->
        {:browser_opened, %{url: url, opened: false}}
    end
  end

  # ── Helpers ───────────────────────────────────────────────────────────────

  @spec fetch_extra_usage() :: map() | nil
  defp fetch_extra_usage do
    case Usage.fetch_utilization() do
      {:ok, utilization} ->
        Map.get(utilization || %{}, :extra_usage)

      {:error, reason} ->
        Logger.error("[ExtraUsage] Failed to fetch utilization: #{inspect(reason)}")
        nil
    end
  rescue
    e ->
      Logger.error("[ExtraUsage] Exception fetching utilization: #{Exception.message(e)}")
      nil
  end

  @spec extra_usage_unlimited?(map() | nil) :: boolean()
  defp extra_usage_unlimited?(nil), do: false

  defp extra_usage_unlimited?(extra_usage) do
    Map.get(extra_usage, :is_enabled, false) == true and
      Map.get(extra_usage, :monthly_limit) == nil
  end

  @spec check_eligibility() :: {:allowed} | {:not_allowed} | {:error}
  defp check_eligibility do
    case AdminRequests.check_eligibility("limit_increase") do
      {:ok, eligibility} ->
        if Map.get(eligibility || %{}, :is_allowed) == false do
          {:not_allowed}
        else
          {:allowed}
        end

      {:error, reason} ->
        Logger.error("[ExtraUsage] Eligibility check failed: #{inspect(reason)}")
        # Fall through to create — the server will enforce if necessary
        {:error}
    end
  rescue
    e ->
      Logger.error("[ExtraUsage] Exception checking eligibility: #{Exception.message(e)}")
      {:error}
  end

  @spec fetch_pending_requests() :: {:has_pending} | {:none} | {:error}
  defp fetch_pending_requests do
    case AdminRequests.get_my_requests("limit_increase", ["pending", "dismissed"]) do
      {:ok, requests} when is_list(requests) and length(requests) > 0 ->
        {:has_pending}

      {:ok, _} ->
        {:none}

      {:error, reason} ->
        Logger.error("[ExtraUsage] Failed to fetch admin requests: #{inspect(reason)}")
        {:error}
    end
  rescue
    e ->
      Logger.error("[ExtraUsage] Exception fetching requests: #{Exception.message(e)}")
      {:error}
  end

  @spec open_browser(String.t()) :: {:ok, boolean()} | {:error, term()}
  defp open_browser(url) do
    cmd =
      case :os.type() do
        {:unix, :darwin} -> {"open", [url]}
        {:unix, _} -> {"xdg-open", [url]}
        {:win32, _} -> {"cmd", ["/c", "start", url]}
        _ -> nil
      end

    case cmd do
      nil ->
        {:error, :unsupported_os}

      {executable, args} ->
        case System.cmd(executable, args, stderr_to_stdout: true) do
          {_, 0} -> {:ok, true}
          {output, code} ->
            Logger.warning("[ExtraUsage] Browser open failed (#{code}): #{output}")
            {:ok, false}
        end
    end
  rescue
    e ->
      Logger.error("[ExtraUsage] open_browser raised: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  @spec ensure_visited_flag_set() :: :ok
  defp ensure_visited_flag_set do
    config = ClaudeCode.Utils.Config.get_global_config()

    unless Map.get(config, :has_visited_extra_usage) do
      ClaudeCode.Utils.Config.save_global_config(fn prev ->
        Map.put(prev, :has_visited_extra_usage, true)
      end)
    end

    :ok
  end

  @spec env_disabled?() :: boolean()
  defp env_disabled? do
    val = System.get_env("DISABLE_EXTRA_USAGE_COMMAND", "")
    val in ["1", "true", "yes", "on"]
  end
end
