defmodule Brando.TenantSchemaImportIntegrationTest do
  # pg_dump and psql connect on their own and cannot see a sandbox
  # transaction, so this file commits through its own repo and removes what
  # it made.
  # Not async: sets :media_path, :repo_module, :sites_path, :tenant_migrator for the node; creates
  # tenant schemas; writes the shared and tenant caches; changes the application environment; swaps
  # the Mix shell
  use ExUnit.Case, async: false

  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.Content.Block
  alias Brando.Content.Var
  alias Brando.Environments.SchemaCloner.Postgres, as: SchemaCloner
  alias Brando.Environments.StructureCloner.Postgres, as: StructureCloner
  alias Brando.Galleries.GalleryObject
  alias Brando.IntegrationRepo
  alias Brando.Revisions
  alias Brando.Sites.Lockdown
  alias Brando.StoredVersions, as: Stored
  alias Brando.Tenant.Migration
  alias Brando.Tenant.Registry
  alias Brando.Tenant.SchemaImport
  alias Brando.Tenant.Setup
  alias Ecto.Adapters.SQL

  defmodule Repo do
    use Ecto.Repo,
      otp_app: :brando,
      adapter: Ecto.Adapters.Postgres
  end

  defmodule Migrator do
    @behaviour Brando.Environments.Migrator

    # Staging is created after the data copy: what a worker would see then
    @impl true
    def migrate(site, environment) do
      status = Registry.get_site(site.id).status
      visible = Brando.Tenant.Job.each_active_environment(:all, &Brando.Tenant.current_prefix/0)
      send(self(), {:migrated, environment.key, status, Enum.any?(visible, &String.contains?(&1, site.key))})
      {:ok, []}
    end
  end

  # An application's entry whose `author_id` points at its own table, not at users
  defmodule Article do
    use Ecto.Schema

    schema "import_articles" do
      field :title, :string
      field :author_id, :integer
      field :creator_id, :integer
      many_to_many :readers, Brando.Users.User, join_through: "import_article_readers"
    end
  end

  # A move commits at once, and the answer to its commit can be lost: the
  # content is in the schema, and the migrator returns an error
  defmodule ArrivedThenFailedMigrator do
    @behaviour Brando.Tenant.PublicDataMigrator

    @impl true
    def migrate(_source_prefix, target_prefix) do
      SQL.query!(
        Repo,
        ~s|INSERT INTO "#{target_prefix}".pages (language, inserted_at, updated_at) VALUES ('en', now(), now())|
      )

      {:error, :connection_lost}
    end

    @impl true
    def relocates?, do: true
  end

  defmodule FailedRelocationMigrator do
    @behaviour Brando.Tenant.PublicDataMigrator

    @impl true
    def migrate(_source_prefix, _target_prefix), do: {:error, :move_failed}

    @impl true
    def relocates?, do: true
  end

  setup_all do
    IntegrationRepo.start(Repo)
  end

  setup do
    unique = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "brando-schema-import-#{unique}")
    source = "import_acme#{unique}"
    site_key = "acme#{unique}"

    put_test_env(:repo_module, Repo)
    put_test_env(:tenancy_mode, :multi)
    put_test_env(:tenant_migrator, Migrator)
    put_test_env(:media_path, Path.join(root, "media"))
    put_test_env(:sites_path, Path.join(root, "sites"))
    Brando.Tenant.Cache.clear()

    on_exit(fn ->
      File.rm_rf(root)
      Brando.Tenant.put_prefix(nil)
      Brando.Tenant.Cache.clear()
    end)

    creator = insert_user!("creator-#{unique}@example.com", "superuser")
    local = insert_user!("editor-#{unique}@example.com", "editor")

    on_exit(fn ->
      with_repo(fn ->
        remove_site(site_key)
        query!(~s|DROP SCHEMA IF EXISTS "#{source}" CASCADE|)
        query!("DELETE FROM public.users WHERE id = ANY($1)", [[creator.id, local.id]])
      end)
    end)

    source_media = Path.join(root, "acme-media")
    File.mkdir_p!(Path.join(source_media, "images/site"))
    File.write!(Path.join(source_media, "images/site/logo.png"), "logo bytes")
    File.write!(Path.join(source_media, "robots.txt"), "user-agent: *")

    build_source!(source, unique)

    %{
      creator: creator,
      local: local,
      source: source,
      site_key: site_key,
      source_media: source_media,
      unique: unique
    }
  end

  describe "a successful import" do
    test "copies the content with its users remapped and leaves the source as it was", context do
      before_schema = source_snapshot(context.source)
      before_media = media_snapshot(context.source_media)

      assert {:ok, mapping} = SchemaImport.user_mapping(context.source, context.creator)

      assert [
               %{source_id: 1, target_id: local_id, matched: true},
               %{source_id: 2, target_id: creator_id, matched: false}
             ] = mapping

      assert local_id == context.local.id
      assert creator_id == context.creator.id

      assert {:ok, site, report} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      production = "tenant_#{site.key}_production"
      staging = "tenant_#{site.key}_staging"

      # Never active, nor listed by a sweep, until the copy is remapped,
      # neutralised and complete: not even while Production is provisioned
      assert_received {:migrated, "production", :suspended, false}
      assert_received {:migrated, "staging", :suspended, false}
      assert site.status == :active
      assert Registry.get_site(site.id).status == :active

      # Users: the match by email, the rest the creator
      assert %{rows: [[^local_id, ^creator_id], [^creator_id, ^local_id]]} =
               query!(~s|SELECT creator_id, updated_by_id FROM "#{production}".pages WHERE id IN (10, 11) ORDER BY id|)

      # A personal listing view of a user who is not here is gone, with that
      # user's default; a shared one goes to the creator and keeps the
      # defaults that point at it, renamed when the creator has one of that name
      assert %{rows: [["mine", ^local_id, false], ["team", ^creator_id, true], ["team (4)", ^creator_id, true]]} =
               query!(~s|SELECT name, creator_id, shared FROM "#{production}".listing_views ORDER BY id|)

      assert %{rows: [[^local_id, 3]]} =
               query!(~s|SELECT user_id, view_id FROM "#{production}".listing_view_defaults|)

      # Mentions name the users here; one of a user with no match is plain text
      assert %{rows: [[body]]} = query!(~s|SELECT body FROM "#{production}".entry_notes|)
      assert body == "Ask <@#{local_id}> and @Gone Person, not @?"
      assert %{rows: [[^local_id]]} = query!(~s|SELECT user_id FROM "#{production}".note_mentions|)
      assert %{rows: [[^creator_id]]} = query!(~s|SELECT actor_id FROM "#{production}".content_markdown_events|)
      assert %{rows: [[[^local_id]]]} = query!(~s|SELECT recipient_ids FROM "#{production}".notification_routes|)

      assert %{
               rows: [
                 [^creator_id, %{"content_blocks" => [%{"creator_id" => ^local_id, "updated_by_id" => ^creator_id}]}]
               ]
             } =
               query!(~s|SELECT removed_by_id, data FROM "#{production}".content_block_archive|)

      # The revision restores no source user id
      %{rows: [[encoded]]} = query!(~s|SELECT encoded_entry FROM "#{production}".revisions|)
      snapshot = Brando.Utils.binary_to_term(encoded)
      assert snapshot.creator_id == creator_id
      assert snapshot.updated_by_id == local_id

      # Breadcrumbs carry the identity's name in both environments
      for prefix <- [production, staging] do
        %{rows: [[breadcrumbs]]} =
          query!(~s|SELECT breadcrumbs FROM "#{prefix}".pages WHERE id = 11|)

        assert [%{"title" => "Acme Identity", "uri" => "/"} | _] = breadcrumbs
      end

      # Sequences continue after the copied ids
      %{rows: [[next_id]]} =
        query!(
          ~s|INSERT INTO "#{production}".pages (language, inserted_at, updated_at) VALUES ('en', now(), now()) RETURNING id|
        )

      assert next_id > 11

      # What could act on the outside world is inert
      assert %{rows: [[false, "manual"]]} = query!(~s|SELECT active, paused_reason FROM "#{production}".webhooks|)

      assert %{rows: [[false, "manual"]]} =
               query!(~s|SELECT active, paused_reason FROM "#{production}".notification_routes|)

      assert %{rows: [[false]]} = query!(~s|SELECT enabled FROM "#{production}".content_markdown_sources|)
      assert %{rows: [[%{"imported" => true}]]} = query!(~s|SELECT meta FROM "#{production}".videos|)

      assert %{key: :webhooks_paused, count: 1, action: :neutralised} in report
      assert %{key: :scheduled_revisions, count: 1, action: :check} in report
      assert %{key: :scheduled_dates, count: 1, action: :check} in report

      # Users stay this installation's
      assert %{rows: [[false]]} =
               query!("SELECT EXISTS (SELECT 1 FROM pg_tables WHERE schemaname = $1 AND tablename = 'users')", [
                 production
               ])

      assert File.read!(Path.join([Brando.config(:media_path), site.key, "images/site/logo.png"])) == "logo bytes"

      assert source_snapshot(context.source) == before_schema
      assert media_snapshot(context.source_media) == before_media
    end

    test "remaps users whose source ids are the ids of other users here", context do
      %{creator: creator, local: local, source: source} = context

      # The source's ids of the two users are each other's ids here; source
      # user 1 takes another email, so that each user here has one match
      query!(~s|UPDATE "#{source}".users SET email = 'other@elsewhere.example' WHERE id = 1|)

      query!(~s|INSERT INTO "#{source}".users (id, email) VALUES ($1, $2), ($3, $4)|, [
        local.id,
        creator.email,
        creator.id,
        local.email
      ])

      query!(
        """
        INSERT INTO "#{source}".listing_views (id, name, schema, listing, creator_id, inserted_at, updated_at)
        VALUES (10, 'swap', 'pages', 'default', $1, now(), now()), (11, 'swap', 'pages', 'default', $2, now(), now())
        """,
        [local.id, creator.id]
      )

      query!(
        """
        INSERT INTO "#{source}".listing_view_defaults (user_id, view_id, schema, listing, inserted_at, updated_at)
        VALUES ($1, 10, 'pages', 'swap', now(), now()), ($2, 11, 'pages', 'swap', now(), now())
        """,
        [local.id, creator.id]
      )

      query!("""
      INSERT INTO "#{source}".entry_notes (id, entry_type, entry_id, body, inserted_at, updated_at)
      VALUES (2, 'Elixir.Brando.Pages.Page', 11, 'Both', now(), now())
      """)

      query!(
        ~s|INSERT INTO "#{source}".note_mentions (note_id, user_id, inserted_at) VALUES (2, $1, now()), (2, $2, now())|,
        [local.id, creator.id]
      )

      before_schema = source_snapshot(source)

      assert {:ok, site, _report} =
               Migration.import_schema(site_attrs(context.site_key), creator,
                 source_schema: source,
                 source_media: context.source_media
               )

      production = "tenant_#{site.key}_production"

      assert %{rows: [[10, creator_id], [11, local_id]]} =
               query!(~s|SELECT id, creator_id FROM "#{production}".listing_views WHERE name = 'swap' ORDER BY id|)

      assert {creator_id, local_id} == {creator.id, local.id}

      assert %{rows: [[^creator_id, 10], [^local_id, 11]]} =
               query!(
                 ~s|SELECT user_id, view_id FROM "#{production}".listing_view_defaults WHERE listing = 'swap' ORDER BY view_id|
               )

      assert source_snapshot(source) == before_schema
    end

    test "remaps the user fields of a snapshot by its entry type's own references to users", context do
      # A killed run leaves the table: the partitions' reset empties tables, it does not drop them
      query!("DROP TABLE IF EXISTS public.import_articles")

      query!("""
      CREATE TABLE public.import_articles (
        id bigserial PRIMARY KEY, title text, author_id bigint, creator_id bigint REFERENCES public.users (id)
      )
      """)

      on_exit(fn -> with_repo(fn -> query!("DROP TABLE IF EXISTS public.import_articles") end) end)

      query!(
        ~s|CREATE TABLE "#{context.source}".import_articles (id bigserial PRIMARY KEY, title text, author_id bigint, creator_id bigint)|
      )

      query!(~s|INSERT INTO "#{context.source}".import_articles (id, title, author_id, creator_id) VALUES (1, 'A', 1, 1)|)

      # A list of users is in a term as the records, and in a document as their ids
      article = %Article{id: 1, title: "A", author_id: 1, creator_id: 1}
      readers = for id <- [1, 2, 3], do: %Brando.Users.User{id: id, email: "reader-#{id}@elsewhere.example"}
      # A term, a document, one of a newer release, and one with a name no release here has
      named = %{article | readers: Enum.map(readers, &%{id: &1.id})}
      document = Brando.Tenant.with_public(fn -> Brando.EntryDocument.encode(named) end)
      <<"brando:entry", 1, rest::binary>> = document
      newer = <<"brando:entry", 2, rest::binary>>
      unknown = <<131, 119, 20, "gone_from_every_site">>
      stored = [Brando.Utils.term_to_binary(%{article | readers: readers}), document, newer, unknown]

      for {bytes, n} <- Enum.with_index(stored, 1) do
        query!(
          """
          INSERT INTO "#{context.source}".revisions (entry_type, entry_id, revision, encoded_entry, metadata, creator_id, inserted_at, updated_at)
          VALUES ($1, 1, $2, $3, '{}', 1, now(), now())
          """,
          [to_string(Article), n, bytes]
        )
      end

      assert {:ok, site, report} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      production = "tenant_#{site.key}_production"

      %{rows: rows} =
        query!(~s|SELECT encoded_entry FROM "#{production}".revisions WHERE entry_type = $1 ORDER BY revision|, [
          to_string(Article)
        ])

      # Each in the format it was written in. What cannot be read here is not left as
      # it was: a later release would read it with the source's users in it.
      assert [[<<131, _::binary>> = term], [<<"brando:entry", 1, _::binary>> = document], [later], [gone]] = rows
      refute later == newer or gone == unknown
      for bytes <- [later, gone], do: assert(Brando.EntryDocument.read(bytes) == {:error, :foreign})

      for bytes <- [term, document] do
        assert {:ok, %Article{author_id: 1} = article} = Brando.EntryDocument.decode(bytes, Article, 1)
        assert article.creator_id == context.local.id
        assert Enum.map(article.readers, & &1.id) == [context.local.id, context.creator.id]
        refute inspect(article) =~ "elsewhere.example"
      end

      assert %{count: 2} = Enum.find(report, &(&1.key == :undecoded_snapshots))
      assert_raise ArgumentError, fn -> String.to_existing_atom("gone_from_every" <> "_site") end
    end

    # What the import could not go through still names the source's users: were it
    # taken for a version stored here, restoring it would write one of them, and
    # reading it would create a name for every one it holds
    test "leaves no version it could not remap to be opened, compared, restored or audited", context do
      alias Brando.SyncTest.Article
      alias BrandoAdmin.Components.Activity.Comparison

      name = "gone_from_the_source_#{context.unique}"
      known = "a" <> String.slice(name, 1..-1//1)
      stored = Map.put(:erlang.binary_to_term(Stored.read("plain.etf")), String.to_atom(known), "Coast")
      lacking = stored |> :erlang.term_to_binary() |> String.replace(known, name)

      query!(~s|UPDATE "#{context.source}".users SET id = $1 WHERE id = 1|, [stored.creator_id])

      query!(
        """
        INSERT INTO "#{context.source}".synctest_articles (id, title, slug, language, status, creator_id, inserted_at, updated_at)
        VALUES ($1, 'Now', 'now', 'en', 0, $2, now(), now())
        """,
        [stored.id, stored.creator_id]
      )

      # A value can be of a type from any library. Its names are known here once its
      # modules are loaded, which nothing has done to this one.
      library = Mix.Tasks.Ecto.Dump
      :code.delete(library)
      :code.purge(library)

      for {bytes, n} <- Enum.with_index([Stored.read("plain.etf"), lacking]) do
        query!(
          """
          INSERT INTO "#{context.source}".revisions (entry_type, entry_id, revision, encoded_entry, metadata, inserted_at, updated_at)
          VALUES ($1, $2, $3, $4, '{}', now(), now())
          """,
          [to_string(Article), stored.id, n, bytes]
        )
      end

      assert {:ok, site, report} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      assert %{count: 1} = Enum.find(report, &(&1.key == :undecoded_snapshots))

      assert :code.is_loaded(library)

      Brando.Tenant.with_prefix("tenant_#{site.key}_production", fn ->
        assert Revisions.get_revision(Article, stored.id, 1) == {:error, {:revision, :foreign}}
        assert Comparison.build(Article, stored.id, 0, 1, context.creator) == {:error, :foreign}
        assert Revisions.unreadable_message(:foreign) =~ "another installation"

        assert Revisions.set_entry_to_revision(Article, stored.id, 1, context.creator) ==
                 {:error, {:revision, :foreign}}

        # It can hold nothing up either
        assert %{checked: %{undecodable_revisions: 0}} = Brando.Content.BlockAudit.scan()
        assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
        assert %{title: "Now"} = Brando.Repo.get!(Article, stored.id)

        # The one it could remap names no user of the source, at any depth
        assert {:ok, {_, {0, article}}} = Revisions.get_revision(Article, stored.id, 0)

        %{rows: [[bytes]]} =
          query!(
            ~s|SELECT encoded_entry FROM "tenant_#{site.key}_production".revisions WHERE entry_id = $1 AND revision = 0|,
            [stored.id]
          )

        {:ok, 0, term} = Brando.EntryDocument.read(bytes)

        for version <- [article, term] do
          users = users(version)
          for {_schema, id} <- users, do: assert(id == context.local.id)
          named = Enum.map(users, &elem(&1, 0))
          for schema <- [Article, Block, Var, GalleryObject], do: assert(schema in named)
        end
      end)
    end

    test "remaps every snapshot when there are more than one batch of them", context do
      snapshot = Brando.Utils.term_to_binary(%Brando.Pages.Page{id: 10, title: "Home", creator_id: 1})

      query!(
        """
        INSERT INTO "#{context.source}".revisions (entry_type, entry_id, revision, encoded_entry, metadata, creator_id, inserted_at, updated_at)
        SELECT 'Elixir.Brando.Pages.Page', 10, n, $1, '{}', 1, now(), now() FROM generate_series(1, 1201) AS n
        """,
        [snapshot]
      )

      assert {:ok, site, _report} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      %{rows: rows} =
        query!(~s|SELECT encoded_entry FROM "tenant_#{site.key}_production".revisions WHERE entry_id = 10|)

      assert length(rows) == 1201
      local_id = context.local.id
      assert Enum.all?(rows, fn [encoded] -> match?(%{creator_id: ^local_id}, Brando.Utils.binary_to_term(encoded)) end)
    end

    test "sets the sequences from the source's positions whatever the source named them", context do
      query!(~s|ALTER SEQUENCE "#{context.source}".pages_id_seq RENAME TO brando_pages_id_seq|)
      query!(~s|SELECT setval('"#{context.source}"."brando_pages_id_seq"', 20)|)

      assert {:ok, site, _report} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      %{rows: [[next_id]]} =
        query!(
          ~s|INSERT INTO "tenant_#{site.key}_production".pages (language, inserted_at, updated_at) VALUES ('en', now(), now()) RETURNING id|
        )

      assert next_id == 21
    end

    test "renames a shared view that moves to the creator to a name free under both owners", context do
      # The user with no match here already has a view named as the rename would be
      query!("""
      INSERT INTO "#{context.source}".listing_views (id, name, schema, listing, shared, creator_id, inserted_at, updated_at)
      VALUES (5, 'team (4)', 'pages', 'default', true, 7, now(), now())
      """)

      assert {:ok, site, _report} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      creator_id = context.creator.id

      assert %{rows: [[3, "team", ^creator_id], [4, "team (4, 2)", ^creator_id], [5, "team (4)", ^creator_id]]} =
               query!(
                 ~s|SELECT id, name, creator_id FROM "tenant_#{site.key}_production".listing_views WHERE shared ORDER BY id|
               )
    end

    test "maps only the first of two source users with the same email to the user here", context do
      query!(~s|INSERT INTO "#{context.source}".users (id, email, name) VALUES (3, $1, 'Editor Again')|, [
        String.upcase(context.local.email)
      ])

      query!(~s|INSERT INTO "#{context.source}".note_mentions (note_id, user_id, inserted_at) VALUES (1, 3, now())|)

      assert {:ok, mapping} = SchemaImport.user_mapping(context.source, context.creator)
      local_id = context.local.id
      creator_id = context.creator.id

      assert [
               %{source_id: 1, target_id: ^local_id, matched: true},
               %{source_id: 2, matched: false},
               %{source_id: 3, target_id: ^creator_id, matched: false, duplicate_of: 1}
             ] = mapping

      assert {:ok, site, _report} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      assert %{rows: [[^local_id]]} =
               query!(~s|SELECT user_id FROM "tenant_#{site.key}_production".note_mentions|)
    end

    test "takes the site's attributes with string keys or string values", context do
      attrs = Map.new(site_attrs(context.site_key), fn {key, value} -> {to_string(key), to_string(value)} end)
      attrs = Map.put(attrs, "languages", ["en"])

      assert {:ok, site, _report} =
               Migration.import_schema(attrs, context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      assert Registry.get_site(site.id).status == :active
    end

    test "copies a language column that is a plain string, whatever its value", context do
      query!("""
      INSERT INTO "#{context.source}".activity_events (action, schema, language, inserted_at)
      VALUES ('updated', 'Elixir.Brando.Pages.Page', 'de', now())
      """)

      assert {:ok, []} = SchemaImport.content_languages(context.source) |> drop_configured(["en"])

      assert {:ok, site, _report} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      assert %{rows: [["de"]]} = query!(~s|SELECT language FROM "tenant_#{site.key}_production".activity_events|)
    end

    test "copies nothing into a table the source does not have, and names it", context do
      query!(~s|DROP TABLE "#{context.source}".sites_indexnow|)

      assert :ok = SchemaImport.compare(context.source)

      assert {:ok, site, report} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      assert %{key: :tables_not_in_source, count: 1, action: :check, names: ["sites_indexnow"]} in report
      assert %{rows: [[0]]} = query!(~s|SELECT count(*) FROM "tenant_#{site.key}_production".sites_indexnow|)
    end

    test "names a table Brando derives from content, which the source does not have, with how to rebuild it",
         context do
      query!(~s|DROP TABLE "#{context.source}".search_documents|)
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
      Mix.Task.reenable("brando.migrate_to_tenant")

      Mix.Tasks.Brando.MigrateToTenant.run([
        "--site-key=#{context.site_key}",
        "--source-schema=#{context.source}",
        "--source-media=#{context.source_media}",
        "--creator-email=#{context.creator.email}"
      ])

      output = collect_output()

      assert output =~
               "1 tables Brando derives from content, which the source does not have: rebuild each with the Configuration → Utilities action named, in Production and in Staging: search_documents (Rebuild search index)"

      refute output =~ "left empty"
    end
  end

  test "the task prints the user mapping before writing, the report, and the DROP SCHEMA it leaves to the operator",
       context do
    lock_standalone()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    Mix.Task.reenable("brando.migrate_to_tenant")

    Mix.Tasks.Brando.MigrateToTenant.run([
      "--site-key=#{context.site_key}",
      "--name=Acme",
      "--source-schema=#{context.source}",
      "--source-media=#{context.source_media}",
      "--creator-email=#{context.creator.email}"
    ])

    output = collect_output()
    mapping_at = :binary.match(output, "and the user here each one becomes") |> elem(0)
    imported_at = :binary.match(output, "Imported #{context.source} into site #{context.site_key}") |> elem(0)

    refute Lockdown.id(Registry.get_site_by_key(context.site_key).id)
    {notice_at, _} = :binary.match(output, "Password protection")
    assert notice_at < imported_at
    assert mapping_at < imported_at
    assert output =~ "1 EDITOR-#{context.unique}@Example.com -> #{context.local.id} #{context.local.email} (same email)"
    assert output =~ "2 gone@elsewhere.example -> #{context.creator.id} #{context.creator.email} (no match, creator)"
    assert output =~ "1 webhooks paused"
    assert output =~ ~s|DROP SCHEMA "#{context.source}" CASCADE;|
    assert %{rows: [[true]]} = query!("SELECT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = $1)", [context.source])
  end

  test "the task stops on an unconfigured language before printing the mapping or the media size", context do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    Mix.Task.reenable("brando.migrate_to_tenant")

    query!("""
    INSERT INTO "#{context.source}".pages (id, title, uri, language, is_homepage, breadcrumbs, inserted_at, updated_at)
    VALUES (9, 'Hallo', 'hallo', 'de', false, '[]', now(), now())
    """)

    assert_raise Mix.Error, ~r/languages this installation does not configure:\n\n  de: pages/, fn ->
      Mix.Tasks.Brando.MigrateToTenant.run([
        "--site-key=#{context.site_key}",
        "--source-schema=#{context.source}",
        "--source-media=#{context.source_media}",
        "--creator-email=#{context.creator.email}"
      ])
    end

    output = collect_output()
    refute output =~ "and the user here each one becomes"
    refute output =~ "Media at"
    refute Registry.get_site_by_key(context.site_key)
  end

  # Every user id in a term, with the schema of the record it is in
  defp users(%schema{} = record) do
    own = for key <- [:creator_id, :updated_by_id], id = Map.get(record, key), do: {schema, id}
    own ++ (record |> Map.from_struct() |> Map.values() |> Enum.flat_map(&users/1))
  end

  defp users(list) when is_list(list), do: Enum.flat_map(list, &users/1)
  defp users(_value), do: []

  defp drop_configured({:ok, found}, languages),
    do: {:ok, Enum.reject(found, fn {language, _tables} -> language in languages end)}

  defp collect_output(acc \\ "") do
    receive do
      {:mix_shell, :info, [line]} -> collect_output(acc <> line <> "\n")
    after
      0 -> acc
    end
  end

  describe "a failed import" do
    test "stops before creating anything when the source lacks a column", context do
      query!(~s|ALTER TABLE "#{context.source}".pages DROP COLUMN meta_description|)
      before_schema = source_snapshot(context.source)

      assert {:error, {:source_structure_differs, differences}} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      assert {:missing_column, "pages", "meta_description"} in differences
      assert SchemaImport.format_differences(differences) =~ "pages.meta_description: missing in the source"
      refute Registry.get_site_by_key(context.site_key)
      assert source_snapshot(context.source) == before_schema
    end

    test "stops before creating anything when the content is in a language not configured here", context do
      query!("""
      INSERT INTO "#{context.source}".pages (id, title, uri, language, is_homepage, breadcrumbs, inserted_at, updated_at)
      VALUES (9, 'Hallo', 'hallo', 'de', false, '[]', now(), now())
      """)

      before_schema = source_snapshot(context.source)

      assert {:error, {:unconfigured_languages, [{"de", ["pages"]}]}} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      refute Registry.get_site_by_key(context.site_key)
      assert source_snapshot(context.source) == before_schema
    end

    # An identifier's language loads with `String.to_existing_atom/1`
    test "stops when an identifier is in a language not configured here", context do
      query!(
        ~s|INSERT INTO "#{context.source}".content_identifiers (entry_id, schema, title, language) VALUES (9, 'Elixir.Brando.Pages.Page', 'Hallo', 'de')|
      )

      assert {:error, {:unconfigured_languages, [{"de", ["content_identifiers"]}]}} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      refute Registry.get_site_by_key(context.site_key)
    end

    test "removes the new site and leaves the source as it was", context do
      outside = Path.join(Path.dirname(context.source_media), "outside.txt")
      File.write!(outside, "not media")
      File.ln_s!(outside, Path.join(context.source_media, "escape"))
      before_schema = source_snapshot(context.source)
      before_media = media_snapshot(context.source_media)

      assert {:error, {:public_migration_failed, {:media_migration_failed, {:unsupported_media_file, _}}, :ok}} =
               Migration.import_schema(site_attrs(context.site_key), context.creator,
                 source_schema: context.source,
                 source_media: context.source_media
               )

      refute Registry.get_site_by_key(context.site_key)
      refute File.exists?(Path.join(Brando.config(:media_path), context.site_key))

      assert %{rows: []} =
               query!("SELECT nspname FROM pg_namespace WHERE nspname LIKE $1", ["tenant_#{context.site_key}_%"])

      assert source_snapshot(context.source) == before_schema
      assert media_snapshot(context.source_media) == before_media
    end
  end

  describe "a relocation that returns an error" do
    test "keeps the site when its Production schema holds rows all the same", context do
      lock_standalone()

      assert {:error, {:migration_incomplete, :move, :connection_lost} = reason} =
               Migration.migrate_public(site_attrs(context.site_key), context.creator,
                 public_data_migrator: ArrivedThenFailedMigrator
               )

      assert site = Registry.get_site_by_key(context.site_key)
      assert Lockdown.id(site.id)
      assert %{rows: [[1]]} = query!(~s|SELECT count(*) FROM "tenant_#{context.site_key}_production".pages|)

      message = Mix.Tasks.Brando.MigrateToTenant.failure_message(context.site_key, reason)
      assert message =~ "the site #{context.site_key} was kept"
      refute message =~ "removed the"
    end

    test "removes the site when its Production schema is as provisioning left it", context do
      assert {:error, {:public_migration_failed, :move_failed, :ok}} =
               Migration.migrate_public(site_attrs(context.site_key), context.creator,
                 public_data_migrator: FailedRelocationMigrator
               )

      refute Registry.get_site_by_key(context.site_key)
    end
  end

  test "refuses a source that is not a restored copy", context do
    assert {:error, {:reserved_source_schema, "public"}} = SchemaImport.validate_source("public")
    assert {:error, {:reserved_source_schema, _}} = SchemaImport.validate_source("tenant_acme_production")
    assert {:error, {:invalid_source_schema, _}} = SchemaImport.validate_source(~s|bad"name|)
    assert {:error, {:invalid_source_schema, _}} = SchemaImport.validate_source("legacy\n")
    assert {:error, {:source_schema_not_found, _}} = SchemaImport.validate_source("#{context.source}_missing")
  end

  # A copy of another installation's `public`: the tenant tables as they are
  # here, its own `users` table, and rows that point at its users.
  defp build_source!(source, unique) do
    query!(~s|CREATE SCHEMA "#{source}"|)
    :ok = StructureCloner.clone_structure("public", source)

    %{rows: constraints} =
      query!(
        """
        SELECT r.relname, c.conname FROM pg_constraint AS c
        JOIN pg_class AS r ON r.oid = c.conrelid
        WHERE c.contype = 'f' AND c.connamespace = $1::text::regnamespace AND c.confrelid = 'public.users'::regclass
        """,
        [source]
      )

    Enum.each(constraints, fn [table, name] ->
      query!(~s|ALTER TABLE "#{source}"."#{table}" DROP CONSTRAINT "#{name}"|)
    end)

    query!(~s|CREATE TABLE "#{source}".users (id bigserial PRIMARY KEY, email text NOT NULL, name text)|)

    query!(
      ~s|INSERT INTO "#{source}".users (id, email, name) VALUES (1, $1, 'Editor'), (2, 'gone@elsewhere.example', 'Gone Person')|,
      ["EDITOR-#{unique}@Example.com"]
    )

    query!("""
    INSERT INTO "#{source}".sites_identities (name, language, inserted_at, updated_at)
    VALUES ('Acme Identity', 'en', now(), now())
    """)

    query!("""
    INSERT INTO "#{source}".pages (id, title, uri, language, is_homepage, creator_id, updated_by_id, breadcrumbs, inserted_at, updated_at)
    VALUES
      (10, 'Home', 'index', 'en', true, 1, 2, '[]', now(), now()),
      (11, 'About', 'about', 'en', false, 2, 1, '[{"title": "MyApp", "uri": "/"}]', now(), now())
    """)

    query!(~s|UPDATE "#{source}".pages SET parent_id = 10, publish_at = now() + interval '2 days' WHERE id = 11|)

    query!("""
    INSERT INTO "#{source}".content_block_archive (root_block_id, data, removed_by_id, inserted_at)
    VALUES (5, '{"content_blocks": [{"id": 5, "creator_id": 1, "updated_by_id": 2}]}', 2, now())
    """)

    query!(~s|SELECT setval('"#{source}"."pages_id_seq"', 11)|)

    snapshot = Brando.Utils.term_to_binary(%Brando.Pages.Page{id: 11, title: "About", creator_id: 2, updated_by_id: 1})

    query!(
      """
      INSERT INTO "#{source}".revisions (entry_type, entry_id, revision, encoded_entry, metadata, creator_id, scheduled, inserted_at, updated_at)
      VALUES ('Elixir.Brando.Pages.Page', 11, 1, $1, '{}', 2, true, now(), now())
      """,
      [snapshot]
    )

    query!("""
    INSERT INTO "#{source}".listing_views (id, name, schema, listing, shared, creator_id, inserted_at, updated_at)
    VALUES
      (1, 'mine', 'pages', 'default', false, 1, now(), now()),
      (2, 'theirs', 'pages', 'default', false, 2, now(), now()),
      (3, 'team', 'pages', 'default', true, 2, now(), now()),
      (4, 'team', 'pages', 'default', true, 7, now(), now())
    """)

    query!("""
    INSERT INTO "#{source}".listing_view_defaults (user_id, view_id, schema, listing, inserted_at, updated_at)
    VALUES (1, 3, 'pages', 'default', now(), now()), (2, 2, 'pages', 'default', now(), now())
    """)

    query!("""
    INSERT INTO "#{source}".entry_notes (id, entry_type, entry_id, body, author_id, inserted_at, updated_at)
    VALUES (1, 'Elixir.Brando.Pages.Page', 11, 'Ask <@1> and <@2>, not <@3>', 1, now(), now())
    """)

    query!("""
    INSERT INTO "#{source}".note_mentions (note_id, user_id, inserted_at) VALUES (1, 1, now()), (1, 2, now())
    """)

    query!("""
    INSERT INTO "#{source}".content_markdown_events (actor_id, action, inserted_at) VALUES (2, 'synced', now())
    """)

    query!("""
    INSERT INTO "#{source}".content_markdown_sources (name, path, ref, connection, enabled, inserted_at, updated_at)
    VALUES ('Docs', 'docs', 'main', 'github', true, now(), now())
    """)

    query!("""
    INSERT INTO "#{source}".notification_routes (name, kind, recipient_ids, creator_id, active, inserted_at, updated_at)
    VALUES ('Editors', 'email', ARRAY[1, 2], 1, true, now(), now())
    """)

    query!("""
    INSERT INTO "#{source}".webhooks (name, url, secret_ciphertext, active, creator_id, inserted_at, updated_at)
    VALUES ('Build', 'https://hooks.example.com/build', 'ciphertext', true, 2, now(), now())
    """)

    query!("""
    INSERT INTO "#{source}".videos (type, remote_id, meta, inserted_at, updated_at)
    VALUES ('vimeo_account', '123', '{"provider": "vimeo"}', now(), now())
    """)
  end

  # Newer pg_dump releases wrap a dump in `\restrict <token>` and
  # `\unrestrict <token>` lines, with a new token for each dump
  defp source_snapshot(source) do
    {:ok, dump} = SchemaCloner.dump_schema(source)
    String.replace(dump, ~r/^\\(un)?restrict \S+$/m, "")
  end

  defp media_snapshot(root) do
    root
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.sort()
    |> Enum.map(fn path ->
      {:ok, stat} = File.lstat(path)
      content = if stat.type == :regular, do: :crypto.hash(:sha256, File.read!(path))
      {Path.relative_to(path, root), stat.type, stat.mode, stat.mtime, content}
    end)
  end

  defp insert_user!(email, role) do
    %{rows: [[id]]} =
      query!(
        """
        INSERT INTO public.users (name, email, password, role, active, language, inserted_at, updated_at)
        VALUES ($1, $1, 'x', $2, true, 'en', now(), now()) RETURNING id
        """,
        [email, role]
      )

    %Brando.Users.User{id: id, email: email, role: String.to_existing_atom(role), active: true}
  end

  defp lock_standalone do
    lock = Repo.insert!(%Lockdown{})
    on_exit(fn -> with_repo(fn -> Repo.delete!(lock) end) end)
  end

  defp remove_site(site_key) do
    case Registry.get_site_by_key(site_key) do
      nil ->
        :ok

      site ->
        {:ok, archived} = Setup.archive_site(site)
        {:ok, _deleted} = Setup.delete_site(archived, force: true)
    end
  end

  # on_exit runs in another process, which needs the repo set again
  defp with_repo(fun) do
    previous = Application.fetch_env(:brando, :repo_module)
    Application.put_env(:brando, :repo_module, Repo)
    Brando.Test.ScopedEnv.put(:tenancy_mode, :multi)

    try do
      fun.()
    after
      IntegrationRepo.restore_env(:repo_module, previous)
      Brando.Test.ScopedEnv.delete(self(), :tenancy_mode)
    end
  end

  defp site_attrs(key) do
    %{name: "Acme", key: key, languages: ["en"], default_language: "en", status: :active, delivery_mode: :dynamic}
  end

  defp query!(sql, params \\ []), do: SQL.query!(Repo, sql, params)
end
