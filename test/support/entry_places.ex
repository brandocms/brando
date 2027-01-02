defmodule Brando.Test.EntryPlaces do
  @moduledoc """
  One article with everything two editors, Ann and Bob, can be in at once: its
  title, three rows of an association (`:item`) and of an embed (`:quote`), three
  pictures in a gallery, and in its blocks a table with three rows (`:cell`), a
  gallery with three pictures (`:block_picture`), a selection of three entries
  (`:picked`) and three blocks. What holds in
  one of these places has to hold in the others, so a test does the same in all of
  them, through real LiveViews and what the browser sends. With the tag `card: true`
  there is a block with a text, and a string, a toggle and a select for its variables
  (`card/0`).

  A place's things are told by their text: a row's label, a picture's alt text or
  title, a cell, a picked entry's note, a block's description.
  """

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.LiveCase
  import Brando.Test, only: [await_selector: 2, log_in_user: 2]
  import Brando.Test.Support, only: [admin_conn: 0]
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest, except: [find_live_child: 2, live_children: 1]

  alias Brando.BlockMedia
  alias Brando.Content.Block
  alias Brando.EditSession
  alias Brando.Factory
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.Repo
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleItem
  alias Brando.SyncTest.ArticleQuote
  alias Brando.Test.FormRows
  alias BrandoAdmin.Components.Form.BlockField

  @endpoint Brando.endpoint()
  @form "#article_form_form"
  @photos "#article_photos-gallery-upload-trigger"
  @blocks "article_form-blocks-blocks"
  @gallery ~w(refs 0 gallery)
  @rows %{item: {"items", "label"}, quote: {"quotes", "text"}}
  @lists [:item, :quote, :picture, :cell, :block_picture, :picked, :block]
  @card %{
    card_text: ~w(refs 0 data data text),
    name: ~w(vars 0 value),
    wide: ~w(vars 1 value_boolean),
    size: ~w(vars 2 value)
  }
  @in_card Map.keys(@card)
  # The block of each list in a block, and the input for its order
  @sorts %{
    cell: {"table", ["sort_table_row_ids"]},
    block_picture: {"album", @gallery ++ ["sort_gallery_object_ids"]},
    picked: {"picks", ["sort_block_identifier_ids"]}
  }

  @doc "The places that hold a list of things. `:field` is the other one."
  def lists, do: @lists

  def places, do: [:field | @lists]

  @doc "The places in the block that the tag `card: true` gives, with one thing in each."
  def card, do: @in_card

  @doc """
  The setup: `ann` and `bob`, their connections, and the `article`, whose things are
  called one, two and three. With the tag `empty: true` its lists are empty, and with
  `titles: false` nobody has written a title for a picture in a block.
  """
  def article_with_places(%{current_user: ann} = tags) do
    c = Fixtures.context()
    bob = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    images = for _ <- 1..6, do: Factory.insert(:image, creator_id: ann.id, status: :processed)
    entries = for n <- 1..6, do: entry!(ann, "Entry #{n}")
    names = if tags[:empty], do: [], else: ~w(one two three)
    c = Map.merge(c, %{ann: ann, bob: bob, images: images, entries: entries})
    c = Map.put(c, :article, insert_article!(c, names))

    for {name, n} <- Enum.with_index(names),
        do:
          insert_block!(c, n, %{
            "uid" => name,
            "description" => name,
            "module_id" => c.text_module.id,
            "refs" => [body(name)]
          })

    insert_block!(c, 3, table(c, names))
    insert_block!(c, 4, album(c, names, tags[:titles] != false))
    insert_block!(c, 5, picks(c, names))
    if tags[:card], do: insert_block!(c, 6, card(c))
    conns = for {who, user} <- [ann: ann, bob: bob], into: %{}, do: {who, log_in_user(admin_conn(), user)}
    Map.put(c, :conns, conns)
  end

  defp insert_article!(c, names) do
    Repo.insert!(%Article{
      title: "one",
      slug: "places-#{System.unique_integer([:positive])}",
      language: :en,
      status: :draft,
      creator_id: c.ann.id,
      photos: if(names != [], do: photos(c, names)),
      items: for({name, n} <- Enum.with_index(names), do: %ArticleItem{label: name, sequence: n}),
      quotes: for(name <- names, do: %ArticleQuote{text: name})
    })
  end

  defp photos(c, names) do
    objects =
      for {{name, image}, n} <- names |> Enum.zip(c.images) |> Enum.with_index(),
          do: %GalleryObject{image_id: image.id, creator_id: c.ann.id, sequence: n, config: %{"alt" => name}}

    %Gallery{config_target: "gallery:Brando.SyncTest.Article:photos", gallery_objects: objects}
  end

  defp insert_block!(c, sequence, params) do
    params = Map.merge(params, %{"type" => "module", "source" => to_string(Article.Blocks)})
    block = %Block{} |> Block.recursive_block_changeset(params, c.user) |> Repo.insert!()
    Repo.insert!(struct!(Article.Blocks, entry_id: c.article.id, block_id: block.id, sequence: sequence))
  end

  defp body(name),
    do: %{
      "uid" => name <> "-ref",
      "name" => "body",
      "data" => %{"type" => "text", "data" => %{"text" => "<p>#{name}</p>"}}
    }

  defp table(c, names) do
    template = Repo.insert!(%Brando.Content.TableTemplate{uid: "people-#{c.article.id}", name: "People"})
    name = %{type: :string, key: "name", label: %{"en" => "Name"}, table_template_id: template.id, sequence: 0}
    Repo.insert!(struct!(Brando.Content.Var, name))
    loop = "{% for row in table_rows %}{{ row.name }}{% endfor %}"
    module = Fixtures.module!(c.user, "People", loop, table_template_id: template.id)
    var = %{"type" => "string", "key" => "name", "label" => "Name"}

    rows =
      for {name, n} <- Enum.with_index(names),
          do: %{"sync_uid" => "row-" <> name, "sequence" => n, "vars" => [Map.put(var, "value", name)]}

    %{"uid" => "table", "module_id" => module.id, "table_rows" => rows}
  end

  defp album(c, names, titles?) do
    pictures = names |> Enum.zip(c.images) |> Enum.with_index()

    titles =
      for titles? <- [titles?], titles?, {{name, image}, _n} <- pictures do
        %{"title" => name, "use_default_title" => false, "uid" => "text-#{name}"}
        |> Map.merge(%{"object_id" => to_string(image.id), "object_type" => "image"})
      end

    objects = for {{_name, image}, n} <- pictures, do: %{"image_id" => image.id, "sequence" => n}

    module =
      Fixtures.module!(c.user, "Album", "{% ref refs.it %}", refs: [Fixtures.ref("it", %{type: "gallery", data: %{}})])

    data = %{"type" => "gallery", "data" => %{"gallery_object_overrides" => titles}}
    gallery = %{"config_target" => "default", "gallery_objects" => objects}

    %{
      "uid" => "album",
      "module_id" => module.id,
      "refs" => [%{"uid" => "album-ref", "name" => "it", "data" => data, "gallery" => gallery}]
    }
  end

  defp entry!(user, title) do
    page = Factory.insert(:page, creator: user, title: title, uri: "entry-#{System.unique_integer([:positive])}")
    {:ok, identifier} = Brando.Content.create_identifier(Page, page)
    identifier
  end

  defp picks(c, names) do
    module =
      Fixtures.module!(c.user, "Picks", "{% for entry in entries %}{{ entry.title }}{% endfor %}",
        datasource: true,
        datasource_module: inspect(Article),
        datasource_type: :selection,
        datasource_query: "picked"
      )

    picked = names |> Enum.zip(c.entries) |> Enum.with_index()

    %{
      "uid" => "picks",
      "module_id" => module.id,
      "block_identifiers" => for({{_name, entry}, n} <- picked, do: %{"identifier_id" => entry.id, "sequence" => n}),
      "identifier_metas" => for({{name, entry}, _n} <- picked, into: %{}, do: {meta_key(entry), %{"note" => name}})
    }
  end

  # By which a picked entry has its note
  defp meta_key(entry), do: "#{inspect(entry.schema)}_#{entry.entry_id}"

  defp card(c) do
    vars = [
      %{type: "string", key: "name", label: "Name", value: "one"},
      %{type: "boolean", key: "wide", label: "Wide", value_boolean: false},
      %{type: "select", key: "size", label: "Size", value: "50", options: for(n <- ~w(50 100), do: %{label: n, value: n})}
    ]

    refs = [Fixtures.ref("body", %{type: "text", data: %{text: "<p>one</p>"}})]
    module = Fixtures.module!(c.user, "Card", "{% ref refs.body %}{{ name }}", refs: refs, vars: vars)
    vars = for {var, n} <- Enum.with_index(vars), do: var |> Map.put(:sequence, n) |> Jason.encode!() |> Jason.decode!()
    %{"uid" => "card", "module_id" => module.id, "refs" => [%{body("one") | "uid" => "card-ref"}], "vars" => vars}
  end

  ## The browser

  @doc "The entry's page, or with `query` that of a revision, for one of the two."
  def open(c, who, query \\ "") do
    {view, _html} = live_form(c.conns[who], "/admin/articles/update/#{c.article.id}/places#{query}", "article_form")
    await_selector(view, "[data-block-uid]")
    view
  end

  @doc "What a view shows in each place, `%{place => texts}`. Takes its html too."
  def shown(view, places \\ places())
  def shown(%{} = view, places), do: view |> render() |> shown(places)

  def shown(html, places) when is_binary(html) do
    main = if places -- [:cell, :block_picture, :picked, :block | @in_card] != [], do: form_params(html, @form)["article"]
    Map.new(places, &{&1, if(in_waiting?(html, &1), do: :waits, else: texts(&1, html, main))})
  end

  defp texts(:field, _html, main), do: [main["title"]]

  defp texts(place, _html, main) when place in [:item, :quote] do
    {list, column} = @rows[place]
    for row <- FormRows.rows(main, list), do: row[column]
  end

  defp texts(:picture, _html, main) do
    for {_n, picture} <- ordered(main["photos"]["gallery_objects"]), do: picture["config"]["alt"]
  end

  defp texts(:cell, html, _main) do
    for {_n, row} <- ordered(block_params(html, "table")["table_rows"]), do: row["vars"]["0"]["value"]
  end

  defp texts(:block_picture, html, _main) do
    for picture <- find(html, "#block-album .gallery-object"),
        do: picture |> LazyHTML.query(~s(input[name$="[title]"])) |> LazyHTML.attribute("value") |> List.first()
  end

  defp texts(:picked, html, _main) do
    metas = block_params(html, "picks")["identifier_metas"]
    for path <- notes(html), do: get_in(metas, tl(path)) || ""
  end

  defp texts(place, html, _main) when place in @in_card, do: [get_in(block_params(html, "card"), @card[place])]

  defp texts(:block, html, _main),
    do: for(uid <- uids(html), do: if(waits?(html, uid), do: :waits, else: block_params(html, uid)["description"]))

  defp waits?(html, uid), do: html |> find("[data-uid='#{uid}'] > [data-block-waits]") |> Enum.any?()

  @doc "The block that the thing at `index` of `place` is in, if it is in one."
  def block_of(_html, place, _index) when place in @in_card, do: "card"
  def block_of(_html, :cell, _index), do: "table"
  def block_of(_html, :block_picture, _index), do: "album"
  def block_of(_html, :picked, _index), do: "picks"
  def block_of(html, :block, index), do: block_uid(html, index)
  def block_of(_html, _place, _index), do: nil

  @doc "Whether a page that shows `shown` has the `texts`, apart from those in blocks that it hasn't drawn."
  def same?(shown, texts) do
    Map.keys(shown) == Map.keys(texts) and
      Enum.all?(shown, fn {place, things} ->
        there = texts[place]
        things == :waits or (length(things) == length(there) and things |> Enum.zip(there) |> Enum.all?(&one?/1))
      end)
  end

  defp one?({shown, text}), do: shown in [:waits, text]

  defp ordered(%{} = rows), do: Enum.sort_by(rows, &String.to_integer(elem(&1, 0)))
  defp ordered(_), do: []

  defp block_params(html, uid), do: form_params(html, "#entry_block_form-#{uid}")["entry_block"]["block"] || %{}

  defp in_waiting?(_html, :block), do: false

  defp in_waiting?(html, place) do
    uid = block_of(html, place, 0)
    uid != nil and waits?(html, uid)
  end

  # Of the blocks that are nothing but a block
  defp uids(html) do
    (html |> find(".entry-block") |> LazyHTML.attribute("data-uid")) -- ~w(table album picks card)
  end

  defp block_uid(html, index), do: html |> uids() |> Enum.at(index)

  defp find(html, selector), do: html |> LazyHTML.from_document() |> LazyHTML.query(selector)

  @doc """
  Types `text` in the thing at `index` of `place`. This and what follows is sent as
  the page `html` has it, which may be behind.
  """
  def type(view, place, index, text, html \\ nil) do
    send_text(view, place, index, text, html || render(view))
    settle(view)
  end

  defp send_text(view, :field, _index, text, html),
    do: validate(view, html, &FormRows.change(&1, ~w(article title), text))

  defp send_text(view, place, index, text, html) when place in [:item, :quote] do
    {list, column} = @rows[place]
    validate(view, html, &FormRows.change(&1, ["article", list, to_string(index), column], text))
  end

  # As its popover says it, which was opened on the page `html` (`hooks/GalleryTextEditor`)
  defp send_text(view, :picture, index, text, html) do
    key = Enum.at(pictures(html), index)
    name = "article[photos][gallery_objects][#{index}][config][alt]"
    was = html |> shown([:picture]) |> Map.fetch!(:picture) |> Enum.at(index)

    typed = %{
      "form" => "main",
      "name" => name,
      "rows" => [key],
      "was" => was || "",
      "stamp" => "#{Ecto.UUID.generate()}:1"
    }

    photos(view, "save_object_text", Map.merge(typed, %{"key" => key, "kind" => "alt", "value" => text}))
  end

  defp send_text(view, :cell, index, text, html),
    do: post(view, "table", ["table_rows", to_string(index), "vars", "0", "value"], text, html)

  defp send_text(view, :block_picture, index, text, html), do: post(view, "album", title_path(html, index), text, html)

  defp send_text(view, :picked, index, text, html), do: post(view, "picks", Enum.at(notes(html), index), text, html)
  defp send_text(view, :block, index, text, html), do: post(view, block_uid(html, index), ["description"], text, html)

  defp send_text(view, place, _index, text, html) when place in @in_card, do: post(view, "card", @card[place], text, html)

  # Another input of the same block
  defp send_text(view, :text, index, text, html),
    do: post(view, block_uid(html, index), ~w(refs 0 data data text), text, html)

  @doc "The form and the path of the input of the thing at `index` of `place`, for `EditorTab.type/5`. A picture has none."
  def input(_html, :field, _index), do: {"article_form_form", ~w(article title)}

  def input(html, place, index) when place in [:item, :quote] do
    {list, column} = @rows[place]
    path = html |> form_params(@form) |> FormRows.input_path(["article", list, to_string(index), column])
    {"article_form_form", path}
  end

  def input(_html, :cell, index), do: in_form("table", ["table_rows", to_string(index), "vars", "0", "value"])
  def input(html, :block_picture, index), do: in_form("album", title_path(html, index))
  def input(html, :picked, index), do: in_form("picks", Enum.at(notes(html), index))
  def input(html, :block, index), do: in_form(block_uid(html, index), ["description"])
  def input(_html, place, _index) when place in @in_card, do: in_form("card", @card[place])

  defp in_form(uid, path), do: {"entry_block_form-#{uid}", ["entry_block", "block" | path]}

  @doc "What the page of `html` typed offline in the thing at `index` of `place`, for `page_returns/4`."
  def typed_offline(html, place, index, text)
  def typed_offline(html, :field, _index, text), do: typed_in_form(html, "article[title]", text)

  def typed_offline(html, place, index, text) when place in [:item, :quote] do
    {list, column} = @rows[place]
    path = html |> form_params(@form) |> FormRows.input_path(["article", list, to_string(index), column])
    typed_in_form(html, hd(path) <> Enum.map_join(tl(path), &"[#{&1}]"), text)
  end

  def typed_offline(html, :cell, index, text),
    do: in_block(html, "table", ["table_rows", to_string(index), "vars", "0", "value"], text)

  def typed_offline(html, :block_picture, index, text), do: in_block(html, "album", title_path(html, index), text)
  def typed_offline(html, :picked, index, text), do: in_block(html, "picks", Enum.at(notes(html), index), text)
  def typed_offline(html, :block, index, text), do: in_block(html, block_uid(html, index), ["description"], text)

  defp in_block(html, uid, path, text), do: typed_in_block(html, uid, "blocks", ["entry_block", "block" | path], text)

  # Where the note of each picked entry is, in their order
  defp notes(html) do
    for name <- html |> find(~s(#block-picks .identifier input[name$="[note]"])) |> LazyHTML.attribute("name") do
      ["entry_block", "block" | path] = name |> String.replace("]", "") |> String.split("[")
      path
    end
  end

  defp title_path(html, index) do
    picture = html |> find("#block-album .gallery-object") |> Enum.at(index)
    [name] = picture |> LazyHTML.query(~s(input[name$="[title]"])) |> LazyHTML.attribute("name")
    ["entry_block", "block" | path] = name |> String.replace("]", "") |> String.split("[")
    path
  end

  @doc """
  What the page of `html` did to a list in a block offline, for `page_returns/4`: it took the
  thing at `index` out, or gave them this order. Both go by the places they were drawn in.
  """
  def listed_offline(html, place, {change, indexes}) do
    {uid, path, list, key} =
      case place do
        :cell ->
          {"table", "[#{change}_table_row_ids]", "table_rows", "data-table-row-key"}

        :block_picture ->
          {"album", "[refs][0][gallery][#{change}_gallery_object_ids]", "gallery_objects", "data-list-row-key"}

        :picked ->
          {"picks", "[#{change}_block_identifier_ids]", "block_identifiers", "data-list-row-key"}
      end

    drawn = html |> find("#block-#{uid} [#{key}]") |> LazyHTML.attribute(key)
    rows = if place == :block_picture, do: [%{"uid" => "album-ref"}], else: []
    change = [in: {uid, "blocks"}, rows: rows, list: {list, %{drawn: drawn}}]
    typed_input("entry_block[block]#{path}[]", Enum.map(indexes, &to_string/1), change)
  end

  @doc "Takes the thing at `index` of `place` out."
  def take_out(view, place, index, html \\ nil) do
    drop(view, place, index, html || render(view))
    settle(view)
  end

  defp drop(view, place, index, html) when place in [:item, :quote] do
    {list, _column} = @rows[place]
    validate(view, html, &FormRows.remove(&1, ["article", list], index))
  end

  defp drop(view, :picture, index, html) do
    key = Enum.at(pictures(html), index)
    view |> element(~s(#{@photos} figure[data-key="#{key}"] .delete-object)) |> render_click()
  end

  defp drop(view, :cell, index, html), do: post(view, "table", ["drop_table_row_ids"], ["", to_string(index)], html)

  defp drop(view, :block_picture, index, html),
    do: post(view, "album", @gallery ++ ["drop_gallery_object_ids"], ["", to_string(index)], html)

  defp drop(view, :picked, index, html),
    do: post(view, "picks", ["drop_block_identifier_ids"], ["", to_string(index)], html)

  defp drop(view, :block, index, html) do
    uid = block_uid(html, index)
    blocks(view, event: "delete_block", uid: uid)
    await(fn -> not has_element?(view, "#entry_block_form-#{uid}") end)
  end

  @doc "Drags the thing at `from` of `place` to `to`."
  def move(view, place, from, to, html \\ nil) do
    html = html || render(view)
    count = length(shown(html, [place])[place])
    drag(view, place, order(Enum.to_list(0..(count - 1)), from, to), {from, to}, html)
    settle(view)
  end

  defp order(places, from, to) do
    {place, rest} = List.pop_at(places, from)
    List.insert_at(rest, to, place)
  end

  @doc """
  Drags the thing that was at `index` of `place` on the page `html` back to there. It had been
  dragged to the top, and the page hasn't drawn that.
  """
  def move_back(view, :block, index, html) do
    reposition(view, block_uid(html, index), 0, index)
    settle(view)
  end

  def move_back(view, place, index, html) do
    count = length(shown(html, [place])[place])
    drag(view, place, Enum.to_list(0..(count - 1)), {index, index}, html)
    settle(view)
  end

  defp drag(view, place, order, {from, _to}, html) when place in [:item, :quote] do
    {list, _column} = @rows[place]
    validate(view, html, &FormRows.reorder(&1, ["article", list], order, [from]))
  end

  defp drag(view, :picture, order, _drag, html) do
    keys = pictures(html)
    photos(view, "reposition", %{"order" => Enum.map(order, &Enum.at(keys, &1))})
  end

  defp drag(view, place, order, _drag, html) when is_map_key(@sorts, place) do
    {uid, path} = @sorts[place]
    post(view, uid, path, Enum.map(order, &to_string/1), html)
  end

  defp drag(view, :block, _order, {from, to}, html), do: reposition(view, block_uid(html, from), from, to)

  defp reposition(view, uid, from, to) do
    view
    |> with_target(cid_of(view, "##{@blocks}-wrapper"))
    |> render_hook("reposition", %{"uid" => uid, "old" => from, "new" => to})
  end

  @doc "Drags the last thing of each of `places` first, as `elsewhere` writes the entry, which the form hears after."
  def drag_during(view, places, elsewhere) do
    html = render(view)

    events =
      for place <- places, {uid, path} = @sorts[place] do
        order = order(Enum.to_list(0..(length(shown(html, [place])[place]) - 1)), -1, 0)
        {cid_of(view, "#entry_block_form-#{uid}"), posted(uid, path, Enum.map(order, &to_string/1), html)}
      end

    queue_events(view, fn push ->
      for {cid, params} <- events, do: push.(cid, "form", "validate_block", Plug.Conn.Query.encode(params))
      elsewhere.()
    end)
  end

  @doc "Adds a thing with `text` last in `place`. A picture or a picked entry is the one `n` of the setup's, counted from 0."
  def add(c, view, place, text, n \\ 3) do
    length = length(shown(view, [place])[place])
    add_thing(c, view, place, n)
    await(fn -> length(shown(view, [place])[place]) == length + 1 end)
    type(view, place, length, text)
  end

  @doc "Adds a thing last in `place`, and doesn't wait for it."
  def add_only(c, view, place, n), do: add_thing(c, view, place, n)

  defp add_thing(_c, view, place, _n) when place in [:item, :quote] do
    {list, _column} = @rows[place]
    view |> element("#article_#{list}-table .add-entry-button") |> render_click()
  end

  defp add_thing(c, view, :picture, n), do: photos(view, "select_image", %{"id" => Enum.at(c.images, n).id})
  defp add_thing(_c, view, :cell, _n), do: view |> element("#block-table [data-testid=add-table-row]") |> render_click()

  defp add_thing(c, view, :block_picture, n),
    do: BlockMedia.deliver(view, "album", "block_ref_gallery", Enum.at(c.images, n))

  defp add_thing(c, view, :picked, n) do
    form = with_target(view, cid_of(view, "#entry_block_form-picks"))
    render_click(form, "assign_available_identifiers", %{})
    render_click(form, "select_identifier", %{"id" => to_string(Enum.at(c.entries, n).id)})
  end

  defp add_thing(c, view, :block, _n) do
    at = length(shown(view, [:block]).block)
    blocks(view, event: "insert_block", sequence: at, module_id: c.text_module.id)
  end

  @doc """
  Types in the thing at `index` of a list in a block, on the page that `html` was before it
  dragged them into this order and hasn't drawn since.
  """
  def type_dragged(view, place, order, {index, text}, html) do
    {uid, sort} = @sorts[place]
    {form, path} = input(html, place, index)
    params = html |> form_params("#" <> form) |> put_in(["entry_block", "block" | sort], Enum.map(order, &to_string/1))
    view |> element("#entry_block_form-#{uid}") |> render_change(params |> put_in(path, text) |> Map.put("_target", path))
    settle(view)
  end

  @doc "Gives the things of a list in a block this order as a page does that names the block's first input for it."
  def drag_by_form(view, place, order, html) do
    {uid, sort} = @sorts[place]
    params = uid |> posted(sort, Enum.map(order, &to_string/1), html) |> Map.put("_target", ~w(entry_block sequence))
    view |> element("#entry_block_form-#{uid}") |> render_change(params)
    settle(view)
  end

  defp validate(view, html, event) do
    params = html |> form_params(@form) |> event.() |> with_operation(view)
    view |> with_target(cid_of(view, "#article_form-el")) |> render_hook("validate", params)
  end

  defp post(view, uid, path, value, html),
    do: view |> element("#entry_block_form-#{uid}") |> render_change(posted(uid, path, value, html))

  defp posted(uid, path, value, html) do
    path = ["entry_block", "block" | path]
    html |> form_params("#entry_block_form-#{uid}") |> put_in(path, value) |> Map.put("_target", path)
  end

  # Their keys
  defp pictures(html), do: html |> find("#{@photos} figure") |> LazyHTML.attribute("data-key")

  defp photos(view, event, params), do: view |> with_target(cid_of(view, @photos)) |> render_hook(event, params)

  defp blocks(view, message), do: Phoenix.LiveView.send_update(view.pid, BlockField, [{:id, @blocks} | message])

  ## What there is in the end

  @doc "What the saved article has in each place."
  def stored(%{article: %{id: id}}) do
    article = Article |> Repo.get!(id) |> Repo.preload([:items, photos: :gallery_objects])
    blocks = for %{block: block} <- EditSession.saved_rows(Article, id).blocks, do: block
    by_uid = Map.new(blocks, &{&1.uid, &1})

    %{
      field: [article.title],
      item: for(item <- Enum.sort_by(article.items, & &1.sequence), do: item.label),
      quote: Enum.map(article.quotes, & &1.text),
      picture: article.photos.gallery_objects |> Enum.sort_by(&{&1.sequence, &1.id}) |> Enum.map(& &1.config["alt"]),
      cell: for(row <- (by_uid["table"] || %{table_rows: []}).table_rows, do: hd(row.vars).value),
      block_picture: album_titles(by_uid["album"]),
      picked: stored_notes(by_uid["picks"]),
      block: for(%{uid: uid} = block <- blocks, uid not in ~w(table album picks card), do: block.description)
    }
    |> Map.merge(in_card(by_uid["card"]))
  end

  defp stored_notes(nil), do: []

  defp stored_notes(%{identifier_metas: metas} = block) do
    %{block_identifiers: picked} = Repo.preload(block, [block_identifiers: :identifier], force: true)
    for %{identifier: entry} <- picked, do: get_in(metas, [meta_key(entry), "note"]) || ""
  end

  defp in_card(nil), do: %{}

  defp in_card(%{refs: [ref], vars: [name, wide, size]}),
    do: %{card_text: [ref.data.data.text], name: [name.value], wide: [to_string(wide.value_boolean)], size: [size.value]}

  @doc "The titles that are stored in the block's gallery for pictures it doesn't have."
  def titles_of_nothing(%{article: %{id: id}}) do
    [%{gallery: gallery, data: %{data: %{gallery_object_overrides: texts}}}] =
      for %{block: %{uid: "album", refs: [ref]}} <- EditSession.saved_rows(Article, id).blocks, do: ref

    there = Enum.map(gallery.gallery_objects, &to_string(&1.image_id))
    for text <- texts, to_string(text.object_id) not in there, do: text.title
  end

  defp album_titles(%{refs: [%{gallery: %{gallery_objects: objects}, data: %{data: %{gallery_object_overrides: texts}}}]}) do
    titles = Map.new(texts, &{to_string(&1.object_id), &1.title})
    for object <- objects, do: titles[to_string(object.image_id)]
  end

  defp album_titles(_), do: []

  def session(c), do: EditSession.whereis(EditSession.ref_for(c.article))
end
