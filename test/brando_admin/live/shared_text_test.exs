defmodule BrandoAdmin.SharedTextTest do
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.EditSession
  alias Brando.Pages.Page

  setup %{current_user: me, conn: conn} do
    put_test_env(:collaborative_text, true)
    page = Factory.insert(:page, creator: me, title: "Om oss", uri: "om-oss-#{System.unique_integer([:positive])}")
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    other_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)
    {a, _} = live_form(conn, "/admin/pages/update/#{page.id}")
    {b, _} = live_form(other_conn, "/admin/pages/update/#{page.id}")
    %{a: a, b: b, page: page, me: me}
  end

  defp text(view, payload) do
    view
    |> with_target(cid_of(view, "#page_form-el"))
    |> render_hook("shared_text", Map.put(payload, :path, ["page", "title"]))

    assert_reply(view, reply)
    reply
  end

  defp insert(%{name: name, snapshot: snapshot}, value) do
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
    vector = Yex.encode_state_vector!(doc)
    Yex.Text.insert(Yex.Doc.get_text(doc, name), 0, value)
    %{name: name, update: Base.encode64(Yex.encode_state_as_update!(doc, vector))}
  end

  defp shown(view), do: view |> render() |> form_params("#page_form_form") |> get_in(["page", "title"])

  test "two writers and a stale validate use the session value", c do
    %{a: a, b: b, page: page} = c
    before = form_params(render(b), "#page_form_form")
    bound = text(a, %{bind: true})
    assert bound.snapshot == text(b, %{bind: true}).snapshot
    assert %{ok: true} = text(a, insert(bound, "🌱 "))
    await(fn -> shown(b) == "🌱 Om oss" end)
    assert shown(a) == shown(b)
    b |> element("#page_form_form") |> render_change(Map.put(before, "_target", ["page", "uri"]))
    assert shown(b) == "🌱 Om oss"
    assert %{title: "🌱 Om oss"} = EditSession.text(EditSession.whereis(EditSession.ref_for(page)), :values)
  end

  test "a demotion applies to the next update of an already bound field", c do
    %{a: a, me: me, page: page} = c
    bound = text(a, %{bind: true})
    me |> Ecto.Changeset.change(role: :user) |> Repo.update!()
    assert %{error: true} = text(a, insert(bound, "forbidden"))
    assert EditSession.text(EditSession.whereis(EditSession.ref_for(page)), :values) == %{}
    assert Repo.get!(Page, page.id).title == "Om oss"
  end
end
