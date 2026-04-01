defmodule ClaudeCode.Services.RemoteManagedSettings.Types do
  @moduledoc """
  Shared types for the remote managed settings subsystem.

  Defines the canonical shapes for the API response and fetch result
  used across the remote-managed-settings modules.

  Ported from: src/services/remoteManagedSettings/types.ts
  """

  # ── Types ─────────────────────────────────────────────────────────────────

  @typedoc """
  Parsed response body from `GET /api/claude_code/settings`.

  - `:uuid`     — opaque settings UUID assigned by the server
  - `:checksum` — server-side checksum string (e.g. `"sha256:<hex>"`)
  - `:settings` — settings key-value map (arbitrary JSON object)
  """
  @type remote_managed_settings_response :: %{
          required(:uuid) => String.t(),
          required(:checksum) => String.t(),
          required(:settings) => map()
        }

  @typedoc """
  Result returned by a single fetch attempt.

  - `:success`    — whether the fetch (or cache hit) succeeded
  - `:settings`   — the settings map, `nil` for a 304 Not Modified (use cache),
                    or `%{}` for 204/404 (no settings configured)
  - `:checksum`   — the server-side checksum, if available
  - `:error`      — human-readable error message on failure
  - `:skip_retry` — when `true` the caller must not retry (e.g. auth error)
  """
  @type fetch_result :: %{
          required(:success) => boolean(),
          optional(:settings) => map() | nil,
          optional(:checksum) => String.t() | nil,
          optional(:error) => String.t(),
          optional(:skip_retry) => boolean()
        }

  @typedoc "Result of the managed-settings security check."
  @type security_check_result :: :approved | :rejected | :no_check_needed
end
