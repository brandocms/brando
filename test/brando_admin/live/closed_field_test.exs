defmodule BrandoAdmin.ClosedFieldTest do
  # A block field whose edit session can't be joined takes nothing, and says so
  # (`BlockField.without_session/2`).
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.EditSessionRejoin, only: [let_in: 1, shut_out: 2]
  import Brando.TwoArticleEditors

  alias Brando.EditSession

  @closed "[data-testid=blocks-closed]"

  # The block fields are drawn anew
  defp activate(c, number) do
    drawer(c.a, "activate_revision", %{"value" => number})
    await(fn -> not has_element?(c.a, "#block-field-blocks") end)
    await(fn -> has_element?(c.a, "#entry_block_form-two") end)
  end

  # What the page was asked for so far
  defp drain(%{proxy: {ref, _topic, _pid}} = view) do
    receive do
      {^ref, {:push_event, "b:recovery", %{release: true}}} -> drain(view)
    after
      0 -> :ok
    end
  end

  defp closed_fields(view) do
    test = self()
    in_form(view, &tap(&1, fn assigns -> send(test, {:closed, assigns.closed_fields}) end))
    assert_receive {:closed, fields}
    fields
  end

  describe "in an article" do
    setup :two_editors

    test "a field that is drawn anew and gets in is no longer closed to the form", c do
      number = revision!(c.article, c.ann)
      refusing = shut_out(EditSession.ref_for(c.article), [c.a, c.b])
      await(fn -> has_element?(c.a, @closed) end)
      assert closed_fields(c.a) == [:blocks]
      let_in(refusing)

      activate(c, number)
      refute has_element?(c.a, @closed)
      assert closed_fields(c.a) == []
      drain(c.a)

      # The page isn't asked for everything again with each key
      type(c.a, "two", "<p>Typed</p>")
      await(fn -> unsaved(c.article, "two") == [c.ann.id] end)
      assert shown_text(c.a, "two") == "<p>Typed</p>"
      refute_push_event(c.a, "b:recovery", %{release: true}, 0)
    end

    test "a field that is drawn anew and doesn't get in either is closed once", c do
      number = revision!(c.article, c.ann)
      refusing = shut_out(EditSession.ref_for(c.article), [c.a, c.b])
      await(fn -> has_element?(c.a, @closed) end)
      activate(c, number)
      await(fn -> has_element?(c.a, @closed) end)
      let_in(refusing)

      save(c.a)
      refute has_element?(c.a, @closed)
      assert closed_fields(c.a) == []
    end
  end
end
