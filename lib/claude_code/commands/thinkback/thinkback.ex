defmodule ClaudeCode.Commands.Thinkback do
  @moduledoc """
  /think-back command — install the Thinkback plugin and launch the 2025
  Claude Code Year in Review animation.

  Ported from: src/commands/thinkback/thinkback.tsx

  ## Flow

  1. Check whether the Thinkback plugin is installed from the marketplace.
     - If the marketplace is missing: install it first.
     - If the marketplace is present but the plugin is not: refresh the
       marketplace and then install the plugin.
     - If the plugin is installed but disabled: enable it.
  2. Locate the `thinkback` skill directory inside the plugin.
  3. Check whether `year_in_review.js` already exists (animation generated).
  4. Present a menu:
     - **Not generated yet**: single option "Let's go!" → regenerate.
     - **Already generated**: options to play, edit, fix errors, or regenerate.

  ## Plugin / marketplace identifiers

  These identifiers vary by user type (internal Anthropic vs external):
  - Internal (`ant`): `claude-code-marketplace` marketplace, `thinkback@claude-code-marketplace` plugin.
  - External: official marketplace, `thinkback@claude-plugins-official` plugin.

  This port always uses the external (official) identifiers.

  ## Generative actions

  Selecting an action other than "play" causes the command to resolve with
  a prompt that the model executes via the `Skill` tool:
    - `edit`       — asks the model to edit the existing animation.
    - `fix`        — asks the model to fix validation/rendering errors.
    - `regenerate` — asks the model to create a brand-new animation.

  ## Animation playback (`play_animation/1`)

  Runs `node player.js` in the plugin's skill directory via `System.cmd/3`.
  Opens `year_in_review.html` in the default browser afterwards for
  video download.
  """

  require Logger

  alias ClaudeCode.Services.Plugins.Manager, as: PluginsManager

  @official_marketplace_name "claude-plugins-official"
  @official_marketplace_repo "anthropics/claude-plugins-official"
  @skill_name "thinkback"

  @edit_prompt "Use the Skill tool to invoke the \"thinkback\" skill with mode=edit to modify my " <>
                 "existing Claude Code year in review animation. Ask me what I want to change. " <>
                 "When the animation is ready, tell the user to run /think-back again to play it."

  @fix_prompt "Use the Skill tool to invoke the \"thinkback\" skill with mode=fix to fix " <>
                "validation or rendering errors in my existing Claude Code year in review " <>
                "animation. Run the validator, identify errors, and fix them. " <>
                "When the animation is ready, tell the user to run /think-back again to play it."

  @regenerate_prompt "Use the Skill tool to invoke the \"thinkback\" skill with mode=regenerate " <>
                       "to create a completely new Claude Code year in review animation from " <>
                       "scratch. Delete the existing animation and start fresh. " <>
                       "When the animation is ready, tell the user to run /think-back again to play it."

  # ── Types ─────────────────────────────────────────────────────────────────

  @type action :: :play | :edit | :fix | :regenerate

  @type call_result ::
          {:ok, :play, skill_dir :: String.t()}
          | {:ok, :query, prompt :: String.t()}
          | {:ok, :installing, phase :: install_phase()}
          | {:error, String.t()}

  @type install_phase ::
          :checking
          | :installing_marketplace
          | :installing_plugin
          | :enabling_plugin

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Check installation, locate the skill, and dispatch based on the chosen action.

  `action` is one of `:play`, `:edit`, `:fix`, `:regenerate`. The default
  is `:play` when an animation already exists, `:regenerate` otherwise.
  """
  @spec call(action()) ::
          {:ok, :play, String.t()}
          | {:ok, :query, String.t()}
          | {:error, String.t()}
  def call(action \\ :regenerate) do
    with {:ok, skill_dir} <- ensure_installed() do
      case action do
        :play ->
          {:ok, :play, skill_dir}

        :regenerate ->
          {:ok, :query, @regenerate_prompt}

        :edit ->
          {:ok, :query, @edit_prompt}

        :fix ->
          {:ok, :query, @fix_prompt}
      end
    end
  end

  @doc """
  Run the Year in Review animation in the given skill directory.

  Blocks until the `node player.js` subprocess exits. Opens the HTML
  version in the default browser afterwards for video download.

  Returns `{:ok, message}` or `{:error, message}`.
  """
  @spec play_animation(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def play_animation(skill_dir) do
    data_path = Path.join(skill_dir, "year_in_review.js")
    player_path = Path.join(skill_dir, "player.js")

    with :ok <- verify_file_exists(data_path, "No animation found. Run /think-back first to generate one."),
         :ok <- verify_file_exists(player_path, "Player script not found. The player.js file is missing from the thinkback skill.") do
      node = System.find_executable("node") || "node"

      System.cmd(node, [player_path],
        cd: skill_dir,
        into: IO.stream(:stdio, :line),
        stderr_to_stdout: true
      )

      maybe_open_html(skill_dir)
      {:ok, "Year in review animation complete!"}
    end
  rescue
    e -> {:error, "Failed to play animation: #{Exception.message(e)}"}
  end

  @doc """
  Return the plugin ID for the current user type.
  """
  @spec plugin_id() :: String.t()
  def plugin_id, do: "#{@skill_name}@#{@official_marketplace_name}"

  @doc """
  Prompt strings for each generative action — used by the menu to display
  what will happen before the user confirms.
  """
  @spec action_prompt(action()) :: String.t()
  def action_prompt(:edit), do: @edit_prompt
  def action_prompt(:fix), do: @fix_prompt
  def action_prompt(:regenerate), do: @regenerate_prompt

  # ── Private ──────────────────────────────────────────────────────────────

  defp ensure_installed do
    plugin_id = plugin_id()

    with :ok <- ensure_marketplace_installed(),
         :ok <- ensure_plugin_installed(plugin_id),
         :ok <- ensure_plugin_enabled(plugin_id) do
      locate_skill_dir(plugin_id)
    end
  end

  defp ensure_marketplace_installed do
    case load_known_marketplaces() do
      marketplaces when is_map(marketplaces) ->
        if Map.has_key?(marketplaces, @official_marketplace_name) do
          :ok
        else
          install_marketplace(@official_marketplace_name, @official_marketplace_repo)
        end

      _ ->
        install_marketplace(@official_marketplace_name, @official_marketplace_repo)
    end
  end

  defp install_marketplace(name, repo) do
    Logger.debug("[Thinkback] Installing marketplace #{repo}")

    case Application.get_env(:claude_code, :add_marketplace_source_fn) do
      f when is_function(f, 2) ->
        case f.(%{source: "github", repo: repo}, fn _msg -> :ok end) do
          :ok ->
            clear_all_caches()
            :ok

          {:error, reason} ->
            {:error, "Failed to install marketplace #{name}: #{inspect(reason)}"}
        end

      _ ->
        {:error, "Marketplace installation not available in this environment."}
    end
  end

  defp ensure_plugin_installed(plugin_id) do
    if plugin_installed?(plugin_id) do
      :ok
    else
      maybe_refresh_marketplace()
      install_plugin(plugin_id)
    end
  end

  defp maybe_refresh_marketplace do
    case Application.get_env(:claude_code, :refresh_marketplace_fn) do
      f when is_function(f, 2) -> f.(@official_marketplace_name, fn _msg -> :ok end)
      _ -> :ok
    end

    clear_all_caches()
  end

  defp install_plugin(plugin_id) do
    Logger.debug("[Thinkback] Installing plugin #{plugin_id}")

    case Application.get_env(:claude_code, :install_selected_plugins_fn) do
      f when is_function(f, 1) ->
        case f.([plugin_id]) do
          %{failed: []} ->
            clear_all_caches()
            :ok

          %{failed: failures} ->
            errors = Enum.map_join(failures, ", ", &"#{&1[:name]}: #{&1[:error]}")
            {:error, "Failed to install plugin: #{errors}"}

          {:error, reason} ->
            {:error, "Failed to install plugin: #{inspect(reason)}"}
        end

      _ ->
        {:error, "Plugin installation not available in this environment."}
    end
  end

  defp ensure_plugin_enabled(plugin_id) do
    case load_all_plugins() do
      {:ok, %{disabled: disabled}} ->
        is_disabled =
          Enum.any?(disabled, fn p ->
            p[:name] == @skill_name or
              (p[:source] && String.contains?(p[:source], plugin_id))
          end)

        if is_disabled do
          enable_plugin(plugin_id)
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  defp enable_plugin(plugin_id) do
    case Application.get_env(:claude_code, :enable_plugin_fn) do
      f when is_function(f, 1) ->
        case f.(plugin_id) do
          %{success: true} ->
            clear_all_caches()
            :ok

          %{success: false, message: msg} ->
            {:error, "Failed to enable plugin: #{msg}"}

          _ ->
            {:error, "Failed to enable plugin #{plugin_id}"}
        end

      _ ->
        :ok
    end
  end

  defp locate_skill_dir(plugin_id) do
    case load_all_plugins() do
      {:ok, %{enabled: enabled}} ->
        plugin =
          Enum.find(enabled, fn p ->
            p[:name] == @skill_name or
              (p[:source] && String.contains?(p[:source], plugin_id))
          end)

        case plugin do
          nil ->
            {:error,
             "Could not find thinkback plugin. Try running /plugin to manually install the think-back plugin."}

          %{path: path} when is_binary(path) ->
            skill_dir = Path.join([path, "skills", @skill_name])

            if File.exists?(skill_dir) do
              {:ok, skill_dir}
            else
              {:error, "Thinkback skill directory not found at #{skill_dir}."}
            end

          _ ->
            {:error, "Plugin path not found for thinkback."}
        end

      {:error, reason} ->
        {:error, "Failed to load plugins: #{inspect(reason)}"}
    end
  end

  defp plugin_installed?(plugin_id) do
    PluginsManager.plugin_installed?(plugin_id)
  end

  defp load_all_plugins do
    case Application.get_env(:claude_code, :load_all_plugins_fn) do
      f when is_function(f, 0) -> f.()
      _ -> {:ok, %{enabled: [], disabled: []}}
    end
  end

  defp load_known_marketplaces do
    case Application.get_env(:claude_code, :load_marketplaces_config_fn) do
      f when is_function(f, 0) -> f.()
      _ -> %{}
    end
  end

  defp clear_all_caches do
    case Application.get_env(:claude_code, :clear_all_caches_fn) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end

  defp verify_file_exists(path, error_msg) do
    if File.exists?(path), do: :ok, else: {:error, error_msg}
  end

  defp maybe_open_html(skill_dir) do
    html_path = Path.join(skill_dir, "year_in_review.html")

    if File.exists?(html_path) do
      {bin, args} =
        case :os.type() do
          {:unix, :darwin} -> {"open", [html_path]}
          {:win32, _} -> {"cmd", ["/c", "start", html_path]}
          {:unix, _} -> {"xdg-open", [html_path]}
        end

      Task.start(fn -> System.cmd(bin, args, stderr_to_stdout: true) end)
    end
  rescue
    _ -> :ok
  end
end
