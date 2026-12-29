defmodule BrandoAdmin.BlockGalleryEditorsTest do
  # A gallery in a block, with two editors in it at once and with replies that
  # come late: an upload, a click in a picker, a copy from the image editor. An
  # image is named by a letter; `aa` has one image twice.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]

  alias Brando.BlockMedia
  alias Brando.Content.Block
  alias Brando.EditSession
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures

  @gallery ~w(entry_block block refs 0 gallery)

  setup c do
    uri = "gallery-#{System.unique_integer([:positive])}"
    page = Factory.insert(:page, creator: c.current_user, title: "Gallery", uri: uri)
    images = for _ <- 1..4, do: Factory.insert(:image, creator_id: c.current_user.id, status: :processed)
    c = Map.merge(c, %{page: page, uid: uid(), images: images})
    insert_block!(c, block(c[:album], c))
    colleague = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {:ok, Map.put(c, :other_conn, log_in_user(Phoenix.ConnTest.build_conn(), colleague))}
  end

  describe "two editors at once" do
    for {album, mine, theirs, shown} <- [
          {"", {:add, :c}, {:add, :d}, [c: "", d: ""]},
          {"", {:pick, :c}, {:pick, :d}, [c: "", d: ""]},
          {"ab", {:add, :c}, {:add, :d}, [a: "0", b: "1", c: "", d: ""]},
          {"ab", {:add, :c}, {:drop, 0}, [b: "1", c: ""]},
          {"ab", {:title, 0, "Mine"}, {:title, 1, "Theirs"}, [a: "Mine", b: "Theirs"]},
          {"aba", {:drop, 2}, {:title, 0, "Theirs"}, [a: "Theirs", b: "1"]},
          {"aba", {:drop, 0}, {:title, 2, "Theirs"}, [b: "1", a: "Theirs"]},
          {"aba", {:drag, 2, 0}, {:title, 0, "Theirs"}, [a: "2", a: "Theirs", b: "1"]},
          {"aba", {:drag, 2, 0}, {:add, :c}, [a: "2", a: "0", b: "1", c: ""]}
        ],
        first <- [:mine, :theirs] do
      @tag album: album, mine: mine, theirs: theirs, shown: shown, first: first
      test "#{inspect(album)}: #{inspect(mine)} and #{inspect(theirs)} are both kept (first: #{first})", c do
        {a, b} = editors(c)
        changes = [fn -> change(a, c, c.mine) end, fn -> change(b, c, c.theirs) end]
        at_once(c, if(c.first == :mine, do: changes, else: Enum.reverse(changes)))
        for view <- [a, b], do: await(fn -> Enum.sort(shown(view, c)) == Enum.sort(c.shown) end)
        assert shown(a, c) == shown(b, c)
        # Of two pictures put in at the end, either can be the last
        unless match?({{put, _}, {put, _}} when put in [:add, :pick], {c.mine, c.theirs}),
          do: assert(shown(a, c) == c.shown)

        ends_with(c, a, shown(a, c))
      end
    end

    # As before 0.55, when a text had no name of its own
    for first <- [:mine, :theirs] do
      @tag album: "ab", first: first, named: false
      test "texts stored without names are both kept (first: #{first})", c do
        {a, b} = editors(c)
        changes = [fn -> change(a, c, {:title, 0, "Mine"}) end, fn -> change(b, c, {:title, 1, "Theirs"}) end]
        at_once(c, if(c.first == :mine, do: changes, else: Enum.reverse(changes)))
        for view <- [a, b], do: await(fn -> shown(view, c) == [a: "Mine", b: "Theirs"] end)
        ends_with(c, a, a: "Mine", b: "Theirs")
      end
    end
  end

  # What a page posts was drawn before it heard of the colleague's change
  describe "a page that is behind" do
    @tag album: "aba"
    test "takes out the use of an image it showed, and no other picture", c do
      {a, b} = editors(c)
      drawn = params(b, c)
      change(a, c, {:drag, 2, 0})
      change(a, c, {:add, :c})
      await(fn -> length(shown(b, c)) == 4 end)
      post(b, c, put_in(drawn, @gallery ++ ["drop_gallery_object_ids"], ["", "2"]), ["drop_gallery_object_ids"])
      for view <- [a, b], do: await(fn -> Enum.sort(shown(view, c)) == [a: "0", b: "1", c: ""] end)
    end
  end

  ## The block

  defp block(album, c) do
    objects = for {letter, n} <- album |> String.graphemes() |> Enum.with_index(), do: {image(c, letter), n}

    texts =
      for {image, n} <- objects do
        placement = Enum.count(objects, fn {other, at} -> other.id == image.id and at < n end)
        text = %{"title" => to_string(n), "use_default_title" => false, "placement" => placement}
        text = if c[:named] == false, do: text, else: Map.put(text, "uid", "text-#{n}")
        Map.merge(text, %{"object_id" => to_string(image.id), "object_type" => "image"})
      end

    gallery = %{
      "config_target" => "default",
      "gallery_objects" => for({image, n} <- objects, do: %{"image_id" => image.id, "sequence" => n})
    }

    data = %{"type" => "gallery", "data" => %{"gallery_object_overrides" => texts}}
    ref = %{"uid" => uid(), "name" => "it", "data" => data}
    refs = [Fixtures.ref("it", %{type: "gallery", data: %{}})]
    module = Fixtures.module!(c.current_user, "Gallery", "{% ref refs.it %}", refs: refs)
    %{"module_id" => module.id, "refs" => [if(objects == [], do: ref, else: Map.put(ref, "gallery", gallery))]}
  end

  defp insert_block!(c, params) do
    row = %{"uid" => c.uid, "type" => "module", "creator_id" => c.current_user.id, "source" => to_string(Page.Blocks)}
    changeset = Block.recursive_block_changeset(%Block{}, Map.merge(row, params), c.current_user)
    Repo.insert!(%Page.Blocks{entry_id: c.page.id, block_id: Repo.insert!(changeset).id, sequence: 0})
  end

  defp uid, do: Brando.Utils.generate_uid()

  defp letters(c), do: Enum.zip(~w(a b c d)a, c.images)
  defp image(c, letter), do: Keyword.fetch!(letters(c), :"#{letter}")

  ## The browser

  defp editors(c), do: {open(c.conn, c), open(c.other_conn, c)}

  defp open(conn, c) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "#block-#{c.uid} .gallery-upload-wrapper")
    view
  end

  # The images and the texts they have here, as the page shows them
  defp shown(view, c) do
    names = Map.new(letters(c), fn {letter, image} -> {to_string(image.id), letter} end)

    for picture <- view |> render() |> Floki.parse_document!() |> Floki.find("#block-#{c.uid} .gallery-object") do
      [id, title] =
        for name <- ~w(image_id title),
            do: picture |> Floki.attribute(~s(input[name$="[#{name}]"]), "value") |> List.first()

      {names[id], title || ""}
    end
  end

  defp params(view, c), do: view |> render() |> form_params(form(c))
  defp form(c), do: "#entry_block_form-#{c.uid}"

  defp post(view, c, params, path) do
    view |> element(form(c)) |> render_change(Map.put(params, "_target", @gallery ++ path))
    settle(view)
  end

  defp hook(view, event, params) do
    view |> with_target(cid_of(view, ".gallery-upload-wrapper")) |> render_click(event, params)
    settle(view)
  end

  # An upload
  defp change(view, c, {:add, letter}), do: BlockMedia.deliver(view, c.uid, "block_ref_gallery", image(c, letter))

  # In the picker
  defp change(view, c, {:pick, letter}), do: hook(view, "select_image", %{"id" => to_string(image(c, letter).id)})

  defp change(view, c, {:drop, index}) do
    path = ["drop_gallery_object_ids"]
    post(view, c, put_in(params(view, c), @gallery ++ path, ["", to_string(index)]), path)
  end

  defp change(view, c, {:drag, from, to}) do
    path = ["sort_gallery_object_ids"]
    params = params(view, c)
    {index, rest} = params |> get_in(@gallery ++ path) |> List.pop_at(from)
    post(view, c, put_in(params, @gallery ++ path, List.insert_at(rest, to, index)), path)
  end

  defp change(view, c, {:title, index, title}) do
    picture =
      view |> render() |> Floki.parse_document!() |> Floki.find("#block-#{c.uid} .gallery-object") |> Enum.at(index)

    [name] = Floki.attribute(picture, ~s(input[name$="[title]"]), "name")
    path = name |> String.replace("]", "") |> String.split("[")
    view |> element(form(c)) |> render_change(view |> params(c) |> put_in(path, title) |> Map.put("_target", path))
    settle(view)
  end

  # Both before either has heard of the other's
  defp at_once(c, changes) do
    session = EditSession.whereis(EditSession.ref_for(c.page))
    :sys.suspend(session)
    for change <- changes, do: change.()
    # Uploads for a gallery are taken a moment after they come
    Process.sleep(60)
    :sys.resume(session)
  end

  defp ends_with(c, view, expected) do
    # A save is two submits: the first collects the blocks, the second writes
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
    assert c.conn |> open(c) |> shown(c) == expected
  end
end
