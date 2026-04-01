defmodule ClaudeCode.Vim.Types do
  @moduledoc """
  Vim mode state machine types.

  Ported from: src/vim/types.ts

  This module defines the complete state machine for vim input handling.
  The types ARE the documentation — reading them tells you how the system
  works.

  ## State diagram

  ```
                           VimState
    ┌──────────────────────────────┬─────────────────────────────────────┐
    │  INSERT                      │  NORMAL                             │
    │  (tracks inserted_text)      │  (CommandState machine)             │
    │                              │                                     │
    │                              │  idle ──┬─[d/c/y]──► operator       │
    │                              │         ├─[1-9]────► count          │
    │                              │         ├─[fFtT]───► find           │
    │                              │         ├─[g]──────► g              │
    │                              │         ├─[r]──────► replace        │
    │                              │         └─[><]─────► indent         │
    │                              │                                     │
    │                              │  operator ─┬─[motion]──► execute    │
    │                              │            ├─[0-9]────► operatorCount│
    │                              │            ├─[ia]─────► operatorTextObj
    │                              │            └─[fFtT]───► operatorFind│
    └──────────────────────────────┴─────────────────────────────────────┘
  ```
  """

  # ── Core types ─────────────────────────────────────────────────────────────

  @typedoc "Vim operator type."
  @type operator :: :delete | :change | :yank

  @typedoc "Find motion type."
  @type find_type :: :f | :F | :t | :T

  @typedoc "Text-object scope."
  @type text_obj_scope :: :inner | :around

  # ── State machine types ────────────────────────────────────────────────────

  @typedoc """
  Complete vim state.  Mode determines what data is tracked.

  * `{:insert, inserted_text}` – INSERT mode; tracks text being typed for
    dot-repeat.
  * `{:normal, command_state}` – NORMAL mode; tracks command being parsed.
  """
  @type vim_state ::
          {:insert, String.t()}
          | {:normal, command_state()}

  @typedoc """
  Command state machine for NORMAL mode.

  Each state knows exactly what input it is waiting for.
  """
  @type command_state ::
          {:idle}
          | {:count, String.t()}
          | {:operator, operator(), non_neg_integer()}
          | {:operator_count, operator(), non_neg_integer(), String.t()}
          | {:operator_find, operator(), non_neg_integer(), find_type()}
          | {:operator_text_obj, operator(), non_neg_integer(), text_obj_scope()}
          | {:find, find_type(), non_neg_integer()}
          | {:g, non_neg_integer()}
          | {:operator_g, operator(), non_neg_integer()}
          | {:replace, non_neg_integer()}
          | {:indent, :> | :<, non_neg_integer()}

  @typedoc """
  Persistent state that survives across commands — the "memory" of vim.
  """
  @type persistent_state :: %{
          last_change: recorded_change() | nil,
          last_find: %{type: find_type(), char: String.t()} | nil,
          register: String.t(),
          register_is_linewise: boolean()
        }

  @typedoc """
  Recorded change for dot-repeat.  Captures everything needed to replay a
  command.
  """
  @type recorded_change ::
          {:insert, String.t()}
          | {:operator, operator(), String.t(), non_neg_integer()}
          | {:operator_text_obj, operator(), String.t(), text_obj_scope(), non_neg_integer()}
          | {:operator_find, operator(), find_type(), String.t(), non_neg_integer()}
          | {:replace, String.t(), non_neg_integer()}
          | {:x, non_neg_integer()}
          | {:toggle_case, non_neg_integer()}
          | {:indent, :> | :<, non_neg_integer()}
          | {:open_line, :above | :below}
          | {:join, non_neg_integer()}

  # ── Key group constants ────────────────────────────────────────────────────

  @doc "Map of operator key chars to operator atoms."
  @spec operators() :: %{String.t() => operator()}
  def operators, do: %{"d" => :delete, "c" => :change, "y" => :yank}

  @doc "Returns `true` when `key` is an operator key."
  @spec operator_key?(String.t()) :: boolean()
  def operator_key?(key), do: Map.has_key?(operators(), key)

  @doc "Set of simple motion keys."
  @spec simple_motions() :: MapSet.t(String.t())
  def simple_motions do
    MapSet.new(["h", "l", "j", "k", "w", "b", "e", "W", "B", "E", "0", "^", "$"])
  end

  @doc "Set of find keys."
  @spec find_keys() :: MapSet.t(String.t())
  def find_keys, do: MapSet.new(["f", "F", "t", "T"])

  @doc "Map of text-object scope key chars to scope atoms."
  @spec text_obj_scopes() :: %{String.t() => text_obj_scope()}
  def text_obj_scopes, do: %{"i" => :inner, "a" => :around}

  @doc "Returns `true` when `key` is a text-object scope key."
  @spec text_obj_scope_key?(String.t()) :: boolean()
  def text_obj_scope_key?(key), do: Map.has_key?(text_obj_scopes(), key)

  @doc "Set of text-object type keys."
  @spec text_obj_types() :: MapSet.t(String.t())
  def text_obj_types do
    MapSet.new(["w", "W", ~S("), "'", "`", "(", ")", "b", "[", "]", "{", "}", "B", "<", ">"])
  end

  @doc "Maximum repeat count accepted in vim commands."
  @spec max_vim_count() :: pos_integer()
  def max_vim_count, do: 10_000

  # ── State factories ────────────────────────────────────────────────────────

  @doc "Create the initial VimState (INSERT mode, empty text)."
  @spec create_initial_vim_state() :: vim_state()
  def create_initial_vim_state, do: {:insert, ""}

  @doc "Create the initial PersistentState."
  @spec create_initial_persistent_state() :: persistent_state()
  def create_initial_persistent_state do
    %{
      last_change: nil,
      last_find: nil,
      register: "",
      register_is_linewise: false
    }
  end
end
