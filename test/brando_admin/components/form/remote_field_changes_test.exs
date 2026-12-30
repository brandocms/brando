defmodule BrandoAdmin.Components.Form.RemoteFieldChangesTest do
  # Another editor's change to a field arrives from the entry's edit session
  # (`apply_remote/3`). What follows it here: the rich-text editor, the open
  # preview, the blocks that read the field, and the relation it names.
  use ExUnit.Case, async: true
  use Brando.ConnCase

  alias Brando.Blueprint.Forms, as: BlueprintForms
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.RichTextRows.Entry
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Block
  alias BrandoAdmin.Components.Form.SharedText
  alias Ecto.Changeset
  alias Phoenix.Component

  setup do
    user = Factory.insert(:random_user, role: :superuser)
    image = Factory.insert(:image, creator: user, path: "images/meta/first.jpg")
    page = Factory.insert(:page, creator: user, meta_image_id: image.id)
    parent = Factory.insert(:page, creator: user, title: "Example Hotel")
    {:ok, user: user, page: %{page | meta_image: image}, parent: parent}
  end

  defmodule UriLink do
    use Ecto.Schema

    schema "example_links" do
      belongs_to :page, Brando.Pages.Page, foreign_key: :page_uri, references: :uri, type: :string
    end

    # What the form asks of a Blueprint
    def __traits__, do: []
    def changeset(link, params, _user), do: Changeset.cast(link, params, [:page_uri])
  end

  defp socket(%schema{} = entry, user, assigns \\ []) do
    singular = schema |> Module.split() |> List.last() |> String.downcase()

    defaults = [
      id: "#{singular}_form",
      schema: schema,
      entry: entry,
      singular: singular,
      current_user: user,
      private_session: if(is_nil(entry.id), do: "new-" <> Ecto.UUID.generate()),
      form_blueprint: if(function_exported?(schema, :__form__, 1), do: schema.__form__(:default)),
      form: Component.to_form(Changeset.change(entry), as: singular),
      # The page's picture is in the meta drawer
      has_meta?: true,
      tiptap_epoch: "mounted-form",
      dirty_fields: [],
      live_preview_active?: false,
      preview_update: nil,
      fields_demanding_full_live_preview_rerender: [],
      fields_demanding_live_preview_reassign: [],
      updated_entry_assocs: %{},
      blocks_wanting_entry: %{}
    ]

    Component.assign(%Phoenix.LiveView.Socket{transport_pid: self()}, Keyword.merge(defaults, assigns))
  end

  # The message the session sends each of its editors, from another one
  defp receive_change(socket, field, value) do
    {socket, _} = SharedText.join(socket)
    %{pid: session} = SharedText.member(socket)
    message = {:change, {:entry, field}, %{value: value}, spawn(fn -> :ok end)}
    {:ok, socket} = Form.update(%{event: "edit_text", pid: session, message: message}, socket)
    socket
  end

  defp editors_told(socket) do
    for ["b:tiptap:update", payload] <- Phoenix.LiveView.Utils.get_push_events(socket), do: payload
  end

  test "a change to a plain field leaves the rich-text editors alone", %{user: user} do
    entry = %Entry{title: "Stored title", intro: "<p>Stored intro</p>"}
    changeset = Changeset.change(entry, intro: "<p>Local draft</p>")

    socket =
      entry |> socket(user, form: Component.to_form(changeset, as: "entry")) |> receive_change(:title, "Remote title")

    assert socket.assigns.form[:title].value == "Remote title"
    assert socket.assigns.form[:intro].value == "<p>Local draft</p>"
    assert editors_told(socket) == []
  end

  test "a rich text goes to its own editor, also when it was cleared", %{user: user} do
    entry = %Entry{title: "Stored title", intro: "<p>Stored intro</p>"}
    socket = entry |> socket(user) |> receive_change(:intro, "")

    refute socket.assigns.form[:intro].value
    assert [%{id: "entry_intro-rich-text", html: "", epoch: "mounted-form", revision: 1}] = editors_told(socket)
  end

  test "a value equal to the saved one replaces what the editor's browser sent", %{page: page, user: user} do
    changeset = Changeset.cast(page, %{"title" => "Typed title"}, [:title])
    socket = page |> socket(user, form: Component.to_form(changeset, as: "page")) |> receive_change(:title, page.title)

    assert socket.assigns.form[:title].value == page.title
  end

  # A field another editor changed arrives whole, so it covers a preview
  # trigger declared below it (an embed's field, say).
  test "a change fires a preview trigger declared below the field", %{page: page, user: user} do
    triggers = [live_preview_active?: true, fields_demanding_full_live_preview_rerender: [[:title, :lead]]]
    socket = page |> socket(user, triggers) |> receive_change(:title, "Remote title")

    assert socket.assigns.preview_update.mode == :live_preview_full_rerender
  end

  # Another editor's pick arrives as its foreign key; the preview option
  # names the relation, as this editor's own pick reports it.
  test "a change to a foreign key fires the triggers declared on the relation", %{page: page, user: user} do
    cache_key = "remote-fk-#{System.unique_integer([:positive])}"
    Cachex.put(:cache, "#{cache_key}__VAR__parent_key", "stale")

    socket =
      page
      |> socket(user,
        live_preview_active?: true,
        live_preview_cache_key: cache_key,
        fields_demanding_full_live_preview_rerender: [[:meta_image]],
        fields_demanding_live_preview_reassign: [{:parent_key, [:meta_image]}],
        # a picture this editor picked earlier, which the preview merges over the entry
        updated_entry_assocs: %{meta_image: page.meta_image}
      )
      |> receive_change(:meta_image_id, nil)

    assert socket.assigns.preview_update.mode == :live_preview_full_rerender
    assert {:ok, nil} = Cachex.get(:cache, "#{cache_key}__VAR__parent_key")
    assert socket.assigns.updated_entry_assocs == %{meta_image: nil}
  end

  # Blocks that read the entry (`{{ entry.title }}`) follow another editor's
  # change as they follow this editor's typing, and an asset's blocks get
  # the relation, as this editor's own pick sends it (`relation_changed/4`).
  test "a change reaches the blocks that read the field", %{page: page, user: user} do
    image = Factory.insert(:image, creator: user, path: "images/meta/second.jpg")

    wanted = %{
      {Block, "reads-title"} => ["title"],
      {Block, "reads-picture"} => ["meta_image"],
      {Block, "reads-other"} => ["uri"]
    }

    page
    |> socket(user, blocks_wanting_entry: wanted)
    |> receive_change(:title, "Example Hotel Annex")
    |> receive_change(:meta_image_id, image.id)

    assert_received {:phoenix, :send_update,
                     {{Block, "reads-title"}, %{event: "update_entry_field", path: [_], change: "Example Hotel Annex"}}}

    assert_received {:phoenix, :send_update,
                     {{Block, "reads-picture"}, %{event: "update_entry_field", change: %{path: "images/meta/second.jpg"}}}}

    refute_received {:phoenix, :send_update, {{Block, "reads-other"}, _}}
  end

  describe "another editor's pick" do
    # The next `validate` casts onto the entry, so the image has to be on it
    # too, or the form and the preview go back to the old one.
    test "goes on the entry this editor's next change casts onto", %{page: page, user: user} do
      image = Factory.insert(:image, creator: user, path: "images/meta/second.jpg")
      socket = page |> socket(user) |> receive_change(:meta_image_id, image.id)

      assert socket.assigns.entry.meta_image.id == image.id
    end

    # The preview merges a relation this editor picked (a select with
    # `update_relation`) over the entry, and otherwise preloads only a
    # relation not loaded yet; another editor's pick replaces both.
    test "replaces one this editor picked", %{page: page, user: user, parent: parent} do
      socket = page |> socket(user, updated_entry_assocs: %{parent: nil}) |> receive_change(:parent_id, parent.id)

      assert socket.assigns.updated_entry_assocs.parent.id == parent.id
    end

    test "replaces a loaded one", %{page: page, user: user, parent: parent} do
      socket = %{page | parent: nil} |> socket(user) |> receive_change(:parent_id, parent.id)

      assert socket.assigns.updated_entry_assocs.parent.id == parent.id
    end

    # A select with `update_relation` puts what its fetcher returns on the
    # relation (preloads included).
    test "is fetched by the fetcher of the select that sets it", %{page: page, user: user, parent: parent} do
      test_pid = self()

      fetcher = fn id ->
        send(test_pid, {:fetched, id})
        {:ok, %{Repo.get!(Page, id) | title: "Example Hotel, as fetched"}}
      end

      socket = page |> socket(user, picks_parent(fetcher, nil)) |> receive_change(:parent_id, parent.id)

      parent_id = to_string(parent.id)
      assert_received {:fetched, ^parent_id}
      assert socket.assigns.updated_entry_assocs.parent.title == "Example Hotel, as fetched"
    end

    test "leaves the relation empty when its fetcher cannot find it", %{page: page, user: user} do
      assigns = picks_parent(&Brando.Pages.get_page!/1, page)
      socket = page |> socket(user, assigns) |> receive_change(:parent_id, page.id + 1_000_000)

      assert socket.assigns.updated_entry_assocs.parent == nil
    end

    test "of a relation by another column loads it by that column", %{page: page, user: user, parent: parent} do
      link = %UriLink{id: 1, page_uri: page.uri, page: page}
      socket = link |> socket(user, form_blueprint: select(:page_uri, [])) |> receive_change(:page_uri, parent.uri)

      assert socket.assigns.updated_entry_assocs.page.id == parent.id
    end

    defp picks_parent(fetcher, picked) do
      [
        form_blueprint: select(:parent_id, update_relation: {:parent, fetcher}),
        updated_entry_assocs: %{parent: picked}
      ]
    end

    defp select(name, opts) do
      fieldset = %BlueprintForms.Fieldset{fields: [%BlueprintForms.Input{name: name, type: :select, opts: opts}]}
      %BlueprintForms.Form{name: :default, tabs: [%BlueprintForms.Tab{fields: [fieldset]}], blocks: []}
    end
  end
end
