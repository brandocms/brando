defmodule Brando.Content.ModuleSyncTest do
  @moduledoc """
  Covers what a module save does to the blocks that already use it.

  Every one of these runs through `sync_module/2` on plain structs — the same
  function the update mutation calls for every block on the site — so the
  assertions are about the migration itself, not about the admin UI on top of it.
  """
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.Blocks
  alias Brando.Content.Module
  alias Brando.Content.Ref
  alias Brando.Content.Var
  alias Brando.Villain.Blocks, as: VillainBlocks
  alias Ecto.Changeset

  defp header_data(text \\ "Heading") do
    %VillainBlocks.HeaderBlock{
      type: "header",
      data: %VillainBlocks.HeaderBlock.Data{level: 2, text: text}
    }
  end

  defp picture_data do
    %VillainBlocks.PictureBlock{
      type: "picture",
      data: %VillainBlocks.PictureBlock.Data{title: "A picture"}
    }
  end

  defp ref(name, data, opts \\ []) do
    %Ref{
      id: Keyword.get(opts, :id),
      name: name,
      description: Keyword.get(opts, :description),
      uid: "uid-#{name}",
      data: data,
      sequence: 0
    }
  end

  defp module(attrs) do
    struct(
      %Module{
        id: 22,
        uid: "modmodmodmod",
        name: %{"en" => "Test"},
        namespace: %{"en" => "general"},
        class: "test",
        code: "<div>{% ref refs.h2 %}</div>",
        version: 2,
        refs: [],
        vars: []
      },
      attrs
    )
  end

  defp block(attrs) do
    struct(
      %Block{
        id: 100,
        uid: "blockblockblo",
        type: :module,
        module_id: 22,
        module_version: 1,
        refs: [],
        vars: []
      },
      attrs
    )
  end

  defp synced_refs(changeset) do
    changeset
    |> Changeset.get_assoc(:refs)
    |> Enum.map(&{Changeset.get_field(&1, :name), Changeset.get_field(&1, :data)})
    |> Map.new()
  end

  test "additive rich-text controls synchronize without replacing authored HTML or footnote settings" do
    alias Brando.Villain.Blocks.TextBlock

    config = %TextBlock.Data{
      extensions: ["p", "color"],
      footnotes: true,
      text: "Default",
      styles: TextBlock.Data.default_styles()
    }

    old_ref = ref("text", %TextBlock{type: "text", data: %{config | text: "<p class=\"lede\">Authored words</p>"}}, id: 1)
    preset = Brando.Blueprint.Forms.RichText.add_preset(config.extensions, :article)
    new_ref = ref("text", %TextBlock{type: "text", data: %{config | extensions: preset}}, id: 1)
    updated = block(refs: [old_ref]) |> Blocks.sync_module(module(refs: [new_ref])) |> synced_refs()
    assert updated["text"].data.text == "<p class=\"lede\">Authored words</p>"
    assert updated["text"].data.extensions == preset
    assert updated["text"].data.footnotes
    assert hd(updated["text"].data.styles).class == "lede"
  end

  describe "refs the module no longer defines" do
    test "are retained instead of deleted" do
      module = module(refs: [ref("h2", header_data("From module"))])

      block =
        block(
          refs: [
            ref("h2", header_data("Editor wrote this"), id: 1),
            ref("gone", header_data("Content nobody wants to lose"), id: 2)
          ]
        )

      refs = block |> Blocks.sync_module(module) |> synced_refs()

      assert Map.has_key?(refs, "gone")
      assert refs["gone"].data.text == "Content nobody wants to lose"
    end

    test "leave the block behind the module's version" do
      module = module(refs: [ref("h2", header_data())])
      block = block(refs: [ref("h2", header_data(), id: 1), ref("gone", header_data(), id: 2)])

      changeset = Blocks.sync_module(block, module)

      refute Map.has_key?(changeset.changes, :module_version)
      assert Changeset.get_field(changeset, :module_version) == 1
    end

    test "are untouched by the module's template settings" do
      module = module(refs: [ref("h2", header_data())])

      block =
        block(refs: [ref("gone", header_data("Kept"), id: 2, description: "editor description")])

      changeset = Blocks.sync_module(block, module)

      gone =
        changeset
        |> Changeset.get_assoc(:refs)
        |> Enum.find(&(Changeset.get_field(&1, :name) == "gone"))

      assert Changeset.get_field(gone, :description) == "editor description"
      assert Changeset.get_field(gone, :data).data.text == "Kept"
    end
  end

  describe "refs the module retyped" do
    test "keep the block's own data rather than being merged into garbage" do
      module = module(refs: [ref("hero", picture_data())])
      block = block(refs: [ref("hero", header_data("Still a heading"), id: 1)])

      refs = block |> Blocks.sync_module(module) |> synced_refs()

      assert refs["hero"].__struct__ == VillainBlocks.HeaderBlock
      assert refs["hero"].data.text == "Still a heading"
    end

    test "leave the block behind the module's version" do
      module = module(refs: [ref("hero", picture_data())])
      block = block(refs: [ref("hero", header_data(), id: 1)])

      assert Blocks.sync_module(block, module) |> Changeset.get_field(:module_version) == 1
    end
  end

  describe "a media ref" do
    # `media` module refs drive picture/video/gallery/svg block refs by design —
    # `PictureBlock.apply_ref/3` has a MediaBlock clause that reads
    # `template_picture` out of the source. That is a match, not a retype.
    test "still drives a picture block ref, and the block is stamped" do
      media =
        ref("hero", %VillainBlocks.MediaBlock{
          type: "media",
          data: %VillainBlocks.MediaBlock.Data{
            template_picture: %VillainBlocks.PictureBlock.Data{img_class: "from-module"}
          }
        })

      module = module(refs: [media])
      block = block(refs: [ref("hero", picture_data(), id: 1)])

      changeset = Blocks.sync_module(block, module)
      refs = synced_refs(changeset)

      assert refs["hero"].__struct__ == VillainBlocks.PictureBlock
      assert refs["hero"].data.img_class == "from-module"
      assert Changeset.get_change(changeset, :module_version) == 2
    end
  end

  describe "the fields an editor sets on a media ref" do
    # An editor's own texts for one placement of a picture, video, gallery or
    # file, and the asset they chose, stay with the block on a module save;
    # the module's settings follow the module.
    alias VillainBlocks.{FileBlock, GalleryBlock, GalleryObjectOverride, MapBlock, MediaBlock, PictureBlock, VideoBlock}

    defp synced_ref(block, module, name) do
      block
      |> Blocks.sync_module(module)
      |> Changeset.get_assoc(:refs)
      |> Enum.map(&Changeset.apply_changes/1)
      |> Enum.find(&(&1.name == name))
    end

    defp placed_picture do
      %PictureBlock{
        type: "picture",
        data: %PictureBlock.Data{
          title: "<p>Kari's caption</p>",
          credits: "Photo: Kari",
          alt: "Two boats in a harbour",
          link: "https://example.com/boats",
          img_class: "old"
        }
      }
    end

    defp assert_picture_kept(%Ref{} = ref) do
      assert ref.image_id == 7
      assert ref.data.data.title == "<p>Kari's caption</p>"
      assert ref.data.data.credits == "Photo: Kari"
      assert ref.data.data.alt == "Two boats in a harbour"
      assert ref.data.data.link == "https://example.com/boats"
      assert ref.data.data.img_class == "from-module"
    end

    test "a picture keeps its title, credits, alt, link and image" do
      module_ref = ref("hero", %PictureBlock{type: "picture", data: %PictureBlock.Data{img_class: "from-module"}})
      block = block(refs: [%{ref("hero", placed_picture(), id: 1) | image_id: 7}])

      assert_picture_kept(synced_ref(block, module(refs: [module_ref]), "hero"))
    end

    test "a picture in a media ref keeps them too" do
      module_ref =
        ref("hero", %MediaBlock{
          type: "media",
          data: %MediaBlock.Data{template_picture: %PictureBlock.Data{img_class: "from-module"}}
        })

      block = block(refs: [%{ref("hero", placed_picture(), id: 1) | image_id: 7}])

      assert_picture_kept(synced_ref(block, module(refs: [module_ref]), "hero"))
    end

    test "a video keeps its caption, cover and video, and its poster follows the module" do
      placed =
        %VideoBlock{
          type: "video",
          data: %VideoBlock.Data{
            title: "<p>Kari's caption</p>",
            poster: "/media/a.jpg",
            cover_image_id: 12,
            video_class: "old"
          }
        }

      module_ref =
        ref("clip", %VideoBlock{type: "video", data: %VideoBlock.Data{poster: "/media/b.jpg", video_class: "from-module"}})

      block = block(refs: [%{ref("clip", placed, id: 1) | video_id: 9}])

      synced = synced_ref(block, module(refs: [module_ref]), "clip")

      assert synced.video_id == 9
      assert synced.data.data.title == "<p>Kari's caption</p>"
      assert synced.data.data.poster == "/media/b.jpg"
      assert synced.data.data.cover_image_id == 12
      assert synced.data.data.video_class == "from-module"
    end

    test "a gallery keeps the overrides of its objects and its gallery" do
      override = %GalleryObjectOverride{
        object_id: "3",
        object_type: :image,
        alt: "A boat",
        use_default_alt: false
      }

      placed =
        %GalleryBlock{type: "gallery", data: %GalleryBlock.Data{gallery_object_overrides: [override], class: "old"}}

      module_ref = ref("photos", %GalleryBlock{type: "gallery", data: %GalleryBlock.Data{class: "from-module"}})
      block = block(refs: [%{ref("photos", placed, id: 1) | gallery_id: 5}])

      synced = synced_ref(block, module(refs: [module_ref]), "photos")

      assert synced.gallery_id == 5
      assert [%GalleryObjectOverride{alt: "A boat", use_default_alt: false}] = synced.data.data.gallery_object_overrides
      assert synced.data.data.class == "from-module"
    end

    test "a file keeps its title, label, description and file" do
      placed =
        %FileBlock{
          type: "file",
          data: %FileBlock.Data{title: "Annual report", label: "Download", description: "The 2026 report", class: "old"}
        }

      module_ref =
        ref("doc", %MediaBlock{
          type: "media",
          data: %MediaBlock.Data{template_file: %FileBlock.Data{class: "from-module"}}
        })

      block = block(refs: [%{ref("doc", placed, id: 1) | file_id: 4}])

      synced = synced_ref(block, module(refs: [module_ref]), "doc")

      assert synced.file_id == 4
      assert synced.data.data.title == "Annual report"
      assert synced.data.data.label == "Download"
      assert synced.data.data.description == "The 2026 report"
      assert synced.data.data.class == "from-module"
    end

    test "a map keeps the address an editor pasted" do
      placed =
        %MapBlock{
          type: "map",
          data: %MapBlock.Data{embed_url: "https://www.google.com/maps/embed?pb=harbour", source: :gmaps}
        }

      module_ref = ref("map", %MapBlock{type: "map", data: %MapBlock.Data{}})
      block = block(refs: [ref("map", placed, id: 1)])

      synced = synced_ref(block, module(refs: [module_ref]), "map")

      assert synced.data.data.embed_url == "https://www.google.com/maps/embed?pb=harbour"
      assert synced.data.data.source == :gmaps
    end
  end

  describe "a clean migration" do
    test "stamps the version without rewriting matching refs or select options" do
      option = %Var.Option{label: %{"en" => "Left"}, value: "left"}
      var = %Var{key: "alignment", type: :select, options: [option]}
      module = module(refs: [ref("h2", header_data())], vars: [var])
      saved = %{var | id: 2, value: "left", inserted_at: ~N[2025-01-01 00:00:00], updated_at: ~N[2025-02-01 00:00:00]}
      block = block(refs: [ref("h2", header_data("Editor text"), id: 1)], vars: [saved])

      assert Blocks.sync_module(block, module).changes == %{module_version: 2}
      assert Blocks.sync_module(%{block | module_version: 2}, module).changes == %{}
    end

    test "instantiates refs the block is missing" do
      module = module(refs: [ref("h2", header_data()), ref("added", header_data("Default"))])
      block = block(refs: [ref("h2", header_data("Editor text"), id: 1)])

      [existing, added] = block |> Blocks.sync_module(module) |> Changeset.get_assoc(:refs, :struct)

      assert existing.uid == "uid-h2"
      assert added.name == "added"
      assert added.data.data.text == "Default"
      assert is_binary(added.uid) and added.uid != "uid-added"
    end

    test "instantiating a new ref still stamps the version" do
      module = module(refs: [ref("added", header_data("Default"))])
      block = block(refs: [])

      assert Blocks.sync_module(block, module) |> Changeset.get_change(:module_version) == 2
    end

    test "preserves the editor's ref content while reapplying template settings" do
      module = module(refs: [ref("h2", header_data("Module placeholder"), description: "from module")])
      block = block(module_version: 2, refs: [ref("h2", header_data("Editor text"), id: 1, description: "stale")])

      [h2] = block |> Blocks.sync_module(module) |> Changeset.get_assoc(:refs)

      assert h2.changes == %{description: "from module"}
      assert Changeset.get_field(h2, :data).data.text == "Editor text"
      assert Changeset.get_field(h2, :uid) == "uid-h2"
    end

    test "treats a module with no version as version 1" do
      module = module(version: nil, refs: [ref("h2", header_data())])
      block = block(module_version: nil, refs: [ref("h2", header_data(), id: 1)])

      assert Blocks.sync_module(block, module) |> Changeset.get_change(:module_version) == 1
    end
  end

  describe "vars" do
    test "updates, reorders and removes select options at the same version, keeping the editor's value" do
      left = %Var.Option{label: %{"en" => "Left"}, value: "left"}
      right = %Var.Option{label: %{"en" => "Right"}, value: "right"}
      var = %Var{key: "alignment", type: :select, options: [left, right]}
      block = block(module_version: 2, vars: [%{var | id: 1, value: "left"}])

      for options <- [[%{left | label: %{"en" => "Start"}}, right], [right, left], [left], []] do
        module = module(vars: [%{var | options: options}])
        [synced] = block |> Blocks.sync_module(module) |> Changeset.get_assoc(:vars, :struct)

        assert synced.options == options
        assert synced.value == "left"
      end
    end

    test "the module no longer defines are retained and hold the block behind" do
      module = module(vars: [%Var{key: "title", type: :string, label: "Title"}])

      block =
        block(
          vars: [
            %Var{id: 1, key: "title", type: :string, label: "Title", value: "Editor value"},
            %Var{id: 2, key: "orphan", type: :string, label: "Orphan", value: "Kept"}
          ]
        )

      changeset = Blocks.sync_module(block, module)
      vars = Changeset.get_assoc(changeset, :vars)

      assert Enum.map(vars, &Changeset.get_field(&1, :key)) == ["title", "orphan"]

      assert changeset
             |> Changeset.get_assoc(:vars)
             |> Enum.find(&(Changeset.get_field(&1, :key) == "orphan"))
             |> Changeset.get_field(:value) == "Kept"

      assert Changeset.get_field(changeset, :module_version) == 1
    end

    test "added by the module are instantiated and the block is stamped" do
      module =
        module(vars: [%Var{key: "title", type: :string, label: "Title", value: "Default"}])

      block = block(vars: [])

      changeset = Blocks.sync_module(block, module)

      assert changeset |> Changeset.get_assoc(:vars) |> length() == 1
      assert Changeset.get_change(changeset, :module_version) == 2
    end

    test "keep the editor's value while template settings are reapplied" do
      module = module(vars: [%Var{key: "title", type: :string, label: "New label"}])
      block = block(vars: [%Var{id: 1, key: "title", type: :string, label: "Old", value: "Mine"}])

      var =
        block
        |> Blocks.sync_module(module)
        |> Changeset.get_assoc(:vars)
        |> List.first()

      assert Changeset.get_field(var, :value) == "Mine"
      assert Changeset.get_field(var, :label) == "New label"
    end
  end

  describe "a link var's default tab" do
    defp link_var(attrs) do
      struct(%Var{key: "cta", type: :link, label: "Call to action", link_type: :url, link_default_type: :url}, attrs)
    end

    defp synced_var(block, module) do
      block
      |> Blocks.sync_module(module)
      |> Changeset.get_assoc(:vars)
      |> List.first()
    end

    test "syncs from the module, and an empty var opens on it" do
      module = module(vars: [link_var(link_default_type: :identifier)])
      var = synced_var(block(vars: [link_var(id: 1)]), module)

      assert Changeset.get_field(var, :link_default_type) == :identifier
      assert Changeset.get_field(var, :link_type) == :identifier
    end

    test "keeps the kind of a link the editor has set" do
      module = module(vars: [link_var(link_default_type: :identifier)])

      url_var = synced_var(block(vars: [link_var(id: 1, value: "https://example.com")]), module)
      assert Changeset.get_field(url_var, :link_default_type) == :identifier
      assert Changeset.get_field(url_var, :link_type) == :url

      entry_var =
        synced_var(block(vars: [link_var(id: 1, link_type: :identifier, identifier_id: 5)]), module(vars: [link_var([])]))

      assert Changeset.get_field(entry_var, :link_default_type) == :url
      assert Changeset.get_field(entry_var, :link_type) == :identifier
    end

    test "leaves an empty var's tab alone when the default did not change" do
      module = module(vars: [link_var(link_default_type: :identifier)])
      var = synced_var(block(vars: [link_var(id: 1, link_default_type: :identifier, link_type: :url)]), module)

      refute Map.has_key?(var.changes, :link_type)
    end

    test "is where a var the module added opens" do
      module = module(vars: [link_var(id: 9, link_default_type: :identifier)])

      var = synced_var(block(vars: []), module)

      assert Changeset.get_field(var, :link_type) == :identifier
    end
  end
end
