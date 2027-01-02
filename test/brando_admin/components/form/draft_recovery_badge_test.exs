defmodule BrandoAdmin.Components.Form.DraftRecoveryBadgeTest do
  # The header's "Recovery copies (N)" counts copies still waiting for a
  # decision; dismissed ones don't call for attention.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias BrandoAdmin.Components.Form.DraftRecovery

  defp render_with(offers, open? \\ false) do
    state = %{
      offers: offers,
      open?: open?,
      status: :ready,
      unsaved?: false,
      selected: nil,
      error: nil,
      compatible?: false,
      preview: [],
      issues: [],
      unavailable: []
    }

    %{id: "draft", state: state, target: nil, entry_id: 1, __changed__: nil}
    |> DraftRecovery.render()
    |> rendered_to_string()
  end

  defp copy(dismissed_at),
    do: %{id: Ecto.UUID.generate(), dismissed_at: dismissed_at, payload: %{}, updated_at: DateTime.utc_now()}

  test "counts only copies that haven't been dismissed" do
    html = render_with([copy(nil), copy(DateTime.utc_now()), copy(DateTime.utc_now())])
    assert html =~ "Recovery copies (1)"
  end

  test "no badge when every copy is dismissed, but the copies stay reachable" do
    html = render_with([copy(DateTime.utc_now()), copy(DateTime.utc_now())])
    refute html =~ "Recovery copies ("
    assert html =~ ~s(phx-click="draft_open")
  end

  test "no button without any copies" do
    refute render_with([]) =~ ~s(phx-click="draft_open")
  end

  describe "save state" do
    alias BrandoAdmin.Components.Form.DraftRecovery

    defp state(attrs), do: Map.merge(%{status: :ready, unsaved?: false, saved_at: nil}, attrs)

    test "a clean editor says when the entry was saved" do
      assert DraftRecovery.save_state(state(%{})) == "clean"
      assert DraftRecovery.save_label(state(%{}), ~U[2026-09-28 16:40:12Z]) =~ "Saved"
      assert DraftRecovery.save_label(state(%{}), nil) == "Not saved yet"
    end

    test "edits, saved to recovery storage or not, are unsaved changes" do
      assert DraftRecovery.save_state(state(%{status: :saving})) == "dirty"
      assert DraftRecovery.save_state(state(%{unsaved?: true})) == "dirty"
      assert DraftRecovery.save_label(state(%{unsaved?: true}), ~U[2026-09-28 16:40:12Z]) == "Unsaved changes"
      # What is on offer to the editor in the place of a colleague's
      assert DraftRecovery.save_label(state(%{notice: %{items: []}}), ~U[2026-09-28 16:40:12Z]) == "Unsaved changes"
    end

    test "work that can't be stored any more says so" do
      assert DraftRecovery.save_state(state(%{status: :refused})) == "error"
      assert DraftRecovery.save_label(state(%{status: :refused}), nil) =~ "copy them before you leave"
    end

    test "a recovery error is shown in full" do
      assert DraftRecovery.save_state(state(%{status: :error})) == "error"
      assert DraftRecovery.save_label(state(%{status: :error}), nil) =~ "keep this editor open"
    end

    test "the status part keeps the recovery status for screen readers and tests" do
      html =
        %{
          id: "draft",
          part: :status,
          state: state(%{unsaved?: true, saved_at: ~U[2026-09-28 16:40:12Z], offers: [], open?: false}),
          saved_at: nil,
          target: nil,
          entry_id: 1,
          __changed__: nil
        }
        |> DraftRecovery.render()
        |> rendered_to_string()

      assert html =~ ~s(data-state="dirty")
      assert html =~ "Unsaved changes"
      assert html =~ ~r/data-testid="draft-status"[^>]*>Recovery copy saved at 18:40 on 28.09.26/
      refute html =~ "draft-recovery-notice"
    end

    test "the recovery status words the date and the time apart in Norwegian" do
      Gettext.put_locale(Brando.Gettext, "no")

      html =
        %{
          id: "draft",
          part: :status,
          state: state(%{unsaved?: true, saved_at: ~U[2026-09-28 16:40:12Z], offers: [], open?: false}),
          saved_at: nil,
          target: nil,
          entry_id: 1,
          __changed__: nil
        }
        |> DraftRecovery.render()
        |> rendered_to_string()

      assert html =~ "Gjenopprettingskopi lagret 28.09.26 kl. 18:40"
    end

    test "toolbar errors stay compact and recovery copies remain named, with details below" do
      assigns = %{
        id: "draft",
        part: :toolbar,
        state: state(%{status: :error, offers: [copy(nil)], open?: false}),
        saved_at: nil,
        target: nil,
        entry_id: 1,
        __changed__: nil
      }

      toolbar = assigns |> DraftRecovery.render() |> rendered_to_string() |> Floki.parse_document!()
      assert Floki.find(toolbar, ".draft-save-label") |> Floki.text() |> String.trim() == "Recovery error"
      button = Floki.find(toolbar, ".draft-save-history")
      assert Floki.attribute(button, "aria-label") == ["Recovery copies (1)"]
      assert button |> Floki.text() |> String.trim() == ""

      details = %{assigns | part: :details} |> DraftRecovery.render() |> rendered_to_string()
      assert details =~ "keep this editor open"
      refute details =~ "draft-save-history"
    end

    test "settings save bars retain the full recovery error without a details companion" do
      html =
        %{
          id: "draft",
          part: :status,
          state: state(%{status: :error, offers: [], open?: false}),
          saved_at: nil,
          target: nil,
          entry_id: 1,
          __changed__: nil
        }
        |> DraftRecovery.render()
        |> rendered_to_string()
        |> Floki.parse_document!()

      assert Floki.find(html, ".draft-save-label") |> Floki.text() =~ "keep this editor open"
      assert length(Floki.find(html, ".draft-offline-status .draft-offline-idle")) == 1
      assert length(Floki.find(html, ".draft-offline-status .draft-offline-pending")) == 1
    end
  end
end
