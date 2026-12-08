defmodule Brando.Content.Proposals.ToolsTest do
  # Not async: sets :languages for the node
  use Brando.ConnCase, async: false
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.Tools
  alias Brando.Content.Proposals.Tools.Context
  alias Brando.Pages.Page

  setup do
    c = Brando.ProposalFixtures.context()
    Enum.each([c.identity, c.naming], &Brando.Content.create_identifier(Page, &1))

    context = %Context{
      actor: c.user,
      conversation_id: Ecto.UUID.generate(),
      attachments: %{"image1" => %{kind: :image, id: c.image.id, label: "lobby.jpg"}}
    }

    Map.put(c, :context, context)
  end

  defp apply!(proposal, c) do
    {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
    {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)
  end

  defp call!(name, args, context) do
    assert {:ok, result} = Tools.call(name, args, context)
    # Results go back to the model as JSON.
    assert {:ok, _} = Jason.encode(result)
    result
  end

  test "definitions are unique and carry JSON-schema parameters" do
    names = Enum.map(Tools.definitions(), & &1.name)
    assert names == Enum.uniq(names)
    assert Enum.all?(Tools.definitions(), &(&1.parameters.type == "object" and is_binary(&1.description)))
    refute Enum.any?(names, &(&1 =~ ~r/apply|approve|delete/))
  end

  test "tools need an authenticated actor and a known name", c do
    assert {:error, _} = Tools.call("list_content_types", %{}, %{c.context | actor: nil})
    assert {:error, _} = Tools.call("apply_proposal", %{}, c.context)
  end

  test "discovery: content types, fields, entries and outlines", c do
    %{content_types: types} = call!("list_content_types", %{}, c.context)

    assert %{block_fields: [%{field: "blocks"} | _], page_preview: true} =
             Enum.find(types, &(&1.content_type == "Brando.Pages.Page"))

    %{fields: fields} = call!("describe_content_type", %{"content_type" => "Brando.Pages.Page"}, c.context)
    names = Enum.map(fields, & &1.name)
    assert "title" in names and "uri" in names
    assert %{type: "one of published, draft, disabled, pending"} = Enum.find(fields, &(&1.name == "status"))
    # A new entry left without a language gets the site's default.
    assert %{default: "en"} = Enum.find(fields, &(&1.name == "language"))

    # Entries without block fields are listed too, but not palettes, which a
    # proposal may pick and not change.
    assert %{block_fields: []} = Enum.find(types, &(&1.content_type == "Brando.LockedProposalTest.Note"))
    refute Enum.find(types, &(&1.content_type == "Brando.Content.Palette"))

    palette = Brando.Factory.insert(:palette, name: "Evening", key: "evening")
    {:ok, _} = Brando.Content.create_identifier(Brando.Content.Palette, palette)

    # Search still finds them, by name or by listing the type.
    %{entries: found} =
      call!("search_entries", %{"query" => palette.name, "content_type" => "Brando.Content.Palette"}, c.context)

    assert Enum.any?(found, &(&1.id == palette.id and &1.content_type == "Brando.Content.Palette"))
    %{entries: listed} = call!("search_entries", %{"query" => "", "content_type" => "Brando.Content.Palette"}, c.context)
    assert Enum.any?(listed, &(&1.id == palette.id))

    %{content_type: "Brando.Content.Palette"} =
      call!("entry_outline", %{"content_type" => "Brando.Content.Palette", "id" => palette.id}, c.context)

    %{entries: entries} =
      call!(
        "search_entries",
        # The test suite registers fixture schemas without tables; scope the search.
        %{"query" => "Ident", "content_type" => "Brando.Pages.Page"},
        c.context
      )

    assert [%{content_type: "Brando.Pages.Page", id: id, title: "Identity"}] = entries
    assert id == c.identity.id

    outline = call!("entry_outline", %{"content_type" => "Brando.Pages.Page", "id" => id}, c.context)
    assert outline.live
    assert [%{texts: %{"body" => "Identity 0"}, module_name: "Text"} | _] = outline.blocks.blocks
    assert length(outline.blocks.blocks) == 3

    assert {:error, message} = Tools.call("entry_outline", %{"content_type" => "Nope", "id" => 1}, c.context)
    assert message =~ "list_content_types"
  end

  test "modules and their contracts", c do
    %{modules: modules} = call!("list_modules", %{"content_type" => "Brando.Pages.Page"}, c.context)
    assert Enum.any?(modules, &(&1.module == "local:#{c.case_module.id}"))

    contract = call!("describe_module", %{"module" => "local:#{c.case_module.id}"}, c.context)
    assert contract.insertable
    slots = Map.new(contract.slots, &{&1.name, &1.settable})
    assert slots == %{"cover" => "image", "clip" => "video", "slot" => "image or video"}
    assert [%{key: "heading", settable: "a string"}, %{key: "wide", settable: "true or false"}] = contract.variables
  end

  test "attachments and the media library", c do
    assert %{attachments: [%{alias: "image1", kind: "image", id: id}]} = call!("list_attachments", %{}, c.context)
    assert id == c.image.id

    %{assets: assets} = call!("search_assets", %{"kind" => "image", "query" => "Title one"}, c.context)
    assert Enum.any?(assets, &(&1.id == c.image.id))
    assert {:ok, %{assets: []}} = Tools.call("search_assets", %{"kind" => "file"}, c.context)
    assert {:error, _} = Tools.call("search_assets", %{"kind" => "gallery"}, c.context)
  end

  test "describe_content_type lists the languages a language field takes", c do
    language = fn content_type ->
      %{fields: fields} = call!("describe_content_type", %{"content_type" => content_type}, c.context)
      Enum.find(fields, &(&1.name == "language"))
    end

    # A translatable type takes the site's languages, and gets its default.
    assert %{
             languages: [%{code: "no", name: "Norsk"}, %{code: "en", name: "English"}],
             default: "en"
           } = language.("Brando.Pages.Page")

    # A text field called language is not one.
    plain = language.("Brando.LanguageProposalTest.Plain")
    refute Map.has_key?(plain, :languages)
    refute Map.has_key?(plain, :default)

    # A language field with a narrower set of its own lists that set.
    assert %{languages: [%{code: "en", name: "English"}]} = language.("Brando.LanguageProposalTest.English")

    # A field whose own languages are none of the site's still lists them.
    Brando.Test.Support.put_test_env(:languages, [[value: "no", text: "Norsk"]])
    assert [%{code: "no"}] = Proposals.entry_languages(Page)
    assert [%{code: "en", name: "en"}] = Proposals.entry_languages(Brando.LanguageProposalTest.English)
  end

  test "entry_outline lists an entry's language versions and whether they follow it", c do
    {:ok, source} =
      Brando.SyncTest.create_article(%{title: "Tittel", slug: "tittel", language: "no", status: "published"}, c.user)

    {:ok, english} = Brando.Translations.create_target(Brando.SyncTest.Article, source.id, :en, c.user)

    outline = call!("entry_outline", %{"content_type" => "Brando.SyncTest.Article", "id" => source.id}, c.context)
    assert %{role: "source", versions: [%{language: "en", id: id, synchronized: true}], note: note} = outline.languages
    assert id == english.id
    assert note =~ "structure and media"
    assert note =~ "sync_translation"

    # The translation is told it follows its source, until it is independent.
    outline = call!("entry_outline", %{"content_type" => "Brando.SyncTest.Article", "id" => english.id}, c.context)
    assert %{role: "target", versions: [%{id: source_id, synchronized: true}], note: note} = outline.languages
    assert source_id == source.id
    assert note =~ "synchronized translation"
    assert note =~ "sync_translation"

    {:ok, _} = Brando.Translations.make_independent(Brando.SyncTest.Article, english.id, c.user)
    outline = call!("entry_outline", %{"content_type" => "Brando.SyncTest.Article", "id" => english.id}, c.context)
    refute outline.languages.note =~ "synchronized translation"

    plain = call!("entry_outline", %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id}, c.context)
    refute Map.has_key?(plain, :languages)
  end

  test "request_media suggests library media for the editor to pick", c do
    result =
      call!("request_media", %{"kind" => "image", "reason" => "Photos", "query" => "Title one"}, c.context)

    assert %{asked: true, kind: :image, suggested: suggested} = result
    assert c.image.id in suggested
    assert %{suggested: []} = call!("request_media", %{"kind" => "video", "reason" => "Clips"}, c.context)
    assert {:error, _} = Tools.call("request_media", %{"kind" => "file", "reason" => "x"}, c.context)
  end

  test "prepare_proposal stores a version for review and refines it", c do
    op = %{
      "op" => "insert_block",
      "target" => %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id},
      "module" => "local:#{c.case_module.id}",
      "values" => %{"heading" => "Lobby"},
      "media" => %{"cover" => "image1"}
    }

    first = call!("prepare_proposal", %{"summary" => "Add the lobby", "operations" => [op]}, c.context)
    assert %{applicable: true, version: 1, effects: %{inserted_blocks: 1, live: [live]}} = first
    assert live == "Brando.Pages.Page:#{c.identity.id}"

    assert {:ok, stored} = Proposals.get(first.proposal_id, c.user)
    assert stored.summary == "Add the lobby"
    assert stored.conversation_id == c.context.conversation_id
    assert [%{media: %{"cover" => {:image, image_id}}}] = stored.operations
    assert image_id == c.image.id

    # Nothing is written by preparing.
    assert length(Brando.Content.Transfer.Catalog.load!(Page, c.identity.id, c.user).entry_blocks) == 3

    context = %{c.context | proposal_id: first.proposal_id}
    wrong = put_in(op, ["media", "cover"], %{"kind" => "video", "id" => c.video.id})
    second = call!("prepare_proposal", %{"summary" => "Add the lobby", "operations" => [wrong]}, context)
    assert %{version: 2, applicable: false, problems: [%{operation: 0, code: :wrong_media_type}]} = second

    assert {:error, message} =
             Tools.call("prepare_proposal", %{"summary" => "x", "operations" => [%{"op" => "drop_table"}]}, context)

    assert message =~ "Operation 0"

    assert {:error, message} =
             Tools.call(
               "prepare_proposal",
               %{"summary" => "x", "operations" => [put_in(op, ["media", "cover"], "image9")]},
               context
             )

    assert message =~ "image9"
  end

  describe "a connected tool's later proposal" do
    # What BrandoMCP builds for a call: the actor, no conversation.
    defp mcp(c, fields \\ []), do: struct(%Context{actor: c.user, origin: :mcp, client: "Claude Code"}, fields)

    defp heading_op(c, page, heading) do
      %{
        "op" => "insert_block",
        "target" => %{"content_type" => "Brando.Pages.Page", "id" => page.id},
        "module" => "local:#{c.case_module.id}",
        "values" => %{"heading" => heading}
      }
    end

    defp prepare(context, ops, extra \\ %{}),
      do: Tools.call("prepare_proposal", Map.merge(%{"summary" => "Lobby", "operations" => ops}, extra), context)

    defp under_review(c),
      do: c.user |> Proposals.list_external() |> Enum.filter(&(&1.status in ~w(pending approved)))

    test "after a failed attempt is version 2 of it, and one proposal waits", c do
      broken = put_in(heading_op(c, c.identity, "Lobby"), ["values", "no_such_field"], "x")
      assert {:ok, %{applicable: false, version: 1} = first} = prepare(mcp(c), [broken])
      refute Map.has_key?(first, :replaced)

      # About another page: the failed one is still replaced.
      assert {:ok, second} = prepare(mcp(c), [heading_op(c, c.naming, "Lobby")])
      assert %{applicable: true, version: 2, replaced: replaced} = second
      assert replaced == first.proposal_id
      assert [%{id: id, version: 2}] = under_review(c)
      assert id == second.proposal_id
      assert {:ok, %{status: "superseded"}} = Proposals.get(first.proposal_id, c.user)
    end

    test "touching the same entry replaces the earlier one; other entries leave it alone", c do
      assert {:ok, %{version: 1} = first} = prepare(mcp(c), [heading_op(c, c.identity, "One")])
      assert {:ok, %{version: 2, replaced: replaced}} = prepare(mcp(c), [heading_op(c, c.identity, "Two")])
      assert replaced == first.proposal_id

      assert {:ok, %{version: 1} = other} = prepare(mcp(c), [heading_op(c, c.naming, "Three")])
      refute Map.has_key?(other, :replaced)
      assert c |> under_review() |> Enum.map(& &1.version) |> Enum.sort() == [1, 2]
    end

    test "an older proposal about the same entry is replaced past a newer one about another", c do
      assert {:ok, %{version: 1} = first} = prepare(mcp(c), [heading_op(c, c.identity, "One")])
      assert {:ok, %{version: 1} = other} = prepare(mcp(c), [heading_op(c, c.naming, "Two")])

      assert {:ok, %{version: 2, replaced: replaced}} = prepare(mcp(c), [heading_op(c, c.identity, "Three")])
      assert replaced == first.proposal_id
      assert {:ok, %{status: "pending"}} = Proposals.get(other.proposal_id, c.user)
    end

    test "an expired proposal is not replaced", c do
      broken = put_in(heading_op(c, c.identity, "Lobby"), ["values", "no_such_field"], "x")
      assert {:ok, %{version: 1} = first} = prepare(mcp(c), [broken])

      Brando.Repo.update_all(
        Ecto.Query.from(r in Proposals.Record, where: r.id == ^first.proposal_id),
        set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

      assert {:ok, %{version: 1} = second} = prepare(mcp(c), [heading_op(c, c.identity, "Lobby")])
      refute Map.has_key?(second, :replaced)

      assert {:error, message} =
               prepare(mcp(c), [heading_op(c, c.identity, "x")], %{"replaces" => first.proposal_id})

      assert message =~ "no longer under review"
    end

    defp create(content_type, ref, fields),
      do: [%{"op" => "create_entry", "content_type" => content_type, "ref" => ref, "fields" => fields}]

    defp page(ref, fields),
      do: create("Brando.Pages.Page", ref, Map.merge(%{"language" => "en", "template" => "default.html"}, fields))

    defp article(ref, fields),
      do: create("Brando.SyncTest.Article", ref, Map.merge(%{"language" => "en", "title" => "News"}, fields))

    test "created entries with the same ref and different slugs are different entries", c do
      assert {:ok, %{applicable: true, version: 1}} = prepare(mcp(c), article("new", %{"slug" => "spring"}))
      assert {:ok, %{applicable: true, version: 1} = second} = prepare(mcp(c), article("new", %{"slug" => "autumn"}))
      refute Map.has_key?(second, :replaced)
      assert c |> under_review() |> length() == 2
    end

    test "a created entry with the same slug is the same entry, whatever its ref", c do
      assert {:ok, first} = prepare(mcp(c), article("spring", %{"slug" => "spring"}))
      assert {:ok, %{version: 2} = second} = prepare(mcp(c), article("news", %{"slug" => " Spring ", "title" => "x"}))
      assert second.replaced == first.proposal_id
      assert %{replaced_summary: "Lobby", replaced_version: 1} = second
      assert [_] = under_review(c)
    end

    test "the same slug in another language is another entry", c do
      assert {:ok, %{applicable: true}} = prepare(mcp(c), article("new", %{"slug" => "spring"}))
      assert {:ok, second} = prepare(mcp(c), article("new", %{"slug" => "spring", "language" => "no"}))
      assert %{version: 1} = second
      refute Map.has_key?(second, :replaced)
    end

    test "a page is told apart by its uri", c do
      assert {:ok, %{applicable: true} = first} = prepare(mcp(c), page("a", %{"title" => "About", "uri" => "about"}))
      assert {:ok, %{version: 1}} = prepare(mcp(c), page("a", %{"title" => "About", "uri" => "contact"}))

      assert {:ok, %{version: 2, replaced: replaced}} =
               prepare(mcp(c), page("b", %{"title" => "About us", "uri" => "About"}))

      assert replaced == first.proposal_id
    end

    test "fragments are told apart by key and parent key, not by title", c do
      fragment = fn ref, parent_key, key ->
        create("Brando.Pages.Fragment", ref, %{
          "title" => "Text",
          "key" => key,
          "parent_key" => parent_key,
          "language" => "en"
        })
      end

      assert {:ok, %{applicable: true, version: 1} = first} = prepare(mcp(c), fragment.("a", "footer", "text"))
      assert {:ok, %{version: 1} = second} = prepare(mcp(c), fragment.("a", "header", "text"))
      refute Map.has_key?(second, :replaced)

      assert {:ok, %{version: 2, replaced: replaced}} = prepare(mcp(c), fragment.("b", "Footer", " text "))
      assert replaced == first.proposal_id
    end

    test "a blank address is no address", c do
      assert {:ok, %{applicable: true, version: 1} = first} =
               prepare(mcp(c), article("a", %{"slug" => " ", "title" => "One"}))

      assert {:ok, %{applicable: true, version: 1} = other} =
               prepare(mcp(c), article("a", %{"slug" => "", "title" => "Two"}))

      refute Map.has_key?(other, :replaced)

      assert {:ok, %{version: 2, replaced: replaced}} = prepare(mcp(c), article("b", %{"slug" => " ", "title" => "one"}))
      assert replaced == first.proposal_id
    end

    test "a create with no slug, uri or key is told apart by its title", c do
      assert {:ok, %{applicable: true, version: 1} = first} = prepare(mcp(c), article("a", %{"title" => "Spring"}))
      assert {:ok, %{applicable: true, version: 1}} = prepare(mcp(c), article("a", %{"title" => "Autumn"}))

      assert {:ok, %{version: 2, replaced: replaced}} = prepare(mcp(c), article("b", %{"title" => " spring"}))
      assert replaced == first.proposal_id
    end

    test "another tool, or no tool name, is not the same tool", c do
      assert {:ok, first} = prepare(mcp(c), [heading_op(c, c.identity, "One")])
      assert {:ok, %{version: 1}} = prepare(mcp(c, client: "Cursor"), [heading_op(c, c.identity, "Two")])
      assert {:ok, %{version: 1}} = prepare(mcp(c, client: nil), [heading_op(c, c.identity, "Three")])
      assert {:ok, %{version: 2}} = prepare(mcp(c, client: nil), [heading_op(c, c.identity, "Four")])
      assert {:ok, %{status: "pending"}} = Proposals.get(first.proposal_id, c.user)
    end

    test "replaces names the one to replace, from the same actor and tool, still under review", c do
      assert {:ok, first} = prepare(mcp(c), [heading_op(c, c.identity, "One")])
      assert {:ok, other} = prepare(mcp(c), [heading_op(c, c.naming, "Two")])
      assert other.version == 1

      # It replaces the one named, though it is not the latest and shares no entry.
      assert {:ok, %{version: 2, replaced: replaced} = second} =
               prepare(mcp(c), [heading_op(c, c.naming, "Three")], %{"replaces" => first.proposal_id})

      assert replaced == first.proposal_id
      assert {:ok, %{status: "pending"}} = Proposals.get(other.proposal_id, c.user)

      # Superseded, unknown, another tool's, applied, another actor's.
      assert {:error, message} = prepare(mcp(c), [heading_op(c, c.identity, "x")], %{"replaces" => first.proposal_id})
      assert message =~ "no longer under review"

      for id <- [Ecto.UUID.generate(), "not-a-uuid"] do
        assert {:error, message} = prepare(mcp(c), [heading_op(c, c.identity, "x")], %{"replaces" => id})
        assert message =~ "no proposal"
      end

      assert {:error, message} =
               prepare(mcp(c, client: "Cursor"), [heading_op(c, c.identity, "x")], %{"replaces" => second.proposal_id})

      assert message =~ "no proposal"

      apply!(%{id: other.proposal_id, version: 1}, c)
      assert {:error, message} = prepare(mcp(c), [heading_op(c, c.identity, "x")], %{"replaces" => other.proposal_id})
      assert message =~ "no longer under review"

      someone = Brando.Factory.insert(:random_user)

      Brando.Repo.update_all(
        Ecto.Query.from(r in Proposals.Record, where: r.id == ^second.proposal_id),
        set: [actor_id: someone.id]
      )

      assert {:error, message} = prepare(mcp(c), [heading_op(c, c.identity, "x")], %{"replaces" => second.proposal_id})
      assert message =~ "no proposal"

      assert {:error, message} = prepare(mcp(c), [heading_op(c, c.identity, "x")], %{"replaces" => 5})
      assert message =~ "proposal_id"
    end

    # The sandbox shares one connection, so the calls run one after another
    # here: this checks the outcome, not the advisory lock in `replace!`.
    test "concurrent calls from one tool leave one proposal under review", c do
      results =
        1..4
        |> Enum.map(fn n -> Task.async(fn -> prepare(mcp(c), [heading_op(c, c.identity, "Lobby #{n}")]) end) end)
        |> Enum.map(&Task.await(&1, 30_000))

      assert Enum.all?(results, &match?({:ok, _}, &1))
      assert results |> Enum.map(fn {:ok, r} -> r.version end) |> Enum.sort() == [1, 2, 3, 4]
      assert [%{version: 4}] = under_review(c)
    end

    test "in an Assistant conversation, only the conversation's proposal is refined", c do
      assert {:ok, first} = prepare(c.context, [heading_op(c, c.identity, "One")])
      # A new conversation proposal with the same entry, and replaces ignored.
      assert {:ok, second} = prepare(c.context, [heading_op(c, c.identity, "Two")], %{"replaces" => first.proposal_id})
      assert %{version: 1} = second
      refute Map.has_key?(second, :replaced)
      assert {:ok, %{status: "pending"}} = Proposals.get(first.proposal_id, c.user)

      assert {:ok, %{version: 2}} =
               prepare(%{c.context | proposal_id: second.proposal_id}, [heading_op(c, c.identity, "Three")])
    end
  end

  describe "changing a block's module" do
    defp text_block!(c, text, sequence) do
      block =
        %Brando.Content.Block{}
        |> Brando.Content.Block.recursive_block_changeset(
          %{
            "uid" => Brando.Utils.generate_uid(),
            "type" => "module",
            "module_id" => c.text_module.id,
            "creator_id" => c.user.id,
            "source" => to_string(Page.Blocks),
            "refs" => [
              %{
                "uid" => Brando.Utils.generate_uid(),
                "name" => "body",
                "data" => %{"type" => "text", "data" => %{"text" => text}}
              }
            ]
          },
          c.user
        )
        |> Brando.Repo.insert!()

      Brando.Repo.insert!(struct(Page.Blocks, %{entry_id: c.identity.id, block_id: block.id, sequence: sequence}))
      block.uid
    end

    defp part!(c, uid) do
      call!(
        "entry_outline",
        %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id, "block_uid" => uid},
        c.context
      )
    end

    test "a text is read whole and copied to a block of another module", c do
      text =
        "<p>" <>
          String.duplicate("A long paragraph. ", 20) <> ~s(<strong>Bold</strong> and <a href="/about">a link</a>.</p>)

      old = text_block!(c, text, 10)

      [%{uid: other} | _] =
        Brando.Content.Transfer.Catalog.load!(Page, c.identity.id, c.user).entry_blocks |> Enum.map(& &1.block)

      lead =
        Brando.ProposalFixtures.module!(c.user, "Lead", "{% ref refs.lead %}",
          refs: [Brando.ProposalFixtures.ref("lead", %{type: "text", data: %{text: ""}})]
        )

      # The whole outline shortens it; one block's part shows it whole.
      outline = call!("entry_outline", %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id}, c.context)
      assert %{texts: %{"body" => short}} = Enum.find(outline.blocks.blocks, &(&1.uid == old))
      assert String.ends_with?(short, "…") and not String.contains?(short, "<")
      assert [%{texts: %{"body" => ^text}}] = part!(c, old).blocks.part

      target = %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id}
      from = %{"from" => %{"block_uid" => old, "ref" => "body"}}

      ops = [
        %{
          "op" => "insert_block",
          "target" => target,
          "module" => "local:#{lead.id}",
          "placement" => %{"after" => old},
          "uid" => "lead",
          "texts" => %{"lead" => from}
        },
        %{"op" => "set_block_text", "target" => target, "block_uid" => other, "ref" => "body", "text" => from},
        %{"op" => "delete_block", "target" => target, "block_uid" => old}
      ]

      result = call!("prepare_proposal", %{"summary" => "Make it a lead", "operations" => ops}, c.context)
      assert %{applicable: true, effects: %{inserted_blocks: 1, deletions: 1}} = result

      # The proposal holds the text itself, as the reviewer sees it.
      {:ok, proposal} = Proposals.get(result.proposal_id, c.user)
      assert [%{texts: %{"lead" => ^text}}, %{text: ^text}, _] = proposal.operations

      {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
      {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)

      assert [%{texts: %{"lead" => ^text}}] = part!(c, "lead").blocks.part
      assert [%{texts: %{"body" => ^text}}] = part!(c, other).blocks.part

      assert {:error, _} =
               Tools.call(
                 "entry_outline",
                 %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id, "block_uid" => old},
                 c.context
               )
    end

    test "a text is copied only from a saved text of the same entry and field", c do
      target = %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id}

      [%{uid: block} | _] =
        Brando.Content.Transfer.Catalog.load!(Page, c.identity.id, c.user).entry_blocks |> Enum.map(& &1.block)

      copy = fn from ->
        op = %{"op" => "set_block_text", "target" => target, "block_uid" => block, "ref" => "body", "text" => from}
        Tools.call("prepare_proposal", %{"summary" => "Copy", "operations" => [op]}, c.context)
      end

      assert {:error, message} = copy.(%{"from" => %{"block_uid" => "nope", "ref" => "body"}})
      assert message =~ "nope"
      assert {:error, _} = copy.(%{"from" => %{"block_uid" => block, "ref" => "missing"}})
      assert {:error, message} = copy.(%{"from" => "body"})
      assert message =~ "block_uid"

      empty = text_block!(c, "", 11)
      assert {:error, message} = copy.(%{"from" => %{"block_uid" => empty, "ref" => "body"}})
      assert message =~ "empty"

      # Markdown leaves rich text's markup out.
      notes =
        Brando.ProposalFixtures.module!(c.user, "Notes", "{% ref refs.md %}",
          refs: [Brando.ProposalFixtures.ref("md", %{type: "markdown", data: %{text: ""}})]
        )

      op = %{
        "op" => "insert_block",
        "target" => target,
        "module" => "local:#{notes.id}",
        "texts" => %{"md" => %{"from" => %{"block_uid" => block, "ref" => "body"}}}
      }

      assert {:error, message} = Tools.call("prepare_proposal", %{"summary" => "Copy", "operations" => [op]}, c.context)
      assert message =~ "Markdown"

      # Into a block another operation makes: a copy of a saved Markdown block.
      %{
        "op" => "insert_block",
        "target" => target,
        "module" => "local:#{notes.id}",
        "uid" => "notes",
        "texts" => %{"md" => "*Saved*"}
      }
      |> then(&call!("prepare_proposal", %{"summary" => "Notes", "operations" => [&1]}, c.context))
      |> then(&Proposals.get(&1.proposal_id, c.user))
      |> then(fn {:ok, proposal} -> apply!(proposal, c) end)

      ops = [
        %{"op" => "copy_block", "target" => target, "block_uid" => "notes", "uid" => "notes2"},
        %{
          "op" => "set_block_text",
          "target" => target,
          "block_uid" => "notes2",
          "ref" => "md",
          "text" => %{"from" => %{"block_uid" => block, "ref" => "body"}}
        }
      ]

      assert {:error, message} = Tools.call("prepare_proposal", %{"summary" => "Copy", "operations" => ops}, c.context)
      assert message =~ "Markdown"

      # A footnote belongs to the block its text is in.
      noted = text_block!(c, ~s(<p>Claim<sup data-footnote-uid="note1">1</sup></p>), 10)
      assert {:error, message} = copy.(%{"from" => %{"block_uid" => noted, "ref" => "body"}})
      assert message =~ "footnotes"

      [%{uid: elsewhere} | _] =
        Brando.Content.Transfer.Catalog.load!(Page, c.naming.id, c.user).entry_blocks |> Enum.map(& &1.block)

      assert {:error, _} = copy.(%{"from" => %{"block_uid" => elsewhere, "ref" => "body"}})
    end

    test "a part too long to show whole shows its texts shortened, and says how to copy them", c do
      uid = text_block!(c, "<p>" <> String.duplicate("Word ", 5_000) <> "</p>", 10)

      part = part!(c, uid)
      assert [%{texts: %{"body" => body}}] = part.blocks.part
      assert String.ends_with?(body, "…")
      assert part.note =~ ~s("from")
    end
  end

  describe "link variables" do
    setup c do
      button =
        Brando.ProposalFixtures.module!(c.user, "Button", "{{ cta }}{{ fixed }}",
          vars: [
            %{type: "link", key: "cta", label: "Button", link_allow_custom_text: true},
            %{type: "link", key: "fixed", label: "Fixed", link_allow_custom_text: false}
          ]
        )

      Map.put(c, :button, button)
    end

    defp propose!(c, ops) do
      result = call!("prepare_proposal", %{"summary" => "Links", "operations" => ops}, c.context)
      {:ok, proposal} = Proposals.get(result.proposal_id, c.user)
      {result, proposal}
    end

    defp button_values(c) do
      [%{values: values}] =
        call!(
          "entry_outline",
          %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id, "block_uid" => "button"},
          c.context
        ).blocks.part

      values
    end

    test "a link's text and new tab are read and set, with or without its target", c do
      contract = call!("describe_module", %{"module" => "local:#{c.button.id}"}, c.context)
      assert Enum.find(contract.variables, &(&1.key == "cta")).settable =~ ~s("text")
      assert Enum.find(contract.variables, &(&1.key == "fixed")).settable =~ "the module gives it its text"

      target = %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id}

      {%{applicable: true}, proposal} =
        propose!(c, [
          %{
            "op" => "insert_block",
            "target" => target,
            "module" => "local:#{c.button.id}",
            "uid" => "button",
            "values" => %{"cta" => %{"link" => "https://example.com/a", "text" => "Read more"}}
          }
        ])

      apply!(proposal, c)
      assert %{"cta" => %{url: "https://example.com/a", text: "Read more"}} = button_values(c)

      # Only the text and the tab: the link keeps where it points.
      set = fn values ->
        %{"op" => "set_block_values", "target" => target, "block_uid" => "button", "values" => values}
      end

      {%{applicable: true}, proposal} = propose!(c, [set.(%{"cta" => %{"text" => "Les mer", "new_tab" => true}})])

      [card] = Proposals.Review.entries(proposal)
      assert [%{values: [view]}] = card.changes
      assert view.before == "https://example.com/a · “Read more”"
      assert view.value == "“Les mer” · opens in a new tab"

      apply!(proposal, c)
      assert button_values(c)["cta"] == %{url: "https://example.com/a", text: "Les mer", new_tab: true}

      # To an entry, back to its default text: the entry's title.
      entry = %{"content_type" => "Brando.Pages.Page", "id" => c.naming.id}
      {%{applicable: true}, proposal} = propose!(c, [set.(%{"cta" => %{"link" => entry, "text" => ""}})])
      apply!(proposal, c)
      assert %{entry: "Naming", id: id, new_tab: true} = cta = button_values(c)["cta"]
      assert id == c.naming.id
      refute Map.has_key?(cta, :text)

      # A plain URL still sets only where it points.
      {%{applicable: true}, proposal} = propose!(c, [set.(%{"fixed" => "https://example.com/b"})])
      apply!(proposal, c)
      assert button_values(c)["fixed"] == "https://example.com/b"
    end

    test "a link's text is plain, and only where the module lets it be set", c do
      target = %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id}

      insert = fn values ->
        op = %{"op" => "insert_block", "target" => target, "module" => "local:#{c.button.id}", "values" => values}
        Tools.call("prepare_proposal", %{"summary" => "Links", "operations" => [op]}, c.context)
      end

      assert {:ok, %{applicable: false, problems: [%{code: :unsupported_value, message: message}]}} =
               insert.(%{"fixed" => %{"link" => "https://example.com", "text" => "Mine"}})

      assert message =~ "fixed"

      # Clearing it would drop the module's text too.
      assert {:ok, %{applicable: false, problems: [%{code: :unsupported_value}]}} =
               insert.(%{"fixed" => %{"text" => ""}})

      assert {:ok, %{applicable: true}} = insert.(%{"fixed" => %{"link" => "https://example.com", "new_tab" => true}})
      assert {:ok, %{problems: [%{code: :unsafe_text}]}} = insert.(%{"cta" => %{"text" => "<b>Bold</b>"}})
      # A placeholder in it keeps the entry from being published, as in any text.
      {_, proposal} =
        propose!(c, [
          %{
            "op" => "insert_block",
            "target" => target,
            "module" => "local:#{c.button.id}",
            "values" => %{"cta" => %{"link" => "https://example.com", "text" => "[[button label]]"}}
          }
        ])

      assert [%{placeholders: [%{text: "button label"}]}] = Proposals.Review.entries(proposal)

      # A link to an entry the proposal creates, written flat, still names it.
      {result, _} =
        propose!(c, [
          %{
            "op" => "create_entry",
            "content_type" => "Brando.Pages.Page",
            "ref" => "case",
            "fields" => %{"title" => "Case"}
          },
          %{
            "op" => "insert_block",
            "target" => target,
            "module" => "local:#{c.button.id}",
            "values" => %{"cta" => %{"new" => "case", "text" => "The case"}}
          }
        ])

      assert Enum.any?(result.problems, &(&1.code == :draft_dependency))

      assert {:error, _} = insert.(%{"cta" => %{"text" => 5}})
      assert {:error, _} = insert.(%{"cta" => %{"link" => 5}})
      assert {:error, _} = insert.(%{"cta" => %{"new_tab" => "yes"}})
    end

    test "a link is cleared with null, and a URL link with an empty address is no link", c do
      target = %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id}
      entry = %{"content_type" => "Brando.Pages.Page", "id" => c.naming.id}

      {%{applicable: true}, proposal} =
        propose!(c, [
          %{
            "op" => "insert_block",
            "target" => target,
            "module" => "local:#{c.button.id}",
            "uid" => "button",
            "values" => %{"cta" => entry}
          }
        ])

      apply!(proposal, c)
      assert %{entry: "Naming"} = button_values(c)["cta"]

      set = fn values ->
        %{"op" => "set_block_values", "target" => target, "block_uid" => "button", "values" => values}
      end

      assert {:ok, %{applicable: false, problems: [%{code: :unsupported_value}]}} =
               Tools.call("prepare_proposal", %{"summary" => "Links", "operations" => [set.(%{"cta" => ""})]}, c.context)

      {result, proposal} = propose!(c, [set.(%{"cta" => nil})])
      assert %{applicable: true} = result
      refute result[:unchanged]

      apply!(proposal, c)
      assert button_values(c)["cta"] == nil
      assert %{identifier_id: nil, value: nil} = cta_var()

      # A row a URL switch left behind still holds its entry: it is no link.
      {:ok, identifier} = Brando.Content.get_identifier(Page, c.naming)

      cta_var()
      |> Ecto.Changeset.change(link_type: :url, value: "", identifier_id: identifier.id)
      |> Brando.Repo.update!()

      assert button_values(c)["cta"] == nil
      assert %{unchanged: %{operations: [_]}} = elem(propose!(c, [set.(%{"cta" => nil})]), 0)
    end

    test "in the structured form, a null link clears it and an omitted one keeps it", c do
      target = %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id}
      entry = %{"content_type" => "Brando.Pages.Page", "id" => c.naming.id}

      {%{applicable: true}, proposal} =
        propose!(c, [
          %{
            "op" => "insert_block",
            "target" => target,
            "module" => "local:#{c.button.id}",
            "uid" => "button",
            "values" => %{"cta" => entry}
          }
        ])

      apply!(proposal, c)

      set = fn values ->
        %{"op" => "set_block_values", "target" => target, "block_uid" => "button", "values" => values}
      end

      {%{applicable: true}, proposal} = propose!(c, [set.(%{"cta" => %{"text" => "Read"}})])
      apply!(proposal, c)
      assert %{entry: "Naming"} = button_values(c)["cta"]
      assert %{link_text: "Read"} = cta_var()

      {%{applicable: true}, proposal} = propose!(c, [set.(%{"cta" => %{"link" => nil, "text" => ""}})])
      apply!(proposal, c)
      assert button_values(c)["cta"] == nil
      assert %{identifier_id: nil, value: nil, link_text: nil} = cta_var()
    end

    test "a link set to where it already points, as it is stored, is unchanged", c do
      target = %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id}
      entry = %{"content_type" => "Brando.Pages.Page", "id" => c.naming.id}
      other = %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id}

      {%{applicable: true}, proposal} =
        propose!(c, [
          %{
            "op" => "insert_block",
            "target" => target,
            "module" => "local:#{c.button.id}",
            "uid" => "button",
            "values" => %{"cta" => entry}
          }
        ])

      apply!(proposal, c)

      set = fn values ->
        %{"op" => "set_block_values", "target" => target, "block_uid" => "button", "values" => values}
      end

      unchanged? = fn values -> Map.has_key?(elem(propose!(c, [set.(values)]), 0), :unchanged) end

      assert unchanged?.(%{"cta" => entry})
      assert unchanged?.(%{"cta" => %{"link" => entry}})
      refute unchanged?.(%{"cta" => other})
      refute unchanged?.(%{"cta" => %{"link" => entry, "text" => "Read"}})

      link = %{"link" => "https://example.com", "text" => "Go", "new_tab" => true}
      {%{applicable: true}, proposal} = propose!(c, [set.(%{"cta" => link})])
      apply!(proposal, c)

      assert unchanged?.(%{"cta" => link})
      assert unchanged?.(%{"cta" => %{"text" => "Go"}})
      refute unchanged?.(%{"cta" => %{link | "new_tab" => false}})
      refute unchanged?.(%{"cta" => %{link | "text" => ""}})
    end
  end

  defp cta_var do
    import Ecto.Query, only: [from: 2]

    Brando.Repo.one!(
      from v in Brando.Content.Var, join: b in assoc(v, :block), where: b.uid == "button" and v.key == "cta"
    )
  end

  test "guidance cannot make the assistant invent modules or settings", c do
    # Guidance names modules and settings the way editors see them. Whatever
    # the model makes of it, a setting the module lacks or a module the field
    # does not allow is a problem, never a write.
    base = %{
      "op" => "insert_block",
      "target" => %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id},
      "module" => "local:#{c.case_module.id}"
    }

    narrow =
      call!(
        "prepare_proposal",
        %{"summary" => "Portrait pair", "operations" => [Map.put(base, "values", %{"narrow" => true})]},
        c.context
      )

    assert %{applicable: false, problems: [%{operation: 0}]} = narrow

    invented =
      call!(
        "prepare_proposal",
        %{"summary" => "Lede", "operations" => [Map.put(base, "module", "local:999999")]},
        c.context
      )

    assert %{applicable: false, problems: [%{operation: 0}]} = invented

    assert length(Brando.Content.Transfer.Catalog.load!(Page, c.identity.id, c.user).entry_blocks) == 3
  end

  describe "media by folder" do
    alias Brando.AI.Agent
    alias Brando.Factory
    alias Brando.Media.Folder
    alias Brando.Repo

    setup c do
      {:ok, conversation} = Agent.start_conversation(c.user)

      folder = fn scope, path, parent ->
        Repo.insert!(%Folder{scope: scope, name: Path.basename(path), path: path, parent_id: parent && parent.id})
      end

      a_form = folder.("images/default", "a_form", nil)
      details = folder.("images/default", "a_form/details", a_form)
      other = folder.("images/default", "clients/a_form", nil)
      empty = folder.("images/default", "empty", nil)

      image = fn folder, name ->
        Factory.insert(:image, creator_id: c.user.id, folder_id: folder.id, path: "images/default/#{folder.path}/#{name}")
      end

      # Inserted out of name order: the folder's order is by file name.
      images = for n <- Enum.shuffle(1..25), do: image.(a_form, "photo-#{String.pad_leading("#{n}", 2, "0")}.jpg")
      nested = [image.(details, "detail-1.jpg"), image.(details, "detail-2.jpg")]
      image.(other, "client.jpg")

      Factory.insert(:image,
        creator_id: c.user.id,
        folder_id: a_form.id,
        path: "images/default/a_form/zz-gone.jpg",
        deleted_at: DateTime.utc_now()
      )

      ordered = Enum.sort_by(images, & &1.path)
      context = %{c.context | conversation_id: conversation.id, attachments: %{}}

      %{
        conversation: conversation,
        context: context,
        a_form: a_form,
        details: details,
        other: other,
        empty: empty,
        ordered: ordered,
        nested: nested
      }
    end

    test "a folder name resolves to exact folders, and an ambiguous name returns every match", c do
      %{folders: folders, more: false} = call!("find_media_folders", %{"kind" => "image", "name" => "A_Form"}, c.context)

      assert [
               %{id: a_form, path: "images/default/a_form", items: 25, items_with_subfolders: 27, subfolders: 1},
               %{id: other, path: "images/default/clients/a_form", items: 1, subfolders: 0}
             ] = folders

      assert {a_form, other} == {c.a_form.id, c.other.id}

      assert %{folders: [%{id: id}]} =
               call!("find_media_folders", %{"kind" => "image", "name" => "default/a_form/"}, c.context)

      assert id == c.a_form.id

      # A partial name matches paths.
      assert %{folders: [%{id: id}]} = call!("find_media_folders", %{"kind" => "image", "name" => "detail"}, c.context)
      assert id == c.details.id

      # An empty folder is still found, and reported as empty.
      assert %{folders: [%{items: 0, items_with_subfolders: 0}]} =
               call!("find_media_folders", %{"kind" => "image", "name" => "empty"}, c.context)

      assert %{folders: []} = call!("find_media_folders", %{"kind" => "image", "name" => "nowhere"}, c.context)

      # No images in them: video folders are empty here.
      assert %{folders: [%{items: 0}, %{items: 0}]} =
               call!("find_media_folders", %{"kind" => "video", "name" => "a_form"}, c.context)

      assert {:error, _} = Tools.call("find_media_folders", %{"kind" => "image", "name" => " "}, c.context)
    end

    test "all of a folder is attached page by page, in file name order, and never stops at 20", c do
      first = call!("attach_folder", %{"kind" => "image", "folder_id" => c.a_form.id, "limit" => 10}, c.context)

      assert %{total: 25, offset: 0, next_offset: 10, remaining: 15, subfolders: false} = first
      assert first.note =~ "10 of 25"
      assert Enum.map(first.attached, & &1.alias) == Enum.map(1..10, &"image#{&1}")
      assert Enum.map(first.attached, & &1.id) == Enum.map(Enum.take(c.ordered, 10), & &1.id)

      rest =
        call!("attach_folder", %{"kind" => "image", "folder_id" => c.a_form.id, "offset" => 10, "limit" => 50}, c.context)

      assert %{total: 25, next_offset: nil, remaining: 0, unavailable: []} = rest
      assert rest.note == "All 25 are attached."
      assert Enum.map(rest.attached, & &1.alias) == Enum.map(11..25, &"image#{&1}")

      {:ok, conversation} = Agent.get_conversation(c.conversation.id, c.user)
      assert Enum.map(conversation.attachments, & &1["id"]) == Enum.map(c.ordered, & &1.id)

      # Selecting the folder again keeps every alias.
      again = call!("attach_folder", %{"kind" => "image", "folder_id" => c.a_form.id}, c.context)
      assert Enum.all?(again.attached, &(&1.new == false))
      assert Enum.map(again.attached, & &1.alias) == Enum.map(1..25, &"image#{&1}")
      {:ok, conversation} = Agent.get_conversation(c.conversation.id, c.user)
      assert length(conversation.attachments) == 25
    end

    test "subfolders are only included when asked for", c do
      with_nested =
        call!("attach_folder", %{"kind" => "image", "folder_id" => c.a_form.id, "subfolders" => true}, c.context)

      assert %{total: 27, subfolders: true, next_offset: nil} = with_nested
      ids = Enum.map(with_nested.attached, & &1.id)
      assert Enum.all?(c.nested, &(&1.id in ids))

      assert %{total: 0, attached: [], note: "The folder is empty."} =
               call!("attach_folder", %{"kind" => "image", "folder_id" => c.empty.id}, c.context)
    end

    test "folders are attached only in the user's own conversation", c do
      assert {:error, message} =
               Tools.call("attach_folder", %{"kind" => "image", "folder_id" => c.a_form.id}, %{
                 c.context
                 | conversation_id: nil
               })

      assert message =~ "conversation"

      someone = Factory.insert(:random_user)

      assert {:error, _} =
               Tools.call("attach_folder", %{"kind" => "image", "folder_id" => c.a_form.id}, %{c.context | actor: someone})

      assert {:error, _} = Tools.call("attach_folder", %{"kind" => "image", "folder_id" => -1}, c.context)

      {:ok, conversation} = Agent.get_conversation(c.conversation.id, c.user)
      assert conversation.attachments == []
    end
  end

  describe "child blocks" do
    setup c do
      c = Brando.ProposalFixtures.multi_context(c)
      c.video |> Ecto.Changeset.change(width: 720, height: 900) |> Brando.Repo.update!()
      c
    end

    test "entry_outline nests children with media dimensions and link titles", c do
      outline = call!("entry_outline", %{"content_type" => "Brando.Pages.Page", "id" => c.work.id}, c.context)

      assert [%{uid: intro} = text, %{uid: multi, multi: true, module_name: "Projects", children: children}] =
               outline.blocks.blocks

      assert intro == c.intro_uid and multi == c.multi_uid
      refute Map.has_key?(text, :children)
      assert Enum.map(children, & &1.uid) == c.child_uids
      assert Enum.map(children, & &1.type) == ~w(module_entry module_entry module_entry)
      assert Enum.map(children, & &1.values["size"]) == ~w(100 100 50)

      assert [%{media: %{"clip" => clip}, texts: %{"info" => "Alpha"}} | _] = children
      assert clip == %{kind: :video, id: c.video.id, width: 720, height: 900, orientation: "portrait"}
      refute outline[:note]
    end

    test "entry_outline shows switched-off refs, link titles and the entry's own media", c do
      [alpha | _] = c.child_uids
      block = Brando.Repo.get_by!(Brando.Content.Block, uid: alpha) |> Brando.Repo.preload(:refs)
      Enum.each(block.refs, &(&1 |> Ecto.Changeset.change(active: &1.name != "clip") |> Brando.Repo.update!()))

      Brando.Content.create_identifier(Page, c.identity)
      {:ok, identifier} = Brando.Content.get_identifier(Page, c.identity)

      Brando.Repo.insert!(%Brando.Content.Var{
        block_id: block.id,
        type: :link,
        key: "project",
        label: "Project",
        link_type: :identifier,
        identifier_id: identifier.id
      })

      c.work |> Ecto.Changeset.change(meta_image_id: c.image.id) |> Brando.Repo.update!()

      outline = call!("entry_outline", %{"content_type" => "Brando.Pages.Page", "id" => c.work.id}, c.context)
      [_, %{children: [first | _]}] = outline.blocks.blocks
      assert first.refs_off == ["clip"]
      assert first.values["project"] == %{entry: "Identity", content_type: "Brando.Pages.Page", id: c.identity.id}
      assert %{"meta_image" => %{kind: :image, id: id, width: _, height: _}} = outline.media
      assert id == c.image.id
    end

    test "settings are described, outlined and changes that do nothing are reported", c do
      [alpha | _] = c.child_uids
      contract = call!("describe_module", %{"module" => "local:#{c.project_module.id}"}, c.context)
      clip = Enum.find(contract.slots, &(&1.name == "clip"))
      assert Enum.any?(clip.settings, &(&1.key == :autoplay))
      info = Enum.find(contract.slots, &(&1.name == "info"))
      assert [%{key: :type, type: "one of", values: values}] = info.settings
      assert :lead in values

      target = %{"content_type" => "Brando.Pages.Page", "id" => c.work.id}

      ops = [
        %{
          "op" => "set_ref_config",
          "target" => target,
          "block_uid" => alpha,
          "ref" => "clip",
          "config" => %{"loop" => true}
        },
        %{"op" => "set_block_active", "target" => target, "block_uid" => alpha, "active" => true}
      ]

      result = call!("prepare_proposal", %{"summary" => "Loop", "operations" => ops}, c.context)
      assert %{applicable: true, unchanged: %{operations: [%{operation: 1, message: message}]}} = result
      assert message =~ "already on"

      {:ok, proposal} = Proposals.get(result.proposal_id, c.user)
      {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
      {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)

      outline = call!("entry_outline", %{"content_type" => "Brando.Pages.Page", "id" => c.work.id}, c.context)
      [_, %{children: [first | _]}] = outline.blocks.blocks
      assert first.settings == %{"clip" => %{loop: true}}
    end

    test "tables are described and selection options listed", c do
      template =
        Brando.Repo.insert!(%Brando.Content.TableTemplate{
          uid: Brando.Utils.generate_uid(),
          name: "Hours",
          vars: [%Brando.Content.Var{type: :string, key: "day", label: "Day", sequence: 0}]
        })

      table = Brando.ProposalFixtures.module!(c.user, "Hours", "<table></table>", table_template_id: template.id)
      contract = call!("describe_module", %{"module" => "local:#{table.id}"}, c.context)
      assert [%{key: "day", settable: "a string"}] = contract.table

      featured =
        Brando.ProposalFixtures.module!(c.user, "Featured", "<div></div>",
          datasource: true,
          datasource_type: :selection,
          datasource_module: "Elixir.BrandoIntegration.ModuleWithDatasource",
          datasource_query: "chosen_pages"
        )

      assert %{datasource: %{type: "selection"}} =
               call!("describe_module", %{"module" => "local:#{featured.id}"}, c.context)

      {:ok, identifier} = Brando.Content.create_identifier(Page, c.identity)

      %{options: options} =
        call!("list_selection_options", %{"module" => "local:#{featured.id}", "query" => "ident"}, c.context)

      assert [%{identifier_id: id, title: "Identity", content_type: "Brando.Pages.Page"}] = options
      assert id == identifier.id

      assert {:error, _} = Tools.call("list_selection_options", %{"module" => "local:#{table.id}"}, c.context)

      # A `:single` datasource offers its options the same way.
      single =
        Brando.ProposalFixtures.module!(c.user, "Featured page", "<div></div>",
          datasource: true,
          datasource_type: :single,
          datasource_module: "Elixir.BrandoIntegration.ModuleWithDatasource",
          datasource_query: "chosen_page"
        )

      %{options: options} = call!("list_selection_options", %{"module" => "local:#{single.id}"}, c.context)
      assert Enum.any?(options, &(&1.identifier_id == identifier.id))
    end

    test "media requests suggest an entry's own media, which the assistant can also list", c do
      result =
        call!(
          "request_media",
          %{
            "kind" => "video",
            "reason" => "Clips from the project",
            "from_entry" => %{"content_type" => "Brando.Pages.Page", "id" => c.work.id}
          },
          c.context
        )

      assert c.video.id in result.suggested

      %{media: media} =
        call!("list_entry_media", %{"content_type" => "Brando.Pages.Page", "id" => c.work.id}, c.context)

      assert %{kind: :video, id: id} = Enum.find(media, &(&1.kind == :video))
      assert id == c.video.id
    end

    test "the assistant looks at media as small pictures", c do
      path = "images/looks/#{System.unique_integer([:positive])}.png"
      File.mkdir_p!(Path.dirname(Brando.Images.Utils.media_path(path)))
      Image.write!(Image.new!(800, 400, color: :red), Brando.Images.Utils.media_path(path))
      image = Brando.Factory.insert(:image, creator_id: c.user.id, path: path, sizes: %{}, width: 800, height: 400)
      on_exit(fn -> File.rm(Brando.Images.Utils.media_path(path)) end)

      result = call!("look_at_media", %{"kind" => "image", "ids" => [image.id, 999_999]}, c.context)

      assert result.look == [["image", image.id]]
      assert [%{picture: 1, id: id, orientation: "landscape"}] = result.media
      assert id == image.id
      assert result.unavailable == [999_999]

      jpeg = Brando.Content.Proposals.Looks.rendition({:image, image.id})
      assert {:ok, small} = Image.from_binary(jpeg)
      assert {256, 128, _} = Image.shape(small)
      assert Brando.Content.Proposals.Looks.rendition({:image, 999_999}) == nil
    end

    test "a long entry's outline shrinks to fit, and one part reads in full", c do
      long = String.duplicate("A long paragraph of text. ", 12)

      for n <- 1..200 do
        block =
          %Brando.Content.Block{}
          |> Brando.Content.Block.recursive_block_changeset(
            %{
              "uid" => Brando.Utils.generate_uid(),
              "type" => "module",
              "module_id" => c.text_module.id,
              "creator_id" => c.user.id,
              "source" => to_string(Page.Blocks),
              "refs" => [
                %{
                  "uid" => Brando.Utils.generate_uid(),
                  "name" => "body",
                  "data" => %{"type" => "text", "data" => %{"text" => "<p>#{n}. #{long}</p>"}}
                }
              ]
            },
            c.user
          )
          |> Brando.Repo.insert!()

        Brando.Repo.insert!(struct(Page.Blocks, %{entry_id: c.naming.id, block_id: block.id, sequence: 10 + n}))
      end

      outline = call!("entry_outline", %{"content_type" => "Brando.Pages.Page", "id" => c.naming.id}, c.context)
      assert byte_size(Jason.encode!(outline)) <= 20_000
      assert outline.note =~ "block_uid"
      assert length(outline.blocks.blocks) == 203

      assert [last | _] = Enum.reverse(outline.blocks.blocks)
      refute Map.has_key?(last, :texts)

      part =
        call!(
          "entry_outline",
          %{"content_type" => "Brando.Pages.Page", "id" => c.naming.id, "block_uid" => last.uid},
          c.context
        )

      # Whole, with its markup, as set_block_text takes it.
      assert [%{uid: uid, texts: %{"body" => body}}] = part.blocks.part
      assert uid == last.uid
      assert body == "<p>200. #{long}</p>"
      refute part[:note]
    end

    test "list_modules offers multi modules at the root", c do
      %{modules: modules} = call!("list_modules", %{"content_type" => "Brando.Pages.Page"}, c.context)
      assert %{multi: true, name: "Projects"} = Enum.find(modules, &(&1.module == "local:#{c.projects_module.id}"))
      refute Enum.any?(modules, &(&1.module == "local:#{c.project_module.id}"))
    end

    test "describe_module lists a multi module's entry modules and their variables", c do
      contract = call!("describe_module", %{"module" => "local:#{c.projects_module.id}"}, c.context)
      refute contract.insertable
      assert contract.note =~ "parent"
      assert [%{module: module, name: "Project", variables: [size]}] = contract.entries
      assert module == "local:#{c.project_module.id}"
      assert %{key: "size", options: [%{value: "50", label: "Half"}, %{value: "100", label: "Full"}]} = size

      entry = call!("describe_module", %{"module" => module}, c.context)
      assert entry.entry_of == "local:#{c.projects_module.id}"
    end

    test "prepare_proposal changes, moves and inserts children", c do
      [alpha, beta, gamma] = c.child_uids
      target = %{"content_type" => "Brando.Pages.Page", "id" => c.work.id}

      ops = [
        %{"op" => "set_block_values", "target" => target, "block_uid" => beta, "values" => %{"size" => "50"}},
        %{"op" => "move_block", "target" => target, "block_uid" => alpha, "placement" => %{"after" => gamma}},
        %{
          "op" => "insert_block",
          "target" => target,
          "module" => "local:#{c.project_module.id}",
          "parent" => c.multi_uid,
          "placement" => %{"before" => beta},
          "values" => %{"size" => "50"}
        }
      ]

      result = call!("prepare_proposal", %{"summary" => "Pair the projects", "operations" => ops}, c.context)
      assert %{applicable: true, effects: %{updated_blocks: 1, moved_blocks: 1, inserted_blocks: 1}} = result

      bad = [%{"op" => "move_block", "target" => target, "block_uid" => alpha, "placement" => %{"after" => c.intro_uid}}]
      result = call!("prepare_proposal", %{"summary" => "x", "operations" => bad}, c.context)
      # Next to a root block means to the root, which takes no project entries.
      assert %{applicable: false, problems: [%{code: :module_not_allowed}]} = result
    end
  end
end
