defmodule BrandoAdmin.FormEntryOpenTest do
  # Opening an entry (`Form.open_entry/1`). It is read before the form's first
  # render, which has its fields and its first blocks, whatever its length. The other
  # blocks follow: blocks_in_turn_test.exs.
  use Brando.LiveCase, async: true

  import Brando.Test.EditSessionFlushes, only: [flush_all: 0, stored_edits: 1]

  alias Brando.Content.Blocks
  alias Brando.Factory
  alias Brando.Pages.Page
  alias BrandoAdmin.Components.Form

  setup %{current_user: user} do
    # Through the context, which clears the module cache a factory insert
    # would leave stale
    {:ok, module} =
      Brando.Content.create_module(
        Factory.params_for(:module,
          name: %{"en" => "Paragraph"},
          namespace: %{"en" => "Content"},
          help_text: %{"en" => "Help"},
          code: "<p>Paragraph</p>"
        ),
        user
      )

    page = Factory.insert(:page, creator: user, title: "Stored title")
    {:ok, page: page, module: module}
  end

  defp add_blocks(page, module, user, count) do
    for _ <- 1..count//1, do: Brando.Test.insert_block(page, module, user: user)
  end

  defp find(html, selector), do: html |> Floki.parse_document!() |> Floki.find(selector)
  defp present?(html, selector), do: find(html, selector) != []

  defp title_value(html), do: html |> find("#page_form_form input[name='page[title]']") |> Floki.attribute("value")

  describe "an entry" do
    for count <- [0, 1, 40] do
      test "with #{count} blocks is complete and can be saved from its first render", c do
        add_blocks(c.page, c.module, c.current_user, unquote(count))
        conn = put_connect_params(c.conn, %{"brando_asks_for_blocks" => true})
        {:ok, _view, html} = live(conn, "/admin/pages/update/#{c.page.id}")

        assert title_value(html) == ["Stored title"]
        assert find(html, "h1[data-testid='entry-title']") |> Floki.text() == "Stored title"
        assert length(find(html, "#block-field-blocks > .entry-block")) == unquote(count)
        drawn = html |> find("#block-field-blocks [data-block-uid]") |> Floki.attribute("data-block-uid") |> Enum.uniq()
        assert length(drawn) == min(unquote(count), 12)
        refute present?(html, ".form-load-state")
        refute present?(html, "#page_form_form[inert]")
        assert find(html, ".form-tool-save-button") |> Floki.attribute("disabled") == []
        assert present?(html, "#page_form-submit")
        # An untouched entry has nothing to keep
        flush_all()
        assert stored_edits(c.current_user) == %{}
      end
    end

    for stage <- [:initial, :continuation] do
      @tag stage: stage
      test "Save and create new refused on the #{stage} request leaves a native submit free to close",
           %{conn: conn, current_user: user, stage: stage} do
        image = Factory.insert(:image, creator: user, focal: %Brando.Images.Focal{x: 50, y: 50}, status: :processed)
        page = Factory.insert(:page, creator: user, meta_image_id: image.id)
        {view, _} = live_form(conn, "/admin/pages/update/#{page.id}")
        options = %{"mode" => "new"}

        options =
          if stage == :continuation do
            push_save(view, "page_form", options)
            assert_push_event(view, "b:submit", %{token: token})
            %{"token" => token}
          else
            options
          end

        view |> element("#page_meta_image-media button[phx-click*=open_image]") |> render_click()
        push_save(view, "page_form", options)
        assert_push_event(view, "b:alert", %{type: "error"})
        view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("save_image", %{})
        assert {:ok, "/admin/pages"} = Brando.Test.save_form(view, Page)
      end
    end

    test "when the browser loses a continuation a retry collects fresh rows with its own destination", c do
      {view, _} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
      push_save(view, "page_form", %{"mode" => "new"})
      assert_push_event(view, "b:submit", %{token: token})

      # Move just the collection's clock back past the retry window.
      assigns = form_assigns(view)
      socket = %Phoenix.LiveView.Socket{assigns: Map.put(assigns, :__changed__, %{})}
      socket = Phoenix.Component.assign(socket, :save_collecting_since, System.monotonic_time(:millisecond) - 11_000)
      params = view |> render() |> form_params("#page_form_form") |> Plug.Conn.Query.encode()
      {:noreply, retry} = Form.handle_event("save_form", %{"form" => params, "stay" => true}, socket)
      assert retry.assigns.processing
      refute retry.assigns.all_blocks_received?
      assert is_nil(retry.assigns.block_changesets.blocks)
      assert retry.assigns.save_mode == :stay
      assert {:noreply, ^retry} = Form.handle_event("save_form", %{"form" => params, "token" => token}, retry)
    end
  end

  defp form_assigns(view) do
    {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
    Enum.find(components, &(&1.module == Form and &1.id == "page_form")).assigns
  end

  test "the block count includes nested blocks", c do
    [root] = add_blocks(c.page, c.module, c.current_user, 1)

    for sequence <- 0..1 do
      c.module.id
      |> Blocks.build_module_block(c.current_user.id, nil, Page.Blocks, :module)
      |> Ecto.Changeset.put_change(:parent_id, root.id)
      |> Ecto.Changeset.put_change(:sequence, sequence)
      |> Brando.Repo.insert!()
    end

    assert Blocks.count_entry_blocks_by_field(Page, c.page.id) == %{blocks: 3}
    assert Blocks.count_entry_blocks(Page, c.page.id) == 3
    assert Blocks.count_entry_blocks(Page, 0) == 0
  end

  test "a reload shows the form as a skeleton until LiveView connects", c do
    html = c.conn |> get("/admin/pages/update/#{c.page.id}") |> html_response(200)

    assert present?(html, "#entry-skeleton.form-loading")
    assert find(html, "#entry-skeleton .form-load-state") |> Floki.text() |> String.trim() == "Opening"
    assert find(html, "#entry-skeleton .entry-breadcrumb") |> Floki.text() =~ "Pages"
    refute html =~ "Stored title"
  end

  test "a listing row carries what it shows while its entry opens", c do
    {:ok, _view, html} = live(c.conn, "/admin/pages")

    row = find(html, "#list-row-#{c.page.id}")
    assert row |> Floki.find(".entry-opening") |> Floki.text() == "Opening"
    assert row |> Floki.find(".list-row-progress") != []
  end
end
