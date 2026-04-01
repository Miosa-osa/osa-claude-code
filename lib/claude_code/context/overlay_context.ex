defmodule ClaudeCode.Context.OverlayContext do
  @moduledoc """
  Overlay tracking for Escape-key coordination.

  When an overlay (e.g. a Select with an `on_cancel` handler) is open, the
  cancel-request handler must not cancel the running request — the Escape
  key should instead dismiss the overlay.

  In the TypeScript source, overlay registration mutates `AppState.activeOverlays`
  (a `Set<string>`).  Here we expose the same semantics through the
  `ClaudeCode.State.Store`:

  - `register_overlay/1` — adds an overlay ID to the active set.
  - `unregister_overlay/1` — removes an overlay ID.
  - `overlay_active?/0` — returns `true` if any overlay is active.
  - `modal_overlay_active?/0` — returns `true` if any *modal* overlay (one
    that should disable TextInput focus) is active.

  The constant `non_modal_overlays/0` lists overlay IDs that are *not* modal.

  Ported from: src/context/overlayContext.tsx
  """

  alias ClaudeCode.State.Store

  # Overlays that should NOT disable TextInput focus (from TS source)
  @non_modal_overlays MapSet.new(["autocomplete"])

  # ── Consumer API ────────────────────────────────────────────────────────

  @doc """
  Returns the set of overlay IDs that are considered non-modal.
  """
  @spec non_modal_overlays() :: MapSet.t(String.t())
  def non_modal_overlays, do: @non_modal_overlays

  @doc """
  Returns `true` when any overlay is currently active.
  """
  @spec overlay_active?() :: boolean()
  def overlay_active? do
    Store.get_state()
    |> Map.get(:active_overlays, MapSet.new())
    |> Kernel.!=(MapSet.new())
  end

  @doc """
  Returns `true` when any *modal* overlay is active.

  Modal overlays are those not in `non_modal_overlays/0`. An active modal
  overlay means Escape should dismiss the overlay rather than cancel the
  current AI request.
  """
  @spec modal_overlay_active?() :: boolean()
  def modal_overlay_active? do
    active = Store.get_state() |> Map.get(:active_overlays, MapSet.new())

    Enum.any?(active, fn id -> not MapSet.member?(@non_modal_overlays, id) end)
  end

  @doc """
  Returns the raw set of active overlay IDs from the app state.
  """
  @spec active_overlays() :: MapSet.t(String.t())
  def active_overlays do
    Store.get_state() |> Map.get(:active_overlays, MapSet.new())
  end

  # ── Mutation helpers ────────────────────────────────────────────────────

  @doc """
  Registers an overlay as active.

  Idempotent — calling this multiple times with the same `id` has no
  additional effect.

  Analogous to `useRegisterOverlay(id, enabled)` with `enabled=true`.
  """
  @spec register_overlay(String.t()) :: :ok
  def register_overlay(id) when is_binary(id) do
    Store.update_state(fn prev ->
      overlays = Map.get(prev, :active_overlays, MapSet.new())

      if MapSet.member?(overlays, id) do
        prev
      else
        Map.put(prev, :active_overlays, MapSet.put(overlays, id))
      end
    end)
  end

  @doc """
  Unregisters an overlay.

  Idempotent — calling this when the overlay is not active has no effect.
  """
  @spec unregister_overlay(String.t()) :: :ok
  def unregister_overlay(id) when is_binary(id) do
    Store.update_state(fn prev ->
      overlays = Map.get(prev, :active_overlays, MapSet.new())

      if MapSet.member?(overlays, id) do
        Map.put(prev, :active_overlays, MapSet.delete(overlays, id))
      else
        prev
      end
    end)
  end
end
