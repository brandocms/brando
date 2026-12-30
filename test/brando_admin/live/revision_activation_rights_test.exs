defmodule BrandoAdmin.RevisionActivationRightsTest do
  # Activating a revision changes the entry: it takes what a save of the same
  # change does, and `restore` too for a type with a trash, which has that
  # permission. A page has a trash and a publishing date, and the article neither.
  # Grouped, one at a time: it takes the authorization lock (Brando.Authorization.Groups.lock!/0),
  # which a test's sandbox transaction holds until the test ends
  use Brando.LiveCase, async: true, group: :shared_locks

  alias Brando.Authorization.Boundary
  alias Brando.Pages.Page
  alias Brando.Publisher
  alias Brando.Revisions
  alias Brando.Revisions.Revision
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.Test.Users
  alias Brando.Worker.EntryPublisher

  @keys %{
    Article => ~w(brando.synctest_articles.read brando.synctest_articles.update brando.synctest_articles.publish),
    Page => ~w(brando.pages.read brando.pages.update brando.pages.publish brando.pages.restore brando.pages.schedule)
  }

  defp put_mode(:legacy), do: :ok

  defp put_mode(:groups) do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    Boundary.put_scope(nil)
  end

  defp superuser, do: Users.insert_user(role: :superuser)

  defp editor(:legacy, _schema), do: Users.insert_user(role: :editor)
  defp editor(:groups, schema), do: member(@keys[schema])

  defp member(keys), do: Users.insert_user(permissions: ["brando.admin.access" | keys])

  # An entry with a revision that says "Then", not active
  defp entry!(schema, creator, status \\ "published")

  defp entry!(Article, creator, status) do
    params = %{title: "Now", slug: "now-#{System.unique_integer([:positive])}", language: "en", status: status}
    {:ok, article} = SyncTest.create_article(params, creator)
    with_revision(article, creator)
  end

  defp entry!(Page, creator, status) do
    uri = "now-#{System.unique_integer([:positive])}"
    page = Factory.insert(:page, creator: creator, title: "Now", uri: uri, status: String.to_existing_atom(status))
    with_revision(page, creator)
  end

  defp with_revision(entry, creator) do
    {:ok, %{revision: number}} = Revisions.create_revision(%{entry | title: "Then"}, creator, false)
    {entry, number}
  end

  defp title(%schema{id: id}), do: Repo.get!(schema, id).title

  defp tomorrow, do: DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()

  defp schedule(%schema{id: id}, number, user) do
    Oban.Testing.with_testing_mode(:manual, fn -> Publisher.schedule_revision(schema, id, number, tomorrow(), user) end)
  end

  defp scheduled?(%schema{id: id}, number),
    do: Repo.get_by!(Revision, entry_type: to_string(schema), entry_id: id, revision: number).scheduled

  # The drawer of the entry's form, as `user` has it open
  defp drawer(%schema{id: id}, user) do
    {path, form} = if schema == Page, do: {"pages", "page_form"}, else: {"articles", "article_form"}
    conn = log_in_user(Phoenix.ConnTest.build_conn(), user)
    {view, _html} = live_form(conn, "/admin/#{path}/update/#{id}", form)
    {view, cid_of(view, "##{form}-revisions-drawer")}
  end

  defp ask({view, drawer}, event, params), do: view |> with_target(drawer) |> render_hook(event, params)

  # Jobs wait instead of running at once, those of the views the test has open too
  defp manual({view, _drawer}, fun) do
    :sys.replace_state(view.pid, fn state ->
      Process.put(:oban_testing, :manual)
      state
    end)

    Oban.Testing.with_testing_mode(:manual, fun)
  end

  # The job, once its time has come
  defp run!(job) do
    job |> Ecto.Changeset.change(scheduled_at: DateTime.utc_now()) |> Repo.update!()
    assert {:ok, _entry} = Oban.Job |> Repo.get!(job.id) |> EntryPublisher.perform()
  end

  for mode <- [:legacy, :groups], schema <- [Page, Article] do
    describe "#{mode}, #{schema |> Module.split() |> List.last()}:" do
      @describetag mode: mode, schema: schema

      setup %{mode: mode, schema: schema} do
        put_mode(mode)
        superuser = superuser()
        %{superuser: superuser, editor: editor(mode, schema)}
      end

      test "a revision is activated", %{schema: schema} = c do
        for user <- [c.superuser, c.editor] do
          {entry, number} = entry!(schema, c.superuser)
          assert {:ok, %{title: "Then"}} = Revisions.set_entry_to_revision(schema, entry.id, number, user)
          assert title(entry) == "Then"
        end
      end

      test "a revision is activated by its schedule, which can be cancelled", %{schema: schema} = c do
        for user <- [c.superuser, c.editor] do
          {entry, number} = entry!(schema, c.superuser)
          assert {:ok, _job} = schedule(entry, number, user)
          assert scheduled?(entry, number)
          assert :ok = Publisher.cancel_scheduled_revision(schema, entry.id, number, user)
          refute scheduled?(entry, number)

          assert {:ok, job} = schedule(entry, number, user)
          assert {1, _} = Publisher.delete_job(job.id, user)
          refute scheduled?(entry, number)

          assert {:ok, job} = schedule(entry, number, user)
          assert title(entry) == "Now"
          run!(job)
          assert title(entry) == "Then"
          refute scheduled?(entry, number)
        end
      end

      test "a revision is scheduled and activated in the drawer", %{schema: schema} = c do
        {entry, number} = entry!(schema, c.superuser)
        drawer = drawer(entry, c.editor)
        manual(drawer, fn -> ask(drawer, "schedule", %{"revision" => number, "publish_at" => tomorrow()}) end)
        assert scheduled?(entry, number)
        ask(drawer, "activate_revision", %{"value" => number})
        assert title(entry) == "Then"
        refute scheduled?(entry, number)
      end

      test "an entry is put back to a copy of it", %{schema: schema} = c do
        {entry, _number} = entry!(schema, c.superuser)
        copy = Map.take(%{entry | title: "Then"}, [:__struct__, :__meta__, :id, :title])
        assert {:ok, _entry} = Revisions.set_entry_to_snapshot(schema, entry.id, copy, c.editor)
        assert title(entry) == "Then"
      end
    end
  end

  describe "groups, without a right the change takes:" do
    setup do
      put_mode(:groups)
      %{superuser: superuser()}
    end

    defp refused!({%schema{id: id} = entry, number}, user) do
      assert {:error, :forbidden} = Revisions.set_entry_to_revision(schema, id, number, user)
      ask(drawer(entry, user), "activate_revision", %{"value" => number})
      assert title(entry) == "Now"
    end

    test "publishing", c do
      user = member(@keys[Article] -- ["brando.synctest_articles.publish"])
      refused!(entry!(Article, c.superuser), user)

      # A draft that stays one is an update
      {draft, number} = entry!(Article, c.superuser, "draft")
      assert {:error, :forbidden} = schedule(draft, number, user)
      assert {:ok, %{title: "Then"}} = Revisions.set_entry_to_revision(Article, draft.id, number, user)
    end

    test "updating", c do
      user = member(@keys[Article] -- ["brando.synctest_articles.update"])
      {article, number} = entry!(Article, c.superuser)
      assert {:error, :forbidden} = Revisions.set_entry_to_revision(Article, article.id, number, user)
      assert {:error, :forbidden} = schedule(article, number, user)
      assert title(article) == "Now"
    end

    # Activating a scheduled revision drops its schedule
    test "scheduling, which only a scheduled revision takes", c do
      user = member(@keys[Page] -- ["brando.pages.schedule"])

      for status <- ["draft", "published"] do
        {page, number} = entry!(Page, c.superuser, status)
        assert {:ok, %{title: "Then"}} = Revisions.set_entry_to_revision(Page, page.id, number, user)
        {page, number} = entry!(Page, c.superuser, status)
        ask(drawer(page, user), "activate_revision", %{"value" => number})
        assert title(page) == "Then"

        {page, number} = entry!(Page, c.superuser, status)
        assert {:ok, _job} = schedule(page, number, c.superuser)
        refused!({page, number}, user)
        assert scheduled?(page, number)
      end
    end

    test "restoring and scheduling, where the type has them", c do
      refused!(entry!(Page, c.superuser), member(@keys[Page] -- ["brando.pages.restore"]))
      {page, number} = entry!(Page, c.superuser)
      assert {:error, :forbidden} = schedule(page, number, member(@keys[Page] -- ["brando.pages.schedule"]))
    end
  end
end
