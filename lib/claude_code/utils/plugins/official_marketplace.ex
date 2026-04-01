defmodule ClaudeCode.Utils.Plugins.OfficialMarketplace do
  @moduledoc """
  Constants for the official Anthropic plugins marketplace.

  Mirrors `plugins/officialMarketplace.ts`.

  The official marketplace is hosted on GitHub and provides first-party
  plugins developed by Anthropic.
  """

  @doc """
  Source configuration for the official Anthropic plugins marketplace.
  Used when auto-installing the marketplace on startup.
  """
  def official_marketplace_source do
    %{"source" => "github", "repo" => "anthropics/claude-plugins-official"}
  end

  @doc """
  Display name for the official marketplace.
  This is the name under which the marketplace will be registered
  in the `known_marketplaces.json` file.
  """
  def official_marketplace_name, do: "claude-plugins-official"
end
