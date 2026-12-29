defmodule BrandoAdmin.BlockCopyPasteTest do
  # A block copied from its menu goes to the user's clipboard, which lives in
  # the cache rather than in the LiveView, and pastes where its kind fits: a
  # root module at the root or in a container, a multi module's entry into a
  # block of the same multi module. The root and container paste buttons are
  # always rendered and shown by CSS from the block field's
  # `data-paste-allow`; the multi buttons are rendered only where they fit.
  # That CSS rule and the pills' hover are the browser's
  # (block-copy-paste.spec.js).
  use Brando.LiveCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Brando.BlockMedia
  alias Brando.EditSessionEditors
  alias Brando.ProposalFixtures, as: Fixtures

  @label ["entry_block", "block", "vars", "0", "value"]
  @field ~s([data-block-field="page[blocks]"])

  setup %{current_user: user} do
    asset =
      Fixtures.module!(user, "Single Asset", "<p>{{ label }}</p>",
        vars: [%{type: "string", key: "label", label: "String label", value: "Default label"}]
      )

    section = Fixtures.module!(user, "Team Section", ~s(<section>{{ content }}</section>), multi: true)

    member =
      Fixtures.module!(user, "Team Member", "<div>{{ name }} {{ role }}</div>",
        parent_id: section.id,
        vars: [
          %{type: "string", key: "name", label: "Name", value: "Member"},
          %{type: "string", key: "role", label: "Role", value: "Role"}
        ]
      )

    {:ok, asset: asset, section: section, member: member, page: page!(user, "Copy source")}
  end

  test "a copied root module shows the root paste buttons, and pastes above the first block", c do
    insert_block!(c, c.page, c.asset)
    view = open(c, c.page)
    [uid] = roots(view)

    # Nothing to paste yet: no paste button is shown
    refute has_element?(view, "#{@field}[data-paste-allow]")

    copy(view, uid)
    assert has_element?(view, ~s(#{@field}[data-paste-allow="root container"]))

    view |> element(~s(#base-#{uid} .block-paste[data-paste-ctx="root"])) |> render_click()

    assert [pasted, ^uid] = roots(view)
    assert pasted != uid
    assert_push_event(view, "b:visit_block", %{uid: ^pasted})
  end

  test "a pasted block has the copy's var values, and changing one leaves the other", c do
    insert_block!(c, c.page, c.asset)
    view = open(c, c.page)
    [uid] = roots(view)

    EditSessionEditors.set(view, uid, @label, "Custom Value For Copy")
    copy(view, uid)
    paste_at_end(view)

    assert [^uid, pasted] = roots(view)
    assert label(view, pasted) == "Custom Value For Copy"

    EditSessionEditors.set(view, pasted, @label, "Modified Pasted Value")
    assert label(view, pasted) == "Modified Pasted Value"
    assert label(view, uid) == "Custom Value For Copy"
  end

  test "a module copied in a container pastes into the container", c do
    container = insert_row!(c, %{type: :container})
    child = insert_row!(c, %{module: c.asset, type: :module, parent: container})
    view = open(c, c.page)

    copy(view, child.uid)
    paste_child(view, container.uid, "container")

    child_uid = child.uid
    assert [^child_uid, pasted] = children(view, container.uid)
    assert pasted != child_uid
    assert roots(view) == [container.uid]
    assert_push_event(view, "b:visit_block", %{uid: ^pasted})
  end

  test "a block pasted at the end of the page is saved", c do
    insert_block!(c, c.page, c.asset)
    view = open(c, c.page)
    [uid] = roots(view)

    copy(view, uid)
    paste_at_end(view)
    assert [^uid, _pasted] = roots(view)

    save(view)
    assert [_, _] = EditSessionEditors.rows(c.page)
  end

  describe "a multi module's entry" do
    setup c do
      row = insert_row!(c, %{module: c.section, type: :module})

      entry =
        insert_row!(c, %{
          module: c.member,
          type: :module_entry,
          parent: row,
          vars: [string_var("name", "Alice Smith"), string_var("role", "Lead Engineer")]
        })

      {:ok, row: row, entry: entry}
    end

    test "pastes only into a block of its multi module, with its values", c do
      other = Fixtures.module!(c.current_user, "Other Section", ~s(<section>{{ content }}</section>), multi: true)
      other_row = insert_row!(c, %{module: other, type: :module, sequence: 1})
      view = open(c, c.page)

      refute has_element?(view, ~s(.block-paste[data-paste-ctx="multi"]))

      # Typed and not saved: the copy takes the entry as shown
      set_child_var(view, c.entry.uid, 0, "Alice Typed")
      copy(view, c.entry.uid)

      # An entry has no root or container place
      refute has_element?(view, "#{@field}[data-paste-allow]")
      refute has_element?(view, ~s(#base-#{other_row.uid} .block-paste[data-paste-ctx="multi"]))

      paste_child(view, c.row.uid, "multi")

      entry_uid = c.entry.uid
      assert [^entry_uid, pasted] = children(view, c.row.uid)
      assert child_vars(view, pasted) == %{"name" => "Alice Typed", "role" => "Lead Engineer"}
    end

    # The block takes the target's join table as its source, or it is read
    # as an orphan (`Brando.Villain.DuplicationTest` has the rewrite itself)
    test "pastes into another kind of entry, as a block of that entry's field", c do
      {:ok, article} =
        Brando.SyncTest.create_article(
          %{title: "Paste target", slug: "paste-target", language: "en", status: "published", year: 2020},
          c.current_user
        )

      target_row = insert_block!(c, article, c.section)
      view = open(c, c.page)
      copy(view, c.entry.uid)

      {target, _html} = live_form(c.conn, "/admin/articles/update/#{article.id}", "article_form")
      await_selector(target, "[data-block-uid]")

      paste_child(target, target_row.uid, "multi")

      assert [pasted] = children(target, target_row.uid)
      assert child_vars(target, pasted) == %{"name" => "Alice Smith", "role" => "Lead Engineer"}

      assert target |> render() |> form_params("#child_block_form-#{pasted}") |> get_in(["child_block", "source"]) ==
               to_string(Brando.SyncTest.Article.Blocks)
    end
  end

  # The clipboard is the user's, not the LiveView's: an entry opened after the
  # copy shows where it pastes, and one copy pastes into several entries
  test "a block copied in one entry pastes into two others, and each is saved", c do
    insert_block!(c, c.page, c.asset, vars: %{"label" => "Value From Source"})
    one = page!(c.current_user, "Target one")
    two = page!(c.current_user, "Target two")

    view = open(c, c.page)
    [uid] = roots(view)
    copy(view, uid)

    for target <- [one, two] do
      {view, _html} = live_form(c.conn, "/admin/pages/update/#{target.id}")
      await_selector(view, ~s(#{@field}[data-paste-allow="root container"]))
      view |> element("[data-testid=paste-first-block]") |> render_click()

      assert [pasted] = roots(view)
      assert label(view, pasted) == "Value From Source"
      save(view)
    end

    for page <- [one, two, c.page] do
      assert [%{block: %{vars: [%{value: "Value From Source"}]}}] = EditSessionEditors.rows(page)
    end
  end

  # Images are library assets a copy shares on purpose; a gallery belongs to
  # its ref, so the copy gets a gallery of its own. Shared, removing an image
  # from the copy would remove it from the original, in an entry not on screen.
  # The delete-x posts the form as Remove row does (block-table-rows.spec.js).
  test "a gallery block pasted into another entry gets its own gallery", c do
    gallery =
      Fixtures.module!(c.current_user, "Gallery", "{% ref refs.gallery %}",
        refs: [Fixtures.ref("gallery", %{type: "gallery", data: %{}})]
      )

    images = for _ <- 1..2, do: Factory.insert(:image, creator_id: c.current_user.id)
    insert_block!(c, c.page, gallery, refs: %{"gallery" => images})
    target = page!(c.current_user, "Gallery target")

    view = open(c, c.page)
    [uid] = roots(view)
    copy(view, uid)

    {view, _html} = live_form(c.conn, "/admin/pages/update/#{target.id}")
    await_selector(view, "[data-testid=paste-first-block]")
    view |> element("[data-testid=paste-first-block]") |> render_click()
    save(view)

    [%{block: %{refs: [original]}}] = EditSessionEditors.rows(c.page)
    [%{block: %{refs: [copied]}}] = EditSessionEditors.rows(target)
    assert copied.gallery_id != original.gallery_id
    assert gallery_images(copied.gallery_id) == gallery_images(original.gallery_id)

    view = open(c, target)
    [pasted] = roots(view)
    BlockMedia.click_drop(view, pasted, "#block-#{pasted} .gallery-object:first-of-type .delete-x")
    save(view)

    [first, second] = Enum.map(images, & &1.id)
    [%{block: %{refs: [copied]}}] = EditSessionEditors.rows(target)
    assert gallery_images(copied.gallery_id) == [second]
    assert gallery_images(original.gallery_id) == [first, second]
  end

  defp gallery_images(gallery_id) do
    Repo.all(
      from(o in Brando.Galleries.GalleryObject,
        where: o.gallery_id == ^gallery_id,
        order_by: [asc: o.sequence, asc: o.id],
        select: o.image_id
      )
    )
  end

  defp page!(user, title),
    do: Factory.insert(:page, creator: user, title: title, uri: "copy-#{System.unique_integer([:positive])}")

  defp insert_block!(c, entry, module, opts \\ []),
    do: Brando.Test.Blocks.insert_block(entry, module, Keyword.put(opts, :user, c.current_user))

  defp string_var(key, value), do: %{"type" => "string", "key" => key, "label" => key, "value" => value}

  # A saved block on the source page, a root unless it has a `parent`
  defp insert_row!(c, attrs) do
    module = attrs[:module]
    parent = attrs[:parent]

    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => to_string(attrs.type),
          "module_id" => module && module.id,
          "multi" => (module && module.multi) || false,
          "parent_id" => parent && parent.id,
          "sequence" => 0,
          "creator_id" => c.current_user.id,
          "source" => to_string(Brando.Pages.Page.Blocks),
          "vars" => attrs |> Map.get(:vars, []) |> Enum.with_index(&Map.put(&1, "sequence", &2))
        },
        c.current_user
      )
      |> Repo.insert!()

    unless parent do
      Repo.insert!(%Brando.Pages.Page.Blocks{entry_id: c.page.id, block_id: block.id, sequence: attrs[:sequence] || 0})
    end

    block
  end

  defp open(c, page) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  # "Copy" in the block's menu. An entry with children gathers them first.
  defp copy(view, uid) do
    view |> element("#block-#{uid}-dropdown button[phx-click=copy_block]") |> render_click()
    settle(view)
  end

  # A container's or a multi block's paste button, which hands the paste to
  # the block field and back: two updates after the click
  defp paste_child(view, parent_uid, ctx) do
    view
    |> element(~s(#base-#{parent_uid} .block-paste[data-paste-ctx="#{ctx}"][phx-click="paste_child_block"]))
    |> render_click()

    settle(view)
  end

  # A keystroke in a multi entry's var `index`, as the browser sends it
  defp set_child_var(view, uid, index, value) do
    selector = "#child_block_form-#{uid}"
    path = ["child_block", "vars", "#{index}", "value"]
    params = view |> render() |> form_params(selector) |> put_in(path, value) |> Map.put("_target", path)

    view |> element(selector) |> render_change(params)
  end

  # The paste button under the last root block
  defp paste_at_end(view),
    do: view |> element(".blocks-content > .block-plus-wrapper .block-paste") |> render_click()

  defp roots(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("form[id^=entry_block_form-]", "id")
    |> Enum.map(&String.replace_prefix(&1, "entry_block_form-", ""))
  end

  defp children(view, parent_uid) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute(~s([id^=child-][data-parent_uid="#{parent_uid}"]), "data-uid")
  end

  defp label(view, uid), do: view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(@label)

  defp child_vars(view, uid) do
    view
    |> render()
    |> form_params("#child_block_form-#{uid}")
    |> get_in(["child_block", "vars"])
    |> Map.values()
    |> Map.new(&{&1["key"], &1["value"]})
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end
end
