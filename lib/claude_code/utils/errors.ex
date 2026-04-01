defmodule ClaudeCode.Utils.Errors do
  @moduledoc """
  Error types and helper functions for classifying and normalizing errors.

  Ported from: src/utils/errors.ts

  ## Overview

  Defines the core error hierarchy used throughout Claude Code along with
  utility functions for extracting information from caught errors in a
  type-safe way.

  ## Error Types

    * `ClaudeError` — Base error for Claude Code internal errors.
    * `AbortError` — Signals that an operation was intentionally aborted.
    * `ConfigParseError` — Configuration file could not be parsed.
    * `ShellError` — A shell command exited with a non-zero status.
    * `TeleportOperationError` — A Teleport operation failed.

  ## Helper Functions

    * `is_abort_error/1` — Returns true for any abort-shaped exception.
    * `to_error/1` — Normalises any value into a map with at least a `:message` key.
    * `error_message/1` — Extracts a string message from any value.
    * `errno_code/1` — Extracts a POSIX error code atom from a File.Error / erlang error.
    * `is_enoent/1` — True when the error is an ENOENT (no such file).
    * `is_fs_inaccessible/1` — True when the error means a path is missing or inaccessible.
    * `short_error_stack/2` — Extracts an abbreviated error message suitable for model context.
  """

  # ---------------------------------------------------------------------------
  # Exception definitions
  # ---------------------------------------------------------------------------

  defmodule ClaudeError do
    @moduledoc "Base exception for Claude Code internal errors."
    defexception [:message]

    @impl true
    def exception(message) when is_binary(message), do: %__MODULE__{message: message}
  end

  defmodule AbortError do
    @moduledoc "Signals that an operation was intentionally aborted."
    defexception [:message]

    @impl true
    def exception(opts) when is_list(opts) do
      %__MODULE__{message: Keyword.get(opts, :message, "Operation aborted")}
    end

    def exception(message) when is_binary(message), do: %__MODULE__{message: message}
  end

  defmodule ConfigParseError do
    @moduledoc """
    Raised when a configuration file cannot be parsed.

    Includes the file path that failed and the default configuration that
    should be used as a fallback.
    """
    defexception [:message, :file_path, :default_config]

    @impl true
    def exception(opts) do
      %__MODULE__{
        message: Keyword.fetch!(opts, :message),
        file_path: Keyword.fetch!(opts, :file_path),
        default_config: Keyword.get(opts, :default_config)
      }
    end
  end

  defmodule ShellError do
    @moduledoc """
    Raised when a shell command exits with a non-zero status.

    Captures stdout, stderr, exit code, and whether the command was
    interrupted by a signal.
    """
    defexception [:message, :stdout, :stderr, :code, :interrupted]

    @impl true
    def exception(opts) do
      %__MODULE__{
        message: "Shell command failed",
        stdout: Keyword.get(opts, :stdout, ""),
        stderr: Keyword.get(opts, :stderr, ""),
        code: Keyword.fetch!(opts, :code),
        interrupted: Keyword.get(opts, :interrupted, false)
      }
    end
  end

  defmodule TeleportOperationError do
    @moduledoc "Raised when a Teleport operation fails."
    defexception [:message, :formatted_message]

    @impl true
    def exception(opts) do
      %__MODULE__{
        message: Keyword.fetch!(opts, :message),
        formatted_message: Keyword.fetch!(opts, :formatted_message)
      }
    end
  end

  defmodule MalformedCommandError do
    @moduledoc "Raised when a slash command is malformed."
    defexception [:message]

    @impl true
    def exception(message) when is_binary(message), do: %__MODULE__{message: message}
  end

  defmodule TelemetrySafeError do
    @moduledoc """
    An error whose message is safe to log to telemetry (no PII or file paths).

    Carries a `telemetry_message` that may differ from the user-visible
    `message` when the user-visible version includes file paths or code that
    should not be sent to telemetry.
    """
    defexception [:message, :telemetry_message]

    @impl true
    def exception(opts) when is_list(opts) do
      msg = Keyword.fetch!(opts, :message)

      %__MODULE__{
        message: msg,
        telemetry_message: Keyword.get(opts, :telemetry_message, msg)
      }
    end

    def exception(message) when is_binary(message) do
      %__MODULE__{message: message, telemetry_message: message}
    end
  end

  # ---------------------------------------------------------------------------
  # Public helpers
  # ---------------------------------------------------------------------------

  @doc """
  Returns true if `e` is any kind of abort-shaped error.

  Covers `AbortError` exceptions, `{:error, :aborted}` tuples, and
  maps/structs whose `:message` is "Operation aborted".
  """
  @spec is_abort_error(term()) :: boolean()
  def is_abort_error(%AbortError{}), do: true
  def is_abort_error({:error, :aborted}), do: true
  def is_abort_error(%{message: "Operation aborted"}), do: true
  def is_abort_error(_), do: false

  @doc """
  Normalises an arbitrary term into an error map with at least a `:message` key.

  If the term is already an exception struct it is returned as-is.  For other
  terms a plain map `%{message: inspect(term)}` is returned.
  """
  @spec to_error(term()) :: map()
  def to_error(%{__exception__: true} = e), do: e
  def to_error(term), do: %{message: inspect(term)}

  @doc """
  Extracts a string message from any error-like value.

  Handles exception structs, maps with a `:message` key, `{:error, reason}`
  tuples, atoms, and raw strings.
  """
  @spec error_message(term()) :: String.t()
  def error_message(%{message: msg}) when is_binary(msg), do: msg
  def error_message(%{message: msg}), do: inspect(msg)
  def error_message({:error, reason}), do: inspect(reason)
  def error_message(s) when is_binary(s), do: s
  def error_message(a) when is_atom(a), do: Atom.to_string(a)
  def error_message(term), do: inspect(term)

  @doc """
  Extracts the POSIX error code from a File.Error or similar struct.

  Returns the `:reason` atom (e.g., `:enoent`, `:eacces`) or `nil` when
  the error carries no POSIX code.
  """
  @spec errno_code(term()) :: atom() | nil
  def errno_code(%File.Error{reason: reason}), do: reason
  def errno_code(%{reason: reason}) when is_atom(reason), do: reason
  def errno_code(_), do: nil

  @doc """
  Returns true when the error indicates a file or directory does not exist.
  """
  @spec is_enoent(term()) :: boolean()
  def is_enoent(e), do: errno_code(e) == :enoent

  @doc """
  Returns true when the error means a path is missing, inaccessible, or
  structurally unreachable.

  Covers: `:enoent`, `:eacces`, `:eperm`, `:enotdir`, `:eloop`.
  """
  @spec is_fs_inaccessible(term()) :: boolean()
  def is_fs_inaccessible(e) do
    errno_code(e) in [:enoent, :eacces, :eperm, :enotdir, :eloop]
  end

  @doc """
  Returns a shortened representation of an error suitable for including in
  model context.

  For exception structs with a `:message` field up to `max_frames` stack
  frames are included (if available).  For other terms `inspect/1` is used.

  The Erlang/Elixir equivalent of stack frames are not always available at
  runtime, so this mostly returns the message with a note about the type.
  """
  @spec short_error_stack(term(), non_neg_integer()) :: String.t()
  def short_error_stack(e, max_frames \\ 5)

  def short_error_stack(%{__exception__: true} = e, _max_frames) do
    Exception.message(e)
  end

  def short_error_stack(e, _max_frames), do: inspect(e)

  @doc """
  Checks whether two error messages are exactly equal.

  Mirrors TypeScript's `hasExactErrorMessage`.
  """
  @spec has_exact_error_message(term(), String.t()) :: boolean()
  def has_exact_error_message(%{message: msg}, expected), do: msg == expected
  def has_exact_error_message(_, _), do: false

  @doc """
  Classifies an HTTP error response into a broad category.

  Returns one of: `:auth`, `:timeout`, `:network`, `:http`, `:other`.

  `error` is expected to be a map such as one returned by `Req` or `Finch`
  with optional keys `:status` and `:reason`.
  """
  @type http_error_kind :: :auth | :timeout | :network | :http | :other

  @spec classify_http_error(term()) :: %{kind: http_error_kind(), status: integer() | nil, message: String.t()}
  def classify_http_error(%{status: status}) when status in [401, 403] do
    %{kind: :auth, status: status, message: "Authentication failed (#{status})"}
  end

  def classify_http_error(%{reason: :timeout}) do
    %{kind: :timeout, status: nil, message: "Request timed out"}
  end

  def classify_http_error(%{reason: reason}) when reason in [:econnrefused, :nxdomain] do
    %{kind: :network, status: nil, message: "Network error: #{reason}"}
  end

  def classify_http_error(%{status: status} = e) when is_integer(status) do
    %{kind: :http, status: status, message: error_message(e)}
  end

  def classify_http_error(e) do
    %{kind: :other, status: nil, message: error_message(e)}
  end
end
