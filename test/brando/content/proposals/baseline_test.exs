defmodule Brando.Content.Proposals.BaselineTest do
  use Brando.ConnCase, async: true
  alias Brando.Content.Proposals.Baseline
  alias Brando.Content.Transfer
  alias Brando.Content.Transfer.Catalog
  alias Brando.Drafts.Params
  alias Brando.Pages.Page

  setup do
    c = Brando.ProposalFixtures.context()
    Brando.ProposalFixtures.multi_context(c)
  end

  test "a receipt's snapshot loads back into the entry it was taken from", c do
    entry = Catalog.load!(Page, c.work.id, c.user)
    loaded = Baseline.load(entry, Params.snapshot(entry))

    assert Transfer.entry_fingerprint(loaded) == Transfer.entry_fingerprint(entry)
    assert loaded.title == "Work"
    assert loaded.status == entry.status

    [_, multi] = loaded.entry_blocks
    assert Enum.map(multi.block.children, & &1.uid) == c.child_uids
    [alpha | _] = multi.block.children
    assert Enum.find(alpha.refs, &(&1.name == "clip")).video_id == c.video.id
    assert [%{key: "size", value: "100"}] = Enum.map(alpha.vars, &Map.take(&1, [:key, :value]))
  end

  test "link variables name their entries again", c do
    entry = Catalog.load!(Page, c.work.id, c.user)
    [_, multi] = entry.entry_blocks
    [alpha | _] = multi.block.children
    {:ok, identifier} = Brando.Content.create_identifier(Page, c.identity)

    snapshot =
      update_in(
        Params.snapshot(entry),
        ["entry_blocks", Access.at(1), "block", "children", Access.at(0), "vars"],
        &(&1 ++ [%{"type" => "link", "key" => "case", "label" => %{"en" => "Case"}, "identifier_id" => identifier.id}])
      )

    loaded = Baseline.load(entry, snapshot)
    [_, multi] = loaded.entry_blocks
    [loaded_alpha | _] = multi.block.children
    assert loaded_alpha.uid == alpha.uid
    assert %{identifier: %{title: "Identity"}} = Enum.find(loaded_alpha.vars, &(&1.key == "case"))
  end

  test "without a snapshot, or with one that does not load, the saved entry is used", c do
    entry = Catalog.load!(Page, c.work.id, c.user)
    assert Baseline.load(entry, nil) == entry

    assert ExUnit.CaptureLog.capture_log(fn ->
             assert Baseline.load(entry, %{"status" => %{"no" => "status"}}) == entry
           end) =~ "could not be loaded"
  end

  test "what undo needs holds no redacted field, and refuses a proposal that changed one", c do
    alias Brando.Content.Proposals.{Receipt, SetFields}
    alias Brando.SelectCreateTest.Category

    category = Repo.insert!(%Category{title: "Harbour", note: "for superusers"})
    documents = %{"category" => Baseline.document(category)}
    saved = Repo.update!(Ecto.Changeset.change(category, title: "Beach"))
    receipt = %Receipt{id: Ecto.UUID.generate(), before: %{}, after: %{}}
    undo = documents |> Baseline.encode(%{"category" => saved}) |> :erlang.binary_to_term()

    refute inspect(undo, limit: :infinity, printable_limit: :infinity) =~ "for superusers"
    refute undo.documents["category"].document |> :erlang.binary_to_term() |> Map.has_key?(:note)

    title = %SetFields{target: {Category, category.id}, fields: %{"title" => "Beach"}}
    assert {:ok, source} = Baseline.source(undo, receipt, "category", saved, [title])
    assert %{title: "Harbour"} = source
    refute Map.has_key?(source, :note)

    # What it does not hold keeps what the entry has. The schema has no revisions
    Repo.update!(Ecto.Changeset.change(saved, note: "changed since"))
    assert {:ok, _} = Brando.Revisions.set_entry_to_snapshot(Category, category.id, source, c.user)
    assert %{title: "Harbour", note: "changed since"} = Repo.get!(Category, category.id)
    refute Repo.get_by(Brando.Revisions.Revision, entry_type: to_string(Category), entry_id: category.id)

    note = %SetFields{target: {Category, category.id}, fields: %{"note" => "changed"}}
    assert Baseline.source(undo, receipt, "category", saved, [title, note]) == :error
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

  describe "the comparison undo goes by" do
    setup do
      row = %Row{id: 1, holder_id: 1, sequence: 0, settings: %{}, heading: %Heading{id: "coast"}}

      differing = fn name, changes ->
        [expected, held] = for row <- [struct(row, changes), row], do: if(name == :one, do: row, else: [row])
        Baseline.differing(struct(Holder, [{name, expected}]), struct(Holder, [{name, held}]))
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
        assert {name, Baseline.differing(entry.(old), entry.(saved))} == {name, []}
        assert Baseline.differing(entry.(old), entry.(saved <> "<!-- note -->")) == [name]
      end

      assert Baseline.differing(%Entry{title: "Sea & sun"}, %Entry{title: "Sea &amp; sun"}) == [:title]

      [plain, escaped] = for text <- ["Sea & sun", "Sea &amp; sun"], do: %Entry{quotes: [%Quote{credit: text}]}
      assert Baseline.differing(plain, escaped) == [:quotes]
    end

    # What came out differently is named whether undo was to put it back or not
    test "covers what undo was not to change", %{user: user, work: work} do
      before = Catalog.load!(Page, work.id, user)
      Repo.update!(Ecto.Changeset.change(work, title: "Undone", publish_at: ~U[2026-01-01 00:00:00Z]))
      undone = Repo.get!(Page, work.id)

      snapshot = %{__struct__: Page, title: "Undone"}
      assert Baseline.unexpected(undone, snapshot, before) == [:publish_at]
      assert Enum.sort(Baseline.unexpected(undone, %{snapshot | title: "Work"}, before)) == [:publish_at, :title]
    end
  end

  defmodule Relation do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "BaselineTest",
      schema: "Relation",
      singular: "relation",
      plural: "relations",
      gettext_module: Brando.Gettext

    table "undo_relations"
    identifier false
    persist_identifier false

    attributes do
      attribute :sequence, :integer
    end

    relations do
      relation :project, :belongs_to, module: Brando.Content.Proposals.BaselineTest.Project
      relation :related_project, :belongs_to, module: Brando.Content.Proposals.BaselineTest.Project
    end
  end

  defmodule Project do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "BaselineTest",
      schema: "Project",
      singular: "project",
      plural: "projects",
      gettext_module: Brando.Gettext

    table "undo_projects"
    identifier false
    persist_identifier false

    attributes do
      attribute :title, :string
    end

    relations do
      relation :related_projects, :has_many,
        module: Relation,
        foreign_key: :project_id,
        on_replace: :delete,
        preload_order: [asc: :sequence],
        cast: true
    end
  end

  test "a list of entries of its own type is put back, changed or in another order", c do
    alias Brando.Content.Proposals.Receipt

    Repo.query!("CREATE TABLE undo_projects (id bigserial PRIMARY KEY, title text)")

    Repo.query!("""
    CREATE TABLE undo_relations (id bigserial PRIMARY KEY, sequence integer,
      project_id bigint REFERENCES undo_projects, related_project_id bigint REFERENCES undo_projects)
    """)

    [project, a, b, d, e] = for title <- ~w(Own A B C D), do: Repo.insert!(%Project{title: title})
    load = fn -> Repo.preload(Repo.get!(Project, project.id), :related_projects) end
    related = fn -> Enum.map(load.().related_projects, & &1.related_project_id) end

    relate = fn projects ->
      Repo.delete_all(Relation)

      for {to, n} <- Enum.with_index(projects),
          do: Repo.insert!(%Relation{project_id: project.id, related_project_id: to.id, sequence: n})
    end

    for changed <- [[d, e], [b, a], [a], []] do
      relate.([a, b])
      documents = %{"project" => Baseline.document(load.())}
      relate.(changed)

      undo = documents |> Baseline.encode(%{"project" => load.()}) |> :erlang.binary_to_term()
      receipt = %Receipt{before: %{}, after: %{"project" => %{"fingerprint" => Transfer.entry_fingerprint(load.())}}}
      assert Baseline.unchanged?(undo, receipt, "project", load.())
      assert {:ok, source} = Baseline.source(undo, receipt, "project", load.(), [])

      # The projects have no context to render them
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Brando.Revisions.set_entry_to_snapshot(Project, project.id, source, c.user)
      end)

      assert related.() == [a.id, b.id]
    end
  end

  defmodule Office do
    @moduledoc false
    use Ecto.Schema

    schema "undo_offices" do
      field :city, :string
      field :client_id, :integer
    end
  end

  defmodule Client do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "BaselineTest",
      schema: "Client",
      singular: "client",
      plural: "clients",
      gettext_module: Brando.Gettext

    table "undo_clients"
    identifier false
    persist_identifier false

    attributes do
      attribute :name, :string
    end

    relations do
      relation :studio, :belongs_to, module: Brando.Content.Proposals.BaselineTest.Studio
      # Not cast: a save of the studio does not write them
      relation :offices, :has_many, module: Office
    end
  end

  defmodule Studio do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "BaselineTest",
      schema: "Studio",
      singular: "studio",
      plural: "studios",
      gettext_module: Brando.Gettext

    table "undo_studios"
    identifier false
    persist_identifier false

    attributes do
      attribute :title, :string
      # Named as what a block field is rendered to, and no such thing
      attribute :rendered_note, :string
    end

    relations do
      relation :clients, :has_many, module: Client, on_replace: :delete, cast: true
    end
  end

  describe "a studio" do
    alias Brando.Content.Proposals.{Receipt, SetFields}

    setup do
      Repo.query!("CREATE TABLE undo_studios (id bigserial PRIMARY KEY, title text, rendered_note text)")
      Repo.query!("CREATE TABLE undo_clients (id bigserial PRIMARY KEY, name text, studio_id bigint)")
      Repo.query!("CREATE TABLE undo_offices (id bigserial PRIMARY KEY, city text, client_id bigint)")
      :ok
    end

    # The studio with `changes`, and what a proposal that made them put away
    defp changed_studio(studio, changes) do
      documents = %{"studio" => Baseline.document(Repo.get!(Studio, studio.id))}
      studio = studio |> Ecto.Changeset.change(changes) |> Repo.update!()
      undo = documents |> Baseline.encode(%{"studio" => studio}) |> :erlang.binary_to_term()
      fields = Map.new(changes, fn {name, value} -> {to_string(name), value} end)
      {Repo.get!(Studio, studio.id), undo, [%SetFields{target: {Studio, studio.id}, fields: fields}]}
    end

    # The studios have no context to render them
    defp put_back(%{id: id}, source, user) do
      Oban.Testing.with_testing_mode(:manual, fn ->
        with {:ok, _} <- Brando.Revisions.set_entry_to_snapshot(Studio, id, source, user), do: Repo.get!(Studio, id)
      end)
    end

    test "gets its title back beside a client with a list that is not cast", c do
      for cities <- [[], ["Bergen", "Oslo"]] do
        studio = Repo.insert!(%Studio{title: "Before", clients: [%Client{name: "Harbour"}]})
        [client] = studio.clients
        for city <- cities, do: Repo.insert!(%Office{city: city, client_id: client.id})

        {renamed, undo, operations} = changed_studio(studio, title: "Renamed")
        assert {:ok, source} = Baseline.source(undo, %Receipt{before: %{}, after: %{}}, "studio", renamed, operations)
        assert %{title: "Before"} = studio = put_back(studio, source, c.user)
        assert %{clients: [%{id: id, offices: offices}]} = Repo.preload(studio, clients: :offices)
        assert {id, offices |> Enum.map(& &1.city) |> Enum.sort()} == {client.id, cities}
      end
    end

    test "gets a field of its own back whose name is that of a rendered one", c do
      studio = Repo.insert!(%Studio{title: "Before", rendered_note: "Sunny"})
      {changed, undo, operations} = changed_studio(studio, title: "Renamed", rendered_note: "Rainy")
      assert {:ok, source} = Baseline.source(undo, %Receipt{before: %{}, after: %{}}, "studio", changed, operations)
      assert %{title: "Before", rendered_note: "Sunny"} = put_back(studio, source, c.user)
    end

    # The receipt's fingerprint does not cover the field
    test "keeps that field when an older receipt has only a revision older than it", c do
      studio = Repo.insert!(%Studio{title: "Before", rendered_note: "Old"})
      {:ok, %{revision: revision}} = Brando.Revisions.create_revision(studio, c.user)
      studio = Repo.update!(Ecto.Changeset.change(studio, rendered_note: "Sunny"))
      entry = Repo.get!(Studio, studio.id)

      before = %{
        "entry" => Params.snapshot(entry),
        "fingerprint" => Transfer.entry_fingerprint(entry),
        "revision" => revision
      }

      {renamed, _undo, operations} = changed_studio(studio, title: "Renamed")
      receipt = %Receipt{before: %{"studio" => before}, after: %{}}
      assert {:ok, source} = Baseline.source(%{documents: %{}, saved: %{}}, receipt, "studio", renamed, operations)
      assert %{title: "Before", rendered_note: "Sunny"} = put_back(studio, source, c.user)
    end
  end

  defmodule Tag do
    @moduledoc false
    use Ecto.Schema

    schema "tags" do
      field :name, :string
    end
  end

  defmodule Photo do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "BaselineTest",
      schema: "Photo",
      singular: "photo",
      plural: "photos",
      gettext_module: Brando.Gettext

    table "photos"
    identifier false
    persist_identifier false

    relations do
      relation :tags, :many_to_many, module: Tag, join_through: "photos_to_tags", on_replace: :delete, cast: true
    end
  end

  test "a record of a many-to-many renamed since is no change of the entry", c do
    alias Brando.Content.Proposals.Receipt

    Repo.query!("ALTER TABLE tags ADD COLUMN name text")
    [first, second] = for name <- ["Coast", "Harbour"], do: Repo.insert!(%Tag{name: name})
    photo = Repo.insert!(%Photo{tags: [second, first]})
    load = fn -> Repo.get!(Photo, photo.id) end
    documents = %{"photo" => Baseline.document(load.())}

    photo |> Ecto.Changeset.change() |> Ecto.Changeset.put_assoc(:tags, [second]) |> Repo.update!()
    undo = documents |> Baseline.encode(%{"photo" => load.()}) |> :erlang.binary_to_term()
    receipt = %Receipt{before: %{}, after: %{"photo" => %{"fingerprint" => Transfer.entry_fingerprint(load.())}}}

    Repo.update!(Ecto.Changeset.change(first, name: "Kysten"))
    Repo.update!(Ecto.Changeset.change(second, name: "Havna"))
    assert Baseline.unchanged?(undo, receipt, "photo", load.())
    assert {:ok, source} = Baseline.source(undo, receipt, "photo", load.(), [])

    # The photos have no context to render them
    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, _} = Brando.Revisions.set_entry_to_snapshot(Photo, photo.id, source, c.user)
    end)

    assert MapSet.new(Repo.preload(load.(), :tags).tags, & &1.name) == MapSet.new(["Kysten", "Havna"])
    # As the proposal left it, it had one of them
    refute Baseline.unchanged?(undo, receipt, "photo", load.())

    # A receipt from before it kept the entries holds the records themselves
    photo = Repo.preload(load.(), :tags)
    before = %{"entry" => Params.snapshot(photo), "fingerprint" => Transfer.entry_fingerprint(photo)}
    receipt = %Receipt{before: %{"photo" => before}, after: %{}}
    assert {:ok, source} = Baseline.source(%{documents: %{}, saved: %{}}, receipt, "photo", photo, [])
    refute Map.has_key?(source, :tags)
  end

  test "a snapshot gives back only what differs from the entry", c do
    alias Brando.Content.Proposals.{Receipt, SetFields}

    # The snapshot drops `updated_at` from the map
    Repo.update!(Ecto.Changeset.change(c.work, breadcrumbs: [%{"title" => "Work", "updated_at" => "2026"}]))
    entry = Catalog.load!(Page, c.work.id, c.user)
    before = %{"entry" => Params.snapshot(entry), "fingerprint" => Transfer.entry_fingerprint(entry), "revision" => nil}
    saved = %{entry | title: "Renamed"}

    title = %SetFields{target: {Page, entry.id}, fields: %{"title" => "Renamed"}}
    receipt = %Receipt{id: Ecto.UUID.generate(), before: %{"work" => before}, after: %{}}
    assert {:ok, source} = Baseline.source(%{documents: %{}, saved: %{}}, receipt, "work", saved, [title])
    assert source.title == "Work"
    refute Map.has_key?(source, :breadcrumbs)
    refute Map.has_key?(source, :entry_blocks)
  end

  test "a receipt does not show what it keeps for undo", c do
    receipt = %Brando.Content.Proposals.Receipt{undo: "kept for undo", actor_id: c.user.id}
    refute inspect(receipt) =~ "kept for undo"
  end
end
