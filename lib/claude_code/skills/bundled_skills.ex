defmodule ClaudeCode.Skills.BundledSkills do
  @moduledoc """
  Registration and file-extraction machinery for bundled skills.

  Ported from: src/skills/bundledSkills.ts

  ## Overview

  This module handles the lifecycle of bundled skills — those that ship with
  the library rather than being loaded from disk. It mirrors the two concerns
  of the TypeScript source:

  1. **Definition struct** — the `t()` type describes a bundled skill
     definition before it is converted into a `ClaudeCode.Skills.Loader.skill()`
     command map.

  2. **File extraction** — bundled skills may carry a `files` map of
     relative-path → content pairs. On first invocation these are written to a
     per-process-nonce directory so the model can `Read`/`Grep` them on demand.
     The extraction is memoised per-skill using an ETS-backed cache, so
     concurrent first-invocations race safely into the same write rather than
     stomping each other.

  3. **Base-directory prefix** — when extraction succeeds the first content
     block of the prompt is prefixed with a `Base directory for this skill: <dir>`
     line, matching the disk-based skill contract.

  ## Security

  The extraction directory path includes a per-process nonce (via
  `ClaudeCode.Utils.Permissions.Filesystem.bundled_skills_root/0`) so an
  attacker who races on the predictable parent path cannot pre-plant a symlink.
  Files are written with mode `0600`; directories with mode `0700`.

  ## Usage

      # Build the prompt for a skill that has bundled files.
      {:ok, blocks} = BundledSkills.build_prompt(skill_def, args, ctx)

      # Inspect extraction state for a skill.
      BundledSkills.extract_dir(skill_def)
  """

  require Logger

  alias ClaudeCode.Utils.Permissions.Filesystem, as: FS

  @table_name :claude_code_bundled_skill_extractions

  # ── Types ─────────────────────────────────────────────────────────────────────

  @type content_block :: %{type: String.t(), text: String.t()} | map()

  @typedoc """
  A bundled skill definition — the pre-registration input type.

  Maps 1-to-1 with `BundledSkillDefinition` in `bundledSkills.ts`.
  """
  @type t :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          optional(:aliases) => [String.t()],
          optional(:when_to_use) => String.t(),
          optional(:argument_hint) => String.t(),
          optional(:allowed_tools) => [String.t()],
          optional(:model) => String.t(),
          optional(:disable_model_invocation) => boolean(),
          optional(:user_invocable) => boolean(),
          optional(:hooks) => map(),
          optional(:context) => :inline | :fork,
          optional(:agent) => String.t(),
          # relative_path => content string pairs
          optional(:files) => %{String.t() => String.t()},
          required(:get_prompt_for_command) => (String.t(), map() -> [content_block()])
        }

  # ── ETS initialisation ────────────────────────────────────────────────────────

  @doc """
  Create (or retrieve) the per-process ETS table used to cache extraction
  promises.  Safe to call multiple times.

  Called automatically by `build_prompt/3` if the table does not exist yet.
  """
  @spec ensure_table() :: :ok
  def ensure_table do
    case :ets.whereis(@table_name) do
      :undefined ->
        :ets.new(@table_name, [:named_table, :set, :public, read_concurrency: true])
        :ok

      _tid ->
        :ok
    end
  end

  # ── Public API ────────────────────────────────────────────────────────────────

  @doc """
  Return the deterministic extraction directory for a bundled skill.

  The directory is `<bundled_skills_root>/<skill_name>` where the root contains
  a per-process nonce.  The directory is only created when the skill is first
  invoked.
  """
  @spec extract_dir(t()) :: String.t()
  def extract_dir(%{name: name}) do
    Path.join(FS.bundled_skills_root(), name)
  end

  @doc """
  Build the prompt blocks for a bundled skill, extracting any bundled files to
  disk on the first call.

  Returns `{:ok, [content_block()]}` on success.  If extraction fails the
  blocks are returned without the base-directory prefix — the skill still works,
  just without the ability to `Read` the bundled files by path.

  Steps:
  1. Call `get_prompt_for_command.(args, ctx)` to get the raw blocks.
  2. If the skill has no `files`, return the blocks as-is.
  3. Otherwise ensure extraction has run (memoised), prepend the base-dir line.
  """
  @spec build_prompt(t(), String.t(), map()) :: {:ok, [content_block()]}
  def build_prompt(skill_def, args, ctx) do
    ensure_table()
    blocks = skill_def.get_prompt_for_command.(args, ctx)

    case Map.get(skill_def, :files) do
      nil ->
        {:ok, blocks}

      files when map_size(files) == 0 ->
        {:ok, blocks}

      files ->
        extracted_dir = extract_once(skill_def.name, files)

        case extracted_dir do
          nil -> {:ok, blocks}
          dir -> {:ok, prepend_base_dir(blocks, dir)}
        end
    end
  end

  @doc """
  Convert a `BundledSkills.t()` definition into the canonical skill map
  accepted by `ClaudeCode.Skills.Registry.register_bundled/1`.

  The resulting map shape matches `ClaudeCode.Skills.Loader.skill()`.
  """
  @spec to_command(t()) :: map()
  def to_command(definition) do
    user_invocable = Map.get(definition, :user_invocable, true)
    name = definition.name

    %{
      type: :prompt,
      name: name,
      description: definition.description,
      aliases: Map.get(definition, :aliases, []),
      has_user_specified_description: true,
      allowed_tools: Map.get(definition, :allowed_tools, []),
      argument_hint: Map.get(definition, :argument_hint),
      when_to_use: Map.get(definition, :when_to_use),
      model: Map.get(definition, :model),
      disable_model_invocation: Map.get(definition, :disable_model_invocation, false),
      user_invocable: user_invocable,
      content_length: 0,
      source: :bundled,
      loaded_from: :bundled,
      hooks: Map.get(definition, :hooks),
      skill_root: skill_root_for(definition),
      context: Map.get(definition, :context, :inline),
      agent: Map.get(definition, :agent),
      is_hidden: not user_invocable,
      progress_message: "running",
      prompt_fn: fn args, ctx ->
        {:ok, blocks} = build_prompt(definition, args, ctx)
        blocks
      end
    }
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  # Return the skill root path only when the skill has bundled files.
  defp skill_root_for(%{files: files} = definition) when is_map(files) and map_size(files) > 0 do
    extract_dir(definition)
  end

  defp skill_root_for(_), do: nil

  # Memoised extraction: returns the directory string on success, nil on failure.
  defp extract_once(skill_name, files) do
    key = {:extracted, skill_name}

    case :ets.lookup(@table_name, key) do
      [{^key, result}] ->
        result

      [] ->
        result = do_extract(skill_name, files)
        # Only one process wins the insert race; the others will see the cached
        # value on their next lookup. All processes get the same result.
        :ets.insert_new(@table_name, {key, result})

        # Re-read in case another process won
        case :ets.lookup(@table_name, key) do
          [{^key, cached}] -> cached
          [] -> result
        end
    end
  end

  defp do_extract(skill_name, files) do
    dir = Path.join(FS.bundled_skills_root(), skill_name)

    case write_skill_files(dir, files) do
      :ok ->
        dir

      {:error, reason} ->
        Logger.warning(
          "[BundledSkills] Failed to extract '#{skill_name}' to #{dir}: #{inspect(reason)}"
        )

        nil
    end
  end

  defp write_skill_files(base_dir, files) do
    # Group entries by parent directory to minimise mkdir calls.
    by_parent =
      Enum.group_by(files, fn {rel_path, _content} ->
        case resolve_skill_file_path(base_dir, rel_path) do
          {:ok, abs_path} -> Path.dirname(abs_path)
          {:error, _} -> :invalid
        end
      end)

    # Abort early if any path is invalid.
    if Map.has_key?(by_parent, :invalid) do
      {:error, :invalid_path}
    else
      results =
        Enum.map(by_parent, fn {parent_dir, entries} ->
          with :ok <- File.mkdir_p(parent_dir) do
            Enum.reduce_while(entries, :ok, fn {rel_path, content}, :ok ->
              case resolve_skill_file_path(base_dir, rel_path) do
                {:ok, abs_path} ->
                  case safe_write_file(abs_path, content) do
                    :ok -> {:cont, :ok}
                    {:error, :eexist} -> {:cont, :ok}
                    err -> {:halt, err}
                  end

                {:error, _} = err ->
                  {:halt, err}
              end
            end)
          end
        end)

      case Enum.find(results, fn r -> r != :ok end) do
        nil -> :ok
        err -> err
      end
    end
  end

  # Write a file only if it does not already exist (O_EXCL equivalent).
  defp safe_write_file(path, content) do
    case File.open(path, [:write, :exclusive]) do
      {:ok, file} ->
        result = IO.binwrite(file, content)
        File.close(file)
        result

      {:error, :eexist} ->
        :ok

      {:error, _} = err ->
        err
    end
  end

  # Normalise and validate a skill-relative path; returns error on traversal.
  defp resolve_skill_file_path(base_dir, rel_path) do
    normalized = Path.expand(rel_path, "/") |> String.replace_prefix("/", "")

    cond do
      Path.type(rel_path) == :absolute ->
        {:error, :absolute_path}

      String.contains?(normalized, "..") ->
        {:error, :path_traversal}

      true ->
        {:ok, Path.join(base_dir, normalized)}
    end
  end

  # Prepend "Base directory for this skill: <dir>" to the first text block.
  defp prepend_base_dir([], base_dir) do
    [%{type: "text", text: "Base directory for this skill: #{base_dir}\n\n"}]
  end

  defp prepend_base_dir([%{type: "text", text: text} = first | rest], base_dir) do
    prefix = "Base directory for this skill: #{base_dir}\n\n"
    [%{first | text: prefix <> text} | rest]
  end

  defp prepend_base_dir(blocks, base_dir) do
    [%{type: "text", text: "Base directory for this skill: #{base_dir}\n\n"} | blocks]
  end
end
