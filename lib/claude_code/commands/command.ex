defmodule ClaudeCode.Commands.Command do
  @moduledoc """
  Behaviour that every slash command must implement.

  ## Callbacks

  ### `name/0 :: String.t()`
  The canonical name of the command, including the leading slash.
  Example: `"/commit"`

  ### `description/0 :: String.t()`
  A one-line description shown in help output.

  ### `execute/2 :: result`
  Execute the command. Receives:
  - `args` — the remainder of the input after the command name (trimmed, may
    be `nil`).
  - `context` — a map containing session state. Keys that commands may rely
    on include:
    - `:session_id` — current session UUID
    - `:transcript_path` — absolute path to the session JSONL file
    - `:messages` — current message list
    - `:original_cwd` — the directory Claude was started in
    - `:cwd` — current working directory
    - `:app_state` — application-level state map
    - `:set_messages` — `(messages -> :ok)` callback
    - `:set_app_state` — `((prev -> next) -> :ok)` callback
    - `:resume` — `(session_id, log, entrypoint -> :ok | {:error, t})` callback

  ### Result shapes
  The execute callback may return one of:

  ```
  {:ok, String.t()}                        # success with display text
  {:error, String.t()}                     # error with message
  {:prompt, %{content, allowed_tools, …}}  # hand off to inference engine
  {:compact, %{compaction_result, …}}      # compact result
  {:diff, %{working_tree, per_turn}}       # diff data
  {:session_info, map()}                   # session info
  {:session_list, [map()]}                 # list of sessions
  {:session_switch, session_id}            # switch session (resume)
  {:session_deleted, session_id}           # session deleted
  {:show_picker, [log]}                    # show session picker TUI
  {:resume, session_id, log, entrypoint}   # direct resume signal
  {:cross_project, command}                # cross-project session hint
  {:export_dialog, %{content, default_filename}}  # file export dialog
  {:confirm_remove, tag_name}              # confirm tag removal
  {:open_message_selector, context}        # open rewind selector
  {:skip, nil}                             # no-op
  ```

  ### `aliases/0 :: [String.t()]`
  Alternative names for the command, each including the leading slash.
  Default implementation returns `[]`.
  """

  @type args :: String.t() | nil

  @type context :: map()

  @type result ::
          {:ok, String.t()}
          | {:error, String.t()}
          | {:prompt, map()}
          | {:compact, map()}
          | {:diff, map()}
          | {:session_info, map()}
          | {:session_list, [map()]}
          | {:session_switch, String.t()}
          | {:session_deleted, String.t()}
          | {:show_picker, [map()]}
          | {:resume, String.t(), map(), atom()}
          | {:cross_project, String.t()}
          | {:export_dialog, map()}
          | {:confirm_remove, String.t()}
          | {:open_message_selector, map()}
          | {:skip, nil}

  @callback name() :: String.t()
  @callback description() :: String.t()
  @callback execute(args(), context()) :: result()

  @optional_callbacks aliases: 0

  @callback aliases() :: [String.t()]

  @doc "Returns all names (canonical + aliases) for a command module."
  @spec all_names(module()) :: [String.t()]
  def all_names(module) do
    [module.name() | (function_exported?(module, :aliases, 0) && module.aliases()) || []]
  end
end
