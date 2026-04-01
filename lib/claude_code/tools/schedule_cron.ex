defmodule ClaudeCode.Tools.ScheduleCron do
  @moduledoc """
  Three unified cron scheduling tools: CronCreate, CronList, and CronDelete.

  Ported from:
    src/tools/ScheduleCronTool/CronCreateTool.ts
    src/tools/ScheduleCronTool/CronListTool.ts
    src/tools/ScheduleCronTool/CronDeleteTool.ts
    src/tools/ScheduleCronTool/prompt.ts

  Each sub-tool is a separate Elixir module that `use`s `ClaudeCode.Tool` and
  delegates persistence to `ClaudeCode.Tools.ScheduleCron.Store`, which holds
  cron task state in an ETS table (session-only) or in the
  `.claude/scheduled_tasks.json` file (durable).

  ## Cron expression format

  Standard 5-field POSIX cron in the user's *local* time zone:

      MIN HOUR DAY_OF_MONTH MONTH DAY_OF_WEEK

  Examples:
  - `*/5 * * * *`   — every 5 minutes
  - `0 9 * * 1-5`   — weekdays at 9 am
  - `30 14 28 2 *`  — Feb 28 at 2:30 pm (one-shot example)

  ## Persistence modes

  - `durable: false` (default) — in-memory session-only store (ETS).
    Dies when the Elixir node stops.
  - `durable: true` — written to `.claude/scheduled_tasks.json`.
    Survives restarts; the scheduler loader picks them up on next launch.

  ## Max jobs

  50 concurrent scheduled jobs per session.  Delete existing jobs before
  creating new ones when the limit is reached.

  ## Auto-expiry

  Recurring jobs auto-expire after 30 days.  One-shot jobs are deleted after
  firing.

  ## Enabling cron

  The scheduling system is gated behind the `CLAUDE_CODE_DISABLE_CRON`
  environment variable.  Set it to `"1"` or `"true"` to disable all cron tools.
  """

  # ---------------------------------------------------------------------------
  # Shared constants
  # ---------------------------------------------------------------------------

  @default_max_age_days 30
  @max_jobs 50
  # Durable tasks file, relative to the project root.
  @tasks_file ".claude/scheduled_tasks.json"

  def default_max_age_days, do: @default_max_age_days
  def max_jobs, do: @max_jobs
  def tasks_file, do: @tasks_file

  def cron_enabled? do
    System.get_env("CLAUDE_CODE_DISABLE_CRON") not in ["1", "true", "yes"]
  end

  # ---------------------------------------------------------------------------
  # Cron parser — validates 5-field cron expressions
  # ---------------------------------------------------------------------------

  @doc """
  Parse a 5-field cron expression.  Returns `{:ok, fields}` where `fields` is
  a list of 5 validated field strings, or `{:error, reason}`.

  Only syntactic validation is performed here (right number of fields, each
  field matches the allowed grammar).  Calendar validity (e.g. Feb 30) is not
  checked — the expression will simply never match.
  """
  @spec parse_cron(String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def parse_cron(expr) when is_binary(expr) do
    fields = String.split(String.trim(expr), ~r/\s+/)

    if length(fields) != 5 do
      {:error, "Expected 5 fields (M H DoM Mon DoW), got #{length(fields)}"}
    else
      Enum.reduce_while(fields, {:ok, []}, fn field, {:ok, acc} ->
        if valid_cron_field?(field) do
          {:cont, {:ok, acc ++ [field]}}
        else
          {:halt, {:error, "Invalid cron field: #{field}"}}
        end
      end)
    end
  end

  def parse_cron(_), do: {:error, "Cron expression must be a string"}

  @doc """
  Return the number of milliseconds until the next firing of a cron expression,
  relative to `now_ms` (Unix epoch milliseconds).

  Returns `{:ok, ms}` for the next match within 1 year, or
  `{:error, :no_match_in_range}` when the expression does not fire within that
  window (e.g. `"0 0 30 2 *"` — Feb 30 never exists).

  This mirrors the TypeScript `nextCronRunMs` helper and is used by
  `CronCreate.validate_input/2` to reject expressions that would never fire.
  """
  @spec next_cron_run_ms(String.t(), integer()) ::
          {:ok, integer()} | {:error, :no_match_in_range}
  def next_cron_run_ms(expr, now_ms \\ nil) do
    now_ms = now_ms || System.system_time(:millisecond)

    case parse_cron(expr) do
      {:error, _} ->
        {:error, :no_match_in_range}

      {:ok, fields} ->
        # Walk forward minute by minute for up to 1 year (525 960 minutes).
        # This is a brute-force scan, sufficient for validation purposes.
        limit_ms = now_ms + 365 * 24 * 60 * 60 * 1000
        start_ms = now_ms - rem(now_ms, 60_000) + 60_000

        find_next_match(fields, start_ms, limit_ms)
    end
  end

  defp find_next_match(_fields, current_ms, limit_ms) when current_ms > limit_ms do
    {:error, :no_match_in_range}
  end

  defp find_next_match(fields, current_ms, limit_ms) do
    dt = DateTime.from_unix!(div(current_ms, 1000))
    [m_field, h_field, dom_field, mon_field, dow_field] = fields

    minute = dt.minute
    hour = dt.hour
    dom = dt.day
    month = dt.month
    # Sunday = 0, Monday = 1, ... Saturday = 6
    dow = Integer.mod(Date.day_of_week(DateTime.to_date(dt)), 7)

    if cron_field_matches?(m_field, minute, 0, 59) and
         cron_field_matches?(h_field, hour, 0, 23) and
         cron_field_matches?(dom_field, dom, 1, 31) and
         cron_field_matches?(mon_field, month, 1, 12) and
         cron_field_matches?(dow_field, dow, 0, 6) do
      {:ok, current_ms}
    else
      find_next_match(fields, current_ms + 60_000, limit_ms)
    end
  end

  # Cron field matcher: handles *, N, N-N, */N, N-N/N, N,N,...
  defp cron_field_matches?("*", _value, _min, _max), do: true

  defp cron_field_matches?("*/" <> step_str, value, min, max) do
    case Integer.parse(step_str) do
      {step, ""} when step > 0 ->
        value in Enum.filter(min..max, fn v -> rem(v - min, step) == 0 end)

      _ ->
        false
    end
  end

  defp cron_field_matches?(field, value, min, max) do
    cond do
      String.contains?(field, ",") ->
        field
        |> String.split(",")
        |> Enum.any?(&cron_field_matches?(&1, value, min, max))

      String.contains?(field, "-") ->
        case String.split(field, ["-", "/"], trim: true) do
          [lo_str, hi_str, step_str] ->
            with {lo, ""} <- Integer.parse(lo_str),
                 {hi, ""} <- Integer.parse(hi_str),
                 {step, ""} <- Integer.parse(step_str),
                 true <- step > 0 do
              value in Enum.filter(lo..hi, fn v -> rem(v - lo, step) == 0 end)
            else
              _ -> false
            end

          [lo_str, hi_str] ->
            with {lo, ""} <- Integer.parse(lo_str),
                 {hi, ""} <- Integer.parse(hi_str) do
              value >= lo and value <= hi
            else
              _ -> false
            end

          _ ->
            false
        end

      true ->
        case Integer.parse(field) do
          {n, ""} -> n == value
          _ -> false
        end
    end
  end

  @doc """
  Convert a cron expression to a human-readable description.

  Returns a best-effort English description.  For exotic expressions it falls
  back to `"cron: <expr>"`.
  """
  @spec cron_to_human(String.t()) :: String.t()
  def cron_to_human(expr) when is_binary(expr) do
    case String.split(String.trim(expr), ~r/\s+/) do
      ["*", "*", "*", "*", "*"] ->
        "every minute"

      ["*/1", "*", "*", "*", "*"] ->
        "every minute"

      ["*/" <> n, "*", "*", "*", "*"] ->
        "every #{n} minutes"

      ["0", "*/" <> n, "*", "*", "*"] ->
        "every #{n} hours"

      ["0", "*", "*", "*", "*"] ->
        "every hour"

      ["0", h, "*", "*", "*"] ->
        "daily at #{pad2(h)}:00"

      ["0", h, "*", "*", dow] when dow != "*" ->
        "#{days_of_week(dow)} at #{pad2(h)}:00"

      [m, h, "*", "*", "*"] when m != "*" and h != "*" ->
        "daily at #{pad2(h)}:#{pad2(m)}"

      [m, h, dom, mon, "*"] when m != "*" and h != "*" and dom != "*" and mon != "*" ->
        "#{month_name(mon)} #{dom} at #{pad2(h)}:#{pad2(m)}"

      _ ->
        "cron: #{expr}"
    end
  end

  def cron_to_human(expr), do: "cron: #{inspect(expr)}"

  # ---------------------------------------------------------------------------
  # Private helpers for cron parsing
  # ---------------------------------------------------------------------------

  # Accepts: *, N, N-N, */N, N/N, N,N,...  where N is an integer
  defp valid_cron_field?(field) do
    Regex.match?(~r/^(\*|[0-9]+)(\/[0-9]+)?$|^\*\/[0-9]+$|^[0-9]+-[0-9]+(\/[0-9]+)?$|^([0-9]+,)+[0-9]+$/, field)
  end

  defp pad2(s) when is_binary(s) do
    case String.length(s) do
      1 -> "0#{s}"
      _ -> s
    end
  end

  defp days_of_week("0"), do: "Sundays"
  defp days_of_week("1"), do: "Mondays"
  defp days_of_week("2"), do: "Tuesdays"
  defp days_of_week("3"), do: "Wednesdays"
  defp days_of_week("4"), do: "Thursdays"
  defp days_of_week("5"), do: "Fridays"
  defp days_of_week("6"), do: "Saturdays"
  defp days_of_week("1-5"), do: "weekdays"
  defp days_of_week("0,6"), do: "weekends"
  defp days_of_week(d), do: "day-of-week #{d}"

  defp month_name("1"), do: "January"
  defp month_name("2"), do: "February"
  defp month_name("3"), do: "March"
  defp month_name("4"), do: "April"
  defp month_name("5"), do: "May"
  defp month_name("6"), do: "June"
  defp month_name("7"), do: "July"
  defp month_name("8"), do: "August"
  defp month_name("9"), do: "September"
  defp month_name("10"), do: "October"
  defp month_name("11"), do: "November"
  defp month_name("12"), do: "December"
  defp month_name(m), do: "month #{m}"
end

# =============================================================================
# CronCreate
# =============================================================================

defmodule ClaudeCode.Tools.ScheduleCron.Create do
  @moduledoc """
  Schedule a prompt to run at a future time.

  Supports both recurring cron schedules and one-shot future reminders.
  Jobs are identified by a unique ID returned in the response and can be
  cancelled with `CronDelete`.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Tools.ScheduleCron
  alias ClaudeCode.Tools.ScheduleCron.Store

  @impl ClaudeCode.Tool
  def name, do: "CronCreate"

  @impl ClaudeCode.Tool
  def description do
    if ScheduleCron.cron_enabled?() do
      "Schedule a prompt to run at a future time — either recurring on a cron schedule, " <>
        "or once at a specific time. Pass durable: true to persist to " <>
        "#{ScheduleCron.tasks_file()}; otherwise session-only."
    else
      "Schedule a prompt to run at a future time within this Claude session."
    end
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "cron" => %{
          "type" => "string",
          "description" =>
            "Standard 5-field cron expression in local time: \"M H DoM Mon DoW\" " <>
              "(e.g. \"*/5 * * * *\" = every 5 minutes, \"30 14 28 2 *\" = Feb 28 at 2:30pm local once)."
        },
        "prompt" => %{
          "type" => "string",
          "description" => "The prompt to enqueue at each fire time."
        },
        "recurring" => %{
          "type" => "boolean",
          "description" =>
            "true (default) = fire on every cron match until deleted or auto-expired after " <>
              "#{ScheduleCron.default_max_age_days()} days. " <>
              "false = fire once at the next match, then auto-delete. " <>
              "Use false for one-shot requests with pinned minute/hour/dom/month."
        },
        "durable" => %{
          "type" => "boolean",
          "description" =>
            "true = persist to #{ScheduleCron.tasks_file()} and survive restarts. " <>
              "false (default) = in-memory only, dies when this Claude session ends. " <>
              "Use true only when the user asks the task to survive across sessions."
        }
      },
      "required" => ["cron", "prompt"],
      "additionalProperties" => false
    }
  end

  @impl ClaudeCode.Tool
  def enabled?, do: ScheduleCron.cron_enabled?()

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "schedule a recurring or one-shot prompt"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"cron" => c, "prompt" => p}), do: "#{c}: #{p}"
  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def get_path(_params), do: ScheduleCron.tasks_file()

  @impl ClaudeCode.Tool
  def validate_input(params, context) do
    cron = Map.get(params, "cron", "")
    prompt = Map.get(params, "prompt", "")
    durable = coerce_bool(Map.get(params, "durable", false), false)

    cond do
      not is_binary(cron) or String.trim(cron) == "" ->
        {:error, "cron expression is required", 1}

      not is_binary(prompt) or String.trim(prompt) == "" ->
        {:error, "prompt is required", 2}

      true ->
        with {:ok, _fields} <- validate_cron_syntax(cron),
             :ok <- validate_cron_has_future_match(cron),
             :ok <- validate_job_count(),
             :ok <- validate_durable_not_teammate(durable, context) do
          :ok
        end
    end
  end

  defp validate_cron_syntax(cron) do
    case ScheduleCron.parse_cron(cron) do
      {:error, reason} ->
        {:error,
         "Invalid cron expression '#{cron}'. #{reason}. Expected 5 fields: M H DoM Mon DoW.",
         1}

      ok ->
        ok
    end
  end

  # Mirrors the TypeScript check: nextCronRunMs returns null → error code 2.
  defp validate_cron_has_future_match(cron) do
    case ScheduleCron.next_cron_run_ms(cron, System.system_time(:millisecond)) do
      {:ok, _} ->
        :ok

      {:error, :no_match_in_range} ->
        {:error,
         "Cron expression '#{cron}' does not match any calendar date in the next year.",
         2}
    end
  end

  defp validate_job_count do
    tasks = Store.list_all()

    if is_list(tasks) and length(tasks) >= ScheduleCron.max_jobs() do
      {:error,
       "Too many scheduled jobs (max #{ScheduleCron.max_jobs()}). Cancel one first.",
       3}
    else
      :ok
    end
  end

  # Teammates don't persist across sessions, so a durable teammate cron would
  # orphan on restart.  Mirrors the TypeScript validation that checks
  # `getTeammateContext()` before allowing durable: true.
  defp validate_durable_not_teammate(true, context) do
    if is_teammate?(context) do
      {:error,
       "durable crons are not supported for teammates (teammates do not persist across sessions)",
       4}
    else
      :ok
    end
  end

  defp validate_durable_not_teammate(_durable, _context), do: :ok

  # A context is a teammate context when it carries an :agent_id that is NOT the
  # team lead.  In practice this is set by the Agent.Server for spawned agents.
  defp is_teammate?(context) do
    case get_in(context, [:options, :is_teammate]) do
      true -> true
      _ -> false
    end
  end

  @impl ClaudeCode.Tool
  def execute(params, _context) do
    cron = Map.get(params, "cron")
    prompt = Map.get(params, "prompt")
    recurring = coerce_bool(Map.get(params, "recurring", true), true)
    durable = coerce_bool(Map.get(params, "durable", false), false)

    id = generate_id()
    human_schedule = ScheduleCron.cron_to_human(cron)

    task = %{
      id: id,
      cron: cron,
      prompt: prompt,
      recurring: recurring,
      durable: durable,
      created_at: System.os_time(:second),
      expires_at: expires_at(recurring)
    }

    case Store.add(task) do
      :ok ->
        output = %{
          id: id,
          human_schedule: human_schedule,
          recurring: recurring,
          durable: durable
        }

        {:ok, ClaudeCode.Tool.ok_result(output)}

      {:error, reason} ->
        {:error, "Failed to schedule job: #{inspect(reason)}"}
    end
  end

  defp expires_at(true) do
    # Recurring: auto-expire after max_age_days
    System.os_time(:second) +
      ClaudeCode.Tools.ScheduleCron.default_max_age_days() * 24 * 60 * 60
  end

  defp expires_at(false), do: nil

  defp generate_id do
    "cron_#{System.os_time(:millisecond)}_#{:erlang.unique_integer([:positive])}"
  end

  defp coerce_bool(true, _default), do: true
  defp coerce_bool(false, _default), do: false
  defp coerce_bool("true", _default), do: true
  defp coerce_bool("false", _default), do: false
  defp coerce_bool("1", _default), do: true
  defp coerce_bool("0", _default), do: false
  defp coerce_bool(_, default), do: default
end

# =============================================================================
# CronList
# =============================================================================

defmodule ClaudeCode.Tools.ScheduleCron.List do
  @moduledoc "List all active scheduled cron jobs."

  use ClaudeCode.Tool

  alias ClaudeCode.Tools.ScheduleCron
  alias ClaudeCode.Tools.ScheduleCron.Store

  @impl ClaudeCode.Tool
  def name, do: "CronList"

  @impl ClaudeCode.Tool
  def description, do: "List scheduled cron jobs"

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{},
      "required" => [],
      "additionalProperties" => false
    }
  end

  @impl ClaudeCode.Tool
  def enabled?, do: ScheduleCron.cron_enabled?()

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "list active cron jobs"

  @impl ClaudeCode.Tool
  def execute(_params, _context) do
    tasks = Store.list_all()

    jobs =
      Enum.map(tasks, fn t ->
        base = %{
          id: t.id || t[:id],
          cron: t.cron || t[:cron],
          human_schedule: ScheduleCron.cron_to_human(t.cron || t[:cron] || ""),
          prompt: t.prompt || t[:prompt]
        }

        base
        |> maybe_put_bool(:recurring, t.recurring || t[:recurring])
        |> maybe_put_bool(:durable, t.durable || t[:durable])
      end)

    {:ok, ClaudeCode.Tool.ok_result(%{jobs: jobs})}
  end

  defp maybe_put_bool(map, _key, nil), do: map
  defp maybe_put_bool(map, key, val), do: Map.put(map, key, val)
end

# =============================================================================
# CronDelete
# =============================================================================

defmodule ClaudeCode.Tools.ScheduleCron.Delete do
  @moduledoc "Cancel a scheduled cron job by ID."

  use ClaudeCode.Tool

  alias ClaudeCode.Tools.ScheduleCron
  alias ClaudeCode.Tools.ScheduleCron.Store

  @impl ClaudeCode.Tool
  def name, do: "CronDelete"

  @impl ClaudeCode.Tool
  def description, do: "Cancel a scheduled cron job by ID"

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{
          "type" => "string",
          "description" => "Job ID returned by CronCreate."
        }
      },
      "required" => ["id"],
      "additionalProperties" => false
    }
  end

  @impl ClaudeCode.Tool
  def enabled?, do: ScheduleCron.cron_enabled?()

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "cancel a scheduled cron job"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"id" => id}), do: id
  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def get_path(_params), do: ScheduleCron.tasks_file()

  @impl ClaudeCode.Tool
  def validate_input(%{"id" => id}, _context) when is_binary(id) and id != "" do
    case Store.find(id) do
      nil ->
        {:error, "No scheduled job with id '#{id}'", 1}

      _task ->
        :ok
    end
  end

  def validate_input(%{"id" => ""}, _context) do
    {:error, "id must not be empty", 1}
  end

  def validate_input(_params, _context), do: {:error, "id is required", 1}

  @impl ClaudeCode.Tool
  def execute(%{"id" => id}, _context) do
    case Store.remove(id) do
      :ok ->
        {:ok, ClaudeCode.Tool.ok_result(%{id: id})}

      {:error, :not_found} ->
        {:error, "No scheduled job with id '#{id}'"}

      {:error, reason} ->
        {:error, "Failed to delete job #{id}: #{inspect(reason)}"}
    end
  end
end

# =============================================================================
# Store — cron task persistence (ETS + optional JSON file)
# =============================================================================

defmodule ClaudeCode.Tools.ScheduleCron.Store do
  @moduledoc """
  Persistent store for cron tasks.

  Session-only tasks are kept in an ETS table named `:claude_cron_tasks`.
  Durable tasks are additionally written to `.claude/scheduled_tasks.json`
  relative to the session working directory (or the value of the
  `CLAUDE_TASKS_DIR` environment variable).

  The ETS table is created lazily on first access.  In a full application
  it should be initialised by the supervisor that owns `ClaudeCode.Application`.
  """

  require Logger

  @table :claude_cron_tasks

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Add a new cron task.  Creates the ETS table if it does not exist."
  @spec add(map()) :: :ok | {:error, term()}
  def add(task) when is_map(task) do
    ensure_table()

    id = task.id || task[:id] || raise "task must have an id"
    :ets.insert(@table, {id, task})

    if task.durable || task[:durable] do
      persist_to_disk()
    end

    :ok
  rescue
    err -> {:error, err}
  end

  @doc "Find a task by id.  Returns the task map or `nil`."
  @spec find(String.t()) :: map() | nil
  def find(id) when is_binary(id) do
    ensure_table()

    case :ets.lookup(@table, id) do
      [{^id, task}] -> task
      [] -> nil
    end
  rescue
    _ -> nil
  end

  @doc "Remove a task by id."
  @spec remove(String.t()) :: :ok | {:error, :not_found} | {:error, term()}
  def remove(id) when is_binary(id) do
    ensure_table()

    case :ets.lookup(@table, id) do
      [] ->
        {:error, :not_found}

      [{^id, task}] ->
        :ets.delete(@table, id)

        if task.durable || task[:durable] do
          persist_to_disk()
        end

        :ok
    end
  rescue
    err -> {:error, err}
  end

  @doc "Return all tasks as a list of maps."
  @spec list_all() :: [map()]
  def list_all do
    ensure_table()
    :ets.tab2list(@table) |> Enum.map(fn {_id, task} -> task end)
  rescue
    _ -> []
  end

  @doc "Load durable tasks from disk into ETS.  Called at session startup."
  @spec load_from_disk(String.t()) :: :ok
  def load_from_disk(working_dir \\ ".") do
    ensure_table()
    path = tasks_path(working_dir)

    with {:ok, json} <- File.read(path),
         {:ok, tasks} <- Jason.decode(json) do
      Enum.each(tasks, fn t ->
        id = t["id"]

        if id do
          # Re-atomise keys for consistency with in-memory tasks
          task = atomise_keys(t)
          :ets.insert(@table, {id, task})
        end
      end)

      Logger.debug("[CronStore] Loaded #{length(tasks)} durable tasks from #{path}")
    else
      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning("[CronStore] Failed to load tasks from #{path}: #{inspect(reason)}")
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp ensure_table do
    unless :ets.whereis(@table) != :undefined do
      :ets.new(@table, [:named_table, :public, :set])
    end
  rescue
    # Table already exists (race) — ignore
    _ -> :ok
  end

  defp persist_to_disk do
    dir =
      System.get_env("CLAUDE_TASKS_DIR") ||
        Path.join(File.cwd!(), ".claude")

    path = Path.join(dir, "scheduled_tasks.json")
    durable_tasks = list_all() |> Enum.filter(&(&1.durable || &1[:durable]))

    serialised =
      Enum.map(durable_tasks, fn t ->
        %{
          "id" => t.id || t[:id],
          "cron" => t.cron || t[:cron],
          "prompt" => t.prompt || t[:prompt],
          "recurring" => t.recurring || t[:recurring] || false,
          "durable" => true,
          "created_at" => t.created_at || t[:created_at],
          "expires_at" => t.expires_at || t[:expires_at]
        }
      end)

    with :ok <- File.mkdir_p(dir),
         {:ok, json} <- Jason.encode(serialised, pretty: true),
         :ok <- File.write(path, json) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("[CronStore] Failed to persist tasks to #{path}: #{inspect(reason)}")
    end
  end

  defp tasks_path(working_dir) do
    dir = System.get_env("CLAUDE_TASKS_DIR") || Path.join(working_dir, ".claude")
    Path.join(dir, "scheduled_tasks.json")
  end

  defp atomise_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {String.to_existing_atom(k), v} end)
  end
end
