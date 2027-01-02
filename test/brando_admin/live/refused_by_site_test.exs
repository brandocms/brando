defmodule BrandoAdmin.RefusedBySiteTest do
  # A site's own context can refuse a save for a reason of its own, which the form knows
  # nothing of
  use Brando.LiveCase, async: true

  import Brando.TwoArticleEditors
  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Brando.FrontendEdit
  alias Phoenix.Socket.Broadcast

  setup c do
    Brando.endpoint().subscribe("user:#{c.current_user.id}")
    two_editors(c)
  end

  defp refuse(view), do: in_update(view, fn _changeset -> Repo.rollback(:quota_exceeded) end)
  defp saved(article), do: {Repo.reload!(article).title, article |> stored() |> hd() |> elem(1)}

  test "the form stays open with what was typed, and the next save goes through", c do
    type_title(c.a, "Typed")
    describe(c.a, "one", "Described")
    refuse(c.a)
    {_, log} = with_log(fn -> save(c.a) end)
    assert log =~ "quota_exceeded"
    assert_received %Broadcast{event: "toast", payload: %{payload: text, level: :error}}
    refute text =~ "quota"
    assert {title(c.a), description(c.a, "one")} == {"Typed", "Described"}
    assert saved(c.article) == {"Blocks", nil}

    save(c.a)
    assert saved(c.article) == {"Typed", "Described"}
  end

  test "so does the editor of the published page", c do
    put_test_env(FrontendEdit, enabled: true)
    key = FrontendEdit.Fields.key(c.article.__struct__, c.article.id, :title)
    {view, _html} = live_form(c.conn, "/admin/frontend-edit?field=#{key}", "article_form")
    type_title(view, "Typed")
    refuse(view)
    with_log(fn -> save(view) end)
    assert_push_event(view, "b:frontend-edit", %{type: "save_failed"})
    assert title(view) == "Typed"

    save(view)
    assert_push_event(view, "b:frontend-edit", %{type: "saved"})
    assert {"Typed", _} = saved(c.article)
  end
end
