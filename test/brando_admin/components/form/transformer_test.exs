defmodule BrandoAdmin.Components.Form.TransformerTest do
  use ExUnit.Case, async: true
  require Phoenix.LiveViewTest

  alias Brando.Blueprint.Forms.Subform
  alias BrandoAdmin.Components.Form.Transformer
  alias Phoenix.Component

  defmodule Item do
    use Ecto.Schema

    embedded_schema do
      field :title, :string
    end
  end

  defmodule MediaItem do
    use Brando.Blueprint,
      application: "Brando",
      domain: "TransformerTest",
      schema: "MediaItem",
      singular: "media_item",
      plural: "media_items",
      gettext_module: Brando.Gettext

    attributes do
      attribute :title, :string
      attribute :size, :enum, values: [:small, :large]
      attribute :label, Brando.Type.I18nString
      attribute :description, Brando.Type.I18nString
      attribute :aliases, Brando.Type.StringList
      attribute :tags, {:array, :string}
      attribute :featured, :boolean
      # The save path orders entries by sequence.
      attribute :sequence, :integer
    end

    assets do
      asset :cover, :image, cfg: :default
    end
  end

  defmodule Collection do
    use Brando.Blueprint,
      application: "Brando",
      domain: "TransformerTest",
      schema: "Collection",
      singular: "collection",
      plural: "collections",
      gettext_module: Brando.Gettext

    relations do
      relation :items, :has_many, module: MediaItem
    end
  end

  # A listing that shows what it was given, so the tests can read it back.
  defmodule Listing do
    use Phoenix.Component

    def card(assigns) do
      assigns = assign_new(assigns, :index, fn -> nil end) |> assign_new(:entries, fn -> nil end)

      ~H"""
      <div
        class="test-card"
        data-dom-id={@dom_id}
        data-index={@index}
        data-count={@entries && length(@entries)}
        data-titles={@entries && Enum.map_join(@entries, ",", & &1.title)}
      >
        {@entry.title}
      </div>
      """
    end
  end

  defp recovery_socket(items) do
    %Phoenix.LiveView.Socket{private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}}
    |> Component.assign(:items, List.wrap(items))
    |> Component.assign(:dropped_refs, MapSet.new())
    |> Component.assign(:form_id, "collection_form")
    |> Component.assign(:relation_key, :items)
    |> Component.assign(:relation_module, MediaItem)
    |> Component.assign(:image_field, :cover)
    |> Component.assign(:video_field, nil)
    |> Component.assign(:subform, %Subform{
      sub_fields: [
        input(:cover, :image),
        input(:title, :text),
        input(:size, :radios),
        input(:label, :i18n_text),
        input(:description, :i18n_textarea),
        input(:aliases, :string_list),
        input(:tags, :multi_select),
        input(:featured, :checkbox)
      ]
    })
    |> Phoenix.LiveView.stream(:transformer_items, [])
  end

  defp input(name, type), do: %Brando.Blueprint.Forms.Input{name: name, type: type}

  describe "sequenced_subform" do
    test "streams the requested order with omitted rows last and skips pending uploads in the preview" do
      first = Transformer.new_item("first", %{title: "First"})
      second = Transformer.new_item("second", %{title: "Second"})
      third = Transformer.new_item("third", %{title: "Third"})
      file = %{"ref" => "upload-1", "filename" => "photo.jpg"}
      pending = Transformer.build_placeholder(file, %Subform{}, MediaItem, %{})
      socket = recovery_socket([first, second, pending, third])
      ids = ["third", "missing", pending.dom_id]

      {:noreply, socket} = Transformer.handle_event("sequenced_subform", %{"ids" => ids}, socket)

      expected = [third, pending, first, second]
      assert socket.assigns.items == expected
      stream = socket.assigns.streams.transformer_items
      assert stream.reset?
      assert Enum.map(stream.inserts, &elem(&1, 2).item) == Enum.reverse(expected)

      assert_receive {:phoenix, :send_update,
                      {{BrandoAdmin.Components.Form, "collection_form"},
                       %{event: "update_entry_relation", path: [:items], draft_dirty: true, updated_relation: rows}}}

      assert Enum.map(rows, &{&1.title, &1.sequence}) == [{"Third", 0}, {"First", 1}, {"Second", 2}]
    end

    test "each occurrence of an id selects the first match and preserves other rows with that id" do
      first = Transformer.new_item("shared", %{title: "First"})
      other = Transformer.new_item("other", %{title: "Other"})
      edited = %{first | changes: %{title: "Edited"}}
      items = [other, first, edited]
      socket = recovery_socket(items)

      for {ids, expected} <- [{[], items}, {["missing"], items}, {["shared", "shared"], [first, first, other, edited]}] do
        {:noreply, updated} = Transformer.handle_event("sequenced_subform", %{"ids" => ids}, socket)
        assert updated.assigns.items == expected
      end
    end
  end

  test "editing a transformer field notifies recovery with its current content" do
    item = Transformer.new_item("item-1", %{title: "Before", cover_id: nil})

    assert {:noreply, socket} =
             Transformer.handle_event(
               "update_field",
               %{"dom_id" => "item-1", "field" => "title", "value" => "Unsaved caption"},
               recovery_socket(item)
             )

    assert hd(socket.assigns.items).changes.title == "Unsaved caption"

    assert_receive {:phoenix, :send_update,
                    {{BrandoAdmin.Components.Form, "collection_form"},
                     %{draft_dirty: true, updated_relation: [%{title: "Unsaved caption"}]}}}
  end

  describe "editing an entry's fields" do
    test "decodes complete translated fields for one row and collects them for save" do
      source = %MediaItem{id: 1, title: "First", label: %{"en" => "Before", "de" => "Deutsch"}}
      other = Transformer.new_item("item-2", %MediaItem{id: 2, label: %{"en" => "Other"}}, is_new: false)

      socket =
        recovery_socket(Transformer.new_item("item-1", source, is_new: false))
        |> Component.update(:items, &(&1 ++ [other]))

      for {field, value} <- [
            {"label", %{"en" => "Edited & escaped", "no" => "", "de" => "Deutsch"}},
            {"description", %{"en" => "Line 1\nLine 2", "no" => "Beskrivelse"}}
          ],
          reduce: socket do
        socket ->
          {:noreply, socket} =
            Transformer.handle_event(
              "update_field",
              %{
                "dom_id" => "item-1",
                "field" => field,
                "params" => Plug.Conn.Query.encode(%{"transformer_item" => %{field => value}})
              },
              socket
            )

          assert Enum.at(socket.assigns.items, 1) == other
          assert hd(socket.assigns.items).changes[String.to_existing_atom(field)] == value
          {:ok, _} = Transformer.update(%{event: "fetch_transformer_data", tag: "save"}, socket)

          assert_receive {:phoenix, :send_update,
                          {{BrandoAdmin.Components.Form, "collection_form"},
                           %{event: "provide_transformer_data", transformer_data: [saved, untouched]}}}

          assert Ecto.Changeset.get_field(saved, String.to_existing_atom(field)) == value
          assert Ecto.Changeset.get_field(saved, :title) == "First"
          assert Ecto.Changeset.get_field(untouched, :label) == %{"en" => "Other"}
          socket
      end
    end

    test "casts arrays and checkbox values from the browser, including clearing every array member" do
      socket = recovery_socket(Transformer.new_item("item-1", %MediaItem{id: 1}, is_new: false))

      for {field, value, expected} <- [
            {"aliases", ["One", "Two", ""], ["One", "Two"]},
            {"aliases", [""], []},
            {"tags", ["a", "b"], ["a", "b"]},
            {"tags", [""], []},
            {"featured", "true", true},
            {"featured", "false", false}
          ],
          reduce: socket do
        socket ->
          {:noreply, socket} =
            Transformer.handle_event(
              "update_field",
              %{
                "dom_id" => "item-1",
                "field" => field,
                "params" => Plug.Conn.Query.encode(%{"transformer_item" => %{field => value}})
              },
              socket
            )

          name = String.to_existing_atom(field)
          assert Ecto.Type.equal?(MediaItem.__schema__(:type, name), hd(socket.assigns.items).changes[name], expected)
          socket
      end
    end

    test "serialized params cannot change another field, an asset or an unknown row" do
      socket = recovery_socket(Transformer.new_item("item-1", %MediaItem{id: 1, title: "Before"}))

      for {dom_id, field, values} <- [
            {"item-1", "title", %{"size" => "large"}},
            {"item-1", "cover_id", %{"cover_id" => "42"}},
            {"item-1", "cover", %{"cover" => "42"}},
            {"missing", "title", %{"title" => "Changed"}}
          ] do
        {:noreply, updated} =
          Transformer.handle_event(
            "update_field",
            %{"dom_id" => dom_id, "field" => field, "params" => Plug.Conn.Query.encode(%{"transformer_item" => values})},
            socket
          )

        assert updated.assigns.items == socket.assigns.items
      end
    end

    test "casts the value, so an enum is saved as an atom" do
      source = %MediaItem{id: 1, title: "The Reins", size: :small}
      socket = recovery_socket(Transformer.new_item("item-1", source, is_new: false))

      {:noreply, socket} =
        Transformer.handle_event("update_field", %{"dom_id" => "item-1", "field" => "size", "value" => "large"}, socket)

      assert hd(socket.assigns.items).changes.size == :large

      {:ok, _} = Transformer.update(%{event: "fetch_transformer_data", tag: "save"}, socket)

      assert_receive {:phoenix, :send_update,
                      {{BrandoAdmin.Components.Form, "collection_form"},
                       %{event: "provide_transformer_data", transformer_data: [%Ecto.Changeset{changes: %{size: :large}}]}}}
    end

    test "only changes the subform's own fields" do
      socket = recovery_socket(Transformer.new_item("item-1", %{title: "The Reins", cover_id: 7}))

      for field <- ["cover", "cover_id", "id", "no_such_field"] do
        {:noreply, socket} =
          Transformer.handle_event("update_field", %{"dom_id" => "item-1", "field" => field, "value" => "1"}, socket)

        assert hd(socket.assigns.items).changes == %{}
      end
    end
  end

  describe "a listing with listing_context" do
    defp render_listing(listing_context) do
      field =
        %Collection{
          items: [
            %MediaItem{id: 1, title: "The Reins", size: :small, cover: nil},
            %MediaItem{id: 2, title: "Horsemen", size: :large, cover: nil}
          ]
        }
        |> Ecto.Changeset.change()
        |> Component.to_form()
        |> Access.get(:items)

      subform = %Subform{
        name: :items,
        cardinality: :many,
        style: {:transformer, :cover},
        layout: :grid,
        listing: &Listing.card/1,
        listing_context: listing_context,
        sub_fields: [input(:title, :text), input(:size, :radios)]
      }

      Transformer
      |> Phoenix.LiveViewTest.render_component(
        id: "collection-items",
        field: field,
        subform: subform,
        form_id: "collection_form",
        current_user: %Brando.Users.User{language: "en"},
        label: "Items",
        instructions: nil
      )
      |> Floki.parse_fragment!()
      |> Floki.find(".test-card")
    end

    test "gets its position and every entry in order" do
      assert [first, second] = render_listing(true)

      assert Floki.attribute(first, "data-index") == ["0"]
      assert Floki.attribute(second, "data-index") == ["1"]
      assert Floki.attribute(second, "data-count") == ["2"]
      assert Floki.attribute(second, "data-titles") == ["The Reins,Horsemen"]
      assert Floki.attribute(second, "data-dom-id") == ["transformer-item-2"]
    end

    test "without it, gets its entry and DOM id but no neighbours" do
      assert [first, _second] = render_listing(false)

      assert Floki.attribute(first, "data-dom-id") == ["transformer-item-1"]
      assert Floki.attribute(first, "data-index") == []
      assert Floki.attribute(first, "data-count") == []
    end

    test "re-renders every entry when one changes, since its neighbours read it" do
      items = [
        Transformer.new_item("item-1", %MediaItem{id: 1, title: "The Reins", size: :small}, is_new: false),
        Transformer.new_item("item-2", %MediaItem{id: 2, title: "Horsemen", size: :large}, is_new: false)
      ]

      socket =
        items
        |> hd()
        |> recovery_socket()
        |> Component.assign(:items, items)
        |> Component.update(:subform, fn subform ->
          %{subform | listing: &Listing.card/1, listing_context: true}
        end)

      {:noreply, socket} =
        Transformer.handle_event("update_field", %{"dom_id" => "item-1", "field" => "size", "value" => "single"}, socket)

      stream = socket.assigns.streams.transformer_items
      assert stream.reset?

      inserted =
        stream.inserts
        |> Enum.map(&(&1 |> elem(0) |> String.replace_prefix("transformer_items-", "")))
        |> Enum.uniq()
        |> Enum.sort()

      assert inserted == ["item-1", "item-2"]
    end
  end

  test "set_field/4 pushes the entry's field change to the transformer" do
    %Phoenix.LiveView.JS{ops: [["push", push]]} = Transformer.set_field("target", "item-1", :size, :large)

    assert push.event == "update_field"
    assert push.target == "target"
    assert push.value == %{dom_id: "item-1", field: "size", value: "large"}
  end

  test "upload progress does not dirty recovery, but completed delivery does" do
    item =
      Transformer.build_placeholder(
        %{"ref" => "upload-1", "filename" => "photo.jpg", "size" => 100, "kind" => "image"},
        %Subform{},
        MediaItem,
        %{}
      )

    {:noreply, socket} =
      Transformer.handle_event(
        "video_upload_progress",
        %{"request_ref" => "upload-1", "percentage" => 50},
        recovery_socket(item)
      )

    refute_receive {:phoenix, :send_update, _}
    image = %Brando.Images.Image{id: 42}
    {:ok, socket} = Transformer.update(%{event: "upload_complete", ref: "upload-1", asset: image}, socket)
    assert hd(socket.assigns.items).pending == nil

    assert_receive {:phoenix, :send_update,
                    {{BrandoAdmin.Components.Form, "collection_form"},
                     %{draft_dirty: true, updated_relation: [%{cover_id: 42}]}}}

    target = %Phoenix.LiveComponent.CID{cid: 7}
    assert {:ok, _} = Transformer.update(%{event: "capture_draft", capture_id: "capture-1", reply_to: target}, socket)

    assert_receive {:phoenix, :send_update,
                    {^target, %{event: "draft_part", data: [%{"cover_id" => 42, "sequence" => 0}]}}}
  end

  test "a transformer without a summary renders its fields directly, including a requested grid" do
    field =
      %Collection{
        items: [%MediaItem{id: 1, title: "Editable caption", cover: nil}, %MediaItem{id: 2, title: "Another", cover: nil}]
      }
      |> Ecto.Changeset.change()
      |> Component.to_form()
      |> Access.get(:items)

    subform = %Subform{
      name: :items,
      cardinality: :many,
      style: {:transformer, :cover},
      layout: :grid,
      sub_fields: [%Brando.Blueprint.Forms.Input{name: :title, type: :text, opts: [label: "Title"]}]
    }

    html =
      Phoenix.LiveViewTest.render_component(Transformer,
        id: "collection-items",
        field: field,
        subform: subform,
        form_id: "collection_form",
        current_user: %Brando.Users.User{language: "en"},
        label: "Items",
        instructions: nil
      )

    document = Floki.parse_fragment!(html)
    assert [_] = Floki.find(document, ".layout-list .subform-fields input[value='Editable caption']")
    assert [] = Floki.find(document, ".subform-edit")
    assert [] = Floki.find(document, ".modal")
    ids = document |> Floki.find("[id]") |> Floki.attribute("id")
    assert length(ids) == length(Enum.uniq(ids))

    # "Upload" sits inside the uploader hook, which opens the file dialog and
    # registers the file as a replacement for this entry.
    assert [upload] =
             Floki.find(document, "[phx-hook='Brando.TransformerUploader'] [data-pick-replace='transformer-item-1']")

    assert Floki.attribute(upload, "data-pick-kind") == ["images"]
    assert Floki.text(upload) =~ "Upload"
  end

  # A row's field is named by its label, as any form's is: a text input by its
  # `<label for>`, each language of a translated field by the field's label
  # and the language, whether the Blueprint gives a label or not.
  test "names each field of an entry by its label" do
    field =
      %Collection{items: [%MediaItem{id: 1, title: "Caption", cover: nil}]}
      |> Ecto.Changeset.change()
      |> Component.to_form()
      |> Access.get(:items)

    subform = %Subform{
      name: :items,
      cardinality: :many,
      style: {:transformer, :cover},
      sub_fields: [
        %Brando.Blueprint.Forms.Input{name: :title, type: :text, opts: [label: "Caption"]},
        %Brando.Blueprint.Forms.Input{name: :label, type: :i18n_text, opts: [label: "Credit"]},
        %Brando.Blueprint.Forms.Input{name: :description, type: :i18n_textarea, opts: []}
      ]
    }

    document =
      Transformer
      |> Phoenix.LiveViewTest.render_component(
        id: "collection-items",
        field: field,
        subform: subform,
        form_id: "collection_form",
        current_user: %Brando.Users.User{language: "en"},
        label: "Items",
        instructions: nil
      )
      |> Floki.parse_fragment!()

    row = Floki.find(document, "#transformer-item-1-fields")
    assert [input_id] = row |> Floki.find("input[name='transformer_item[title]']") |> Floki.attribute("id")
    assert row |> Floki.find("label[for='#{input_id}']") |> Floki.text() |> String.trim() == "Caption"

    assert row |> Floki.find("input[name='transformer_item[label][en]']") |> Floki.attribute("aria-label") == [
             "Credit (English)"
           ]

    assert row |> Floki.find("textarea[name='transformer_item[description][en]']") |> Floki.attribute("aria-label") ==
             ["Description (English)"]
  end

  test "builds a clean related record when no default is configured" do
    assert Transformer.build_default(%Subform{}, Item, %{title: "Parent"}, nil) == %{title: nil}
  end

  test "passes the parent and asset to an arity-2 default callback" do
    parent = %{title: "Parent"}
    asset = %{id: 42}

    subform = %Subform{
      default: fn received_parent, received_asset ->
        assert received_parent == parent
        assert received_asset == asset
        %Item{title: "Generated"}
      end
    }

    assert Transformer.build_default(subform, Item, parent, asset) == %{title: "Generated"}
  end

  test "retains explicit map defaults" do
    assert Transformer.build_default(%Subform{default: %{title: "Draft"}}, Item, %{}, nil) == %{
             title: "Draft"
           }
  end

  test "reports invalid callback return values" do
    subform = %Subform{default: fn _parent, _asset -> nil end}

    assert_raise ArgumentError, ~r/must return a map or struct, got: nil/, fn ->
      Transformer.build_default(subform, Item, %{}, nil)
    end
  end

  # Every item goes through the same render and the same save collection, so a
  # constructor that omits a key does not fail where it is written — it fails
  # later, inside render, as a KeyError with no obvious link to the upload that
  # produced it.
  describe "item shape" do
    @item_keys [:assets, :changes, :dom_id, :is_new, :pending, :replacing, :source]

    test "a new item carries every key" do
      item = Transformer.new_item("transformer-item-new-1", %{})

      assert item |> Map.keys() |> Enum.sort() == @item_keys
      assert item.is_new
      assert item.assets == %{}
      refute item.pending
    end

    test "an existing row carries every key" do
      item = Transformer.new_item("transformer-item-1", %Item{}, is_new: false)

      assert item |> Map.keys() |> Enum.sort() == @item_keys
      refute item.is_new
    end

    test "an upload placeholder carries every key" do
      file = %{"ref" => "tf-abc123", "filename" => "photo.jpg", "size" => 1024, "kind" => "image"}
      item = Transformer.build_placeholder(file, %Subform{}, Item, %{})

      assert item |> Map.keys() |> Enum.sort() == @item_keys
      assert item.assets == %{}
      assert item.pending.ref == "tf-abc123"
      assert item.pending.kind == :image
      assert item.pending.status == :waiting
      assert item.pending.size == 1024
    end

    test "a video placeholder is tagged as video" do
      file = %{"ref" => "tf-abc124", "filename" => "clip.mp4", "size" => 2048, "kind" => "video"}

      assert Transformer.build_placeholder(file, %Subform{}, Item, %{}).pending.kind == :video
    end
  end

  describe "dropping a file on an entry" do
    defp replacement_socket do
      item =
        Transformer.new_item("item-1", %{title: "The Reins", cover_id: 7}, assets: %{cover: %Brando.Images.Image{id: 7}})

      recovery_socket(item)
    end

    defp register(socket, ref \\ "tf-replace1") do
      {:noreply, socket} =
        Transformer.handle_event(
          "register_replacement",
          %{"dom_id" => "item-1", "file" => %{"ref" => ref, "filename" => "new.jpg", "size" => 10, "kind" => "image"}},
          socket
        )

      socket
    end

    test "keeps the entry, and its current asset, while the file uploads" do
      socket = register(replacement_socket())
      [item] = socket.assigns.items

      assert item.replacing.ref == "tf-replace1"
      assert item.replacing.filename == "new.jpg"
      assert item.source.cover_id == 7

      target = %Phoenix.LiveComponent.CID{cid: 7}
      {:ok, _} = Transformer.update(%{event: "capture_draft", capture_id: "c", reply_to: target}, socket)

      assert_receive {:phoenix, :send_update, {^target, %{data: [%{"cover_id" => 7, "title" => "The Reins"}]}}}
    end

    test "puts the delivered asset on the entry and keeps its other fields" do
      socket = register(replacement_socket())
      image = %Brando.Images.Image{id: 42}

      {:ok, socket} = Transformer.update(%{event: "upload_complete", ref: "tf-replace1", asset: image}, socket)
      [item] = socket.assigns.items

      assert item.replacing == nil
      assert item.source.cover_id == 42
      assert item.changes.cover_id == 42
      assert item.assets.cover == image

      assert_receive {:phoenix, :send_update,
                      {{BrandoAdmin.Components.Form, "collection_form"},
                       %{updated_relation: [%{cover_id: 42, title: "The Reins"}]}}}
    end

    test "a saved entry is saved with the new asset" do
      source = %MediaItem{id: 1, title: "The Reins", cover_id: 7}
      item = Transformer.new_item("item-1", source, is_new: false)

      socket =
        recovery_socket(item)
        |> Component.assign(:subform, %Subform{})
        |> register()

      {:ok, socket} =
        Transformer.update(%{event: "upload_complete", ref: "tf-replace1", asset: %Brando.Images.Image{id: 42}}, socket)

      {:ok, _} = Transformer.update(%{event: "fetch_transformer_data", tag: "save"}, socket)

      assert_receive {:phoenix, :send_update,
                      {{BrandoAdmin.Components.Form, "collection_form"},
                       %{event: "provide_transformer_data", transformer_data: [%Ecto.Changeset{} = changeset]}}}

      assert changeset.changes.cover_id == 42
    end

    test "can be cancelled, leaving the entry as it was" do
      {:noreply, socket} =
        Transformer.handle_event("cancel_replacement", %{"dom_id" => "item-1"}, register(replacement_socket()))

      [item] = socket.assigns.items
      assert item.replacing == nil
      assert item.source.cover_id == 7
    end

    test "a failed replacement leaves the entry as it was" do
      {:noreply, socket} =
        Transformer.handle_event(
          "upload_error",
          %{"error" => "Too large", "request_ref" => "tf-replace1"},
          register(replacement_socket())
        )

      [item] = socket.assigns.items
      assert item.replacing == nil
      assert item.source.cover_id == 7
    end

    test "ignores an unsafe ref and a placeholder target" do
      assert hd(register(replacement_socket(), "<script>").assigns.items).replacing == nil

      placeholder =
        Transformer.build_placeholder(
          %{"ref" => "tf-waiting", "filename" => "a.jpg", "kind" => "image"},
          %Subform{},
          MediaItem,
          %{}
        )

      {:noreply, socket} =
        Transformer.handle_event(
          "register_replacement",
          %{"dom_id" => placeholder.dom_id, "file" => %{"ref" => "tf-other", "filename" => "b.jpg"}},
          recovery_socket(placeholder)
        )

      assert hd(socket.assigns.items).replacing == nil
    end
  end

  describe "an entry's asset" do
    test "is saved when a saved entry's asset is removed" do
      source = %MediaItem{id: 1, title: "The Reins", cover_id: 7}
      socket = recovery_socket(Transformer.new_item("item-1", source, is_new: false))

      {:noreply, socket} = Transformer.handle_event("clear_asset", %{"dom_id" => "item-1", "kind" => "image"}, socket)
      {:ok, _} = Transformer.update(%{event: "fetch_transformer_data", tag: "save"}, socket)

      assert_receive {:phoenix, :send_update,
                      {{BrandoAdmin.Components.Form, "collection_form"},
                       %{event: "provide_transformer_data", transformer_data: [%Ecto.Changeset{} = changeset]}}}

      assert Map.fetch(changeset.changes, :cover_id) == {:ok, nil}
    end
  end

  describe "placeholder rejection" do
    test "refuses a ref that could not safely become a DOM id" do
      file = %{"ref" => "../../etc", "filename" => "x.jpg", "size" => 1, "kind" => "image"}

      refute Transformer.build_placeholder(file, %Subform{}, Item, %{})
    end

    test "refuses malformed entries rather than raising" do
      refute Transformer.build_placeholder(%{}, %Subform{}, Item, %{})
      refute Transformer.build_placeholder(%{"ref" => 1}, %Subform{}, Item, %{})
    end
  end

  # The rows a save that stays on the form wrote (`entry_saved`), against the
  # items the transformer sent for it (`fetch_transformer_data`)
  describe "the rows a save wrote" do
    defp sent_socket(items) do
      items
      |> hd()
      |> recovery_socket()
      |> Component.assign(:items, items)
      |> Component.assign(:asset_fields, [:cover])
      |> Component.assign(:sent_dom_ids, Enum.map(items, & &1.dom_id))
    end

    test "make a row added here the saved row, keeping changes since" do
      stored = Transformer.new_item("item-1", %MediaItem{id: 1, title: "Stored", sequence: 0}, is_new: false)
      added = %{Transformer.new_item("item-2", %{title: "New"}) | changes: %{title: "New, edited"}}
      rows = [%MediaItem{id: 2, title: "New", sequence: 1}, %MediaItem{id: 1, title: "Stored", sequence: 0}]

      {:ok, socket} = Transformer.update(%{event: "entry_saved", rows: rows}, sent_socket([stored, added]))

      assert [%{source: %MediaItem{id: 1}}, %{source: %MediaItem{id: 2}, is_new: false} = saved] = socket.assigns.items
      assert saved.changes == %{title: "New, edited"}
      assert saved.assets == %{cover: nil}
      assert socket.assigns.sent_dom_ids == []
    end

    test "that don't line up with what was sent leave the items as they are" do
      stored = Transformer.new_item("item-1", %MediaItem{id: 1, title: "Stored", sequence: 0}, is_new: false)
      added = Transformer.new_item("item-2", %{title: "New"})
      items = [stored, added]

      for rows <- [
            [%MediaItem{id: 3, sequence: 0}, %MediaItem{id: 2, sequence: 1}],
            [%MediaItem{id: 1, sequence: 0}]
          ] do
        {:ok, socket} = Transformer.update(%{event: "entry_saved", rows: rows}, sent_socket(items))
        assert socket.assigns.items == items
      end
    end

    # A saved while B's save was processing, with a row X added: the rows
    # read back hold X, the rows B's save wrote don't. Each item B sent is
    # its written row, and X joins as a row another editor's save added.
    test "written by this save make the items, with a row another editor's save added" do
      stored = Transformer.new_item("item-1", %MediaItem{id: 1, title: "Stored", sequence: 0}, is_new: false)
      added = Transformer.new_item("item-2", %{title: "New"})

      socket =
        [stored, added]
        |> sent_socket()
        |> Component.assign(initialized?: true, base_ids: [1], open_entries: MapSet.new())
        |> Component.assign(editing_dom_id: nil, picking_dom_id: nil)

      written = [%MediaItem{id: 1, title: "Stored", sequence: 0}, %MediaItem{id: 2, title: "New", sequence: 1}]
      rows = written ++ [%MediaItem{id: 4, title: "From A", sequence: 1}]

      {:ok, socket} = Transformer.update(%{event: "entry_saved", rows: rows, written: written}, socket)

      assert socket.assigns.items |> Enum.map(&{&1.is_new, &1.source.id}) |> Enum.sort() ==
               [{false, 1}, {false, 2}, {false, 4}]

      assert Enum.sort(socket.assigns.base_ids) == [1, 2, 4]
    end

    # A saved while B's save was processing, with a row X added; the Form
    # read B's rows back after A's save, so they hold X too and don't line
    # up with what B sent. A's save reaches B next with the same rows. X is
    # A's addition, not a row B removed: B keeps it, and B's next save
    # writes it. B's row N may show twice here (its saved copy next to the
    # new one B holds), which the editor sees; this asserts only on X.
    test "that don't line up keep a row another editor's save added" do
      stored = Transformer.new_item("item-1", %MediaItem{id: 1, title: "Stored", sequence: 0}, is_new: false)
      added = Transformer.new_item("item-2", %{title: "New"})

      socket =
        [stored, added]
        |> sent_socket()
        |> Component.assign(initialized?: true, base_ids: [1], open_entries: MapSet.new())
        |> Component.assign(editing_dom_id: nil, picking_dom_id: nil)

      rows = [
        %MediaItem{id: 1, title: "Stored", sequence: 0},
        %MediaItem{id: 2, title: "New", sequence: 1},
        %MediaItem{id: 4, title: "From A", sequence: 2}
      ]

      {:ok, socket} = Transformer.update(%{event: "entry_saved", rows: rows}, socket)
      assert socket.assigns.items == [stored, added]

      {:ok, socket} = Transformer.update(%{event: "entry_saved_elsewhere", rows: rows}, socket)

      assert [%{is_new: false, changes: changes}] = Enum.filter(socket.assigns.items, &match?(%{source: %{id: 4}}, &1))
      assert changes == %{}
    end
  end
end
