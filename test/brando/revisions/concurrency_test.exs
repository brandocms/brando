defmodule Brando.Revisions.ConcurrencyTest do
  # Restoring, activating and capturing revisions while another connection
  # writes the same entry, its revisions or its schedule. One process stops
  # at a query until the test lets it go on; the locks and commits are real.
  # Not async: swaps the repo for the node, and sets an authorization and a
  # tenancy mode
  use ExUnit.Case, async: false

  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Migration
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.CreateEntry
  alias Brando.Content.Proposals.Record
  alias Brando.Content.Proposals.SetFields
  alias Brando.Content.Transfer
  alias Brando.Factory
  alias Brando.Pages
  alias Brando.Pages.Page
  alias Brando.Publisher
  alias Brando.Query.Mutations
  alias Brando.Revisions
  alias Brando.Revisions.Revision
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Brando.Test.Committed
  alias Brando.Test.Committed.Repo
  alias Brando.Test.QueryPause
  alias Brando.Translations
  alias Brando.Worker.EntryPublisher

  # The pages table without its timestamps: a save of only its rows writes
  # nothing to it
  defmodule UntimedPage do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "ConcurrencyTest",
      schema: "UntimedPage",
      singular: "untimed_page",
      plural: "untimed_pages",
      gettext_module: Brando.Gettext

    table "pages"
    identifier "{{ entry.title }}"

    attributes do
      attribute :title, :string
    end

    relations do
      relation :vars, :has_many, module: Brando.Content.Var, foreign_key: :page_id, cast: true, on_replace: :delete
    end
  end

  @handler __MODULE__

  setup_all do
    Committed.template()
  end

  setup %{template: template} = tags do
    :ok = Committed.start(template)
    mode = Map.get(tags, :mode, :legacy)
    put_test_env(:tenancy_mode, :none)
    put_test_env(:authorization_mode, mode)
    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    if mode == :groups, do: {:ok, _} = Migration.run()

    :ok = QueryPause.attach(@handler, Repo.config()[:telemetry_prefix] ++ [:query], &pause_point/1)
    on_exit(fn -> :telemetry.detach(@handler) end)

    # Revision 0 holds "First", the active revision 1 and the page "Second"
    params = Factory.params_for(:page, title: "First", vars: [], status: :draft)
    {:ok, page} = Pages.create_page(params, user)
    {:ok, _} = Pages.update_page(page.id, %{title: "Second"}, user)
    %{user: user, page: page}
  end

  for mode <- [:legacy, :groups] do
    describe "restoring a revision while the inactive ones are purged (#{mode})" do
      @describetag mode: mode

      test "a purge that comes after the restore read it leaves it", c do
        restore =
          start_paused(:revision_read, fn -> Revisions.set_entry_to_revision(Page, c.page.id, 0, c.user) end)

        purge = Task.async(fn -> Revisions.purge_revisions(Page, c.page.id, c.user) end)
        settle(purge)
        resume(restore, :revision_read)

        assert {:ok, %{title: "First"}} = Task.await(restore, 10_000)
        assert {purged, _} = Task.await(purge, 10_000)
        assert title(c.page) == "First"
        assert active(c.page) == [0]
        # The purge took the revision the restore replaced, or nothing
        assert purged in [0, 1]
      end

      test "a restore that waits for the purge finds it gone and changes nothing", c do
        test = self()

        purge =
          Task.async(fn ->
            Brando.Repo.transaction(fn ->
              result = Revisions.delete_revision(Page, c.page.id, 0, c.user)
              send(test, :purged)

              receive do
                :commit -> result
              end
            end)
          end)

        assert_receive :purged, 10_000
        restore = Task.async(fn -> Revisions.set_entry_to_revision(Page, c.page.id, 0, c.user) end)
        settle(restore)
        send(purge.pid, :commit)

        assert {:ok, {1, _}} = Task.await(purge, 10_000)
        assert {:error, {:revision, :not_found}} = Task.await(restore, 10_000)
        assert title(c.page) == "Second"
        assert active(c.page) == [1]
      end
    end

    describe "a scheduled activation whose schedule changes after it checked its job (#{mode})" do
      @describetag mode: mode

      setup c do
        %{job: due_job(c.page, c.user)}
      end

      test "does nothing when it was moved to later", c do
        activation = start_paused(:job_checked, fn -> EntryPublisher.perform(c.job) end)
        {:ok, moved} = manual(fn -> Publisher.schedule_revision(Page, c.page.id, 0, at(7200), c.user) end)
        resume(activation, :job_checked)

        assert :ok = Task.await(activation, 10_000)
        assert %{title: "Second", status: :draft} = Repo.get!(Page, c.page.id)
        assert active(c.page) == [1]
        # The new schedule stands
        assert Repo.get!(Oban.Job, moved.id).state == "scheduled"
        assert scheduled(c.page) == [0]
      end

      test "does nothing when it was cancelled", c do
        activation = start_paused(:job_checked, fn -> EntryPublisher.perform(c.job) end)
        :ok = manual(fn -> Publisher.cancel_scheduled_revision(Page, c.page.id, 0, c.user) end)
        resume(activation, :job_checked)

        assert :ok = Task.await(activation, 10_000)
        assert %{title: "Second", status: :draft} = Repo.get!(Page, c.page.id)
        assert active(c.page) == [1]
        assert scheduled(c.page) == []
      end

      test "publishes when nothing replaced it", c do
        activation = start_paused(:job_checked, fn -> EntryPublisher.perform(c.job) end)
        resume(activation, :job_checked)

        assert {:ok, %{title: "First", status: :published}} = Task.await(activation, 10_000)
        assert active(c.page) == [0]
      end
    end
  end

  # The last attempt drops the schedule when it fails, here because its user
  # is gone, before the restore takes the entry's lock
  @tag mode: :groups
  test "the last attempt of a scheduled activation leaves a schedule made since", c do
    job = due_job(c.page, c.user, %{"user_id" => -1})
    job = %{job | attempt: 10, max_attempts: 10}

    activation = start_paused(:job_checked, fn -> EntryPublisher.perform(job) end)
    {:ok, moved} = manual(fn -> Publisher.schedule_revision(Page, c.page.id, 0, at(7200), c.user) end)
    resume(activation, :job_checked)

    assert {:error, :forbidden} = Task.await(activation, 10_000)
    assert Repo.get!(Oban.Job, moved.id).state == "scheduled"
    assert scheduled(c.page) == [0]
  end

  # Ids repeat across environments: the same page and revision is scheduled
  # in two of them, each by a job that names its own
  describe "a scheduled activation in a site's environment" do
    setup c do
      put_test_env(:tenancy_mode, :multi)
      Tenant.Cache.clear()

      on_exit(fn ->
        Tenant.put_prefix(nil)
        Tenant.Cache.clear()
      end)

      {:ok, site} =
        Registry.create_site(%{
          name: "Scheduled",
          key: "scheduled",
          languages: ["en"],
          default_language: "en",
          status: :active,
          delivery_mode: :dynamic
        })

      [first, second] =
        for key <- ["first", "second"] do
          {:ok, environment} =
            Registry.create_environment(site, %{name: key, key: key, live: key == "first"}, actor: :system)

          prefix = Tenant.prefix(site, environment)
          :ok = Brando.Environments.Schema.create(prefix)
          :ok = Brando.TenantCloners.clone_structure("public", prefix)
          Tenant.with_prefix(prefix, fn -> scheduled_page(c.user) end)
        end

      assert first.page.id == second.page.id
      %{first: first, second: second}
    end

    test "publishes when only the other environment's was moved", c do
      activation = start_paused(:job_checked, fn -> EntryPublisher.perform(c.first.job) end)
      move(c.second, c.user)
      resume(activation, :job_checked)

      assert {:ok, %{title: "First", status: :published}} = Task.await(activation, 10_000)
      assert title(c.first) == "First"
      assert title(c.second) == "Second"
    end

    test "does nothing when its own was moved", c do
      activation = start_paused(:job_checked, fn -> EntryPublisher.perform(c.first.job) end)
      move(c.first, c.user)
      resume(activation, :job_checked)

      assert :ok = Task.await(activation, 10_000)
      assert title(c.first) == "Second"
      assert Tenant.with_prefix(c.first.prefix, fn -> scheduled(c.first.page) end) == [0]
    end

    # The page as in the module's setup, its revision 0 due
    defp scheduled_page(user) do
      # The environments of this test share the tables' sequences
      Repo.query!("SELECT setval(pg_get_serial_sequence('public.pages', 'id'), 1000)")
      params = Factory.params_for(:page, title: "First", vars: [], status: :draft)
      {:ok, page} = manual(fn -> Pages.create_page(params, user) end)
      {:ok, _} = manual(fn -> Pages.update_page(page.id, %{title: "Second"}, user) end)
      %{prefix: Tenant.current_prefix(), page: page, job: due_job(page, user)}
    end

    defp move(%{prefix: prefix, page: page}, user) do
      Tenant.with_prefix(prefix, fn ->
        {:ok, _} = manual(fn -> Publisher.schedule_revision(Page, page.id, 0, at(7200), user) end)
      end)
    end
  end

  # An update by params writes the entry, then its revision. `actor` is who
  # makes it: group authorization gives a user's update a transaction of its
  # own, and nothing did for the others.
  for {mode, actor} <- [legacy: :user, legacy: :system, groups: :user, groups: :system] do
    @tag mode: mode
    test "the active revision holds the last of two updates (#{mode}, #{actor})", c do
      actor = if unquote(actor) == :user, do: c.user, else: :system
      first = start_paused(:page_written, fn -> Pages.update_page(c.page.id, %{title: "Third"}, actor) end)
      second = Task.async(fn -> Pages.update_page(c.page.id, %{title: "Fourth"}, actor) end)
      settle(second)
      resume(first, :page_written)

      assert {:ok, %{title: "Third"}} = Task.await(first, 10_000)
      assert {:ok, %{title: "Fourth"}} = Task.await(second, 10_000)
      assert title(c.page) == "Fourth"
      assert [number] = active(c.page)
      assert {:ok, {_, {_, %{title: "Fourth"}}}} = Revisions.get_revision(Page, c.page.id, number)
      assert {:ok, {_, {_, %{title: "Third"}}}} = Revisions.get_revision(Page, c.page.id, number - 1)
    end
  end

  # What the revision and the identifier hold is the row, whoever wrote its
  # other fields: the update that waits had read the page as it was before
  for {mode, actor} <- [legacy: :user, legacy: :system, groups: :user, groups: :system] do
    @tag mode: mode
    test "the revision and identifier hold both of two updates of different fields (#{mode}, #{actor})", c do
      actor = if unquote(actor) == :user, do: c.user, else: :system
      first = start_paused(:page_written, fn -> Pages.update_page(c.page.id, %{title: "Third"}, actor) end)
      second = Task.async(fn -> Pages.update_page(c.page.id, %{css_classes: "wide"}, actor) end)
      settle(second)
      resume(first, :page_written)

      assert {:ok, %{title: "Third"}} = Task.await(first, 10_000)
      assert {:ok, %{css_classes: "wide"}} = Task.await(second, 10_000)
      assert %{title: "Third", css_classes: "wide"} = Repo.get!(Page, c.page.id)
      assert %{title: "Third", css_classes: "wide"} = active_entry(c.page)
      assert identifier(c.page).title == "Third"
    end
  end

  for mode <- [:legacy, :groups] do
    describe "a form's save beside another save (#{mode})" do
      @describetag mode: mode

      setup c do
        {:ok, opened} = Translations.load_entry(Page, c.page.id)
        %{opened: opened}
      end

      test "waits for it, and writes its content beside the page too", c do
        first = start_paused(:page_written, fn -> Pages.update_page(c.page.id, %{title: "Third"}, c.user) end)
        form = Page.changeset(c.opened, %{css_classes: "wide"}, c.user, nil, [])
        second = Task.async(fn -> Pages.update_page(form, c.user) end)
        settle(second)
        resume(first, :page_written)

        assert {:ok, _} = Task.await(first, 10_000)
        assert {:ok, _} = Task.await(second, 10_000)
        assert %{title: "Third", css_classes: "wide"} = Repo.get!(Page, c.page.id)
        assert %{title: "Third", css_classes: "wide"} = active_entry(c.page)
        assert identifier(c.page).title == "Third"
      end
    end

    @tag mode: mode
    test "a status set in the listing keeps the title a save is writing (#{mode})", c do
      save = start_paused(:page_written, fn -> Pages.update_page(c.page.id, %{title: "Third"}, c.user) end)
      status = Task.async(fn -> Brando.Trait.Status.update_status(Page, c.page.id, "published", c.user) end)
      settle(status)
      resume(save, :page_written)

      assert {:ok, _} = Task.await(save, 10_000)
      assert {:ok, _} = Task.await(status, 10_000)
      assert %{title: "Third", status: :published} = Repo.get!(Page, c.page.id)
      assert %{title: "Third", status: :published} = identifier(c.page)
    end
  end

  # A save that changes only rows of an entry without timestamps leaves the
  # entry's own row unwritten, which its lock came from
  test "a save of only an entry's rows holds the entry too", c do
    now = NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)
    note = %{type: "string", label: "Note", key: "note", value: "Old", page_id: c.page.id, creator_id: c.user.id}
    {1, _} = Repo.insert_all("content_vars", [Map.merge(note, %{inserted_at: now, updated_at: now})])

    form = c.page.id |> untimed_page() |> untimed_changeset(fn [note] -> [%{id: note.id, value: "New"}] end)
    title = c.page.id |> untimed_page() |> Ecto.Changeset.change(title: "Third")

    # Past the read its identifier is taken from
    first = start_paused(:page_written, fn -> update_untimed(form) end)
    second = Task.async(fn -> update_untimed(title) end)
    settle(second)
    resume(first, :page_written)

    assert {:ok, _} = Task.await(first, 10_000)
    assert {:ok, _} = Task.await(second, 10_000)
    assert %{title: "Third", vars: [%{value: "New"}]} = untimed_page(c.page.id)

    assert {:ok, %{title: "Third"}} = Brando.Content.get_identifier(UntimedPage, c.page)
  end

  for mode <- [:legacy, :groups], save <- [:params, :changeset] do
    # The delete holds the page tree and writes the trail of the page below.
    # Holding that page while it waits for the tree, the move would deadlock.
    @tag mode: mode
    test "a page moved from under one being deleted waits without holding it (#{mode}, #{save})", c do
      {:ok, child} = Pages.create_page(page_params("Child", c.page.id), c.user)
      {:ok, other} = Pages.create_page(page_params("Other", nil), c.user)

      update =
        case unquote(save) do
          :params -> fn -> Pages.update_page(child.id, %{parent_id: other.id}, c.user) end
          :changeset -> fn -> child |> Page.changeset(%{parent_id: other.id}, c.user) |> Pages.update_page(c.user) end
        end

      delete = start_paused(:page_read, fn -> Pages.delete_page(c.page.id, c.user) end)
      move = Task.async(update)
      settle(move)
      resume(delete, :page_read)

      assert {:ok, _} = Task.await(delete, 10_000)
      assert {:ok, %{parent_id: parent_id}} = Task.await(move, 10_000)
      assert parent_id == other.id
      assert Repo.get!(Page, c.page.id).deleted_at
    end
  end

  for mode <- [:legacy, :groups] do
    @tag mode: mode
    test "a revision that puts a page back under another waits for a delete the same way (#{mode})", c do
      {:ok, child} = Pages.create_page(page_params("Child", c.page.id), c.user)
      {:ok, other} = Pages.create_page(page_params("Other", nil), c.user)
      {:ok, _} = Pages.update_page(child.id, %{parent_id: other.id}, c.user)

      delete = start_paused(:page_read, fn -> Pages.delete_page(other.id, c.user) end)
      restore = Task.async(fn -> Revisions.set_entry_to_revision(Page, child.id, 0, c.user) end)
      settle(restore)
      resume(delete, :page_read)

      assert {:ok, _} = Task.await(delete, 10_000)
      assert {:ok, _} = Task.await(restore, 10_000)
      assert Repo.get!(Page, child.id).parent_id == c.page.id
      assert active(child) == [0]
    end
  end

  for mode <- [:legacy, :groups], work <- [:undo_move, :undo_create, :apply_move] do
    # As the move above, for what a proposal and its undo write
    @tag mode: mode
    test "a proposal waits for the delete of a page it works under without holding a page (#{mode}, #{work})", c do
      {:ok, child} = Pages.create_page(page_params("Child", c.page.id), c.user)
      {:ok, other} = Pages.create_page(page_params("Other", nil), c.user)
      move = &%SetFields{target: {Page, child.id}, fields: %{parent_id: &1.id}}
      status = &Repo.get!(Record, &1.id).status

      {proposal, deleted, write} =
        case unquote(work) do
          :undo_move ->
            proposal = applied!([move.(other)], c.user)
            {proposal, other, fn -> Proposals.undo(proposal.id, c.user) end}

          :undo_create ->
            fields = Map.take(page_params("New", c.page.id), [:title, :uri, :language, :template, :parent_id])
            proposal = applied!([%CreateEntry{schema: Page, ref: "new", fields: fields}], c.user)
            {proposal, c.page, fn -> Proposals.undo(proposal.id, c.user) end}

          :apply_move ->
            proposal = approved!([move.(other)], c.user)
            {proposal, c.page, fn -> Proposals.apply(proposal.id, proposal.version, c.user) end}
        end

      delete = start_paused(:page_read, fn -> Pages.delete_page(deleted.id, c.user) end)
      written = Task.async(write)
      settle(written)
      resume(delete, :page_read)

      assert {:ok, _} = Task.await(delete, 10_000)
      assert {:ok, _} = Task.await(written, 10_000)
      assert Repo.get!(Page, deleted.id).deleted_at
      assert status.(proposal) == if(unquote(work) == :apply_move, do: "applied", else: "undone")

      # Where it was before the proposal, or where the proposal puts it
      parent = if unquote(work) == :apply_move, do: other, else: c.page
      assert Repo.get!(Page, child.id).parent_id == parent.id
    end
  end

  for mode <- [:legacy, :groups], work <- [:import, :recovery] do
    @tag mode: mode
    test "an import that moves a page waits for a delete the same way (#{mode}, #{work})", c do
      {:ok, child} = Pages.create_page(page_params("Child", c.page.id), c.user)
      {:ok, other} = Pages.create_page(page_params("Other", nil), c.user)
      {:ok, above} = Pages.create_page(page_params("Above", nil), c.user)
      {:ok, _} = Pages.update_page(c.page.id, %{parent_id: above.id}, c.user)
      {:ok, source} = Pages.create_page(page_params("Source", other.id), c.user)
      plan = import_plan!(source, child, c.user)

      {deleted, write, parent} =
        case unquote(work) do
          # The page above the one it is moved from
          :import ->
            {above, fn -> Transfer.apply(plan, c.user) end, other}

          :recovery ->
            {:ok, receipt} = Transfer.apply(plan, c.user)
            assert Repo.get!(Page, child.id).parent_id == other.id
            {other, fn -> Transfer.restore(receipt.id, c.user) end, c.page}
        end

      delete = start_paused(:page_read, fn -> Pages.delete_page(deleted.id, c.user) end)
      written = Task.async(write)
      settle(written)
      resume(delete, :page_read)

      assert {:ok, _} = Task.await(delete, 10_000)
      assert {:ok, _} = Task.await(written, 10_000)
      assert Repo.get!(Page, deleted.id).deleted_at
      assert Repo.get!(Page, child.id).parent_id == parent.id
    end
  end

  for mode <- [:legacy, :groups] do
    describe "the sweep, when a page changes after it found it due (#{mode})" do
      @describetag mode: mode

      setup c do
        {1, _} =
          Repo.update_all(from(p in Page, where: p.id == ^c.page.id), set: [status: :pending, publish_at: at(-3600)])

        :ok
      end

      test "leaves one moved to later", c do
        sweep = start_paused(:page_read, fn -> Publisher.sweep() end)
        later = at(7 * 86_400)
        {:ok, _} = manual(fn -> Pages.update_page(c.page.id, %{publish_at: later}, c.user) end)
        resume(sweep, :page_read)

        assert Task.await(sweep, 10_000) == []
        assert %{status: :pending, publish_at: ^later} = Repo.get!(Page, c.page.id)
      end

      test "leaves one set back to draft", c do
        sweep = start_paused(:page_read, fn -> Publisher.sweep() end)
        {:ok, _} = manual(fn -> Pages.update_page(c.page.id, %{status: :draft, publish_at: nil}, c.user) end)
        resume(sweep, :page_read)

        assert Task.await(sweep, 10_000) == []
        assert %{status: :draft} = Repo.get!(Page, c.page.id)
      end

      test "publishes one that stands", c do
        sweep = start_paused(:page_read, fn -> Publisher.sweep() end)
        resume(sweep, :page_read)

        assert [%{action: :publish, result: :ok}] = Task.await(sweep, 10_000)
        assert %{status: :published} = Repo.get!(Page, c.page.id)
      end
    end
  end

  defp page_params(title, parent_id) do
    uri = String.downcase(title)
    Factory.params_for(:page, title: title, uri: uri, parent_id: parent_id, vars: [], status: :draft)
  end

  defp untimed_page(id), do: UntimedPage |> Repo.get!(id) |> Repo.preload(:vars)

  defp untimed_changeset(page, rows),
    do: page |> Ecto.Changeset.cast(%{vars: rows.(page.vars)}, []) |> Ecto.Changeset.cast_assoc(:vars)

  defp update_untimed(changeset),
    do: Mutations.update_with_changeset(UntimedPage, changeset, :system, nil, &{:ok, &1}, [])

  for mode <- [:legacy, :groups] do
    describe "a scheduled publish or expiry whose page changes after its job read it (#{mode})" do
      @describetag mode: mode

      test "a publish moved to later waits for its new date", c do
        job = due_date_job(c, %{status: :pending, publish_at: at(3600)}, publish_at: at(-1))
        publish = start_paused(:page_read, fn -> EntryPublisher.perform(job) end)
        later = at(7 * 86_400)
        {:ok, _} = manual(fn -> Pages.update_page(c.page.id, %{publish_at: later}, c.user) end)
        resume(publish, :page_read)

        assert :ok = Task.await(publish, 10_000)
        assert %{status: :pending, publish_at: ^later} = Repo.get!(Page, c.page.id)
        assert [%{args: %{"status" => "published"}, scheduled_at: at}] = waiting_jobs(c.page)
        assert DateTime.truncate(at, :second) == later
      end

      test "a publish whose page is a draft again does nothing", c do
        job = due_date_job(c, %{status: :pending, publish_at: at(3600)}, publish_at: at(-1))
        publish = start_paused(:page_read, fn -> EntryPublisher.perform(job) end)
        {:ok, _} = manual(fn -> Pages.update_page(c.page.id, %{status: :draft, publish_at: nil}, c.user) end)
        resume(publish, :page_read)

        assert :ok = Task.await(publish, 10_000)
        assert %{status: :draft, publish_at: nil} = Repo.get!(Page, c.page.id)
      end

      # The other way round: the job waits for a save that has the page
      test "a publish that waits for the save that moves it does nothing", c do
        job = due_date_job(c, %{status: :pending, publish_at: at(3600)}, publish_at: at(-1))
        later = at(7 * 86_400)

        manual(fn ->
          move = start_paused(:page_written, fn -> Pages.update_page(c.page.id, %{publish_at: later}, c.user) end)
          publish = start(fn -> EntryPublisher.perform(job) end)
          settle(publish)
          resume(move, :page_written)

          assert {:ok, _} = Task.await(move, 10_000)
          assert :ok = Task.await(publish, 10_000)
        end)

        assert %{status: :pending, publish_at: ^later} = Repo.get!(Page, c.page.id)
        assert [%{args: %{"status" => "published"}}] = waiting_jobs(c.page)
      end

      test "an expiry moved to later leaves the page published", c do
        job = due_date_job(c, %{status: :published, unpublish_at: at(3600)}, unpublish_at: at(-1))
        expiry = start_paused(:page_read, fn -> EntryPublisher.perform(job) end)
        later = at(7 * 86_400)
        {:ok, _} = manual(fn -> Pages.update_page(c.page.id, %{unpublish_at: later}, c.user) end)
        resume(expiry, :page_read)

        assert :ok = Task.await(expiry, 10_000)
        assert %{status: :published, unpublish_at: ^later} = Repo.get!(Page, c.page.id)
        assert [%{args: %{"status" => "disabled"}}] = waiting_jobs(c.page)
      end

      test "a publish whose date stands is carried out", c do
        job = due_date_job(c, %{status: :pending, publish_at: at(3600)}, publish_at: at(-1))
        publish = start_paused(:page_read, fn -> EntryPublisher.perform(job) end)
        resume(publish, :page_read)

        assert :ok = Task.await(publish, 10_000)
        assert %{status: :published} = Repo.get!(Page, c.page.id)
        assert %{status: :published} = active_entry(c.page)
      end
    end

    describe "deleting a scheduled job whose schedule changes meanwhile (#{mode})" do
      @describetag mode: mode

      test "leaves the revision's new schedule", c do
        {:ok, job} = manual(fn -> Publisher.schedule_revision(Page, c.page.id, 0, at(3600), c.user) end)
        delete = start_paused(:job_checked, fn -> Publisher.delete_job(job.id, c.user) end)
        {:ok, moved} = manual(fn -> Publisher.schedule_revision(Page, c.page.id, 0, at(7200), c.user) end)
        resume(delete, :job_checked)

        assert {1, _} = Task.await(delete, 10_000)
        assert Repo.get!(Oban.Job, moved.id).state == "scheduled"
        assert scheduled(c.page) == [0]
        assert {0, _} = Revisions.purge_revisions(Page, c.page.id, c.user)
      end

      test "leaves the entry's new date", c do
        params = %{status: :pending, publish_at: at(3600)}
        {:ok, _} = manual(fn -> Pages.update_page(c.page.id, params, c.user) end)
        [job] = waiting_jobs(c.page)

        later = at(7200)

        manual(fn ->
          delete = start_paused(:page_read, fn -> Publisher.delete_job(job.id, c.user) end)
          move = start(fn -> Pages.update_page(c.page.id, %{publish_at: later}, c.user) end)
          settle(move)
          resume(delete, :page_read)

          assert {_, _} = Task.await(delete, 10_000)
          assert {:ok, _} = Task.await(move, 10_000)
        end)

        # The date the editor set last, with a job for it
        assert %{publish_at: ^later} = Repo.get!(Page, c.page.id)
        assert [%{args: %{"status" => "published"}}] = waiting_jobs(c.page)
      end
    end
  end

  # The content of `source`, its parent too, written over `target`
  defp import_plan!(source, target, user) do
    {:ok, exported} = Transfer.export([%{schema: Page, id: source.id}], user, media: false)
    {:ok, archive} = Transfer.read(exported.binary)
    [%{"key" => key}] = archive.bundle["entries"]
    [{parent, _}] = Map.to_list(archive.bundle["dependencies"])

    into = %{
      "mode" => "update",
      "id" => target.id,
      "publication" => "preserve",
      "attributes" => %{"uri" => target.uri}
    }

    {:ok, %{problems: []} = plan} =
      Transfer.preview(archive, %{key => into}, user, dependencies: %{parent => source.parent_id})

    plan
  end

  defp approved!(operations, user) do
    {:ok, %{problems: []} = proposal} = Proposals.propose(operations, user)
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, user)
    proposal
  end

  defp applied!(operations, user) do
    proposal = approved!(operations, user)
    {:ok, _} = Proposals.apply(proposal.id, proposal.version, user)
    proposal
  end

  # What pauses a process waiting for `point`, once the query has run
  defp pause_point(%{source: "revisions", query: "SELECT" <> _}), do: :revision_read
  defp pause_point(%{source: "oban_jobs", query: "SELECT" <> _}), do: :job_checked
  # The entry's identifier is read right after the entry is written
  defp pause_point(%{source: "content_identifiers", query: "SELECT" <> _}), do: :page_written
  defp pause_point(%{source: "pages", query: "SELECT" <> _}), do: :page_read
  defp pause_point(_metadata), do: nil

  # `fun` in a task of its own, stopped at `point`
  defp start_paused(point, fun) do
    test = self()

    task =
      start(fn ->
        Process.put(@handler, {test, point})
        fun.()
      end)

    assert_receive {:paused, ^point, _pid}, 10_000
    task
  end

  # `fun` in a task of its own, which queues its jobs inside `manual/1` too
  defp start(fun) do
    mode = Process.get(:oban_testing)

    Task.async(fn ->
      if mode, do: Process.put(:oban_testing, mode)
      fun.()
    end)
  end

  defp resume(task, point), do: send(task.pid, {:resume, point})

  # Lets `task` finish, or reach the lock another process holds: it may do
  # either, and the test holds for both
  defp settle(task) do
    pid = task.pid

    Enum.find_value(1..200, fn _ ->
      if not Process.alive?(pid) or waiting_for_lock?(), do: true, else: Process.sleep(25) && nil
    end) || flunk("The other write neither finished nor waited for a lock")
  end

  defp waiting_for_lock? do
    Repo.query!("SELECT 1 FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'").rows !=
      []
  end

  # Revision 0 of `page`, scheduled, and its job once its time has come
  defp due_job(page, user, args \\ %{}) do
    {:ok, job} = manual(fn -> Publisher.schedule_revision(Page, page.id, 0, at(3600), user) end)
    due = [args: Map.merge(job.args, args), scheduled_at: at(-1)]
    {1, _} = Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), [set: due], prefix: "public")
    Brando.Repo.get!(Oban.Job, job.id)
  end

  # The page with `params` saved, and the job they queued once `due` has come
  defp due_date_job(c, params, due) do
    {:ok, _} = manual(fn -> Pages.update_page(c.page.id, params, c.user) end)
    {1, _} = Repo.update_all(from(p in Page, where: p.id == ^c.page.id), set: due)
    [job] = waiting_jobs(c.page)
    job
  end

  defp waiting_jobs(page) do
    Brando.Repo.all(
      from j in Oban.Job,
        where: j.worker == "Brando.Worker.EntryPublisher" and j.state == "scheduled",
        where: fragment("(?->>'id')::int", j.args) == ^page.id,
        order_by: j.id
    )
  end

  defp active_entry(page) do
    {:ok, {_, {_, entry}}} = Revisions.get_active_revision(Page, page.id)
    entry
  end

  defp identifier(page) do
    {:ok, identifier} = Brando.Content.get_identifier(Page, page)
    identifier
  end

  defp manual(fun), do: Oban.Testing.with_testing_mode(:manual, fun)
  defp at(seconds), do: DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.truncate(:second)
  defp title(%{prefix: prefix, page: page}), do: Repo.get!(Page, page.id, prefix: prefix).title
  defp title(page), do: Repo.get!(Page, page.id).title

  defp active(page), do: numbers(from r in Revision, where: r.active and r.entry_id == ^page.id)
  defp scheduled(page), do: numbers(from r in Revision, where: r.scheduled and r.entry_id == ^page.id)

  defp numbers(query),
    do:
      Brando.Repo.all(from r in query, where: r.entry_type == ^to_string(Page), order_by: r.revision, select: r.revision)
end
