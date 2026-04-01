defmodule ClaudeCode.Commands.MovedToPlugin do
  @moduledoc """
  Factory for commands that have been moved to marketplace plugins.

  Ported from: src/commands/createMovedToPluginCommand.ts

  ## Purpose

  When a built-in command is extracted into a plugin, the original command
  slot is replaced by a thin shim that either:

  1. **For Anthropic employees** (`USER_TYPE=ant`): returns a structured text
     block instructing Claude to tell the user how to install the plugin from
     the marketplace and use the new command path.

  2. **For external users**: falls back to a custom prompt function supplied
     by the caller via `opts.get_prompt_while_marketplace_is_private/2`.
     This allows gradual rollout while the marketplace remains private.

  ## Factory Usage

  Call `build/1` with a keyword list of options to produce a command map
  that can be registered like any other command:

  ```elixir
  ClaudeCode.Commands.MovedToPlugin.build(
    name: "my-feature",
    description: "Do something cool",
    progress_message: "doing something cool",
    plugin_name: "my-plugin",
    plugin_command: "cool",
    get_prompt_while_marketplace_is_private: fn args, _ctx ->
      [{:text, "fallback prompt for \#{args}"}]
    end
  )
  ```

  The returned map follows the same shape as a `:prompt` type command.
  """

  require Logger

  # ── Types ─────────────────────────────────────────────────────────────────

  @type opts :: %{
          name: String.t(),
          description: String.t(),
          progress_message: String.t(),
          plugin_name: String.t(),
          plugin_command: String.t(),
          get_prompt_while_marketplace_is_private:
            (String.t(), map() -> [%{type: String.t(), text: String.t()}])
        }

  @type command_map :: %{
          type: :prompt,
          name: String.t(),
          description: String.t(),
          progress_message: String.t(),
          source: :builtin,
          plugin_name: String.t(),
          plugin_command: String.t(),
          get_prompt_while_marketplace_is_private:
            (String.t(), map() -> [%{type: String.t(), text: String.t()}])
        }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Build a command map for a command that has moved to a plugin.

  ## Options

  - `:name` — command name (required)
  - `:description` — one-line description (required)
  - `:progress_message` — message shown while the prompt is being processed
  - `:plugin_name` — marketplace plugin package name
  - `:plugin_command` — sub-command to use after plugin install
  - `:get_prompt_while_marketplace_is_private` — fallback prompt function
    called with `(args, context)` for non-Anthropic users; must return a list
    of content block params (maps with at least a `:type` and `:text` field)
  """
  @spec build(keyword()) :: command_map()
  def build(opts) when is_list(opts) do
    opts
    |> Map.new()
    |> build()
  end

  @spec build(opts()) :: command_map()
  def build(opts) when is_map(opts) do
    name = Map.fetch!(opts, :name)
    description = Map.fetch!(opts, :description)
    progress_message = Map.get(opts, :progress_message, "running #{name}")
    plugin_name = Map.fetch!(opts, :plugin_name)
    plugin_command = Map.fetch!(opts, :plugin_command)

    fallback_fn =
      Map.get(opts, :get_prompt_while_marketplace_is_private, fn _args, _ctx ->
        [
          %{
            type: "text",
            text: "This command has been moved to a plugin. Please contact your administrator."
          }
        ]
      end)

    %{
      type: :prompt,
      name: name,
      description: description,
      progress_message: progress_message,
      source: :builtin,
      plugin_name: plugin_name,
      plugin_command: plugin_command,
      get_prompt_while_marketplace_is_private: fallback_fn
    }
  end

  @doc """
  Get the prompt content blocks for a moved-to-plugin command.

  If `USER_TYPE=ant` (Anthropic employee), returns a directive that instructs
  Claude to explain the plugin migration path to the user.

  Otherwise, delegates to the stored `get_prompt_while_marketplace_is_private`
  function.
  """
  @spec get_prompt(command_map(), String.t(), map()) ::
          {:ok, [map()]} | {:error, String.t()}
  def get_prompt(command, args, context) do
    user_type = System.get_env("USER_TYPE", "")

    if user_type == "ant" do
      plugin_name = command.plugin_name
      plugin_command = command.plugin_command

      text = """
      This command has been moved to a plugin. Tell the user:

      1. To install the plugin, run:
         claude plugin install #{plugin_name}@claude-code-marketplace

      2. After installation, use /#{plugin_name}:#{plugin_command} to run this command

      3. For more information, see: https://github.com/anthropics/claude-code-marketplace/blob/main/#{plugin_name}/README.md

      Do not attempt to run the command. Simply inform the user about the plugin installation.
      """

      {:ok, [%{type: "text", text: text}]}
    else
      fallback_fn = command.get_prompt_while_marketplace_is_private

      try do
        result = fallback_fn.(args, context)
        {:ok, result}
      rescue
        e ->
          Logger.error("[MovedToPlugin] Fallback prompt function raised: #{Exception.message(e)}")
          {:error, "Failed to build prompt for #{command.name}: #{Exception.message(e)}"}
      end
    end
  end

  @doc """
  Check whether the current user is an Anthropic employee.

  Mirrors `process.env.USER_TYPE === 'ant'` from the TS source.
  """
  @spec anthropic_user?() :: boolean()
  def anthropic_user?, do: System.get_env("USER_TYPE") == "ant"

  @doc """
  Build a marketplace install instruction string.

  Handy for building fallback prompts while the marketplace is private.
  """
  @spec install_instruction(String.t(), String.t()) :: String.t()
  def install_instruction(plugin_name, plugin_command) do
    """
    This command has been moved to a plugin. Tell the user:

    1. To install the plugin, run:
       claude plugin install #{plugin_name}@claude-code-marketplace

    2. After installation, use /#{plugin_name}:#{plugin_command} to run this command

    3. For more information, see: https://github.com/anthropics/claude-code-marketplace/blob/main/#{plugin_name}/README.md

    Do not attempt to run the command. Simply inform the user about the plugin installation.
    """
    |> String.trim()
  end
end
