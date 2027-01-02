defmodule BrandoAdmin.RestoreUnavailableAssetTest do
  # A recovery copy that points an image, file or video field at an asset
  # moved to the trash or deleted since loses that field's change when it is
  # restored: the field shows the saved entry's asset, a save leaves it as it
  # is, the rest of the copy comes back, and the recovery panel says which
  # fields' assets are no longer available (#4172). A copy whose asset is
  # still there is in meta_drawer_recovery_test.exs.
  use Brando.LiveCase, async: true

  import Brando.Test.EditSessionFlushes, only: [flush_all: 0]
  import Ecto.Query, only: [from: 2]

  alias Brando.SyncTest
  alias Brando.SyncTest.Article

  @form "#article_form_form"

  setup %{current_user: user} do
    stored = %{
      cover: Factory.insert(:image, creator: user, status: :processed),
      pdf: Repo.insert!(%Brando.Files.File{filename: "stored.pdf", filesize: 1, config_target: "default"}),
      clip: Factory.insert(:video)
    }

    {:ok, article} =
      SyncTest.create_article(%{title: "Media", slug: "media", language: "en", status: "published"}, user)

    article =
      article
      |> Ecto.Changeset.change(cover_id: stored.cover.id, pdf_id: stored.pdf.id, clip_id: stored.clip.id)
      |> Repo.update!()

    {:ok, article: article, stored: stored}
  end

  defp new_asset(:cover, user), do: Factory.insert(:image, creator: user, status: :processed)

  defp new_asset(:pdf, _user),
    do: Repo.insert!(%Brando.Files.File{filename: "new.pdf", filesize: 1, config_target: "default"})

  defp new_asset(:clip, _user), do: Factory.insert(:video, remote_id: "new")

  defp make_unavailable(asset, :trashed),
    do: asset |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

  defp make_unavailable(asset, :deleted), do: Repo.delete!(asset)

  defp open(conn, article), do: live_form(conn, "/admin/articles/update/#{article.id}/media", "article_form")

  defp params(view), do: view |> render() |> form_params(@form)

  # The form's hook capturing the form with `changes` as a recovery copy
  defp capture(view, article, changes) do
    main = view |> params() |> update_in(["article"], &Map.merge(&1, changes)) |> Plug.Conn.Query.encode()

    view
    |> with_target(cid_of(view, "#article_form-el"))
    |> render_hook("draft_capture", %{"main" => main, "blocks" => %{}, "generation" => 1, "request_id" => 1})

    Repo.one!(
      from d in Brando.Drafts.EntryDraft,
        where: d.entry_id == ^article.id and is_nil(d.resolved_at),
        order_by: [desc: d.id],
        limit: 1
    )
  end

  defp restore(view, copy),
    do: view |> with_target(cid_of(view, "#article_form-el")) |> render_hook("draft_restore", %{"id" => copy.id})

  # The asset the field shows, and its hidden input
  defp shown(view, field) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("#article_#{field}-media", "data-asset-id")
    |> List.first()
  end

  defp input(view, field), do: get_in(params(view), ["article", "#{field}_id"])

  defp save(view) do
    view |> form(@form) |> render_submit(%{})
    assert_push_event(view, "b:submit", %{})
    view |> form(@form) |> render_submit(%{})
    assert_redirect(view)
  end

  for field <- [:cover, :pdf, :clip], state <- [:trashed, :deleted] do
    @tag field: field, state: state
    test "a #{field} #{state} since the copy was made", %{conn: conn, article: article, stored: stored} = c do
      field = c.field
      asset = new_asset(field, c.current_user)
      {view, _html} = open(conn, article)
      copy = capture(view, article, %{"#{field}_id" => to_string(asset.id), "title" => "Restored"})
      make_unavailable(asset, c.state)
      restore(view, copy)

      kept = to_string(stored[field].id)
      assert shown(view, field) == kept
      assert input(view, field) == kept
      assert has_element?(view, ~s([data-testid=draft-unavailable-assets] [data-field="#{field}"]))

      save(view)
      saved = Repo.get!(Article, article.id)
      assert {saved.title, Map.get(saved, :"#{field}_id")} == {"Restored", stored[field].id}
    end
  end

  # The same of work the edit session stored, which has only what was changed
  for field <- [:cover, :pdf, :clip] do
    @tag field: field
    test "a #{field} picked in unsaved work and trashed since", %{conn: conn, article: article, stored: stored} = c do
      field = c.field
      asset = new_asset(field, c.current_user)
      {view, _html} = open(conn, article)
      type = %{cover: :image, pdf: :file, clip: :video}[field]
      message = [id: "article_form", event: "entry_field_upload_complete", asset_type: type, field: field]
      Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form, message ++ [path: [], asset: asset])
      settle(view)
      view |> element(@form) |> render_change(%{"article" => %{"title" => "Restored"}, "_target" => ["article", "title"]})
      flush_all()
      kill_live(view)
      make_unavailable(asset, :trashed)

      {view, _html} = open(conn, article)
      view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      settle(view)
      assert shown(view, field) == to_string(stored[field].id)
      assert has_element?(view, ~s([data-testid=draft-unavailable-assets] [data-field="#{field}"]))

      save(view)
      saved = Repo.get!(Article, article.id)
      assert {saved.title, Map.get(saved, :"#{field}_id")} == {"Restored", stored[field].id}
    end
  end

  test "a second attempt that needs review drops the first attempt's notice", %{conn: conn, article: article} = c do
    asset = new_asset(:cover, c.current_user)
    {view, _html} = open(conn, article)
    copy = capture(view, article, %{"cover_id" => to_string(asset.id), "title" => "Restored"})
    make_unavailable(asset, :trashed)
    restore(view, copy)
    assert has_element?(view, "[data-testid=draft-unavailable-assets]")

    # Another editor saves the entry
    article |> Ecto.Changeset.change(title: "Saved elsewhere") |> Repo.update!()
    restore(view, copy)

    assert has_element?(view, "[data-testid=draft-panel] button[phx-click=draft_restore_compatible]")
    refute has_element?(view, "[data-testid=draft-unavailable-assets]")
  end

  # A form of its own may name the Meta image field; the Meta drawer's label
  # is for the field the form does not have
  test "the notice names a Meta image field by the form's label", %{current_user: user} do
    form = Article.__form__()
    [tab | tabs] = form.tabs
    [fieldset | fieldsets] = tab.fields
    input = %Brando.Blueprint.Forms.Input{name: :meta_image, type: :image, opts: [label: "Social sharing image"]}
    fieldset = %{fieldset | fields: fieldset.fields ++ [input]}
    form = %{form | tabs: [%{tab | fields: [fieldset | fieldsets]} | tabs]}

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        id: "article_form",
        current_user: user,
        schema: Article,
        form_blueprint: form,
        draft: %{unavailable: [], open?: false, offers: [], held: nil, over: %{}, deleted: [], unsaved_by: []}
      }
    }

    socket = BrandoAdmin.Components.Form.Drafts.unavailable_assets(socket, [:meta_image])
    label = Brando.Translations.Labels.field_labels(Article, form)["meta_image"]
    assert socket.assigns.draft.unavailable == [{:meta_image, label}]
    assert label =~ "Social sharing image"
  end

  test "a copy whose assets are all there restores them without a notice", %{conn: conn, article: article} = c do
    assets = Map.new([:cover, :pdf, :clip], &{&1, new_asset(&1, c.current_user)})
    {view, _html} = open(conn, article)
    copy = capture(view, article, Map.new(assets, fn {field, asset} -> {"#{field}_id", to_string(asset.id)} end))
    restore(view, copy)

    for {field, asset} <- assets do
      assert shown(view, field) == to_string(asset.id)
      assert input(view, field) == to_string(asset.id)
    end

    refute has_element?(view, "[data-testid=draft-unavailable-assets]")
  end
end
