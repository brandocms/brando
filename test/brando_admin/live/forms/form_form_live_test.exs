defmodule BrandoAdmin.Forms.FormFormLiveTest do
  use Brando.LiveCase, async: true

  alias Brando.Forms
  alias Brando.Forms.Form
  alias Brando.Translations

  setup %{current_user: user} do
    {:ok, form} =
      Forms.create_form(
        %{
          "title" => "Contact",
          "key" => "contact-#{System.unique_integer([:positive])}",
          "language" => "en",
          "status" => "published",
          "fields" => [
            %{"key" => "name", "type" => "text", "label" => "Full name", "width" => "half"},
            %{"key" => "email", "type" => "email", "label" => "Email", "width" => "half"},
            %{"key" => "message", "type" => "textarea", "label" => "Message"}
          ]
        },
        user
      )

    %{form: load(form.id)}
  end

  defp load(id) do
    {:ok, form} = Forms.get_form(%{matches: %{id: id}, preload: [:fields]})
    form
  end

  defp open(conn, id) do
    {view, html} = live_form(conn, "/admin/config/forms/update/#{id}", "form_form")
    {view, html}
  end

  defp rows(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find(".form-fields-designer .var-layout-row")
    |> Enum.map(fn row ->
      row |> Floki.find(".var-chip-key") |> Enum.map(&(&1 |> Floki.text() |> String.trim() |> String.trim_trailing("*")))
    end)
  end

  defp save(view) do
    view |> form("#form_form_form") |> render_submit()
    assert_redirect(view)
  end

  test "fields are laid out in rows and shown as visitors will see them", %{conn: conn, form: form} do
    {_view, html} = open(conn, form.id)

    assert rows(html) == [["name", "email"], ["message"]]
    assert html =~ ~s(class="site-form)
    assert html =~ "Full name"
  end

  test "a drop reorders the fields and starts the rows it reports", %{conn: conn, form: form} do
    {view, _html} = open(conn, form.id)
    [name, email, message] = Enum.map(form.fields, & &1.uid)

    view
    |> element(".form-fields-designer [phx-hook='Brando.VarLayout']")
    |> render_hook("reposition_vars", %{"rows" => [[message], [email, name]], "surface" => "content"})

    # The Form applies the change in its own update, after the event returns.
    assert rows(render(view)) == [["message"], ["email", "name"]]

    save(view)

    assert form.id |> load() |> Map.fetch!(:fields) |> Enum.map(&{&1.key, &1.new_row}) ==
             [{"message", true}, {"email", true}, {"name", false}]
  end

  test "an added field opens for editing and is saved with the form", %{conn: conn, form: form} do
    {view, _html} = open(conn, form.id)

    view |> element(".form-fields-quick-add button", "Dropdown") |> render_click()
    html = await_selector(view, ".modal.visible .form-field-options")

    assert rows(html) == [["name", "email"], ["message"], ["select"]]

    params = form_params(html, "#form_form_form")
    [{index, _}] = Enum.filter(params["form"]["fields"], fn {_, field} -> field["key"] == "select" end)

    params =
      params
      |> put_in(["form", "fields", index, "key"], "service")
      |> put_in(["form", "fields", index, "option_rows", "0", "label"], "Website")

    # The browser names each input as it changes
    for input <- [["key"], ["option_rows", "0", "label"]],
        do:
          view
          |> element("#form_form_form")
          |> render_change(Map.put(params, "_target", ["form", "fields", index | input]))

    save(view)

    service = form.id |> load() |> Map.fetch!(:fields) |> Enum.find(&(&1.key == "service"))
    assert service.type == :select
    assert service.option_values == ["option_1", "option_2"]
    assert service.option_labels["option_1"] == "Website"
  end

  test "typing in a field while offline is in that field, wherever it is by then", %{conn: conn, form: form} do
    {view, html} = open(conn, form.id)
    kill_live(view)
    typed = for {index, label} <- [{0, "Name"}, {2, "Your message"}], do: {"form[fields][#{index}][label]", label}
    form.fields |> hd() |> Repo.delete!()

    {view, _html} = open(conn, form.id)
    page_returns(view, html, "form_form", for({name, value} <- typed, do: typed_in_form(html, name, value)))
    labels = fn -> view |> render() |> form_params("#form_form_form") |> get_in(["form", "fields"]) end

    assert Map.new(labels.(), fn {_, field} -> {field["key"], field["label"]} end) == %{
             "email" => "Email",
             "message" => "Your message"
           }
  end

  # An option has nothing in the page to tell it by but the value it had
  describe "typing in the options of a field while offline" do
    setup %{conn: conn, form: form, current_user: user} do
      rows = for {value, label} <- [{"web", "Website"}, {"app", "App"}], do: %{"value" => value, "label" => label}
      {:ok, _} = with_options(form, rows, user)
      {view, html} = open(conn, form.id)
      kill_live(view)
      {:ok, html: html}
    end

    defp with_options(form, rows, user) do
      options = Map.new(Enum.with_index(rows), fn {row, index} -> {to_string(index), row} end)
      select = %{"key" => "service", "type" => "select", "label" => "Service"}
      id = Enum.find_value(load(form.id).fields, &(&1.key == "service" && &1.id))
      select = if id, do: Map.put(select, "id", id), else: select
      field = Map.merge(select, %{"option_rows_present" => "1", "option_rows" => options})
      Forms.update_form(form.id, %{"fields" => [field]}, user)
    end

    defp typed_in_option(html, index, name, value, opts \\ []),
      do: typed_in_form(html, "form[fields][0][option_rows][#{index}][#{name}]", value, opts)

    defp options(form), do: form.id |> load() |> Map.get(:fields) |> hd() |> Map.take([:option_values, :option_labels])

    test "is in them, in whatever order they are by then", c do
      labels = [{"app", "App"}, {"print", "PRINT"}, {"web", "Website"}]
      colleagues = for {value, label} <- labels, do: %{"value" => value, "label" => label}
      {:ok, _} = with_options(c.form, colleagues, c.current_user)
      {view, _html} = open(c.conn, c.form.id)

      typed = [
        typed_in_option(c.html, 0, "value", "site"),
        typed_in_option(c.html, 0, "label", "Site, offline", was: "Website"),
        typed_in_option(c.html, 1, "label", "App, offline", was: "App")
      ]

      page_returns(view, c.html, "form_form", typed)
      refute_push_event(view, "b:alert", %{}, 0)
      save(view)

      assert options(c.form) == %{
               option_values: ["app", "print", "site"],
               option_labels: %{"app" => "App, offline", "print" => "PRINT", "site" => "Site, offline"}
             }
    end

    test "stays out of a label a colleague has changed since", c do
      user = Brando.Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      colleague = log_in_user(Phoenix.ConnTest.build_conn(), user)

      for save? <- [false, true] do
        {:ok, _} =
          with_options(
            c.form,
            [%{"value" => "web", "label" => "Website"}, %{"value" => "app", "label" => "App"}],
            c.current_user
          )

        {a, html} = open(c.conn, c.form.id)
        kill_live(a)
        {b, _html} = open(colleague, c.form.id)
        path = ["form", "fields", "0", "option_rows", "0", "label"]

        params =
          b |> render() |> form_params("#form_form_form") |> put_in(path, "By a colleague") |> Map.put("_target", path)

        b |> element("#form_form_form") |> render_change(params)
        if save?, do: save(b)

        {a, _html} = open(c.conn, c.form.id)

        typed =
          for {index, label} <- [{0, "Website"}, {1, "App"}],
              do: typed_in_option(html, index, "label", "#{label}, offline", was: label)

        page_returns(a, html, "form_form", typed)

        shown = fn view ->
          view |> render() |> form_params("#form_form_form") |> get_in(["form", "fields", "0", "option_rows"])
        end

        assert %{"0" => %{"label" => "By a colleague"}, "1" => %{"label" => "App, offline"}} = shown.(a)
        assert has_element?(a, "[data-testid=typed-over]")
        a |> element("[data-testid=typed-over] button[data-action=use]") |> render_click()
        settle(a)
        assert %{"0" => %{"label" => "Website, offline"}, "1" => %{"label" => "App, offline"}} = shown.(a)
        # A save has closed the other
        for view <- if(save?, do: [a], else: [a, b]), do: kill_live(view)
      end
    end

    test "goes over what the page had sent of a label, and not over a colleague's", c do
      user = Brando.Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      page = Ecto.UUID.generate()
      path = &["form", "fields", "0", "option_rows", &1, "label"]
      {a, html} = open(c.conn, c.form.id)
      {b, _html} = open(log_in_user(Phoenix.ConnTest.build_conn(), user), c.form.id)

      type = fn view, index, label, extra ->
        params = view |> render() |> form_params("#form_form_form") |> put_in(path.(index), label)
        view |> element("#form_form_form") |> render_change(Map.merge(params, extra) |> Map.put("_target", path.(index)))
      end

      for {index, n} <- [{"0", 1}, {"1", 2}], do: type.(a, index, "Ann's", %{"__entry_operation" => "#{page}:#{n}"})
      settle(a)
      kill_live(a)
      settle(b)
      type.(b, "1", "By a colleague", %{})
      save(b)
      {a, _html} = open(c.conn, c.form.id)

      typed =
        for {index, was} <- [{0, "Website"}, {1, "App"}] do
          sent = [{"#{page}:#{index + 1}", "Ann's"}]
          typed_in_option(html, index, "label", "Ann's text", was: was, pushed: sent, stamp: "#{page}:#{index + 3}")
        end

      page_returns(a, html, "form_form", typed)
      settle(a)
      shown = a |> render() |> form_params("#form_form_form") |> get_in(["form", "fields", "0", "option_rows"])
      assert %{"0" => %{"label" => "Ann's text"}, "1" => %{"label" => "By a colleague"}} = shown
      assert has_element?(a, "[data-testid=typed-over]")
    end

    test "is in the option it was in as its value is typed letter by letter", c do
      {view, _html} = open(c.conn, c.form.id)

      names = fn ->
        view |> render() |> Floki.parse_document!() |> Floki.attribute("[data-option]", "data-option-name")
      end

      assert names.() == ["web", "app"]

      for value <- ["s", "si", "app-2"] do
        path = ["form", "fields", "0", "option_rows", "0", "value"]
        params = view |> render() |> form_params("#form_form_form") |> put_in(path, value) |> Map.put("_target", path)
        view |> element("#form_form_form") |> render_change(params)
        assert view |> render() |> form_params("#form_form_form") |> get_in(path) == value
        assert names.() == ["web", "app"]
      end
    end

    # As a page from before the options told which they were
    test "stays with the page when it doesn't say which option it is in", c do
      {view, _html} = open(c.conn, c.form.id)

      typed =
        for {name, value} <- [{"value", "site"}, {"label", "Site, offline"}],
            do: Map.put(typed_in_option(c.html, 0, name, value), "rows", nil)

      page_returns(view, c.html, "form_form", typed)
      assert_push_event(view, "b:recovery", %{forget: [], hold: ^typed})
      shown = view |> render() |> form_params("#form_form_form") |> get_in(["form", "fields", "0", "option_rows", "0"])
      assert shown == %{"value" => "web", "label" => "Website"}
    end

    test "is offered when its option is gone", c do
      {:ok, _} = with_options(c.form, [%{"value" => "app", "label" => "App"}], c.current_user)
      {view, _html} = open(c.conn, c.form.id)

      typed =
        for {name, value} <- [{"value", "site"}, {"label", "Site, offline"}], do: typed_in_option(c.html, 0, name, value)

      page_returns(view, c.html, "form_form", typed)
      keys = Enum.map(typed, & &1["key"])
      assert_push_event(view, "b:recovery", %{forget: ^keys, hold: []})
      shown = view |> render() |> form_params("#form_form_form") |> get_in(["form", "fields", "0", "option_rows"])
      assert shown == %{"0" => %{"value" => "app", "label" => "App"}}

      view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      assert view |> element("[data-testid=draft-panel]") |> render() =~ "Site, offline"
      view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      settle(view)
      save(view)

      assert options(c.form) == %{
               option_values: ["app", "site"],
               option_labels: %{"app" => "App", "site" => "Site, offline"}
             }
    end

    test "is taken once, when the page is back again before it has heard so", c do
      typed = [typed_in_option(c.html, 0, "label", "Site, offline"), typed_in_option(c.html, 0, "value", "site")]

      Enum.reduce(1..2, c.html, fn _, page ->
        {view, _html} = open(c.conn, c.form.id)
        page_returns(view, page, "form_form", typed)
        assert_push_event(view, "b:recovery", %{stored: _})
        refute has_element?(view, "[data-testid=draft-notice]")
        page = render(view)
        shown = page |> form_params("#form_form_form") |> get_in(["form", "fields", "0", "option_rows"])

        assert shown == %{
                 "0" => %{"value" => "site", "label" => "Site, offline"},
                 "1" => %{"value" => "app", "label" => "App"}
               }

        kill_live(view)
        page
      end)
    end

    # Two options can't have one value
    test "is offered beside the options when the value it was given is another one's", c do
      typed =
        for {name, value} <- [{"label", "Web app, offline"}, {"value", " app"}],
            do: typed_in_option(c.html, 0, name, value)

      for colleagues <- [~w(web app), ~w(app)] do
        rows = for value <- colleagues, do: %{"value" => value, "label" => String.upcase(value)}
        {:ok, _} = with_options(c.form, rows, c.current_user)
        before = options(c.form)
        view = back_without_a_place(c, typed, "Web app, offline")
        save(view)
        assert options(c.form) == before
      end
    end

    test "is offered with its label when its value was cleared", c do
      before = options(c.form)

      typed =
        for {name, value} <- [{"value", ""}, {"label", "Site, offline"}], do: typed_in_option(c.html, 0, name, value)

      view = back_without_a_place(c, typed, "Site, offline")
      save(view)
      assert options(c.form) == before
    end

    test "is offered when all it has is the value of another one", c do
      before = options(c.form)
      view = back_without_a_place(c, [typed_in_option(c.html, 0, "value", "app")], "Typed in rows that are gone")
      save(view)
      assert options(c.form) == before
    end

    test "is offered as an option taken out when it was cleared", c do
      typed = for name <- ["value", "label"], do: typed_in_option(c.html, 0, name, "")
      view = back_and_offered(c, typed, "app")
      refute has_element?(view, "[data-testid=draft-stays]")
      view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      settle(view)
      save(view)
      assert options(c.form) == %{option_values: ["app"], option_labels: %{"app" => "App"}}
    end

    # The page lets go of what is on offer, and the options are as they were
    # until its editor restores it
    defp back_and_offered(c, typed, offered) do
      {view, _html} = open(c.conn, c.form.id)

      shown = fn ->
        view |> render() |> form_params("#form_form_form") |> get_in(["form", "fields", "0", "option_rows"])
      end

      before = shown.()
      page_returns(view, c.html, "form_form", typed)
      keys = typed |> Enum.map(& &1["key"]) |> Enum.sort()
      assert_push_event(view, "b:recovery", %{forget: [_ | _] = forgotten, hold: []})
      assert Enum.sort(forgotten) == keys
      assert shown.() == before

      view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      assert view |> element("[data-testid=draft-panel]") |> render() =~ offered
      view
    end

    # It can be read and copied, and no button says that it brings it back
    defp back_without_a_place(c, typed, offered) do
      view = back_and_offered(c, typed, offered)
      assert has_element?(view, "[data-testid=draft-panel] [data-testid=draft-stays]")
      refute has_element?(view, "[data-testid=draft-panel] button[phx-click=draft_restore]")
      view
    end
  end

  # The options are inputs of the row's changeset, which makes two columns of
  # them. An emptied list is what a field without options starts with.
  test "a field whose only option is blanked has none", %{conn: conn, form: form, current_user: user} do
    options = %{"option_rows_present" => "1", "option_rows" => %{"0" => %{"value" => "web", "label" => "Website"}}}
    select = Map.merge(%{"key" => "service", "type" => "select", "label" => "Service"}, options)
    fields = Enum.map(form.fields, &%{"id" => &1.id}) ++ [select]
    {:ok, _} = Forms.update_form(form.id, %{"fields" => fields}, user)
    service = fn -> Enum.find(load(form.id).fields, &(&1.key == "service")) end
    assert service.().option_values == ["web"]

    {view, html} = open(conn, form.id)
    path = ["form", "fields", "3", "option_rows", "0"]
    params = form_params(html, "#form_form_form")
    assert get_in(params, path) == %{"value" => "web", "label" => "Website"}

    for {name, value} <- [{"label", "Site"}, {"value", ""}] do
      params = view |> render() |> form_params("#form_form_form") |> put_in(path ++ [name], value)
      view |> element("#form_form_form") |> render_change(Map.put(params, "_target", path ++ [name]))
    end

    refute get_in(form_params(render(view), "#form_form_form"), path)

    # Its page alone gives that back to a form whose session is gone
    captured = view |> render() |> recovery_params("#form_form_form")
    kill_live(view)
    {view, html} = open(conn, form.id)
    assert get_in(form_params(html, "#form_form_form"), path)
    view |> with_target(cid_of(view, "#form_form-el")) |> render_hook("recover_form", captured)
    refute get_in(form_params(render(view), "#form_form_form"), path)

    save(view)
    assert %{option_values: [], option_labels: labels} = service.()
    assert labels == %{}
  end

  # The click was made on what the browser showed
  test "two editors who mark a field as required at once agree", %{conn: conn, form: form} do
    {view, _html} = open(conn, form.id)
    name = Enum.find(form.fields, &(&1.key == "name"))
    button = ".var-chip[data-key='#{name.uid}'] .form-field-required-toggle"
    other = Brando.Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {colleague, _html} = open(log_in_user(Phoenix.ConnTest.build_conn(), other), form.id)

    [push] = view |> element(button) |> render() |> Floki.parse_fragment!() |> Floki.attribute("phx-click")
    ["push", push] = push |> Jason.decode!() |> hd()
    colleague |> element(button) |> render_click()
    Brando.EditSessionEditors.await(fn -> has_element?(view, button <> ".on") end)
    queue_events(view, & &1.(push["target"], "click", push["event"], push["value"]))
    assert has_element?(view, button <> ".on")

    save(view)
    assert Enum.find(load(form.id).fields, &(&1.key == "name")).required
  end

  test "widths that do not fit the row are refused", %{conn: conn, form: form} do
    {view, _html} = open(conn, form.id)
    name = Enum.find(form.fields, &(&1.key == "name"))

    view
    |> element(".var-chip[data-key='#{name.uid}'] .var-width-group button", "1/1")
    |> render_click()

    assert rows(render(view)) == [["name", "email"], ["message"]]
  end

  test "a synchronized translation gets a read-only canvas", %{conn: conn, form: form, current_user: user} do
    {:ok, target} = Translations.create_target(Form, form.id, :no, user)
    {_view, html} = open(conn, target.id)

    assert html =~ ~s(data-locked="true")
    refute html =~ "Add field"
    refute html =~ ~s(phx-hook="Brando.VarLayout")
    assert html =~ "Set by the source form"
    assert rows(html) == [["name", "email"], ["message"]]
  end

  test "a translation saves its own wording", %{conn: conn, form: form, current_user: user} do
    {:ok, source} =
      Forms.update_form(
        form.id,
        %{
          "fields" => [
            %{"id" => Enum.at(form.fields, 0).id},
            %{"id" => Enum.at(form.fields, 1).id},
            %{"id" => Enum.at(form.fields, 2).id},
            %{
              "key" => "service",
              "type" => "select",
              "label" => "Service",
              "option_rows_present" => "1",
              "option_rows" => %{"0" => %{"value" => "web", "label" => "Website"}}
            }
          ]
        },
        user
      )

    {:ok, target} = Translations.create_target(Form, source.id, :no, user)
    {view, html} = open(conn, target.id)

    params = form_params(html, "#form_form_form")
    [{index, _}] = Enum.filter(params["form"]["fields"], fn {_, field} -> field["key"] == "service" end)

    params =
      params
      |> put_in(["form", "fields", index, "label"], "Tjeneste")
      |> put_in(["form", "fields", index, "option_rows", "0", "label"], "Nettside")

    view |> element("#form_form_form") |> render_change(params)
    view |> form("#form_form_form") |> render_submit()
    assert_redirect(view)

    service = target.id |> load() |> Map.fetch!(:fields) |> Enum.find(&(&1.key == "service"))
    assert service.label == "Tjeneste"
    assert service.option_labels == %{"web" => "Nettside"}
  end

  test "who is emailed, the page after sending and the retention are saved with the form", %{
    conn: conn,
    form: form
  } do
    {view, html} = open(conn, form.id)
    assert html =~ ~s(id="form-usage-title")

    params =
      html
      |> form_params("#form_form_form")
      |> put_in(["form", "recipients"], %{
        "0" => %{"name" => "Post", "email" => "post@example.com", "bcc" => "false"},
        "1" => %{"name" => "", "email" => "archive@example.com", "bcc" => "true"}
      })
      |> put_in(["form", "subject"], "From {{ name }}")
      |> put_in(["form", "confirmation"], "true")
      |> put_in(["form", "redirect_url"], "/thank-you")
      |> put_in(["form", "retention_days"], "90")

    view |> element("#form_form_form") |> render_change(params)
    save(view)

    {:ok, saved} = Forms.get_form(%{matches: %{id: form.id}})
    assert Enum.map(saved.recipients, &{&1.email, &1.bcc}) == [{"post@example.com", false}, {"archive@example.com", true}]
    assert Enum.all?(saved.recipients, & &1.uid)
    assert saved.subject == "From {{ name }}"
    assert saved.confirmation
    assert saved.redirect_url == "/thank-you"
    assert saved.retention_days == 90
  end

  # A browser posts the whole form on every change; each `validate/1` does the same.
  defp validate(view) do
    html = render(view)
    view |> element("#form_form_form") |> render_change(form_params(html, "#form_form_form"))
  end

  test "layout and required survive validates, including a toggle put back", %{conn: conn, form: form} do
    {view, _html} = open(conn, form.id)
    [name, email, message] = Enum.map(form.fields, & &1.uid)

    view
    |> element(".form-fields-designer [phx-hook='Brando.VarLayout']")
    |> render_hook("reposition_vars", %{"rows" => [[name], [email, message]]})

    toggle = element(view, ".var-chip[data-key='#{name}'] .form-field-required-toggle")
    render_click(toggle)
    validate(view)
    validate(view)
    render_click(toggle)
    validate(view)
    validate(view)
    save(view)

    fields = form.id |> load() |> Map.fetch!(:fields)
    assert Enum.map(fields, &{&1.key, &1.new_row}) == [{"name", true}, {"email", true}, {"message", false}]
    refute Enum.find(fields, &(&1.key == "name")).required
  end

  test "a translation that changes what the source controls is refused, not crashed", %{
    conn: conn,
    form: form,
    current_user: user
  } do
    {:ok, target} = Translations.create_target(Form, form.id, :no, user)
    {view, html} = open(conn, target.id)

    params = form_params(html, "#form_form_form")
    [{index, _}] = Enum.filter(params["form"]["fields"], fn {_, field} -> field["key"] == "name" end)
    params = put_in(params, ["form", "fields", index, "required"], "true")

    view |> element("#form_form_form") |> render_change(params)
    view |> form("#form_form_form") |> render_submit()

    # Still on the form, and nothing was written
    assert render(view) =~ "form-fields-designer"
    refute target.id |> load() |> Map.fetch!(:fields) |> Enum.find(&(&1.key == "name")) |> Map.fetch!(:required)
  end

  # A saved field the editor removes stays in the changeset, marked for
  # removal; the next add wrote it back and took the LiveView down.
  test "a field can be added after a saved one is removed", %{conn: conn, form: form} do
    {view, _html} = open(conn, form.id)
    message = Enum.find(form.fields, &(&1.key == "message"))
    index = Enum.find_index(form.fields, &(&1.uid == message.uid))

    view |> element("#form_form_form") |> render_change(%{"form" => %{"drop_fields_ids" => ["#{index}"]}})
    assert rows(settle(view)) == [["name", "email"]]

    view |> element(".form-fields-quick-add button", "Dropdown") |> render_click()
    assert rows(settle(view)) == [["name", "email"], ["select"]]

    save(view)
    assert form.id |> load() |> Map.fetch!(:fields) |> Enum.map(& &1.key) == ["name", "email", "select"]
  end

  # Both clicks of a double click on an option's × reach the server before
  # it has re-rendered the list. By position, the second removed the option
  # that moved into the first one's place.
  test "a double click on an option's × removes that option only", %{conn: conn, form: form} do
    {view, _html} = open(conn, form.id)
    view |> element(".form-fields-quick-add button", "Dropdown") |> render_click()
    await_selector(view, ".modal.visible .form-field-options")

    view
    |> element(".modal.visible .form-field-option-remove[aria-label='Remove option option_1']")
    |> then(&queue_clicks(view, &1))

    refute has_element?(view, ".modal.visible .form-field-option-remove[aria-label='Remove option option_1']")
    assert has_element?(view, ".modal.visible .form-field-option-remove[aria-label='Remove option option_2']")
  end
end
