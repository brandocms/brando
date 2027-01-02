defmodule BrandoAdmin.MediaChangedSinceOpenedTest do
  # What the blocks show from elsewhere can be changed while the entry is open, under the
  # same id. A save and the live preview draw it as it is stored then, and not as it was
  # when the entry was opened: as the page is drawn from what is stored.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [set: 4]
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Ref
  alias Brando.Content.Var
  alias Brando.Galleries
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.Villain.StoredMedia

  @code """
  <div data-probe><p>{{ photo.path }}</p><p>{{ film.title }} {{ film.thumbnail.path }}</p><p>{{ paper.title }}</p>
  <p>{% for object in album.gallery_objects %}{{ object.image.path }} {% endfor %}</p><p>{{ linked.identifier.title }}</p>
  <p>{% for row in block.table_rows %}{{ row.cell.path }}{% endfor %}</p><p>{{ entry.meta_image.path }}</p>
  {% ref refs.photo %}{% ref refs.film %}{% ref refs.album %}</div><p>{{ note }}</p>
  """
  @vars [photo: :image, film: :video, paper: :file, album: :gallery, linked: :link, note: :string]
  @link %{link_type: :identifier, link_identifier_schemas: ["Brando.Pages.Page"]}
  @refs [photo: "picture", film: "video", album: "gallery"]

  setup %{current_user: user} do
    image = fn ->
      Factory.insert(:image, creator_id: user.id, path: "images/#{System.unique_integer([:positive])}.jpg")
    end

    video = fn -> Factory.insert(:external_file_video, creator: user, thumbnail_id: image.().id) end
    gallery = fn -> save_gallery!(nil, [%{image_id: image.().id}], user) end

    linked = Factory.insert(:page, creator: user, title: "Linked", uri: "linked")
    {:ok, identifier} = Brando.Content.create_identifier(Page, linked)
    file = Repo.insert!(%Brando.Files.File{title: "Paper", filename: "a.pdf", filesize: 1, config_target: "default"})
    vars = %{"photo" => image.(), "film" => video.(), "paper" => file, "album" => gallery.(), "linked" => identifier}
    refs = %{"photo" => image.(), "film" => video.(), "album" => gallery.()}
    [cell, cover] = [image.(), image.()]

    {:ok, table} =
      Brando.Content.create_table_template(%{name: "Table", vars: [%{type: :image, key: "cell", label: "Cell"}]}, user)

    module =
      Fixtures.module!(user, "Media", @code,
        table_template_id: table.id,
        vars: for({key, type} <- @vars, do: Map.merge(%{key: "#{key}", type: type, label: "#{key}"}, @link)),
        refs: for({name, type} <- @refs, do: Fixtures.ref("#{name}", %{type: type, data: %{}}))
      )

    page = Factory.insert(:page, creator: user, title: "Page", uri: "page", meta_image_id: cover.id)
    block = Brando.Test.Blocks.insert_block(page, module, user: user)
    row = Repo.insert!(%Brando.Content.TableRow{block_id: block.id, sequence: 0})
    Repo.insert!(%Var{type: :image, key: "cell", label: %{"en" => "Cell"}, table_row_id: row.id, image_id: cell.id})

    for {key, %schema{id: id}} <- vars,
        do:
          Repo.update_all(from(v in Var, where: v.block_id == ^block.id and v.key == ^key),
            set: [{foreign_key(schema), id}, {:link_type, :identifier}]
          )

    for {name, %schema{id: id}} <- refs,
        do:
          Repo.update_all(from(r in Ref, where: r.block_id == ^block.id and r.name == ^name),
            set: [{foreign_key(schema), id}]
          )

    %{page: page, uid: block.uid, vars: vars, refs: refs, cell: cell, cover: cover, linked: linked, picture: image.()}
  end

  defp foreign_key(Brando.Content.Identifier), do: :identifier_id
  defp foreign_key(schema), do: schema |> Module.split() |> List.last() |> String.downcase() |> then(&:"#{&1}_id")

  for {what, changed} <- [
        {"an image in a variable", {:image, [:vars, "photo"]}},
        {"a video in a variable", {:video, [:vars, "film"]}},
        {"the cover of a video in a variable", {:cover, [:vars, "film"]}},
        {"a file in a variable", {:file, [:vars, "paper"]}},
        {"the pictures of a variable's gallery", {:gallery, [:vars, "album"]}},
        {"a picture in a variable's gallery", {:in_gallery, [:vars, "album"]}},
        {"the title of a linked entry", {:entry, [:linked]}},
        {"an image in a reference", {:image, [:refs, "photo"]}},
        {"a video in a reference", {:video, [:refs, "film"]}},
        {"a picture in a reference's gallery", {:in_gallery, [:refs, "album"]}},
        {"an image in a table's row", {:image, [:cell]}},
        {"the entry's own image", {:image, [:cover]}}
      ] do
    @tag changed: changed
    test "#{what} that is changed meanwhile is so in what is saved", c do
      view = open(c)
      {kind, path} = c.changed
      change(kind, get_in(c, path), c)
      type(view, c, "Typed")
      save(view)
      assert Repo.get!(Page, c.page.id).rendered_blocks == drawn(c)
    end
  end

  # Its id is the same, so nothing in the form is another
  test "a picture added to a variable's gallery is in the preview at once, and stays when one types", c do
    view = open(c)
    key = open_preview(view)
    gallery = change(:gallery, c.vars["album"], c)
    block = %Phoenix.LiveComponent.CID{cid: cid_of(view, "#entry_block_form-#{c.uid}")}
    data = %{gallery: gallery, gallery_id: gallery.id}
    update = [event: "update_block_var", var_key: "album", var_type: :gallery, data: data]
    Phoenix.LiveView.send_update(view.pid, block, update)
    assert_preview(key, "reload", c)

    type(view, c, "Typed")
    assert_preview(key, "update_block", c)
  end

  test "typing with the preview open asks for no media", c do
    view = open(c)
    key = open_preview(view)
    type(view, c, "Once")
    assert_preview(key, "update_block", c)

    test = self()
    tell = fn _event, _times, %{source: source}, _ -> if self() == view.pid, do: send(test, {:asked_for, source}) end
    :telemetry.attach("media-#{inspect(test)}", [:brando_integration, :repo, :query], tell, nil)
    on_exit(fn -> :telemetry.detach("media-#{inspect(test)}") end)
    type(view, c, "Once more")
    assert_preview(key, "update_block", c)
    # The editor's own inputs ask for images and for the linked entry
    for table <- ~w(videos files galleries), do: refute_received({:asked_for, ^table})
  end

  test "an image that is being processed is read until it is done", c do
    image = Factory.insert(:image, creator_id: c.current_user.id, status: :unprocessed)
    assert StoredMedia.known(image).status == :unprocessed
    {:ok, _} = Brando.Images.update_image(image.id, %{status: :processed}, c.current_user)
    assert StoredMedia.known(image).status == :processed
  end

  defp type(view, c, text), do: set(view, c.uid, ["entry_block", "block", "vars", "5", "value"], text)

  defp change(:image, image, c),
    do: {:ok, _} = Brando.Images.update_image(image.id, %{path: "images/new.jpg"}, c.current_user)

  defp change(:video, video, c), do: {:ok, _} = Brando.Videos.update_video(video.id, %{title: "New"}, c.current_user)
  defp change(:file, file, c), do: {:ok, _} = Brando.Files.update_file(file.id, %{title: "New"}, c.current_user)
  defp change(:entry, page, c), do: {:ok, _} = Brando.Pages.update_page(page.id, %{title: "New"}, c.current_user)
  defp change(:cover, video, c), do: change(:image, %{id: video.thumbnail_id}, c)
  defp change(:in_gallery, %{gallery_objects: [object]}, c), do: change(:image, %{id: object.image_id}, c)

  defp change(:gallery, gallery, c) do
    objects = Enum.map(gallery.gallery_objects, &Galleries.slim_gallery_object/1)
    save_gallery!(gallery, objects ++ [%{image_id: c.picture.id}], c.current_user)
  end

  defp save_gallery!(gallery, objects, user) do
    objects = for {object, n} <- Enum.with_index(objects), do: Map.merge(object, %{sequence: n, creator_id: user.id})
    {:ok, gallery} = Galleries.save_gallery(gallery, %{config_target: "default", gallery_objects: objects}, user)
    gallery
  end

  defp open(c) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> form("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> form("#page_form_form") |> render_submit()
  end

  # Waits for the next render of this kind, which shows what the stored page does
  defp assert_preview(key, event, c) do
    assert_receive %Phoenix.Socket.Broadcast{event: ^event, payload: payload}, 5_000
    html = if event == "reload", do: key |> Brando.LivePreview.get_cache() |> elem(1), else: payload.rendered_html
    assert shown(html) == shown(drawn(c))
  end

  defp shown(html) do
    block = html |> Floki.parse_document!() |> Floki.find("[data-probe]")
    {Floki.text(block), Floki.attribute(block, "img, video, source", "src")}
  end

  # The page as a visitor has it once it is drawn from what is stored
  defp drawn(c) do
    {:ok, entry} = Brando.Blueprint.EntryQuery.get(Page, c.page.id)
    {:ok, %{blocks: html}} = Brando.Content.Blocks.render_fields(Page, entry)
    html
  end
end
