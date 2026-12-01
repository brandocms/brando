defmodule Brando.Content.Identifier.DependentsTest do
  # An identifier that reads another entry through an association follows a
  # save of that entry: the cascade the save queues rebuilds it in a job
  # (`Brando.Worker.DependentIdentifiers`)
  use ExUnit.Case, async: true
  use Brando.ConnCase

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Brando.BlueprintTest.Project
  alias Brando.Content
  alias Brando.DependentIdentifiersTest, as: Dependents
  alias Brando.DependentIdentifiersTest.Chapter
  alias Brando.DependentIdentifiersTest.Note
  alias Brando.DependentIdentifiersTest.Ping
  alias Brando.DependentIdentifiersTest.Pong
  alias Brando.DependentIdentifiersTest.Section
  alias Brando.Factory
  alias Brando.NestedIdentifierTest, as: Music
  alias Brando.NestedIdentifierTest.Album
  alias Brando.NestedIdentifierTest.Artist
  alias Brando.NestedIdentifierTest.Bootleg
  alias Brando.NestedIdentifierTest.Track
  alias Brando.Pages.Page
  alias Brando.Worker.DependentIdentifiers
  alias Brando.Worker.EntryCascade

  setup do
    user = Factory.insert(:random_user)
    section = Brando.Repo.insert!(%Section{title: "Guides", slug: "guides"})
    {:ok, user: user, section: section}
  end

  defp chapter(section, attrs \\ []) do
    chapter = Brando.Repo.insert!(struct(%Chapter{title: "Setup", slug: "setup", parent_id: section.id}, attrs))
    {:ok, _identifier} = Content.create_identifier(Chapter, chapter)
    chapter
  end

  defp note(title, parent) do
    note = Brando.Repo.insert!(%Note{title: title, parent_id: parent && parent.id})
    {:ok, _identifier} = Content.create_identifier(Note, note)
    note
  end

  defp identifier(schema, entry) do
    {:ok, identifier} = Content.get_identifier(schema, entry)
    identifier
  end

  defp jobs(worker, schema),
    do: for(job <- all_enqueued(worker: worker), job.args["schema"] == to_string(schema), do: job)

  # The cascade the save queued, as it runs after the save has committed
  defp run_cascade(schema, entry) do
    for job <- jobs(EntryCascade, schema), job.args["entry_id"] == entry.id do
      :ok = perform_job(EntryCascade, job.args)
    end
  end

  defp rebuild(schema, entry) do
    run_cascade(schema, entry)
    for job <- jobs(DependentIdentifiers, schema), do: :ok = perform_job(DependentIdentifiers, job.args)
  end

  # The updates of identifiers `fun` sends from this process
  defp identifier_updates(fun) do
    test = self()
    counter = :counters.new(1, [])
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:brando_integration, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and meta[:source] == "content_identifiers" and String.starts_with?(meta[:query], "UPDATE"),
          do: :counters.add(counter, 1, 1)
      end,
      nil
    )

    try do
      fun.()
      :counters.get(counter, 1)
    after
      :telemetry.detach(id)
    end
  end

  # A page whose one module block links to `identifier`, rendered
  defp linking_page(user, identifier) do
    page = Factory.insert(:page, creator: user, uri: "linking-#{System.unique_integer([:positive])}")
    link_from(user, Page, page, identifier)
    page
  end

  # Gives `schema` entry `entry` one module block that links to
  # `identifier`, and renders it
  defp link_from(user, schema, entry, identifier) do
    {:ok, module} =
      Content.create_module(
        Factory.params_for(:module, %{
          code: ~S(<a class="card" href="{{ card | link_url }}">{{ card | link_text }}</a>),
          vars: [%{type: :link, key: "card", label: "Card", link_type: :identifier, creator_id: user.id}]
        }),
        :system
      )

    block =
      Brando.Repo.insert!(%Content.Block{
        type: :module,
        source: to_string(Module.concat(schema, Blocks)),
        module_id: module.id,
        uid: Brando.Utils.generate_uid(),
        creator_id: user.id,
        vars: [
          %Content.Var{
            type: :link,
            key: "card",
            label: "Card",
            link_type: :identifier,
            identifier_id: identifier.id,
            creator_id: user.id
          }
        ]
      })

    Brando.Repo.insert!(struct(Module.concat(schema, Blocks), entry_id: entry.id, block_id: block.id, sequence: 0))
    {:ok, _} = Content.Blocks.render_entry(schema, entry.id)
  end

  defp rendered(page), do: rendered(Page, page)
  defp rendered(schema, entry), do: Brando.Repo.get!(schema, entry.id).rendered_blocks

  describe "a saved entry that identifiers read" do
    test "gives them its new URL, and stored links to them follow", %{user: user, section: section} do
      chapter = chapter(section)
      assert identifier(Chapter, chapter).url == "/guides/setup"

      linked = ~s(<p><a href="/guides/setup" data-identifier-id="#{identifier(Chapter, chapter).id}">setup</a></p>)
      article = Brando.Repo.insert!(%Brando.SyncTest.Article{title: "Linking", slug: "linking", subtitle: linked})

      assert {:ok, _} = Dependents.update_dependent_section(section.id, %{slug: "manuals"}, user)

      assert identifier(Chapter, chapter).url == "/manuals/setup"
      assert Brando.Repo.get!(Brando.SyncTest.Article, article.id).subtitle =~ ~s(href="/manuals/setup")
    end

    test "two levels down: a renamed artist renames the tracks, and so does a saved album", %{user: user} do
      artist = Brando.Repo.insert!(%Artist{name: "The Band"})
      other_artist = Brando.Repo.insert!(%Artist{name: "The Other Band"})
      album = Brando.Repo.insert!(%Album{title: "First Album", artist_id: artist.id, creator_id: user.id})
      track = Brando.Repo.insert!(%Track{title: "Opener", album_id: album.id})
      bootleg = Brando.Repo.insert!(%Bootleg{title: "live", album_id: album.id})
      {:ok, _} = Content.create_identifier(Track, track)
      {:ok, _} = Content.create_identifier(Bootleg, bootleg)

      assert {:ok, _} = Music.update_artist(artist.id, %{name: "The Renamed Band"}, user)
      assert identifier(Track, track).title == "Opener (The Renamed Band)"
      assert identifier(Bootleg, bootleg).url == "/bootlegs/The Renamed Band/live"

      assert {:ok, _} = Music.update_album(album.id, %{artist_id: other_artist.id}, user)
      assert identifier(Track, track).title == "Opener (The Other Band)"
      assert identifier(Bootleg, bootleg).url == "/bootlegs/The Other Band/live"
    end

    test "renders what shows a changed one and indexes it again", %{user: user, section: section} do
      chapter = chapter(section)
      page = linking_page(user, identifier(Chapter, chapter))
      assert rendered(page) =~ "Setup (Guides)"

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Dependents.update_dependent_section(section.id, %{title: "Manuals"}, user)
        rebuild(Section, section)

        identifier_id = identifier(Chapter, chapter).id
        assert [cascade] = jobs(EntryCascade, Chapter)
        assert %{"entry_id" => _, "identifier_id" => ^identifier_id, "dependents" => false} = cascade.args
        assert cascade.args["entry_id"] == chapter.id
        assert [_index] = jobs(Brando.Worker.SearchIndexer, Chapter)

        Oban.drain_queue(queue: :default, with_recursion: true)
        Oban.drain_queue(queue: :search_index)
      end)

      assert rendered(page) =~ "Setup (Manuals)"

      document =
        Brando.Repo.one!(
          from d in Brando.Search.Document, where: d.schema == ^Chapter and d.entry_id == ^chapter.id, select: d.title
        )

      assert document == "Setup (Manuals)"
    end

    test "renders its own blocks that show it", %{user: user, section: section} do
      chapter = chapter(section)
      link_from(user, Chapter, chapter, identifier(Chapter, chapter))
      assert rendered(Chapter, chapter) =~ "Setup (Guides)"

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Dependents.update_dependent_section(section.id, %{title: "Manuals"}, user)
        rebuild(Section, section)
        Oban.drain_queue(queue: :default, with_recursion: true)
      end)

      assert rendered(Chapter, chapter) =~ "Setup (Manuals)"
    end

    test "with search off, queues no indexing", %{user: user, section: section} do
      put_test_env(Brando.Search, enabled: false)
      chapter = chapter(section)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Dependents.update_dependent_section(section.id, %{title: "Manuals"}, user)
        rebuild(Section, section)

        assert identifier(Chapter, chapter).title == "Setup (Manuals)"
        assert [] = jobs(Brando.Worker.SearchIndexer, Chapter)
      end)
    end

    test "changes nothing it would not change: no write and no cascade", %{user: user} do
      artist = Brando.Repo.insert!(%Artist{name: "The Band"})
      album = Brando.Repo.insert!(%Album{title: "First Album", artist_id: artist.id, creator_id: user.id})
      track = Brando.Repo.insert!(%Track{title: "Opener", album_id: album.id})
      {:ok, _} = Content.create_identifier(Track, track)
      before = identifier(Track, track)

      Oban.Testing.with_testing_mode(:manual, fn ->
        # A track reads its album's artist, not its title
        assert {:ok, _} = Music.update_album(album.id, %{title: "Renamed Album"}, user)
        run_cascade(Album, album)
        assert [job] = jobs(DependentIdentifiers, Album)

        assert identifier_updates(fn -> :ok = perform_job(DependentIdentifiers, job.args) end) == 0
        assert [] = jobs(EntryCascade, Track)
      end)

      assert identifier(Track, track) == before
    end

    test "changes nothing it would not change for one with a language", %{user: user} do
      # A project's URL reads its creator's slug, not the creator's name
      project = Brando.Repo.insert!(%Project{title: "live", slug: "live", language: :en, creator_id: user.id})
      {:ok, _} = Content.create_identifier(Project, project)
      before = identifier(Project, project)
      assert before.language == :en

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Brando.Users.update_user(user.id, %{name: "Renamed"}, user)
        run_cascade(Brando.Users.User, user)
        assert [job] = jobs(DependentIdentifiers, Brando.Users.User)

        assert identifier_updates(fn -> :ok = perform_job(DependentIdentifiers, job.args) end) == 0
        assert [] = jobs(EntryCascade, Project)
        assert [] = jobs(Brando.Worker.SearchIndexer, Project)
      end)

      assert identifier(Project, project) == before
    end

    test "creates no identifier for an entry without one", %{user: user, section: section} do
      chapter = chapter(section)
      unnamed = Brando.Repo.insert!(%Chapter{title: "Install", slug: "install", parent_id: section.id})

      assert {:ok, _} = Dependents.update_dependent_section(section.id, %{title: "Manuals"}, user)

      assert identifier(Chapter, chapter).title == "Setup (Manuals)"
      assert Content.get_identifier(Chapter, unnamed) == {:error, {:identifier, :not_found}}
    end

    test "leaves an entry in the trash as it is", %{user: user} do
      # A project's URL reads its creator
      [live, trashed] =
        for {slug, deleted_at} <- [{"live", nil}, {"trashed", DateTime.truncate(DateTime.utc_now(), :second)}] do
          project =
            Brando.Repo.insert!(%Project{
              title: slug,
              slug: slug,
              language: :en,
              creator_id: user.id,
              deleted_at: deleted_at
            })

          {:ok, identifier} = Content.create_identifier(Project, %{project | deleted_at: nil})
          Brando.Repo.update_all(from(i in Content.Identifier, where: i.id == ^identifier.id), set: [title: "Stale"])
          project
        end

      assert {:ok, _} = Brando.Users.update_user(user.id, %{name: "Renamed"}, user)

      assert identifier(Project, live).title == "live [#{live.id}]"
      assert identifier(Project, trashed).title == "Stale"
    end

    test "skips an entry whose identifier raises and rebuilds the rest", %{user: user} do
      parent = note("Parent", nil)
      # Named with its title trimmed, which it has none of
      broken = note("Broken", parent)
      Brando.Repo.update_all(from(n in Note, where: n.id == ^broken.id), set: [title: nil])
      child = note("Child", parent)

      log =
        capture_log(fn ->
          assert {:ok, _} = Dependents.update_dependent_note(parent.id, %{title: "Renamed"}, user)
        end)

      assert log =~ "##{broken.id}"
      assert identifier(Note, broken).title == "Broken (Parent)"
      assert identifier(Note, child).title == "Child (Renamed)"
    end

    test "rebuilds the rest when one's write fails in the database", %{user: user, section: section} do
      # Its URL outgrows the identifier's column
      broken = chapter(section, slug: "broken")
      Brando.Repo.update_all(from(c in Chapter, where: c.id == ^broken.id), set: [slug: String.duplicate("x", 300)])
      chapter = chapter(section, slug: "install")

      Oban.Testing.with_testing_mode(:manual, fn ->
        log =
          capture_log(fn ->
            assert {:ok, _} = Dependents.update_dependent_section(section.id, %{slug: "manuals"}, user)
            rebuild(Section, section)
          end)

        assert log =~ "##{broken.id}"
        assert identifier(Chapter, chapter).url == "/manuals/install"
        assert identifier(Chapter, broken).url == "/guides/broken"
        assert [cascade] = jobs(EntryCascade, Chapter)
        assert cascade.args["entry_id"] == chapter.id
        assert [index] = jobs(Brando.Worker.SearchIndexer, Chapter)
        assert index.args["entry_id"] == chapter.id
      end)
    end
  end

  describe "the rebuild job" do
    test "waits once per entry, however many saves queue it", %{user: user, section: section} do
      chapter(section)

      Oban.Testing.with_testing_mode(:manual, fn ->
        for title <- ["Manuals", "Handbooks"] do
          assert {:ok, _} = Dependents.update_dependent_section(section.id, %{title: title}, user)
          run_cascade(Section, section)
        end

        assert [job] = jobs(DependentIdentifiers, Section)
        assert job.args["entry_id"] == section.id
      end)
    end

    test "counts one waiting to retry as waiting", %{user: user, section: section} do
      chapter(section)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Dependents.update_dependent_section(section.id, %{title: "Manuals"}, user)
        run_cascade(Section, section)
        assert [job] = jobs(DependentIdentifiers, Section)
        Brando.Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "retryable"])

        assert {:ok, _} = Dependents.update_dependent_section(section.id, %{title: "Handbooks"}, user)
        run_cascade(Section, section)

        assert [%{state: "retryable"}] =
                 Brando.Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(DependentIdentifiers)))
      end)
    end

    test "is queued only for a schema an identifier reads", %{user: user, section: section} do
      chapter = chapter(section)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Dependents.update_dependent_chapter(chapter.id, %{title: "Install"}, user)
        run_cascade(Chapter, chapter)
        assert [] = all_enqueued(worker: DependentIdentifiers)

        assert {:ok, _} = Dependents.update_dependent_section(section.id, %{title: "Manuals"}, user)
        run_cascade(Section, section)
        assert [_job] = all_enqueued(worker: DependentIdentifiers)
      end)
    end

    test "ends after one pass for a Blueprint that reads its own schema", %{user: user} do
      parent = note("Parent", nil)
      child = note("Child", parent)
      grandchild = note("Grandchild", child)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Dependents.update_dependent_note(parent.id, %{title: "Renamed"}, user)
        Oban.drain_queue(queue: :default, with_recursion: true)
      end)

      assert identifier(Note, child).title == "Child (Renamed)"
      assert identifier(Note, grandchild).title == "Grandchild (Child)"
      assert ran(DependentIdentifiers) == 1
    end

    test "ends after one pass for two Blueprints that read each other", %{user: user} do
      ping = Brando.Repo.insert!(%Ping{title: "Ping"})
      pong = Brando.Repo.insert!(%Pong{title: "Pong", parent_id: ping.id})
      Brando.Repo.update_all(from(p in Ping, where: p.id == ^ping.id), set: [parent_id: pong.id])
      {:ok, _} = Content.create_identifier(Ping, Brando.Repo.get!(Ping, ping.id))
      {:ok, _} = Content.create_identifier(Pong, pong)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Dependents.update_dependent_ping(ping.id, %{title: "Renamed"}, user)
        Oban.drain_queue(queue: :default, with_recursion: true)
      end)

      assert identifier(Pong, pong).title == "Pong (Renamed)"
      assert ran(DependentIdentifiers) == 1
    end
  end

  defp ran(worker) do
    name = inspect(worker)
    Brando.Repo.aggregate(from(j in Oban.Job, where: j.worker == ^name and j.state == "completed"), :count)
  end
end
