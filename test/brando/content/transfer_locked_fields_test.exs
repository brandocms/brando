defmodule Brando.Content.TransferLockedFieldsTest do
  # A bundle sets no field a form locks for anyone but a superuser
  # (`LockedFields`), in either authorization mode: an image's `path`, which
  # the crop editor writes to, stays what the upload made it, on an existing
  # image and on a new one. Everything else in the bundle still imports. In the rows
  # of an entry too, which a bundle has without their ids.
  # Grouped, one at a time: it takes the authorization lock (Brando.Authorization.Groups.lock!/0),
  # which a test's sandbox transaction holds until the test ends
  use Brando.ConnCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.{Boundary, Migration, Scope}
  alias Brando.Content.Transfer
  alias Brando.Content.Transfer.Archive
  alias Brando.Factory
  alias Brando.Galleries.{Gallery, GalleryObject}
  alias Brando.Images.Crop
  alias Brando.Images.Image
  alias Brando.LockedProposalTest.{Note, Quote}
  alias Brando.LockedTransferTest.{Author, Item, Member, Person, Sheet}
  alias Brando.Pages.Page
  alias Brando.RowsTest.Tour
  alias Brando.Tenant.Storage
  alias Brando.Test.Users
  alias BrandoAdmin.Components.Form.LockedFields

  @repointed "images/transfer-locked/repointed.html"

  # What exporting and importing images takes
  @group ~w(brando.admin.access brando.utilities.read brando.utilities.update brando.images.create
            brando.images.read brando.images.update brando.images.export
            brando.galleries.create brando.galleries.read brando.galleries.update brando.galleries.export
            brando.pages.read brando.pages.export
            brando.locked_proposal_test.note.create brando.locked_proposal_test.note.read
            brando.locked_proposal_test.note.update brando.locked_proposal_test.note.export
            brando.locked_transfer_test.sheet.create brando.locked_transfer_test.sheet.read
            brando.locked_transfer_test.sheet.update brando.locked_transfer_test.sheet.export)

  defp user(:editor, :legacy), do: Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})

  defp user(:editor, :groups) do
    user = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})

    scope =
      Scope.standalone(Repo.one!(from u in Brando.Users.User, where: u.role == :superuser, order_by: u.id, limit: 1))

    join_group!(scope, user, @group, "Image editors")
    user
  end

  defp put_mode(:legacy), do: %{superuser: Users.insert_user(role: :superuser)}

  defp put_mode(:groups) do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    Boundary.put_scope(nil)
    superuser = Users.insert_user(role: :superuser)
    {:ok, _} = Migration.run()
    %{superuser: superuser}
  end

  defp image(attrs \\ []) do
    Factory.insert(
      :image,
      [path: "images/transfer-locked/own.jpg", width: 100, height: 50, title: "Saved", status: :processed] ++ attrs
    )
  end

  # A bundle of `image`, its attributes hand-edited
  defp bundle(image, user, attributes),
    do: edited(image, user, fn data -> Map.update!(data, "attributes", &Map.merge(&1, attributes)) end)

  # A bundle of `entry` with these rows, as `{the row of the entry it is made of, its attributes}`
  defp rows_bundle(entry, user, relation, rows, also \\ & &1),
    do: edited(entry, user, fn data -> update_in(also.(data), ["owned", relation], &made_of(rows, &1)) end)

  defp made_of(rows, stored) do
    for {{n, attributes}, place} <- Enum.with_index(rows), row = Enum.at(stored, n) do
      attributes = if row["attributes"]["sequence"], do: Map.put(attributes, "sequence", place), else: attributes
      Map.update!(row, "attributes", &Map.merge(&1, attributes))
    end
  end

  defp edited(%schema{id: id}, user, fun, dependencies \\ %{}) do
    assert {:ok, exported} = Transfer.export([%{schema: schema, id: id}], user, media: false)
    edited = update_in(exported.bundle, ["entries", Access.at(0), "data"], fun)
    edited = Map.update!(edited, "dependencies", &Map.merge(dependencies, &1))
    assert {:ok, binary} = Archive.export(edited, exported.files)
    assert {:ok, archive} = Transfer.read(binary)
    {archive, hd(edited["entries"])["key"]}
  end

  defp import_bundle(archive, targets, user) do
    plan = plan(archive, targets, user)
    assert {:ok, receipt} = Transfer.apply(plan, user)
    receipt
  end

  defp plan(archive, targets, user) do
    # The media it was exported with
    here =
      Map.new(archive.bundle["dependencies"], fn {token, dependency} ->
        {token, if(dependency["kind"] == "gallery", do: "create", else: dependency["source_id"])}
      end)

    assert {:ok, plan} = Transfer.preview(archive, targets, user, dependencies: here)
    assert plan.problems == [], inspect(plan.problems)
    plan
  end

  # What the preview says goes from the rows
  defp lost(plan) do
    for %{field: {_, _, _} = field, before: value, after: nil} <- hd(plan.entries).changes, do: {field, value}
  end

  defp note(quotes) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Note{
      title: "Saved",
      slug: "saved-#{n}",
      subtitle: "Stored",
      year: 2020,
      status: :draft,
      quotes: quotes
    })
  end

  defp sheet(items, author \\ nil), do: Repo.insert!(%Sheet{title: "Sheet", items: items, author: author})

  defp people(%{id: id}), do: (Sheet |> Repo.get!(id) |> Repo.preload(:people)).people
  defp items(%{id: id}), do: (Sheet |> Repo.get!(id) |> Repo.preload(:items)).items

  defp gallery(images \\ [image().id]) do
    objects = for {id, n} <- Enum.with_index(images), do: %GalleryObject{image_id: id, sequence: n}
    Repo.insert!(%Gallery{config_target: "default", gallery_objects: objects})
  end

  # The galleries that `fun` has made, and those that the rows have then
  defp made(sheet, fun) do
    before = Repo.all(from g in Gallery, select: g.id)
    assert {:ok, receipt} = fun.()
    made = Repo.all(from g in Gallery, where: g.id not in ^before, select: g.id)
    shown = for item <- items(sheet), id <- [item.photos_id, item.plans_id], id, id not in before, do: id
    {receipt, Enum.sort(made), Enum.sort(shown)}
  end

  defp pictures(gallery_id), do: Repo.all(from o in GalleryObject, where: o.gallery_id == ^gallery_id, select: o.image_id)

  defp quotes(%{id: id}), do: for(quote <- Repo.get!(Note, id).quotes, do: {quote.text, quote.credit, quote.anchor})

  for mode <- [:legacy, :groups] do
    describe "#{mode}:" do
      setup do
        put_mode(unquote(mode))
      end

      test "an update keeps a non-superuser's locked fields and takes the rest" do
        user = user(:editor, unquote(mode))
        image = image()

        {archive, key} =
          bundle(image, user, %{
            "path" => @repointed,
            "width" => 999,
            "config_target" => "image:forged",
            "cdn" => true,
            "title" => "Imported"
          })

        import_bundle(archive, %{key => %{"mode" => "update", "id" => image.id}}, user)

        saved = Repo.get!(Image, image.id)

        assert {saved.path, saved.width, saved.config_target, saved.cdn} ==
                 {image.path, 100, image.config_target, image.cdn}

        assert saved.title == %{"en" => "Imported"}
      end

      test "a new image can't be given a path by a non-superuser" do
        user = user(:editor, unquote(mode))
        {archive, key} = bundle(image(), user, %{"path" => @repointed})

        target = %{"mode" => "create", "publication" => "source"}
        assert {:ok, plan} = Transfer.preview(archive, %{key => target}, user, dependencies: %{})
        assert [problem] = plan.problems
        assert problem =~ "Path"
        refute Repo.get_by(Image, path: @repointed)
      end

      test "a superuser's bundle still writes them", %{superuser: user} do
        image = image()
        {archive, key} = bundle(image, user, %{"path" => @repointed, "width" => 999})

        import_bundle(archive, %{key => %{"mode" => "update", "id" => image.id}}, user)

        saved = Repo.get!(Image, image.id)
        assert {saved.path, saved.width} == {@repointed, 999}
      end

      test "a row that is there keeps its locked values, wherever it is, and any other is a new one" do
        user = user(:editor, unquote(mode))

        %{quotes: [one, two, same, last]} =
          note =
          note([
            %Quote{text: "One", credit: "Ann", anchor: "own", note: "Hers", tags: ["news", "sport"]},
            %Quote{text: "Two", credit: "Bob", anchor: "two"},
            %Quote{text: "Two", credit: "Eve", anchor: "two-2"},
            %Quote{text: "Four", credit: "Dan", anchor: "four", tags: ["news"]}
          ])

        imported = %{"credit" => "Imported", "anchor" => "imported", "note" => "Imported", "tags" => ["sport"]}

        {archive, key} =
          rows_bundle(note, user, "quotes", [
            {1, imported},
            {0, imported},
            {2, imported},
            {3, Map.put(imported, "text", "Another")},
            {1, imported}
          ])

        plan = plan(archive, %{key => %{"mode" => "update", "id" => note.id}}, user)

        assert lost(plan) == [
                 {{:quotes, 4, :credit}, "Dan"},
                 {{:quotes, 4, :anchor}, "four"},
                 {{:quotes, 4, :tags}, ["news"]}
               ]

        assert {:ok, receipt} = Transfer.apply(plan, user)

        assert quotes(note) == [
                 {"Two", "Bob", "two"},
                 {"One", "Ann", "own"},
                 {"Two", "Eve", "two-2"},
                 {"Another", "Desk", "another"},
                 {"Two", "Desk", "two"}
               ]

        assert [first, second, third | added] = Repo.get!(Note, note.id).quotes
        assert {first.id, second.id, third.id} == {two.id, one.id, same.id}
        assert {second.note, second.tags} == {"Hers", ["news", "sport"]}
        for row <- added, do: assert({row.note, row.tags} == {nil, nil})

        # What somebody else had in the row that went is there again
        assert {:ok, _} = Transfer.restore(receipt.id, user)
        assert List.last(quotes(note)) == {last.text, last.credit, last.anchor}
        assert Enum.map(quotes(note), &elem(&1, 1)) == ~w(Ann Bob Eve Dan)
      end

      test "a new entry's rows have what a new row in the form has" do
        user = user(:editor, unquote(mode))
        sheet = sheet([%Item{label: "One", minutes: 10, cover_id: image().id, plans: gallery(), sequence: 0}])
        {archive, key} = rows_bundle(sheet, user, "items", [{0, %{"minutes" => 20}}])
        plan = plan(archive, %{key => %{"mode" => "create", "attributes" => %{"title" => "Copied"}}}, user)
        assert lost(plan) == []
        assert {:ok, _} = Transfer.apply(plan, user)
        assert [%{label: "One", minutes: 5, cover_id: nil, plans_id: nil}] = items(Repo.get_by!(Sheet, title: "Copied"))
      end

      test "a row whose inputs two forms lock, each some of them, keeps all of them" do
        user = user(:editor, unquote(mode))

        %{quotes: [one, two]} =
          note =
          note([
            %Quote{text: "One", credit: "Ann", source: "Archive"},
            %Quote{text: "One", credit: "Bob", source: "Desk"}
          ])

        imported = %{"credit" => "Imported", "source" => "Imported"}
        {archive, key} = rows_bundle(note, user, "quotes", [{1, imported}, {0, imported}])
        plan = plan(archive, %{key => %{"mode" => "update", "id" => note.id}}, user)
        assert lost(plan) == []
        assert {:ok, _} = Transfer.apply(plan, user)

        assert for(row <- Repo.get!(Note, note.id).quotes, do: {row.id, row.credit, row.source}) ==
                 [{one.id, "Ann", "Archive"}, {two.id, "Bob", "Desk"}]
      end

      # "Desk" doesn't go when the row in its place has it too
      test "a default that a new row has too isn't named, and one that goes with its row is" do
        user = user(:editor, unquote(mode))
        quotes = for text <- ~w(One Two), do: %Quote{text: text, credit: "Desk"}
        note = note([%Quote{text: "Three", credit: "Ann"} | quotes])
        target = &%{&1 => %{"mode" => "update", "id" => note.id}}

        {archive, key} = rows_bundle(note, user, "quotes", [{0, %{"text" => "New"}}, {1, %{}}, {2, %{"text" => "Newer"}}])
        assert lost(plan(archive, target.(key), user)) == [{{:quotes, 1, :credit}, "Ann"}]

        {archive, key} = rows_bundle(note, user, "quotes", [{0, %{}}, {1, %{}}])
        assert lost(plan(archive, target.(key), user)) == [{{:quotes, 3, :credit}, "Desk"}]
      end

      # As the form asks: of the entry as it is written
      test "a new row's locked input has what the entry gives a new row, or else its default" do
        user = user(:editor, unquote(mode))

        for {title, source} <- [{"Renamed", "Of Renamed"}, {"Unread", nil}] do
          note = note([%Quote{text: "One", credit: "Ann"}])
          rename = &put_in(&1, ["attributes", "title"], title)
          {archive, key} = rows_bundle(note, user, "quotes", [{0, %{"text" => "Another"}}], rename)

          assert {:ok, _} =
                   archive |> plan(%{key => %{"mode" => "update", "id" => note.id}}, user) |> Transfer.apply(user)

          assert [%{source: ^source, credit: "Desk"}] = Repo.get!(Note, note.id).quotes
        end
      end

      test "nothing is made for a locked input, nor made twice when the import is undone" do
        user = user(:editor, unquote(mode))

        items =
          for n <- 0..1, do: %Item{label: "#{n}", photos: gallery(), plans: gallery(), cover_id: image().id, sequence: n}

        sheet = sheet(items)
        {archive, key} = rows_bundle(sheet, user, "items", [{0, %{}}, {1, %{"label" => "Another"}}])

        before =
          for item <- items(sheet), do: {item.label, pictures(item.photos_id), pictures(item.plans_id), item.cover_id}

        plan = plan(archive, %{key => %{"mode" => "update", "id" => sheet.id}}, user)
        needed = for %{dependency: %{"kind" => kind}} <- plan.dependencies, do: kind
        # The two open galleries and their pictures
        assert Enum.sort(needed) == ~w(gallery gallery image image)
        assert {receipt, [_, _] = made, made} = made(sheet, fn -> Transfer.apply(plan, user) end)
        assert {_, [_, _, _, _] = made, made} = made(sheet, fn -> Transfer.restore(receipt.id, user) end)

        assert for(
                 item <- items(sheet),
                 do: {item.label, pictures(item.photos_id), pictures(item.plans_id), item.cover_id}
               ) == before
      end

      test "people whose inputs are all locked keep theirs, and one that is added has the default" do
        user = user(:editor, unquote(mode))
        [one, two, three] = for _ <- 1..3, do: Factory.insert(:page, creator: user).id
        people = for {id, n} <- Enum.with_index([one, two]), do: %Person{page_id: id, credit: "#{n}", sequence: n}
        %{people: [first, second]} = sheet = Repo.insert!(%Sheet{title: "Sheet", people: people})
        other = Repo.insert!(%Sheet{title: "Other", people: [%Person{page_id: three, sequence: 0}]})
        target = &%{&1 => %{"mode" => "update", "id" => sheet.id}}
        people = fn -> for person <- people(sheet), do: {person.id, person.page_id, person.credit} end

        {archive, key} = rows_bundle(sheet, user, "people", [{0, %{"credit" => "Imported"}}, {1, %{}}])
        plan = plan(archive, target.(key), user)
        assert lost(plan) == []
        assert {:ok, _} = Transfer.apply(plan, user)
        assert people.() == [{first.id, one, "0"}, {second.id, two, "1"}]

        # The first is out, and another is in
        {%{bundle: %{"entries" => [%{"data" => data}], "dependencies" => dependencies}}, _} = edited(other, user, & &1)
        [added] = data["owned"]["people"]

        {archive, key} =
          edited(
            sheet,
            user,
            fn data -> update_in(data, ["owned", "people"], fn [_, second] -> [second, added] end) end,
            dependencies
          )

        plan = plan(archive, target.(key), user)
        assert lost(plan) == [{{:people, 1, :credit}, "0"}]
        assert {:ok, _} = Transfer.apply(plan, user)
        assert [{id, ^two, "1"}, {_, ^three, "Desk"}] = people.()
        assert id == second.id
      end

      # The form shows a role, and not whose it is
      test "a row that points at another record is another row" do
        user = user(:editor, unquote(mode))
        pages = for _ <- 1..2, do: Factory.insert(:page, creator: user).id
        crew = for {id, n} <- Enum.with_index(pages), do: %Member{page_id: id, role: "Cook", credit: "#{n}", sequence: n}
        %{crew: [first, second]} = sheet = Repo.insert!(%Sheet{title: "Sheet", crew: crew})
        {archive, key} = rows_bundle(sheet, user, "crew", [{1, %{}}, {0, %{}}])
        plan = plan(archive, %{key => %{"mode" => "update", "id" => sheet.id}}, user)
        assert {:ok, _} = Transfer.apply(plan, user)
        crew = Sheet |> Repo.get!(sheet.id) |> Repo.preload(:crew) |> Map.fetch!(:crew)
        assert for(member <- crew, do: {member.id, member.credit}) == [{second.id, "1"}, {first.id, "0"}]
      end

      test "a gallery that is locked by its key stays" do
        user = user(:editor, unquote(mode))

        sheet =
          Repo.insert!(%Sheet{
            title: "Sheet",
            banner: gallery(),
            items: [%Item{label: "One", sketches: gallery(), sequence: 0}]
          })

        {archive, key} = edited(sheet, user, &put_in(&1, ["attributes", "title"], "Renamed"))
        plan = plan(archive, %{key => %{"mode" => "update", "id" => sheet.id}}, user)
        assert for(%{dependency: %{"kind" => "gallery"}} = dependency <- plan.dependencies, do: dependency) == []
        assert {:ok, _} = Transfer.apply(plan, user)
        assert %{title: "Renamed", banner_id: banner} = Repo.get!(Sheet, sheet.id)
        assert banner == sheet.banner_id
        assert [%{sketches_id: sketches}] = items(sheet)
        assert sketches == hd(sheet.items).sketches_id
      end

      # An editor writes it in the one form, so a bundle does too
      test "a record that one form leaves open by its key and another locks by its name is taken" do
        user = user(:editor, unquote(mode))
        [one, two] = for _ <- 1..2, do: Factory.insert(:page, creator: user).id
        crew = for {id, n} <- Enum.with_index([one, two]), do: %Member{second_id: id, credit: "#{n}", sequence: n}
        %{crew: [first, _second]} = sheet = Repo.insert!(%Sheet{title: "Sheet", crew: crew})
        {archive, key} = rows_bundle(sheet, user, "crew", [{0, %{}}])
        assert {:ok, _} = archive |> plan(%{key => %{"mode" => "update", "id" => sheet.id}}, user) |> Transfer.apply(user)
        assert [%{credit: "0", second_id: ^one, id: id}] = (Sheet |> Repo.get!(sheet.id) |> Repo.preload(:crew)).crew
        assert id == first.id
      end

      test "a record that is locked by its key needs no place here" do
        user = user(:editor, unquote(mode))
        [home, page, stand_in] = for _ <- 1..3, do: Factory.insert(:page, creator: user).id
        crew = [%Member{page_id: page, stand_in_id: stand_in, role: "Cook", sequence: 0}]
        sheet = Repo.insert!(%Sheet{title: "Sheet", home_id: home, crew: crew})
        {archive, key} = edited(sheet, user, & &1)
        assert {:ok, plan} = Transfer.preview(archive, %{key => %{"mode" => "update", "id" => sheet.id}}, user, [])
        assert for(%{dependency: dependency} <- plan.dependencies, do: dependency["source_id"]) == [page]
      end

      # A bundle writes such a text anew, with the address the entry has here now
      test "a row is told by a text with a link to an entry" do
        user = user(:editor, unquote(mode))
        page = Factory.insert(:page, uri: "linked", creator: user, has_url: true)
        {:ok, %{id: id}} = Brando.Content.create_identifier(Brando.Pages.Page, page)
        text = &~s(<p>See<br><a href="#{&1}" data-identifier-id="#{id}">it &amp; that</a></p>)
        note = note([%Quote{text: text.("/en/before"), credit: "Ann"}, %Quote{text: "Two", credit: "Bob"}])
        {archive, key} = rows_bundle(note, user, "quotes", [{1, %{}}, {0, %{"credit" => "Imported"}}])
        plan = plan(archive, %{key => %{"mode" => "update", "id" => note.id}}, user)
        assert lost(plan) == []
        assert {:ok, _} = Transfer.apply(plan, user)
        assert [{"Two", "Bob", _}, {linked, "Ann", _}] = quotes(note)
        assert linked =~ "/en/linked"
      end

      test "a superuser's bundle still writes them in the rows", %{superuser: user} do
        note = note([%Quote{text: "One", credit: "Ann", anchor: "own"}, %Quote{text: "Two", credit: "Bob"}])
        {archive, key} = rows_bundle(note, user, "quotes", [{0, %{"credit" => "Imported"}}, {1, %{"text" => "Another"}}])
        plan = plan(archive, %{key => %{"mode" => "update", "id" => note.id}}, user)
        assert lost(plan) == []
        assert {:ok, _} = Transfer.apply(plan, user)
        assert quotes(note) == [{"One", "Imported", "own"}, {"Another", "Bob", nil}]
      end

      test "rows that are records of their own, and the one of a relation, keep theirs" do
        user = user(:editor, unquote(mode))

        items = [
          %Item{label: "One", minutes: 10, cover_id: image().id, sequence: 0},
          %Item{label: "Two", minutes: 20, sequence: 1}
        ]

        sheet = sheet(items, %Author{name: "Ann", phone: "555"})
        others = [{1, %{"label" => "Another"}}, {0, %{"minutes" => 30}}]
        author = %{"name" => "Ann, renamed", "phone" => "666"}

        {archive, key} = rows_bundle(sheet, user, "items", others, &put_in(&1, ["owned", "author", "attributes"], author))
        plan = plan(archive, %{key => %{"mode" => "update", "id" => sheet.id}}, user)
        # By name, and not what it was
        assert [{{:items, 2, :minutes}, shown}] = lost(plan)
        refute to_string(shown) =~ "20"

        assert {:ok, _} = Transfer.apply(plan, user)
        [%{cover_id: cover} = one, _two] = sheet.items

        assert [%{label: "Another", minutes: 5, cover_id: nil}, %{label: "One", minutes: 10, cover_id: ^cover} = kept] =
                 items(sheet)

        assert kept.id == one.id
        assert %{author: %{name: "Ann, renamed", phone: "555"}} = Sheet |> Repo.get!(sheet.id) |> Repo.preload(:author)
      end

      # Two rows that are alike but for their open gallery, each with a locked one
      test "a row is told by the pictures in its gallery too, as they are in the bundle" do
        user = user(:editor, unquote(mode))
        [first, second, third] = for _ <- 1..3, do: image().id

        items =
          for {photos, n} <- Enum.with_index([[first], [second], [first, third]]),
              do: %Item{label: "One", minutes: n, photos: gallery(photos), plans: gallery(), sequence: n}

        %{items: [one, two, three]} = sheet = sheet(items)
        plans = Map.new(sheet.items, &{&1.id, pictures(&1.plans_id)})

        # The third has the one of the first, which is in the bundle already
        {archive, key} =
          rows_bundle(sheet, user, "items", [{1, %{}}, {0, %{}}, {2, %{}}], fn data ->
            [%{"references" => first} | _] = data["owned"]["items"]

            update_in(data, ["owned", "items"], fn rows ->
              rows = List.update_at(rows, 2, &put_in(&1, ["references", "photos"], first["photos"]))
              for row <- rows, do: put_in(row, ["references", "plans"], first["plans"])
            end)
          end)

        plan = plan(archive, %{key => %{"mode" => "update", "id" => sheet.id}}, user)
        assert [{{:items, 3, :plans}, shown}, {{:items, 3, :minutes}, _}] = lost(plan)
        assert shown == "##{three.plans_id}"
        assert {:ok, _} = Transfer.apply(plan, user)

        assert [first, second, third] = items(sheet)
        assert {first.id, second.id, third.minutes, third.plans_id} == {two.id, one.id, 5, nil}
        refute third.id == three.id
        for row <- [first, second], do: assert(pictures(row.plans_id) == plans[row.id])
        assert [first.photos_id, second.photos_id, third.photos_id] |> Enum.uniq() |> length() == 3
        assert pictures(third.photos_id) == pictures(second.photos_id)
      end

      # The import checks what it was shown, a row's locked value too
      test "an import whose entry was saved since it was previewed is refused" do
        user = user(:editor, unquote(mode))
        note = note([%Quote{text: "One", credit: "Ann"}])
        {archive, key} = rows_bundle(note, user, "quotes", [{0, %{"text" => "Another"}}])
        plan = plan(archive, %{key => %{"mode" => "update", "id" => note.id}}, user)
        [row] = note.quotes

        note
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.put_embed(:quotes, [Ecto.Changeset.change(row, credit: "Bob")])
        |> Repo.update!()

        assert {:error, message} = Transfer.apply(plan, user)
        assert message =~ "changed after preview"
        assert quotes(note) == [{"One", "Bob", nil}]
      end

      # What may not be shown is in no fingerprint of an entry
      test "an import, or a recovery, is refused once somebody has set a locked value that isn't shown" do
        user = user(:editor, unquote(mode))
        %{items: [item]} = sheet = sheet([%Item{label: "One", sequence: 0}])
        {archive, key} = rows_bundle(sheet, user, "items", [{0, %{"label" => "Another"}}])
        target = %{key => %{"mode" => "update", "id" => sheet.id}}
        plan = plan(archive, target, user)
        assert lost(plan) == []
        item |> Ecto.Changeset.change(minutes: 20) |> Repo.update!()
        assert {:error, message} = Transfer.apply(plan, user)
        assert message =~ "changed after preview"
        assert [%{label: "One", minutes: 20}] = items(sheet)

        assert {:ok, receipt} = archive |> plan(target, user) |> Transfer.apply(user)
        [item] = items(sheet)
        item = item |> Ecto.Changeset.change(minutes: 30) |> Repo.update!()
        assert {:error, message} = Transfer.restore(receipt.id, user)
        assert message =~ "changed after this import"
        assert [%{label: "Another", minutes: 30}] = items(sheet)

        # Nor can it be told from what is stored
        item |> Ecto.Changeset.change(minutes: 5) |> Repo.update!()
        %{"held" => held} = receipt.after[key]
        refute held in for(n <- 0..60, value <- [n, [n], "#{n}"], do: Brando.Content.Definition.Value.digest(value))
        assert {:ok, _} = Transfer.restore(receipt.id, user)
        assert [%{label: "One", minutes: 20}] = items(sheet)
      end

      test "a superuser's new image still takes the bundle's path", %{superuser: user} do
        {archive, key} = bundle(image(), user, %{"path" => @repointed})

        import_bundle(archive, %{key => %{"mode" => "create", "publication" => "source"}}, user)

        assert Repo.get_by(Image, path: @repointed)
      end
    end
  end

  describe "LockedFields.held_keys/2" do
    test "holds what every form locks, and not what another form offers" do
      held = LockedFields.held_keys(Image, nil)
      assert :path in held and :width in held and :cdn in held
      refute :title in held

      # Article's `:locked` form locks these; its default form offers them
      article = LockedFields.held_keys(Brando.SyncTest.Article, nil)
      refute :subtitle in article
      refute :year in article
      assert :subtitle in LockedFields.held_keys(Brando.SyncTest.Article, Brando.SyncTest.Article.__form__(:locked))
    end

    test "a form holds its own locks and what the schema holds without one" do
      held = LockedFields.held_keys(Image, %Brando.Blueprint.Forms.Form{tabs: []})
      assert :path in held and :width in held and :cdn in held

      locked = Brando.SyncTest.Article.__form__(:locked)

      assert LockedFields.held_keys(Brando.SyncTest.Article, locked) ==
               LockedFields.keys(Brando.SyncTest.Article, locked, false)
    end
  end

  describe "LockedFields.identify_rows/4" do
    # Two rows are the same when they have the same in everything that the import writes.
    # Of each case: the relation, what is stored, what the bundle has, and which of the
    # stored ones each of those is. What is locked is another in all of them.
    #
    # Where an import writes nothing, as in the seals for anyone but a superuser, every row
    # is the same as any other, and they go by their order. That is no mistake: a stored
    # row then keeps all it has, so nothing can move to another. Were they new, each import
    # would clear what the editor can't fill in again.
    for {name, relation, stored, rows, expected} <- [
          {"all locked, told by the record they point at", :people, [%{page_id: 1}, %{page_id: 2}],
           [%{page_id: 2}, %{page_id: 3}, %{page_id: 1}], [1, nil, 0]},
          {"all locked, and nothing written", :seals, [%{}, %{}], [%{}, %{}], [0, 1]},
          {"all locked, and one taken out", :seals, [%{}, %{}], [%{}], [0]},
          {"all locked, and one added, which is the last", :seals, [%{}, %{}], [%{}, %{}, %{}], [0, 1, nil]},
          {"a record and an input", :crew, [%{page_id: 1, role: "Cook"}, %{page_id: 2, role: "Cook"}],
           [%{page_id: 2, role: "Cook"}, %{page_id: 1, role: "Host"}, %{page_id: 1, role: "Cook"}], [1, nil, 0]},
          {"no record, and an input", :crew, [%{role: "Cook"}, %{role: "Host"}], [%{role: "Host"}, %{role: nil}],
           [1, nil]},
          {"two alike", :crew, [%{page_id: 1, role: "Cook"}, %{page_id: 1, role: "Cook"}],
           [%{page_id: 1, role: "Cook"}, %{page_id: 1, role: "Cook"}, %{page_id: 1, role: "Cook"}], [0, 1, nil]},
          {"one with a gallery and one without", :items,
           [
             %{label: "One", photos: nil},
             %{label: "One", photos: %Gallery{config_target: "default", gallery_objects: [%GalleryObject{image_id: 1}]}}
           ],
           [
             %{label: "One", photos: %{"config_target" => "default", "gallery_objects" => [%{"image_id" => 1}]}},
             %{label: "One", photos: ""}
           ], [1, 0]},
          {"pictures, and how many there are", :items,
           [
             %{
               label: "One",
               photos: %Gallery{gallery_objects: [%GalleryObject{image_id: 1}, %GalleryObject{image_id: 2}]}
             }
           ],
           [
             %{label: "One", photos: %{"gallery_objects" => [%{"image_id" => 1}]}},
             %{label: "One", photos: %{"gallery_objects" => [%{"image_id" => 1}, %{"image_id" => 2}]}}
           ], [nil, 0]},
          {"a list with gaps in its numbers", :items,
           [
             %{
               label: "One",
               photos: %Gallery{
                 gallery_objects: [%GalleryObject{image_id: 1, sequence: 0}, %GalleryObject{image_id: 2, sequence: 1}]
               }
             }
           ],
           [
             %{
               label: "One",
               photos: %{"gallery_objects" => [%{"image_id" => 2, "sequence" => 1}, %{"image_id" => 1, "sequence" => 5}]}
             },
             %{
               label: "One",
               photos: %{"gallery_objects" => [%{"image_id" => 1, "sequence" => 1}, %{"image_id" => 2, "sequence" => 5}]}
             }
           ], [nil, 0]},
          {"a many-to-many that is shown, in any order", :people,
           [%{places: [%Page{id: 1}, %Page{id: 2}]}, %{places: [%Page{id: 1}]}, %{places: []}],
           [%{places: []}, %{places: [2, 1]}, %{places: [2]}, %{places: [1]}], [2, 0, nil, 1]},
          {"a many-to-many that no input shows", :crew, [%{places: [%Page{id: 1}]}, %{places: [%Page{id: 2}]}],
           [%{places: [2]}, %{places: [1]}], [1, 0]},
          {"a record that one form leaves open by its key and another locks by its name", :crew,
           [%{second_id: 1}, %{second_id: 2}], [%{second_id: 2}, %{second_id: 3}], [1, nil]},
          {"none stored", :crew, [], [%{page_id: 1, role: "Cook"}], [nil]},
          {"none in the bundle", :crew, [%{page_id: 1, role: "Cook"}], [], []},
          {"no input locked, which an import replaces as they are", :stops, [%{label: "One"}], [%{label: "One"}], [nil]}
        ] do
      @tag relation: relation, stored: stored, rows: rows, expected: expected
      test name, %{relation: relation} = c do
        schema = if relation == :stops, do: Tour, else: Sheet
        %{related: related} = schema.__schema__(:association, relation) || schema.__schema__(:embed, relation)
        locked = &Map.take(%{credit: &1, mark: &1, stand_in_id: &2}, related.__schema__(:fields))

        stored =
          for {row, n} <- Enum.with_index(c.stored),
              do: struct!(related, row |> Map.merge(locked.("Ann", 8)) |> Map.put(:id, n))

        rows =
          for row <- c.rows,
              do: row |> Map.merge(locked.("Imported", 9)) |> Map.new(fn {key, value} -> {to_string(key), value} end)

        params =
          LockedFields.identify_rows(%{to_string(relation) => rows}, schema, struct!(schema, [{relation, stored}]), false)

        assert Enum.map(params[to_string(relation)], & &1["id"]) == c.expected
      end
    end

    defp identified(rows, quotes) do
      quotes = for {quote, n} <- Enum.with_index(quotes), do: %{quote | id: "row-#{n}"}
      LockedFields.identify_rows(%{"quotes" => rows}, Note, %Note{quotes: quotes}, false)["quotes"]
    end

    test "goes by what a type says is the same, among the rows that have the rest" do
      stored = [%Quote{text: "One", term: "News"}, %Quote{text: "Two", term: "News"}, %Quote{text: "Two", term: "Sport"}]

      rows =
        for {text, term} <- [{"Two", "sport"}, {"One", "news"}, {"One", "news"}], do: %{"text" => text, "term" => term}

      assert Enum.map(identified(rows, stored), & &1["id"]) == ["row-2", "row-0", nil]
    end

    test "reads each row once, however many there are" do
      text = &~s(<p><a href="/en" data-identifier-id="#{&1}">#{&2}</a></p>)

      work = fn count ->
        stored = for n <- 1..count, do: %Quote{text: text.(n, "before")}
        rows = for n <- 1..count, do: %{"text" => text.(n, "after")}
        {:reductions, before} = Process.info(self(), :reductions)
        assert Enum.all?(identified(rows, stored), &(not is_map_key(&1, "id")))
        {:reductions, now} = Process.info(self(), :reductions)
        now - before
      end

      work.(20)
      assert work.(200) < 20 * work.(20)
    end
  end

  describe "LockedFields.lock_added_rows/1" do
    defp added(count, title) do
      quotes = for n <- 1..count, do: %{text: "#{n}"}
      Note.changeset(%Note{quotes: []}, %{title: title, quotes: quotes}, :system, nil, [])
    end

    test "puts the entry together once, however many rows are new" do
      work = fn count ->
        changeset = added(count, "Title")
        {:reductions, before} = Process.info(self(), :reductions)
        %{changes: %{quotes: quotes}} = LockedFields.lock_added_rows(changeset)
        {:reductions, now} = Process.info(self(), :reductions)
        assert Enum.all?(quotes, &(&1.changes.source == "Of Title"))
        now - before
      end

      work.(20)
      assert work.(200) < 20 * work.(20)
    end

    test "asks for none when no row is new" do
      quotes = [%Quote{id: Ecto.UUID.generate(), text: "One"}]
      params = %{title: "Unread", quotes: [%{id: hd(quotes).id, text: "Two"}]}
      LockedFields.lock_added_rows(Note.changeset(%Note{quotes: quotes}, params, :system, nil, []))
      LockedFields.hold_rows(params, Note, nil, %Note{title: "Unread", quotes: quotes})
      LockedFields.written_rows(params, Note, nil, %Note{title: "Unread", quotes: quotes})
      refute_received :asked_unread
    end

    test "asks for a one-to-one's default row when there is none" do
      added = fn sheet, author ->
        LockedFields.lock_added_rows(Sheet.changeset(sheet, %{author: author}, :system, nil, []))
      end

      added.(%Sheet{title: "Sheet", author: %Author{id: 1, name: "Ann"}}, %{id: 1, name: "Bo"})
      refute_received :asked_author

      added.(%Sheet{title: "Sheet", author: nil}, %{name: "Bo"})
      assert_received :asked_author
    end

    test "asks once for a default row that can't be made" do
      LockedFields.lock_added_rows(added(3, "Unread"))
      assert_received :asked_unread
      refute_received :asked_unread
    end
  end

  describe "the crop editor" do
    setup do
      user = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      root = Storage.current_media_root()
      dir = "images/transfer-locked-#{System.unique_integer([:positive])}"
      File.mkdir_p!(Path.join(root, dir))
      on_exit(fn -> File.rm_rf(Path.join(root, dir)) end)
      %{user: user, root: root, dir: dir}
    end

    defp jpeg do
      {:ok, image} = Elixir.Image.new(10, 10, color: :white)
      Elixir.Image.write!(image, :memory, suffix: ".jpg")
    end

    test "an editor's replace and new copy still work", %{user: user, root: root, dir: dir} do
      path = Path.join(dir, "own.jpg")
      File.write!(Path.join(root, path), "before")
      image = Factory.insert(:image, path: path, width: 100, height: 50, status: :processed)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, replaced} = Crop.save_replace(image, jpeg(), %{x: 50, y: 50}, user)
        assert {replaced.path, replaced.width, replaced.height} == {path, 10, 10}
        refute File.read!(Path.join(root, path)) == "before"

        assert {:ok, copy} = Crop.save_as_new_copy(image, jpeg(), %{x: 50, y: 50}, user)
        assert copy.path != path
        assert File.exists?(Path.join(root, copy.path))
      end)
    end

    test "an editor's replace writes a CDN image whose local original the upload removed",
         %{user: user, root: root, dir: dir} do
      path = Path.join(dir, "uploaded.jpg")
      image = Factory.insert(:image, path: path, width: 100, height: 50, status: :processed, cdn: true)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, replaced} = Crop.save_replace(image, jpeg(), %{x: 50, y: 50}, user)
        assert {replaced.path, replaced.width} == {path, 10}
        assert File.regular?(Path.join(root, path))
      end)
    end

    test "a CDN image still takes only a path under the media root that names an image",
         %{user: user, root: root, dir: dir} do
      path = Path.join(dir, "uploaded.html")
      image = Factory.insert(:image, path: path, width: 100, height: 50, status: :processed, cdn: true)

      assert {:error, :unsafe_media_path} = Crop.save_replace(image, jpeg(), %{x: 50, y: 50}, user)
      refute File.exists?(Path.join(root, path))
    end

    test "a replace writes a stored original the upload form no longer takes", %{user: user, root: root, dir: dir} do
      for name <- ~w(old.avif old.tif old.TIFF old.bmp) do
        path = Path.join(dir, name)
        File.write!(Path.join(root, path), "before")
        image = Factory.insert(:image, path: path, width: 100, height: 50, status: :processed)

        Oban.Testing.with_testing_mode(:manual, fn ->
          assert {:ok, _} = Crop.save_replace(image, jpeg(), %{x: 50, y: 50}, user)
          refute File.read!(Path.join(root, path)) == "before"
        end)
      end
    end

    test "a replace doesn't write a file that isn't an image's", %{user: user, root: root, dir: dir} do
      for name <- ~w(brochure.pdf page.html page.htm script.js noextension) do
        other = Path.join(dir, name)
        File.write!(Path.join(root, other), "untouched")
        image = Factory.insert(:image, path: other, width: 100, height: 50, status: :processed)

        assert {:error, :unsafe_media_path} = Crop.save_replace(image, jpeg(), %{x: 50, y: 50}, user)
        assert File.read!(Path.join(root, other)) == "untouched"
      end
    end

    test "a replace doesn't create a file", %{user: user, root: root, dir: dir} do
      missing = Path.join(dir, "new.jpg")
      image = Factory.insert(:image, path: missing, width: 100, height: 50, status: :processed)

      assert {:error, :unsafe_media_path} = Crop.save_replace(image, jpeg(), %{x: 50, y: 50}, user)
      refute File.exists?(Path.join(root, missing))
    end
  end
end
