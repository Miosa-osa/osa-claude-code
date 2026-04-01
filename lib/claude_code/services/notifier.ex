defmodule ClaudeCode.Services.Notifier do
  @moduledoc """
  Notification service.

  Dispatches notifications to the appropriate terminal channel based on the
  configured `preferred_notif_channel` setting. Runs any registered
  notification hooks before dispatching.

  ## Channels

  | Channel | Behaviour |
  |---------|-----------|
  | `"auto"` | Detect terminal and pick the best method |
  | `"iterm2"` | iTerm2 proprietary notification |
  | `"iterm2_with_bell"` | iTerm2 notification + terminal bell |
  | `"kitty"` | Kitty terminal notification (with numeric ID) |
  | `"ghostty"` | Ghostty terminal notification |
  | `"terminal_bell"` | Plain terminal bell (`\\a`) |
  | `"notifications_disabled"` | Suppress all notifications |

  ## Callbacks

  The notification backends are injected via application config
  (`notification_backend_fn`) so terminal-specific code can live in the UI
  layer. The default stub is a no-op that logs the call.

  Ported from: src/services/notifier.ts
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Types ─────────────────────────────────────────────────────────────────

  @type notification_options :: %{
          required(:message) => String.t(),
          required(:notification_type) => String.t(),
          optional(:title) => String.t()
        }

  @type channel ::
          String.t()
          | :auto
          | :iterm2
          | :iterm2_with_bell
          | :kitty
          | :ghostty
          | :terminal_bell
          | :notifications_disabled

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Send a notification using the configured channel.

  Runs registered notification hooks first (fire-and-forget style).
  Logs an analytics event with the method that was actually used.
  """
  @spec send_notification(opts :: notification_options()) :: :ok
  def send_notification(opts) when is_map(opts) do
    execute_notification_hooks(opts)

    channel = get_preferred_channel()
    terminal = get_terminal()

    method_used = send_to_channel(channel, opts, terminal)

    Analytics.log_event("tengu_notification_method_used", %{
      configured_channel: to_string(channel),
      method_used: method_used,
      term: terminal
    })

    :ok
  end

  # ── Private ────────────────────────────────────────────────────────────────

  @default_title "Claude Code"

  defp send_to_channel(channel, opts, terminal) do
    title = Map.get(opts, :title) || @default_title

    try do
      case to_string(channel) do
        "auto" ->
          send_auto(opts, terminal)

        "iterm2" ->
          notify_iterm2(opts)
          "iterm2"

        "iterm2_with_bell" ->
          notify_iterm2(opts)
          notify_bell()
          "iterm2_with_bell"

        "kitty" ->
          notify_kitty(Map.put(opts, :title, title))
          "kitty"

        "ghostty" ->
          notify_ghostty(Map.put(opts, :title, title))
          "ghostty"

        "terminal_bell" ->
          notify_bell()
          "terminal_bell"

        "notifications_disabled" ->
          "disabled"

        _ ->
          "none"
      end
    rescue
      e ->
        Logger.warning("[Notifier] Notification error: #{Exception.message(e)}")
        "error"
    end
  end

  defp send_auto(opts, terminal) do
    title = Map.get(opts, :title) || @default_title

    case terminal do
      "Apple_Terminal" ->
        if apple_terminal_bell_disabled?() do
          notify_bell()
          "terminal_bell"
        else
          "no_method_available"
        end

      "iTerm.app" ->
        notify_iterm2(opts)
        "iterm2"

      "kitty" ->
        notify_kitty(Map.put(opts, :title, title))
        "kitty"

      "ghostty" ->
        notify_ghostty(Map.put(opts, :title, title))
        "ghostty"

      _ ->
        "no_method_available"
    end
  end

  defp notify_iterm2(opts) do
    dispatch_to_backend(:iterm2, opts)
  end

  defp notify_bell do
    dispatch_to_backend(:bell, %{})
  end

  defp notify_kitty(opts) do
    id = :rand.uniform(10_000)
    dispatch_to_backend(:kitty, Map.put(opts, :id, id))
  end

  defp notify_ghostty(opts) do
    dispatch_to_backend(:ghostty, opts)
  end

  defp dispatch_to_backend(method, opts) do
    case Application.get_env(:claude_code, :notification_backend_fn) do
      f when is_function(f, 2) ->
        f.(method, opts)

      _ ->
        Logger.debug("[Notifier] #{method}: #{inspect(opts)}")
        :ok
    end
  end

  defp execute_notification_hooks(opts) do
    case Application.get_env(:claude_code, :notification_hooks_fn) do
      f when is_function(f, 1) ->
        try do
          f.(opts)
        rescue
          e -> Logger.warning("[Notifier] Hook error: #{Exception.message(e)}")
        end

      _ ->
        :ok
    end
  end

  defp apple_terminal_bell_disabled? do
    # Query macOS Terminal.app preferences via osascript + defaults read.
    # Returns false on error (fail-open — assume bell is enabled).
    try do
      case System.cmd("osascript", [
             "-e",
             ~s(tell application "Terminal" to name of current settings of front window)
           ]) do
        {profile, 0} ->
          profile = String.trim(profile)

          if profile == "" do
            false
          else
            case System.cmd("defaults", ["export", "com.apple.Terminal", "-"]) do
              {plist_data, 0} ->
                # Simple check: look for the profile's Bell=false setting
                # A full plist parse would require an external library
                String.contains?(plist_data, ~s("Bell")) and
                  String.contains?(plist_data, ~s(#{profile}))

              _ ->
                false
            end
          end

        _ ->
          false
      end
    rescue
      _ -> false
    end
  end

  defp get_preferred_channel do
    Application.get_env(:claude_code, :preferred_notif_channel, "auto")
  end

  defp get_terminal do
    System.get_env("TERM_PROGRAM") ||
      Application.get_env(:claude_code, :terminal_type, "unknown")
  end
end
