defmodule ClaudeCode.Utils.ComputerUse.AppNames do
  @moduledoc """
  Filter and sanitize installed-app data for inclusion in the
  `request_access` tool description.

  Ported from: src/utils/computerUse/appNames.ts

  ## Concerns addressed

    * **Noise filtering** — Spotlight returns every bundle on disk (XPC
      helpers, daemons, input methods). Only apps under user-facing install
      roots (see `@path_allowlist`) and without background-service name
      patterns are included.

    * **Prompt-injection hardening** — app names are attacker-controlled.
      A `APP_NAME_ALLOWED` allowlist accepts only Unicode letters/digits plus
      `_ .&'()+-`. Residual risk: short benign-char adversarial names can't
      be filtered programmatically; the downstream permission dialog requires
      explicit user approval.

  ## Always-kept apps

  `@always_keep_bundle_ids` contains well-known browser, communication, and
  productivity apps. These bypass path check and count cap, but are still
  length-capped, deduped, and sorted.
  """

  # ---------------------------------------------------------------------------
  # Constants
  # ---------------------------------------------------------------------------

  @path_allowlist ["/Applications/", "/System/Applications/"]

  @name_pattern_blocklist [
    ~r/Helper(?:$|\s\()/,
    ~r/Agent(?:$|\s\()/,
    ~r/Service(?:$|\s\()/,
    ~r/Uninstaller(?:$|\s\()/,
    ~r/Updater(?:$|\s\()/,
    ~r/^\./
  ]

  # Well-known bundle IDs always included regardless of path/name rules.
  @always_keep_bundle_ids MapSet.new([
    # Browsers
    "com.apple.Safari",
    "com.google.Chrome",
    "com.microsoft.edgemac",
    "org.mozilla.firefox",
    "company.thebrowser.Browser",
    # Communication
    "com.tinyspeck.slackmacgap",
    "us.zoom.xos",
    "com.microsoft.teams2",
    "com.microsoft.teams",
    "com.apple.MobileSMS",
    "com.apple.mail",
    # Productivity
    "com.microsoft.Word",
    "com.microsoft.Excel",
    "com.microsoft.Powerpoint",
    "com.microsoft.Outlook",
    "com.apple.iWork.Pages",
    "com.apple.iWork.Numbers",
    "com.apple.iWork.Keynote",
    "com.google.GoogleDocs",
    # Notes / PM
    "notion.id",
    "com.apple.Notes",
    "md.obsidian",
    "com.linear",
    "com.figma.Desktop",
    # Dev
    "com.microsoft.VSCode",
    "com.apple.Terminal",
    "com.googlecode.iterm2",
    "com.github.GitHubDesktop",
    # System essentials
    "com.apple.finder",
    "com.apple.iCal",
    "com.apple.systempreferences"
  ])

  # Only Unicode letters, marks, digits, and safe punctuation.
  # Single space only — not \s — to block newline injection.
  @app_name_allowed ~r/^[\p{L}\p{M}\p{N}_ .&'()+-]+$/u
  @app_name_max_len 40
  @app_name_max_count 50

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type installed_app :: %{
          bundle_id: String.t(),
          display_name: String.t(),
          path: String.t()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Filter raw Spotlight / app-enumeration results to user-facing apps and
  sanitize names for inclusion in the `request_access` tool description.

  `home_dir` is the user's home directory (used to check `~/Applications/`).
  Pass `nil` when unknown.

  Always-keep apps bypass path/name filter AND the char allowlist (trusted
  vendors); still length-capped, deduped, sorted.
  """
  @spec filter_apps_for_description([installed_app()], String.t() | nil) :: [String.t()]
  def filter_apps_for_description(installed, home_dir) do
    {always_kept, rest} =
      Enum.reduce(installed, {[], []}, fn app, {always, regular} ->
        if MapSet.member?(@always_keep_bundle_ids, app.bundle_id) do
          {[app.display_name | always], regular}
        else
          if user_facing_path?(app.path, home_dir) and not noisy_name?(app.display_name) do
            {always, [app.display_name | regular]}
          else
            {always, regular}
          end
        end
      end)

    sanitized_always = sanitize_trusted_names(Enum.reverse(always_kept))
    always_set = MapSet.new(sanitized_always)

    sanitized_always ++
      (sanitize_app_names(Enum.reverse(rest))
       |> Enum.reject(&MapSet.member?(always_set, &1)))
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp user_facing_path?(path, home_dir) do
    if Enum.any?(@path_allowlist, &String.starts_with?(path, &1)) do
      true
    else
      case home_dir do
        nil -> false
        dir ->
          user_apps =
            if String.ends_with?(dir, "/") do
              "#{dir}Applications/"
            else
              "#{dir}/Applications/"
            end

          String.starts_with?(path, user_apps)
      end
    end
  end

  defp noisy_name?(name) do
    Enum.any?(@name_pattern_blocklist, &Regex.match?(&1, name))
  end

  # Sanitize a list of trusted (always-keep) app names — no char filter,
  # but still length-capped, deduped, and sorted.
  defp sanitize_trusted_names(names) do
    sanitize_core(names, false)
  end

  # Sanitize regular app names with the full char allowlist and count cap.
  defp sanitize_app_names(names) do
    filtered = sanitize_core(names, true)

    if length(filtered) <= @app_name_max_count do
      filtered
    else
      Enum.take(filtered, @app_name_max_count) ++
        ["… and #{length(filtered) - @app_name_max_count} more"]
    end
  end

  defp sanitize_core(names, apply_char_filter) do
    names
    |> Enum.map(&String.trim/1)
    |> Enum.filter(fn name ->
      name != "" and
        String.length(name) <= @app_name_max_len and
        (not apply_char_filter or Regex.match?(@app_name_allowed, name))
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end
end
