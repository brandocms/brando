defmodule Brando.Migrations.Brando261AddEntryRecoveryTest do
  # Not async: its DDL locks public.environments until the test ends, so tests beside it that use
  # tenancy would wait
  use Brando.ConnCase

  import Brando.MigrationTemplates,
    only: [column_definitions: 2, columns: 2, down: 2, indexes: 2, query!: 1, references: 2, rows: 1, table?: 2, up: 1]

  import Brando.Test.RecoveryDrafts, only: [draft: 2, edit: 3, store: 2]

  alias Brando.Drafts
  alias Brando.Tenant.Registry

  @file_name "brando_261_add_entry_recovery.exs"
  @tables ["entry_recovery_drafts", "entry_recovery_edits"]

  defp definitions(table),
    do: {column_definitions("public", table), indexes("public", table), references("public", table)}

  defp environments!(keys) do
    {:ok, site} =
      Registry.create_site(%{
        name: "Upgrade",
        key: "upgrade-261",
        languages: ["en"],
        default_language: "en",
        status: :active
      })

    for key <- keys, do: {:ok, _} = Registry.create_environment(site, %{name: key, key: key, live: key == "production"})
    for key <- keys, do: "tenant_upgrade-261_#{key}"
  end

  defp before_261 do
    query!("DROP TABLE public.entry_recovery_edits, public.entry_recovery_drafts")
    query!("ALTER TABLE public.environments DROP COLUMN content_id")
    query!("ALTER TABLE public.galleries_gallery_objects DROP COLUMN uid")
  end

  test "adds the drafts and a name for each environment's content, and rolls back" do
    expected = Enum.map(@tables, &definitions/1)
    before_261()
    prefixes = environments!(["production", "staging"])

    version = up(@file_name)

    assert Enum.map(@tables, &definitions/1) == expected
    assert "uid" in columns("public", "galleries_gallery_objects")
    assert Enum.all?(@tables, &Brando.Tenant.SharedTables.member?/1)
    assert [{:ok, production}, {:ok, staging}] = Enum.map(prefixes, &Registry.content_id/1)
    assert is_binary(production) and is_binary(staging) and production != staging

    # The previous release creates environments without the column
    query!("INSERT INTO public.environments (site_id, name, key, live, inserted_at, updated_at)
            SELECT id, 'Old', 'old', false, now(), now() FROM public.sites WHERE key = 'upgrade-261'")
    assert {:ok, <<_::binary-size(36)>>} = Registry.content_id("tenant_upgrade-261_old")

    down(@file_name, version)

    refute Enum.any?(@tables, &table?("public", &1))
    refute "content_id" in columns("public", "environments")
    refute "uid" in columns("public", "galleries_gallery_objects")
  end

  test "unsaved copies stop expiring, whatever lifetime they had, and closed ones do not" do
    user = Brando.Factory.insert(:random_user)
    before_261()

    copy = fn attrs ->
      {:ok, copy} =
        Drafts.write(Drafts.identity(Brando.Pages.Page, nil, user.id), Ecto.UUID.generate(), 1, %{}, "base", 0)

      copy |> Ecto.Changeset.change(attrs) |> Repo.update!()
    end

    now = DateTime.utc_now()
    tomorrow = DateTime.add(now, 1, :day)
    open = for attrs <- [[], [dismissed_at: now], [attempted_at: now]], do: copy.([expires_at: tomorrow] ++ attrs)
    overdue = copy.(expires_at: DateTime.add(now, -1, :day))
    closed = for field <- [:resolved_at, :discarded_at], do: copy.([{:expires_at, tomorrow}, {field, now}])

    up(@file_name)

    for %{id: id, updated_at: updated_at} <- [overdue | open] do
      assert %{expires_at: %{year: 9999}, updated_at: ^updated_at} = Repo.get!(Drafts.EntryDraft, id)
    end

    for %{id: id} <- closed, do: assert(Repo.get!(Drafts.EntryDraft, id).expires_at == tomorrow)
  end

  test "rolling back is refused while a draft holds unsaved work, and names none of it" do
    before_261()
    version = up(@file_name)
    owner = Brando.Factory.insert(:random_user)
    draft = draft(Brando.Factory.insert(:page), owner)
    {:ok, :open} = store(draft, [edit("title", "secret", 1)])

    error = assert_raise RuntimeError, ~r/holds 1 drafts with unsaved work/, fn -> down(@file_name, version) end
    refute error.message =~ "secret"
    assert rows("SELECT count(*) FROM public.entry_recovery_edits") == [[1]]

    {:ok, :settled} = Drafts.settle(draft, [edit("title", "secret", 1)])
    down(@file_name, version)
    refute table?("public", "entry_recovery_drafts")
  end
end

defmodule Brando.Migrations.Brando261RollbackTest do
  # Not async: commits, in a database of its own (`Brando.Test.Committed`)
  use ExUnit.Case, async: false

  import Brando.Test.Contention, only: [commit: 1, hold: 1, waiter: 1]
  import Brando.Test.RecoveryDrafts, only: [draft: 2, edit: 3, store: 2, values: 1]

  alias Brando.Pages.Page
  alias Brando.Test.Committed
  alias Brando.Test.Committed.Repo
  alias Brando.Users.User

  setup_all do
    Committed.template()
  end

  setup %{template: template}, do: Committed.start(template)

  test "rolling back waits for a write of unsaved work, and is refused for it" do
    owner = Repo.insert!(%User{name: "A", email: "a@example.com", password: "x", role: :superuser, language: :en})
    page = Repo.insert!(%Page{title: "Page", uri: "page", language: :en, template: "default.html", status: :draft})
    draft = draft(page, owner)

    write = hold(fn -> store(draft, [edit("title", "Typed", 1)]) end)
    rollback = waiter(&roll_back/0)
    assert {:ok, :open} = commit(write)
    assert Task.await(rollback, 30_000) =~ "holds 1 drafts with unsaved work"
    assert values(draft) == %{"title" => "Typed"}
  end

  # On the task's own connection, which `Ecto.Migrator` would not use
  defp roll_back do
    path = Brando.MigrationTemplates.path("brando_261_add_entry_recovery.exs")
    [{module, _bytecode}] = Code.compile_file(path)

    Repo.transaction(fn ->
      Ecto.Migration.Runner.run(Repo, Repo.config(), 1, module, :forward, :down, :down, log: false)
    end)
  rescue
    error in RuntimeError -> error.message
  end
end
