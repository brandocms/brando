defmodule Brando.Content.StaleBlocksTest do
  # Not async: creates tenant schemas; swaps the Mix shell
  use ExUnit.Case, async: false
  use Brando.ConnCase

  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query

  alias Brando.Content.Block
  alias Brando.Content.Blocks
  alias Brando.Content.Module
  alias Brando.Content.StaleBlocks
  alias Brando.Content.Var
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Brando.Repo

  # Receives every content event in the test process (Oban runs inline).
  defmodule Collector do
    @behaviour Brando.ContentEvents.Subscriber
    def handle_event(event), do: send(self(), {:collected, event})
  end

  # A slider module on version 3. Version 1 had a `link` variable and a
  # `title` text reference; version 3 has `cta` (link), `caption` (text),
  # `label` (string), `size` (select) and a `body` picture reference.
  setup do
    user = Factory.insert(:random_user)

    module =
      ProposalFixtures.module!(user, "Kulturslider", "<div>{{ caption }}{% ref refs.body %}</div>",
        refs: [ProposalFixtures.ref("body", %{type: "picture", data: %{}})],
        vars: [
          %{type: "link", key: "cta", label: "Call to action"},
          %{type: "text", key: "caption", label: "Caption"},
          %{type: "string", key: "label", label: "Label", value: "Default label"},
          %{
            type: "select",
            key: "size",
            label: "Size",
            value: "small",
            options: [%{label: "Small", value: "small"}, %{label: "Large", value: "large"}]
          }
        ]
      )

    module = module |> Ecto.Changeset.change(version: 3) |> Repo.update!()
    %{user: user, module: module}
  end

  # A page with one block on version 1 of the module, holding `vars` and
  # `refs` as given plus everything version 3 defines.
  defp page_with_block(c, vars, refs, title \\ "Example Hotel") do
    page = Factory.insert(:page, creator: c.user, title: title, uri: "p#{System.unique_integer([:positive])}")
    block = insert_block!(c, page, vars, refs)
    {page, block}
  end

  defp insert_block!(c, page, vars, refs, sequence \\ 0) do
    defined_vars = [
      %{"type" => "link", "key" => "cta", "label" => "Call to action"},
      %{"type" => "text", "key" => "caption", "label" => "Caption"},
      %{"type" => "string", "key" => "label", "label" => "Label", "value" => "Default label"},
      %{"type" => "select", "key" => "size", "label" => "Size", "value" => "small"}
    ]

    defined_vars = Enum.reject(defined_vars, fn var -> Enum.any?(vars, &(&1["key"] == var["key"])) end)

    defined_refs =
      if Enum.any?(refs, &(&1["name"] == "body")),
        do: [],
        else: [%{"uid" => Brando.Utils.generate_uid(), "name" => "body", "data" => %{"type" => "picture", "data" => %{}}}]

    block =
      %Block{}
      |> Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => "module",
          "module_id" => c.module.id,
          "creator_id" => c.user.id,
          "source" => to_string(join_schema(page)),
          "refs" => Enum.with_index(refs ++ defined_refs, &Map.put(&1, "sequence", &2))
        },
        c.user
      )
      |> Repo.insert!()
      |> Ecto.Changeset.change(module_version: 1)
      |> Repo.update!()

    # Stored rows, as a module that dropped a var leaves them: a block save
    # takes no var its module does not define (`Brando.Content.VarGuard`).
    (vars ++ defined_vars)
    |> Enum.with_index()
    |> Enum.each(fn {var, sequence} ->
      params = Map.put(var, "sequence", sequence)

      %Var{block_id: block.id}
      |> Var.changeset(params, c.user, nil, validate_var_values: false)
      |> Repo.insert!()
    end)

    struct(join_schema(page), %{entry_id: page.id, block_id: block.id, sequence: sequence}) |> Repo.insert!()
    block
  end

  # The join schema of the entry's blocks: `Page.Blocks`, `Template.Blocks`.
  defp join_schema(%schema{}), do: Elixir.Module.concat(schema, "Blocks")

  defp link_var(text \\ "Les mer", url \\ "https://by.no/kultur"),
    do: %{"type" => "link", "key" => "link", "label" => "Link", "value" => url, "link_text" => text}

  defp text_ref(name, text),
    do: %{
      "uid" => Brando.Utils.generate_uid(),
      "name" => name,
      "data" => %{"type" => "text", "data" => %{"text" => text}}
    }

  defp vars(block), do: Repo.all(from(v in Var, where: v.block_id == ^block.id, order_by: v.key))
  defp var(block, key), do: Enum.find(vars(block), &(&1.key == key))
  defp refs(block), do: Repo.all(from(r in Brando.Content.Ref, where: r.block_id == ^block.id))
  defp version(block), do: Repo.get!(Block, block.id).module_version

  defp report!(c) do
    {:ok, report} = StaleBlocks.report(c.module, c.user)
    report
  end

  defp revisions(page),
    do: Repo.all(from(r in Brando.Revisions.Revision, where: r.entry_id == ^page.id, order_by: r.revision))

  describe "the case from `by`" do
    test "a block on version 1 with a `link` var the module dropped: refresh leaves it, resolve drops it", c do
      {_page, block} = page_with_block(c, [link_var()], [])

      Blocks.refresh_module_in_blocks(c.module.id)
      assert version(block) == 1
      assert block.id in Blocks.list_stale_block_ids(c.module)
      assert %{status: :warning, fix: fix} = Brando.Doctor.Checks.Modules.run(Brando.Doctor.Context.new())
      assert fix =~ "mix brando.modules resolve"

      assert {:ok, %{stamped: [id]}} = StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, c.user)
      assert id == block.id
      assert version(block) == 3
      assert var(block, "link") == nil
      assert Blocks.list_stale_block_ids(c.module) == []
      assert %{status: :ok} = Brando.Doctor.Checks.Modules.run(Brando.Doctor.Context.new())
    end
  end

  describe "the Legacy Content Wrapper" do
    alias Brando.Villain.Blocks.CommentBlock
    alias Brando.Villain.Blocks.HtmlBlock
    alias Brando.Villain.Blocks.PictureBlock

    # The module brando_108 wraps free-standing Villain blocks in: one
    # `content` text ref, which holds each wrapped block's own type. A site
    # may have renamed it, so it is found by its class. On version 2: a save
    # of it before the wrapper was exempt left its blocks behind.
    setup c do
      wrapper =
        ProposalFixtures.module!(c.user, "Gammelt innhold", "{% ref refs.content %}",
          refs: [ProposalFixtures.ref("content", %{type: "text", data: %{text: ""}})]
        )

      wrapper =
        wrapper
        |> Ecto.Changeset.change(class: "legacy-content", namespace: %{"en" => "migration"}, version: 2)
        |> Repo.update!()

      %{wrapper: wrapper}
    end

    # A wrapper block on version 1 whose `content` ref holds `data`, and the
    # `vars` given. The ref row is written directly, as brando_108 writes it.
    defp wrapper_block!(c, data, vars \\ []) do
      page = Factory.insert(:page, creator: c.user, uri: "w#{System.unique_integer([:positive])}")

      block =
        %Block{}
        |> Block.recursive_block_changeset(
          %{
            "uid" => Brando.Utils.generate_uid(),
            "type" => "module",
            "module_id" => c.wrapper.id,
            "creator_id" => c.user.id,
            "source" => to_string(join_schema(page)),
            "refs" => [Map.put(text_ref("content", ""), "sequence", 0)]
          },
          c.user
        )
        |> Repo.insert!()
        |> Ecto.Changeset.change(module_version: 1)
        |> Repo.update!()

      block |> refs() |> hd() |> Ecto.Changeset.change(data: data) |> Repo.update!()

      vars
      |> Enum.with_index()
      |> Enum.each(fn {var, sequence} ->
        %Var{block_id: block.id}
        |> Var.changeset(Map.put(var, "sequence", sequence), c.user, nil, validate_var_values: false)
        |> Repo.insert!()
      end)

      struct(join_schema(page), %{entry_id: page.id, block_id: block.id, sequence: 0}) |> Repo.insert!()
      block
    end

    defp html, do: %HtmlBlock{type: "html", data: %HtmlBlock.Data{text: "<iframe src=\"https://by.no\"></iframe>"}}
    defp picture, do: %PictureBlock{type: "picture", data: %PictureBlock.Data{alt: "Fasaden"}}
    defp comment, do: %CommentBlock{type: "comment", data: %CommentBlock.Data{text: "Bytt bilde i mai"}}

    test "is found by its class, not its name", c do
      assert Module.legacy_wrapper?(c.wrapper)
      refute Module.legacy_wrapper?(c.module)
    end

    test "a wrapped ref of any type keeps no block stale, and is never offered for dropping", c do
      blocks = Enum.map([html(), picture(), comment()], &wrapper_block!(c, &1))

      assert Blocks.list_stale_block_ids(c.wrapper) == []
      assert Blocks.list_stale_block_ids(c.wrapper.id) == []
      assert Blocks.count_stale_blocks(c.wrapper) == 0
      refute Enum.any?(Blocks.count_stale_blocks_by_module(), fn {module, _} -> module.id == c.wrapper.id end)
      refute Enum.any?(StaleBlocks.modules(), &(&1.module.id == c.wrapper.id))
      assert %{status: :ok} = Brando.Doctor.Checks.Modules.run(Brando.Doctor.Context.new())

      {:ok, report} = StaleBlocks.report(c.wrapper, c.user)
      assert report.blocks == []
      assert report.groups == []

      # A refresh brings them onto the module's version and leaves what
      # they hold alone, so a later save of the module keeps them current
      Blocks.refresh_module_in_blocks(c.wrapper.id)

      for {block, data} <- Enum.zip(blocks, [html(), picture(), comment()]) do
        assert version(block) == 2
        assert [%{name: "content", data: stored}] = refs(block)
        assert stored.type == data.type
        assert stored.data == data.data
      end
    end

    test "other drift on it is still found, and only that is offered", c do
      drifted = wrapper_block!(c, picture(), [link_var()])
      wrapper_block!(c, html())

      assert Blocks.list_stale_block_ids(c.wrapper) == [drifted.id]
      assert [{%{id: id}, 1}] = Enum.filter(Blocks.count_stale_blocks_by_module(), &(elem(&1, 0).id == c.wrapper.id))
      assert id == c.wrapper.id

      {:ok, report} = StaleBlocks.report(c.wrapper, c.user)
      assert [%{id: block_id, leftovers: [%{kind: :var, key: "link"}]}] = report.blocks
      assert block_id == drifted.id
      assert [%{kind: :var, key: "link"}] = report.groups

      # A drop of `content` is no resolution: it is not a leftover
      plan = StaleBlocks.plan(report, %{{:ref, "content"} => :drop, {:var, "link"} => :drop})
      assert [%{kind: :var, key: "link", action: :drop}] = plan.changes

      assert {:ok, %{stamped: [^block_id]}} =
               StaleBlocks.apply(c.wrapper, %{{:ref, "content"} => :drop, {:var, "link"} => :drop}, c.user)

      assert [%{name: "content", data: %PictureBlock{data: %{alt: "Fasaden"}}}] = refs(drifted)
      assert version(drifted) == 2
    end

    test "a leftover ref of any type can be moved into `content`", c do
      block = wrapper_block!(c, comment())
      # A ref the wrapper never defined, as a renamed one would leave it
      %{name: "content"} = ref = hd(refs(block))
      ref |> Ecto.Changeset.change(name: "old") |> Repo.update!()

      {:ok, report} = StaleBlocks.report(c.wrapper, c.user)
      assert [%{kind: :ref, key: "old", targets: [%{key: "content", ok?: true}]}] = report.groups

      assert {:ok, %{stamped: [_]}} = StaleBlocks.apply(c.wrapper, %{{:ref, "old"} => {:map, "content"}}, c.user)
      assert [%{name: "content", data: %CommentBlock{}}] = refs(block)
    end

    # Moving a leftover into `content` deletes the wrapped ref it replaces, so
    # the revision taken before brings that ref back as a new one
    test "restoring the revision from before a leftover moved into `content` gives the wrapped ref back", c do
      block = wrapper_block!(c, picture())

      %Brando.Content.Ref{block_id: block.id, name: "old", uid: Brando.Utils.generate_uid(), sequence: 1}
      |> Ecto.Changeset.change(data: comment())
      |> Repo.insert!()

      assert {:ok, %{stamped: [_]}} = StaleBlocks.apply(c.wrapper, %{{:ref, "old"} => {:map, "content"}}, c.user)
      assert [%{name: "content", data: %CommentBlock{}}] = refs(block)

      [%{entry_id: page_id}] = Repo.all(from(j in Page.Blocks, where: j.block_id == ^block.id))
      page = Repo.get!(Page, page_id)
      assert [before | _] = revisions(page)
      assert before.description =~ "Before resolving blocks"

      assert {:ok, _} = Brando.Revisions.set_entry_to_revision(Page, page.id, before.revision, c.user)

      assert %{"content" => %PictureBlock{data: %{alt: "Fasaden"}}, "old" => %CommentBlock{}} =
               Map.new(refs(block), &{&1.name, &1.data})
    end

    test "moving a leftover into `content` lists the wrapped ref it replaces, though it shows nothing", c do
      # A picture that lost its image, as the conversion left some: no
      # preview to show
      block = wrapper_block!(c, %PictureBlock{type: "picture", data: %PictureBlock.Data{}}, [])

      %Brando.Content.Ref{block_id: block.id, name: "old", uid: Brando.Utils.generate_uid(), sequence: 1}
      |> Ecto.Changeset.change(data: comment())
      |> Repo.insert!()

      {:ok, report} = StaleBlocks.report(c.wrapper, c.user)
      plan = StaleBlocks.plan(report, %{{:ref, "old"} => {:map, "content"}})
      assert [%{key: "old", replaces: replaces}] = plan.lost
      assert replaces =~ "picture"
    end

    test "a stale block of another module is still found", c do
      wrapper_block!(c, html())
      {_page, block} = page_with_block(c, [link_var()], [])

      assert Blocks.list_stale_block_ids(c.module) == [block.id]
      assert [{module, 1}] = Blocks.count_stale_blocks_by_module()
      assert module.id == c.module.id
      assert %{status: :warning} = Brando.Doctor.Checks.Modules.run(Brando.Doctor.Context.new())
    end
  end

  describe "report/2" do
    test "lists each block's entry, versions and leftovers with their values", c do
      {page, block} = page_with_block(c, [link_var()], [text_ref("title", "<p>Kultur i <b>by</b></p>")])

      report = report!(c)
      assert report.version == 3
      assert [stale] = report.blocks
      assert stale.id == block.id
      assert stale.module_version == 1
      assert [%{label: "Example Hotel", schema: Page, id: page_id, url: url}] = stale.entries
      assert page_id == page.id
      assert url =~ "/admin"

      assert [ref, link] = stale.leftovers
      assert %{kind: :ref, key: "title", type: "text", reason: :undefined, preview: "Kultur i by"} = ref
      assert %{kind: :var, key: "link", type: :link, reason: :undefined, preview: "Les mer → https://by.no/kultur"} = link
    end

    test "a ref whose type the module changed is a leftover, and so is a block that only needs a re-sync", c do
      # Saved while `body` was a text ref. A block save keeps a ref to its
      # module's type (`Brando.Content.RefGuard`), so the old row is written
      # directly, as an earlier module version left it.
      {_page, retyped} = page_with_block(c, [], [])
      body = Enum.find(refs(retyped), &(&1.name == "body"))

      body
      |> Ecto.Changeset.change(
        data: %Brando.Villain.Blocks.TextBlock{
          type: "text",
          data: %Brando.Villain.Blocks.TextBlock.Data{text: "Was text"}
        }
      )
      |> Repo.update!()

      {_page, current} = page_with_block(c, [], [], "Clean")

      report = report!(c)
      by_id = Map.new(report.blocks, &{&1.id, &1})

      assert [%{key: "body", reason: :retyped, type: "text", defined_type: "picture"}] = by_id[retyped.id].leftovers
      assert by_id[current.id].leftovers == []
      assert by_id[current.id].problems == []
    end

    test "groups leftovers by key, with the targets they could move to", c do
      page_with_block(c, [link_var()], [])
      page_with_block(c, [link_var("Billetter", "https://by.no/billetter")], [], "Other")

      assert [group] = report!(c).groups
      assert %{kind: :var, key: "link", types: [:link], blocks: [_, _]} = group
      targets = Map.new(group.targets, &{&1.key, &1})
      assert %{ok?: true, reason: nil} = targets["cta"]
      assert %{ok?: false, reason: reason} = targets["label"]
      assert reason =~ "cannot become"
    end
  end

  describe "apply/4" do
    # The variable that was moved has the other one's key and type by then, and the other one
    # is gone
    test "restoring the revision from before a variable was moved onto another gives both back", c do
      subtitle = %{"type" => "string", "key" => "subtitle", "label" => "Subtitle", "value" => "Moved"}
      {page, block} = page_with_block(c, [subtitle], [])
      block |> var("caption") |> Ecto.Changeset.change(value: "Its own") |> Repo.update!()

      assert {:ok, %{stamped: [_]}} = StaleBlocks.apply(c.module, %{{:var, "subtitle"} => {:map, "caption"}}, c.user)
      assert %{type: :text, value: "Moved"} = var(block, "caption")
      refute var(block, "subtitle")

      assert [before | _] = revisions(page)
      assert {:ok, _} = Brando.Revisions.set_entry_to_revision(Page, page.id, before.revision, c.user)

      assert %{type: :text, value: "Its own"} = var(block, "caption")
      assert %{type: :string, value: "Moved"} = var(block, "subtitle")
      assert block |> vars() |> Enum.map(& &1.key) |> Enum.sort() == ~w(caption cta label size subtitle)
    end

    # Only one of them prints, so the text has to be under the key there is now
    test "restoring a revision from before the new key existed leaves the text where it prints", c do
      subtitle = %{"type" => "string", "key" => "subtitle", "label" => "Subtitle", "value" => "Hello"}
      {page, block} = page_with_block(c, [subtitle], [])
      block |> var("caption") |> Repo.delete!()
      {:ok, before} = Brando.Revisions.create_revision(page, c.user)

      assert {:ok, %{stamped: [_]}} = StaleBlocks.apply(c.module, %{{:var, "subtitle"} => {:map, "caption"}}, c.user)
      block |> var("caption") |> Ecto.Changeset.change(value: "Since then") |> Repo.update!()
      assert {:ok, _} = Brando.Revisions.set_entry_to_revision(Page, page.id, before.revision, c.user)

      assert %{type: :text, value: "Hello"} = var(block, "caption")
      refute var(block, "subtitle")
    end

    test "maps a var onto a renamed one of the same type, moving its value", c do
      {_page, block} = page_with_block(c, [link_var()], [])

      plan = StaleBlocks.plan(report!(c), %{{:var, "link"} => {:map, "cta"}})
      assert plan.refused == []
      assert plan.stamped == [block.id]

      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "link"} => {:map, "cta"}}, c.user, expect: plan.fingerprint)

      assert %Var{type: :link, value: "https://by.no/kultur", link_text: "Les mer", label: %{"en" => "Call to action"}} =
               var(block, "cta")

      assert var(block, "link") == nil
      assert version(block) == 3
    end

    test "says what a mapping replaces when the target already holds a value", c do
      {_page, block} =
        page_with_block(
          c,
          [link_var(), %{"type" => "link", "key" => "cta", "label" => "CTA", "value" => "https://other"}],
          []
        )

      plan = StaleBlocks.plan(report!(c), %{{:var, "link"} => {:map, "cta"}})
      assert [%{replaces: "https://other", lost: nil}] = plan.changes
      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "link"} => {:map, "cta"}}, c.user)
      assert [%Var{value: "https://by.no/kultur"}] = Enum.filter(vars(block), &(&1.key == "cta"))
    end

    test "says a mapping replaces a target that differs from the definition only where no preview shows it", c do
      # A link that opens in a new tab, with nothing else set: it previews
      # as empty, and is the editor's choice all the same
      page_with_block(
        c,
        [link_var(), %{"type" => "link", "key" => "cta", "label" => "CTA", "link_target_blank" => true}],
        []
      )

      plan = StaleBlocks.plan(report!(c), %{{:var, "link"} => {:map, "cta"}})
      assert [%{replaces: replaces}] = plan.changes
      assert is_binary(replaces)
      assert [_] = plan.lost
    end

    test "converts a string var into a text or rich text one, and refuses what would lose content", c do
      {_page, block} =
        page_with_block(c, [%{"type" => "string", "key" => "subtitle", "label" => "S", "value" => "A & B"}], [])

      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "subtitle"} => {:map, "caption"}}, c.user)
      assert %Var{type: :text, value: "A & B"} = var(block, "caption")
      assert version(block) == 3
    end

    test "a string or text var moved onto a rich text one is escaped into a paragraph", c do
      Repo.insert!(%Var{module_id: c.module.id, key: "lead", type: :rich_text, label: %{"en" => "Lead"}})

      {_page, block} =
        page_with_block(c, [%{"type" => "text", "key" => "intro", "label" => "I", "value" => "A < B\nC"}], [])

      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "intro"} => {:map, "lead"}}, c.user)
      assert %Var{type: :rich_text, value: "<p>A &lt; B<br>C</p>"} = var(block, "lead")
      assert version(block) == 3
    end

    test "refuses incompatible mappings with a reason, and changes nothing", c do
      {_page, block} =
        page_with_block(
          c,
          [
            link_var(),
            %{"type" => "text", "key" => "lines", "label" => "L", "value" => "one\ntwo"},
            %{"type" => "string", "key" => "kind", "label" => "K", "value" => "medium"}
          ],
          []
        )

      resolutions = %{
        {:var, "link"} => {:map, "label"},
        {:var, "lines"} => {:map, "label"},
        {:var, "kind"} => {:map, "size"}
      }

      plan = StaleBlocks.plan(report!(c), resolutions)
      reasons = Map.new(plan.refused, &{&1.key, &1.reason})
      assert reasons["link"] =~ "a link variable cannot become a string variable"
      assert reasons["lines"] =~ "more than one line"
      # string → select is not a conversion either
      assert reasons["kind"] =~ "cannot become"

      assert {:error, message} = StaleBlocks.apply(c.module, resolutions, c.user)
      assert message =~ "link"
      assert var(block, "link")
      assert version(block) == 1
    end

    test "a select value must be one of the target's options", c do
      {_page, block} =
        page_with_block(c, [%{"type" => "select", "key" => "width", "label" => "W", "value" => "huge"}], [])

      plan = StaleBlocks.plan(report!(c), %{{:var, "width"} => {:map, "size"}})
      assert [%{reason: reason}] = plan.refused
      assert reason =~ "“huge” is not one of its options"

      Repo.update_all(from(v in Var, where: v.block_id == ^block.id and v.key == "width"), set: [value: "large"])
      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "width"} => {:map, "size"}}, c.user)
      assert [%Var{value: "large"}] = Enum.filter(vars(block), &(&1.key == "size"))
    end

    test "maps a ref onto a defined ref of a compatible type, moving its content; refuses another type", c do
      module =
        c.module
        |> Repo.preload(:refs)
        |> then(fn module ->
          Repo.insert!(%Brando.Content.Ref{
            module_id: module.id,
            name: "intro",
            uid: Brando.Utils.generate_uid(),
            data: %Brando.Villain.Blocks.TextBlock{
              type: "text",
              data: %Brando.Villain.Blocks.TextBlock.Data{text: "Default"}
            }
          })

          module
        end)

      c = %{c | module: module}
      {_page, block} = page_with_block(c, [], [text_ref("title", "<p>Moved</p>")])

      plan = StaleBlocks.plan(report!(c), %{{:ref, "title"} => {:map, "body"}})
      assert [%{reason: reason}] = plan.refused
      assert reason =~ "a picture reference cannot hold the content of a text reference"

      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:ref, "title"} => {:map, "intro"}}, c.user)
      intro = Enum.find(refs(block), &(&1.name == "intro"))
      assert intro.data.data.text == "<p>Moved</p>"
      refute Enum.any?(refs(block), &(&1.name == "title"))
      assert version(block) == 3
    end

    test "dropping a retyped ref lets the re-sync put the module's own back", c do
      {_page, block} = page_with_block(c, [], [text_ref("body", "Was text")])

      assert {:ok, %{stamped: [_]}} = StaleBlocks.apply(c.module, %{{:ref, "body"} => :drop}, c.user)
      assert [body] = Enum.filter(refs(block), &(&1.name == "body"))
      assert %Brando.Villain.Blocks.PictureBlock{} = body.data
      assert version(block) == 3
    end

    test "resolves a leftover in every block at once, with a per-block exception", c do
      {_page, one} = page_with_block(c, [link_var()], [])
      {_page, two} = page_with_block(c, [link_var("Billetter")], [], "Other")
      {_page, three} = page_with_block(c, [link_var("Kart")], [], "Third")

      resolutions = %{{:var, "link"} => :drop, {two.id, :var, "link"} => {:map, "cta"}, {three.id, :var, "link"} => :keep}
      plan = StaleBlocks.plan(report!(c), resolutions)
      assert Enum.sort(plan.changed) == Enum.sort([one.id, two.id])
      assert plan.remaining == [three.id]
      assert [%{block_id: lost_in, lost: "Les mer → https://by.no/kultur"}] = Enum.filter(plan.changes, & &1.lost)
      assert lost_in == one.id

      assert {:ok, result} = StaleBlocks.apply(c.module, resolutions, c.user)
      assert Enum.sort(result.stamped) == Enum.sort([one.id, two.id])
      assert var(one, "link") == nil
      assert var(two, "cta").link_text == "Billetter"
      assert var(three, "link")
      assert version(three) == 1
      assert Blocks.list_stale_block_ids(c.module) == [three.id]
    end

    test "a block that only needs a re-sync is stamped", c do
      {_page, block} = page_with_block(c, [], [])
      assert {:ok, %{stamped: [_]}} = StaleBlocks.apply(c.module, %{}, c.user)
      assert version(block) == 3
    end

    test "is refused when the blocks changed after the plan was reviewed", c do
      {_page, block} = page_with_block(c, [link_var()], [])
      plan = StaleBlocks.plan(report!(c), %{{:var, "link"} => :drop})

      Repo.update_all(from(v in Var, where: v.block_id == ^block.id and v.key == "link"), set: [link_text: "Changed"])

      assert {:error, message} =
               StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, c.user, expect: plan.fingerprint)

      assert message =~ "changed after you reviewed"
      assert var(block, "link")
    end

    # The fingerprint is of what the rows hold, not of their previews: a
    # preview is plain text cut at 140 characters.
    test "is refused when a value changed where its preview does not show it", c do
      prefix = String.duplicate("a", 160)
      long = %{"type" => "text", "key" => "old", "label" => "Old", "value" => prefix <> "old"}
      markup = text_ref("title", "<p>Overskrift</p>")
      {_page, block} = page_with_block(c, [long], [markup])
      resolutions = %{{:var, "old"} => :drop, {:ref, "title"} => :drop}

      changes = [
        fn -> Repo.update_all(from(v in Var, where: v.id == ^var(block, "old").id), set: [value: prefix <> "new"]) end,
        fn ->
          ref = Enum.find(refs(block), &(&1.name == "title"))
          data = %{type: "text", data: %{text: "<p><strong>Overskrift</strong></p>"}}
          ref |> Brando.Content.Ref.changeset(%{data: data}, c.user) |> Repo.update!()
        end
      ]

      for change <- changes do
        plan = StaleBlocks.plan(report!(c), resolutions)
        change.()

        assert {:error, message} = StaleBlocks.apply(c.module, resolutions, c.user, expect: plan.fingerprint)
        assert message =~ "changed after you reviewed"
      end

      assert var(block, "old").value == prefix <> "new"
      assert Enum.find(refs(block), &(&1.name == "title"))
    end

    test "the fingerprint does not depend on the order the owners are read in", c do
      {_page, block} = page_with_block(c, [link_var()], [])
      other = Factory.insert(:page, creator: c.user, title: "Annen", uri: "p#{System.unique_integer([:positive])}")
      struct(Page.Blocks, %{entry_id: other.id, block_id: block.id, sequence: 0}) |> Repo.insert!()

      report = report!(c)
      assert [%{entries: [_, _]}] = report.blocks

      reversed =
        update_in(report.blocks, fn blocks ->
          Enum.map(blocks, &Map.update!(&1, :entries, fn e -> Enum.reverse(e) end))
        end)

      assert StaleBlocks.plan(reversed, %{}).fingerprint == StaleBlocks.plan(report, %{}).fingerprint
    end

    test "is refused when an entry it changes went to the trash after the review", c do
      {page, block} = page_with_block(c, [link_var()], [])
      plan = StaleBlocks.plan(report!(c), %{{:var, "link"} => :drop})
      page |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

      assert {:error, message} =
               StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, c.user, expect: plan.fingerprint)

      assert message =~ "changed after you reviewed"
      assert var(block, "link")
    end

    test "stores a revision of each entry before and after, and records the change in Activity", c do
      {page, _block} = page_with_block(c, [link_var()], [])
      before = revisions(page)

      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, c.user)

      assert [first, second] = revisions(page) -- before
      refute first.active
      assert first.description =~ "Before resolving blocks on older versions of Kulturslider"
      assert second.active

      # the first revision still holds the dropped var, so History can bring it back
      {:ok, {_, {_, restored}}} = Brando.Revisions.get_revision(Page, page.id, first.revision)
      [entry_block] = restored.entry_blocks
      assert Enum.any?(entry_block.block.vars, &(&1.key == "link"))

      event = Repo.one!(from(e in Brando.Activity.Event, where: e.schema == ^to_string(Page) and e.entry_id == ^page.id))
      assert event.action == :updated
      assert event.user_id == c.user.id
      assert %{"module" => "Kulturslider", "dropped" => ["var:link"], "blocks" => [_]} = event.details["stale_blocks"]

      module_events =
        Repo.all(from(e in Brando.Activity.Event, where: e.schema == ^to_string(Module) and e.entry_id == ^c.module.id))

      assert Enum.any?(module_events, &match?(%{"stale_blocks" => %{"dropped" => ["var:link"]}}, &1.details))
    end

    test "an entry in the trash is an owner: listed, revisioned, and History brings the value back", c do
      {page, block} = page_with_block(c, [link_var()], [])
      # trashed as the listing does it: Page obfuscates its `uri` there
      {:ok, _} = Repo.soft_delete(page)

      assert [%{entries: [entry]}] = report!(c).blocks
      assert %{schema: Page, id: id, label: "Example Hotel", trashed?: true, revisioned?: true} = entry
      assert id == page.id

      plan = StaleBlocks.plan(report!(c), %{{:var, "link"} => :drop})
      assert [%{id: ^id}] = plan.entries

      assert {:ok, %{entries: [%{id: ^id}]}} =
               StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, c.user, expect: plan.fingerprint)

      assert var(block, "link") == nil
      assert [first, second] = revisions(page)
      assert first.description =~ "Before resolving blocks"
      assert second.active

      assert Repo.one!(from(e in Brando.Activity.Event, where: e.schema == ^to_string(Page) and e.entry_id == ^id))

      # restored from the trash, the page gets the value back from History
      assert {:ok, _} = Brando.Authorization.Boundary.restore(c.user, Repo.get!(Page, id))
      assert {:ok, _} = Brando.Revisions.set_entry_to_revision(Page, id, first.revision, c.user)

      [%{block: restored}] = Repo.all(from(b in Page.Blocks, where: b.entry_id == ^id, preload: [block: :vars]))
      assert %{value: "https://by.no/kultur", link_text: "Les mer"} = Enum.find(restored.vars, &(&1.key == "link"))

      # and stays out of the trash, at its own address
      assert %{deleted_at: nil, uri: uri} = Repo.get!(Page, id)
      assert uri == page.uri
    end

    test "a change to an entry in the trash is in Activity, but no content event announces it", c do
      put_test_env(Brando.ContentEvents, subscribers: [Collector], debounce_seconds: 0)
      {page, _block} = page_with_block(c, [link_var()], [])
      {:ok, _} = Repo.soft_delete(page)

      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, c.user)

      assert Repo.one!(from(e in Brando.Activity.Event, where: e.schema == ^to_string(Page) and e.entry_id == ^page.id))
      id = page.id
      refute_received {:collected, %{entry_id: ^id}}
    end

    test "an entry in the trash is rendered again, so restoring it shows the resolved blocks", c do
      old_caption = %{"type" => "text", "key" => "old_caption", "label" => "Caption", "value" => "Fra papirkurven"}
      {page, _block} = page_with_block(c, [old_caption], [])
      page |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "old_caption"} => {:map, "caption"}}, c.user)

      assert Repo.get!(Page, page.id).rendered_blocks =~ "Fra papirkurven"
    end

    test "an owner without revisions is flagged, and resolving it stores none", c do
      template =
        Repo.insert!(%Brando.Content.Template{name: "Kulturmal", namespace: "pages", creator_id: c.user.id})

      block = insert_block!(c, template, [link_var()], [])

      assert [%{entries: [%{schema: Brando.Content.Template, revisioned?: false, trashed?: false}]}] =
               report!(c).blocks

      plan = StaleBlocks.plan(report!(c), %{{:var, "link"} => :drop})
      assert [%{schema: Brando.Content.Template, revisioned?: false}] = plan.entries

      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, c.user, expect: plan.fingerprint)
      assert var(block, "link") == nil

      assert Repo.all(
               from(r in Brando.Revisions.Revision,
                 where: r.entry_type == ^to_string(Brando.Content.Template) and r.entry_id == ^template.id
               )
             ) == []
    end

    test "a block in no entry at all has no owners", c do
      {page, _block} = page_with_block(c, [link_var()], [])
      Repo.delete_all(from(b in Page.Blocks, where: b.entry_id == ^page.id))

      assert [%{entries: []}] = report!(c).blocks
      assert %{entries: []} = StaleBlocks.plan(report!(c), %{{:var, "link"} => :drop})
    end

    # Changing a module takes a superuser, who may change every entry too: a
    # group cannot be granted it, and a grant left from before grants nothing.
    test "needs the right to update the module", c do
      {_page, block} = page_with_block(c, [link_var()], [])
      put_test_env(:authorization_mode, :groups)
      alias Brando.Authorization.{Catalog, Grant, Groups, Migration, Scope}
      owner = Factory.insert(:random_user, role: :superuser)
      assert {:ok, _} = Migration.run()
      scope = Scope.standalone(owner)

      module_only = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
      grants = [Catalog.get(:read, Module).key, "brando.admin.access"]
      assert {:ok, group} = Groups.create(scope, %{name: "Module editors"}, grants)
      Repo.insert!(%Grant{group_id: group.id, permission_key: Catalog.get(:update, Module).key})
      assert {:ok, :ok} = Groups.add_member(scope, group.id, module_only.id)

      nobody = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})

      assert {:error, message} = StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, nobody)
      assert message =~ "permission to change this module"

      assert {:error, message} = StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, module_only)
      assert message =~ "permission to change this module"

      assert var(block, "link")
      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, owner)
      assert var(block, "link") == nil
    end

    test "with an entry in the trash, needs a superuser too", c do
      {page, block} = page_with_block(c, [link_var()], [], "I papirkurven")
      page |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
      put_test_env(:authorization_mode, :groups)
      alias Brando.Authorization.{Catalog, Groups, Migration, Scope}
      owner = Factory.insert(:random_user, role: :superuser)
      assert {:ok, _} = Migration.run()
      scope = Scope.standalone(owner)

      module_only = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
      grants = [Catalog.get(:read, Module).key, "brando.admin.access"]
      assert {:ok, group} = Groups.create(scope, %{name: "Module editors"}, grants)
      Repo.insert!(%Brando.Authorization.Grant{group_id: group.id, permission_key: Catalog.get(:update, Module).key})
      assert {:ok, :ok} = Groups.add_member(scope, group.id, module_only.id)

      assert {:error, message} = StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, module_only)
      assert message =~ "permission to change this module"
      assert var(block, "link")

      assert {:ok, _} = StaleBlocks.apply(c.module, %{{:var, "link"} => :drop}, owner)
      assert var(block, "link") == nil
    end
  end

  describe "mix brando.modules" do
    # What the task says, info and errors, through `Mix.Shell.Process`: the
    # shell is global, and capturing IO depends on what other tests set it to.
    defp run_task(args) do
      previous = Mix.shell()
      Mix.shell(Mix.Shell.Process)
      Mix.Task.reenable("brando.modules")

      try do
        Mix.Tasks.Brando.Modules.run(args)
        shell_output()
      after
        Mix.shell(previous)
      end
    end

    defp shell_output(acc \\ "") do
      receive do
        {:mix_shell, _level, [message]} -> shell_output(acc <> message <> "\n")
      after
        0 -> acc
      end
    end

    test "resolve lists the blocks and leftovers without changing anything", c do
      {_page, block} = page_with_block(c, [link_var()], [text_ref("title", "Gammel tittel")])
      args = ["resolve", "--uid", c.module.uid, "--user", to_string(c.user.id)]

      output = run_task(args)
      assert output =~ "Kulturslider (#{c.module.uid}) is on version 3; 1 blocks are behind."
      assert output =~ "Block ##{block.id} on version 1: Example Hotel (Page, en)"
      assert output =~ ~s|var link (link): "Les mer → https://by.no/kultur"|
      assert output =~ ~s|ref title (text): "Gammel tittel"|
      assert output =~ "var link in 1 blocks; can map to: cta (link)"

      output = run_task(args ++ ["--drop", "link"])
      assert output =~ "→ drop"
      assert output =~ "Dry run: nothing changed"
      assert var(block, "link")
      assert version(block) == 1
    end

    test "resolve --apply drops and maps, then the block is current", c do
      module =
        Repo.insert!(%Brando.Content.Ref{
          module_id: c.module.id,
          name: "intro",
          uid: Brando.Utils.generate_uid(),
          data: %Brando.Villain.Blocks.TextBlock{
            type: "text",
            data: %Brando.Villain.Blocks.TextBlock.Data{text: "Default"}
          }
        })

      assert module
      {_page, block} = page_with_block(c, [link_var()], [text_ref("title", "Gammel tittel")])

      args = [
        "resolve",
        "--uid",
        c.module.uid,
        "--user",
        to_string(c.user.id),
        "--drop",
        "var:link",
        "--map",
        "title=intro"
      ]

      output = run_task(args ++ ["--apply"])
      assert output =~ "Resolved 1 blocks; 1 are now on version 3, 0 remain."
      assert var(block, "link") == nil
      assert Enum.find(refs(block), &(&1.name == "intro")).data.data.text == "Gammel tittel"
      assert version(block) == 3
    end

    test "resolve --apply without --drop or --map brings a block without leftovers onto the version", c do
      {_page, block} = page_with_block(c, [], [])
      args = ["resolve", "--uid", c.module.uid, "--user", to_string(c.user.id), "--apply"]

      assert run_task(args) =~ "Resolved 1 blocks; 1 are now on version 3, 0 remain."
      assert version(block) == 3
    end

    test "resolve --apply naming only leftovers no block holds changes nothing", c do
      {_page, block} = page_with_block(c, [], [])
      args = ["resolve", "--uid", c.module.uid, "--user", to_string(c.user.id), "--drop", "var:gone", "--apply"]

      assert run_task(args) =~ "Nothing was changed"
      assert version(block) == 1
    end

    test "resolve says which entries are in the trash and which History cannot restore", c do
      {page, _block} = page_with_block(c, [link_var()], [])
      page |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
      template = Repo.insert!(%Brando.Content.Template{name: "Kulturmal", namespace: "pages", creator_id: c.user.id})
      insert_block!(c, template, [link_var()], [])
      args = ["resolve", "--uid", c.module.uid, "--user", to_string(c.user.id), "--drop", "link"]

      assert run_task(args) =~ "Example Hotel (Page, en, in the trash)"

      output = run_task(args ++ ["--apply"])
      assert output =~ "A revision of 1 of the 2 changed entries was stored first."
      assert output =~ "History cannot restore what keeps no revisions: Template ##{template.id}."
    end

    test "resolve --apply refuses an incompatible mapping and changes nothing", c do
      {_page, block} = page_with_block(c, [link_var()], [])
      args = ["resolve", "--uid", c.module.uid, "--user", to_string(c.user.id), "--map", "link=label", "--apply"]

      assert_raise Mix.Error, ~r/Nothing was changed/, fn -> run_task(args) end
      assert shell_output() =~ "Variable link → label: a link variable cannot become a string variable."
      assert var(block, "link")
    end

    test "refresh says what keeps blocks stale and where to resolve them", c do
      page_with_block(c, [link_var()], [])

      output = run_task(["refresh", "--uid", c.module.uid, "--user", to_string(c.user.id)])
      assert output =~ "1 stale blocks remain"
      assert output =~ "They hold refs or vars the module no longer defines: var link (1 blocks)."
      assert output =~ "mix brando.modules resolve --uid #{c.module.uid} --user USER_ID"
      assert output =~ "/admin/config/content/modules/update/#{c.module.id}/stale-blocks"
    end
  end

  describe "tenancy" do
    test "lists and resolves only the selected environment's blocks", c do
      {_page, public_block} = page_with_block(c, [link_var()], [])
      put_test_env(:tenancy_mode, :multi)
      prefix = "tenant_stale_staging"
      Ecto.Adapters.SQL.query!(Repo.repo(), ~s(CREATE SCHEMA "#{prefix}"))

      for table <- ~w(content_modules content_refs content_vars content_blocks) do
        Ecto.Adapters.SQL.query!(
          Repo.repo(),
          ~s|CREATE TABLE "#{prefix}"."#{table}" (LIKE public."#{table}" INCLUDING ALL)|
        )
      end

      Brando.Tenant.with_prefix(prefix, fn ->
        module =
          Repo.insert!(%Module{
            uid: c.module.uid,
            name: %{"en" => "Kulturslider"},
            namespace: %{"en" => "x"},
            help_text: %{"en" => "h"},
            class: "c",
            code: "c",
            version: 2
          })

        block =
          Repo.insert!(%Block{
            uid: "loose",
            type: :module,
            module_id: module.id,
            module_version: 1,
            creator_id: c.user.id
          })

        Repo.insert!(%Var{block_id: block.id, key: "link", type: :link, label: %{"en" => "Link"}, value: "https://x"})

        assert {:ok, %{blocks: [%{id: id, leftovers: [%{key: "link"}]}]}} = StaleBlocks.report(c.module.uid, c.user)
        assert id == block.id
        assert {:ok, %{stamped: [_]}} = StaleBlocks.apply(c.module.uid, %{{:var, "link"} => :drop}, c.user)
        assert Repo.get!(Block, block.id).module_version == 2
      end)

      put_test_env(:tenancy_mode, :none)
      assert var(public_block, "link")
      assert version(public_block) == 1
    end
  end
end
