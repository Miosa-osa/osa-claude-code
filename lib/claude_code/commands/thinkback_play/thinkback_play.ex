defmodule ClaudeCode.Commands.ThinkbackPlay do
  @moduledoc """
  /think-back-play command — play the Thinkback animation directly without
  going through the full installation/menu flow.

  Ported from: src/commands/thinkback-play/thinkback-play.ts

  This is the "fast path" for users who already have the plugin installed.
  It reads the install path from the installed-plugins V2 manifest, locates
  the skill directory, and delegates to `ClaudeCode.Commands.Thinkback.play_animation/1`.

  When the plugin is not installed it returns an error directing the user
  to run `/think-back` first (which handles installation).
  """

  alias ClaudeCode.Commands.Thinkback

  @skill_name "thinkback"

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Play the Thinkback year-in-review animation.

  Returns `{:ok, message}` or `{:error, message}`.
  """
  @spec call() :: {:ok, String.t()} | {:error, String.t()}
  def call do
    plugin_id = Thinkback.plugin_id()

    case load_installed_plugin(plugin_id) do
      {:error, :not_installed} ->
        {:error, "Thinkback plugin not installed. Run /think-back first to install it."}

      {:error, :no_install_path} ->
        {:error, "Thinkback plugin installation path not found."}

      {:ok, install_path} ->
        skill_dir = Path.join([install_path, "skills", @skill_name])
        Thinkback.play_animation(skill_dir)
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp load_installed_plugin(plugin_id) do
    case Application.get_env(:claude_code, :load_installed_plugins_v2_fn) do
      f when is_function(f, 0) ->
        v2_data = f.()
        installations = get_in(v2_data, [:plugins, plugin_id])

        case installations do
          nil -> {:error, :not_installed}
          [] -> {:error, :not_installed}
          [%{install_path: path} | _] when is_binary(path) -> {:ok, path}
          _ -> {:error, :no_install_path}
        end

      _ ->
        {:error, :not_installed}
    end
  end
end
