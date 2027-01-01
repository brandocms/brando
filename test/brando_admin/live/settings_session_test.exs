defmodule BrandoAdmin.SettingsSessionTest do
  # Two editors on one settings screen (`layout={:settings}`): their input
  # goes through the entry's edit session as an entry form's does.
  # Not async: it updates the seeded SEO and identity rows, which every
  # test's sandbox shares.
  use Brando.LiveCase, async: false

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1, flush_all: 0]
  import Ecto.Query, only: [where: 2]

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
    %{view: view, root: root, form: "##{root}_form_form", user: user}
  end

  defp params(e), do: form_params(render(e.view), e.form)
  defp value(e, field), do: params(e)[e.root][field]

  defp type(e, field, value, stamp \\ nil) do
    path = [e.root | List.wrap(field)]
    # Settings that are cleared have no inputs until they are started again
    params = e |> params() |> put_in(Enum.map(path, &Access.key(&1, %{})), value)
    params = if stamp, do: Map.put(params, "__entry_operation", stamp), else: params
    e.view |> element(e.form) |> render_change(Map.put(params, "_target", path))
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
  defp identity_with(config) do
    english = Repo.get_by!(Identity, language: "en")
    english |> Ecto.Changeset.change(type: "local_business", type_config: config) |> Repo.update!()
    user = Users.insert_user(role: :superuser, config: %Brando.Users.UserConfig{content_language: "en"})
    {english, open("identity", "identity", user), open("identity", "identity")}
  end

  # What the session holds and nobody has stored
  defp unsaved(entry) do
    operations = entry |> EditSession.ref_for() |> EditSession.whereis() |> EditSession.text(:operations)
    for {key, %{pending?: true}} <- operations, do: key
  end

  test "a choice made offline leaves the others in the same setting as they are" do
    policy = %{"ai_train" => "no", "crawlers" => %{"ClaudeBot" => "block"}}
    seo() |> Ecto.Changeset.change(crawler_policy: policy) |> Repo.update!()
    a = open("seo", "seo")
    html = render(a.view)
    page_returns(a.view, html, "seo_form", [typed_input("seo[crawler_policy][crawlers][GPTBot]", "block")])
    refute_push_event(a.view, "b:alert", %{}, 0)
    save(a)

    assert %{"ai_train" => "no", "crawlers" => %{"ClaudeBot" => "block", "GPTBot" => "block"}} =
             Brando.Drafts.Params.snapshot(seo().crawler_policy)
  end

  test "hours entered offline are the day's, and leave the other days as they are" do
    hours = %{"monday" => %{"opens" => "10:00", "closes" => "16:00", "closed" => "false"}}
    {english, a, _} = identity_with(%Identity.TypeConfig{vat_id: "NO 999", opening_hours_specification: hours})
    name = "identity[type_config]"
    opens = "#{name}[opening_hours_specification][sunday]"

    typed =
      for {name, value} <- [
            {"#{name}[legal_name]", "MyApp AS"},
            {"#{opens}[opens]", "12:00"},
            {"#{opens}[closes]", "14:00"}
          ],
          do: typed_input(name, value)

    page_returns(a.view, render(a.view), "identity_form", typed)
    refute_push_event(a.view, "b:alert", %{}, 0)
    assert drafts(a.user) |> Enum.flat_map(& &1.edits) |> length() == 2
    save(a)
    assert %{legal_name: "MyApp AS", vat_id: "NO 999"} = Repo.reload!(english).type_config
    assert %{"monday" => %{"opens" => "10:00"}, "sunday" => sunday} = stored_hours(english)
    assert %{"opens" => "12:00", "closes" => "14:00"} = sunday
    assert drafts(a.user) == []
  end

  test "hours typed on offline go over what the page had sent of them, and not over a colleague's" do
    at = &["type_config", "opening_hours_specification", &1, "opens"]
    name = &"identity[type_config][opening_hours_specification][#{&1}][opens]"
    hours = for day <- ~w(monday friday), into: %{}, do: {day, %{"opens" => "10:00", "closes" => "16:00"}}
    {english, a, b} = identity_with(%Identity.TypeConfig{opening_hours_specification: hours})
    page = Ecto.UUID.generate()

    for {day, n} <- [{"monday", 1}, {"friday", 2}], do: type(a, at.(day), "09:00", "#{page}:#{n}")
    await(fn -> hours(b)["friday"]["opens"] == "09:00" end)
    html = render(a.view)
    kill_live(a.view)
    type(b, at.("friday"), "11:00")
    save(b)
    kill_live(b.view)
    await(fn -> english |> EditSession.ref_for() |> EditSession.whereis() == nil end)

    a = open("identity", "identity", a.user)

    typed =
      for {day, n} <- [{"monday", 1}, {"friday", 2}] do
        sent = [{"#{page}:#{n}", "09:00"}]
        typed_input(name.(day), "09:30", was: "10:00", pushed: sent, stamp: "#{page}:#{n + 2}")
      end

    page_returns(a.view, html, "identity_form", typed)
    settle(a.view)
    assert %{"monday" => %{"opens" => "09:30"}, "friday" => %{"opens" => "11:00"}} = hours(a)
    assert has_element?(a.view, "[data-testid=typed-over]")
  end

  test "a change to one of the identity's settings for its type leaves the others as they are" do
    hours = %{"monday" => %{"opens" => "10:00", "closes" => "16:00", "closed" => "false"}}
    config = %Identity.TypeConfig{vat_id: "NO 999", area_served: ["Norway"], opening_hours_specification: hours}
    {english, a, b} = identity_with(config)
    for e <- [a, b], do: assert(%{"vat_id" => "NO 999"} = value(e, "type_config"))

    type(a, ["type_config", "legal_name"], "MyApp AS")
    await(fn -> value(b, "type_config")["legal_name"] == "MyApp AS" end)
    type(b, ["type_config", "price_range"], "$$")
    await(fn -> value(a, "type_config")["price_range"] == "$$" end)
    save(a)

    assert %{legal_name: "MyApp AS", price_range: "$$", vat_id: "NO 999", area_served: ["Norway"]} =
             stored = Repo.reload!(english).type_config

    # The other six days have no hours
    assert stored.opening_hours_specification == hours
    for e <- [a, b], do: await(fn -> value(e, "type_config")["vat_id"] == "NO 999" end)
  end

  defp hours(e), do: value(e, "type_config")["opening_hours_specification"]
  defp stored_hours(entry), do: Repo.reload!(entry).type_config.opening_hours_specification

  test "the hours of a day are stored when someone enters them" do
    {english, a, _} = identity_with(%Identity.TypeConfig{vat_id: "NO 999"})
    days = ~w(friday monday saturday sunday thursday tuesday wednesday)
    assert Enum.sort(Map.keys(hours(a))) == days
    for day <- days, do: assert(%{"opens" => "", "closes" => "", "closed" => "false"} = hours(a)[day])

    type(a, "name", "MyApp")
    save(a)
    assert %{name: "MyApp", type_config: %{vat_id: "NO 999"}} = Repo.reload!(english)
    assert stored_hours(english) == %{}

    for {name, time} <- [{"opens", "10:00"}, {"closes", "16:00"}],
        do: type(a, ["type_config", "opening_hours_specification", "monday", name], time)

    type(a, ["type_config", "opening_hours_specification", "sunday", "closed"], "true")
    save(a)
    monday = %{"opens" => "10:00", "closes" => "16:00", "closed" => "false"}
    assert stored_hours(english) == %{"monday" => monday, "sunday" => %{"closed" => "true"}}
    assert unsaved(english) == []

    # A day keeps its hours while it is closed
    type(a, ["type_config", "opening_hours_specification", "monday", "closed"], "true")
    type(a, "name", "MyApp, later")
    save(a)
    assert stored_hours(english)["monday"] == %{monday | "closed" => "true"}
    assert %{"opens" => "10:00", "closes" => "16:00"} = hours(open("identity", "identity"))["monday"]
    type(a, ["type_config", "opening_hours_specification", "monday", "closed"], "false")
    save(a)
    assert stored_hours(english)["monday"] == monday
  end

  test "a save that leaves the identity's settings for its type alone waits for no other save of them" do
    {english, a, _} = identity_with(%Identity.TypeConfig{vat_id: "NO 999"})
    type(a, ["type_config", "legal_name"], "MyApp AS")
    save(a)
    assert unsaved(english) == []

    put_test_env(EditSession, turn_timeout: 50)
    assert :ok = EditSession.take_turn(EditSession.ref_for(english), 1_000)
    type(a, "name", "MyApp")
    save(a)
    assert %{name: "MyApp", type_config: %{legal_name: "MyApp AS", vat_id: "NO 999"}} = Repo.reload!(english)
  end

  test "settings that are cleared and started again are saved once, as other settings" do
    {english, a, b} = identity_with(%Identity.TypeConfig{legal_name: "Before AS", vat_id: "NO 999"})

    clear_settings(a)
    for e <- [a, b], do: await(fn -> value(e, "type_config")["vat_id"] in [nil, ""] end)
    type(a, ["type_config", "legal_name"], "MyApp AS")
    await(fn -> value(b, "type_config")["legal_name"] == "MyApp AS" end)
    save(a)
    assert %{legal_name: "MyApp AS", vat_id: nil} = Repo.reload!(english).type_config
    assert unsaved(english) == []

    # What is typed next, and what is written elsewhere, is in the same settings
    config = %Identity.TypeConfig{legal_name: "MyApp AS", price_range: "$$"}
    Repo.update_all(where(Identity, id: ^english.id), set: [type_config: config])
    type(b, ["type_config", "vat_id"], "NO 111")
    save(b)
    assert %{legal_name: "MyApp AS", vat_id: "NO 111", price_range: "$$"} = Repo.reload!(english).type_config
    assert unsaved(english) == []
    for e <- [a, b], do: await(fn -> value(e, "type_config")["vat_id"] == "NO 111" end)

    # A page that comes back when the session is gone gives back its own in them
    type(b, ["type_config", "vat_id"], "NO 222")
    page = render(b.view)
    flush_all()
    for e <- [a, b], do: kill_live(e.view)
    pid = english |> EditSession.ref_for() |> EditSession.whereis()
    if pid, do: Process.exit(pid, :kill)
    b = open("identity", "identity", b.user)
    assert value(b, "type_config")["vat_id"] == "NO 111"
    page_returns(b.view, page, "identity_form")
    assert value(b, "type_config")["vat_id"] == "NO 222"
    save(b)
    assert %{legal_name: "MyApp AS", vat_id: "NO 222", price_range: "$$"} = Repo.reload!(english).type_config
  end

  test "settings started again with the text they had are saved too" do
    {english, a, _} = identity_with(nil)
    type(a, ["type_config", "legal_name"], "MyApp AS")
    save(a)
    assert %{legal_name: "MyApp AS"} = Repo.reload!(english).type_config

    clear_settings(a)
    await(fn -> value(a, "type_config")["legal_name"] in [nil, ""] end)
    type(a, ["type_config", "legal_name"], "MyApp AS")
    save(a)
    assert %{legal_name: "MyApp AS"} = Repo.reload!(english).type_config
    assert unsaved(english) == []
    refute has_element?(a.view, "[data-testid=loose-rows]")
  end

  # It holds the identity from before anyone started the settings, and starts
  # them too
  test "a component's own copy of the identity takes nothing out of settings started since" do
    {english, a, b} = identity_with(nil)
    own = form_assigns(a).entry
    type(b, ["type_config", "vat_id"], "NO 111")
    await(fn -> value(a, "type_config")["vat_id"] == "NO 111" end)
    config = %Identity.TypeConfig{legal_name: "MyApp AS"}
    hand_back(a, own |> Ecto.Changeset.change(name: "MyApp by A") |> Ecto.Changeset.put_embed(:type_config, config))
    for e <- [a, b], do: await(fn -> value(e, "name") == "MyApp by A" end)
    for e <- [a, b], do: assert(%{"vat_id" => "NO 111", "legal_name" => ""} = value(e, "type_config"))
    save(a)
    assert %{name: "MyApp by A", type_config: %{vat_id: "NO 111", legal_name: nil}} = Repo.reload!(english)
    assert unsaved(english) == []

    # What it changes in the settings it has is taken, and the rest of them is left
    own = form_assigns(a).entry
    type(b, ["type_config", "price_range"], "$$")
    await(fn -> value(a, "type_config")["price_range"] == "$$" end)

    hand_back(
      a,
      own |> Ecto.Changeset.change() |> Ecto.Changeset.put_embed(:type_config, %{own.type_config | vat_id: "NO 222"})
    )

    for e <- [a, b], do: await(fn -> value(e, "type_config")["vat_id"] == "NO 222" end)
    save(b)
    assert %{type_config: %{vat_id: "NO 222", price_range: "$$"}} = Repo.reload!(english)
  end

  # As a component of the site's own would
  defp clear_settings(e), do: hand_back(e, Ecto.Changeset.put_embed(form_assigns(e).form.source, :type_config, nil))

  defp hand_back(e, changeset) do
    Phoenix.LiveView.send_update(e.view.pid, BrandoAdmin.Components.Form,
      id: "identity_form",
      action: :update_changeset,
      changeset: changeset
    )
  end

  defp form_assigns(e) do
    {components, _, _} = :sys.get_state(e.view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns
      _ -> nil
    end)
  end

  # Each language has an entry of its own, and the language is the account's: any
  # tab can switch it while this one is away
  defp norwegian(english) do
    Repo.get_by(Identity, language: "no") ||
      elem(Brando.Sites.duplicate_identity(english.id, :system, merge_fields: %{language: :no}), 1)
  end

  defp review(e) do
    e.view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    e.view |> element("[data-testid=draft-panel]") |> render()
  end

  test "typing in a language that was switched away from in another tab is offered there" do
    {english, a, _} = identity_with(%Identity.TypeConfig{vat_id: "NO 999", legal_name: "MyApp Inc"})
    norwegian = norwegian(english)
    norwegian |> Ecto.Changeset.change(type: "local_business", name: "MyApp Norge") |> Repo.update!()
    page = render(a.view)
    kill_live(a.view)
    {:ok, _} = Brando.Users.update_user(a.user, %{config: %{content_language: "no"}}, :system, show_notification: false)

    a = open("identity", "identity", Repo.reload!(a.user))
    assert form_assigns(a).entry.id == norwegian.id
    of = &Map.put(&1, "entry", to_string(english.id))

    typed = [
      of.(typed_input("identity[name]", "MyApp, offline")),
      of.(typed_input("identity[type_config][vat_id]", "NO 111")),
      typed_input("identity[phone]", "12345678")
    ]

    page_returns(a.view, page, "identity_form", typed)
    assert %{"name" => "MyApp Norge", "phone" => "12345678"} = params(a)["identity"]
    [key, other, _] = for input <- typed, do: input["key"]
    assert_push_event(a.view, "b:recovery", %{forget: [^key, ^other], hold: []})
    refute has_element?(a.view, "[data-testid=draft-notice]")
    kill_live(a.view)

    {:ok, user} =
      Brando.Users.update_user(a.user, %{config: %{content_language: "en"}}, :system, show_notification: false)

    a = open("identity", "identity", user)
    assert form_assigns(a).entry.id == english.id
    offered = review(a)
    assert offered =~ "MyApp, offline" and offered =~ "NO 111"
    a.view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    save(a)
    assert %{name: "MyApp, offline", type_config: %{vat_id: "NO 111", legal_name: "MyApp Inc"}} = Repo.reload!(english)
  end

  test "all the hours entered in another language's settings are offered, with the saved ones" do
    config = %Identity.TypeConfig{opening_hours_specification: %{"friday" => %{"opens" => "08:00", "closes" => "15:00"}}}
    {english, a, _} = identity_with(config)
    norwegian = norwegian(english)
    send(a.view.pid, {:set_content_language, "no"})
    await(fn -> form_assigns(a).entry.id == norwegian.id end)
    hours = "identity[type_config][opening_hours_specification]"

    typed =
      for {name, value} <- [{"monday][opens", "10:00"}, {"monday][closes", "16:00"}, {"sunday][closed", "true"}],
          do: Map.put(typed_input("#{hours}[#{name}]", value), "entry", to_string(english.id))

    hand_typing(a.view, "identity_form", typed)
    settle(a.view)
    send(a.view.pid, {:set_content_language, "en"})
    await(fn -> form_assigns(a).entry.id == english.id end)
    review(a)
    a.view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    settle(a.view)
    save(a)

    assert %{
             "monday" => %{"opens" => "10:00", "closes" => "16:00"},
             "sunday" => %{"closed" => "true"},
             "friday" => %{"opens" => "08:00", "closes" => "15:00"}
           } = stored_hours(english)
  end

  test "each crawler's access set in another language's settings is in the offer" do
    seo() |> Ecto.Changeset.change(crawler_policy: %{"crawlers" => %{"ClaudeBot" => "block"}}) |> Repo.update!()

    norwegian =
      Repo.get_by(SEO, language: "no") ||
        elem(Brando.Sites.duplicate_seo(seo().id, :system, merge_fields: %{language: :no}), 1)

    norwegian |> Ecto.Changeset.change(crawler_policy: nil) |> Repo.update!()
    user = Users.insert_user(role: :superuser, config: %Brando.Users.UserConfig{content_language: "no"})
    a = open("seo", "seo", user)
    assert form_assigns(a).entry.id == norwegian.id

    typed =
      for crawler <- ~w(GPTBot CCBot),
          do: Map.put(typed_input("seo[crawler_policy][crawlers][#{crawler}]", "block"), "entry", to_string(seo().id))

    hand_typing(a.view, "seo_form", typed)
    settle(a.view)
    assert [%{entry_id: id}] = drafts(user)
    assert id == seo().id

    send(a.view.pid, {:set_content_language, "en"})
    await(fn -> form_assigns(a).entry.id == id end)
    settle(a.view)
    review(a)
    a.view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    settle(a.view)
    save(a)
    crawlers = %{"ClaudeBot" => "block", "GPTBot" => "block", "CCBot" => "block"}
    assert %{"crawlers" => ^crawlers} = Brando.Drafts.Params.snapshot(seo().crawler_policy)
  end

  test "what the first language's session has stored is not offered twice after a switch" do
    {english, a, _} = identity_with(nil)
    norwegian = norwegian(english)
    stamp = "#{Ecto.UUID.generate()}:3"
    change = a |> params() |> put_in(["identity", "phone"], "12345678")

    a.view
    |> element(a.form)
    |> render_change(Map.merge(change, %{"_target" => ["identity", "phone"], "__entry_operation" => stamp}))

    [token] = a.view |> render() |> Floki.parse_document!() |> Floki.attribute("input[name=__entry_draft]", "value")
    flush_all()

    send(a.view.pid, {:set_content_language, "no"})
    await(fn -> form_assigns(a).entry.id == norwegian.id end)
    settle(a.view)
    typed = Map.put(typed_input("identity[phone]", "12345678", stamp: stamp), "entry", to_string(english.id))
    hand_typing(a.view, "identity_form", [typed], token)
    settle(a.view)
    flush_all()
    assert_push_event(a.view, "b:recovery", %{stored: _})
    assert [%{entry_id: id}] = drafts(a.user)
    assert id == english.id
  end

  test "another content language joins that identity's own session" do
    user = Users.insert_user(role: :superuser, config: %Brando.Users.UserConfig{content_language: "en"})
    english = Repo.get_by!(Identity, language: "en")
    e = open("identity", "identity", user)
    assert EditSession.whereis(EditSession.ref_for(english))

    norwegian = norwegian(english)
    send(e.view.pid, {:set_content_language, "no"})
    settle(e.view)
    peer = open("identity", "identity", Repo.reload!(user))
    await(fn -> EditSession.whereis(EditSession.ref_for(norwegian)) != nil end)

    type(peer, "name", "MyApp Norge")
    await(fn -> value(e, "name") == "MyApp Norge" end)

    # So does the draft of what is typed from then on
    type(e, "phone", "12345678")
    assert [draft] = Enum.filter(drafts(user), &edits(&1)[["phone"]])
    assert draft.entry_id == norwegian.id
    assert edits(draft)[["phone"]] == %{"phone" => "12345678"}
  end
end
