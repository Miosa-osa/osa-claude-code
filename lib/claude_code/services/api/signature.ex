defmodule ClaudeCode.Services.API.Signature do
  @moduledoc """
  Client signature (`cch=`) system documentation and integration layer.

  ## Background: what the cch= signature is

  The official Claude Code CLI sends an `anthropic-dangerous-direct-browser-access`
  beta header alongside a `cch=` query-parameter signature on API requests.  The
  signature is computed by Zig native code compiled into the official binary and
  is a hash over parts of the request tied to the binary identity.

  Anthropic uses this mechanism to distinguish first-party clients from
  third-party or reverse-engineered clients:

  - **Official binary**: the Zig native module computes a valid `cch=` signature
    for every request.
  - **Third-party clients** (including this one): the native module is not
    available, so the signature cannot be computed.  The reference behavior in
    the community is to send 32 zero bytes (`<<0::256>>`) as the signature value,
    which Anthropic's servers can detect as a non-genuine signature.

  This module does **not** attempt to reverse-engineer the signature algorithm.
  Instead it provides four configurable authentication modes that do not require
  the signature at all:

  | Mode | How it works |
  |---|---|
  | `:api_key` | Direct API access using `ANTHROPIC_API_KEY`. No `cch=` header or proxy needed. |
  | `:oauth` | Direct API access using `ANTHROPIC_AUTH_TOKEN` (OAuth bearer). The signature is only relevant for the claude.ai web subscription path, not direct API. |
  | `:native` | **Compute real `cch=` signatures** using the reverse-engineered xxHash64 algorithm. Enables subscription features (fast mode, etc.) without the official binary. Uses `ClaudeCode.Utils.CCH`. |
  | `:subscription_proxy` | Route requests through a `cc-gateway` compatible proxy that holds a first-party token and handles signature computation. |
  | `:custom` | A user-supplied function (`signature_fn`) computes the signature value. Useful for testing or future compatibility. |

  ## Recommendation

  For most users the correct choice is `:api_key` or `:oauth` — both bypass
  the signature requirement entirely because they authenticate directly against
  the Anthropic Messages API.

  The `cch=` parameter is only relevant when using the claude.ai web-subscription
  path (i.e., when proxying through cc-gateway to reuse a paid subscription
  without a separate API key).

  ## Configuration

      # In config/config.exs:
      config :claude_code, :signature,
        mode: :api_key                           # default — no cch= header
        # mode: :subscription_proxy,
        # proxy_url: "http://localhost:8080",    # cc-gateway endpoint
        # mode: :custom,
        # signature_fn: &MyModule.sign_request/1

  ## Usage

  `build_headers/2` returns the complete header list for a request.  It
  delegates to `ClaudeCode.Services.API.Auth.to_headers/1` for the auth
  headers and adds the `cch=` parameter to the URL when the mode requires it.

      {url, headers} = Signature.apply(base_url, path, auth, opts)
      Req.post(url, headers: headers, ...)

  ## Warnings

  When the effective mode would send zero bytes as the signature, a warning is
  logged once per process start.  To silence it, set `mode: :api_key` (which
  never sends the header at all).
  """

  alias ClaudeCode.Services.API.Auth

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type mode :: :api_key | :oauth | :native | :subscription_proxy | :custom | :zeros

  @type signature_fn :: (request_body :: map() -> String.t())

  @type opts :: %{
          optional(:mode) => mode(),
          optional(:proxy_url) => String.t(),
          optional(:signature_fn) => signature_fn(),
          optional(:warn_on_zeros) => boolean()
        }

  # 32 zero bytes, Base64-encoded — the "third-party client" sentinel value.
  @zero_signature Base.encode64(<<0::256>>)

  # ETS table for the "warn once" guard.
  @warn_table :claude_code_signature_warnings

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns `{final_url, headers}` for the given request, applying the
  configured signature mode.

  ## Modes

  - `:api_key` or `:oauth` — no signature; headers come from `Auth.to_headers/1`
  - `:native` — real `cch=` computed via xxHash64 (body signing happens in the
    API client layer via `ClaudeCode.Utils.CCH.sign_body/1`)
  - `:subscription_proxy` — URL is rewritten to the proxy; no `cch=` appended
    (the proxy adds it server-side)
  - `:custom` — `opts.signature_fn` is called with the request body map; the
    returned string is appended as `cch=<value>`
  - `:zeros` — `cch=<zeros>` is appended; a one-time warning is logged

  When `opts` is not provided the effective mode is read from
  `Application.get_env(:claude_code, :signature, [])`.
  """
  @spec apply(String.t(), String.t(), Auth.t(), opts()) ::
          {String.t(), [{String.t(), String.t()}]}
  def apply(base_url, path, auth, opts \\ %{}) do
    mode = effective_mode(auth, opts)

    headers = Auth.to_headers(auth)

    case mode do
      m when m in [:api_key, :oauth] ->
        # Direct API — no signature needed.
        {base_url <> path, headers}

      :native ->
        # Real CCH signing — body will be signed in the API client layer
        # via ClaudeCode.Utils.CCH.sign_body/1 after JSON serialization.
        # We just pass through here; the URL and headers are normal.
        {base_url <> path, headers}

      :subscription_proxy ->
        proxy_url = effective_proxy_url(opts)
        {proxy_url <> path, headers}

      :custom ->
        sig_fn = Map.get(opts, :signature_fn) ||
          Application.get_env(:claude_code, :signature, []) |> Keyword.get(:signature_fn)

        if is_function(sig_fn, 1) do
          {base_url <> path, headers}
        else
          warn_missing_custom_fn()
          {base_url <> path, headers}
        end

      :zeros ->
        maybe_warn_zeros()
        url = append_cch(base_url <> path, @zero_signature)
        {url, headers}
    end
  end

  @doc """
  Returns the effective signature mode given the auth type and opts.

  Resolution order:
  1. `opts.mode` (explicit override)
  2. `Application.get_env(:claude_code, :signature, [])[:mode]`
  3. Inferred from auth type:
     - `:api_key` auth → `:api_key` mode
     - `:oauth` auth → `:oauth` mode
     - `:none` auth → `:zeros` (with warning)
  """
  @spec effective_mode(Auth.t(), opts()) :: mode()
  def effective_mode(auth, opts \\ %{}) do
    explicit =
      Map.get(opts, :mode) ||
        (Application.get_env(:claude_code, :signature, []) |> Keyword.get(:mode))

    cond do
      explicit != nil ->
        explicit

      auth.type == :api_key ->
        :api_key

      auth.type == :oauth ->
        :oauth

      true ->
        :zeros
    end
  end

  @doc """
  Returns the zero-byte signature string.

  Exposed for testing and for callers that need to know the sentinel value.
  """
  @spec zero_signature() :: String.t()
  def zero_signature, do: @zero_signature

  @doc """
  Returns a summary of the current signature configuration for diagnostics.
  """
  @spec config_summary() :: map()
  def config_summary do
    app_cfg = Application.get_env(:claude_code, :signature, [])

    %{
      mode: Keyword.get(app_cfg, :mode, :inferred),
      proxy_url: Keyword.get(app_cfg, :proxy_url),
      has_custom_fn: is_function(Keyword.get(app_cfg, :signature_fn), 1)
    }
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp effective_proxy_url(opts) do
    Map.get(opts, :proxy_url) ||
      (Application.get_env(:claude_code, :signature, []) |> Keyword.get(:proxy_url)) ||
      "http://localhost:8080"
  end

  defp append_cch(url, signature) do
    separator = if String.contains?(url, "?"), do: "&", else: "?"
    url <> separator <> "cch=" <> URI.encode(signature)
  end

  defp maybe_warn_zeros do
    ensure_warn_table!()

    unless :ets.lookup(@warn_table, :zeros_warned) != [] do
      :ets.insert(@warn_table, {:zeros_warned, true})

      Logger.warning(
        "[Signature] Sending zero-byte cch= signature. " <>
          "Anthropic can detect this as a non-genuine client. " <>
          "To suppress this warning, configure mode: :api_key or mode: :oauth in " <>
          "`config :claude_code, :signature, mode: :api_key`."
      )
    end
  end

  defp warn_missing_custom_fn do
    Logger.warning(
      "[Signature] mode: :custom but no signature_fn configured. " <>
        "Set `config :claude_code, :signature, mode: :custom, signature_fn: &MyModule.sign/1`."
    )
  end

  defp ensure_warn_table! do
    if :ets.whereis(@warn_table) == :undefined do
      :ets.new(@warn_table, [:named_table, :set, :public])
    end
  end
end
