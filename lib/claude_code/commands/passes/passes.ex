defmodule ClaudeCode.Commands.Passes do
  @moduledoc """
  Referral passes command — lets users share free weeks of Claude Code with
  friends and optionally earn extra usage via referral rewards.

  Ported from: src/commands/passes/

  The command is hidden until the referral eligibility cache is populated and
  the user is eligible. The description dynamically reflects whether a referrer
  reward is available.
  """

  require Logger

  @passes_url "https://claude.ai/code/passes"

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "passes"

  @doc "Description reflects whether a referrer reward is currently cached."
  def description do
    if cached_referrer_reward() do
      "Share a free week of Claude Code with friends and earn extra usage"
    else
      "Share a free week of Claude Code with friends"
    end
  end

  @doc "Hide the command until eligibility has been confirmed and cached."
  def hidden? do
    %{eligible: eligible, has_cache: has_cache} = check_cached_passes_eligibility()
    not eligible or not has_cache
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Open the passes page in the browser.

  Returns `{:ok, message}` or `{:error, reason}`.
  """
  @spec run() :: {:ok, String.t()} | {:error, String.t()}
  def run do
    url = build_url()
    open_browser(url)
  end

  defp build_url do
    # Append referral token if available
    case cached_referral_token() do
      nil -> @passes_url
      token -> "#{@passes_url}?ref=#{URI.encode(token)}"
    end
  end

  defp open_browser(url) do
    opener =
      cond do
        System.find_executable("xdg-open") -> "xdg-open"
        System.find_executable("open") -> "open"
        true -> nil
      end

    case opener do
      nil ->
        {:ok, "Share Claude Code passes at: #{url}"}

      cmd ->
        case System.cmd(cmd, [url], stderr_to_stdout: true) do
          {_, 0} -> {:ok, "Opening passes page in your browser…"}
          _ -> {:ok, "Could not open browser. Visit: #{url}"}
        end
    end
  rescue
    _ -> {:ok, "Visit: #{url}"}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Referral eligibility cache
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Check the locally cached referral eligibility.

  Returns `%{eligible: boolean, has_cache: boolean}`.

  The cache is populated by the background referral refresh task that runs
  at session start. Until it is populated, `has_cache` is `false` and the
  command stays hidden.
  """
  @spec check_cached_passes_eligibility() :: %{eligible: boolean(), has_cache: boolean()}
  def check_cached_passes_eligibility do
    cache_path = referral_cache_path()

    case File.read(cache_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, %{"eligible" => eligible}} ->
            %{eligible: eligible == true, has_cache: true}

          _ ->
            %{eligible: false, has_cache: false}
        end

      _ ->
        %{eligible: false, has_cache: false}
    end
  rescue
    _ -> %{eligible: false, has_cache: false}
  end

  @doc """
  Return the cached referrer reward description, or `nil` if none is cached.
  """
  @spec cached_referrer_reward() :: String.t() | nil
  def cached_referrer_reward do
    cache_path = referral_cache_path()

    case File.read(cache_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, %{"referrer_reward" => reward}} when is_binary(reward) -> reward
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  @doc "Return the cached referral token, or nil."
  @spec cached_referral_token() :: String.t() | nil
  def cached_referral_token do
    cache_path = referral_cache_path()

    case File.read(cache_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, %{"referral_token" => token}} when is_binary(token) -> token
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  @doc "Write the referral eligibility cache."
  @spec write_cache(map()) :: :ok | {:error, term()}
  def write_cache(data) when is_map(data) do
    path = referral_cache_path()
    File.mkdir_p!(Path.dirname(path))
    File.write(path, Jason.encode!(data))
  end

  defp referral_cache_path do
    Path.join(ClaudeCode.Utils.Config.config_home_dir(), "referral_cache.json")
  end

  @doc "Passes URL."
  def passes_url, do: @passes_url
end
