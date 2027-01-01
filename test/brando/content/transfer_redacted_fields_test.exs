defmodule Brando.Content.TransferRedactedFieldsTest do
  # What the Blueprint redacts stays out of a bundle, which has its name, and an import
  # leaves it as it is, in the entry and in its rows.
  use Brando.ConnCase, async: true

  alias Brando.Content.Block
  alias Brando.Content.Transfer
  alias Brando.Content.Transfer.{Archive, EntryCodec, Labels, Receipt}
  alias Brando.Factory
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.RedactedTransferTest.{Door, Floor, Hinge, Keeper, Link, Mast, Stamp, Station, Tower, Vault}
  alias Brando.Repo
  alias Brando.Test.Users
  alias Brando.Villain.Blocks.TextBlock

  @values ~w(station-code relay-pass front-key back-key front-pin keeper-phone stamp-seal ink-pass)

  setup do
    station =
      Repo.insert!(%Station{
        title: "Station",
        code: "station-code",
        relay_password: "relay-pass",
        doors: [
          %Door{label: "Front", key: "front-key", hinges: [%Hinge{label: "Top", pin: "front-pin"}], sequence: 0},
          %Door{label: "Back", key: "back-key", sequence: 1},
          %Door{label: "Side", sequence: 2}
        ],
        keeper: %Keeper{name: "Ann", phone: "keeper-phone"},
        stamps: [%Stamp{text: "Paid", seal: "stamp-seal", ink_password: "ink-pass"}]
      })

    editor = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
    %{station: station, editor: editor, superuser: Users.insert_user(role: :superuser)}
  end

  defp exported(%schema{id: id}, user) do
    assert {:ok, exported} = Transfer.export([%{schema: schema, id: id}], user, media: false)
    exported
  end

  # A bundle of `entry`, its data changed by `fun`
  defp bundle(entry, user, fun) do
    exported = exported(entry, user)
    edited = update_in(exported.bundle, ["entries", Access.at(0), "data"], fun)
    assert {:ok, binary} = Archive.export(edited, exported.files)
    assert {:ok, archive} = Transfer.read(binary)
    {archive, hd(edited["entries"])["key"]}
  end

  defp plan({archive, key}, target, user) do
    assert {:ok, plan} = Transfer.preview(archive, %{key => target}, user)
    plan
  end

  defp import_bundle(bundle, target, user) do
    plan = plan(bundle, target, user)
    assert plan.problems == [], inspect(plan.problems)
    assert {:ok, receipt} = Transfer.apply(plan, user)
    receipt
  end

  defp before(%{id: id}), do: Repo.one!(from r in Receipt, where: r.id == ^id, select: r.before)
  defp links(station), do: for(link <- saved(station).links, do: {link.service, link.place, link.secret})
  defp saved(%{id: id}), do: Station |> Repo.get!(id) |> Repo.preload([:doors, :keeper])

  # The rows in `relation` of a bundle's data
  defp rows(data, relation, fun), do: update_in(data, ["owned", relation], fun)
  defp attributes(node, attributes), do: Map.update!(node, "attributes", &Map.merge(&1, attributes))

  defp put_places(rows), do: for({row, place} <- Enum.with_index(rows), do: attributes(row, %{"sequence" => place}))

  defp lost(plan), do: for(%{field: {_, _, _} = field, after: nil} <- hd(plan.entries).changes, do: field)

  test "a bundle has the names of what is redacted, and not the values", %{station: station, superuser: user} do
    exported = exported(station, user)
    for value <- @values, do: refute(inspect(exported.bundle, limit: :infinity, printable_limit: :infinity) =~ value)

    %{"attributes" => own, "owned" => owned} = data = hd(exported.bundle["entries"])["data"]
    assert own == %{"title" => "Station", "settings" => nil}
    assert Enum.sort(data["left_out"]) == ["code", "relay_password"]

    # One that has nothing in it isn't named
    assert [%{"left_out" => ["key"]} = front, %{"left_out" => ["key"]}, side] = owned["doors"]
    refute is_map_key(side, "left_out")
    assert [%{"left_out" => ["pin"], "attributes" => %{"label" => "Top"}}] = front["owned"]["hinges"]
    assert %{"left_out" => ["phone"], "attributes" => %{"name" => "Ann"}} = owned["keeper"]
    assert [%{"left_out" => ["ink_password", "seal"]}] = owned["stamps"]
  end

  test "a bundle calls an entry by its type and its id when its name is redacted", %{station: station} = context do
    vault = Repo.insert!(%Vault{name: "vault-name", title: "vault-title"})
    {:ok, identifier} = Brando.Content.create_identifier(Vault, vault)
    assert identifier.title == "vault-name"
    link = ~s(<a data-identifier-id="#{identifier.id}">there</a>)
    station |> saved() |> Ecto.Changeset.change(vault_id: vault.id, title: link) |> Repo.update!()

    for %{schema: schema, id: id} <- [%{schema: Station, id: station.id}, %{schema: Vault, id: vault.id}] do
      assert {:ok, %{bundle: bundle}} = Transfer.export([%{schema: schema, id: id}], context.superuser, media: false)
      refute inspect(bundle, limit: :infinity, printable_limit: :infinity) =~ ~r/vault-(name|title)/
      called = for({_, dependency} <- bundle["dependencies"], do: dependency["label"]) ++ [hd(bundle["entries"])["title"]]
      assert "Vault ##{vault.id}" in called
    end
  end

  for role <- [:superuser, :editor] do
    test "a password in a map is named, kept and put back, for #{role}", %{station: %{id: id} = station} = context do
      user = context[unquote(role)]
      relay = &%{"host" => &1, "relay_password" => &2}

      settings = %{
        "host" => "mail",
        "updated_at" => "then",
        "smtp_password" => "S1",
        "empty_password" => "",
        "relays" => [relay.("one", "R1"), relay.("two", "R2")]
      }

      station |> saved() |> Ecto.Changeset.change(settings: settings) |> Repo.update!()

      for door <- saved(station).doors,
          do: door |> Ecto.Changeset.change(settings: relay.(door.label, "D-" <> door.label)) |> Repo.update!()

      data = hd(exported(station, user).bundle["entries"])["data"]

      assert %{"host" => "mail", "updated_at" => "then", "relays" => [%{"host" => "one"}, _]} =
               data["attributes"]["settings"]

      refute inspect(data, limit: :infinity) =~ ~r/S1|R1|R2|D-/
      names = Enum.map(EntryCodec.left_out(data), &Labels.field/1)
      assert ["Settings › Smtp password", "Settings › Relays › Relay password"] -- names == []
      assert "Doors › Settings › Relay password" in names
      refute "Settings › Empty password" in names

      # The host is another, a relay is new and one is gone, and so for the doors
      bundle =
        bundle(station, user, fn data ->
          data
          |> update_in(
            ["attributes", "settings"],
            &%{&1 | "host" => "post", "relays" => [%{"host" => "two"}, %{"host" => "three"}]}
          )
          |> rows("doors", fn [front, back, _side] ->
            put_places([back, attributes(front, %{"settings" => %{"host" => "Gate"}})])
          end)
        end)

      target = %{"mode" => "update", "id" => id}
      lost = bundle |> plan(target, user) |> lost()
      assert {:settings, nil, {"relays", nil, "relay_password"}} in lost
      assert [1, 3] == for({:doors, n, {:settings, nil, "relay_password"}} <- lost, do: n)
      receipt = import_bundle(bundle, target, user)

      assert %{settings: %{"host" => "post", "smtp_password" => "S1"} = now, doors: doors} = saved(station)
      assert now["relays"] == [relay.("two", "R2"), %{"host" => "three"}]
      assert [%{"relay_password" => "D-Back"}, %{"host" => "Gate"} = gate] = Enum.map(doors, & &1.settings)
      refute is_map_key(gate, "relay_password")

      assert {:ok, _} = Transfer.restore(receipt.id, user)
      assert %{settings: ^settings, doors: doors} = saved(station)
      assert ["D-Front", "D-Back", "D-Side"] = Enum.map(doors, & &1.settings["relay_password"])

      # One in a bundle from before, or that somebody has written
      written = update_in(data, ["attributes", "settings"], &Map.put(&1, "smtp_password", "theirs"))
      import_bundle(bundle(station, user, fn _ -> written end), target, user)
      assert saved(station).settings == settings
    end

    test "an entry that is here keeps its own, in its rows too, for #{role}", %{station: station} = context do
      user = context[unquote(role)]

      # Another order, and the keeper under another name
      bundle =
        bundle(station, user, fn data ->
          data
          |> attributes(%{"title" => "Renamed"})
          |> rows("doors", fn [front, back, side] -> put_places([side, back, front]) end)
          |> rows("keeper", &attributes(&1, %{"name" => "Bo"}))
        end)

      target = %{"mode" => "update", "id" => station.id}
      # Nothing tells the stamps apart
      assert bundle |> plan(target, user) |> lost() == [{:stamps, 1, :seal}, {:stamps, 1, :ink_password}]
      import_bundle(bundle, target, user)

      assert %{title: "Renamed", code: "station-code", relay_password: "relay-pass"} = now = saved(station)

      assert [{"Side", nil}, {"Back", "back-key"}, {"Front", "front-key"}] =
               for(door <- now.doors, do: {door.label, door.key})

      assert [%{label: "Top", pin: "front-pin"}] = List.last(now.doors).hinges
      assert %{name: "Bo", phone: "keeper-phone"} = now.keeper
      assert Enum.sort(Enum.map(now.doors, & &1.id)) == Enum.map(station.doors, & &1.id)
    end

    test "a value stays with its row, whatever a form shows of that, for #{role}", %{station: station} = context do
      user = context[unquote(role)]
      links = [%Link{service: "vimeo", place: "one", secret: "V"}, %Link{service: "stripe", place: "two", secret: "S"}]
      station |> saved() |> Ecto.Changeset.change() |> Ecto.Changeset.put_embed(:links, links) |> Repo.update!()
      target = %{"mode" => "update", "id" => station.id}

      station
      |> bundle(user, &rows(&1, "links", fn [vimeo, stripe] -> [stripe, vimeo] end))
      |> import_bundle(target, user)

      assert [{"stripe", "two", "S"}, {"vimeo", "one", "V"}] = links(station)

      # One that is somewhere else is another
      bundle = bundle(station, user, &rows(&1, "links", fn [_, vimeo] -> [attributes(vimeo, %{"place" => "three"})] end))

      assert [{:links, 1, :secret}, {:links, 2, :secret}] =
               for({:links, _, :secret} = field <- lost(plan(bundle, target, user)), do: field)

      import_bundle(bundle, target, user)
      assert [{_, "three", nil}] = links(station)
    end

    test "the review names what goes with a row, for #{role}, and a recovery puts it back",
         %{station: station} = context do
      user = context[unquote(role)]

      bundle =
        bundle(
          station,
          user,
          &rows(&1, "doors", fn [front, back, _] -> [attributes(front, %{"label" => "Gate"}), back] end)
        )

      target = %{"mode" => "update", "id" => station.id}
      plan = plan(bundle, target, user)
      assert [{:doors, 1, :key}, {:doors, 1, {:hinges, 1, :pin}} | _stamps] = lost(plan)
      changes = inspect(hd(plan.entries).changes)
      for value <- @values, do: refute(changes =~ value)

      receipt = import_bundle(bundle, target, user)
      # It has the values for the recovery alone
      assert {nil, [%{before: nil}]} = {receipt.before, Transfer.history(user)}
      assert inspect(before(receipt), limit: :infinity) =~ "front-key"
      for value <- @values, do: refute(inspect(%{receipt | before: before(receipt)}, limit: :infinity) =~ value)
      assert [%{label: "Gate", key: nil, hinges: [%{pin: nil}]}, %{label: "Back", key: "back-key"}] = saved(station).doors

      # One that somebody has set since
      back = Repo.get_by!(Door, label: "Back")
      back |> Ecto.Changeset.change(key: "newer") |> Repo.update!()
      assert {:error, _} = Transfer.restore(receipt.id, user)
      Door |> Repo.get!(back.id) |> Ecto.Changeset.change(key: "back-key") |> Repo.update!()

      assert {:ok, %{before: nil}} = Transfer.restore(receipt.id, user)
      assert %{code: "station-code", doors: [front, back, side], stamps: [stamp]} = now = saved(station)
      assert {"front-key", "back-key", nil} = {front.key, back.key, side.key}
      assert [%{pin: "front-pin"}] = front.hinges
      assert {stamp.seal, stamp.ink_password} == {"stamp-seal", "ink-pass"}
      assert now.keeper.phone == "keeper-phone"
    end

    test "a new entry has none, for #{role}", %{station: station} = context do
      user = context[unquote(role)]
      renamed = &attributes(&1, %{"title" => "Copied"})

      # The keeper needs a phone
      assert %{problems: [problem]} = station |> bundle(user, renamed) |> plan(%{"mode" => "create"}, user)
      assert problem =~ "Phone"

      station
      |> bundle(user, &(&1 |> renamed.() |> rows("keeper", fn _ -> nil end)))
      |> import_bundle(%{"mode" => "create"}, user)

      assert %{code: nil, relay_password: nil, doors: [%{label: "Front", key: nil} | _]} =
               Station |> Repo.get_by!(title: "Copied") |> saved()
    end

    test "a value in a bundle from before isn't written, for #{role}", %{station: station} = context do
      user = context[unquote(role)]

      bundle =
        bundle(station, user, fn data ->
          data
          |> Map.delete("left_out")
          |> attributes(%{"code" => "theirs"})
          |> rows("doors", fn [front | _] -> [front |> Map.delete("left_out") |> attributes(%{"key" => "theirs"})] end)
        end)

      for target <- [%{"mode" => "update", "id" => station.id}, %{"mode" => "create"}] do
        plan = plan(bundle, target, user)
        item = hd(plan.entries)
        refute inspect({item.changes, item.source, item.params}, limit: :infinity) =~ "theirs"
        assert ["code", {"doors", nil, "key"} | _] = EntryCodec.left_out(item.source["data"])
      end

      import_bundle(bundle, %{"mode" => "update", "id" => station.id}, user)
      assert %{code: "station-code", doors: [%{key: "front-key"}]} = saved(station)
    end
  end

  test "an import from before this is undone", %{station: station, superuser: user} do
    bundle = bundle(station, user, &attributes(&1, %{"title" => "Renamed"}))
    receipt = import_bundle(bundle, %{"mode" => "update", "id" => station.id}, user)

    # It wrote the bundle's code. Its receipt says nothing of that, nor of a password
    station |> saved() |> Ecto.Changeset.change(code: "theirs") |> Repo.update!()
    [{key, _}] = Enum.to_list(receipt.after)
    {"relay-pass", before} = pop_in(before(receipt), [key, "entry", "data", "attributes", "relay_password"])
    {_digest, later} = pop_in(receipt.after, [key, "held"])
    Repo.update_all(from(r in Receipt, where: r.id == ^receipt.id), set: [before: before, after: later])

    assert {:ok, _} = Transfer.restore(receipt.id, user)
    assert %{title: "Station", code: "station-code", relay_password: "relay-pass"} = saved(station)
  end

  test "an entry whose own changeset rewrites one is reviewed", %{station: station, superuser: user} do
    bundle = bundle(station, user, &attributes(&1, %{"title" => "Recoded"}))
    plan = plan(bundle, %{"mode" => "update", "id" => station.id}, user)
    assert [%{field: "title"} | _stamps] = hd(plan.entries).changes
    assert {:ok, _} = Transfer.apply(plan, user)
    assert %{code: "another-code"} = saved(station)
  end

  defp floors(%Tower{id: id}) do
    floors = (Tower |> Repo.get!(id) |> Repo.preload(floors: [entry_blocks: [block: :refs]])).floors

    for floor <- Enum.sort_by(floors, & &1.label) do
      texts = for %{block: %{refs: [ref]}} <- floor.entry_blocks, do: ref.data.data.text
      {floor.label, floor.alarm, floor.plan && floor.plan.data.text, texts}
    end
  end

  # An import doesn't write the blocks of a row
  test "a row with blocks of its own keeps them, and what is redacted", %{superuser: user} do
    module =
      Fixtures.module!(user, "Text", "{% ref refs.body %}", refs: [Fixtures.ref("body", %{type: "text", data: %{}})])

    text = %{"type" => "text", "data" => %{"text" => "<p>One</p>"}}
    refs = [%{"uid" => "floor-ref", "name" => "body", "data" => text}]
    params = %{"uid" => "floor", "type" => "module", "module_id" => module.id, "refs" => refs}
    params = Map.put(params, "source", to_string(Floor.Blocks))
    block = %Block{} |> Block.recursive_block_changeset(params, user) |> Repo.insert!()
    blocks = [struct!(Floor.Blocks, block_id: block.id, sequence: 0)]
    floors = [%Floor{label: "One", alarm: "A1", entry_blocks: blocks}, %Floor{label: "Two", alarm: "A2"}]
    tower = Repo.insert!(%Tower{title: "Tower", floors: floors})
    assert [{"One", "A1", nil, ["<p>One</p>"]}, {"Two", "A2", nil, []}] = before = floors(tower)

    bundle = bundle(tower, user, &attributes(&1, %{"title" => "Renamed"}))
    import_bundle(bundle, %{"mode" => "update", "id" => tower.id}, user)
    assert Repo.get!(Tower, tower.id).title == "Renamed"
    assert floors(tower) == before
  end

  # Nothing says that it is the stored one
  test "a row with data that says its type is made anew, and put back by a recovery", %{superuser: user} do
    plan = %TextBlock{type: "text", data: %TextBlock.Data{text: "<p>Plan</p>"}}
    floors = [%Floor{label: "One", alarm: "A1", plan: plan}, %Floor{label: "Two", alarm: "A2"}]
    tower = Repo.insert!(%Tower{title: "Tower", floors: floors})
    before = floors(tower)
    bundle = bundle(tower, user, &attributes(&1, %{"title" => "Renamed"}))
    target = %{"mode" => "update", "id" => tower.id}
    assert [{:floors, _, :alarm}] = bundle |> plan(target, user) |> lost()

    receipt = import_bundle(bundle, target, user)
    assert [{"One", nil, "<p>Plan</p>", []}, {"Two", "A2", nil, []}] = floors(tower)
    assert {:ok, _} = Transfer.restore(receipt.id, user)
    assert floors(tower) == before
  end

  test "a password that is put in a row's map after an import refuses its recovery", %{superuser: user} do
    tower = Repo.insert!(%Tower{title: "Tower", masts: [%Mast{label: "One", settings: %{"host" => "a"}}]})
    bundle = bundle(tower, user, &attributes(&1, %{"title" => "Renamed"}))
    receipt = import_bundle(bundle, %{"mode" => "update", "id" => tower.id}, user)

    %{masts: [mast]} = tower = Repo.get!(Tower, tower.id)
    mast = %{mast | settings: %{"host" => "a", "smtp_password" => "S"}}
    tower |> Ecto.Changeset.change() |> Ecto.Changeset.put_embed(:masts, [Map.from_struct(mast)]) |> Repo.update!()

    assert {:error, _} = Transfer.restore(receipt.id, user)
    assert %{masts: [%{settings: %{"smtp_password" => "S"}}]} = Repo.get!(Tower, tower.id)
  end

  test "of two with one password, the one that goes is named", %{station: station, superuser: user} do
    relays = for host <- ~w(one two), do: %{"host" => host, "relay_password" => "R"}
    station |> saved() |> Ecto.Changeset.change(settings: %{"relays" => relays}) |> Repo.update!()
    bundle = bundle(station, user, &attributes(&1, %{"settings" => %{"relays" => [%{"host" => "two"}]}}))
    lost = bundle |> plan(%{"mode" => "update", "id" => station.id}, user) |> lost()
    assert [{:settings, nil, {"relays", nil, "relay_password"}}] == for({:settings, _, _} = field <- lost, do: field)
  end

  test "a bundle can only name what the Blueprint redacts", %{station: station, superuser: user} do
    exported = exported(station, user)

    for names <- [["title"], "code", [1], [["settings", "host"]], [["nothing", "smtp_password"]], [["settings"]], [[]]] do
      edited = put_in(exported.bundle, ["entries", Access.at(0), "data", "left_out"], names)
      assert {:ok, binary} = Archive.export(edited, exported.files)
      assert {:error, _} = Transfer.read(binary)
    end
  end
end
