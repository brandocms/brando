defmodule BrandoAdmin.ReleaseChangesCommitTest do
  # A real checkout timeout and a reader outside the apply's transaction.
  # Not async: switches the repo to a private committed database.
  use ExUnit.Case, async: false

  @moduletag :capture_log
  @moduletag :tmp_dir

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.{Block, DefinitionApply, Definitions, Module, Var}
  alias Brando.Content.Definition.{Drops, Plan}
  alias Brando.Content.Definitions.Release
  alias Brando.Content.Definitions.Release.Batches
  alias Brando.{Factory, ProposalFixtures, Repo}
  alias Brando.Test.{Committed, Support}
  alias BrandoAdmin.Content.ReleaseChangesLive, as: Live
  alias Ecto.Changeset

  setup_all do
    Committed.template()
  end

  setup %{template: template, tmp_dir: path} do
    :ok = Committed.start(template)
    Support.put_test_env(:authorization_mode, :legacy)
    Support.put_test_env(:tenancy_mode, :none)
    user = Factory.insert(:random_user, config: %Brando.Users.UserConfig{})
    earlier = ProposalFixtures.module!(user, "Earlier", "<p>old</p>", [])
    local = ProposalFixtures.module!(user, "Local", "<p>old</p>", [])
    rename = with_var(user, "Rename")
    drop = with_var(user, "Drop")
    modules = [earlier, local, rename, drop]
    path = Path.join(path, "release")
    {:ok, _} = Definitions.export(path, user, uids: Enum.map(modules, & &1.uid))
    File.rm!(Path.join(path, "modules.lock.json"))
    Support.put_test_env(Definitions, release_path: path)
    {:ok, %{adopted: 4}} = Release.plan(user: user.id)

    for {module, name} <- [{earlier, "earlier"}, {local, "local"}] do
      module |> Changeset.change(code: "<p>local</p>") |> Repo.update!()
      File.write!(Path.join(path, "content/#{name}.liquid"), "<p>release</p>")
    end

    {:ok, kept} = Release.keep_here(earlier.uid, user: user.id)
    file = Path.join(path, "content/rename.exs")

    renamed =
      String.replace(
        File.read!(file),
        ~s(var "wide", "boolean" do\n),
        ~s(var "full", "boolean" do\n      renamed_from "wide"\n)
      )

    File.write!(file, renamed)
    file = Path.join(path, "content/drop.exs")
    File.write!(file, Regex.replace(~r/\n    var "wide", "boolean" do\n.*?\n    end\n/s, File.read!(file), "\n"))

    %{
      user: user,
      local: local,
      earlier: kept,
      rename: rename,
      drop: drop,
      moved: block(user, rename),
      dropped: block(user, drop)
    }
  end

  test "a keep, rename and drop commit together, and Revert leaves the keep alone", c do
    socket = c |> confirm() |> click("apply")
    refute socket.assigns.confirm?
    assert_receive {:definitions_applied, nil}
    assert_committed(c)

    batch = Batches.pending()
    assert {:ok, %{reverted: [restored]}} = Batches.revert(batch, c.user)
    assert restored.uid == c.drop.uid
    assert var(c.dropped, "wide")
    assert conflicts(c) == []
    assert kept_ids(c.earlier.uid) == [c.earlier.id]
    assert [_] = kept_ids(c.local.uid)
  end

  test "retrying a committed drop without its acknowledgement preserves Revert, even with a keep left", c do
    socket = confirm(c)
    opts = [user: c.user.id]
    selection = [c.rename.uid, c.drop.uid]
    assert {:ok, %{batch_id: batch_id}} = Release.apply_review(selection, [drop: socket.assigns.drop.digest] ++ opts)
    assert Drops.blocks(batch_id) == 1

    # The same selection after a lost reply, or after another operator applied it.
    assert {:ok, nil} = Release.apply_review(selection, opts)
    assert Batches.pending().batch_id == batch_id
    assert Drops.blocks(batch_id) == 1

    item = Enum.find(socket.assigns.report.items, &(&1.uid == c.local.uid))
    assert {:ok, nil} = Release.apply_review(selection, [keep: %{item.uid => Plan.keep_version(item)}] ++ opts)
    assert [_] = kept_ids(c.local.uid)
    assert Batches.pending().batch_id == batch_id
    assert {:ok, _} = Batches.revert(Batches.pending(), c.user)
    assert var(c.dropped, "wide").value_boolean
  end

  test "a reviewed drop is refused when someone else applied the definitions without it", c do
    with_keep = confirm(c)

    socket =
      with_keep
      |> click("close_confirm")
      |> click("toggle_row", %{"uid" => c.local.uid})
      |> click("open_confirm")
      |> click("toggle_drop")

    assert socket.assigns.drop?
    assert socket.assigns.selected == MapSet.new([c.rename.uid, c.drop.uid])
    other = Factory.insert(:random_user)
    assert {:ok, %{batch_id: batch_id}} = Release.apply_review([c.rename.uid, c.drop.uid], user: other.id)

    failed = click(socket, "apply")
    assert failed.assigns.confirm?
    assert failed.assigns.confirm_error =~ "review it again"
    refute failed.assigns.drop?

    assert click(with_keep, "apply").assigns.confirm_error =~ "review it again"
    assert kept_ids(c.local.uid) == []
    assert Batches.pending().batch_id == batch_id
    assert var(c.dropped, "wide").value_boolean
    assert Drops.blocks(batch_id) == 0
  end

  test "Use release refuses a decision another operator kept before the notification arrives", c do
    c.rename |> Changeset.change(code: "<p>here</p>") |> Repo.update!()
    socket = c |> mount() |> click("choose", %{"uid" => c.rename.uid, "choice" => "release"}) |> click("open_confirm")
    assert socket.assigns.choices[c.rename.uid] == "release"
    other = Factory.insert(:random_user)
    {:ok, kept} = Release.keep_here(c.rename.uid, user: other.id)
    assert_receive {:definitions_changed, nil}

    failed = click(socket, "apply")
    assert Repo.get!(Module, c.rename.id).code == "<p>here</p>"
    assert kept_ids(c.rename.uid) == [kept.id]
    assert kept_ids(c.local.uid) == []
    assert failed.assigns.confirm_error =~ "Rename"
    refute failed.assigns.confirm_error =~ c.rename.uid
    refute Batches.pending()
  end

  for code <- ~w(40P01 40001) do
    test "a concurrent save (#{code}) clears consent even for the same keys", c do
      socket = confirm(c)
      block(c.user, c.drop)
      trigger("content_definition_drops", "RAISE SQLSTATE '#{unquote(code)}';")
      failed = click(socket, "apply")
      assert failed.assigns.confirm_error =~ "An editor saved"
      assert failed.assigns.drop.blocks == 2
      refute failed.assigns.drop?
      refute Batches.pending()
    end
  end

  test "a planning failure before the write can be retried", c do
    socket = confirm(c)
    assert socket.assigns.drop.blocks == 1
    block(c.user, c.drop)
    Committed.Repo.query!("ALTER TABLE content_definition_applies RENAME TO unavailable_applies")
    failed = click(socket, "apply")
    Committed.Repo.query!("ALTER TABLE unavailable_applies RENAME TO content_definition_applies")
    assert failed.assigns.confirm_error =~ "nothing was applied"
    refute failed.assigns.drop?
    refute failed.assigns.drop
    refute click(failed, "toggle_drop").assigns.drop?
    refute Batches.pending()
    reopened = failed |> click("close_confirm") |> click("open_confirm")
    assert reopened.assigns.drop.blocks == 2
    refute reopened.assigns.drop?
    refute click(reopened, "apply").assigns.confirm?
    assert var(c.dropped, "wide").value_boolean
    assert Batches.pending()
  end

  test "a later render status read can fail without crashing or settling the batch", c do
    applied = c |> confirm() |> click("apply")
    batch = Batches.pending()
    Repo.insert!(%Oban.Job{worker: "Brando.Worker.EntryRenderer", args: %{}, meta: %{"brando_runs" => [batch.run_id]}})
    {:noreply, waiting} = Live.handle_info({:definitions_applied, nil}, applied)
    assert waiting.assigns.renders.pending > 0
    Committed.Repo.query!("ALTER TABLE oban_jobs RENAME TO unavailable_jobs")
    assert {:noreply, failed} = Live.handle_info(:tick, waiting)
    Committed.Repo.query!("ALTER TABLE unavailable_jobs RENAME TO oban_jobs")
    assert failed.assigns.flash["error"] =~ "Reload"
    refute failed.assigns.tick
    assert Batches.pending().batch_id == batch.batch_id
    assert_committed(c)
  end

  test "a checkout timeout in the drop rolls back the whole click and a retry keeps exactly once", c do
    socket = confirm(c)
    assert socket.assigns.drop.blocks == 1
    second = block(c.user, c.drop)
    before = history()
    stop_supervised!(Committed.Repo)
    start_supervised!({Committed.Repo, timeout: 750})
    # The sequence survives a rollback and proves the timeout reached the write.
    Committed.Repo.query!("CREATE SEQUENCE attempted")
    trigger("content_definition_drops", "PERFORM nextval('attempted'); PERFORM pg_sleep(1.6);")
    failed = click(socket, "apply")

    assert [[true]] = Committed.Repo.query!("SELECT is_called FROM attempted").rows
    assert Task.await(Task.async(&history/0)) == before
    assert conflicts(c) == [c.local.uid]
    refute Batches.pending()
    assert var(c.moved, "wide")
    refute var(c.moved, "full")
    assert var(c.dropped, "wide")
    assert var(second, "wide")
    refute_received {:definitions_applied, _}
    refute_received {:definitions_changed, _}
    assert failed.assigns.confirm_error =~ "nothing was applied"
    refute failed.assigns.drop?
    assert failed.assigns.drop.blocks == 2

    Committed.Repo.query!("DROP TRIGGER fail_write ON content_definition_drops")
    retried = failed |> click("toggle_drop") |> click("apply")
    refute retried.assigns.confirm?
    assert_committed(c)
    refute var(second, "wide")
  end

  test "a notification while confirming cannot transfer a choice to a new conflict", c do
    socket = confirm(c)
    other = Factory.insert(:random_user)
    file = Path.join(Release.path(), "content/local.liquid")
    File.write!(file, "<p>Another release</p>")
    {:ok, kept} = Release.keep_here(c.local.uid, user: other.id)
    File.write!(file, "<p>release</p>")

    assert_receive {:definitions_changed, nil} = changed
    {:noreply, updated} = Live.handle_info(changed, socket)
    assert conflicts(c) == [c.local.uid]
    failed = click(updated, "apply")
    assert failed.assigns.confirm_error =~ "Local"
    refute failed.assigns.confirm_error =~ c.local.uid
    assert kept_ids(c.local.uid) == [kept.id]
    refute Batches.pending()
  end

  test "an error at COMMIT asks the operator to check the plan and clears drop consent", c do
    socket = confirm(c)
    # Outside the transaction callback, the client no longer knows the outcome.
    Committed.Repo.query!("""
    CREATE FUNCTION fail_commit() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE SQLSTATE '40003' USING MESSAGE = 'statement completion unknown';
    END; $$
    """)

    Committed.Repo.query!("""
    CREATE CONSTRAINT TRIGGER fail_commit AFTER INSERT ON content_definition_batches
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION fail_commit()
    """)

    failed = click(socket, "apply")
    assert failed.assigns.confirm_error =~ "Could not confirm"
    assert failed.assigns.confirm_error =~ "check the current plan"
    refute failed.assigns.drop?
    refute failed.assigns.drop
    assert kept_ids(c.earlier.uid) == [c.earlier.id]
    refute_received {:definitions_applied, _}

    Committed.Repo.query!("DROP TRIGGER fail_commit ON content_definition_batches")
    assert failed.assigns.state == :uncertain
    failed |> click("open_confirm") |> click("apply")
    refute Batches.pending()
    assert kept_ids(c.local.uid) == []

    {:noreply, refreshed} = Live.handle_info({:definitions_changed, nil}, failed)
    assert refreshed.assigns.state == :ready
    refute refreshed.assigns.confirm?
    assert refreshed.assigns.choices == %{}
  end

  test "a database failure reading render status after commit leaves the choices and reports success", c do
    socket = confirm(c)
    # The job status query runs after the batch has committed.
    trigger("content_definition_batches", "ALTER TABLE oban_jobs RENAME TO unavailable_jobs;")
    applied = click(socket, "apply")
    Committed.Repo.query!("ALTER TABLE unavailable_jobs RENAME TO oban_jobs")

    assert_committed(c)
    assert_receive {:definitions_applied, nil}
    refute applied.assigns.confirm?
    refute applied.assigns.drop?
    assert applied.assigns.flash["error"] =~ "were applied"
    assert {:noreply, %{assigns: %{batch: %{}, state: :ready}}} = Live.handle_info({:definitions_applied, nil}, applied)
  end

  test "several keeps alone roll back together when the second insert fails", c do
    c.rename |> Changeset.change(code: "<p>here</p>") |> Repo.update!()
    socket = c |> mount() |> choose(c.rename.uid) |> click("toggle_ready") |> click("open_confirm")
    assert socket.assigns.selected == MapSet.new([c.local.uid, c.rename.uid])
    before = history()

    trigger("content_definition_applies", """
    IF (SELECT count(*) FROM content_definition_applies WHERE action = 'kept') > 1 THEN
      RAISE EXCEPTION 'second keep failed';
    END IF;
    """)

    failed = click(socket, "apply")
    assert failed.assigns.confirm_error =~ "nothing was applied"
    assert history() == before
    refute_received {:definitions_changed, _}
    refute_received {:definitions_applied, _}

    Committed.Repo.query!("DROP TRIGGER fail_write ON content_definition_applies")
    refute click(failed, "apply").assigns.confirm?
    assert [_] = kept_ids(c.local.uid)
    assert [_] = kept_ids(c.rename.uid)
    assert conflicts(c) == []
    refute Batches.latest()
    assert_receive {:definitions_changed, nil}
  end

  defp with_var(user, name) do
    ProposalFixtures.module!(user, name, "<p>test</p>",
      vars: [%{type: "boolean", key: "wide", label: "Wide", value_boolean: false}]
    )
  end

  defp block(user, module) do
    block =
      Repo.insert!(%Block{uid: Brando.Utils.generate_uid(), type: :module, module_id: module.id, creator_id: user.id})

    Repo.insert!(%Var{block_id: block.id, key: "wide", type: :boolean, label: %{"en" => "Wide"}, value_boolean: true})
    block
  end

  defp trigger(table, body) do
    Committed.Repo.query!("""
    CREATE FUNCTION fail_write() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      #{body}
      RETURN NEW;
    END; $$
    """)

    Committed.Repo.query!(
      "CREATE TRIGGER fail_write BEFORE INSERT ON #{table} FOR EACH ROW EXECUTE FUNCTION fail_write()"
    )
  end

  defp mount(c) do
    token = Brando.Users.generate_user_session_token(c.user)
    socket = %Phoenix.LiveView.Socket{transport_pid: self(), assigns: %{__changed__: %{}, flash: %{}}}
    {:ok, socket} = Live.mount(%{}, %{"user_token" => token}, socket)
    choose(socket, c.local.uid)
  end

  defp confirm(c) do
    socket = c |> mount() |> click("open_confirm") |> click("toggle_drop")
    assert socket.assigns.drop?
    assert socket.assigns.selected == MapSet.new([c.local.uid, c.rename.uid, c.drop.uid])
    socket
  end

  defp choose(socket, uid), do: click(socket, "choose", %{"uid" => uid, "choice" => "here"})

  defp click(socket, event, params \\ %{}) do
    params =
      if event == "choose" do
        row = Enum.find(socket.assigns.rows, &(&1.uid == params["uid"]))
        Map.put(params, "version", row.choice_version)
      else
        params
      end

    {:noreply, socket} = Oban.Testing.with_testing_mode(:manual, fn -> Live.handle_event(event, params, socket) end)
    socket
  end

  defp history, do: Repo.all(from(a in DefinitionApply, order_by: a.id, select: {a.id, a.uid, a.action}))
  defp kept_ids(uid), do: Repo.all(from(a in DefinitionApply, where: a.uid == ^uid and a.action == :kept, select: a.id))
  defp var(block, key), do: Repo.get_by(Var, block_id: block.id, key: key)

  defp conflicts(c) do
    {:ok, report} = Release.plan(user: c.user.id, adopt: false)
    for item <- report.items, item.action == :conflict, do: item.uid
  end

  defp assert_committed(c) do
    assert var(c.moved, "full").value_boolean
    refute var(c.moved, "wide")
    refute var(c.dropped, "wide")
    assert Repo.get!(Module, c.local.id).code == "<p>local</p>"
    assert kept_ids(c.earlier.uid) == [c.earlier.id]
    assert [id] = kept_ids(c.local.uid)
    batch = Batches.pending()
    refute Repo.get!(DefinitionApply, id).batch_id == batch.batch_id
    # Same PostgreSQL transaction, separate histories.
    assert [[1]] =
             Committed.Repo.query!("SELECT count(DISTINCT xmin::text) FROM content_definition_applies WHERE id > $1", [
               c.earlier.id
             ]).rows

    assert conflicts(c) == []
  end
end
