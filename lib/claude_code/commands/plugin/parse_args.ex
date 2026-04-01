defmodule ClaudeCode.Commands.Plugin.ParseArgs do
  @moduledoc """
  Parse `/plugin` sub-command arguments into a structured command map.

  Ported from: src/commands/plugin/parseArgs.ts

  ## Recognised sub-commands

      /plugin                         → %{type: :menu}
      /plugin help | --help | -h      → %{type: :help}
      /plugin install [target]        → %{type: :install, plugin: ..., marketplace: ...}
      /plugin manage                  → %{type: :manage}
      /plugin uninstall [plugin]      → %{type: :uninstall, plugin: ...}
      /plugin enable   [plugin]       → %{type: :enable, plugin: ...}
      /plugin disable  [plugin]       → %{type: :disable, plugin: ...}
      /plugin validate [path]         → %{type: :validate, path: ...}
      /plugin marketplace [action]    → %{type: :marketplace, action: ..., target: ...}

  `install` accepts:
    - `plugin@marketplace`  — explicit plugin + marketplace source
    - `https://…` / `file://…` / `./path`  — treat as marketplace URL
    - `plugin-name`          — plugin name (browse all known marketplaces)
  """

  @type parsed_command ::
          %{type: :menu}
          | %{type: :help}
          | %{type: :install, plugin: String.t() | nil, marketplace: String.t() | nil}
          | %{type: :manage}
          | %{type: :uninstall, plugin: String.t() | nil}
          | %{type: :enable, plugin: String.t() | nil}
          | %{type: :disable, plugin: String.t() | nil}
          | %{type: :validate, path: String.t() | nil}
          | %{type: :marketplace, action: atom() | nil, target: String.t() | nil}

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Parse the args string into a `parsed_command()` map.
  """
  @spec parse(String.t() | nil) :: parsed_command()
  def parse(nil), do: %{type: :menu}
  def parse(""), do: %{type: :menu}

  def parse(args) when is_binary(args) do
    [command | rest] =
      args
      |> String.trim()
      |> String.split(~r/\s+/, trim: true)
      |> then(fn
        [] -> [""]
        parts -> parts
      end)

    case String.downcase(command) do
      c when c in ["help", "--help", "-h"] ->
        %{type: :help}

      c when c in ["install", "i"] ->
        parse_install(rest)

      "manage" ->
        %{type: :manage}

      "uninstall" ->
        %{type: :uninstall, plugin: List.first(rest)}

      "enable" ->
        %{type: :enable, plugin: List.first(rest)}

      "disable" ->
        %{type: :disable, plugin: List.first(rest)}

      "validate" ->
        path = rest |> Enum.join(" ") |> String.trim()
        %{type: :validate, path: if(path == "", do: nil, else: path)}

      c when c in ["marketplace", "market"] ->
        parse_marketplace(rest)

      _ ->
        %{type: :menu}
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp parse_install([]) do
    %{type: :install, plugin: nil, marketplace: nil}
  end

  defp parse_install([target | _]) do
    cond do
      # plugin@marketplace format
      String.contains?(target, "@") ->
        [plugin, marketplace] = String.split(target, "@", parts: 2)
        %{type: :install, plugin: plugin, marketplace: marketplace}

      # URL or path — treat as marketplace source
      marketplace_like?(target) ->
        %{type: :install, plugin: nil, marketplace: target}

      # Plain name — treat as plugin name
      true ->
        %{type: :install, plugin: target, marketplace: nil}
    end
  end

  defp marketplace_like?(target) do
    String.starts_with?(target, "http://") or
      String.starts_with?(target, "https://") or
      String.starts_with?(target, "file://") or
      String.contains?(target, "/") or
      String.contains?(target, "\\")
  end

  defp parse_marketplace([]) do
    %{type: :marketplace, action: nil, target: nil}
  end

  defp parse_marketplace([action | rest]) do
    target = rest |> Enum.join(" ") |> String.trim()
    target = if target == "", do: nil, else: target

    action_atom =
      case String.downcase(action) do
        "add" -> :add
        "remove" -> :remove
        "rm" -> :remove
        "update" -> :update
        "list" -> :list
        _ -> nil
      end

    if action_atom do
      %{type: :marketplace, action: action_atom, target: target}
    else
      %{type: :marketplace, action: nil, target: nil}
    end
  end
end
