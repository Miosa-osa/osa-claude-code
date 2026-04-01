defmodule ClaudeCode.Commands.Plan do
  @moduledoc """
  /plan command — enter or interact with plan mode.

  Ported from: src/commands/plan/plan.tsx

  ## Behaviour

  - When **not** in plan mode: enter it, optionally queuing a description
    as the first message (if args contains text other than "open").
  - When **in** plan mode with no args: display the current plan content.
  - When **in** plan mode with args `"open"`: open the plan file in the
    external editor (configured via `EDITOR` / `VISUAL` env vars or IDE).

  ## Plan mode

  Plan mode is a read-only permission context (`mode: :plan`) that prevents
  file writes and shell execution while allowing the model to read code
  and write a structured plan file.

  The plan is stored at `<cwd>/.claude/plan.md`.
  """

  require Logger

  alias ClaudeCode.State.AppState
  alias ClaudeCode.State.Store
  alias ClaudeCode.Utils.Config

  # ── Types ─────────────────────────────────────────────────────────────────

  @type call_result ::
          {:ok, :enabled}
          | {:ok, :enabled_with_query, description :: String.t()}
          | {:ok, :already_active, plan_content :: String.t(), plan_path :: String.t()}
          | {:ok, :opened_editor, plan_path :: String.t()}
          | {:error, String.t()}

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Handle the /plan command.

  `args` — the trimmed string after "/plan" (may be empty, `"open"`, or a
  free-text description to use as the initial planning prompt).

  Returns a tagged result tuple that callers can pattern-match on.
  """
  @spec call(String.t()) :: call_result()
  def call(args \\ "") do
    app_state = Store.get()
    current_mode = AppState.permission_mode(app_state)

    if current_mode != :plan do
      # Transition into plan mode
      Store.update(fn state ->
        new_ctx = prepare_context_for_plan_mode(state.tool_permission_context)
        updated_ctx = Map.put(new_ctx, :mode, :plan)
        %{state | tool_permission_context: updated_ctx}
      end)

      description = String.trim(args)

      if description != "" and description != "open" do
        {:ok, :enabled_with_query, description}
      else
        {:ok, :enabled}
      end
    else
      # Already in plan mode
      handle_in_plan_mode(args)
    end
  end

  @doc """
  Read the current plan file content. Returns `nil` when no plan exists.
  """
  @spec get_plan() :: String.t() | nil
  def get_plan do
    path = get_plan_file_path()

    case File.read(path) do
      {:ok, content} when content != "" -> content
      _ -> nil
    end
  end

  @doc """
  Return the absolute path to the plan file for the current working directory.
  """
  @spec get_plan_file_path() :: String.t()
  def get_plan_file_path do
    cwd = Config.get_working_directory() || File.cwd!()
    Path.join([cwd, ".claude", "plan.md"])
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp handle_in_plan_mode(args) do
    plan_content = get_plan()
    plan_path = get_plan_file_path()

    if is_nil(plan_content) do
      {:ok, :already_active, "", plan_path}
    else
      arg_list = args |> String.trim() |> String.split(~r/\s+/, trim: true)

      if List.first(arg_list) == "open" do
        open_in_editor(plan_path)
      else
        {:ok, :already_active, plan_content, plan_path}
      end
    end
  end

  defp open_in_editor(plan_path) do
    editor = System.get_env("VISUAL") || System.get_env("EDITOR")

    if is_nil(editor) do
      {:error, "No external editor configured. Set the EDITOR environment variable."}
    else
      case System.cmd(editor, [plan_path], stderr_to_stdout: true) do
        {_output, 0} ->
          {:ok, :opened_editor, plan_path}

        {output, exit_code} ->
          {:error, "Editor exited with code #{exit_code}: #{String.trim(output)}"}
      end
    end
  end

  # Mirror TS prepareContextForPlanMode: retain existing rules, force mode to :plan.
  defp prepare_context_for_plan_mode(ctx) do
    Map.merge(ctx, %{
      mode: :plan,
      is_bypass_permissions_mode_available: false
    })
  end
end
