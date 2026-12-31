defmodule BrandoAdmin.Components.Form.Input.CreateEntryTest do
  # The Create dialog of a select and a multi-select with
  # `form: {Module, :form_name}` (#4179). The category form's select and
  # multi-select create categories with the same form, so the dialog holds
  # one more of each.
  # Grouped, one at a time: a test user with a role takes the authorization
  # lock (Brando.Authorization.Groups.lock!/0).
  use ExUnit.Case, async: true, group: :shared_locks
  use Brando.ConnCase
  use Brando.Test

  import Phoenix.LiveViewTest

  alias Brando.Authorization.Catalog
  alias Brando.Authorization.Membership
  alias Brando.Repo
  alias Brando.SelectCreateTest.Card
  alias Brando.SelectCreateTest.Category
  alias Brando.SelectCreateTest.Stub
  alias BrandoAdmin.Components.Form.Input.MultiSelect
  alias BrandoAdmin.Components.Form.Input.Select

  defmodule Host do
    use Phoenix.LiveView, layout: false

    def mount(_, session, socket) do
      user = Brando.Repo.get!(Brando.Users.User, session["user_id"])
      parent = struct(Brando.SelectCreateTest.Category, session["parent"])
      form = Phoenix.Component.to_form(Ecto.Changeset.change(parent), as: "category")

      {:ok,
       Phoenix.Component.assign(socket,
         form: form,
         input: session["input"],
         opts: Keyword.update(session["opts"], :options, nil, &Function.capture(Brando.SelectCreateTest.Category, &1, 2)),
         current_user: user,
         test: session["test"],
         renders: 0
       )}
    end

    def handle_info({:toast, message}, socket) do
      send(socket.assigns.test, {:toast, message})
      {:noreply, socket}
    end

    # A parent update: the inputs' `update/2` runs again with the same form
    def handle_info(:rerender, socket), do: {:noreply, Phoenix.Component.update(socket, :renders, &(&1 + 1))}

    def render(%{input: :select} = assigns) do
      ~H"""
      <.live_component
        module={Select}
        id="parent"
        field={@form[:parent_id]}
        label={"Parent #{@renders}"}
        opts={@opts}
        current_user={@current_user}
      />
      """
    end

    def render(%{input: :multi_select} = assigns) do
      ~H"""
      <.live_component
        module={MultiSelect}
        id="tags"
        field={@form[:tags]}
        label={"Tags #{@renders}"}
        opts={@opts}
        current_user={@current_user}
      />
      """
    end
  end

  @inputs %{
    select: %{
      form: "#create-parent-modal-form",
      key: "category_parent_id_new",
      create: "#select-parent-modal .header-button"
    },
    multi_select: %{
      form: "#create-tags-modal-form",
      key: "category_tags_new",
      create: "#select-tags-modal .header-button"
    }
  }

  defp mount_host(conn, input, user, opts \\ [], parent \\ %{}) do
    # A session holds no functions: the options provider goes by name
    opts = Keyword.merge([options: :all_options, form: {Category, :default}], opts)
    session = %{"input" => input, "opts" => opts, "user_id" => user.id, "test" => self(), "parent" => parent}
    {:ok, view, _html} = live_isolated(conn, Host, session: session)
    view
  end

  defp open_create(view, input) do
    view |> element(".multiselect > .button-edit") |> render_click()
    view |> element(@inputs[input].create) |> render_click()
  end

  # The dialog is in a portal, which `element/3` does not look into: its
  # events go to the input, the host's first component, and its markup is
  # read from the whole render.
  defp change(view, input, params),
    do: view |> with_target(1) |> render_change("validate_new_entry", %{@inputs[input].key => params})

  defp submit(view, input, params),
    do: view |> with_target(1) |> render_submit("save_new_entry", %{@inputs[input].key => params})

  defp cancel(view), do: view |> with_target(1) |> render_click("hide_form")

  defp dialog_form(view, input), do: view |> render() |> Floki.parse_fragment!() |> Floki.find(@inputs[input].form)

  defp dialog_html(view, input), do: view |> dialog_form(input) |> Floki.raw_html()

  defp dialog_open?(view, input), do: dialog_form(view, input) != []

  defp categories, do: Repo.all(from(c in Category, order_by: c.id))

  defp input_value(view, name) do
    view |> render() |> Floki.parse_fragment!() |> Floki.attribute(~s(input[name="#{name}"]), "value")
  end

  defp create_permissions do
    for action <- [:read, :create], do: Catalog.get(action, Category).key
  end

  setup do
    %{user: insert_user(role: :superuser)}
  end

  describe "a select with form:" do
    test "creates the entry, lists it among the options and selects it", %{conn: conn, user: user} do
      existing = Repo.insert!(%Category{title: "Existing"})
      view = mount_host(conn, :select, user, [], %{parent_id: existing.id})
      open_create(view, :select)

      # The validate that crashed with `changeset_fun:`
      change(view, :select, %{"title" => "Fresh"})
      submit(view, :select, %{"title" => "Fresh"})

      assert [_, %Category{id: id, title: "Fresh"}] = categories()
      assert_receive {:toast, _}

      # The field holds it, as a click on its option would: the hidden value,
      # and the option the browser dispatches `b:select-option` from
      assert input_value(view, "category[parent_id]") == [to_string(id)]
      assert has_element?(view, ~s(#category_parent_id-created-option[value="#{id}"][data-js-select]))
      assert_push_event(view, "js-exec", %{to: "#category_parent_id-created-option", attr: "data-js-select"})
      assert_push_event(view, "js-exec", %{to: "#create-parent-modal", attr: "data-modal-close"})
      assert view |> element(".select-label") |> render() =~ "Fresh"

      refute dialog_open?(view, :select)
      view |> element(".multiselect > .button-edit") |> render_click()
      assert has_element?(view, ~s(#category_parent_id-options .options-option[value="#{id}"]))
    end

    # As when the connection was lost: the dialog is on the page, and the picker isn't open
    test "names the entry it makes while the picker is closed", %{conn: conn, user: user} do
      view = mount_host(conn, :select, user)
      view |> with_target(1) |> render_click("show_form")
      submit(view, :select, %{"title" => "Late"})

      assert [%Category{id: id, title: "Late"}] = categories()
      assert has_element?(view, ".select-label", "Late")
      assert has_element?(view, ~s(#category_parent_id-created-option[value="#{id}"][data-select-label="Late"]))
    end

    test "a failed create shows the errors and leaves the selection", %{conn: conn, user: user} do
      existing = Repo.insert!(%Category{title: "Existing"})
      view = mount_host(conn, :select, user, [], %{parent_id: existing.id})
      open_create(view, :select)

      submit(view, :select, %{"title" => ""})
      html = dialog_html(view, :select)

      assert [%Category{title: "Existing"}] = categories()
      assert dialog_open?(view, :select)
      assert html =~ ~r/can.{1,6}t be blank/
      assert input_value(view, "category[parent_id]") == [to_string(existing.id)]
      refute has_element?(view, "#category_parent_id-created-option")
    end

    test "an entry its options do not hold is created and not selected", %{conn: conn, user: user} do
      existing = Repo.insert!(%Category{title: "Listed first"})

      for options <- [:listed_options, :slug_options] do
        view = mount_host(conn, :select, user, [options: options], %{parent_id: existing.id})
        open_create(view, :select)
        submit(view, :select, %{"title" => "Elsewhere"})

        assert Repo.get_by(Category, title: "Elsewhere")
        assert_receive {:toast, _}
        assert input_value(view, "category[parent_id]") == [to_string(existing.id)]
        refute has_element?(view, "#category_parent_id-created-option")
        refute dialog_open?(view, :select)
        Repo.delete_all(from(c in Category, where: c.title == "Elsewhere"))
      end

      # The filtering provider holds one whose title starts with "Listed"
      view = mount_host(conn, :select, user, [options: :listed_options], %{parent_id: existing.id})
      open_create(view, :select)
      submit(view, :select, %{"title" => "Listed second"})

      %Category{id: id} = Repo.get_by!(Category, title: "Listed second")
      assert input_value(view, "category[parent_id]") == [to_string(id)]
    end

    test "an inline select offers Create at the top of its open list", %{conn: conn, user: user} do
      view = mount_host(conn, :select, user, inline: true)

      refute has_element?(view, ".inline-options-create")
      view |> element(".multiselect > .button-edit") |> render_click()
      view |> element(".inline-options > .inline-options-create") |> render_click()
      submit(view, :select, %{"title" => "Inline"})

      %Category{id: id} = Repo.get_by!(Category, title: "Inline")
      assert input_value(view, "category[parent_id]") == [to_string(id)]
      refute has_element?(view, ".inline-options")
    end
  end

  describe "a multi-select with form:" do
    test "an entry its options do not hold is created and not selected", %{conn: conn, user: user} do
      view = mount_host(conn, :multi_select, user, options: :listed_options)
      open_create(view, :multi_select)
      submit(view, :multi_select, %{"title" => "Elsewhere"})

      %Category{id: id} = Repo.get_by!(Category, title: "Elsewhere")
      assert_receive {:toast, message}

      assert message ==
               Gettext.gettext(
                 Brando.Gettext,
                 "%{singular} created. It is not among this field's options, so the field keeps its selection.",
                 singular: "Category"
               )

      refute to_string(id) in input_value(view, "category[tags][]")
      refute dialog_open?(view, :multi_select)

      # The filtering provider holds one whose title starts with "Listed"
      open_create(view, :multi_select)
      submit(view, :multi_select, %{"title" => "Listed"})

      %Category{id: id} = Repo.get_by!(Category, title: "Listed")
      assert to_string(id) in input_value(view, "category[tags][]")
    end
  end

  describe "a form that does more than the default form" do
    # The card's `:quick` form: rich-text `body`, a locked `code` in its
    # rows, a required slug that is locked and derived from the title. The
    # dialog saves as the regular form saves a new entry from it.

    test "checks its rich text, which the default form does not", %{conn: conn, user: user} do
      view = mount_host(conn, :select, user, form: {Card, :quick})
      open_create(view, :select)
      submit(view, :select, %{"title" => "Card", "body" => ~s{<p onclick="alert(1)">text</p>}})

      assert Repo.all(Card) == []
      assert dialog_open?(view, :select)
      assert [_ | _] = view |> dialog_form(:select) |> Floki.find("[id$='_body-error'] .field-error")
    end

    test "a locked field in a row keeps its value", %{conn: conn, user: user} do
      view = mount_host(conn, :select, user, form: {Card, :quick})
      open_create(view, :select)
      rows = %{"0" => %{"label" => "First", "code" => "replaced"}}
      submit(view, :select, %{"title" => "Card", "rows" => rows})

      assert [%Card{rows: [%{label: "First", code: "standard"}]}] = Repo.all(Card)
    end

    test "a required, locked slug is derived from its source", %{conn: conn, user: user} do
      view = mount_host(conn, :select, user, form: {Card, :quick})
      open_create(view, :select)
      submit(view, :select, %{"title" => "Fresh Card", "slug" => "typed"})

      assert [%Card{slug: "fresh-card"}] = Repo.all(Card)
    end
  end

  # What the select and the multi-select share
  for input <- [:select, :multi_select] do
    describe "#{input} with form:" do
      @describetag input: input

      test "saves the values in the form, never validated", %{conn: conn, user: user, input: input} do
        view = mount_host(conn, input, user)
        open_create(view, input)
        submit(view, input, %{"title" => "Unvalidated"})

        assert [%Category{title: "Unvalidated"}] = categories()
      end

      test "the named form's default params apply", %{conn: conn, user: user, input: input} do
        view = mount_host(conn, input, user)
        open_create(view, input)
        change(view, input, %{"title" => "Defaults"})
        submit(view, input, %{"title" => "Defaults"})

        assert [%Category{kind: "special", note: "Standard"}] = categories()
      end

      test "a field the form locks keeps its value", %{conn: conn, input: input} do
        editor = insert_user(role: :editor)
        view = mount_host(conn, input, editor)
        open_create(view, input)
        submit(view, input, %{"title" => "Locked", "note" => "Replaced"})

        assert [%Category{note: "Standard"}] = categories()
      end

      test "a parent update leaves an open form as it is", %{conn: conn, user: user, input: input} do
        view = mount_host(conn, input, user)
        open_create(view, input)
        change(view, input, %{"title" => "", "note" => "Typed"})

        send(view.pid, :rerender)
        html = dialog_html(view, input)

        assert html =~ "Typed"
        assert html =~ ~r/can.{1,6}t be blank/
      end

      test "opening it again starts empty", %{conn: conn, user: user, input: input} do
        view = mount_host(conn, input, user)
        open_create(view, input)
        change(view, input, %{"title" => "", "note" => "Typed"})

        # After Cancel
        cancel(view)
        refute dialog_open?(view, input)
        view |> element(@inputs[input].create) |> render_click()
        html = dialog_html(view, input)
        refute html =~ "Typed"
        refute html =~ ~r/can.{1,6}t be blank/

        # After a create
        submit(view, input, %{"title" => "Made", "note" => "Typed"})
        open_create(view, input)
        html = dialog_html(view, input)
        refute html =~ "Typed"
        refute html =~ "Made"
      end

      test "renders the target form only while open, one level deep", %{conn: conn, user: user, input: input} do
        view = mount_host(conn, input, user)
        refute dialog_open?(view, input)

        open_create(view, input)
        forms = view |> render() |> Floki.parse_fragment!() |> Floki.find("form[id^='create-'][id$='-modal-form']")
        assert [{"form", _, _}] = forms
        assert dialog_open?(view, input)
      end

      test "another error from the context keeps the editor", %{conn: conn, user: user, input: input} do
        view = mount_host(conn, input, user, form: {Stub, :default})
        open_create(view, input)

        assert ExUnit.CaptureLog.capture_log(fn -> submit(view, input, %{"title" => "Unavailable"}) end) =~
                 ":unavailable"

        assert_receive {:toast, message}

        assert message ==
                 Gettext.gettext(Brando.Gettext, "%{singular} could not be created. Nothing was saved.", singular: "Stub")

        assert dialog_open?(view, input)
      end

      test "a refusal in legacy mode keeps the editor", %{conn: conn, input: input} do
        editor = insert_user(role: :editor)
        view = mount_host(conn, input, editor)
        open_create(view, input)
        Repo.update!(Ecto.Changeset.change(editor, role: :user))

        submit(view, input, %{"title" => "Refused"})

        assert categories() == []
        assert_receive {:toast, message}
        assert message == Gettext.gettext(Brando.Gettext, "You do not have permission for this action.")
        assert dialog_open?(view, input)
      end
    end

    describe "#{input} with form: in groups mode" do
      @describetag input: input

      setup do
        put_test_env(:authorization_mode, :groups)
        put_test_env(:tenancy_mode, :none)
        :ok
      end

      test "a refusal keeps the editor", %{conn: conn, input: input} do
        user = insert_user(permissions: ["brando.admin.access" | create_permissions()])
        view = mount_host(conn, input, user)
        open_create(view, input)
        Repo.delete_all(from(m in Membership, where: m.user_id == ^user.id))

        submit(view, input, %{"title" => "Refused"})

        assert categories() == []
        assert_receive {:toast, message}
        assert message == Gettext.gettext(Brando.Gettext, "You do not have permission for this action.")
        assert dialog_open?(view, input)
      end

      test "a user who may create creates", %{conn: conn, input: input} do
        user = insert_user(permissions: ["brando.admin.access" | create_permissions()])
        view = mount_host(conn, input, user)
        open_create(view, input)
        submit(view, input, %{"title" => "Granted"})

        assert [%Category{title: "Granted"}] = categories()
      end
    end
  end
end
