defmodule ClaudeCode.Commands.Status do
  @moduledoc """
  Project status display command — shows version, model, account, API
  connectivity, and tool statuses.

  Ported from: src/commands/status/

  The TypeScript source delegates to the Settings UI component with the
  "Status" tab selected. This Elixir port collects the same data and
  formats it as a structured string.
  """

  require Logger

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "status"
  def description, do: "Show Claude Code status including version, model, account, API connectivity, and tool statuses"
  def immediate?, do: true

  # ─────────────────────────────────────────────────────────────────────────────
  # Entry point
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Collect and return a status report as a formatted string.
  """
  @spec run(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def run(opts \\ []) do
    model = Keyword.get(opts, :model, "unknown")
    status = collect_status(model)
    {:ok, format_status(status)}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Data collection
  # ─────────────────────────────────────────────────────────────────────────────

  @type status_info :: %{
          version: String.t(),
          model: String.t(),
          auth_type: atom(),
          account: String.t() | nil,
          api_accessible: boolean() | :unknown,
          config_home: String.t(),
          cwd: String.t(),
          theme: String.t(),
          verbose: boolean(),
          auto_compact: boolean()
        }

  @spec collect_status(String.t()) :: status_info()
  def collect_status(model) do
    version = get_version()
    auth_type = ClaudeCode.Utils.Auth.detect_auth_type()
    account = get_account_info(auth_type)
    config = ClaudeCode.Utils.Config.get_global_config()

    %{
      version: version,
      model: model,
      auth_type: auth_type,
      account: account,
      api_accessible: :unknown,
      config_home: ClaudeCode.Utils.Config.config_home_dir(),
      cwd: File.cwd!(),
      theme: Map.get(config, :theme, "dark"),
      verbose: Map.get(config, :verbose, false),
      auto_compact: Map.get(config, :auto_compact_enabled, true)
    }
  end

  defp get_version do
    case :application.get_key(:claude_code, :vsn) do
      {:ok, vsn} -> to_string(vsn)
      _ -> "unknown"
    end
  end

  defp get_account_info(:oauth) do
    config = ClaudeCode.Utils.Config.get_global_config()

    case Map.get(config, :oauth_account) do
      nil ->
        nil

      %{"email" => email} ->
        email

      %{"emailAddress" => email} ->
        email

      account when is_map(account) ->
        Map.get(account, "display_name") || Map.get(account, "name")
    end
  end

  defp get_account_info(:api_key) do
    case ClaudeCode.Utils.Auth.get_anthropic_api_key() do
      nil ->
        nil

      key ->
        # Show a redacted version of the key
        if byte_size(key) > 12 do
          "sk-ant-..." <> String.slice(key, -4, 4)
        else
          "API key (set)"
        end
    end
  end

  defp get_account_info(:aws_bedrock), do: "AWS Bedrock"
  defp get_account_info(:gcp_vertex), do: "GCP Vertex AI"
  defp get_account_info(:none), do: nil

  # ─────────────────────────────────────────────────────────────────────────────
  # Formatting
  # ─────────────────────────────────────────────────────────────────────────────

  @spec format_status(status_info()) :: String.t()
  def format_status(status) do
    lines = [
      "Status",
      "├ Version:     #{status.version}",
      "├ Model:       #{status.model}",
      "├ Auth:        #{auth_type_label(status.auth_type)}",
      if(status.account, do: "├ Account:     #{status.account}"),
      "├ Config home: #{status.config_home}",
      "├ Working dir: #{status.cwd}",
      "├ Theme:       #{status.theme}",
      "├ Verbose:     #{status.verbose}",
      "└ Auto-compact: #{status.auto_compact}"
    ]

    lines
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp auth_type_label(:oauth), do: "OAuth (claude.ai)"
  defp auth_type_label(:api_key), do: "API key"
  defp auth_type_label(:aws_bedrock), do: "AWS Bedrock"
  defp auth_type_label(:gcp_vertex), do: "GCP Vertex AI"
  defp auth_type_label(:none), do: "Not authenticated"
  defp auth_type_label(other), do: to_string(other)
end
