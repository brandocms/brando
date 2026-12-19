defmodule BrandoAdmin.Components.Form.Input.RenderVarBatchTest do
  use Brando.ConnCase, async: true

  alias Brando.Content.Var
  alias Brando.Factory
  alias Brando.Forms.Form
  alias BrandoAdmin.Components.Form.Input.RenderVar
  alias Phoenix.Component
  alias Phoenix.LiveView.Socket

  test "empty media need no queries, including on first render" do
    [clip, photos] = update([{var("clip", :video), %Socket{}}, {var("photos", :gallery), %Socket{}}], queries: 0)
    assert clip.assigns.video == nil
    assert photos.assigns.gallery == nil
  end

  test "unchanged and cleared media need no queries" do
    video = Factory.insert(:video)
    gallery = Factory.insert(:gallery)
    clip = var("clip", :video, video_id: video.id)
    photos = var("photos", :gallery, gallery_id: gallery.id)
    [player, album] = RenderVar.update_many([{clip, %Socket{}}, {photos, %Socket{}}])

    processed = %{player.assigns.video | title: "Processed"}
    [player] = RenderVar.update_many([{%{event: "video_processed", video: processed}, player}])
    [player, album] = update([{clip, player}, {photos, album}], queries: 0)
    assert player.assigns.video == processed
    assert album.assigns.gallery.id == gallery.id

    [player, album] = update([{var("clip", :video), player}, {var("photos", :gallery), album}], queries: 0)
    assert player.assigns.video == nil
    assert album.assigns.gallery == nil
  end

  test "a fresh lookup for the same ID keeps the processed copy only where it is shown" do
    image = Factory.insert(:image)
    photo = var("photo", :image, image_id: image.id)
    copy = var("copy", :image, image_id: image.id)
    [socket] = RenderVar.update_many([{photo, %Socket{}}])
    processed = %{image | path: "processed.jpg"}
    [socket] = RenderVar.update_many([{%{event: "image_processed", image: processed}, socket}])

    [original, fresh] = RenderVar.update_many([{photo, socket}, {copy, %Socket{}}])
    assert original.assigns.image == processed
    assert fresh.assigns.image.path == image.path
  end

  test "a missing video clears the card and is looked up again on the next update" do
    id = -System.unique_integer([:positive])
    clip = var("clip", :video, video_id: Factory.insert(:video).id)
    missing = var("clip", :video, video_id: id)

    [socket] = RenderVar.update_many([{clip, %Socket{}}])
    [socket] = RenderVar.update_many([{missing, socket}])
    assert socket.assigns.video == nil
    assert socket.assigns.video_id == id

    Factory.insert(:video, id: id)
    [socket] = RenderVar.update_many([{missing, socket}])
    assert socket.assigns.video.id == id
  end

  test "links refresh the displayed identifier and other types ignore leftover foreign keys" do
    {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, Factory.insert(:page))
    video = Factory.insert(:video)
    link = var("link", :link, identifier_id: identifier.id)
    other = var("text", :string, identifier_id: identifier.id, video_id: video.id)
    clip = var("clip", :video, video_id: video.id)
    [socket] = RenderVar.update_many([{link, %Socket{}}])
    stale = Component.assign(socket, :identifier, %{identifier | title: "Stale"})

    [text, updated, _] = RenderVar.update_many([{other, %Socket{}}, {link, stale}, {clip, %Socket{}}])
    assert updated.assigns.identifier.title == identifier.title
    assert text.assigns.identifier == nil
    assert text.assigns.video == nil
  end

  test "new and switched form vars share one query while mounted forms keep their choices" do
    key = "contact-#{System.unique_integer([:positive])}"
    first = Repo.insert!(%Form{key: key, title: "Contact", language: :en})
    old = var("old", :form, form_id: first.id)
    [mounted, text] = RenderVar.update_many([{old, %Socket{}}, {var("text", :string), %Socket{}}])
    new = Repo.insert!(%Form{key: key <> "-new", title: "New", language: :en})
    option = %{label: new.title, value: new.id}
    switched = var("text", :form)
    fresh = var("fresh", :form, form_id: new.id)

    [existing, changed, added] = update([{old, mounted}, {switched, text}, {fresh, %Socket{}}], queries: 1)
    assert existing.assigns.form_options == mounted.assigns.form_options
    refute option in existing.assigns.form_options
    assert option in changed.assigns.form_options
    assert added.assigns.form_options == changed.assigns.form_options
    assert added.assigns.value == new.id
    update([{old, existing}, {switched, changed}, {fresh, added}], queries: 0)
  end

  defp var(key, type, attrs \\ []) do
    changeset = Ecto.Changeset.change(%Var{key: key, type: type}, attrs)
    %{id: key, var: Component.to_form(changeset, as: "var")}
  end

  defp update(batch, queries: expected) do
    handler = make_ref()
    counter = :counters.new(1, [])
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(handler, event, &__MODULE__.count_query/4, {self(), counter})

    try do
      sockets = RenderVar.update_many(batch)
      assert :counters.get(counter, 1) == expected
      sockets
    after
      :telemetry.detach(handler)
    end
  end

  def count_query(_, _, _, {owner, counter}) do
    if self() == owner or owner in Process.get(:"$callers", []), do: :counters.add(counter, 1, 1)
  end
end
