defmodule E2eProjectWeb.LockedInputsTest do
  # A top-level input declared `readonly: true` or `disabled: true` renders
  # locked, for every input type: text inputs `readonly`, every other control
  # in an inert field base, its label reading out the value. The fixture is
  # E2eProject.Projects.InlineRow's `:locked` form. This was a browser test in
  # e2e/playwright/tests/projects/locked-inputs.spec.js, which keeps locked
  # rich text; that the browser takes no edit in a `readonly` input or an
  # `inert` field is the browser's own. Not async: the form's LiveView shares
  # the test's sandbox.
  use E2eProjectWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  @text ~w(title notes email phone amount label description)
  @inert [
    status: nil,
    key: "{{ entry.title }}",
    starts_on: "2026-11-14",
    starts_at: "2026-11-14",
    color: "#254e3f",
    kind: nil,
    size: nil,
    featured: nil,
    confirmed: nil,
    aliases: "Premiere",
    tags: nil,
    cover: nil,
    attachment: nil,
    clip: nil
  ]

  setup %{conn: conn} do
    user = insert_user(role: :superuser)

    row =
      insert_entry(
        E2eProject.Projects.InlineRow,
        %{
          title: "Opening night",
          status: :published,
          key: "<p>{{ entry.title }}</p>",
          notes: "Doors at seven.",
          email: "hello@example.com",
          phone: "+47 22 00 00 00",
          amount: 120,
          starts_on: ~D[2026-11-14],
          starts_at: ~U[2026-11-14 19:00:00Z],
          color: "#254e3f",
          kind: "talk",
          size: "m",
          featured: true,
          confirmed: true,
          aliases: ["Premiere"],
          tags: ["red"],
          label: %{"en" => "Opening", "no" => "Åpning"},
          description: %{"en" => "The first night.", "no" => "Første kveld."}
        },
        user: user
      )

    {conn, _user} = log_in_as(conn, role: :superuser)
    path = "/admin/projects/inline_rows/update/#{row.id}"
    {view, _html} = open_form(conn, row, path: path, form_id: "inline_row_form")
    %{view: view}
  end

  defp field(name), do: "#inline_row_#{name}-field-wrapper[data-locked]"

  test "a locked text input is read-only and stays readable", %{view: view} do
    for name <- @text do
      assert has_element?(view, "#{field(name)} :is(input, textarea).text[readonly]"), name
      refute has_element?(view, "#{field(name)} > .field-base[inert]"), name
      assert has_element?(view, "#{field(name)} > .label-wrapper .field-lock"), name
    end

    # A translated input's other languages too
    assert has_element?(view, ~s(#{field("label")} input[lang="no"][readonly][value="Åpning"]))
  end

  test "every other locked input is inert, and its label reads out its value", %{view: view} do
    for {name, value} <- @inert do
      assert has_element?(view, "#{field(name)} > .field-base[inert]"), "#{name} is inert"

      assert has_element?(view, "#{field(name)} > .label-wrapper .field-lock"),
             "#{name} shows the lock"

      assert has_element?(view, "#{field(name)} > .label-wrapper .control-label > .field-value"),
             "#{name} reads out"

      if value do
        assert has_element?(
                 view,
                 "#{field(name)} > .label-wrapper .control-label > .field-value",
                 value
               ),
               "#{name} reads out #{value}"
      end
    end
  end
end
