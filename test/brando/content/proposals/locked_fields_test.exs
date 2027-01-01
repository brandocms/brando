defmodule Brando.Content.Proposals.LockedFieldsTest do
  # A proposal writes no field the forms lock for anyone but a superuser
  # (`LockedFields.held_keys/2`), in either authorization mode, as a transfer
  # bundle doesn't. Only its author can approve and apply a proposal, and each
  # checks again, so the author's role decides.
  # Grouped, one at a time: it takes the authorization lock (Brando.Authorization.Groups.lock!/0),
  # which a test's sandbox transaction holds until the test ends
  use Brando.ConnCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.{Boundary, Migration, Scope}
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.{Codec, CreateEntry, SetFields, Tools, Translate}
  alias Brando.Factory
  alias Brando.LockedProposalTest.{Note, Quote}
  alias Brando.LockedTransferTest.{Person, Sheet}
  alias Brando.SyncLockedTest.Article
  alias Brando.Test.Users

  @group ~w(brando.admin.access brando.locked_proposal_test.note.create brando.locked_proposal_test.note.read
            brando.locked_proposal_test.note.update brando.locked_proposal_test.note.publish
            brando.sync_locked_test.article.create brando.sync_locked_test.article.read
            brando.sync_locked_test.article.update brando.locked_transfer_test.sheet.read
            brando.locked_transfer_test.sheet.update)

  defp editor(:legacy), do: Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})

  defp editor(:groups) do
    user = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})

    scope =
      Scope.standalone(Repo.one!(from u in Brando.Users.User, where: u.role == :superuser, order_by: u.id, limit: 1))

    join_group!(scope, user, @group, "Note editors")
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

  defp note(quotes \\ []) do
    Repo.insert!(%Note{
      title: "Saved",
      slug: "saved-#{System.unique_integer([:positive])}",
      subtitle: "Stored",
      year: 2020,
      status: :draft,
      quotes: quotes
    })
  end

  defp quotes(%{id: id}), do: for(quote <- Repo.get!(Note, id).quotes, do: {quote.text, quote.credit, quote.anchor})

  # An article with a quote, and its English version
  defp translation(superuser) do
    source = alone(superuser)
    {:ok, target} = Brando.Translations.create_target(Article, source.id, :en, superuser)
    {source, target}
  end

  defp alone(superuser, rows \\ %{quotes: [%{text: "Tekst", credit: "Kreditert"}]}) do
    n = System.unique_integer([:positive])
    params = Map.merge(%{title: "Tittel", slug: "laast-#{n}", language: "no", status: "draft"}, rows)
    {:ok, source} = Brando.SyncLockedTest.create_article(params, superuser)
    source
  end

  defp work(target, user) do
    args = %{"content_type" => Codec.content_type(Article), "id" => target.id}
    {:ok, work} = Tools.call("translation_work", args, %Tools.Context{actor: user})
    work
  end

  defp unit(units, input), do: Enum.find(units, &match?(["quotes", _row, ^input], String.split(&1.key, "/")))

  # A proposal of `user`'s with every text they are sent, `T text` for that of a text
  defp translated(target, user) do
    work = work(target, user)
    texts = for %{key: key, answerable: true} <- work.units, into: %{}, do: {key, "T " <> Path.basename(key)}
    op = %Translate{target: {Article, target.id}, source_digest: work.source_digest, texts: texts}
    {:ok, %{problems: []} = proposal} = Proposals.propose([op], user)
    proposal
  end

  defp lose_role(user, :legacy), do: user |> Ecto.Changeset.change(role: :editor) |> Repo.update!()

  defp lose_role(user, :groups) do
    memberships = Repo.all(from(m in Brando.Authorization.Membership, where: m.user_id == ^user.id))
    join_group!(Scope.standalone(user), user, @group, "Note editors")
    for membership <- memberships, do: Repo.delete!(membership)
    refute Boundary.superuser?(user)
    user
  end

  defp people(%{id: id}), do: (Sheet |> Repo.get!(id) |> Repo.preload(:people)).people

  defp codes(proposal), do: Enum.map(proposal.problems, & &1.code)
  defp messages(proposal), do: Enum.map(proposal.problems, & &1.message)

  defp approve_and_apply(proposal, user) do
    with {:ok, _} <- Proposals.approve(proposal.id, proposal.version, user),
         do: Proposals.apply(proposal.id, proposal.version, user)
  end

  test "undoing a change of a locked field takes the role that made it" do
    %{superuser: superuser} = put_mode(:legacy)
    note = note()
    ops = [%SetFields{target: {Note, note.id}, fields: %{subtitle: "Proposed", title: "Proposed"}}]
    {:ok, proposal} = Proposals.propose(ops, superuser)
    {:ok, _} = approve_and_apply(proposal, superuser)

    editor = superuser |> Ecto.Changeset.change(role: :editor) |> Repo.update!()
    assert {:error, message} = Proposals.undo(proposal.id, editor)
    assert message =~ "permission"
    assert %{subtitle: "Proposed", title: "Proposed"} = Repo.get!(Note, note.id)

    superuser = editor |> Ecto.Changeset.change(role: :superuser) |> Repo.update!()
    assert {:ok, _} = Proposals.undo(proposal.id, superuser)
    assert %{subtitle: "Stored", title: "Saved"} = Repo.get!(Note, note.id)
  end

  test "undoing a translation of a locked field takes the role that made it" do
    %{superuser: superuser} = put_mode(:legacy)
    n = System.unique_integer([:positive])
    params = %{title: "Tittel", slug: "laast-#{n}", subtitle: "Undertittel", language: "no", status: "draft"}
    {:ok, source} = Brando.SyncLockedTest.create_article(params, superuser)
    {:ok, target} = Brando.Translations.create_target(Article, source.id, :en, superuser)

    translate = fn texts, user ->
      args = %{"content_type" => Codec.content_type(Article), "id" => target.id}
      {:ok, work} = Tools.call("translation_work", args, %Tools.Context{actor: user})
      op = %Translate{target: {Article, target.id}, source_digest: work.source_digest, texts: texts}
      {:ok, %{problems: []} = proposal} = Proposals.propose([op], user)
      {:ok, _} = approve_and_apply(proposal, user)
      proposal
    end

    proposal = translate.(%{"title" => "Title", "subtitle" => "Subtitle"}, superuser)
    editor = superuser |> Ecto.Changeset.change(role: :editor) |> Repo.update!()
    assert {:error, message} = Proposals.undo(proposal.id, editor)
    assert message =~ "permission"
    assert %{subtitle: "Subtitle", title: "Title"} = Repo.get!(Article, target.id)

    superuser = editor |> Ecto.Changeset.change(role: :superuser) |> Repo.update!()
    assert {:ok, _} = Proposals.undo(proposal.id, superuser)
    assert %{subtitle: "Undertittel", title: "Tittel"} = Repo.get!(Article, target.id)

    # A translation of the open fields is an editor's to undo
    editor = superuser |> Ecto.Changeset.change(role: :editor) |> Repo.update!()
    proposal = translate.(%{"title" => "Title"}, editor)
    assert {:ok, _} = Proposals.undo(proposal.id, editor)
    assert %{subtitle: "Undertittel", title: "Tittel"} = Repo.get!(Article, target.id)
  end

  # A translation takes a locked field its source controls, whoever takes it
  test "a locked field the proposal took from the source is put back for its author" do
    put_mode(:legacy)
    note = note()
    Repo.update!(Ecto.Changeset.change(note, year: 2030))

    assert {:ok, _} = Brando.Revisions.set_entry_to_snapshot(Note, note.id, note, editor(:legacy))
    assert Repo.get!(Note, note.id).year == 2020
  end

  for mode <- [:legacy, :groups] do
    describe "#{mode}:" do
      setup do
        put_mode(unquote(mode))
      end

      test "a non-superuser's change of a locked field is refused, and nothing written" do
        user = editor(unquote(mode))
        note = note()
        ops = [%SetFields{target: {Note, note.id}, fields: %{subtitle: "Proposed", title: "Proposed"}}]

        assert {:ok, proposal} = Proposals.propose(ops, user)
        assert codes(proposal) == [:protected_field]
        assert {:error, _} = approve_and_apply(proposal, user)
        assert Repo.get!(Note, note.id).subtitle == "Stored"
      end

      test "a status a form locks is refused too" do
        user = editor(unquote(mode))

        assert {:ok, proposal} =
                 Proposals.prepare([%SetFields{target: {Note, note().id}, fields: %{status: "disabled"}}], user)

        assert :protected_field in codes(proposal)
      end

      test "a non-superuser's new entry can't name one" do
        user = editor(unquote(mode))
        ops = [%CreateEntry{schema: Note, ref: "new", fields: %{title: "New", subtitle: "Proposed"}}]

        assert {:ok, proposal} = Proposals.prepare(ops, user)
        assert codes(proposal) == [:protected_field]
      end

      # What it can't name, it gets as a form's new entry does, in the review's
      # preview and in the save.
      test "a non-superuser's new entry takes the locked fields' defaults and derived slug" do
        user = editor(unquote(mode))
        ops = [%CreateEntry{schema: Note, ref: "new", fields: %{title: "Første notat"}}]

        assert {:ok, proposal} = Proposals.propose(ops, user)
        assert proposal.problems == []

        assert {:ok, %{{:new, "new"} => changeset}} = Proposals.materialize(proposal, user)
        assert Ecto.Changeset.get_field(changeset, :slug) == "forste-notat"

        assert {:ok, _} = approve_and_apply(proposal, user)

        saved = Repo.get_by!(Note, title: "Første notat")
        assert {saved.slug, saved.subtitle, saved.year, saved.status} == {"forste-notat", "Standard", 2024, :draft}
      end

      test "a non-superuser's other fields still go through" do
        user = editor(unquote(mode))
        note = note()

        assert {:ok, proposal} =
                 Proposals.propose([%SetFields{target: {Note, note.id}, fields: %{title: "Proposed"}}], user)

        assert proposal.problems == []
        assert {:ok, _} = approve_and_apply(proposal, user)

        saved = Repo.get!(Note, note.id)
        assert {saved.title, saved.subtitle} == {"Proposed", "Stored"}
      end

      test "a non-superuser's change of a row's locked input is refused by name, and nothing written" do
        user = editor(unquote(mode))
        %{quotes: [row]} = note = note([%Quote{text: "Stored", credit: "Desk", anchor: "stored"}])
        kept = %{id: row.id, text: "Proposed", credit: "Desk", anchor: "stored"}

        for {rows, inputs} <- [
              {[%{kept | credit: "Proposed"}], ["quotes.credit"]},
              {[Map.delete(kept, :anchor), %{text: "New", credit: "Proposed", anchor: "n"}],
               ["quotes.anchor", "quotes.credit"]},
              {%{"0" => %{kept | anchor: ""}}, ["quotes.anchor"]}
            ] do
          ops = [%SetFields{target: {Note, note.id}, fields: %{quotes: rows, title: "Proposed"}}]
          assert {:ok, proposal} = Proposals.propose(ops, user)
          assert Enum.uniq(codes(proposal)) == [:protected_field]
          assert Enum.sort(messages(proposal)) == Enum.map(inputs, &"#{&1} cannot be changed by a proposal.")
          assert {:error, _} = approve_and_apply(proposal, user)
        end

        assert quotes(note) == [{"Stored", "Desk", "stored"}]

        ops = [%CreateEntry{schema: Note, ref: "new", fields: %{title: "New", quotes: [%{text: "New", credit: "Own"}]}}]
        assert {:ok, proposal} = Proposals.prepare(ops, user)
        assert messages(proposal) == ["quotes.credit cannot be changed by a proposal."]
      end

      # The subform's `default` row can read the entry: as it is written, as in the form
      test "an added row's locked input has what the entry gives a new row, or else its default" do
        user = editor(unquote(mode))
        sources = fn id -> for(quote <- Repo.get!(Note, id).quotes, do: {quote.source, quote.credit}) end

        for {title, source} <- [{"Renamed", "Of Renamed"}, {"Unread", nil}] do
          note = note()
          fields = %{title: title, quotes: [%{text: "New"}]}
          assert {:ok, proposal} = Proposals.propose([%SetFields{target: {Note, note.id}, fields: fields}], user)
          assert proposal.problems == []
          assert {:ok, _} = approve_and_apply(proposal, user)
          assert sources.(note.id) == [{source, "Desk"}]

          assert {:ok, proposal} = Proposals.propose([%CreateEntry{schema: Note, ref: "new", fields: fields}], user)
          assert proposal.problems == []
          assert {:ok, _} = approve_and_apply(proposal, user)
          [created] = Repo.all(from n in Note, where: n.title == ^title and n.id != ^note.id)
          assert sources.(created.id) == [{source, "Desk"}]
        end
      end

      # A proposal names the pages alone. In the form the others stay as they are too.
      test "a person that a proposal adds to a list leaves the others as they are", c do
        [one, two, three] = for _ <- 1..3, do: Factory.insert(:page).id
        people = for {id, n} <- Enum.with_index([one, two, one]), do: %Person{page_id: id, credit: "#{n}", sequence: n}

        for {user, credit} <- [{editor(unquote(mode)), "Desk"}, {c.superuser, nil}] do
          %{people: [first, second, again]} = sheet = Repo.insert!(%Sheet{title: "Sheet", people: people})
          ops = [%SetFields{target: {Sheet, sheet.id}, fields: %{people: [two, three, one]}}]
          assert {:ok, %{problems: []} = proposal} = Proposals.propose(ops, user)
          assert {:ok, _} = approve_and_apply(proposal, user)

          assert [kept, added, moved] = people(sheet)
          assert {kept.id, kept.page_id, kept.credit} == {second.id, two, "1"}
          assert {added.page_id, added.credit} == {three, credit}
          assert {moved.id, moved.page_id, moved.credit} == {first.id, one, "0"}

          assert {:ok, _} = Proposals.undo(proposal.id, user)
          assert for(row <- people(sheet), do: {row.page_id, row.credit}) == [{one, "0"}, {two, "1"}, {one, "2"}]
          assert again.credit == "2"
        end
      end

      # One that shows for another text only, and one that is a list
      test "a row's locked input that is hidden or a list is refused as any other, and stays" do
        user = editor(unquote(mode))
        locked = %{credit: "Desk", anchor: "stored", note: "Theirs", tags: ["news", "sport"]}
        %{quotes: [row]} = note = note([struct!(Quote, Map.put(locked, :text, "Stored"))])
        kept = Map.merge(locked, %{id: row.id, text: "Proposed"})

        for {input, value} <- [note: "Proposed", tags: ["sport", "news"], tags: ["news"], tags: []] do
          rows = [Map.put(kept, input, value)]
          assert {:ok, proposal} = Proposals.prepare([%SetFields{target: {Note, note.id}, fields: %{quotes: rows}}], user)
          assert messages(proposal) == ["quotes.#{input} cannot be changed by a proposal."]
        end

        rows = [kept, %{text: "Noted"}]
        assert {:ok, proposal} = Proposals.propose([%SetFields{target: {Note, note.id}, fields: %{quotes: rows}}], user)
        assert proposal.problems == []
        assert {:ok, _} = approve_and_apply(proposal, user)
        assert [stored, added] = Repo.get!(Note, note.id).quotes
        assert Map.take(stored, Map.keys(locked)) == locked
        assert {added.credit, added.note, added.tags} == {"Desk", nil, nil}
      end

      # Neither the input's default nor the slug of the text, which a save gives it
      test "a row's locked inputs that are empty are not changed by a proposal that says so" do
        user = editor(unquote(mode))
        %{quotes: [row]} = note = note([%Quote{text: "Stored"}])
        rows = [%{id: row.id, text: "Proposed", credit: nil, anchor: ""}]

        assert {:ok, proposal} = Proposals.propose([%SetFields{target: {Note, note.id}, fields: %{quotes: rows}}], user)
        assert proposal.problems == []
        assert {:ok, _} = approve_and_apply(proposal, user)
        assert quotes(note) == [{"Proposed", nil, nil}]

        assert {:ok, _} = Proposals.undo(proposal.id, user)
        assert quotes(note) == [{"Stored", nil, nil}]
      end

      # As a row that is added in the form
      test "a row a non-superuser's proposal adds has its locked inputs' defaults and derived slug" do
        user = editor(unquote(mode))
        %{quotes: [row]} = note = note([%Quote{text: "Stored"}])
        rows = [%{text: "First new"}, %{id: row.id, text: "Proposed"}, %{"text" => "New, too"}]

        assert {:ok, proposal} = Proposals.propose([%SetFields{target: {Note, note.id}, fields: %{quotes: rows}}], user)
        assert proposal.problems == []
        assert {:ok, _} = approve_and_apply(proposal, user)
        # The stored one has none of them, which the proposal doesn't say
        added = [{"First new", "Desk", "first-new"}, {"New, too", "Desk", "new-too"}]
        assert quotes(note) == List.insert_at(added, 1, {"Proposed", nil, nil})

        assert {:ok, _} = Proposals.undo(proposal.id, user)
        assert quotes(note) == [{"Stored", nil, nil}]

        fields = %{title: "New", quotes: [%{text: "Its own"}]}
        assert {:ok, proposal} = Proposals.propose([%CreateEntry{schema: Note, ref: "new", fields: fields}], user)
        assert proposal.problems == []
        assert {:ok, _} = approve_and_apply(proposal, user)
        assert quotes(Repo.get_by!(Note, title: "New")) == [{"Its own", "Desk", "its-own"}]
      end

      # Theirs to write, so nothing is put in that they didn't
      test "a row a superuser's proposal adds has what they wrote", %{superuser: user} do
        %{quotes: [row]} = note = note([%Quote{text: "Stored"}])
        rows = [%{id: row.id, text: "Stored"}, %{text: "New"}]
        assert {:ok, proposal} = Proposals.propose([%SetFields{target: {Note, note.id}, fields: %{quotes: rows}}], user)
        assert {:ok, _} = approve_and_apply(proposal, user)
        assert quotes(note) == [{"Stored", nil, nil}, {"New", nil, nil}]
      end

      test "a non-superuser's translation leaves a row's locked text out, and what they are sent does", c do
        user = editor(unquote(mode))
        {source, target} = translation(c.superuser)
        %{units: units} = work = work(target, user)
        assert %{answerable: false, locked: true, reason: _} = credit = unit(units, "credit")
        refute inspect(credit) =~ "Kreditert"
        assert %{answerable: true} = unit(units, "text")

        # Those of a translation that isn't there yet
        {:ok, %{units: units}} =
          Tools.call(
            "translation_work",
            %{"content_type" => Codec.content_type(Article), "id" => alone(c.superuser).id, "language" => "en"},
            %Tools.Context{actor: user}
          )

        refute inspect(units) =~ "Kreditert"
        assert %{answerable: true} = unit(units, "text")

        op = %Translate{target: {Article, target.id}, source_digest: work.source_digest}
        texts = %{unit(work.units, "text").key => "Text", "title" => "Title"}
        both = Map.put(texts, credit.key, "Credit")
        assert {:ok, %{problems: [%{code: :extra_key}]}} = Proposals.prepare([%{op | texts: both}], user)

        op = %{op | texts: texts}
        assert {:ok, %{problems: []} = proposal} = Proposals.propose([op], user)
        assert {:ok, _} = approve_and_apply(proposal, user)
        assert [%{text: "Text", credit: "Kreditert"}] = Repo.reload!(target).quotes
        assert {:ok, _} = Proposals.undo(proposal.id, user)
        assert [%{text: "Tekst", credit: "Kreditert"}] = Repo.reload!(target).quotes
        assert [%{text: "Tekst"}] = Repo.reload!(source).quotes
      end

      # A site can have given a row its uid, and a list any name
      test "a row's locked text is told whatever its uid or its list is called", %{superuser: superuser} do
        user = editor(unquote(mode))
        rows = [%{uid: "part/one", text: "Tekst", credit: "Kreditert"}]
        source = alone(superuser, %{quotes: rows, entry_quotes: rows})
        {:ok, target} = Brando.Translations.create_target(Article, source.id, :en, superuser)
        %{units: units} = work = work(target, user)

        for list <- ~w(quotes entry_quotes) do
          assert %{answerable: true} = Enum.find(units, &(&1.key == "#{list}/part/one/text"))
          assert %{answerable: false, locked: true} = Enum.find(units, &(&1.key == "#{list}/part/one/credit"))
        end

        refute inspect(units) =~ "Kreditert"
        {:ok, %{units: all}} = Brando.Translations.Work.translation_units(Article, target.id)
        digest = Brando.Translations.Work.token(%{type: to_string(Article), id: target.id, language: "en"}, all)
        texts = for %{key: key} <- all, into: %{}, do: {key, "English"}
        op = %Translate{target: {Article, target.id}, source_digest: digest, texts: texts}
        assert {:ok, proposal} = Proposals.prepare([op], user)
        assert codes(proposal) == [:protected_field, :protected_field]
        assert work.total == 3
      end

      test "a superuser's translation has a row's locked text", %{superuser: user} do
        {_source, target} = translation(user)
        proposal = translated(target, user)
        assert {:ok, _} = approve_and_apply(proposal, user)
        assert [%{text: "T text", credit: "T credit"}] = Repo.reload!(target).quotes
      end

      # Made when a translation could have a row's locked text
      test "a stored translation of a row's locked text is refused, and says what to do", %{superuser: user} do
        {_source, target} = translation(user)
        proposal = translated(target, user)
        {:ok, _} = Proposals.approve(proposal.id, proposal.version, user)
        lost = lose_role(user, unquote(mode))

        assert {:error, message} = Proposals.apply(proposal.id, proposal.version, lost)
        assert message =~ "Prepare it again without that text."
        assert [%{text: "Tekst", credit: "Kreditert"}] = Repo.reload!(target).quotes
      end

      test "an applied translation of a row's locked text takes the role that made it to undo", %{superuser: user} do
        {_source, target} = translation(user)
        proposal = translated(target, user)
        {:ok, _} = approve_and_apply(proposal, user)
        assert {:error, message} = Proposals.undo(proposal.id, lose_role(user, unquote(mode)))
        assert message =~ "permission"
        assert [%{credit: "T credit"}] = Repo.reload!(target).quotes
      end

      test "a superuser's proposal still writes one", %{superuser: user} do
        note = note()

        assert {:ok, proposal} =
                 Proposals.propose([%SetFields{target: {Note, note.id}, fields: %{subtitle: "Proposed"}}], user)

        assert proposal.problems == []
        assert {:ok, _} = approve_and_apply(proposal, user)
        assert Repo.get!(Note, note.id).subtitle == "Proposed"
      end

      test "a superuser's proposal still writes one in a row", %{superuser: user} do
        %{quotes: [row]} = note = note([%Quote{text: "Stored", credit: "Desk", anchor: "stored"}])
        rows = [%{id: row.id, text: "Stored", credit: "Proposed"}, %{text: "New", credit: "Own"}]

        assert {:ok, proposal} = Proposals.propose([%SetFields{target: {Note, note.id}, fields: %{quotes: rows}}], user)
        assert proposal.problems == []
        assert {:ok, _} = approve_and_apply(proposal, user)
        assert quotes(note) == [{"Stored", "Proposed", "stored"}, {"New", "Own", nil}]
      end

      test "a superuser's new entry can name one", %{superuser: user} do
        ops = [%CreateEntry{schema: Note, ref: "new", fields: %{title: "New", subtitle: "Proposed"}}]

        assert {:ok, proposal} = Proposals.prepare(ops, user)
        refute :protected_field in codes(proposal)
      end
    end
  end

  # A form's default doesn't reach a superuser, who can name the field
  test "a superuser's new entry still has to name a required locked field" do
    %{superuser: user} = put_mode(:legacy)
    ops = [%CreateEntry{schema: Note, ref: "new", fields: %{title: "New"}}]

    assert {:ok, proposal} = Proposals.prepare(ops, user)
    assert codes(proposal) == [:invalid]
  end

  # The review is of what its author would save, whoever reads it
  test "a colleague's preview of a new entry holds what its author's role holds" do
    %{superuser: superuser} = put_mode(:legacy)
    user = editor(:legacy)

    by_editor = [%CreateEntry{schema: Note, ref: "new", fields: %{title: "From an editor"}}]
    assert {:ok, proposal} = Proposals.prepare(by_editor, user)
    assert proposal.problems == []
    assert {:ok, %{{:new, "new"} => changeset}} = Proposals.materialize(proposal, superuser, shared: true)
    assert Ecto.Changeset.get_field(changeset, :slug) == "from-an-editor"

    named = %{title: "From a superuser", slug: "named", subtitle: "Named", year: 1999}
    assert {:ok, proposal} = Proposals.prepare([%CreateEntry{schema: Note, ref: "new", fields: named}], superuser)
    assert proposal.problems == []
    assert {:ok, %{{:new, "new"} => changeset}} = Proposals.materialize(proposal, user, shared: true)
    assert Ecto.Changeset.get_field(changeset, :slug) == "named"
    assert Ecto.Changeset.get_field(changeset, :subtitle) == "Named"
  end

  describe "describe_content_type" do
    defp described(user) do
      {:ok, %{fields: fields} = described} =
        Tools.call("describe_content_type", %{"content_type" => Codec.content_type(Note)}, %Tools.Context{actor: user})

      {Enum.map(fields, & &1.name), described}
    end

    test "leaves out for a non-superuser what a proposal may not name" do
      put_mode(:legacy)
      {names, _} = described(editor(:legacy))

      assert "title" in names
      assert names -- ~w(slug subtitle year status) == names
    end

    test "lists it for a superuser" do
      %{superuser: user} = put_mode(:legacy)
      {names, _} = described(user)

      assert ~w(slug status subtitle title year) -- names == []
    end
  end

  # A stored proposal is checked again at apply, on the role as it is then
  test "a proposal its author lost the superuser role since can't be applied" do
    %{superuser: user} = put_mode(:legacy)
    %{quotes: [row]} = note = note([%Quote{text: "Stored", credit: "Desk"}])

    approved =
      for fields <- [%{subtitle: "Proposed"}, %{quotes: [%{id: row.id, credit: "Proposed"}]}] do
        assert {:ok, proposal} = Proposals.propose([%SetFields{target: {Note, note.id}, fields: fields}], user)
        assert {:ok, _} = Proposals.approve(proposal.id, proposal.version, user)
        proposal
      end

    demoted = user |> Ecto.Changeset.change(role: :editor) |> Repo.update!()

    for proposal <- approved, do: assert({:error, _} = Proposals.apply(proposal.id, proposal.version, demoted))
    assert Repo.get!(Note, note.id).subtitle == "Stored"
    assert quotes(note) == [{"Stored", "Desk", nil}]
  end

  test "a superuser can't approve an editor's proposal for them" do
    %{superuser: reviewer} = put_mode(:legacy)
    note = note()

    assert {:ok, proposal} =
             Proposals.propose([%SetFields{target: {Note, note.id}, fields: %{subtitle: "Proposed"}}], editor(:legacy))

    assert {:error, message} = Proposals.approve(proposal.id, proposal.version, reviewer)
    assert message =~ "another user"
    assert Repo.get!(Note, note.id).subtitle == "Stored"
  end
end
