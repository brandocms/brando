defmodule BrandoAdmin.WhoseUnsavedWorkTest do
  # What is on an editor's screen can be a colleague's, or from another tab, and isn't saved.
  # The status says whose it is.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, type: 3]
  import Brando.TwoArticleEditors

  alias Brando.EditSession

  setup :two_editors

  defp says?(view, text), do: has_element?(view, "#article_form-save-state .draft-save-label", text)

  # Also to who hears it, or points at it
  defp says_whose?(view, text) do
    status = ~s(#article_form-save-state[data-tooltip="#{text}"] [data-testid=draft-status])
    says?(view, text) and has_element?(view, status, text)
  end

  test "the status says whose unsaved work there is, until it is saved", c do
    await(fn -> has_element?(c.b, ".page-presences [data-follow-user]") end)
    assert says?(c.b, "Saved ")
    type(c.a, "one", "<p>By Ann</p>")
    await(fn -> says?(c.a, "Unsaved changes") end)
    await(fn -> says_whose?(c.b, "#{c.ann.name} has unsaved changes") end)

    # One's own comes first
    type(c.b, "two", "<p>By Bob</p>")
    for view <- [c.a, c.b], do: await(fn -> says?(view, "Unsaved changes") end)
    save(c.b)
    for view <- [c.a, c.b], do: await(fn -> says?(view, "Saved ") end)

    # It is there, and hers, also when she has left
    type(c.a, "one", "<p>By Ann again</p>")
    await(fn -> says_whose?(c.b, "#{c.ann.name} has unsaved changes") end)
    kill_live(c.a)
    settle(c.b)
    assert says_whose?(c.b, "#{c.ann.name} has unsaved changes")

    # And to who comes later
    late = open(c.bob_conn, c.article)
    await(fn -> says?(late, "has unsaved changes") end)

    # A session that begins again has it from the pages that are left
    ref = EditSession.ref_for(c.article)
    old = EditSession.whereis(ref)
    Process.exit(old, :kill)
    await(fn -> EditSession.whereis(ref) not in [nil, old] end)
    settle(c.b)
    assert says_whose?(c.b, "#{c.ann.name} has unsaved changes")
  end

  test "a tab that only shows says that it is the other tab's", c do
    type(c.a, "one", "<p>By Ann</p>")
    shows = open(c.conn, c.article)
    await(fn -> has_element?(shows, "[data-testid=tab-notice]") end)
    await(fn -> says_whose?(shows, "Unsaved changes in the other tab") end)
    save(c.a)
    await(fn -> says?(shows, "Saved ") end)
  end
end
