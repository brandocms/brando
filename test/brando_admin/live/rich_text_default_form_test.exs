defmodule BrandoAdmin.RichTextDefaultFormTest do
  # The admin form checks rich text by the default form as well as by the
  # form it saves from: the note's default form draws its subtitle as rich
  # text, `:omitted` leaves the subtitle out and `:plain` draws it as plain
  # text. A custom control can use a server changeset without a browser
  # cast, including for a hidden sibling. The save and the revision check
  # by the default form still apply.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Brando.Revisions.Revision
  alias Brando.RichTextDefaultFormTest.Note

  @unsafe ~s{<p><a href="javascript:alert(1)">link</a></p>}

  setup do
    %{note: Repo.insert!(%Note{title: "Note", subtitle: "Stored"})}
  end

  defp open(conn, note, form) do
    path = if form, do: "/admin/rich-notes/update/#{note.id}/#{form}", else: "/admin/rich-notes/update/#{note.id}"
    {view, _html} = live_form(conn, path, "note_form")
    view
  end

  defp form_of(view), do: with_target(view, cid_of(view, "#note_form-el"))

  # A keystroke as the browser sends it: the whole form, one field changed
  defp type(view, field, value) do
    path = ["note", field]

    params =
      view
      |> render()
      |> form_params("#note_form_form")
      |> put_in(path, value)
      |> Map.put("_target", path)

    view |> element("#note_form_form") |> render_change(params)
  end

  # "Save and continue editing", with what the browser sends: the note has
  # no blocks, so one submit writes
  defp save(view, params) do
    view |> form_of() |> render_hook("save_redirect_target", %{})
    view |> element("#note_form_form") |> render_submit(params)
    render(view)
  end

  defp put_subtitle(view, html) do
    changeset = Ecto.Changeset.put_change(form_source(view), :subtitle, html)

    Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form,
      id: "note_form",
      action: :update_changeset,
      changeset: changeset
    )

    await(fn -> Ecto.Changeset.get_field(form_source(view), :subtitle) == html end)
  end

  test "a legacy scalar shipment cannot inject a value into the document", %{conn: conn, note: note} do
    view = open(conn, note, nil)
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    change = %{field: :subtitle, value: @unsafe, assoc?: false, clock: {System.os_time(:millisecond), "other"}}

    send(view.pid, {:fields_shipped, %{changes: [change], clocks: nil, user_id: other.id, tab: "other", to: nil}})
    settle(view)
    assert Ecto.Changeset.get_field(form_source(view), :subtitle) == "Stored"
    pid = Brando.EditSession.whereis(Brando.EditSession.ref_for(note))
    refute Map.has_key?(Brando.EditSession.text(pid, :values), :subtitle)
  end

  defp form_source(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns.form.source
      _ -> nil
    end)
  end

  defp revisions(note), do: Repo.aggregate(from(r in Revision, where: r.entry_id == ^note.id), :count)

  defp saved(note), do: Repo.get!(Note, note.id)

  describe "a top-level rich-text input of the default form" do
    # A typed value is cast, and the schema's changeset checks it by the
    # default form before the admin form does
    @tag :capture_log
    test "is refused on save from the default form", %{conn: conn, note: note} do
      view = open(conn, note, nil)
      type(view, "subtitle", @unsafe)
      save(view, view |> render() |> form_params("#note_form_form"))

      assert Keyword.has_key?(form_source(view).errors, :subtitle)
      assert saved(note).subtitle == "Stored"
    end

    # A custom control can supply a value with no cast, so the
    # schema's changeset never sees it
    @tag :capture_log
    test "is refused on save from the default form after a custom control sets it",
         %{conn: conn, note: note} do
      view = open(conn, note, nil)
      stale = view |> render() |> form_params("#note_form_form")

      put_subtitle(view, @unsafe)
      save(view, stale)

      assert Keyword.has_key?(form_source(view).errors, :subtitle)
      assert saved(note).subtitle == "Stored"
    end

    for form <- ["omitted", "plain"] do
      @tag :capture_log
      test "is refused on save from the #{form} form after a custom control sets it",
           %{conn: conn, note: note} do
        view = open(conn, note, unquote(form))
        # What the browser still sends: the form as it showed it
        stale = view |> render() |> form_params("#note_form_form")

        put_subtitle(view, @unsafe)
        save(view, stale)

        assert Keyword.has_key?(form_source(view).errors, :subtitle)
        assert saved(note).subtitle == "Stored"
      end

      @tag :capture_log
      test "is refused in a revision stored from the #{form} form after a custom control sets it",
           %{conn: conn, note: note} do
        view = open(conn, note, unquote(form))
        before = revisions(note)

        put_subtitle(view, @unsafe)
        view |> form_of() |> render_hook("store_revision", %{})
        assert_push_event(view, "b:scroll_to_first_error", %{}, 5_000)

        assert Keyword.has_key?(form_source(view).errors, :subtitle)
        assert revisions(note) == before
      end
    end
  end

  describe "a refused field" do
    # The omitted form draws no subtitle, so no field can show the error: the
    # alert names it, under the default form's label, and a refusal the
    # editor is told about is no error in the log
    test "the form does not draw is named in the alert", %{conn: conn, note: note} do
      view = open(conn, note, "omitted")
      stale = view |> render() |> form_params("#note_form_form")
      put_subtitle(view, @unsafe)

      log = capture_log(fn -> save(view, stale) end)

      assert_push_event(view, "b:alert", %{type: "error", html: html})
      assert html =~ "Lede"
      refute log =~ "Could not get field"
    end

    # The refused revision put its changeset in the form; the corrected one
    # arrives through the same action, with no cast to clear the old error
    @tag :capture_log
    test "shows no error once a corrected revision is stored", %{conn: conn, note: note} do
      view = open(conn, note, "plain")

      put_subtitle(view, @unsafe)
      view |> form_of() |> render_hook("store_revision", %{})
      assert_push_event(view, "b:scroll_to_first_error", %{}, 5_000)
      assert Keyword.has_key?(form_source(view).errors, :subtitle)

      before = revisions(note)
      put_subtitle(view, "<p>Safe</p>")
      view |> form_of() |> render_hook("store_revision", %{})
      await(fn -> revisions(note) == before + 1 end)

      refute Keyword.has_key?(form_source(view).errors, :subtitle)
      refute view |> render() |> Floki.parse_document!() |> Floki.find(".field-error") |> Enum.any?()
    end
  end
end
