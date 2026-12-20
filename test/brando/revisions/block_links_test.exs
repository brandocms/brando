defmodule Brando.Revisions.BlockLinksTest do
  use Brando.ConnCase, async: true

  alias Brando.Content.Block
  alias Brando.Factory
  alias Brando.Revisions
  alias Brando.SyncTest.Article

  setup do
    %{user: Factory.insert(:random_user)}
  end

  defp article(user, count) do
    Repo.insert!(%Article{
      title: "Article",
      slug: "links-#{System.unique_integer([:positive])}",
      creator_id: user.id,
      language: :en,
      status: :published,
      entry_blocks: for(n <- 1..count, do: link(Article.Blocks, n, user)),
      entry_notes: [link(Article.Notes, 0, user)]
    })
    |> Repo.preload(Brando.Blueprint.preloads_for(Article), force: true)
  end

  defp link(schema, sequence, user) do
    block = %Block{uid: Brando.Utils.generate_uid(), type: :container, source: schema, creator_id: user.id}
    struct!(schema, sequence: sequence, block: block)
  end

  defp links(article) do
    for schema <- [Article.Blocks, Article.Notes] do
      Repo.all(
        from l in schema,
          where: l.entry_id == ^article.id,
          order_by: [l.sequence, l.id],
          select: {l.id, l.block_id, l.sequence}
      )
    end
  end

  test "queries stay flat as the number of present or detached roots grows", %{user: user} do
    counts = restore_counts(user, 3)
    assert Enum.all?(counts, &(&1 > 0))
    assert restore_counts(user, 12) == counts
  end

  defp restore_counts(user, count) do
    article = article(user, count)
    expected = links(article)
    {:ok, revision} = Revisions.create_revision(article, user, false)
    Brando.OldRevisions.forget_block_identity!(article, revision.revision)

    for detached <- [[], tl(article.entry_blocks), article.entry_blocks ++ article.entry_notes] do
      Enum.each(detached, &Repo.delete!/1)
      queries = measure_restore(article, revision, user)
      assert links(article) == expected
      queries
    end
  end

  # Include the preloads, so reloading once per root would fail this too.
  defp measure_restore(article, revision, user) do
    handler = make_ref()
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    counter = :counters.new(1, [])
    :ok = :telemetry.attach(handler, event, &__MODULE__.count_query/4, {self(), counter})

    try do
      assert {:ok, _} = Revisions.set_entry_to_revision(Article, article.id, revision.revision, user)
      :counters.get(counter, 1)
    after
      :telemetry.detach(handler)
    end
  end

  def count_query(_, _, meta, {test, counter}) do
    if self() == test and meta[:source] in ["synctest_articles_blocks", "synctest_articles_notes", "content_blocks"],
      do: :counters.add(counter, 1, 1)
  end

  test "checks repeated ids after earlier inserts and reports the first missing block in snapshot order", %{user: user} do
    article = article(user, 3)
    [link, gone, last] = article.entry_blocks
    [reused] = article(user, 1).entry_blocks

    # Unsaved links and ids already held by another entry need no relinking.
    # The second occurrence of link.id only needs it if the first insert lost a conflict.
    snapshot = [%{gone | id: nil}, %{gone | id: reused.id}, link, %{gone | id: link.id}, last, gone]
    {:ok, revision} = Revisions.create_revision(%{article | entry_blocks: snapshot}, user, false)
    Repo.delete!(link)
    Repo.delete!(gone.block)
    Repo.delete!(last.block)

    assert Revisions.set_entry_to_revision(Article, article.id, revision.revision, user) ==
             {:error, {:revision, {:missing_block, last.block_id}}}

    # The same entry/block pair now has a different link id.
    Repo.insert!(%Article.Blocks{entry_id: article.id, block_id: link.block_id, sequence: 0})

    assert Revisions.set_entry_to_revision(Article, article.id, revision.revision, user) ==
             {:error, {:revision, {:missing_block, gone.block_id}}}
  end

  test "a missing block in the second field rolls back links restored in the first", %{user: user} do
    article = article(user, 2)
    {:ok, revision} = Revisions.create_revision(article, user, false)
    Enum.each(article.entry_blocks, &Repo.delete!/1)
    [note] = article.entry_notes
    Repo.delete!(note.block)

    assert Revisions.set_entry_to_revision(Article, article.id, revision.revision, user) ==
             {:error, {:revision, {:missing_block, note.block_id}}}

    assert links(article) == [[], []]
  end
end
