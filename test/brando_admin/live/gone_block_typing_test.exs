defmodule BrandoAdmin.GoneBlockTypingTest do
  # An editor types in a block that a colleague has just taken out. Nothing takes the text:
  # the block's field has no such block by then, or the session hasn't. The page holds it
  # until it hears that it is stored, so it is asked for it before that can be said, and its
  # editor is offered what has no place (`BlockField.ask_for_typing/1`).
  #
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every open form.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.EntryPlaces, only: [article_with_places: 1, input: 3, session: 1, shown: 2, take_out: 3]

  alias Brando.Test.EditorTab
  alias Brando.Test.EditSessionFlushes

  # The page's own script runs in it (`EditorTab`)
  if !System.find_executable("node") and System.get_env("CI") == nil do
    IO.puts(:stderr, "Skipping #{inspect(__MODULE__)}: it needs Node, which isn't on the path")
    @moduletag skip: "needs Node on the path"
  end

  setup :article_with_places

  setup c do
    path = "/admin/articles/update/#{c.article.id}/places"

    tabs =
      for who <- [:ann, :bob], into: %{} do
        tab = EditorTab.open(c.conns[who], who, "article_form", path)
        Brando.Test.await_selector(tab.view, "[data-block-uid]")
        {who, quiet(tab)}
      end

    %{tabs: tabs}
  end

  # Until neither the page nor the server has more to say
  defp quiet(tab) do
    EditSessionFlushes.flush_all()
    {more?, tab} = EditorTab.hear(tab)
    EditorTab.settle(tab)
    if more?, do: quiet(tab), else: tab
  end

  defp typed(tab, text, opts \\ []) do
    {form, path} = input(tab.html, :block, 0)
    EditorTab.type(tab, form, path, text, opts)
  end

  # Bob types in the first block, which Ann has taken out: his page hasn't drawn that, or
  # it reaches the session before his typing does
  defp typed_in_gone(c, where, text \\ "Typed")

  defp typed_in_gone(%{tabs: %{ann: ann, bob: bob}} = c, :page, text) do
    EditorTab.late(bob, fn ->
      take_out(ann.view, :block, 0)
      :sys.get_state(session(c))
      typed(bob, text, behind: true)
    end)
  end

  defp typed_in_gone(%{tabs: %{ann: ann, bob: bob}} = c, :session, text) do
    session = session(c)
    :sys.suspend(session)
    take_out(ann.view, :block, 0)
    bob = typed(bob, text)
    assert blocks(bob) == [text, "two", "three"]
    :sys.resume(session)
    bob
  end

  defp undo(view), do: view |> with_target(cid_of(view, "#block-field-blocks")) |> render_click("undo_structure", %{})
  defp blocks(tab), do: shown(tab.view, [:block]).block
  defp offered?(tab), do: has_element?(tab.view, "button[phx-click=draft_open]")

  for where <- [:page, :session] do
    test "the text is offered, #{where}", %{tabs: %{ann: ann}} = c do
      bob = c |> typed_in_gone(unquote(where)) |> quiet()
      for tab <- [ann, bob], do: await(fn -> blocks(tab) == ~w(two three) end)
      refute bob.waiting?
      assert offered?(bob)
      assert [draft] = EditSessionFlushes.stored_drafts(c.bob)
      assert %{["blocks", "blocks", "one"] => %{"fields" => [%{"value" => "Typed"}]}} = EditSessionFlushes.edits(draft)
    end

    test "the text is in the block when that is put back before it comes again, #{where}", %{tabs: %{ann: ann}} = c do
      bob = typed_in_gone(c, unquote(where))
      await(fn -> blocks(bob) == ~w(two three) end)
      undo(ann.view)
      # Where the session has turned his typing away, his page can show it by then
      await(fn -> length(blocks(bob)) == 3 end)
      bob = quiet(bob)
      for tab <- [ann, bob], do: await(fn -> blocks(tab) == ~w(Typed two three) end)
      refute bob.waiting?
      refute offered?(bob)
    end
  end

  test "the page is asked again when the block was put back and is taken out again", %{tabs: %{ann: ann}} = c do
    bob = c |> typed_in_gone(:page) |> quiet()
    undo(ann.view)
    await(fn -> blocks(bob) == ~w(one two three) end)
    bob = put_in(c.tabs.bob, quiet(bob)) |> typed_in_gone(:page, "Again") |> quiet()
    refute bob.waiting?
    kept = for draft <- EditSessionFlushes.stored_drafts(c.bob), do: EditSessionFlushes.edits(draft)
    assert inspect(kept) =~ "Again"
  end

  # He goes on typing until his page hears of it, each time in an event of its own, and
  # each is turned away
  for where <- [:page, :session] do
    test "the page is asked once, and the last text is offered, #{where}", %{tabs: %{ann: ann, bob: bob}} = c do
      bob = typed_on(c, bob, ann, unquote(where), ~w(T Ty Typ Typed))
      await(fn -> blocks(bob) == ~w(two three) end)
      EditorTab.settle(bob)
      assert questions() == 1

      bob = quiet(bob)
      refute bob.waiting?
      assert offered?(bob)
      assert [draft] = EditSessionFlushes.stored_drafts(c.bob)
      assert %{["blocks", "blocks", "one"] => %{"fields" => [%{"value" => "Typed"}]}} = EditSessionFlushes.edits(draft)
    end
  end

  defp typed_on(c, bob, ann, :page, texts) do
    EditorTab.late(bob, fn ->
      take_out(ann.view, :block, 0)
      :sys.get_state(session(c))
      Enum.reduce(texts, bob, &typed(&2, &1, behind: true))
    end)
  end

  defp typed_on(c, bob, ann, :session, texts) do
    session = session(c)
    :sys.suspend(session)
    take_out(ann.view, :block, 0)
    bob = Enum.reduce(texts, bob, &typed(&2, &1))
    :sys.resume(session)
    bob
  end

  # What the pages of this test have been asked for, and haven't heard
  defp questions do
    {:messages, messages} = Process.info(self(), :messages)
    Enum.count(messages, &match?({_ref, {:push_event, "b:recovery", %{release: true}}}, &1))
  end
end
