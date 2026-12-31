defmodule Brando.StoredVersions do
  @moduledoc """
  An article, its translation and their stored versions as the release before
  `Brando.EntryDocument` wrote them (`test/fixtures/stored_versions`): plain
  `term_to_binary` terms with the records an entry refers to embedded.

  `insert!/0` puts the same rows, with the same ids, in the test's sandbox, so a
  stored version can be read, compared and restored as on a site upgraded with
  it. The files:

    * `revision.etf`: `Revisions.create_revision/4` of the article, holding a
      variable of the type `html`, as before 0.55, and names this release does
      not have: a field, a list with its row's module, and an option of
      `language`.
    * `plain.etf`: the same without those, which the old code can still read.
    * `pending.etf`: the translation's pending version, with a new block.
    * `receipt.etf`: the `undo` of a receipt whose proposal changed the article.
    * `digests.json`: what the old code computed of them.

  Everything is in there that an entry can own: embeds, translated values, a
  gallery with one image twice, a gallery variable, rows that own rows, a table
  and blocks in a block. Never write the files again: they are how the bytes on
  sites look.

  Two tests that insert the same ids at once wait for each other: a module that
  does is `async: true, group: :shared_locks`.
  """

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentifier
  alias Brando.Content.Identifier
  alias Brando.Content.Module
  alias Brando.Content.Palette
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.EntryDocument
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Images.Image
  alias Brando.Pages.Page
  alias Brando.Repo
  alias Brando.Revisions.Revision
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleAuthor
  alias Brando.SyncTest.ArticleAuthorLink
  alias Brando.SyncTest.ArticleItem
  alias Brando.SyncTest.ArticleItemModule
  alias Brando.SyncTest.ArticleQuote
  alias Brando.Translations.Group
  alias Brando.Translations.Member
  alias Brando.Translations.Sync
  alias Brando.Users.User
  alias Brando.Villain.Blocks.GalleryBlock
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias Brando.Villain.Blocks.PictureBlock
  alias Brando.Villain.Blocks.TextBlock

  @dir Path.expand("../fixtures/stored_versions", __DIR__)

  # No test's rows get ids this high from a sequence
  @base 438_400_000
  @article @base + 100_000
  @translation @base + 200_000
  @at ~N[2026-12-01 12:00:00]

  @doc "The bytes of one of the files."
  def read(name), do: File.read!(Path.join(@dir, name))

  @doc "What the old code computed of the files, by name."
  def digests, do: "digests.json" |> read() |> Jason.decode!()

  def article_id, do: @article
  def translation_id, do: @translation
  def group_id, do: @base + 1
  def member_id, do: @base + 3
  def image_id(n), do: @base + 10 + n

  @doc """
  The user, the article with everything it owns, and its synchronized
  translation, made from the article before it got its last block.
  """
  def insert! do
    user =
      insert_row!(%User{id: @base, name: "Stored", email: "stored-versions@example.com", role: :superuser, language: :en})

    for {name, n} <- [{"harbour", 0}, {"beach", 1}] do
      insert_row!(%Image{
        id: image_id(n),
        path: "#{name}.jpg",
        width: 300,
        height: 200,
        sizes: Map.new(~w(micro thumb small medium large xlarge mobile), &{&1, "#{&1}/#{name}.jpg"}),
        creator_id: @base
      })
    end

    insert_row!(%Palette{
      id: @base + 20,
      uid: "stored-palette",
      name: "Coast",
      key: "stored-coast",
      namespace: "general",
      creator_id: @base
    })

    for {id, uid, multi} <- [{@base + 30, "stored-story", true}, {@base + 31, "stored-child", false}] do
      insert_row!(%Module{
        id: id,
        uid: uid,
        name: %{"en" => "Story"},
        namespace: %{"en" => "Stories"},
        help_text: %{"en" => ""},
        class: "story",
        code: "{{ heading }}",
        multi: multi
      })
    end

    insert_row!(%Page{
      id: @base + 40,
      title: "Related",
      uri: "stored-related",
      language: :no,
      template: "default.html",
      status: :published,
      creator_id: @base
    })

    Repo.insert!(%Identifier{
      id: @base + 41,
      schema: Page,
      entry_id: @base + 40,
      title: "Related",
      language: :no,
      status: :published,
      updated_at: ~U[2026-12-01 12:00:00Z]
    })

    for id <- [@article, @translation], do: Repo.insert!(entry(id))
    Repo.insert!(%Group{id: group_id(), entry_type: to_string(Article), source_generation: 1})

    baseline =
      Article
      |> Repo.get!(@article)
      |> Repo.preload(Brando.Blueprint.preloads_for(Article))
      |> Sync.baseline_for(Article)

    for {id, entry_id, language, role} <- [
          {@base + 2, @article, "no", :source},
          {member_id(), @translation, "en", :target}
        ] do
      Repo.insert!(%Member{
        id: id,
        group_id: group_id(),
        entry_type: to_string(Article),
        entry_id: entry_id,
        language: language,
        role: role,
        last_synced_generation: 1,
        baseline: if(role == :target, do: baseline, else: %{})
      })
    end

    user
  end

  defp insert_row!(row), do: Repo.insert!(%{row | inserted_at: @at, updated_at: @at})

  @doc "The article or the translation as `insert!/0` stores it, with everything it owns."
  def entry(id) do
    source? = id == @article
    text = fn no, en -> if source?, do: no, else: en end

    %Article{
      id: id,
      title: text.("Kysten", "The coast"),
      slug: text.("kysten", "the-coast"),
      subtitle: text.("Langs havet", "By the sea"),
      language: if(source?, do: :no, else: :en),
      status: :published,
      year: 2026,
      featured: true,
      creator_id: @base,
      cover_id: image_id(0),
      photos: gallery(id + 10, [0, 1, 0]),
      items: [item(id + 100, 0, text.("Punkt", "Point")), item(id + 200, 1, text.("Nytt punkt", "New point"))],
      quotes: [
        %ArticleQuote{
          id: "43840000-0000-4000-8000-000000000001",
          uid: "stored-quote",
          text: text.("Sitat", "Quote"),
          credit: "Anon"
        }
      ],
      author: %ArticleAuthor{
        id: id + 300,
        name: "Example Author",
        portrait_id: image_id(1),
        links: [%ArticleAuthorLink{id: id + 301, label: "Example Hotel", gallery: gallery(id + 310, [1])}]
      },
      related_entries: [
        %Article.RelatedEntriesIdentifier{
          id: id + 400,
          identifier_id: @base + 41,
          sequence: 0,
          inserted_at: @at,
          updated_at: @at
        }
      ],
      entry_blocks: [
        %Article.Blocks{id: id + 1000, sequence: 0, block: story(id + 1000, text)},
        %Article.Blocks{id: id + 2000, sequence: 1, block: table(id + 2000, text)}
      ],
      entry_notes: [%Article.Notes{id: id + 3000, sequence: 0, block: note(id + 3000, text)}],
      inserted_at: @at,
      updated_at: @at
    }
  end

  @doc "`record` with `fun` of each picture in the galleries that it and its rows have."
  def map_pictures(%GalleryObject{} = picture, fun), do: fun.(picture)
  def map_pictures([_ | _] = rows, fun), do: Enum.map(rows, &map_pictures(&1, fun))

  def map_pictures(%{__meta__: _} = record, fun),
    do: struct!(record, for({key, value} <- Map.from_struct(record), do: {key, map_pictures(value, fun)}))

  def map_pictures(value, _fun), do: value

  @doc """
  Stores `entry` as an inactive revision, as the release that took it: `fun` gets
  the entry as it is stored and drops what its schema had not got yet.
  """
  def revision!(%schema{id: id} = entry, number, fun \\ & &1) do
    {:ok, _format, stored} = entry |> EntryDocument.store() |> EntryDocument.read()

    insert_revision!(schema, id, number, fun.(stored))
  end

  @doc "Stores `stored`, a file's bytes or a term, as an inactive revision of the entry `id`."
  def insert_revision!(schema, id, number, stored) do
    Repo.insert!(%Revision{
      entry_type: to_string(schema),
      entry_id: id,
      revision: number,
      active: false,
      metadata: %{},
      encoded_entry: if(is_binary(stored), do: stored, else: as_stored(stored))
    })
  end

  # In the format the site writes, without loading what `term` lacks
  defp as_stored(term) do
    if Brando.config(:store_entry_documents) do
      bytes = Brando.Utils.term_to_binary(term)
      "brando:entry" <> <<1>> <> :crypto.hash(:sha256, bytes) <> bytes
    else
      Brando.Utils.term_to_binary(term)
    end
  end

  @doc "A block for the article to get after its translation was last synchronized."
  def added_block,
    do: %Article.Blocks{
      id: @article + 4000,
      entry_id: @article,
      sequence: 2,
      block: note(@article + 4000, fn no, _ -> no end)
    }

  @doc "`article`, loaded, as a release from before 0.55 stored it: its rich text variables are typed `html`."
  def with_html_var(article) do
    update_in(article, [Access.key(:entry_blocks), Access.at(0), Access.key(:block), Access.key(:vars)], fn vars ->
      Enum.map(vars, &if(&1.type == :rich_text, do: %{&1 | type: :html}, else: &1))
    end)
  end

  defp item(id, n, label) do
    %ArticleItem{
      id: id,
      uid: "stored-item-#{n}",
      label: label,
      link: "/#{n}",
      sequence: n,
      cover_id: image_id(n),
      item_modules: [%ArticleItemModule{id: id + 1, module_id: @base + 30, sequence: 0}]
    }
  end

  defp gallery(id, images) do
    objects =
      for {image, n} <- Enum.with_index(images) do
        %GalleryObject{
          id: id + n + 1,
          image_id: image_id(image),
          sequence: n,
          creator_id: @base,
          config: %{"alt" => "#{n}"},
          inserted_at: @at,
          updated_at: @at
        }
      end

    %Gallery{id: id, config_target: "default", gallery_objects: objects, inserted_at: @at, updated_at: @at}
  end

  defp block(id, fields) do
    struct!(
      %Block{
        id: id,
        uid: "stored-block-#{id}",
        # The same in both languages
        sync_uid: "stored-sync-#{rem(id, 100_000)}",
        type: :module,
        module_id: @base + 31,
        module_version: 1,
        source: Article.Blocks,
        creator_id: @base,
        sequence: 0,
        rendered_html: "<p>Rendered</p>",
        inserted_at: @at,
        updated_at: @at
      },
      fields
    )
  end

  defp story(id, text) do
    block(id,
      module_id: @base + 30,
      multi: true,
      palette_id: @base + 20,
      anchor: text.("kyst", "coast"),
      description: text.("Innledning", "Introduction"),
      identifier_metas: %{"#{@base + 41}" => %{"label" => text.("Les", "Read")}},
      block_identifiers: [%BlockIdentifier{id: id + 1, identifier_id: @base + 41, sequence: 0}],
      refs: [
        ref(id + 10, "body", 0, %TextBlock{
          type: "text",
          data: %TextBlock.Data{text: text.("<p>Første</p>", "<p>First</p>"), extensions: ["p", "link"]}
        }),
        ref(id + 11, "picture", 1, picture(text), image_id: image_id(1)),
        ref(id + 12, "gallery", 2, gallery_data(text), gallery: gallery(id + 20, [0, 1, 0]))
      ],
      vars: [
        var(id + 30, :string, "heading", 0, value: text.("Havn", "Harbour")),
        var(id + 31, :rich_text, "lede", 1, value: text.("<p>Ingress</p>", "<p>Lede</p>")),
        var(id + 32, :gallery, "shots", 2, gallery: gallery(id + 40, [1, 0])),
        var(id + 33, :link, "more", 3,
          link_type: :identifier,
          identifier_id: @base + 41,
          link_text: text.("Mer", "More")
        ),
        var(id + 34, :select, "size", 4,
          value: "large",
          options: [%Var.Option{label: %{"en" => "Large", "no" => "Stor"}, value: "large"}]
        )
      ],
      children: [
        block(id + 100,
          type: :module_entry,
          parent_id: id,
          refs: [
            ref(id + 110, "body", 0, %TextBlock{
              type: "text",
              data: %TextBlock.Data{text: text.("<p>Barn</p>", "<p>Child</p>")}
            })
          ]
        )
      ]
    )
  end

  defp table(id, text) do
    rows =
      for {day, n} <- Enum.with_index([text.("Mandag", "Monday"), text.("Søndag", "Sunday")]) do
        row_id = id + 10 + n * 10

        %TableRow{
          id: row_id,
          sync_uid: "stored-row-#{n}",
          sequence: n,
          vars: [
            var(row_id + 1, :string, "day", 0, value: day),
            var(row_id + 2, :boolean, "open", 1, value_boolean: n == 0)
          ],
          inserted_at: @at,
          updated_at: @at
        }
      end

    block(id, table_rows: rows, anchor: "table")
  end

  defp note(id, text) do
    body = %TextBlock{type: "text", data: %TextBlock.Data{text: text.("<p>Notat</p>", "<p>Note</p>")}}

    block(id,
      source: if(rem(id, 100_000) == 3000, do: Article.Notes, else: Article.Blocks),
      refs: [ref(id + 1, "body", 0, body)]
    )
  end

  defp ref(id, name, n, data, fields \\ []) do
    struct!(
      %Ref{id: id, uid: "stored-ref-#{id}", name: name, sequence: n, data: data, inserted_at: @at, updated_at: @at},
      fields
    )
  end

  defp var(id, type, key, n, fields) do
    struct!(
      %Var{
        id: id,
        type: type,
        key: key,
        label: %{"en" => "Label", "no" => "Etikett"},
        sequence: n,
        creator_id: @base,
        inserted_at: @at,
        updated_at: @at
      },
      fields
    )
  end

  defp picture(text),
    do: %PictureBlock{
      type: "picture",
      data: %PictureBlock.Data{title: text.("Bildet", "The picture"), alt: "Alt", lazyload: true}
    }

  defp gallery_data(text) do
    overrides =
      for placement <- [0, 1],
          do: %GalleryObjectOverride{
            uid: "stored-override-#{placement}",
            object_id: to_string(image_id(0)),
            object_type: :image,
            placement: placement,
            use_default_title: false,
            title: "#{text.("Havn", "Harbour")} #{placement}"
          }

    %GalleryBlock{type: "gallery", data: %GalleryBlock.Data{type: :slider, gallery_object_overrides: overrides}}
  end
end
