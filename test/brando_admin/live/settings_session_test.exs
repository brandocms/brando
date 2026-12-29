defmodule BrandoAdmin.SettingsSessionTest do
  # Two editors on one settings screen (`layout={:settings}`): their input
  # goes through the entry's edit session as an entry form's does.
  # Not async: it updates the seeded SEO and identity rows, which every
  # test's sandbox shares.
  use Brando.LiveCase, async: false

  import Brando.EditSessionEditors, only: [await: 1]

  alias Brando.EditSession
  alias Brando.Sites.Identity
  alias Brando.Sites.SEO
  alias Brando.Test.Users

  setup c do
    put_test_env(:collaborative_text, c[:shared] || false)
    cached = {Brando.Cache.get(:seo), Brando.Cache.get(:identity)}

    on_exit(fn ->
      Brando.Cache.put(:seo, elem(cached, 0), :infinite)
      Brando.Cache.put(:identity, elem(cached, 1), :infinite)
    end)
  end

  defp open(path, root, user \\ Users.insert_user(role: :superuser)) do
    {view, _} = live_form(log_in_user(build_conn(), user), "/admin/config/#{path}", root <> "_form")
    %{view: view, root: root, form: "##{root}_form_form"}
  end

  defp params(e), do: form_params(render(e.view), e.form)
  defp value(e, field), do: params(e)[e.root][field]

  defp type(e, field, value) do
    path = [e.root | List.wrap(field)]
    e.view |> element(e.form) |> render_change(e |> params() |> put_in(path, value) |> Map.put("_target", path))
  end

  defp save(e) do
    e.view |> element(e.form) |> render_submit(%{})
    settle(e.view)
  end

  defp seo, do: Repo.get_by!(SEO, language: "en")

  for shared <- [false, true] do
    @tag shared: shared
    test "shows a colleague's typing and keeps what a save does not hold, shared text #{shared}" do
      {a, b} = {open("seo", "seo"), open("seo", "seo")}

      type(a, "robots", "User-agent: *")
      await(fn -> value(b, "robots") == "User-agent: *" end)
      type(b, "robots", "User-agent: MyBot")
      await(fn -> value(a, "robots") == "User-agent: MyBot" end)

      type(a, "fallback_meta_title", "MyApp")
      await(fn -> value(b, "fallback_meta_title") == "MyApp" end)
      save(b)
      assert %{robots: "User-agent: MyBot", fallback_meta_title: "MyApp"} = seo()

      # A third editor opens the saved values, and what is typed since
      type(a, "fallback_meta_title", "MyApp, later")
      c = open("seo", "seo")
      assert value(c, "fallback_meta_title") == "MyApp, later"
      assert value(c, "robots") == "User-agent: MyBot"
      assert seo().fallback_meta_title == "MyApp"
    end
  end

  test "a save outside the session's fields reaches the other editor" do
    {a, b} = {open("seo", "seo"), open("seo", "seo")}
    type(b, "robots", "Pending from B")

    Repo.update!(Ecto.Changeset.change(seo(), base_url: "https://example.com"))
    type(a, "fallback_meta_title", "Saved by A")
    save(a)

    await(fn -> value(b, "base_url") == "https://example.com" end)
    assert value(b, "robots") == "Pending from B"
  end

  # The settings for the type are one row without an id, which Ecto starts over
  # whenever it changes
  test "a change to one of the identity's settings for its type leaves the others as they are" do
    hours = %{"monday" => %{"opens" => "10:00", "closes" => "16:00", "closed" => "false"}}
    config = %Identity.TypeConfig{vat_id: "NO 999", area_served: ["Norway"], opening_hours_specification: hours}
    english = Repo.get_by!(Identity, language: "en")
    english |> Ecto.Changeset.change(type: "local_business", type_config: config) |> Repo.update!()

    user = Users.insert_user(role: :superuser, config: %Brando.Users.UserConfig{content_language: "en"})
    {a, b} = {open("identity", "identity", user), open("identity", "identity")}
    for e <- [a, b], do: assert(%{"vat_id" => "NO 999"} = value(e, "type_config"))

    type(a, ["type_config", "legal_name"], "MyApp AS")
    await(fn -> value(b, "type_config")["legal_name"] == "MyApp AS" end)
    type(b, ["type_config", "price_range"], "$$")
    await(fn -> value(a, "type_config")["price_range"] == "$$" end)
    save(a)

    assert %{legal_name: "MyApp AS", price_range: "$$", vat_id: "NO 999", area_served: ["Norway"]} =
             stored = Repo.reload!(english).type_config

    assert stored.opening_hours_specification["monday"] == hours["monday"]
    for e <- [a, b], do: await(fn -> value(e, "type_config")["vat_id"] == "NO 999" end)
  end

  test "another content language joins that identity's own session" do
    user = Users.insert_user(role: :superuser, config: %Brando.Users.UserConfig{content_language: "en"})
    english = Repo.get_by!(Identity, language: "en")
    e = open("identity", "identity", user)
    assert EditSession.whereis(EditSession.ref_for(english))

    norwegian =
      Repo.get_by(Identity, language: "no") ||
        elem(Brando.Sites.duplicate_identity(english.id, :system, merge_fields: %{language: :no}), 1)

    send(e.view.pid, {:set_content_language, "no"})
    settle(e.view)
    peer = open("identity", "identity", Repo.reload!(user))
    await(fn -> EditSession.whereis(EditSession.ref_for(norwegian)) != nil end)

    type(peer, "name", "MyApp Norge")
    await(fn -> value(e, "name") == "MyApp Norge" end)

    # So do the recovery copies of what is typed from then on
    type(e, "phone", "12345678")

    with_target(e.view, cid_of(e.view, "#identity_form-el"))
    |> render_hook("draft_capture", %{"main" => Plug.Conn.Query.encode(params(e)), "generation" => 1, "request_id" => 1})

    assert_push_event(e.view, "b:draft-saved", %{request_id: 1})

    assert [%{payload: %{"main" => %{"phone" => "12345678"}}}] =
             Identity |> Brando.Drafts.identity(norwegian.id, user.id, :default) |> Brando.Drafts.candidates([])
  end
end
