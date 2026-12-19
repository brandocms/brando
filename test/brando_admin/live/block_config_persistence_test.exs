defmodule BrandoAdmin.BlockConfigPersistenceTest do
  # Every `validate_block` must post the block's choices, ref data and vars
  # even when their config modal is closed. Each test starts from a block
  # just inserted, unsaved, as an editor adds one.
  use Brando.LiveCase, async: true

  alias Brando.ProposalFixtures, as: Fixtures

  @ref ["entry_block", "block", "refs", "0", "data", "data"]
  @vars ["entry_block", "block", "vars"]

  setup %{current_user: user} do
    {:ok, page: Factory.insert(:page, creator: user, title: "Config page")}
  end

  for {type, field} <- [fragment: :fragment_id, container: :container_id] do
    test "a #{type} block loads choices on open and keeps the selection through close, reopen and save", c do
      type = unquote(type)
      field = unquote(field)
      {view, uid} = insert_new(c, type)

      # A choice added after the block mounted must be available on first open.
      choice = create_choice(type, c.current_user)
      path = ["entry_block", "block", to_string(field)]
      select = ~s(#block-#{uid}_config [data-select-input$="_#{field}"])

      open_config(view, uid)
      view |> element("#{select} .button-edit") |> render_click()
      view |> element(~s(#{select} .options-option[value="#{choice.id}"])) |> render_click()

      # The select's JS dispatches a change on its hidden input.
      value = get_in(params(view, uid), path)
      assert value == to_string(choice.id)
      change(view, uid, path, value)
      close_config(view)
      refute has_element?(view, select)
      assert get_in(params(view, uid), path) == value

      change(view, uid, ["entry_block", "block", "collapsed"], "true")
      open_config(view, uid)
      assert has_element?(view, "#{select} .select-label", "New choice")
      close_config(view)
      save(view)
      assert Map.fetch!(saved_block(c.page), field) == choice.id
    end
  end

  defp create_choice(:fragment, user),
    do: Factory.insert(:fragment, creator: user, title: "New choice", rendered_blocks: "<p>Embedded content</p>")

  defp create_choice(:container, user) do
    {:ok, container} =
      Brando.Content.create_container(%{name: "New choice", namespace: "general", code: "<div>{{ content }}</div>"}, user)

    container
  end

  # What a block posts must not depend on whether its ref's config is open.
  describe "a ref's config, closed and open" do
    for type <- ~w(header text picture video gallery map file) do
      test "posts the same params (#{type})", c do
        {view, uid} = insert_new(c, ref_module(c.current_user, unquote(type)))
        closed = params(view, uid)

        open_config(view, ref_uid(view, uid))
        open = params(view, uid)

        assert get_in(closed, @ref) != %{}
        assert closed == open
      end
    end
  end

  # Set with the modal open, then two validates with it closed, then saved
  # and shown in the config of the reopened entry.
  describe "a ref's config values survive closed-config validates and a save" do
    test "a header's id, link and level", c do
      {view, uid} = insert_new(c, ref_module(c.current_user, "header"))
      change(view, uid, @ref ++ ["text"], "Heading one")
      config = %{"id" => "anchor-one", "link" => "https://example.com/one", "level" => "3"}
      set_in_config(view, uid, config)

      change(view, uid, @ref ++ ["text"], "Heading two")
      save(view)

      assert %{text: "Heading two", id: "anchor-one", link: "https://example.com/one", level: 3} = saved_ref_data(c.page)
      assert_in_config(open(c), uid, config)
    end

    test "a text ref's type", c do
      {view, uid} = insert_new(c, ref_module(c.current_user, "text"))
      set_in_config(view, uid, %{"type" => "lede"})

      change(view, uid, @ref ++ ["text"], "<p>Edited with the config closed</p>")
      save(view)

      assert %{text: "<p>Edited with the config closed</p>", type: type} = saved_ref_data(c.page)
      assert to_string(type) == "lede"
      assert_in_config(open(c), uid, %{"type" => "lede"})
    end

    # The video's loop is a switch (`Input.override_toggle_group`)
    for {type, values, expected} <- [
          {"picture", %{"alt" => "Alt one", "fetchpriority" => "high", "img_class" => "img-one"},
           %{alt: "Alt one", fetchpriority: "high", img_class: "img-one"}},
          {"video", %{"loop" => "true", "video_class" => "video-one", "opacity" => "40"},
           %{loop: "true", video_class: "video-one", opacity: "40"}},
          {"gallery", %{"display" => "list", "lightbox" => "true", "class" => "gallery-one"},
           %{display: "list", lightbox: "true", class: "gallery-one"}},
          {"file", %{"description" => "About the file", "target_blank" => "true", "download" => "false"},
           %{description: "About the file", target_blank: "true", download: "false"}}
        ] do
      test "a #{type} ref's config", c do
        {view, uid} = insert_new(c, ref_module(c.current_user, unquote(type)))
        set_in_config(view, uid, unquote(Macro.escape(values)))

        # The block's collapse toggle is in its form: each change posts the
        # whole form, with the ref's config closed
        change(view, uid, ["entry_block", "block", "collapsed"], "true")
        change(view, uid, ["entry_block", "block", "collapsed"], "false")
        save(view)

        data = saved_ref_data(c.page)

        assert Map.new(unquote(Macro.escape(expected)), fn {k, _} -> {k, to_string(Map.fetch!(data, k))} end) ==
                 unquote(Macro.escape(expected))

        assert_in_config(open(c), uid, unquote(Macro.escape(values)))
      end
    end
  end

  # Config vars have no input outside the config modal, and a `:hidden` var
  # none anywhere: on an unsaved block it has no primary key either, so it
  # posts what it holds (`carried_var/1`). A var cast from fewer params is
  # rebuilt blank: no key, no value.
  test "config and hidden vars survive closed-config edits and two saves", c do
    {view, uid} = insert_new(c, config_vars_module(c.current_user))
    change(view, uid, @vars ++ ["0", "value"], "Body one")

    open_config(view, uid)
    change(view, uid, @vars ++ ["1", "value"], "Config one")
    change(view, uid, ["entry_block", "block", "description"], "Described block")
    close_config(view)

    change(view, uid, @vars ++ ["0", "value"], "Body two")
    save(view)

    assert %{description: "Described block", vars: vars} = saved_block(c.page)

    assert Enum.map(vars, &{&1.key, &1.value}) == [
             {"body_text", "Body two"},
             {"config_note", "Config one"},
             {"tracking_id", "trk-000"}
           ]

    # The vars are saved now, a different cast from the first save's
    view = open(c)
    open_config(view, uid)
    change(view, uid, @vars ++ ["1", "value"], "Config two")
    close_config(view)
    change(view, uid, @vars ++ ["0", "value"], "Body three")
    save(view)

    assert %{vars: vars} = saved_block(c.page)

    assert Enum.map(vars, &{&1.key, &1.value}) == [
             {"body_text", "Body three"},
             {"config_note", "Config two"},
             {"tracking_id", "trk-000"}
           ]
  end

  defp ref_module(user, type),
    do: Fixtures.module!(user, "Ref #{type}", "{% ref refs.r %}", refs: [Fixtures.ref("r", %{type: type, data: %{}})])

  defp config_vars_module(user) do
    Fixtures.module!(user, "Config Vars", "<p>{{ body_text }}</p>",
      vars: [
        %{type: "string", key: "body_text", label: "Body text", value: "Body default", placement: "content"},
        %{type: "string", key: "config_note", label: "Config note", value: "Config default", placement: "config"},
        %{type: "string", key: "tracking_id", label: "Tracking id", value: "trk-000", placement: "hidden"}
      ]
    )
  end

  defp open(c) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  # A block picked from "All modules" on the empty page, still unsaved
  defp insert_new(c, block) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, ~s([data-testid="all-modules"]))
    view |> element(~s([data-testid="all-modules"])) |> render_click()
    view |> element(insert_button(block)) |> render_click()
    [uid] = view |> render() |> Floki.parse_document!() |> Floki.attribute("form[id^=entry_block_form-]", "id")
    {view, String.replace_prefix(uid, "entry_block_form-", "")}
  end

  defp insert_button(%{id: id}), do: ~s(button[phx-click*="insert_module"][phx-value-module-id$="#{id}"])
  defp insert_button(type), do: ~s(button[phx-click*="insert_#{type}"])

  defp ref_uid(view, uid) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("#entry_block_form-#{uid} .base-block.ref-block", "data-block-uid")
    |> List.first()
  end

  defp params(view, uid), do: view |> render() |> form_params("#entry_block_form-#{uid}")

  # A ref's cog, or "Configure" in a block's menu
  defp open_config(view, uid),
    do:
      view
      |> element(~s|:is(.block-action, .menu-item)[phx-click="open_block_config"][phx-value-uid="#{uid}"]|)
      |> render_click()

  # The open config's Done or Close: one is open at a time
  defp close_config(view),
    do: view |> element(~s(.btn--primary[phx-click*="close_block_config"])) |> render_click()

  # Each value through its widget in the open config, then the config closed:
  # a switch is clicked, any other input posts the value, which a radio,
  # checkbox or option must offer
  defp set_in_config(view, uid, values) do
    open_config(view, ref_uid(view, uid))
    for {field, value} <- values, do: set_widget(view, uid, field, value)
    close_config(view)
  end

  defp set_widget(view, uid, field, value) do
    if has_element?(view, switch(field)) do
      unless switch_state(view, field) == value, do: view |> element(switch(field)) |> render_click()
      assert switch_state(view, field) == value
    else
      assert Enum.any?(widgets(view, field), &offers?(&1, value)), "the config offers no #{field} #{inspect(value)}"
      change(view, uid, @ref ++ [field], value)
    end
  end

  # Each value set in its widget in the ref's open config
  defp assert_in_config(view, uid, values) do
    open_config(view, ref_uid(view, uid))

    for {field, value} <- values do
      if has_element?(view, switch(field)),
        do: assert(switch_state(view, field) == value),
        else:
          assert(Enum.any?(widgets(view, field), &shows?(&1, value)), "the config shows no #{field} #{inspect(value)}")
    end

    close_config(view)
  end

  defp switch(field), do: ~s(.modal button[role="switch"][phx-value-field="#{field}"])

  defp switch_state(view, field),
    do: view |> element(switch(field)) |> render() |> Floki.parse_fragment!() |> Floki.attribute("aria-checked") |> hd()

  # The open config's inputs for a field of the ref's data, without the
  # hidden carried inputs and anything disabled
  defp widgets(view, field) do
    name = Enum.reduce(tl(@ref) ++ [field], hd(@ref), &"#{&2}[#{&1}]")

    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find(~s(.modal [name="#{name}"]))
    |> Enum.reject(&(Floki.attribute(&1, "type") == ["hidden"] or Floki.attribute(&1, "disabled") != []))
  end

  defp offers?({"select", _, _} = select, value), do: Floki.find(select, ~s(option[value="#{value}"])) != []
  defp offers?({"textarea", _, _}, _value), do: true

  defp offers?(input, value) do
    case Floki.attribute(input, "type") do
      ["radio"] -> Floki.attribute(input, "value") == [value]
      # Unchecked, a checkbox posts its hidden "false"
      ["checkbox"] -> Floki.attribute(input, "value") == [value] or value == "false"
      _ -> true
    end
  end

  defp shows?({"select", _, _} = select, value), do: Floki.attribute(select, "option[selected]", "value") == [value]
  defp shows?({"textarea", _, _} = textarea, value), do: String.trim(Floki.text(textarea)) == value

  defp shows?(input, value) do
    checked? = Floki.attribute(input, "checked") != []

    case Floki.attribute(input, "type") do
      ["radio"] -> checked? and Floki.attribute(input, "value") == [value]
      ["checkbox"] -> checked? == (Floki.attribute(input, "value") == [value])
      _ -> Floki.attribute(input, "value") == [value]
    end
  end

  # A change to one field of the block's form, as the browser sends it
  defp change(view, uid, path, value) do
    selector = "#entry_block_form-#{uid}"
    params = view |> params(uid) |> put_in(path, value) |> Map.put("_target", path)
    view |> element(selector) |> render_change(params)
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end

  defp saved_block(page) do
    [%{block: block}] = Brando.EditSessionEditors.rows(page)
    %{block | vars: Enum.sort_by(block.vars, & &1.sequence)}
  end

  defp saved_ref_data(page) do
    [ref] = saved_block(page).refs
    ref.data.data
  end
end
