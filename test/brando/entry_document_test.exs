defmodule Brando.EntryDocumentTest do
  # How a stored version of an entry is written, read and compared
  use Brando.ConnCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Transfer.Catalog
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.EntryDocument
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Images.Image
  alias Brando.Pages.Page
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.StoredVersions, as: Stored
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleAuthorLink
  alias Brando.SyncTest.ArticleItem
  alias Brando.SyncTest.ArticleItemModule

  # A type of a site's own, whose values are any Erlang term
  defmodule Term do
    @moduledoc false
    use Ecto.Type

    def type, do: :binary
    def cast(term), do: {:ok, term}
    def dump(term), do: {:ok, :erlang.term_to_binary(term)}
    def load(binary), do: {:ok, :erlang.binary_to_term(binary)}
    def equal?(one, other), do: one === other
  end

  defmodule Station do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "EntryDocumentTest",
      schema: "Station",
      singular: "station",
      plural: "stations",
      gettext_module: Brando.Gettext

    table "document_stations"
    identifier false
    persist_identifier false

    attributes do
      attribute :title, :string
      attribute :headline, :i18n_string
      attribute :price, :decimal
      attribute :offset, :float
      attribute :measured_at, :utc_datetime_usec
      attribute :reading, Brando.EntryDocumentTest.Term
      attribute :password_hash, :string
    end
  end

  describe "a document" do
    setup do
      article = fn -> Stored.article_id() |> then(&Repo.get!(Article, &1)) |> EntryCodec.preload() end
      %{user: Stored.insert!(), load: article}
    end

    test "holds what the entry owns, and the ids of the rest", c do
      assert {:ok, document} = c.load.() |> EntryDocument.encode() |> EntryDocument.decode(Article, Stored.article_id())

      assert document.cover_id == Stored.image_id(0)
      for key <- [:cover, :creator, :alternates], do: refute(is_map_key(document, key))
      [%{block: story}, %{block: %{table_rows: [%{vars: [_, _]}, _]}}] = document.entry_blocks
      for key <- [:module, :palette, :parent], do: refute(is_map_key(story, key))
      assert [%{refs: [%{data: %{data: %{text: "<p>Barn</p>"}}}]}] = story.children
      assert [%{image_id: harbour}, %{image_id: beach}, %{image_id: harbour}] = document.photos.gallery_objects
      assert [harbour, beach] == [Stored.image_id(0), Stored.image_id(1)]
      assert [%{gallery: %{gallery_objects: [_]}, entry_blocks: []}] = document.author.links
      assert EntryDocument.differing(document, c.load.()) == []
    end

    # As `brando_262` names the ones the entry has
    test "from before every variable had a key of its own gives them one, and the last keeps the key it prints by", c do
      var = &%Brando.Content.Var{key: &1, value: &2}

      vars = [
        var.("a", "1"),
        var.("b", "2"),
        var.("a", "3"),
        var.("a__2", "4"),
        var.("a", "5"),
        var.(nil, "6"),
        var.(nil, "7")
      ]

      named = [{"a__4", "1"}, {"b", "2"}, {"a__3", "3"}, {"a__2", "4"}, {"a", "5"}, {nil, "6"}, {nil, "7"}]

      stored =
        update_in(c.load.(), [Access.key(:entry_blocks), Access.at(1), Access.key(:block)], fn block ->
          [row | _] = block.table_rows
          %{block | vars: vars, table_rows: [%{row | vars: vars}]}
        end)

      assert {:ok, document} = stored |> Brando.Utils.term_to_binary() |> EntryDocument.decode()
      [_, %{block: %{vars: vars, table_rows: [%{vars: cells}]}}] = document.entry_blocks
      for vars <- [vars, cells], do: assert(Enum.map(vars, &{&1.key, &1.value}) == named)
    end

    test "is loaded in as many queries for many rows as for few", c do
      load = fn -> Article |> Repo.get!(Stored.article_id()) |> EntryDocument.complete() end
      few = queries(load)
      %{items: [item | _], author: %{id: author_id}} = c.load.()

      for n <- 1..20 do
        picks = [%ArticleItemModule{module_id: hd(item.item_modules).module_id, sequence: 0}]
        Repo.insert!(%ArticleItem{article_id: item.article_id, label: "#{n}", sequence: n + 1, item_modules: picks})

        gallery = %Gallery{
          config_target: "default",
          gallery_objects: [%GalleryObject{image_id: item.cover_id, sequence: 0}]
        }

        Repo.insert!(%ArticleAuthorLink{author_id: author_id, label: "#{n}", gallery: gallery})
      end

      assert queries(load) == few
      assert %{items: items, author: %{links: links}} = load.()
      assert Enum.all?(items, &match?([%{module_id: _}], &1.item_modules))
      assert Enum.map(links, & &1.label) == Enum.map(1..20, &to_string/1) ++ ["Example Hotel"]
      assert Enum.all?(links, &match?(%{gallery: %{gallery_objects: [_]}}, &1))
    end

    test "tells for a field, a row and a field in a row whether it says anything of it", c do
      {:ok, document} = c.load.() |> EntryDocument.encode() |> EntryDocument.decode(Article, Stored.article_id())
      [one, two] = document.items
      [%{block: story} | _] = document.entry_blocks
      author = Map.delete(document.author, :links)

      document = %{
        Map.drop(document, [:subtitle, :quotes])
        | items: [Map.drop(one, [:link, :item_modules])],
          author: author
      }

      item = &[:items, {:id, to_string(&1.id)} | &2]

      for said <- [
            [:title],
            [:items],
            item.(one, []),
            item.(one, [:label]),
            # Gone, or never there
            item.(two, [:link]),
            [:items, {:id, nil}, :link],
            [:author, {:id, "another"}, :name],
            [:photos, {:id, "another"}, :gallery_objects, {:id, "another"}, :config]
          ],
          do: assert({said, EntryDocument.says?(document, said)} == {said, true})

      for unsaid <- [
            [:subtitle],
            [:quotes, {:id, "1"}, :text],
            item.(one, [:link]),
            item.(one, [:item_modules, {:id, "1"}, :module_id]),
            [:author, {:id, "another"}, :links]
          ],
          do: assert({unsaid, EntryDocument.says?(document, unsaid)} == {unsaid, false})

      # A block names its fields as its form does
      %{refs: [%{uid: uid} = ref | _]} = story
      text = ["refs", {"uid", uid}, "data", "data", "text"]
      assert EntryDocument.says?(story, text)
      older = %{Map.delete(story, :anchor) | refs: [update_in(ref.data.data, &Map.delete(&1, :text))]}
      refute EntryDocument.says?(older, text)
      refute EntryDocument.says?(older, ["anchor"])

      # A text has no field for what a picture is described with
      assert EntryDocument.says?(story, ["refs", {"uid", uid}, "data", "data", "alt"])

      # The params that restore a version have all that is written
      params = %{title: "Then", items: [%{"id" => one.id, "label" => "A"}], author: %{id: 1, name: "Ada"}}

      for said <- [[:title], item.(one, [:label]), item.(two, [:link]), [:author, {:id, "2"}, :name]],
          do: assert({said, EntryDocument.says?(params, said)} == {said, true})

      for unsaid <- [[:unpublish_at], item.(one, [:link]), [:author, {:id, "1"}, :links]],
          do: assert({unsaid, EntryDocument.says?(params, unsaid)} == {unsaid, false})

      # A revision that is gone lacks nothing
      assert EntryDocument.says?(nil, [:subtitle])
    end

    # An import keeps the fingerprint of what it wrote. A row that is written
    # again without a change comes last in the table.
    test "has the rows of each row in one order, whatever the table's is", c do
      %{items: [one, two], author: %{id: author_id}} = c.load.()
      %{module_id: module_id} = hd(one.item_modules)
      Repo.delete_all(ArticleItemModule)
      Repo.delete_all(from(l in ArticleAuthorLink, where: l.author_id == ^author_id))

      for {sequence, item} <- [{2, one}, {1, two}, {1, one}, {2, two}],
          do: Repo.insert!(%ArticleItemModule{item_id: item.id, module_id: module_id, sequence: sequence})

      links = for label <- ~w(first second), do: Repo.insert!(%ArticleAuthorLink{author_id: author_id, label: label})
      fingerprint = EntryCodec.fingerprint(c.load.())
      Repo.update_all(from(l in ArticleAuthorLink, where: l.id == ^hd(links).id), set: [label: "first"])
      Repo.update_all(from(p in ArticleItemModule, where: p.sequence == 1), set: [module_id: module_id])

      entry = c.load.()
      assert for(item <- entry.items, do: Enum.map(item.item_modules, & &1.sequence)) == [[1, 2], [1, 2]]
      assert Enum.map(entry.author.links, & &1.label) == ["first", "second"]
      assert EntryCodec.fingerprint(entry) == fingerprint
    end

    test "puts back a picture whose row is gone under the name it had" do
      picture = &%GalleryObject{id: &1, uid: &2, image_id: &3}
      document = %Gallery{id: 1, gallery_objects: [picture.(5, nil, 1), picture.(6, nil, 2), picture.(7, "new", 3)]}
      now = %{document | gallery_objects: [picture.(6, nil, 2), picture.(9, "g5", 1)]}

      %{gallery_objects: objects} = EntryDocument.to_params(document, now)
      assert Enum.map(objects, &GalleryObject.name/1) == ["g5", "g6", "new"]
      # A save that gives a picture its name changes nothing in it
      named = Enum.map(document.gallery_objects, &GalleryObject.named/1)
      assert EntryDocument.differing(document, %{document | gallery_objects: named}) == []
    end

    test "of several entries is stored with their rows read together" do
      put_test_env(:store_entry_documents, true)
      entries = for id <- [Stored.article_id(), Stored.translation_id()], do: Repo.get!(Article, id)

      assert queries(fn -> EntryDocument.store(entries) end) == queries(fn -> EntryDocument.store(hd(entries)) end)
      assert EntryDocument.store(entries) == Enum.map(entries, &EntryDocument.store/1)
    end

    # As a form stores an entry it has not saved: a new row has no id to load by
    test "gives a row nothing that another one has", c do
      %{items: [item, _], author: author} = article = c.load.()
      picks = item.item_modules
      items = [%ArticleItem{label: "A", item_modules: picks}, %ArticleItem{label: "B"}, %{item | item_modules: []}, item]
      gallery = fn objects -> %{hd(author.links).gallery | gallery_objects: objects} end
      not_loaded = %ArticleAuthorLink{}.gallery
      [link] = author.links
      links = [%{link | id: 1, gallery: gallery.([])}, %{link | id: 2, gallery: not_loaded}]

      entry = EntryCodec.preload(%{article | items: items, author: %{author | links: links}})
      assert Enum.map(entry.items, & &1.item_modules) == [picks, [], [], picks]
      assert [%{gallery: %{gallery_objects: []}}, %{gallery: %{gallery_objects: [_]}}] = entry.author.links
    end

    test "is refused by a release from before documents, and one of a later format by this", c do
      <<"brando:entry", 1, rest::binary>> = binary = EntryDocument.encode(c.load.())
      assert_raise ArgumentError, fn -> :erlang.binary_to_term(binary) end
      assert_raise ArgumentError, fn -> Brando.Utils.binary_to_term(binary) end

      later = <<"brando:entry", 2, rest::binary>>
      assert EntryDocument.decode(later, Article, Stored.article_id()) == {:error, {:newer_format, 2}}
      assert EntryDocument.read(later, trusted: false) == {:error, {:newer_format, 2}}
    end

    test "is refused when its bytes are damaged, or another entry's", c do
      binary = EntryDocument.encode(c.load.())
      size = byte_size(binary)

      for at <- [0, 20, 60, div(size, 2), size - 1] do
        <<byte, rest::binary>> = binary_part(binary, at, size - at)
        damaged = binary_part(binary, 0, at) <> <<rem(byte + 1, 256)>> <> rest
        assert {at, EntryDocument.decode(damaged, Article, Stored.article_id())} == {at, {:error, :invalid_snapshot}}
      end

      for bytes <- [binary_part(binary, 0, 100), "brando:entry", "", <<131, 104, 3>>],
          do: assert(EntryDocument.decode(bytes) == {:error, :invalid_snapshot})

      assert EntryDocument.decode(binary, Article, Stored.translation_id()) == {:error, :invalid_snapshot}
      assert EntryDocument.decode(binary, Page, Stored.article_id()) == {:error, :invalid_snapshot}
    end
  end

  describe "names this release does not have" do
    # A name that was decoded once is known from then on, so each run makes its own
    test "are read in what this installation stored, and not in what comes from elsewhere" do
      name = "gone_#{System.unique_integer([:positive])}"
      term = :erlang.term_to_binary(Map.put(%Article{title: "Kysten"}, :renamed_field, "Coast"))
      bytes = String.replace(term, <<119, 13, "renamed_field">>, <<119, byte_size(name), name::binary>>)

      assert EntryDocument.read(bytes, trusted: false) == {:error, :invalid_snapshot}
      assert EntryDocument.rewrite(bytes, & &1) == {:error, :invalid_snapshot}
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
      assert {:ok, %Article{title: "Kysten"} = document} = EntryDocument.decode(bytes)
      assert Map.fetch!(document, String.to_existing_atom(name)) == "Coast"
    end

    # A term says how large it is, and is not decoded to find out
    test "are not made of a term that would fill the memory" do
      name = "gone_#{System.unique_integer([:positive])}"
      large = fn size -> <<131, 80, size::32, :zlib.compress(<<119, byte_size(name), name::binary>>)::binary>> end

      assert EntryDocument.read(large.(65 * 1024 * 1024)) == {:error, :invalid_snapshot}
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
      assert {:ok, 0, gone} = EntryDocument.read(large.(byte_size(name) + 2))
      assert Atom.to_string(gone) == name
    end
  end

  describe "values" do
    setup do
      Repo.repo().query!("""
      CREATE TABLE document_stations (id bigserial PRIMARY KEY, title text, headline jsonb, price numeric,
        "offset" double precision, measured_at timestamp(6), reading bytea, password_hash text)
      """)

      reading = {:wind, %{1 => "one", "one" => 1, one: 1.0}, <<255, 0, 254>>, [1 | 2]}

      station =
        Repo.insert!(%Station{
          title: "Ona",
          headline: %{"no" => "Fyret", "en" => "The lighthouse"},
          price: Decimal.new("10.500"),
          offset: -0.0,
          measured_at: ~U[2026-12-01 12:00:00.123456Z],
          reading: reading,
          password_hash: "secret"
        })

      %{station: station, reading: reading, user: Brando.Factory.insert(:random_user)}
    end

    for documents? <- [false, true] do
      test "come back as they were stored#{if documents?, do: ", from a document"}", c do
        put_test_env(:store_entry_documents, unquote(documents?))
        {:ok, %{revision: number}} = Revisions.create_revision(c.station, c.user)

        c.station
        |> Ecto.Changeset.change(title: "Runde", headline: %{}, price: Decimal.new("10.5"), offset: 0.0)
        |> Ecto.Changeset.change(measured_at: ~U[2026-12-01 12:00:00.123000Z], reading: nil, password_hash: "changed")
        |> Repo.update!()

        # The stations have no context to render them
        Oban.Testing.with_testing_mode(:manual, fn ->
          assert {:ok, _} = Revisions.set_entry_to_revision(Station, c.station.id, number, c.user)
        end)

        restored = Repo.get!(Station, c.station.id)
        assert restored == c.station
        assert {Decimal.to_string(restored.price), restored.reading} == {"10.500", c.reading}
        assert <<restored.offset::float>> == <<-0.0::float>>
      end
    end

    test "that are no data are refused, naming the field", c do
      for value <- [&String.upcase/1, self(), make_ref(), {:nested, [%{in: self()}]}] do
        assert_raise ArgumentError, ~r/:reading.* of Brando.EntryDocumentTest.Station holds a value/, fn ->
          EntryDocument.encode(%{c.station | reading: value})
        end
      end
    end

    test "that a Blueprint keeps from an editor are left out of what a receipt keeps, only", c do
      hash = fn opts ->
        c.station |> EntryDocument.encode(opts) |> EntryDocument.decode() |> elem(1) |> Map.get(:password_hash)
      end

      assert {hash.([]), hash.(withhold: true)} == {"secret", nil}
    end
  end

  describe "the records an entry refers to" do
    setup do
      %{user: Stored.insert!(), document: Stored.read("plain.etf") |> EntryDocument.decode() |> elem(1)}
    end

    test "are as they are now, and nil when they are gone, with the id kept", c do
      Repo.update_all(from(i in Image, where: i.id == ^Stored.image_id(0)), set: [path: "moved.jpg"])
      Repo.delete_all(from(i in Image, where: i.id == ^Stored.image_id(1)))

      article = EntryDocument.with_references(c.document)
      assert %{cover: %{path: "moved.jpg"}, author: %{portrait: nil, portrait_id: id}} = article
      assert id == Stored.image_id(1)
      [%{block: %{refs: refs, module: %{class: "story"}, vars: vars}} | _] = article.entry_blocks
      assert %{image: nil, image_id: ^id} = Enum.find(refs, &(&1.name == "picture"))
      assert %{identifier: %{title: "Related"}} = Enum.find(vars, &(&1.key == "more"))
    end

    # As the entry itself is read, whichever site the version was stored in
    test "are read in as many queries for many rows as for few", c do
      [first, second] = c.document.items
      few = queries(fn -> EntryDocument.with_references(c.document) end)
      items = for n <- 1..40, do: %{Enum.at([first, second], rem(n, 2)) | id: n}
      [story | rest] = c.document.entry_blocks
      stories = for n <- 1..40, do: put_in(story.block.uid, "story-#{n}")

      assert queries(fn -> EntryDocument.with_references(%{c.document | items: items}) end) == few
      assert queries(fn -> EntryDocument.with_references(%{c.document | entry_blocks: stories ++ rest}) end) == few
    end

    test "are only those the viewer may read, with groups", c do
      alias Brando.Authorization.{Boundary, Catalog, Groups, Scope}

      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Brando.Authorization.Migration.run()
      owner = Scope.standalone(c.user)

      [viewer, librarian] =
        for schemas <- [[Article], [Article, Image]] do
          user = Brando.Factory.insert(:random_user, role: :user)
          keys = ["brando.admin.access" | Enum.map(schemas, &Catalog.get(:read, &1).key)]
          {:ok, group} = Groups.create(owner, %{name: "Reads #{length(schemas)}"}, keys)
          {:ok, :ok} = Groups.add_member(owner, group.id, user.id)
          user
        end

      as = fn user -> Boundary.with_scope(Scope.standalone(user), fn -> EntryDocument.with_references(c.document) end) end
      assert %{cover: nil, cover_id: id, items: [%{cover: nil}, _]} = as.(viewer)
      assert id == Stored.image_id(0)
      assert %{cover: %{path: "harbour.jpg"}} = as.(librarian)
      assert %{cover: %{path: "harbour.jpg"}} = EntryDocument.with_references(c.document)
    end
  end

  # A video is loaded with its thumbnail and its file, and a list of other entries
  # with what their addresses need: each is a record of its own to read
  describe "the records a record of the entry refers to" do
    alias Brando.Authorization.{Boundary, Groups, Scope}
    alias Brando.Files.File
    alias Brando.Videos.Video

    setup do
      user = Stored.insert!()
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Brando.Authorization.Migration.run()

      file = Repo.insert!(%File{filename: "waves.mp4", filesize: 1, config_target: "default"})
      video = Repo.insert!(%Video{type: :upload, title: "Waves", thumbnail_id: Stored.image_id(0), file_id: file.id})
      document = Stored.read("plain.etf") |> EntryDocument.decode() |> elem(1)
      story = [Access.key(:entry_blocks), Access.at(0), Access.key(:block)]
      refs = story ++ [Access.key(:refs)]
      as_video = &%{&1 | image_id: nil, video_id: video.id}

      # The picture is a video, and so is the second of the photos in the gallery
      document =
        document
        |> update_in(refs ++ [Access.filter(&(&1.name == "picture"))], as_video)
        |> update_in(
          refs ++
            [Access.filter(&(&1.name == "gallery")), Access.key(:gallery), Access.key(:gallery_objects), Access.at(1)],
          as_video
        )

      %{owner: Scope.standalone(user), document: document, video: video}
    end

    defp as(owner, schemas, fun) do
      user = Brando.Factory.insert(:random_user, role: :user)
      keys = ["brando.admin.access" | Enum.map(schemas, &Brando.Authorization.Catalog.get(:read, &1).key)]
      {:ok, group} = Groups.create(owner, %{name: "Reads #{System.unique_integer([:positive])}"}, keys)
      {:ok, :ok} = Groups.add_member(owner, group.id, user.id)
      Boundary.with_scope(Scope.standalone(user), fun)
    end

    for {readable, thumbnail?, file?} <- [{[], false, false}, {[Image], true, false}, {[File], false, true}] do
      test "are only those the viewer may read, who reads videos and #{inspect(readable)}", c do
        article = as(c.owner, [Article, Video | unquote(readable)], fn -> EntryDocument.with_references(c.document) end)
        [%{block: %{refs: refs}} | _] = article.entry_blocks
        %{video: video} = Enum.find(refs, &(&1.name == "picture"))
        %{gallery: %{gallery_objects: [first, second, _]}} = Enum.find(refs, &(&1.name == "gallery"))

        for video <- [video, second.video] do
          assert %{title: "Waves", thumbnail_id: thumbnail_id, file_id: file_id} = video
          assert {thumbnail_id, file_id} == {c.video.thumbnail_id, c.video.file_id}

          assert {video.thumbnail && video.thumbnail.path, video.file && video.file.filename} ==
                   {if(unquote(thumbnail?), do: "harbour.jpg"), if(unquote(file?), do: "waves.mp4")}
        end

        assert {first.image && first.image.path, first.image_id} ==
                 {if(unquote(thumbnail?), do: "harbour.jpg"), Stored.image_id(0)}
      end
    end

    test "are not the video's when the viewer may not read that", c do
      article = as(c.owner, [Article, Image], fn -> EntryDocument.with_references(c.document) end)
      [%{block: %{refs: refs}} | _] = article.entry_blocks
      assert %{video: nil, video_id: id} = Enum.find(refs, &(&1.name == "picture"))
      assert %{gallery: %{gallery_objects: [first, second, _]}} = Enum.find(refs, &(&1.name == "gallery"))
      assert %{image: %{path: "harbour.jpg"}, video: nil, video_id: ^id} = %{second | image: first.image}
      assert id == c.video.id
    end

    # A project in another language comes with its creator, whom its address names
    test "are only those the viewer may read in a list of other entries", c do
      alias Brando.BlueprintTest.Project

      [project, other] =
        for language <- [:no, :en],
            do: Repo.insert!(%Project{title: "Pier", slug: "pier", language: language, creator_id: c.owner.user_id})

      # The table of links has its keys to another project table
      now = NaiveDateTime.utc_now(:second)
      rows = for %{id: id} <- [project, other], do: %{id: id, inserted_at: now, updated_at: now}
      Repo.insert_all("projects_projects", rows)
      Repo.insert!(%Project.Alternate{entry_id: other.id, linked_entry_id: project.id})
      {:ok, document} = project |> EntryDocument.encode() |> EntryDocument.decode()
      load = fn -> EntryDocument.with_references(document) end

      assert %{alternate_entries: [%{language: :en, creator: %{name: "Stored"}}]} = load.()
      assert %{alternate_entries: [%{creator: nil, creator_id: id}]} = as(c.owner, [Article], load)
      assert id == c.owner.user_id
      assert %{alternate_entries: [%{creator: %{name: "Stored"}}]} = as(c.owner, [Brando.Users.User], load)
    end
  end

  describe "comparing documents from before and after a field" do
    setup do
      Stored.insert!()
      %{document: Stored.read("plain.etf") |> EntryDocument.decode() |> elem(1)}
    end

    test "leaves out what either lacks, in rows and blocks too", c do
      [%{block: story} = link | rest] = c.document.entry_blocks
      [item | _] = c.document.items
      older = %{Map.drop(c.document, [:subtitle, :quotes]) | items: [Map.delete(item, :link)]}
      older = %{older | entry_blocks: [%{link | block: Map.drop(story, [:anchor, :palette_id])} | rest]}

      newer =
        put_in(
          %{c.document | subtitle: "Ny", items: [%{item | link: "/ny"}]},
          [Access.key(:entry_blocks), Access.at(0), Access.key(:block), Access.key(:anchor)],
          "ny"
        )

      [one, other] = EntryDocument.comparable([older, newer])
      assert one == other
      assert %{title: "Kysten", year: 2026} = one
      for key <- [:subtitle, :quotes], do: refute(is_map_key(other, key))

      # What both hold still counts
      [one, other] = EntryDocument.comparable([older, %{newer | title: "Fjellet"}])
      assert EntryDocument.differing(one, other) == [:title]
    end

    # Of two refs with a gallery, the older version has one's loaded. Both have lost
    # an image since.
    test "leaves out a relation that wasn't loaded in one of them for that record alone", c do
      refs = [Access.key(:entry_blocks), Access.at(0), Access.key(:block), Access.key(:refs)]
      [loaded, unloaded] = for n <- [1, 2], do: refs ++ [Access.at(n)]
      %{gallery: gallery} = get_in(c.document, unloaded)
      document = update_in(c.document, loaded, &%{&1 | gallery: gallery})
      one_less = &update_in(&1.gallery.gallery_objects, fn [_ | objects] -> objects end)

      older = update_in(document, unloaded, &%{&1 | gallery: %Brando.Content.Ref{}.gallery})
      newer = document |> update_in(loaded, one_less) |> update_in(unloaded, one_less)

      for documents <- [[older, newer], [newer, older]] do
        [one, other] = EntryDocument.comparable(documents)
        refute is_map_key(get_in(one, unloaded), :gallery)
        assert get_in(one, unloaded) == get_in(other, unloaded)
        sizes = for document <- [one, other], do: length(get_in(document, loaded).gallery.gallery_objects)
        assert Enum.sort(sizes) == [2, 3]
      end
    end

    # A ref copied from its module, in the revision of the save that inserted it
    test "reads a relation that wasn't loaded as none where its key names none" do
      assert %{gallery: nil} = EntryDocument.own(%Brando.Content.Ref{name: "body"})
      assert %{gallery: nil} = EntryDocument.own(%Brando.Content.Var{key: "shots"})
      assert %{gallery: %Ecto.Association.NotLoaded{}} = EntryDocument.own(%Brando.Content.Ref{gallery_id: 1})
    end

    test "fills what one lacks from the entry, row by row, and else as a new record", c do
      [first, second] = c.document.items

      older = %{
        Map.drop(c.document, [:subtitle, :quotes])
        | items: [Map.delete(second, :link), Map.delete(%{first | uid: "other", id: 1}, :link)]
      }

      filled = EntryDocument.fill(older, c.document)
      assert %{subtitle: "Langs havet", quotes: [%{text: "Sitat"}], items: [%{link: "/1"}, %{link: nil}]} = filled
      assert %{subtitle: nil, quotes: [], items: [%{link: nil, label: "Nytt punkt"}, _]} = EntryDocument.fill(older)
    end
  end

  defp queries(fun) do
    counter = :counters.new(1, [])
    handler = make_ref()
    event = Repo.repo().config()[:telemetry_prefix] ++ [:query]
    test = self()
    count = fn _, _, _, _ -> if test in [self() | Process.get(:"$callers", [])], do: :counters.add(counter, 1, 1) end
    :ok = :telemetry.attach(handler, event, count, nil)

    try do
      fun.()
      :counters.get(counter, 1)
    after
      :telemetry.detach(handler)
    end
  end

  defmodule Heading do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field :id, :string
    end
  end

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    schema "rows" do
      field :sequence, :integer
      field :creator_id, :integer
      field :edited_at, :utc_datetime
      field :content_modified_at, :utc_datetime
      field :uid, :string
      field :sync_uid, :string
      field :rendered_note, :string
      field :settings, :map
      field :holder_id, :integer
      field :related_holder_id, :integer
      embeds_one :heading, Heading
      timestamps()
    end
  end

  defmodule Holder do
    @moduledoc false
    use Ecto.Schema

    schema "holders" do
      has_many :rows, Row, preload_order: [asc: :sequence]
      has_many :named, Row, preload_order: [asc: :uid]
      has_one :one, Row
    end
  end

  describe "what counts as a difference" do
    setup do
      row = %Row{id: 1, holder_id: 1, sequence: 0, settings: %{}, heading: %Heading{id: "coast"}}

      differing = fn name, changes ->
        [expected, held] = for row <- [struct(row, changes), row], do: if(name == :one, do: row, else: [row])
        EntryDocument.differing(struct(Holder, [{name, expected}]), struct(Holder, [{name, held}]))
      end

      %{differing: differing}
    end

    # Each has a name that is left out where it is no content
    test "misses nothing a row holds for its name", c do
      now = DateTime.utc_now(:second)

      for changes <- [
            [related_holder_id: 2],
            [heading: %Heading{id: "beach"}],
            [settings: %{"id" => 1}],
            [settings: %{"password" => "sesame"}],
            [settings: %{"updated_at" => "2026"}],
            [settings: %{"rendered_note" => "Sunny"}],
            [creator_id: 2],
            [edited_at: now],
            [content_modified_at: now],
            [uid: "a"],
            [sync_uid: "a"],
            [rendered_note: "Sunny"]
          ] do
        assert {changes, c.differing.(:rows, changes)} == {changes, [:rows]}
      end

      # A row's number says nothing in a list that is in its order
      assert c.differing.(:named, sequence: 1) == [:named]
      assert c.differing.(:one, sequence: 1) == [:one]
    end

    test "takes a row put back as a new one for the same", c do
      for changes <- [
            [id: 2],
            [holder_id: 2],
            [sequence: 7],
            [inserted_at: ~N[2026-01-01 00:00:00]],
            [updated_at: ~N[2026-01-01 00:00:00]]
          ] do
        assert {changes, c.differing.(:rows, changes)} == {changes, []}
      end
    end

    # A save stores rich text as browsers read it, and leaves comments out
    test "reads rich text as a save writes it, in rows too, and plain text as it is" do
      alias Brando.RichTextRows.{Entry, Item, Quote}

      [old, saved] = ["<p>Sea & sun<br/></p>", "<p>Sea &amp; sun<br></p>"]

      for {name, entry} <- [
            intro: &%Entry{intro: &1},
            quotes: &%Entry{quotes: [%Quote{text: &1}]},
            items: &%Entry{items: [%Item{text: &1}]}
          ] do
        assert {name, EntryDocument.differing(entry.(old), entry.(saved))} == {name, []}
        assert EntryDocument.differing(entry.(old), entry.(saved <> "<!-- note -->")) == [name]
      end

      assert EntryDocument.differing(%Entry{title: "Sea & sun"}, %Entry{title: "Sea &amp; sun"}) == [:title]

      [plain, escaped] = for text <- ["Sea & sun", "Sea &amp; sun"], do: %Entry{quotes: [%Quote{credit: text}]}
      assert EntryDocument.differing(plain, escaped) == [:quotes]
    end

    # What came out differently is named whether undo was to put it back or not
    test "covers what undo was not to change" do
      c = Brando.ProposalFixtures.multi_context(Brando.ProposalFixtures.context())
      before = Catalog.load!(Page, c.work.id, c.user)
      Repo.update!(Ecto.Changeset.change(c.work, title: "Undone", publish_at: ~U[2026-01-01 00:00:00Z]))
      undone = Repo.get!(Page, c.work.id)

      snapshot = %{__struct__: Page, title: "Undone"}
      assert EntryDocument.unexpected(undone, snapshot, before) == [:publish_at]
      assert Enum.sort(EntryDocument.unexpected(undone, %{snapshot | title: "Work"}, before)) == [:publish_at, :title]
    end
  end
end
