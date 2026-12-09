defmodule BrandoAdmin.DuplicatedBlockVarsTest do
  # A block duplicated in the editor holds the entry and the image its
  # original's vars point at. Given its own, in a var or in a table row's
  # var, the copy saves with them, and the original keeps its own.
  # Grouped, one at a time: it inserts the page "cards", whose URI
  # concurrent transactions would wait on
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors

  alias Brando.Content.Block
  alias Brando.Pages.Page

  @vars ["entry_block", "block", "vars"]
  @row_vars ["entry_block", "block", "table_rows", "0", "vars"]

  setup %{current_user: user} do
    page = Factory.insert(:page, creator: user, title: "Cards", uri: "cards")
    first = Factory.insert(:page, creator: user, title: "First page", uri: "first")
    second = Factory.insert(:page, creator: user, title: "Second page", uri: "second")
    {:ok, first} = Brando.Content.create_identifier(Page, first)
    {:ok, second} = Brando.Content.create_identifier(Page, second)

    %{page: page, first: first, second: second, image: Factory.insert(:image, creator_id: user.id)}
  end

  test "a duplicated block's link and image", c do
    user = c.current_user

    module =
      Brando.ProposalFixtures.module!(user, "Card", ~s(<p>{{ project.identifier.title }}</p>),
        vars: [
          %{key: "project", type: "link", label: "Project", link_type: "identifier"},
          %{key: "photo", type: "image", label: "Photo"}
        ]
      )

    vars = [
      Map.merge(link_var("project"), %{"sequence" => 0, "identifier_id" => c.first.id}),
      %{"key" => "photo", "type" => "image", "label" => "Photo", "sequence" => 1, "image_id" => c.image.id}
    ]

    uid = insert_block!(c, module, %{"vars" => vars})
    image = Factory.insert(:image, creator_id: user.id)

    view = open(c.conn, c.page)
    copy = duplicate(view, uid)
    set(view, copy, @vars ++ ["0", "identifier_id"], to_string(c.second.id))

    # What the var's input sends its block once an image is picked (`RenderVar.on_change/2`)
    Phoenix.LiveView.send_update(view.pid, %Phoenix.LiveComponent.CID{cid: cid_of(view, "#entry_block_form-#{copy}")},
      event: "update_block_var",
      var_key: "photo",
      var_type: :image,
      data: %{image: image, image_id: image.id}
    )

    render(view)
    save(view)

    vars = fn uid -> uid |> saved(c.page) |> Map.get(:vars) |> Map.new(&{&1.key, &1}) end
    assert {vars.(uid)["project"].identifier_id, vars.(uid)["photo"].image_id} == {c.first.id, c.image.id}
    assert {vars.(copy)["project"].identifier_id, vars.(copy)["photo"].image_id} == {c.second.id, image.id}
  end

  test "a duplicated block's table row link", c do
    user = c.current_user

    template =
      Repo.insert!(%Brando.Content.TableTemplate{
        uid: Brando.Utils.generate_uid(),
        name: "Links",
        vars: [%Brando.Content.Var{type: :link, key: "cta", label: "Link", sequence: 0, link_type: :identifier}]
      })

    module = Brando.ProposalFixtures.module!(user, "Links", "<table></table>", table_template_id: template.id)
    row = %{"sequence" => 0, "vars" => [Map.merge(link_var("cta"), %{"sequence" => 0, "identifier_id" => c.first.id})]}
    uid = insert_block!(c, module, %{"table_rows" => [row]})

    view = open(c.conn, c.page)
    copy = duplicate(view, uid)
    set(view, copy, @row_vars ++ ["0", "identifier_id"], to_string(c.second.id))
    save(view)

    link = fn uid -> uid |> saved(c.page) |> then(fn %{table_rows: [%{vars: [var]}]} -> var.identifier_id end) end
    assert {link.(uid), link.(copy)} == {c.first.id, c.second.id}
  end

  # Unsaved, the copy's var posts back what its inputs hold, and its link
  # settings have no input outside the module's var editor, nor has the text
  # of a link that keeps its text for itself
  test "a duplicated block's link settings", c do
    module =
      Brando.ProposalFixtures.module!(c.current_user, "Card", ~s(<p>{{ project.identifier.title }}</p>),
        vars: [%{key: "project", type: "link", label: "Project", link_type: "identifier"}]
      )

    settings = %{
      "link_identifier_schemas" => ["Brando.Pages.Page"],
      "link_text" => "Read more",
      "link_allow_custom_text" => false,
      "link_default_type" => "identifier"
    }

    var = link_var("project") |> Map.merge(settings) |> Map.merge(%{"sequence" => 0, "identifier_id" => c.first.id})
    uid = insert_block!(c, module, %{"vars" => [var]})

    view = open(c.conn, c.page)
    copy = duplicate(view, uid)
    refute link_text_input?(view, copy), "before"
    set(view, copy, @vars ++ ["0", "identifier_id"], to_string(c.second.id))
    refute link_text_input?(view, copy), "after"
    save(view)

    [saved] = saved(copy, c.page).vars

    assert {saved.link_identifier_schemas, saved.link_text, saved.link_allow_custom_text, saved.link_default_type} ==
             {["Brando.Pages.Page"], "Read more", false, :identifier}
  end

  test "a block inserted from a module keeps the module's link settings", c do
    module =
      Brando.ProposalFixtures.module!(c.current_user, "Card", ~s(<p>{{ project.identifier.title }}</p>),
        vars: [
          %{
            key: "project",
            type: "link",
            label: "Project",
            link_identifier_schemas: ["Brando.Pages.Page"],
            link_text: "Read more",
            link_allow_custom_text: false,
            link_default_type: "identifier"
          }
        ]
      )

    page = Factory.insert(:page, creator: c.current_user, title: "Empty", uri: "empty")
    view = open_empty(c.conn, page)
    uid = insert_module(view, module)

    refute link_text_input?(view, uid), "before"
    set(view, uid, @vars ++ ["0", "identifier_id"], to_string(c.second.id))
    refute link_text_input?(view, uid), "after"
    save(view)

    [saved] = saved(uid, page).vars

    assert {saved.identifier_id, saved.link_identifier_schemas, saved.link_text, saved.link_allow_custom_text,
            saved.link_default_type} == {c.second.id, ["Brando.Pages.Page"], "Read more", false, :identifier}
  end

  # A media var's settings have no input outside the module's var editor
  # either: what an upload to it is processed with, and what a gallery takes.
  # Changing two of the block's vars rebuilds all of them.
  @media_settings %{
    "photo" => %{"config_target" => "image:Elixir.Brando.Pages.Page:function:card_photo"},
    "sheet" => %{"config_target" => "file:Elixir.Brando.Pages.Page:function:card_sheet"},
    "clip" => %{"config_target" => "video:Elixir.Brando.Pages.Page:function:card_clip"},
    "album" => %{
      "gallery_allowed_types" => ["image"],
      "gallery_image_config_target" => "image:Elixir.Brando.Pages.Page:function:card_album",
      "gallery_video_config_target" => "video:Elixir.Brando.Pages.Page:function:card_album"
    }
  }

  @media_vars [
    %{"key" => "photo", "type" => "image", "label" => "Photo"},
    %{"key" => "album", "type" => "gallery", "label" => "Album"},
    %{"key" => "sheet", "type" => "file", "label" => "Sheet"},
    %{"key" => "clip", "type" => "video", "label" => "Clip"}
  ]

  test "a duplicated block's media settings", c do
    module = media_module!(c)

    vars =
      @media_vars
      |> Enum.with_index()
      |> Enum.map(fn {var, sequence} ->
        var |> Map.merge(@media_settings[var["key"]]) |> Map.put("sequence", sequence)
      end)

    uid = insert_block!(c, module, %{"vars" => vars})

    view = open(c.conn, c.page)
    copy = duplicate(view, uid)
    change_media(view, copy, c)
    save(view)

    assert media_settings(copy, c.page) == @media_settings
  end

  test "a block inserted from a module keeps the module's media settings", c do
    module = media_module!(c)
    page = Factory.insert(:page, creator: c.current_user, title: "Empty", uri: "empty")
    view = open_empty(c.conn, page)
    uid = insert_module(view, module)
    change_media(view, uid, c)
    save(view)

    assert media_settings(uid, page) == @media_settings
  end

  # A var's settings come from its module, and no input in the block editor
  # edits them. An unsaved var is rebuilt from what its form posts, so each
  # field of `Brando.Content.Var` is posted by every type that uses it, or is
  # named below with the reason it need not be.
  @every_type ~w(id key label type placement new_row instructions placeholder width)a

  @by_type %{
    # A link posts its address while it is a URL link. A link to an entry
    # posts none: a new var starts from its module's (`VarGuard.hold/3`).
    value: [:string, :text, :rich_text, :datetime, :date, :color, :select],
    value_boolean: [:boolean],
    color_picker: [:color],
    color_opacity: [:color],
    palette_id: [:color],
    options: [:select],
    form_id: [:form],
    image_id: [:image],
    file_id: [:file],
    video_id: [:video],
    gallery_id: [:gallery],
    config_target: [:image, :file, :video],
    gallery_allowed_types: [:gallery],
    gallery_image_config_target: [:gallery],
    gallery_video_config_target: [:gallery],
    identifier_id: [:link],
    link_type: [:link],
    link_text: [:link],
    link_target_blank: [:link],
    link_identifier_schemas: [:link],
    link_allow_custom_text: [:link],
    link_default_type: [:link]
  }

  @not_posted %{
    sequence: "set from the var's place in the block",
    creator_id: "set on the server (`Block.var_changeset/4`)",
    updated_by_id: "set on the server",
    edited_at: "set on the server",
    block_id: "set by the block that builds the var",
    page_id: "a block's var has no page",
    module_id: "a module's var definition, not a block's var",
    table_template_id: "a table template's var definition, not a block's var",
    table_row_id: "set by the table row that builds the var",
    global_set_id: "a global, not a block's var",
    menu_item_id: "a menu item's link, not a block's var",
    inserted_at: "a timestamp",
    updated_at: "a timestamp"
  }

  test "an unsaved var of every type posts each setting it has", c do
    fields = Brando.Content.Var.__schema__(:fields)
    named = @every_type ++ Map.keys(@by_type) ++ Map.keys(@not_posted)

    assert Enum.sort(fields -- named) == [], "name each new Var field in this test, and post it if a type uses it"
    assert Enum.sort(named -- fields) == []

    types = Brando.Content.Var.Type.values()

    vars =
      for {type, sequence} <- Enum.with_index(types) do
        Map.merge(%{key: "v#{sequence}", type: to_string(type), label: "V#{sequence}"}, type_settings(type))
      end

    module = Brando.ProposalFixtures.module!(c.current_user, "Every type", "<p></p>", vars: vars)
    page = Factory.insert(:page, creator: c.current_user, title: "Empty", uri: "empty")
    view = open_empty(c.conn, page)
    uid = insert_module(view, module)

    posted =
      view
      |> render()
      |> Brando.LiveCase.form_params("#entry_block_form-#{uid}")
      |> get_in(@vars)
      |> Map.values()
      |> Map.new(&{&1["type"], Map.keys(&1)})

    missing =
      for type <- types,
          field <- @every_type ++ for({field, by} <- @by_type, type in by, do: field),
          to_string(field) not in posted[to_string(type)],
          do: {type, field}

    assert missing == []
  end

  # What makes each type post all it can: a link to an entry that keeps its
  # text for itself, a select with an option
  defp type_settings(:link),
    do: %{
      link_type: "identifier",
      link_text: "Read more",
      link_allow_custom_text: false,
      link_identifier_schemas: ["Brando.Pages.Page"]
    }

  defp type_settings(:select), do: %{options: [%{label: "One", value: "one"}]}
  defp type_settings(_type), do: %{}

  defp media_module!(c) do
    vars = Enum.map(@media_vars, &(&1 |> Map.merge(@media_settings[&1["key"]]) |> atom_keys()))
    Brando.ProposalFixtures.module!(c.current_user, "Media", ~s(<p>{{ photo }}</p>), vars: vars)
  end

  defp atom_keys(map), do: Map.new(map, fn {k, v} -> {String.to_existing_atom(k), v} end)

  # An image and a gallery picked for the block's vars, as their inputs post them
  defp change_media(view, uid, c) do
    image = Factory.insert(:image, creator_id: c.current_user.id)
    gallery = Factory.insert(:gallery)
    set(view, uid, @vars ++ ["0", "image_id"], to_string(image.id))
    set(view, uid, @vars ++ ["1", "gallery_id"], to_string(gallery.id))
  end

  defp media_settings(uid, page) do
    uid
    |> saved(page)
    |> Map.get(:vars)
    |> Map.new(fn var ->
      fields = Map.keys(@media_settings[var.key])
      {var.key, Map.new(fields, &{&1, saved_setting(Map.get(var, String.to_existing_atom(&1)))})}
    end)
  end

  defp saved_setting(types) when is_list(types), do: Enum.map(types, &to_string/1)
  defp saved_setting(value), do: value

  defp link_text_input?(view, uid),
    do: has_element?(view, ~s|#entry_block_form-#{uid} input[name$="[link_text]"]:not([type=hidden])|)

  defp link_var(key),
    do: %{
      "key" => key,
      "type" => "link",
      "label" => "Link",
      "link_type" => "identifier",
      "link_identifier_schemas" => ["Brando.Pages.Page"]
    }

  defp insert_block!(c, module, params) do
    block =
      %Block{}
      |> Block.recursive_block_changeset(
        Map.merge(
          %{
            "uid" => Brando.Utils.generate_uid(),
            "type" => "module",
            "module_id" => module.id,
            "creator_id" => c.current_user.id,
            "source" => to_string(Page.Blocks)
          },
          params
        ),
        c.current_user
      )
      |> Repo.insert!()

    struct(Page.Blocks, %{entry_id: c.page.id, block_id: block.id, sequence: 0}) |> Repo.insert!()
    block.uid
  end

  defp open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  defp open_empty(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, ~s([data-testid="all-modules"]))
    view
  end

  # The module picked from "All modules" on an empty page: the page's one block
  defp insert_module(view, module) do
    view |> element(~s([data-testid="all-modules"])) |> render_click()
    view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{module.id}"])) |> render_click()
    [uid] = block_forms(view)
    uid
  end

  # "Duplicate here" in the menu of the page's one block; the copy is the
  # block form that was not there before
  defp duplicate(view, uid) do
    assert block_forms(view) == [uid]
    view |> element(~s(button[phx-click="duplicate_block"])) |> render_click()
    [copy] = block_forms(view) -- [uid]
    copy
  end

  defp block_forms(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("form[id^=entry_block_form-]", "id")
    |> Enum.map(&String.replace_prefix(&1, "entry_block_form-", ""))
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> form("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> form("#page_form_form") |> render_submit()
  end

  defp saved(uid, page), do: page |> rows() |> Enum.find(&(&1.block.uid == uid)) |> Map.get(:block)
end
