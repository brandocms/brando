defmodule BrandoAdmin.Components.Form.Input.ChangeTrackingTest do
  # Not async: one test sets the node's :languages, which every test reads
  use ExUnit.Case, async: false
  use Brando.ConnCase

  import Phoenix.Component, only: [to_form: 2]
  alias Phoenix.Component
  require Phoenix.LiveViewTest
  alias Brando.Factory
  alias BrandoAdmin.Components.Form.Block
  alias BrandoAdmin.Components.Form.Input.Blocks.{PictureBlock, VideoBlock}
  alias BrandoAdmin.Components.Form.Input.{MultiSelect, RenderVar, Select}
  alias Ecto.Changeset

  for type <- [:image, :file, :video, :gallery] do
    test "#{type} var follows nil, replacement and clear from the parent" do
      type = unquote(type)
      key = :"#{type}_id"
      user = Factory.insert(:random_user)
      assets = [insert_asset(type, user), insert_asset(type, user)]

      Enum.reduce([nil | assets] ++ [nil], %Phoenix.LiveView.Socket{}, fn asset, socket ->
        id = asset && asset.id
        var = struct(Brando.Content.Var, %{key => id, :type => type, :key => "media", :creator_id => user.id})
        form = to_form(Changeset.change(var), as: "var")
        [updated] = RenderVar.update_many([{%{id: "stable-var", var: form}, socket}])
        assert updated.assigns[key] == id
        assert updated.assigns.value_id == id
        assert updated.assigns.value == id
        assert (updated.assigns[type] && updated.assigns[type].id) == id
        updated
      end)
    end
  end

  test "schema choices load once, when a variable first renders a link definition" do
    var = %Brando.Content.Var{type: :string, key: "cta"}
    string = to_form(Changeset.change(var), as: "var")
    link = to_form(Changeset.change(var, type: :link), as: "var")
    editor = %{id: "cta", var: link, edit: true, render: :content}

    for initial <- [%{editor | var: string}, %{editor | edit: false}, %{editor | render: :config}] do
      [socket] = RenderVar.update_many([{initial, %Phoenix.LiveView.Socket{}}])
      refute Map.has_key?(socket.assigns, :blueprint_schema_opts)

      [socket] = RenderVar.update_many([{editor, socket}])
      assert %{label: "page", value: Brando.Pages.Page} in socket.assigns.blueprint_schema_opts

      # A distinct list makes a second lookup visible.
      socket = Component.assign(socket, :blueprint_schema_opts, [])
      [socket] = RenderVar.update_many([{initial, socket}])
      [socket] = RenderVar.update_many([{editor, socket}])
      assert socket.assigns.blueprint_schema_opts == []
    end
  end

  test "a truthy edit flag renders the selected schema even for a hidden link definition" do
    var = %Brando.Content.Var{
      type: :link,
      key: "cta",
      placement: :hidden,
      link_identifier_schemas: [to_string(Brando.Pages.Page)]
    }

    form = to_form(Changeset.change(var), as: "var")
    html = Phoenix.LiveViewTest.render_component(RenderVar, id: "cta", var: form, edit: "true")

    selected = html |> LazyHTML.from_fragment() |> LazyHTML.query("#var_link_identifier_schemas-selected-rows")
    assert LazyHTML.text(selected) =~ "page"
  end

  test "color vars carry their resolved palette through both editor modes" do
    form =
      to_form(Changeset.change(%Brando.Content.Var{type: :color, key: "color", label: "Color", value: "#123456"}),
        as: "var"
      )

    for edit <- [false, true] do
      html = Phoenix.LiveViewTest.render_component(RenderVar, id: "color-var", var: form, edit: edit)
      assert html =~ "Brando.ColorPicker"
      assert html =~ "#123456"
    end
  end

  test "picture ref reconciles replacement and clear without losing same-ID processed metadata" do
    a = %Brando.Images.Image{id: 11, path: "old.jpg", formats: [:jpg]}
    b = %Brando.Images.Image{id: 22, path: "new.jpg", formats: [:jpg]}
    socket = %Phoenix.LiveView.Socket{}
    {:ok, socket} = PictureBlock.update(picture_assigns(a), socket)
    assert socket.assigns.file_name == "old.jpg"
    {:ok, socket} = PictureBlock.update(picture_assigns(b), socket)
    assert socket.assigns.image.id == 22
    assert socket.assigns.file_name == "new.jpg"

    processed = %{b | path: "processed.jpg"}
    {:ok, socket} = PictureBlock.update(%{event: "image_processed", image: processed}, socket)
    {:ok, socket} = PictureBlock.update(picture_assigns(b), socket)
    assert socket.assigns.image == processed
    assert socket.assigns.file_name == "processed.jpg"

    {:ok, socket} = PictureBlock.update(picture_assigns(nil), socket)
    assert socket.assigns.image == nil
    assert socket.assigns.file_name == nil
  end

  test "unchanged parent ref does not roll back an in-flight local picker result" do
    a = %Brando.Images.Image{id: 11, path: "old.jpg"}
    b = %Brando.Images.Image{id: 22, path: "picked.jpg"}
    {:ok, socket} = PictureBlock.update(picture_assigns(a), %Phoenix.LiveView.Socket{})
    socket = Component.assign(socket, :image, b)
    {:ok, socket} = PictureBlock.update(picture_assigns(a), socket)
    assert socket.assigns.image == b
    {:ok, socket} = PictureBlock.update(picture_assigns(b), socket)
    assert socket.assigns.image == b
  end

  test "video ref refreshes document, type and cover on replacement and clears all on removal" do
    a = %Brando.Videos.Video{id: 11, type: :youtube, thumbnail: %Brando.Images.Image{id: 31}}
    b = %Brando.Videos.Video{id: 22, type: :upload, thumbnail: %Brando.Images.Image{id: 32}}
    {:ok, socket} = VideoBlock.update(video_assigns(a), %Phoenix.LiveView.Socket{})
    {:ok, socket} = VideoBlock.update(video_assigns(b), socket)
    assert socket.assigns.video.id == 22
    assert socket.assigns.video_data.id == 22
    assert socket.assigns.type == :upload
    assert socket.assigns.cover_image_id == 32
    {:ok, socket} = VideoBlock.update(video_assigns(nil), socket)
    assert socket.assigns.video == nil
    assert socket.assigns.video_data == %{}
    assert socket.assigns.cover_image == nil
    assert socket.assigns.cover_image_id == nil
  end

  test "a parent acknowledgement preserves the local video cover's picker ID" do
    video = %Brando.Videos.Video{id: 11, type: :youtube, thumbnail: nil}
    props = video_assigns(video)
    {:ok, socket} = VideoBlock.update(props, %Phoenix.LiveView.Socket{})

    socket =
      socket
      |> Component.assign(:cover_image, %Brando.Images.Image{id: 44, path: "picked-cover.jpg"})
      |> Component.assign(:cover_image_id, 44)

    data = %Brando.Villain.Blocks.VideoBlock.Data{cover_image_id: 44}

    block = to_form(Changeset.change(%Brando.Villain.Blocks.VideoBlock{data: data}), as: "block")
    {:ok, socket} = VideoBlock.update(%{props | block: block}, socket)
    assert socket.assigns.cover_image_id == 44
    assert socket.assigns.cover_image.path == "picked-cover.jpg"
  end

  test "ref resolver follows the FK when an association is stale or unloaded" do
    stale = %Brando.Content.Ref{uid: "ref", image_id: 22, image: %Brando.Images.Image{id: 11}}
    image = %Brando.Images.Image{id: 22}
    fetch = fn 22 -> {:ok, image} end
    assert Block.resolve_ref_association(to_form(Changeset.change(stale), as: "ref"), :image, :image_id, fetch) == image
    unloaded = %Brando.Content.Ref{uid: "ref", image_id: 22}

    assert Block.resolve_ref_association(to_form(Changeset.change(unloaded), as: "ref"), :image, :image_id, fetch) ==
             image

    cleared = %{stale | image_id: nil}
    assert Block.resolve_ref_association(to_form(Changeset.change(cleared), as: "ref"), :image, :image_id, fetch) == nil
  end

  for {component, name, value} <- [{Select, :placeholder, "one"}, {MultiSelect, :link_identifier_schemas, ["one"]}],
      open? <- [true, false] do
    @tag component: component, field: name, value: value, open?: open?
    test "#{inspect(component)} (open: #{open?}) refreshes literal options and runtime language tokens", c do
      choices = fn socket, options -> c |> choice([], options: options) |> pick_from(c, socket) end

      socket = choices.(nil, [%{label: "Old", value: "one"}])
      assert labels(socket) == ["Old"]
      socket = choices.(socket, [%{label: "New", value: "one"}, %{label: "Two", value: "two"}])
      assert labels(socket) == if(c.open?, do: ["New", "Two"], else: ["New"])
      previous = Brando.config(:languages)
      on_exit(fn -> Application.put_env(:brando, :languages, previous) end)
      Application.put_env(:brando, :languages, [[value: "one", text: "A language"]])
      socket = choices.(socket, :languages)
      assert labels(socket) == ["A language"]
      Application.put_env(:brando, :languages, [[value: "one", text: "Updated language"]])
      assert labels(choices.(socket, :languages)) == ["Updated language"]
    end

    @tag component: component, field: name, value: value, open?: open?
    test "#{inspect(component)} (open: #{open?}) reloads callable options only for declared dependencies", c do
      provider = fn form, _opts ->
        send(self(), {:options_loaded, form[:key].value})
        [%{label: form[:key].value, value: "one"}]
      end

      edit = fn socket, attrs ->
        c |> choice(attrs, options: provider, options_depends_on: [:key]) |> pick_from(c, socket)
      end

      socket = edit.(nil, key: "a", label: "Old")
      assert_receive {:options_loaded, "a"}
      socket = edit.(socket, key: "a", label: "New")
      refute_receive {:options_loaded, _}
      socket = edit.(socket, key: "b", label: "New")
      assert_receive {:options_loaded, "b"}
      assert labels(socket) == ["b"]
    end
  end

  defp choice(c, attrs, opts) do
    var = struct!(Brando.Content.Var, [{c.field, c.value} | attrs])
    %{id: "choice", field: to_form(Changeset.change(var), as: "var")[c.field], opts: opts, open: c.open?}
  end

  defp pick_from(props, c, nil), do: pick_from(props, c, elem(c.component.mount(%Phoenix.LiveView.Socket{}), 1))
  defp pick_from(props, c, socket), do: elem(c.component.update(props, socket), 1)

  # What the picker lists, or the field shows while it is closed
  defp labels(%{assigns: assigns}), do: Enum.map(assigns.input_options || Map.values(assigns.shown_options), & &1.label)

  test "MultiSelect follows parent selections and options while retaining its open state" do
    make_field = fn values ->
      to_form(Changeset.change(%Brando.Content.Var{link_identifier_schemas: values}), as: "var")[:link_identifier_schemas]
    end

    props = %{id: "multi", field: make_field.(["one"]), opts: [options: [%{label: "One", value: "one"}]]}
    {:ok, socket} = MultiSelect.mount(%Phoenix.LiveView.Socket{})
    {:ok, socket} = MultiSelect.update(props, socket)
    socket = Component.assign(socket, :open, true)
    props = %{props | field: make_field.(["two"]), opts: [options: [%{label: "Two", value: "two"}]]}
    {:ok, socket} = MultiSelect.update(props, socket)
    assert socket.assigns.selected_options == ["two"]
    assert socket.assigns.input_options == [%{label: "Two", value: "two"}]
    assert socket.assigns.invalid_options == []
    assert socket.assigns.open
  end

  test "MultiSelect checks and clears missing choices against the refreshed provider" do
    var = %Brando.Content.Var{link_identifier_schemas: ["one", "two"]}
    field = to_form(Changeset.change(var), as: "var")[:link_identifier_schemas]

    provider = fn _, _ ->
      other = for i <- 1..50, do: %{label: "Choice #{i}", value: i}
      [Process.get(:choice) | other]
    end

    props = %{id: "multi", field: field, opts: [options: provider]}
    Process.put(:choice, %{label: "One", value: "one"})
    {:ok, socket} = MultiSelect.mount(%Phoenix.LiveView.Socket{})
    {:ok, socket} = MultiSelect.update(props, socket)
    assert socket.assigns.invalid_options == [%{title: "two"}]

    Process.put(:choice, %{label: "Two", value: "two"})
    {:ok, socket} = MultiSelect.update(%{action: :force_refresh_options}, socket)
    assert socket.assigns.invalid_options == [%{title: "one"}]
    {:noreply, socket} = MultiSelect.handle_event("clear_invalid_options", %{}, socket)
    assert socket.assigns.selected_options == ["two"]
  end

  test "Select updates its label and parent options while preserving local open state" do
    field = to_form(Changeset.change(%Brando.Pages.Page{title: "one"}), as: "entry")[:title]
    props = %{id: "select", field: field, opts: [options: [%{label: "Old", value: "one"}], inline: false], inline: true}
    {:ok, socket} = Select.mount(%Phoenix.LiveView.Socket{})
    {:ok, socket} = Select.update(props, socket)
    assert socket.assigns.select_label == "Old"
    assert socket.assigns.inline
    socket = Component.assign(socket, :open, true)
    props = %{props | opts: [options: [%{label: "New", value: "one"}], inline: false]} |> Map.delete(:inline)
    {:ok, socket} = Select.update(props, socket)
    assert socket.assigns.select_label == "New"
    assert socket.assigns.open
    refute socket.assigns.inline
    assert socket.assigns.initial_run == false
  end

  test "Select explicit provider refresh also refreshes the displayed label" do
    field = to_form(Changeset.change(%Brando.Pages.Page{title: "one"}), as: "entry")[:title]
    provider = fn _, _ -> [%{label: Process.get(:option_label), value: "one"}] end
    props = %{id: "select", field: field, opts: [options: provider]}
    Process.put(:option_label, "Old")
    {:ok, socket} = Select.mount(%Phoenix.LiveView.Socket{})
    {:ok, socket} = Select.update(props, socket)
    Process.put(:option_label, "Refreshed")
    {:ok, socket} = Select.update(%{action: :force_refresh_options}, socket)
    assert socket.assigns.select_label == "Refreshed"
  end

  test "Select optimistic labels keep markup passed as {:safe, iodata} and escape other labels" do
    field = to_form(Changeset.change(%Brando.Pages.Page{title: "one"}), as: "entry")[:title]
    title = ~s|<img src=x onerror="alert(1)"> & title|

    for {option, expected} <- [
          {%{label: {:safe, "<em>Emphasis</em>"}, value: "one"}, "<em>Emphasis</em>"},
          {%{label: title, value: "one"}, Phoenix.HTML.html_escape(title) |> Phoenix.HTML.safe_to_string()},
          {%{entry: nil, status: :draft, label: title, value: "one"},
           Phoenix.HTML.html_escape(title) |> Phoenix.HTML.safe_to_string()}
        ] do
      html =
        Phoenix.LiveViewTest.render_component(Select, id: "select", field: field, opts: [options: [option]], open: true)
        |> Floki.parse_document!()

      assert Floki.attribute(html, "button.options-option", "data-select-label") == [expected]
      assert Floki.find(html, ".select-label img, .options-option img") == []
    end
  end

  # A select var's choices are typed by admins: their optimistic label, which
  # uiCommands.js sets as markup, must decode to escaped text.
  test "Select optimistic labels escape select var choices" do
    field = to_form(Changeset.change(%Brando.Pages.Page{title: "s"}), as: "entry")[:title]
    label = ~s|<img src=x onerror="alert(1)"> & small|
    options = RenderVar.select_options([%Brando.Content.Var.Option{label: %{"en" => label, "no" => label}, value: "s"}])

    html =
      Phoenix.LiveViewTest.render_component(Select, id: "select", field: field, opts: [options: options], open: true)
      |> Floki.parse_document!()

    assert Floki.attribute(html, "button.options-option", "data-select-label") ==
             [Phoenix.HTML.html_escape(label) |> Phoenix.HTML.safe_to_string()]

    # The filter matches the label as typed, not its escaped form
    assert Floki.attribute(html, "button.options-option", "data-label") == [label]

    assert Floki.find(html, ".select-label img, .options-option img") == []
  end

  defp picture_assigns(image) do
    block = %Brando.Villain.Blocks.PictureBlock{data: %Brando.Villain.Blocks.PictureBlock.Data{}}
    ref = %Brando.Content.Ref{uid: "picture-ref", image_id: image && image.id, image: image}

    %{
      block: to_form(Changeset.change(block), as: "block"),
      ref_form: to_form(Changeset.change(ref), as: "ref"),
      form_id: "page_form"
    }
  end

  defp video_assigns(video) do
    block = %Brando.Villain.Blocks.VideoBlock{data: %Brando.Villain.Blocks.VideoBlock.Data{}}
    ref = %Brando.Content.Ref{uid: "video-ref", video_id: video && video.id, video: video}
    %{block: to_form(Changeset.change(block), as: "block"), ref_form: to_form(Changeset.change(ref), as: "ref")}
  end

  defp insert_asset(:file, user),
    do: Brando.Repo.insert!(%Brando.Files.File{filename: "fixture.txt", creator_id: user.id})

  defp insert_asset(:gallery, _user), do: Factory.insert(:gallery)
  defp insert_asset(type, user), do: Factory.insert(type, creator: user)
end
