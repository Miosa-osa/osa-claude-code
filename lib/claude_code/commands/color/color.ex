defmodule ClaudeCode.Commands.Color do
  @moduledoc """
  `/color <color|default>` — set the prompt bar / agent colour for this session.

  Ported from:
    src/commands/color/index.ts
    src/commands/color/color.ts

  ## Behaviour

  1. Teammates (swarm participants) cannot set their own colour — the team
     leader assigns colours.
  2. With no argument, list available colours.
  3. With a reset alias (`default`, `reset`, `none`, `gray`, `grey`), clear
     the session colour back to the default.
  4. With a valid colour name, persist it to the session transcript and update
     `AppState.standalone_agent_context.color`.
  5. With an invalid name, return an error listing valid colours.

  ## Colour names

  The available colours mirror `AGENT_COLORS` in
  `src/tools/AgentTool/agentColorManager.ts`.  The canonical list is defined
  in `ClaudeCode.AgentColorManager`.
  """

  alias ClaudeCode.AgentColorManager
  alias ClaudeCode.State.Store
  alias ClaudeCode.Utils.SessionStorage

  @name "color"
  @description "Set the prompt bar color for this session"
  @argument_hint "<color|default>"
  @type_tag :local_jsx
  @immediate true

  @reset_aliases ~w(default reset none gray grey)

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec description() :: String.t()
  def description, do: @description

  @spec argument_hint() :: String.t()
  def argument_hint, do: @argument_hint

  @spec type() :: atom()
  def type, do: @type_tag

  @spec immediate?() :: boolean()
  def immediate?, do: @immediate

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the color command.

  `args` is the raw argument string from the user input.

  Returns `{:ok, message, display}` where `display` is `:system` (shown as a
  system message) or `:normal`.
  Returns `{:error, message}` for argument errors.
  """
  @spec call(String.t(), keyword()) ::
          {:ok, String.t(), :system | :normal}
          | {:error, String.t(), :system}
  def call(args \\ "", opts \\ []) do
    session_id = Keyword.get(opts, :session_id, SessionStorage.current_session_id())
    transcript_path = Keyword.get(opts, :transcript_path, SessionStorage.transcript_path())
    is_teammate = Keyword.get(opts, :is_teammate, false)

    if is_teammate do
      {:error,
       "Cannot set color: This session is a swarm teammate. Teammate colors are assigned by the team leader.",
       :system}
    else
      dispatch(String.trim(args || ""), session_id, transcript_path)
    end
  end

  # ── Dispatch ──────────────────────────────────────────────────────────────

  @spec dispatch(String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, String.t(), :system | :normal} | {:error, String.t(), :system}
  defp dispatch("", _session_id, _transcript_path) do
    color_list = AgentColorManager.available_colors() |> Enum.join(", ")
    {:error, "Please provide a color. Available colors: #{color_list}, default", :system}
  end

  defp dispatch(color_arg, session_id, transcript_path) do
    lower = String.downcase(color_arg)

    cond do
      lower in @reset_aliases ->
        reset_color(session_id, transcript_path)

      not AgentColorManager.valid_color?(lower) ->
        color_list = AgentColorManager.available_colors() |> Enum.join(", ")

        {:error,
         "Invalid color \"#{color_arg}\". Available colors: #{color_list}, default",
         :system}

      true ->
        set_color(lower, session_id, transcript_path)
    end
  end

  @spec reset_color(String.t() | nil, String.t() | nil) :: {:ok, String.t(), :system}
  defp reset_color(session_id, transcript_path) do
    if session_id && transcript_path do
      SessionStorage.save_agent_color(session_id, "default", transcript_path)
    end

    Store.update_state(fn state ->
      ctx = Map.get(state, :standalone_agent_context, %{})
      updated_ctx = Map.merge(ctx, %{color: nil})
      Map.put(state, :standalone_agent_context, updated_ctx)
    end)

    {:ok, "Session color reset to default", :system}
  end

  @spec set_color(String.t(), String.t() | nil, String.t() | nil) :: {:ok, String.t(), :system}
  defp set_color(color, session_id, transcript_path) do
    if session_id && transcript_path do
      SessionStorage.save_agent_color(session_id, color, transcript_path)
    end

    Store.update_state(fn state ->
      ctx = Map.get(state, :standalone_agent_context, %{})
      updated_ctx = Map.merge(ctx, %{color: color})
      Map.put(state, :standalone_agent_context, updated_ctx)
    end)

    {:ok, "Session color set to: #{color}", :system}
  end
end
