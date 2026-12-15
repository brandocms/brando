defmodule Brando.Content.RenderFailureTest do
  # A stored render in which a block's template fails is not stored: the
  # entry keeps the HTML it had, and the render returns what failed, block by
  # block. The live preview and the editor still show the error in the page.
  # Not async: counts the render failures in capture_log/1, which sees every
  # process's log.
  use Brando.ConnCase, async: false

  import Brando.EditSessionEditors, only: [rows: 1]
  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Blocks
  alias Brando.Content.Definitions
  alias Brando.Content.RenderQueue
  alias Brando.Content.RenderState
  alias Brando.Pages.Fragment
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.Villain.RenderFailure

  @moduletag :capture_log

  # A gallery the block does not have: a loop and a filter over a list that is nil
  @nil_loop """
  {% ref refs.body %}{% for img in refs.gallery.gallery_objects %}<i>{{ forloop.index }}</i>{% else %}<em>No images</em>{% endfor %}[{{ refs.gallery.gallery_objects | sort | size }}]
  """

  setup do
    c = ProposalFixtures.context()
    {:ok, _} = Blocks.render_entry(Page, c.identity.id)
    Map.put(c, :stored, rendered(c.identity))
  end

  describe "render safeguards" do
    test "a missing module in an image refresh keeps the page intact until a successful retry", c do
      Repo.insert!(%Brando.Content.Var{
        page_id: c.identity.id,
        type: :image,
        key: "hero",
        label: "Hero",
        image_id: c.image.id
      })

      query = from m in Brando.Content.Module, where: m.id == ^c.text_module.id
      Repo.update_all(query, set: [deleted_at: DateTime.truncate(DateTime.utc_now(), :second)])

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert [{:ok, _}] = Brando.Images.Rerender.queue([c.image.id])
        Oban.drain_queue(queue: :default, with_scheduled: true, with_safety: false)
        assert rendered(c.identity) == c.stored
        assert %{rows: [%{failure: %{"kind" => "missing_module"} = failure} = row]} = RenderState.list()
        assert failure["module_id"] == c.text_module.id
        assert failure["field"] == "blocks"

        Repo.update_all(query, set: [deleted_at: nil])
        assert {:ok, _} = RenderState.act("retry", row.token, :system)
        assert %{success: 1} = Oban.drain_queue(queue: :default, with_safety: false)
        assert %{rows: []} = RenderState.list()
        assert rendered(c.identity) == c.stored
      end)
    end

    test "neither an unchanged render nor a rejected empty render replaces the backup", c do
      set_code(c.text_module, "v2 {% ref refs.body %}")
      assert {:ok, _} = Blocks.render_entry(Page, c.identity.id)
      newer = rendered(c.identity)
      assert newer =~ "v2"
      assert {:ok, _} = Blocks.render_entry(Page, c.identity.id)
      assert %{rows: [%{backup: true, failure: nil} = original]} = RenderState.list()
      refute Map.has_key?(original, :previous)
      assert RenderState.clear_for_cleanup?(%{Page => [c.identity.id]})

      set_code(c.text_module, "  ")

      assert {:error, {:render_failed, [%RenderFailure{kind: :empty, field: :blocks}]}} =
               Blocks.render_entry(Page, c.identity.id)

      assert rendered(c.identity) == newer
      assert %{rows: [%{backup: true, failure: %{"kind" => "empty"}} = row]} = RenderState.list()
      assert {:error, :unavailable} = RenderState.act("restore", original.token, :system)
      editor = Brando.Factory.insert(:random_user, role: :editor)
      assert {:error, :forbidden} = RenderState.act("restore", row.token, editor)
      assert {:error, :forbidden} = RenderState.act("retry", row.token, editor)
      assert {:ok, :restored} = RenderState.act("restore", row.token, :system)
      assert rendered(c.identity) == c.stored
      assert length(rows(c.identity)) == 3
      assert {:error, :unavailable} = RenderState.act("restore", row.token, :system)
      refute RenderState.clear_for_cleanup?(%{Page => [c.identity.id]})
    end

    test "an editor save retires obsolete recovery actions without confirming pending image work", c do
      set_code(c.text_module, "v2 {% ref refs.body %}")
      assert {:ok, _} = Blocks.render_entry(Page, c.identity.id)
      assert %{rows: [%{backup: true} = row]} = RenderState.list()
      entries = %{Page => [c.identity.id]}
      RenderState.require_confirmation(entries)
      changeset = c.identity |> load() |> Ecto.Changeset.change(title: "Edited") |> Blocks.render_block_fields()
      assert {:ok, _} = Brando.Pages.update_page(changeset, c.user)
      assert %{rows: []} = RenderState.list()
      assert {:error, :unavailable} = RenderState.act("restore", row.token, :system)
      refute RenderState.clear_for_cleanup?(entries)
    end

    test "removing an entry also removes its recovery data", c do
      set_code(c.text_module, "v2 {% ref refs.body %}")
      assert {:ok, _} = Blocks.render_entry(Page, c.identity.id)
      assert %{rows: [%{backup: true}]} = RenderState.list()
      assert {:ok, _} = Brando.Pages.delete_page(c.identity.id, c.user)
      assert %{rows: []} = RenderState.list()
    end

    test "restoring refuses a newer editor save, even in the same transaction", c do
      set_code(c.text_module, "v2 {% ref refs.body %}")
      assert {:ok, _} = Blocks.render_entry(Page, c.identity.id)
      assert %{rows: [row]} = RenderState.list()

      Repo.update_all(from(p in Page, where: p.id == ^c.identity.id),
        set: [title: "New title", rendered_blocks: "Edited"]
      )

      assert {:error, :stale} = RenderState.act("restore", row.token, :system)
      assert rendered(c.identity) == "Edited"
      assert Repo.get!(Page, c.identity.id).title == "New title"
    end

    test "only an explicit refresh may clear stale HTML after the final block is removed", c do
      Repo.delete_all(from b in Page.Blocks, where: b.entry_id == ^c.identity.id)
      assert {:error, {:render_failed, [%RenderFailure{kind: :empty}]}} = Blocks.render_entry(Page, c.identity.id)
      assert rendered(c.identity) == c.stored
      assert {:ok, _} = Blocks.render_entry(Page, c.identity.id, allow_removed_blocks: true)
      assert rendered(c.identity) in [nil, ""]
    end

    test "restoring a revision that removes the last block clears the stored HTML", c do
      page = load(c.identity)
      {:ok, revision} = Revisions.create_revision(%{page | entry_blocks: []}, c.user, false)
      set_code(c.text_module, "v2 {% ref refs.body %}")
      assert {:ok, _} = Blocks.render_entry(Page, page.id)
      assert %{rows: [%{backup: true}]} = RenderState.list()

      assert {:ok, _} = Revisions.set_entry_to_revision(Page, page.id, revision.revision, c.user)
      assert rows(page) == []
      assert rendered(page) == ""
      assert %{rows: []} = RenderState.list()
    end

    test "publishing a scheduled revision never leaves the old HTML on a cleared page", c do
      page = load(c.identity)
      {:ok, revision} = Revisions.create_revision(%{page | status: :draft, entry_blocks: []}, c.user, false)
      {1, _} = Revisions.mark_revision_scheduled(Page, page.id, revision.revision, true)
      job = Brando.InvalidRevisions.scheduled_job(page, revision.revision, c.user)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{status: :published}} = Brando.Worker.EntryPublisher.perform(job)
        assert rows(page) == []
        assert rendered(page) == ""
        Oban.drain_queue(queue: :default, with_safety: false)
        assert %{rows: []} = RenderState.list()
      end)
    end

    test "an empty datasource clears its own output but cannot excuse an empty template", c do
      {:ok, identifier} = Brando.Content.create_identifier(Page, c.identity)

      for {type, code} <- [
            liquid: "{% for item in entries %}<p>{{ item.title }}</p>{% endfor %}",
            heex: "<p :for={item <- @entries}>{item.title}</p>"
          ] do
        module =
          Brando.Factory.insert(:module,
            type: type,
            code: code,
            datasource: true,
            datasource_type: :selection,
            datasource_module: to_string(BrandoIntegration.ModuleWithDatasource),
            datasource_query: "chosen_pages"
          )

        page = Brando.Factory.insert(:page, creator: c.user)
        block = add_block(page, module, c.user, 0)

        join =
          Repo.insert!(%Brando.Content.BlockIdentifier{block_id: block.id, identifier_id: identifier.id, sequence: 0})

        assert {:ok, _} = Blocks.render_entry(Page, page.id)
        assert rendered(page) =~ "Identity"

        Repo.delete!(join)
        set_code(module, "  ", type)
        assert {:error, {:render_failed, [%RenderFailure{kind: :empty}]}} = Blocks.render_entry(Page, page.id)
        assert rendered(page) =~ "Identity"

        set_code(module, code, type)
        assert {:ok, _} = Brando.Datasource.update_datasource(BrandoIntegration.ModuleWithDatasource)
        assert rendered(page) == ""
      end
    end

    test "a render in flight cannot confirm a newer publication, a fresh unchanged render can", c do
      entries = %{Page => [c.identity.id]}
      RenderState.require_confirmation(entries)
      earlier = RenderState.before_load(Page, c.identity.id)
      RenderState.require_confirmation(entries)
      RenderState.accepted(c.identity, c.identity, earlier)
      refute RenderState.clear_for_cleanup?(entries)
      assert {:ok, _} = Blocks.render_entry(Page, c.identity.id)
      assert RenderState.clear_for_cleanup?(entries)
      assert rendered(c.identity) == c.stored
    end
  end

  describe "a module template that fails" do
    test "to parse: nothing is stored, and each failure names its block", c do
      set_code(c.text_module, "<p>{% if heading %}unclosed</p>")

      assert {:error, {:render_failed, failures}} = Blocks.render_entry(Page, c.identity.id)
      assert rendered(c.identity) == c.stored

      uids = c.identity |> rows() |> Enum.map(& &1.block.uid) |> Enum.sort()
      assert failures |> Enum.map(& &1.block_uid) |> Enum.sort() == uids

      for failure <- failures do
        assert %RenderFailure{kind: :parse, field: :blocks, module_name: "Text", block_type: :module} = failure
        assert failure.module_id == c.text_module.id
        assert failure.module_uid == c.text_module.uid
        assert is_integer(failure.block_id)
        assert is_integer(failure.line)
        assert failure.message =~ ~r/\S/
      end
    end

    test "at runtime in Liquid: nothing is stored", c do
      set_code(c.text_module, ~s(<p>{{ "x" | no_such_filter }}</p>))

      assert {:error, {:render_failed, [failure | _]}} = Blocks.render_entry(Page, c.identity.id)
      assert rendered(c.identity) == c.stored
      assert %RenderFailure{kind: :render, module_name: "Text"} = failure
      assert failure.message =~ "no_such_filter"
    end

    test "at runtime in HEEx: nothing is stored", c do
      set_code(c.text_module, ~s(<p>{raise "boom in heex"}</p>), :heex)

      assert {:error, {:render_failed, [failure | _]}} = Blocks.render_entry(Page, c.identity.id)
      assert rendered(c.identity) == c.stored
      assert %RenderFailure{kind: :render, module_name: "Text"} = failure
      assert failure.message =~ "boom in heex"
    end

    test "beside blocks that render: nothing is stored, and only the failing block is named", c do
      broken = ProposalFixtures.module!(c.user, "Broken", "<p>{% if %}</p>", [])
      bad = add_block(c.identity, broken, c.user, 3)

      assert {:error, {:render_failed, [failure]}} = Blocks.render_entry(Page, c.identity.id)
      assert rendered(c.identity) == c.stored
      assert failure.block_uid == bad.uid
      assert failure.block_id == bad.id
      assert failure.module_name == "Broken"
    end

    test "inside a container's child: the child is named", c do
      broken = ProposalFixtures.module!(c.user, "Broken", "<p>{% if %}</p>", [])
      child = add_contained_block(c.identity, broken, c.user, 3)

      assert {:error, {:render_failed, [failure]}} = Blocks.render_entry(Page, c.identity.id)
      assert failure.block_uid == child.uid
      assert failure.module_name == "Broken"
    end
  end

  describe "a module template that loops over a list that is nil" do
    test "renders the rest of the block, and the entry is stored", c do
      set_code(c.text_module, @nil_loop)

      assert {:ok, _} = Blocks.render_entry(Page, c.identity.id)
      html = rendered(c.identity)

      for n <- 0..2 do
        assert html =~ "<p>Identity #{n}</p>"
      end

      assert html =~ "<em>No images</em>[0]"
      refute html =~ "<i>"
      refute html =~ "Liquex"
    end
  end

  describe "a container template that fails" do
    # Its Liquid runs in the entry's last pass, over every block's output
    test "names the root block that holds it", c do
      {:ok, container} =
        Brando.Content.create_container(
          %{name: "Broken", namespace: "all", help_text: "x", code: "<section>{% if %}{{ content }}</section>"},
          c.user
        )

      block = insert_block(%{"type" => "container", "container_id" => container.id}, c.user, Page.Blocks)
      struct(Page.Blocks, %{entry_id: c.identity.id, block_id: block.id, sequence: 3}) |> Repo.insert!()

      assert {:error, {:render_failed, [failure]}} = Blocks.render_entry(Page, c.identity.id)
      assert rendered(c.identity) == c.stored
      assert %RenderFailure{kind: :parse, block_type: :container, field: :blocks} = failure
      assert failure.block_uid == block.uid
    end
  end

  describe "container templates that fail inside another container" do
    test "name each failing container, not the root that holds them", c do
      outer = container!(c.user, "Outer", "<section>{{ content }}</section>")
      broken = container!(c.user, "Broken", ~s(<div>{{ "x" | no_such_filter }}{{ content }}</div>))

      root = insert_block(%{"type" => "container", "container_id" => outer.id}, c.user, Page.Blocks)
      struct(Page.Blocks, %{entry_id: c.identity.id, block_id: root.id, sequence: 3}) |> Repo.insert!()

      first = nested_container(root, broken, c.user)
      second = nested_container(root, broken, c.user)

      assert {:error, {:render_failed, failures}} = Blocks.render_entry(Page, c.identity.id)
      assert failures |> Enum.map(& &1.block_uid) |> Enum.sort() == Enum.sort([first.uid, second.uid])
      assert Enum.all?(failures, &(&1.kind == :render and &1.message =~ "no_such_filter"))
    end
  end

  describe "rendering without storing" do
    test "render_fields/2 returns each field's HTML, or the failures, and stores nothing", c do
      entry = load(c.identity)
      assert {:ok, %{blocks: html}} = Blocks.render_fields(Page, entry)
      assert html =~ "Identity 0"

      set_code(c.text_module, "<p>{% if heading %}unclosed</p>")
      version = row_version(c.identity)

      assert {:error, {:render_failed, [_, _, _]}} = Blocks.render_fields(Page, load(c.identity))
      assert row_version(c.identity) == version
    end

    test "Villain.parse_checked/3 returns the failures, Villain.parse/3 the page with the error in it", c do
      set_code(c.text_module, "<p>{% if heading %}unclosed</p>")
      entry = load(c.identity)

      assert {:error, [%RenderFailure{field: nil} | _]} = Brando.Villain.parse_checked(entry.entry_blocks, entry)
      assert Brando.Villain.parse(entry.entry_blocks, entry) =~ "!!! Error parsing liquex template !!!"
    end
  end

  describe "the live preview" do
    test "still shows the error in the page", c do
      set_code(c.text_module, "<p>{% if heading %}unclosed</p>")
      entry = load(c.identity)

      # As `Brando.LivePreview` renders it
      html = Brando.Villain.parse(entry.entry_blocks, entry, cache_modules: true, annotate_blocks: true)
      assert html =~ "!!! Error parsing liquex template !!!"
    end

    test "renders a loop over nil as the stored render does", c do
      set_code(c.text_module, @nil_loop)
      entry = load(c.identity)

      assert {:ok, %{blocks: stored}} = Blocks.render_fields(Page, entry)
      assert stored =~ "<em>No images</em>[0]"

      html = Brando.Villain.parse(entry.entry_blocks, entry, cache_modules: true, annotate_blocks: true)
      assert html =~ "<em>No images</em>[0]"
      assert html =~ "<p>Identity 0</p>"
      assert Brando.Villain.parse(entry.entry_blocks, entry) == stored
    end
  end

  describe "the render job" do
    test "is cancelled with the failure, which await_refresh lists, and logs it once", c do
      set_code(c.text_module, ~s(<p>{{ "x" | no_such_filter }}</p>))

      log =
        capture_log([level: :error], fn ->
          Oban.Testing.with_testing_mode(:manual, fn ->
            {_, run} = Definitions.track_refresh(fn -> RenderQueue.enqueue(%{schema: Page, entry_id: c.identity.id}) end)
            Oban.drain_queue(queue: :default)

            assert %{rendered: 0, pending: [], timed_out: false, failed: [failure]} =
                     Definitions.await_refresh(run, timeout: 1_000)

            assert %{worker: :render, state: "cancelled", schema: "Brando.Pages.Page"} = failure
            assert failure.entry_id == c.identity.id
            assert failure.error =~ "no_such_filter"
            assert failure.error =~ "Text"

            # Not retried: the template fails the same way every time
            assert [%Oban.Job{state: "cancelled", attempt: 1}] =
                     Repo.all(from(j in Oban.Job, where: j.worker == "Brando.Worker.EntryRenderer"))
          end)
        end)

      assert rendered(c.identity) == c.stored
      assert length(Regex.scan(~r/Rendering .* failed/, log)) == 1
      assert log =~ "Brando.Pages.Page"
      assert log =~ "no_such_filter"
    end
  end

  describe "mix brando.entries.resave" do
    test "keeps the HTML of an entry whose block template fails, and names it and its blocks", c do
      set_code(c.text_module, "<p>{% if heading %}unclosed</p>")

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, 0} = Brando.Content.Resave.run(blueprint: "Brando.Pages.Page", reload_caches: false)
        end)

      assert rendered(c.identity) == c.stored
      assert output =~ "failed!"
      assert output =~ ~s(module "Text")
      [first | _] = rows(c.identity)
      assert output =~ first.block.uid
      assert output =~ "keep the HTML they had: a block template failed"
      assert output =~ "page:#{c.identity.id} (Identity)"
    end
  end

  describe "a fragment" do
    setup c do
      fragment = Brando.Factory.insert(:fragment, creator: c.user, key: "shared", parent_key: "site")
      add_block(fragment, c.text_module, c.user, 0, Fragment.Blocks)
      {:ok, _} = Blocks.render_entry(Fragment, fragment.id)
      add_fragment_block(c.naming, fragment, c.user)
      {:ok, _} = Blocks.render_entry(Page, c.naming.id)
      Map.merge(c, %{fragment: fragment, fragment_html: Repo.get!(Fragment, fragment.id).rendered_blocks})
    end

    test "confirming a fragment alone cannot release local files used by its parent", c do
      entries = Brando.Images.Rerender.with_embeddings(%{Fragment => [c.fragment.id]})
      assert entries == %{Fragment => [c.fragment.id], Page => [c.naming.id]}
      RenderState.require_confirmation(entries)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Blocks.render_entry(Fragment, c.fragment.id)
        assert RenderState.clear_for_cleanup?(%{Fragment => [c.fragment.id]})
        refute RenderState.clear_for_cleanup?(entries)
        assert %{success: 1} = Oban.drain_queue(queue: :default, with_safety: false)
        assert RenderState.clear_for_cleanup?(entries)
      end)
    end

    test "an explicitly cleared fragment also clears a page containing only that fragment", c do
      page = Brando.Factory.insert(:page, creator: c.user)
      add_fragment_block(page, c.fragment, c.user)
      assert {:ok, _} = Blocks.render_entry(Page, page.id)
      assert rendered(page) == c.fragment_html

      {:ok, revision} = Revisions.create_revision(%{c.fragment | entry_blocks: []}, c.user, false)
      assert {:ok, _} = Revisions.set_entry_to_revision(Fragment, c.fragment.id, revision.revision, c.user)
      assert rendered(page) == ""
    end

    test "that fails is not stored, and the entries embedding it do not render again", c do
      page_html = rendered(c.naming)
      assert page_html =~ c.fragment_html

      set_code(c.text_module, "<p>{% if heading %}unclosed</p>")

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:error, {:render_failed, [_]}} = Blocks.render_entry(Fragment, c.fragment.id)
        assert [] = all_enqueued(worker: Brando.Worker.EntryRenderer)
      end)

      assert Repo.get!(Fragment, c.fragment.id).rendered_blocks == c.fragment_html
      assert rendered(c.naming) == page_html
    end
  end

  defp set_code(module, code, type \\ :liquid) do
    {1, _} =
      Repo.update_all(from(m in Brando.Content.Module, where: m.id == ^module.id), set: [code: code, type: type])

    :ok
  end

  defp rendered(page), do: Repo.get!(Page, page.id).rendered_blocks

  defp load(page) do
    {:ok, entry} = Brando.Blueprint.EntryQuery.get(Page, page.id)
    entry
  end

  defp row_version(page),
    do: Repo.one(from(p in Page, where: p.id == ^page.id, select: fragment("xmin::text")))

  defp add_block(entry, module, user, sequence, join \\ Page.Blocks) do
    block = insert_block(%{"type" => "module", "module_id" => module.id}, user, join)
    struct(join, %{entry_id: entry.id, block_id: block.id, sequence: sequence}) |> Repo.insert!()
    block
  end

  defp add_contained_block(entry, module, user, sequence) do
    container = insert_block(%{"type" => "container"}, user, Page.Blocks)
    struct(Page.Blocks, %{entry_id: entry.id, block_id: container.id, sequence: sequence}) |> Repo.insert!()

    insert_block(%{"type" => "module", "module_id" => module.id, "parent_id" => container.id}, user, Page.Blocks)
  end

  defp add_fragment_block(entry, fragment, user) do
    block = insert_block(%{"type" => "fragment", "fragment_id" => fragment.id}, user, Page.Blocks)
    struct(Page.Blocks, %{entry_id: entry.id, block_id: block.id, sequence: 3}) |> Repo.insert!()
  end

  defp container!(user, name, code) do
    {:ok, container} = Brando.Content.create_container(%{name: name, namespace: "all", help_text: "x", code: code}, user)
    container
  end

  defp nested_container(parent, container, user) do
    insert_block(
      %{"type" => "container", "container_id" => container.id, "parent_id" => parent.id},
      user,
      Page.Blocks
    )
  end

  defp insert_block(params, user, join) do
    %Brando.Content.Block{}
    |> Brando.Content.Block.recursive_block_changeset(
      Map.merge(%{"uid" => Brando.Utils.generate_uid(), "creator_id" => user.id, "source" => to_string(join)}, params),
      user
    )
    |> Repo.insert!()
  end
end
