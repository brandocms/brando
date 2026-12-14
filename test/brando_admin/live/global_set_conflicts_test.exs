defmodule BrandoAdmin.GlobalSetConflictsTest do
  use Brando.LiveCase, async: true

  alias Brando.Sites
  alias Brando.Sites.GlobalSet
  alias Brando.Tenant
  alias BrandoAdmin.Globals.GlobalsLive

  @topic "brando:mutations:#{inspect(GlobalSet)}"

  setup %{conn: conn, current_user: user} do
    preserve_cache(:globals)

    {:ok, set} =
      Sites.create_global_set(
        %{
          label: "Contact",
          key: "contact",
          language: "en",
          vars: [
            %{key: "hours", label: "Hours", type: :string, value: "Nine", creator_id: user.id},
            %{key: "phone", label: "Phone", type: :string, value: "123", creator_id: user.id},
            %{key: "open", label: "Open", type: :boolean, value_boolean: false, creator_id: user.id},
            %{key: "link", label: "Link", type: :link, value: "/old", link_text: "Old", creator_id: user.id},
            %{key: "starts", label: "Starts", type: :datetime, value: "2026-12-01T10:00:00Z", creator_id: user.id}
          ]
        },
        user
      )

    other = Brando.Test.Users.insert_user(role: :editor)
    %{a: open(conn), b: open(log_in_user(build_conn(), other)), set: Repo.preload(set, :vars)}
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, "/admin/globals?set=contact")
    render_async(view)
    view
  end

  defp saved(set),
    do: GlobalSet |> Repo.get!(set.id) |> Repo.preload(:vars) |> Map.fetch!(:vars) |> Map.new(&{&1.key, &1})

  # The tests address rows in screen order. The form names them by variable id.
  defp controls(view) do
    rows = form_params(render(view), "form[phx-submit=submit]")["global_set"]["vars"]
    Map.new(rows, fn {_id, row} -> {row["_persistent_id"], row} end)
  end

  defp values(view, vars) do
    rows = controls(view)
    params = Map.new(vars, fn {index, fields} -> {rows[index]["id"], fields} end)
    form(view, "form[phx-submit=submit]", %{"global_set" => %{"vars" => params}})
  end

  defp edit(view, vars), do: view |> values(vars) |> render_change()
  defp save(view, vars \\ %{}), do: view |> values(vars) |> render_submit()

  # Hold delivery back altogether. The second save has to decide from the
  # rows it reads in its transaction, even before the form gets a patch.
  defp miss_notifications(view) do
    :sys.replace_state(view.pid, fn state ->
      Phoenix.PubSub.unsubscribe(Brando.pubsub(), Tenant.Topic.scoped(@topic))
      state
    end)
  end

  # Flatpickr writes the submitted value into a hidden input.
  defp save_datetime(view, value, vars) do
    id = controls(view)["4"]["id"]
    view |> values(vars) |> render_submit(%{"global_set" => %{"vars" => %{id => %{"value" => value}}}})
  end

  test "Flatpickr's milliseconds do not rewrite an untouched datetime", %{a: a, set: set} do
    save_datetime(a, "2026-12-01T10:00:00.000Z", %{"1" => %{"value" => "456"}})
    assert saved(set)["phone"].value == "456"
    assert saved(set)["starts"].value == "2026-12-01T10:00:00Z"
  end

  test "an untouched datetime follows another save even when Flatpickr added milliseconds", %{a: a, b: b, set: set} do
    miss_notifications(b)
    save_datetime(a, "2026-12-01T11:00:00Z", %{})
    save_datetime(b, "2026-12-01T10:00:00.000Z", %{"1" => %{"value" => "456"}})
    refute has_element?(b, ".global-conflict")
    assert saved(set)["starts"].value == "2026-12-01T11:00:00Z"
    assert saved(set)["phone"].value == "456"
  end

  test "a save ahead of delivery keeps the other editor's untouched values", %{a: a, b: b, set: set} do
    miss_notifications(b)
    save(a, %{"0" => %{"value" => "Ten"}, "2" => %{"value_boolean" => true}})
    assert saved(set)["hours"].value == "Ten"
    assert controls(b)["0"]["value"] == "Nine"
    save(b, %{"1" => %{"value" => "456"}})

    assert saved(set)["hours"].value == "Ten"
    assert saved(set)["open"].value_boolean
    assert saved(set)["phone"].value == "456"
  end

  test "a save ahead of delivery writes nothing until the editor chooses", %{a: a, b: b, set: set} do
    miss_notifications(b)
    edit(b, %{"0" => %{"value" => "Eleven"}, "1" => %{"value" => "456"}})
    save(a, %{"0" => %{"value" => "Ten"}})
    save(b)

    assert saved(set)["hours"].value == "Ten"
    assert saved(set)["phone"].value == "123"
    assert has_element?(b, ".global-conflict", "Eleven")
    assert has_element?(b, ".global-conflict", "Ten")
    assert has_element?(b, ".global-save-actions button[disabled]")
    b |> element("button", "Keep mine") |> render_click()
    save(b)
    assert saved(set)["hours"].value == "Eleven"
    assert saved(set)["phone"].value == "456"
  end

  test "untouched controls refresh and each conflict needs its own choice", %{a: a, b: b, set: set} do
    edit(b, %{
      "0" => %{"value" => "Eleven"},
      "1" => %{"value" => "456"},
      "3" => %{"link_text" => "Local"}
    })

    save(a, %{
      "0" => %{"value" => "Ten"},
      "2" => %{"value_boolean" => true},
      "3" => %{"value" => "/new", "link_target_blank" => true}
    })

    await_selector(b, ".global-conflict")

    assert %{
             "0" => %{"value" => "Eleven"},
             "1" => %{"value" => "456"},
             "2" => %{"value_boolean" => "true"},
             "3" => %{"link_text" => "Local", "value" => "/old", "link_target_blank" => "false"}
           } = controls(b)

    hours = saved(set)["hours"]
    link = saved(set)["link"]
    assert has_element?(b, ".global-conflict", "/new")
    assert has_element?(b, ".global-conflict", "Local")
    b |> element("button[phx-value-id='#{hours.id}']", "Keep mine") |> render_click()
    assert has_element?(b, ".global-save-actions button[disabled]")
    save(b)
    assert saved(set)["phone"].value == "123"
    b |> element("button[phx-value-id='#{link.id}']", "Use saved value") |> render_click()
    assert controls(b)["3"]["link_text"] == "Old"
    assert controls(b)["3"]["value"] == "/new"
    assert controls(b)["3"]["link_target_blank"] == "true"
    refute has_element?(b, ".global-conflict")
    save(b)
    vars = saved(set)
    assert vars["hours"].value == "Eleven"
    assert vars["phone"].value == "456"
    assert vars["open"].value_boolean
    assert %{link_text: "Old", value: "/new", link_target_blank: true} = vars["link"]
  end

  test "a later save invalidates both a delayed click and a choice made before delivery", %{a: a, b: b, set: set} do
    edit(b, %{"0" => %{"value" => "Local"}})
    save(a, %{"0" => %{"value" => "First"}})
    await_selector(b, ".global-conflict")
    button = element(b, ".global-conflict button", "Keep mine")
    [version] = button |> render() |> Floki.parse_fragment!() |> Floki.attribute("phx-value-version")
    save(a, %{"0" => %{"value" => "Second"}})
    await_selector(b, ".global-conflict button:not([phx-value-version='#{version}'])")
    render_click(button, %{"version" => version})
    assert has_element?(b, ".global-conflict", "Second")
    render_click(button)
    refute has_element?(b, ".global-conflict")

    miss_notifications(b)
    save(a, %{"0" => %{"value" => "Third"}})
    save(b)
    assert saved(set)["hours"].value == "Third"
    assert has_element?(b, ".global-conflict", "Third")
    assert controls(b)["0"]["value"] == "Local"
    b |> element("button", "Use saved value") |> render_click()
    save(b, %{"1" => %{"value" => "456"}})
    assert saved(set)["hours"].value == "Third"
    assert saved(set)["phone"].value == "456"
  end

  test "replaying the browser form after a missed save distinguishes typing from old values",
       %{a: a, b: b, conn: conn, set: set} do
    edit(a, %{"0" => %{"value" => "Local"}, "1" => %{"value" => "456"}})
    params = recovery_params(render(a), "form[phx-submit=submit]")
    kill_live(a)
    save(b, %{"0" => %{"value" => "Remote"}, "3" => %{"value" => "/changed"}})

    rejoined = open(conn)
    rejoined |> element("form[phx-change=validate]") |> render_change(params)
    assert has_element?(rejoined, ".global-conflict", "Local")
    assert has_element?(rejoined, ".global-conflict", "Remote")
    assert controls(rejoined)["3"]["value"] == "/changed"
    save(rejoined)
    assert saved(set)["hours"].value == "Remote"
    rejoined |> element("button", "Keep mine") |> render_click()
    save(rejoined)
    assert saved(set)["hours"].value == "Local"
    assert saved(set)["phone"].value == "456"
    assert saved(set)["link"].value == "/changed"
  end

  test "a choice cannot discard the local edit against a value the editor has not seen", %{a: a, b: b, set: set} do
    edit(b, %{"0" => %{"value" => "Local"}})
    save(a, %{"0" => %{"value" => "First"}})
    await_selector(b, ".global-conflict")
    miss_notifications(b)
    save(a, %{"0" => %{"value" => "Second"}})
    b |> element("button", "Use saved value") |> render_click()
    assert has_element?(b, ".global-conflict", "Second")
    assert controls(b)["0"]["value"] == "Local"
    save(b)
    assert saved(set)["hours"].value == "Second"
  end

  test "equal edits need no choice and reverting makes a field untouched", %{a: a, b: b, set: set} do
    edit(b, %{"0" => %{"value" => "Another"}, "1" => %{"value" => "456"}})
    edit(b, %{"0" => %{"value" => "Nine"}})
    save(a, %{"0" => %{"value" => "Ten"}, "1" => %{"value" => "456"}})
    await_selector(b, ~s|.variable.string input[type=text][value=Ten]|)
    refute has_element?(b, ".global-conflict")
    save(a, %{"1" => %{"value" => "789"}})
    await_selector(b, ~s|.variable.string input[type=text][value="789"]|)
    save(b)
    assert saved(set)["hours"].value == "Ten"
    assert saved(set)["phone"].value == "789"
  end

  test "saving one set leaves another set's edits in place", %{conn: conn, current_user: user, set: set} do
    {:ok, other} =
      Sites.create_global_set(
        %{
          label: "Other",
          key: "other",
          language: "en",
          vars: [%{key: "name", label: "Name", type: :string, value: "First", creator_id: user.id}]
        },
        user
      )

    view = open(conn)
    edit(view, %{"0" => %{"value" => "Local"}})
    view |> element("#set-other-en") |> render_click()
    save(view, %{"0" => %{"value" => "Second"}})
    assert saved(other)["name"].value == "Second"
    view |> element("#set-contact-en") |> render_click()
    assert controls(view)["0"]["value"] == "Local"
    save(view)
    assert saved(set)["hours"].value == "Local"
  end

  test "a removed variable is not reinserted and surviving edits follow the variable id", %{a: a, set: set} do
    miss_notifications(a)
    edit(a, %{"1" => %{"value" => "456"}, "3" => %{"value" => "/local"}})
    Repo.delete!(saved(set)["hours"])
    saved(set)["link"] |> Ecto.Changeset.change(sequence: 0) |> Repo.update!()
    save(a)
    vars = saved(set)
    refute Map.has_key?(vars, "hours")
    assert vars["phone"].value == "456"
    assert vars["link"].value == "/local"
    assert controls(a)["0"]["value"] == "/local"
  end

  test "a deleted set disappears on notification", %{a: a, current_user: user, set: set} do
    {:ok, _} = Sites.delete_global_set(set.id, user)
    await_selector(a, ".alert")
    refute has_element?(a, "#global-set-form-#{set.id}")
  end

  test "validate and submit tolerate a deletion before notification", %{a: a, b: b, set: set} do
    Repo.delete!(set)
    edit(a, %{"0" => %{"value" => "Local"}})
    save(b, %{"0" => %{"value" => "Local"}})
    for view <- [a, b], do: refute(has_element?(view, "#global-set-form-#{set.id}"))
    refute Repo.get(GlobalSet, set.id)
  end

  test "the subscription belongs to the mounted site and environment" do
    put_test_env(:tenancy_mode, :multi)
    live = Tenant.prefix("acme", "live")

    Tenant.with_prefix(live, fn ->
      GlobalsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{transport_pid: self()})
    end)

    ref = make_ref()

    for prefix <- [Tenant.prefix("other", "live"), Tenant.prefix("acme", "draft"), live] do
      Tenant.with_prefix(prefix, fn ->
        Phoenix.PubSub.broadcast(Brando.pubsub(), Tenant.Topic.scoped(@topic), {ref, prefix})
      end)
    end

    assert_received {^ref, ^live}
    refute_received {^ref, _}
  end

  test "the set's change is only announced on commit", %{set: set, current_user: user} do
    Phoenix.PubSub.subscribe(Brando.pubsub(), Tenant.Topic.scoped(@topic))
    id = set.id
    params = %{"vars" => [%{"id" => saved(set)["hours"].id, "value" => "Changed"}]}

    Brando.Repo.transaction(fn ->
      assert {:ok, _} = Sites.update_global_values(set, params, user)
      refute_received {:mutation, GlobalSet, %{id: ^id}, :updated}
    end)

    assert_received {:mutation, GlobalSet, %{id: ^id}, :updated}
  end
end
