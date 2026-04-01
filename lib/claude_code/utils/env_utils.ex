defmodule ClaudeCode.Utils.EnvUtils do
  @moduledoc """
  Environment variable helpers and Claude-specific directory resolution.

  Ported from: src/utils/envUtils.ts

  ## Overview

  Provides typed helpers for reading environment variables, resolving the
  Claude configuration home directory, and detecting cloud-provider modes.

  ## Key Functions

    * `get_claude_config_home_dir/0` — Resolves `~/.claude` or `CLAUDE_CONFIG_DIR`.
    * `is_env_truthy/1` — Returns true for `1 / true / yes / on`.
    * `is_env_defined_falsy/1` — Returns true for `0 / false / no / off`.
    * `is_bare_mode/0` — True when `CLAUDE_CODE_SIMPLE` is set or `--bare` is in argv.
    * `parse_env_vars/1` — Parses `KEY=VALUE` strings into a map.
    * `get_aws_region/0` — AWS region with fallback to `us-east-1`.
    * `get_default_vertex_region/0` — Vertex AI region fallback.
    * `get_vertex_region_for_model/1` — Per-model Vertex AI region override.
    * `should_maintain_project_working_dir/0` — Bash working-dir policy.
    * `is_running_on_homespace/0` — True for ant internal cloud environment.
    * `get_teams_dir/0` — Path to the `teams/` subdirectory of the config dir.
  """

  @vertex_region_overrides [
    {"claude-haiku-4-5", "VERTEX_REGION_CLAUDE_HAIKU_4_5"},
    {"claude-3-5-haiku", "VERTEX_REGION_CLAUDE_3_5_HAIKU"},
    {"claude-3-5-sonnet", "VERTEX_REGION_CLAUDE_3_5_SONNET"},
    {"claude-3-7-sonnet", "VERTEX_REGION_CLAUDE_3_7_SONNET"},
    {"claude-opus-4-1", "VERTEX_REGION_CLAUDE_4_1_OPUS"},
    {"claude-opus-4", "VERTEX_REGION_CLAUDE_4_0_OPUS"},
    {"claude-sonnet-4-6", "VERTEX_REGION_CLAUDE_4_6_SONNET"},
    {"claude-sonnet-4-5", "VERTEX_REGION_CLAUDE_4_5_SONNET"},
    {"claude-sonnet-4", "VERTEX_REGION_CLAUDE_4_0_SONNET"}
  ]

  # ---------------------------------------------------------------------------
  # Config home directory
  # ---------------------------------------------------------------------------

  @doc """
  Returns the Claude configuration home directory.

  Uses `CLAUDE_CONFIG_DIR` if set, otherwise `~/.claude`.

  The result is NFC-normalised for consistency on macOS.

  ## Examples

      iex> ClaudeCode.Utils.EnvUtils.get_claude_config_home_dir()
      |> String.ends_with?(".claude")
      true
  """
  @spec get_claude_config_home_dir() :: String.t()
  def get_claude_config_home_dir do
    dir =
      case System.get_env("CLAUDE_CONFIG_DIR") do
        nil -> Path.join(System.user_home!(), ".claude")
        custom -> custom
      end

    # NFC normalisation for macOS path consistency
    :unicode.characters_to_nfc_binary(dir) |> to_string()
  end

  @doc """
  Returns the path to the `teams/` directory inside the Claude config dir.
  """
  @spec get_teams_dir() :: String.t()
  def get_teams_dir do
    Path.join(get_claude_config_home_dir(), "teams")
  end

  # ---------------------------------------------------------------------------
  # Env var helpers
  # ---------------------------------------------------------------------------

  @doc """
  Returns `true` when `env_var` is a truthy value (`1`, `true`, `yes`, `on`).

  Accepts a string, boolean, or `nil`.

  ## Examples

      iex> ClaudeCode.Utils.EnvUtils.is_env_truthy("1")
      true
      iex> ClaudeCode.Utils.EnvUtils.is_env_truthy("false")
      false
      iex> ClaudeCode.Utils.EnvUtils.is_env_truthy(nil)
      false
  """
  @spec is_env_truthy(String.t() | boolean() | nil) :: boolean()
  def is_env_truthy(nil), do: false
  def is_env_truthy(false), do: false
  def is_env_truthy(true), do: true
  def is_env_truthy(""), do: false

  def is_env_truthy(val) when is_binary(val) do
    val |> String.downcase() |> String.trim() |> then(&(&1 in ["1", "true", "yes", "on"]))
  end

  @doc """
  Returns `true` when `env_var` is an explicitly falsy value (`0`, `false`,
  `no`, `off`).  Returns `false` for `nil` (unset).

  ## Examples

      iex> ClaudeCode.Utils.EnvUtils.is_env_defined_falsy("0")
      true
      iex> ClaudeCode.Utils.EnvUtils.is_env_defined_falsy(nil)
      false
  """
  @spec is_env_defined_falsy(String.t() | boolean() | nil) :: boolean()
  def is_env_defined_falsy(nil), do: false
  def is_env_defined_falsy(false), do: true
  def is_env_defined_falsy(true), do: false
  def is_env_defined_falsy(""), do: false

  def is_env_defined_falsy(val) when is_binary(val) do
    val |> String.downcase() |> String.trim() |> then(&(&1 in ["0", "false", "no", "off"]))
  end

  @doc """
  Returns `true` when running in bare / simple mode.

  Bare mode is indicated by `CLAUDE_CODE_SIMPLE` being truthy or `--bare`
  appearing in the OS command-line arguments (`System.argv/0`).
  """
  @spec is_bare_mode() :: boolean()
  def is_bare_mode do
    is_env_truthy(System.get_env("CLAUDE_CODE_SIMPLE")) or
      "--bare" in System.argv()
  end

  @doc """
  Parses `raw_env_args` (a list of `"KEY=VALUE"` strings) into a string map.

  Raises `ArgumentError` when a string does not contain `=`.

  ## Examples

      iex> ClaudeCode.Utils.EnvUtils.parse_env_vars(["FOO=bar", "BAZ=qux=quux"])
      %{"FOO" => "bar", "BAZ" => "qux=quux"}
  """
  @spec parse_env_vars([String.t()] | nil) :: %{String.t() => String.t()}
  def parse_env_vars(nil), do: %{}

  def parse_env_vars(raw_env_args) when is_list(raw_env_args) do
    Enum.reduce(raw_env_args, %{}, fn env_str, acc ->
      case String.split(env_str, "=", parts: 2) do
        [key, value] when key != "" ->
          Map.put(acc, key, value)

        _ ->
          raise ArgumentError,
            message:
              "Invalid environment variable format: #{env_str}, " <>
                "environment variables should be added as: -e KEY1=value1 -e KEY2=value2"
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Cloud providers
  # ---------------------------------------------------------------------------

  @doc """
  Returns the AWS region, defaulting to `us-east-1`.

  Checks `AWS_REGION`, then `AWS_DEFAULT_REGION`.
  """
  @spec get_aws_region() :: String.t()
  def get_aws_region do
    System.get_env("AWS_REGION") ||
      System.get_env("AWS_DEFAULT_REGION") ||
      "us-east-1"
  end

  @doc """
  Returns the default Vertex AI region.

  Uses `CLOUD_ML_REGION` if set, otherwise `us-east5`.
  """
  @spec get_default_vertex_region() :: String.t()
  def get_default_vertex_region do
    System.get_env("CLOUD_ML_REGION") || "us-east5"
  end

  @doc """
  Returns the Vertex AI region for `model`, applying per-model environment
  variable overrides.

  Falls back to `get_default_vertex_region/0` when no override applies.
  """
  @spec get_vertex_region_for_model(String.t() | nil) :: String.t()
  def get_vertex_region_for_model(nil), do: get_default_vertex_region()

  def get_vertex_region_for_model(model) when is_binary(model) do
    override =
      Enum.find_value(@vertex_region_overrides, fn {prefix, env_var} ->
        if String.starts_with?(model, prefix) do
          System.get_env(env_var) || get_default_vertex_region()
        end
      end)

    override || get_default_vertex_region()
  end

  @doc """
  Returns `true` when the bash tool should maintain the project working
  directory (reset to original after each command).
  """
  @spec should_maintain_project_working_dir() :: boolean()
  def should_maintain_project_working_dir do
    is_env_truthy(System.get_env("CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR"))
  end

  @doc """
  Returns `true` when running on Homespace (Anthropic internal cloud).

  Requires both `USER_TYPE=ant` and `COO_RUNNING_ON_HOMESPACE` being truthy.
  """
  @spec is_running_on_homespace() :: boolean()
  def is_running_on_homespace do
    System.get_env("USER_TYPE") == "ant" and
      is_env_truthy(System.get_env("COO_RUNNING_ON_HOMESPACE"))
  end
end
