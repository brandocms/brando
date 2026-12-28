defmodule Brando.Content.Proposals.UndoConcurrencyTest do
  # Undo against an edit, another undo and an apply, on real connections with
  # commits between them: outside the sandbox, so the locks are real.
  # Not async: commits outside the sandbox
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.Receipt
  alias Brando.Content.Proposals.Record
  alias Brando.Content.Proposals.SetFields
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.Test.QueryPause
  alias BrandoIntegration.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @handler __MODULE__

  setup do
    slug = "undo-race-#{System.unique_integer([:positive])}"

    {user, one, two} =
      unboxed(fn ->
        user = Brando.Factory.insert(:random_user, role: :superuser, avatar: nil, config: %Brando.Users.UserConfig{})

        [one, two] =
          for {title, n} <- [{"Before", 1}, {"Second", 2}] do
            {:ok, article} =
              SyncTest.create_article(
                %{title: title, slug: "#{slug}-#{n}", language: "no", status: "published", year: 2000},
                user
              )

            article
          end

        {user, one, two}
      end)

    on_exit(fn ->
      :telemetry.detach(@handler)
      unboxed(fn -> clean_up(user) end)
    end)

    %{user: user, one: one, two: two}
  end

  # What the setup and the test wrote, which no sandbox rolls back
  defp clean_up(user) do
    articles = Repo.all(from(a in Article, where: a.creator_id == ^user.id, select: a.id))
    schema = to_string(Article)

    Repo.query!("DELETE FROM content_identifiers WHERE schema = $1 AND entry_id = ANY($2)", [schema, articles])
    Repo.query!("DELETE FROM search_documents WHERE schema = $1 AND entry_id = ANY($2)", [schema, articles])
    Repo.delete_all(from(r in Receipt, where: r.actor_id == ^user.id))
    Repo.delete_all(from(r in Record, where: r.actor_id == ^user.id))

    Repo.delete_all(
      from(e in Brando.Activity.Event,
        where: e.user_id == ^user.id or e.approver_id == ^user.id or (e.schema == ^schema and e.entry_id in ^articles)
      )
    )

    Repo.delete_all(from(r in Brando.Revisions.Revision, where: r.creator_id == ^user.id))
    Repo.delete_all(from(a in Article, where: a.id in ^articles))
    Repo.delete_all(from(u in Brando.Users.User, where: u.id == ^user.id))
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp propose!(titles, user) do
    operations = for {article, title} <- titles, do: %SetFields{target: {Article, article.id}, fields: %{title: title}}
    {:ok, %{problems: []} = proposal} = Proposals.propose(operations, user)
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, user)
    proposal
  end

  defp apply!(titles, user) do
    proposal = propose!(titles, user)
    {:ok, _} = Proposals.apply(proposal.id, proposal.version, user)
    proposal
  end

  defp title(article), do: unboxed(fn -> Repo.get!(Article, article.id).title end)
  defp status(proposal), do: unboxed(fn -> Repo.get!(Record, proposal.id).status end)

  test "an edit committed before undo has the entry makes undo refuse, and stays", c do
    proposal = unboxed(fn -> apply!([{c.one, "Applied"}], c.user) end)

    {undo, pid} = start_paused(fn -> Proposals.undo(proposal.id, c.user) end, :begin)
    {:ok, _} = unboxed(fn -> SyncTest.update_article(c.one.id, %{title: "After apply"}, c.user) end)
    send(pid, {:resume, :begin})

    assert {:error, message} = Task.await(undo, 10_000)
    assert message =~ "After apply"
    assert title(c.one) == "After apply"
    assert status(proposal) == "applied"
  end

  test "an edit that waits behind undo is there when both are done", c do
    proposal = unboxed(fn -> apply!([{c.one, "Applied"}], c.user) end)

    {undo, pid} = start_paused(fn -> Proposals.undo(proposal.id, c.user) end, :undone)
    edit = Task.async(fn -> unboxed(fn -> SyncTest.update_article(c.one.id, %{title: "Behind undo"}, c.user) end) end)

    refute Task.yield(edit, 500)
    send(pid, {:resume, :undone})

    assert {:ok, _} = Task.await(undo, 10_000)
    assert {:ok, _} = Task.await(edit, 10_000)
    assert title(c.one) == "Behind undo"
    assert status(proposal) == "undone"
  end

  test "an apply of the same entries waits for undo, then finds them changed", c do
    applied = unboxed(fn -> apply!([{c.one, "Applied"}, {c.two, "Applied too"}], c.user) end)
    # Prepared in the other order, against the entries as they are applied
    next = unboxed(fn -> propose!([{c.two, "Next too"}, {c.one, "Next"}], c.user) end)

    {undo, pid} = start_paused(fn -> Proposals.undo(applied.id, c.user) end, :undone)
    apply = Task.async(fn -> unboxed(fn -> Proposals.apply(next.id, next.version, c.user) end) end)

    refute Task.yield(apply, 500)
    send(pid, {:resume, :undone})

    assert {:ok, _} = Task.await(undo, 10_000)
    assert {:error, _} = Task.await(apply, 10_000)
    assert {title(c.one), title(c.two)} == {"Before", "Second"}
    assert {status(applied), status(next)} == {"undone", "approved"}
  end

  test "undo waits for an apply of the same entries, then is refused", c do
    applied = unboxed(fn -> apply!([{c.two, "Applied too"}, {c.one, "Applied"}], c.user) end)
    next = unboxed(fn -> propose!([{c.one, "Next"}, {c.two, "Next too"}], c.user) end)

    {apply, pid} = start_paused(fn -> Proposals.apply(next.id, next.version, c.user) end, :applied)
    undo = Task.async(fn -> unboxed(fn -> Proposals.undo(applied.id, c.user) end) end)

    refute Task.yield(undo, 500)
    send(pid, {:resume, :applied})

    assert {:ok, _} = Task.await(apply, 10_000)
    assert {:error, message} = Task.await(undo, 10_000)
    assert message =~ "Next" and message =~ "Next too"
    assert {title(c.one), title(c.two)} == {"Next", "Next too"}
    assert {status(applied), status(next)} == {"applied", "applied"}
  end

  test "a second undo waits for the first, and says the proposal is undone", c do
    proposal = unboxed(fn -> apply!([{c.one, "Applied"}], c.user) end)
    {first, pid} = start_paused(fn -> Proposals.undo(proposal.id, c.user) end, :undone)
    second = Task.async(fn -> unboxed(fn -> Proposals.undo(proposal.id, c.user) end) end)

    refute Task.yield(second, 500)
    send(pid, {:resume, :undone})

    assert {:ok, _} = Task.await(first, 10_000)
    assert {:error, message} = Task.await(second, 10_000)
    assert message =~ "already"
    assert title(c.one) == "Before"
  end

  test "editors hear of an undo once it is committed", c do
    proposal = unboxed(fn -> apply!([{c.one, "Applied"}], c.user) end)
    Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Tenant.Topic.scoped("brando:mutations:#{inspect(Article)}"))

    {undo, pid} = start_paused(fn -> Proposals.undo(proposal.id, c.user) end, :undone)
    refute_received {:mutation, _, _, _}
    send(pid, {:resume, :undone})

    assert {:ok, _} = Task.await(undo, 10_000)
    id = c.one.id
    assert_received {:mutation, Article, %{id: ^id, title: "Before"}, :updated}
  end

  # `fun` in a task of its own that stops at `point`
  defp start_paused(fun, point) do
    :ok = QueryPause.attach(@handler, Repo.config()[:telemetry_prefix] ++ [:query], &pause_point/1)
    parent = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          Process.put(@handler, {parent, point})
          fun.()
        end)
      end)

    assert_receive {:paused, ^point, pid}, 5_000
    {task, pid}
  end

  defp pause_point(%{query: "begin"}), do: :begin
  # Every entry is put back and every lock held, before the commit
  defp pause_point(%{source: "content_proposal_receipts", query: "UPDATE" <> _}), do: :undone
  defp pause_point(%{source: "content_proposal_receipts", query: "INSERT" <> _}), do: :applied
  defp pause_point(_metadata), do: nil
end
