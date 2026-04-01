defmodule ClaudeCode.CLI do
  @moduledoc """
  CLI entrypoint for the ClaudeCode escript.

  Ported from: src/entrypoints/cli.tsx

  Dispatch order mirrors the TypeScript source:
    1. --version / -v / -V  (zero-cost fast path, no app start)
    2. --help / -h
    3. Full application start → option parsing → REPL or one-shot

  Supported flags
  ---------------
    -v, --version           Print version and exit
    -h, --help              Print usage and exit
    -p, --print             Non-interactive: print response to stdout and exit
    --model <id>            Model alias or full ID (e.g. "sonnet", "claude-sonnet-4-6")
    --system-prompt <text>  Override system prompt
    --append-system-prompt  Append to default system prompt
    --output-format <fmt>   text | json | stream-json  (only with --print)
    --max-turns <n>         Maximum agentic turns in non-interactive mode
    --resume [session_id]   Resume a session by ID, or open the picker
    --continue, -c          Resume the most recent session in this directory
    --no-session-persistence  Do not save session to disk (only with --print)
    --dangerously-skip-permissions  Bypass all permission checks
    --debug                 Enable debug logging
    --verbose               Enable verbose output

  Positional argument: prompt text (triggers --print one-shot without the flag)
  when given without an interactive terminal.
  """

  @version Application.compile_env(:claude_code, :version, "0.1.0")

  # escript main_module entry point
  def main(argv) do
    case argv do
      [flag] when flag in ["--version", "-v", "-V"] ->
        IO.puts("#{@version} (Claude Code)")

      [flag] when flag in ["--help", "-h"] ->
        print_usage()

      # claude update
      ["update" | _rest] ->
        ClaudeCode.CLI.Update.run()

      # claude auth <subcommand> [flags]
      ["auth" | auth_args] ->
        dispatch_auth(auth_args)

      args ->
        run(args)
    end
  end

  # ── Argument parsing ───────────────────────────────────────────────────

  @spec parse_args([String.t()]) :: {map(), [String.t()]}
  def parse_args(args) do
    {opts, rest, _invalid} =
      OptionParser.parse(args,
        strict: [
          version: :boolean,
          help: :boolean,
          print: :boolean,
          debug: :boolean,
          verbose: :boolean,
          model: :string,
          system_prompt: :string,
          append_system_prompt: :string,
          output_format: :string,
          max_turns: :integer,
          max_thinking_tokens: :integer,
          resume: :string,
          continue: :boolean,
          fork_session: :boolean,
          no_session_persistence: :boolean,
          dangerously_skip_permissions: :boolean,
          session_id: :string,
          add_dir: :keep,
          mcp_config: :keep,
          allowed_tools: :keep,
          disallowed_tools: :keep,
          settings: :string,
          name: :string,
          bare: :boolean,
          json_schema: :string
        ],
        aliases: [
          v: :version,
          h: :help,
          p: :print,
          c: :continue,
          r: :resume,
          d: :debug,
          n: :name
        ]
      )

    opts_map = Map.new(opts)
    {opts_map, rest}
  end

  # ── Main run path ──────────────────────────────────────────────────────

  defp run(args) do
    {opts, rest} = parse_args(args)

    if opts[:version] do
      IO.puts("#{@version} (Claude Code)")
      :ok
    else
      if opts[:help] do
        print_usage()
        :ok
      else
        start_app_and_dispatch(opts, rest)
      end
    end
  end

  defp start_app_and_dispatch(opts, rest) do
    # Start the OTP application (supervision tree, DB, etc.)
    case Application.ensure_all_started(:claude_code) do
      {:ok, _} ->
        dispatch(opts, rest)

      {:error, reason} ->
        IO.puts(:stderr, "Failed to start application: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp dispatch(opts, rest) do
    # Positional prompt string (from rest args)
    prompt_text = Enum.join(rest, " ") |> String.trim()
    prompt = if prompt_text == "", do: nil, else: prompt_text

    # Build session config from parsed flags
    config = build_session_config(opts)

    cond do
      # --resume [session_id]: resume a past session
      Map.has_key?(opts, :resume) ->
        session_id = opts[:resume]
        handle_resume(session_id, prompt, config, opts)

      # --continue / -c: resume most recent session in cwd
      opts[:continue] ->
        handle_continue(prompt, config, opts)

      # --print / -p or prompt given non-interactively
      opts[:print] || (prompt != nil && !tty?()) ->
        handle_oneshot(prompt || "", config, opts)

      # Interactive REPL
      true ->
        handle_repl(config, opts)
    end
  end

  # ── Command handlers ───────────────────────────────────────────────────

  defp handle_resume(nil, prompt, config, opts) do
    # No session ID given — open the picker
    case ClaudeCode.History.pick_session(cwd: File.cwd!()) do
      {:ok, session_id} -> resume_session(session_id, prompt, config, opts)
      {:error, :no_sessions} -> IO.puts("No sessions found to resume.")
      {:error, :cancelled} -> :ok
    end
  end

  defp handle_resume(session_id, prompt, config, opts) do
    resume_session(session_id, prompt, config, opts)
  end

  defp handle_continue(prompt, config, opts) do
    cwd = File.cwd!()

    case ClaudeCode.Utils.SessionStorage.most_recent_session(cwd) do
      {:ok, session_id} -> resume_session(session_id, prompt, config, opts)
      {:error, :no_sessions} -> handle_repl(config, opts)
    end
  end

  defp resume_session(session_id, prompt, _config, opts) do
    fork = opts[:fork_session] || false

    case ClaudeCode.Session.resume(session_id, fork: fork) do
      {:ok, pid} ->
        if prompt do
          run_oneshot(pid, prompt, opts)
        else
          run_repl(pid, opts)
        end

      {:error, :not_found} ->
        IO.puts(:stderr, "Session #{session_id} not found.")
        System.halt(1)

      {:error, reason} ->
        IO.puts(:stderr, "Failed to resume session: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp handle_oneshot(prompt, config, opts) do
    case ClaudeCode.Session.start(config) do
      {:ok, pid} -> run_oneshot(pid, prompt, opts)
      {:error, reason} ->
        IO.puts(:stderr, "Failed to start session: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp run_oneshot(pid, prompt, opts) do
    output_format = parse_output_format(opts[:output_format])

    case ClaudeCode.Session.send_message(pid, prompt) do
      {:ok, response} ->
        print_response(response, output_format)
        ClaudeCode.Session.stop(pid)

      {:error, reason} ->
        IO.puts(:stderr, "Error: #{inspect(reason)}")
        ClaudeCode.Session.stop(pid)
        System.halt(1)
    end
  end

  defp handle_repl(config, opts) do
    case ClaudeCode.Session.start(config) do
      {:ok, pid} -> run_repl(pid, opts)
      {:error, reason} ->
        IO.puts(:stderr, "Failed to start session: #{inspect(reason)}")
        System.halt(1)
    end
  end

  defp run_repl(pid, _opts) do
    IO.puts("Claude Code (type /exit to quit)\n")
    repl_loop(pid)
    ClaudeCode.Session.stop(pid)
  end

  defp repl_loop(pid) do
    case IO.gets("Human: ") do
      :eof ->
        :ok

      {:error, _} ->
        :ok

      input ->
        input = String.trim(input)

        case input do
          "" ->
            repl_loop(pid)

          "/exit" ->
            :ok

          "/quit" ->
            :ok

          "/history" ->
            messages = ClaudeCode.Session.get_messages(pid)
            print_history(messages)
            repl_loop(pid)

          _ ->
            case ClaudeCode.Session.send_message(pid, input) do
              {:ok, response} ->
                IO.puts("\nAssistant: #{extract_text_response(response)}\n")
                repl_loop(pid)

              {:error, reason} ->
                IO.puts(:stderr, "Error: #{inspect(reason)}")
                repl_loop(pid)
            end
        end
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────

  defp build_session_config(opts) do
    base = %{
      model: opts[:model] || System.get_env("ANTHROPIC_MODEL") || "claude-sonnet-4-6",
      working_directory: File.cwd!(),
      permission_mode: if(opts[:dangerously_skip_permissions], do: :allow_all, else: :prompt),
      persist_session: !(opts[:no_session_persistence] || false),
      max_turns: opts[:max_turns],
      debug: opts[:debug] || false,
      verbose: opts[:verbose] || false
    }

    base
    |> maybe_put(:system_prompt, opts[:system_prompt])
    |> maybe_put(:append_system_prompt, opts[:append_system_prompt])
    |> maybe_put(:session_id, opts[:session_id])
    |> maybe_put(:name, opts[:name])
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp parse_output_format("json"), do: :json
  defp parse_output_format("stream-json"), do: :stream_json
  defp parse_output_format(_), do: :text

  defp print_response(response, :json) do
    IO.puts(Jason.encode!(response))
  end

  defp print_response(response, :text) do
    IO.puts(extract_text_response(response))
  end

  defp print_response(response, :stream_json) do
    # For stream-json, each event is a JSON line. In oneshot mode
    # we have the full response — emit as a single result event.
    IO.puts(Jason.encode!(%{type: "result", content: extract_text_response(response)}))
  end

  defp extract_text_response(%{content: content}) when is_list(content) do
    content
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("", & &1[:text])
  end

  defp extract_text_response(%{content: text}) when is_binary(text), do: text
  defp extract_text_response(_), do: ""

  defp print_history(messages) do
    Enum.each(messages, fn msg ->
      role = Map.get(msg, :role, "unknown")
      content = extract_text_response(msg)
      IO.puts("#{role}: #{content}")
    end)
  end

  defp tty? do
    case :io.columns() do
      {:ok, _} -> true
      _ -> false
    end
  end

  # ── Subcommand dispatch ────────────────────────────────────────────────

  defp dispatch_auth(["login" | args]) do
    {opts, _rest, _} =
      OptionParser.parse(args,
        strict: [email: :string, sso: :boolean, console: :boolean, claudeai: :boolean]
      )

    ClaudeCode.CLI.Handlers.Auth.login(Map.new(opts))
  end

  defp dispatch_auth(["logout" | _args]) do
    ClaudeCode.CLI.Handlers.Auth.logout()
  end

  defp dispatch_auth(["status" | args]) do
    {opts, _rest, _} =
      OptionParser.parse(args, strict: [json: :boolean, text: :boolean])

    ClaudeCode.CLI.Handlers.Auth.status(Map.new(opts))
  end

  defp dispatch_auth([]) do
    IO.puts(:stderr, "Usage: claude auth <login|logout|status>")
    System.halt(1)
  end

  defp dispatch_auth([unknown | _]) do
    IO.puts(:stderr, "Unknown auth subcommand: #{unknown}")
    System.halt(1)
  end

  defp print_usage do
    IO.puts("""
    Claude Code #{@version}

    USAGE
      claude [options] [prompt]

    OPTIONS
      -v, --version                   Print version
      -h, --help                      Show this help
      -p, --print                     Non-interactive mode (pipe-friendly)
      --model <id>                    Model alias or full ID
      --system-prompt <text>          Override system prompt
      --append-system-prompt <text>   Append to default system prompt
      --output-format <fmt>           text | json | stream-json (with --print)
      --max-turns <n>                 Max agentic turns (with --print)
      -r, --resume [session_id]       Resume session by ID or open picker
      -c, --continue                  Resume most recent session
      --fork-session                  Create new session ID on resume
      --no-session-persistence        Do not save session (with --print)
      --dangerously-skip-permissions  Bypass all permission checks
      --session-id <uuid>             Use a specific session UUID
      -n, --name <name>               Display name for this session
      --debug                         Enable debug logging
      --verbose                       Enable verbose output

    EXAMPLES
      claude                          Start interactive REPL
      claude "explain this code"      One-shot query
      echo "query" | claude -p        Pipe mode
      claude -p --output-format json  JSON output
      claude --resume                 Resume from picker
      claude -c                       Continue last session
    """)
  end
end
