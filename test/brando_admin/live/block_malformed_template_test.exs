defmodule BrandoAdmin.BlockMalformedTemplateTest do
  # A module whose Liquid the editor's preview cannot parse shows an alert in
  # place of the preview, and still renders the block's ref controls: an
  # unsaved ref value stays through the next change. The browser's HTML
  # parser and the layout are block-liquid-nesting.spec.js's.
  use Brando.LiveCase, async: true

  alias Brando.EditSessionEditors
  alias Brando.ProposalFixtures, as: Fixtures

  @caption ["entry_block", "block", "vars", "0", "value"]

  test "a malformed template keeps unsaved ref controls editable", %{conn: conn, current_user: user} do
    module =
      Fixtures.module!(user, "Incomplete region", "<article>{% ref refs.heading %}{% if true %}<div>unfinished",
        refs: [Fixtures.ref("heading", %{type: "header", data: %{text: "Original heading", level: 2}})],
        vars: [%{type: "string", key: "caption", label: "Caption", value: "Original caption"}]
      )

    page = Factory.insert(:page, creator: user, title: "Incomplete Liquid region")
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-testid=all-modules]")
    view |> element("[data-testid=all-modules]") |> render_click()
    view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{module.id}"])) |> render_click()
    [form_id] = view |> render() |> Floki.parse_document!() |> Floki.attribute("form[id^=entry_block_form-]", "id")
    uid = String.replace_prefix(form_id, "entry_block_form-", "")

    preview = "#block-#{uid} .block-liquex-preview"
    assert has_element?(view, "#{preview} > .alert[role=alert]")
    refute has_element?(view, "#{preview} article")
    assert has_element?(view, "#{preview} .header-block textarea")
    assert EditSessionEditors.shown_text(view, uid) == "Original heading"

    EditSessionEditors.type(view, uid, "Keep this unsaved heading")
    EditSessionEditors.set(view, uid, @caption, "Trigger another patch")

    assert EditSessionEditors.shown_text(view, uid) == "Keep this unsaved heading"
    assert has_element?(view, "#{preview} > .alert[role=alert]")
    assert has_element?(view, "#{preview} .header-block textarea")
  end
end
