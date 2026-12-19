defmodule Brando.Content.Identifier.DependentsTenancyTest do
  # The identifiers a save rebuilds (`Brando.Worker.DependentIdentifiers`)
  # are those of its own site environment. Two environments, each with its
  # own copy of the tables, hold entries with the same ids. Synchronous: it
  # creates sites, which the tenant cache holds for every test.
  use ExUnit.Case, async: false
  use Brando.ConnCase

  import Ecto.Query, only: [from: 2]

  alias Brando.BlueprintTest.Project
  alias Brando.Content
  alias Brando.Content.Identifier.Queries
  alias Brando.DependentIdentifiersTest, as: Dependents
  alias Brando.DependentIdentifiersTest.Chapter
  alias Brando.DependentIdentifiersTest.Section
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Brando.Worker.DependentIdentifiers
  alias Brando.Worker.EntryCascade

  @production "tenant_acme_production"
  @staging "tenant_acme_staging"
  @section_id 1_000_001
  @entry_id 1_000_002

  setup do
    put_test_env(:tenancy_mode, :multi)
    Tenant.put_prefix(nil)
    on_exit(fn -> Tenant.put_prefix(nil) end)

    {:ok, site} =
      Registry.create_site(%{
        name: "Acme",
        key: "acme",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :dynamic
      })

    for {key, live} <- [{"production", true}, {"staging", false}] do
      {:ok, _} = Registry.create_environment(site, %{name: String.capitalize(key), key: key, live: live})
    end

    %{rows: tables} =
      Brando.Repo.repo().query!(
        "SELECT tablename FROM pg_tables WHERE schemaname = 'public' AND (tablename IN ('synctest_articles', 'projects') OR tablename LIKE 'content_%' OR tablename LIKE 'sites_%' OR tablename LIKE 'navigation_%')"
      )

    for prefix <- [@production, @staging] do
      Brando.Repo.repo().query!(~s(CREATE SCHEMA "#{prefix}"))

      for [table] <- tables do
        Brando.Repo.repo().query!(~s|CREATE TABLE "#{prefix}"."#{table}" (LIKE public."#{table}" INCLUDING ALL)|)
      end
    end

    {:ok, user: Brando.Factory.insert(:random_user, avatar: nil)}
  end

  defp identifier_title(prefix, schema) do
    Tenant.with_prefix(prefix, fn ->
      {:ok, identifier} = Content.get_identifier(schema, %{id: @entry_id})
      identifier.title
    end)
  end

  # Each job of `worker` for `schema` that waits, run in turn
  defp run(worker, schema) do
    for job <- all_enqueued(worker: worker), job.args["schema"] == to_string(schema) do
      :ok = perform_job(worker, job.args)
      job.args["tenant_prefix"]
    end
  end

  test "identifier lists resolve the same section id separately in each environment" do
    chapter = %Chapter{id: @entry_id, title: "Setup", slug: "setup", parent_id: @section_id}

    [production, staging] =
      for {prefix, title} <- [{@production, "Guides"}, {@staging, "Drafts"}] do
        Brando.Repo.insert!(%Section{id: @section_id, title: title, slug: "section"}, prefix: prefix)
        Ecto.put_meta(chapter, prefix: prefix)
      end

    Tenant.with_prefix(@staging, fn ->
      entries = [production, staging, production, chapter, staging]

      assert Enum.map(Queries.identifiers_for!(entries), & &1.title) ==
               ["Setup (Guides)", "Setup (Drafts)", "Setup (Guides)", "Setup (Drafts)", "Setup (Drafts)"]
    end)

    assert_raise Brando.Exception.MissingTenantError, fn ->
      Queries.identifiers_for!([production, chapter])
    end
  end

  test "a save in one environment rebuilds the identifiers of that environment only", %{user: user} do
    for prefix <- [@production, @staging] do
      Tenant.with_prefix(prefix, fn ->
        Brando.Repo.insert!(%Section{id: @section_id, title: "Guides", slug: "guides"})
        chapter = Brando.Repo.insert!(%Chapter{id: @entry_id, title: "Setup", slug: "setup", parent_id: @section_id})
        {:ok, _} = Content.create_identifier(Chapter, chapter)
      end)
    end

    Oban.Testing.with_testing_mode(:manual, fn ->
      Tenant.with_prefix(@production, fn ->
        assert {:ok, _} = Dependents.update_dependent_section(@section_id, %{title: "Manuals"}, user)
      end)

      assert run(EntryCascade, Section) == [@production]
      assert run(DependentIdentifiers, Section) == [@production]
    end)

    assert identifier_title(@production, Chapter) == "Setup (Manuals)"
    assert identifier_title(@staging, Chapter) == "Setup (Guides)"
  end

  test "a shared user's save rebuilds the identifiers that read it in every environment", %{user: user} do
    for prefix <- [@production, @staging] do
      Tenant.with_prefix(prefix, fn ->
        project =
          Brando.Repo.insert!(%Project{id: @entry_id, title: "Work", slug: "work", language: :en, creator_id: user.id})

        {:ok, identifier} = Content.create_identifier(Project, project)
        Brando.Repo.update_all(from(i in Content.Identifier, where: i.id == ^identifier.id), set: [title: "Stale"])
      end)
    end

    Oban.Testing.with_testing_mode(:manual, fn ->
      Tenant.with_prefix(@production, fn ->
        assert {:ok, _} = Brando.Users.update_user(user.id, %{name: "Renamed"}, user)
      end)

      assert Enum.sort(run(EntryCascade, Brando.Users.User)) == [@production, @staging]
      assert Enum.sort(run(DependentIdentifiers, Brando.Users.User)) == [@production, @staging]
    end)

    for prefix <- [@production, @staging] do
      assert identifier_title(prefix, Project) == "Work [#{@entry_id}]"
    end
  end
end
