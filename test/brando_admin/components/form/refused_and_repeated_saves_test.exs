defmodule BrandoAdmin.Components.Form.RefusedAndRepeatedSavesTest do
  @moduledoc """
  What the Form does with a save it refuses or repeats (#3773). These drive
  `handle_event/3` on a hand-built socket, as `SubmitProcessingFlagTest`
  does: the save collects its rows in a first round-trip, and what matters
  here is the changeset the second one builds.
  """

  # Not async: one test refutes a warning in the captured log, which also takes in what tests
  # beside it log
  use ExUnit.Case, async: false
  use Brando.ConnCase

  import Ecto.Changeset, only: [change: 2]
  import ExUnit.CaptureLog, only: [with_log: 1]

  alias BrandoAdmin.Components.Form
  alias Phoenix.Component

  setup do
    user = Brando.Factory.insert(:random_user, role: :superuser)
    palette = Brando.Factory.insert(:palette, creator: user, status: :published, colors: [Brando.Factory.build(:color)])
    {:ok, user: user, palette: palette}
  end

  defp palette_socket(ctx, overrides) do
    %Phoenix.LiveView.Socket{}
    |> Component.assign(:id, "palette_form")
    |> Component.assign(:schema, Brando.Content.Palette)
    |> Component.assign(:singular, "palette")
    |> Component.assign(:context, Brando.Content)
    |> Component.assign(:entry, ctx.palette)
    |> Component.assign(:entry_id, ctx.palette.id)
    |> Component.assign(:copy, nil)
    |> Component.assign(:current_user, ctx.user)
    |> Component.assign(:form_blueprint, Brando.Content.Palette.__form__(:default))
    |> Component.assign(:form, Phoenix.Component.to_form(Ecto.Changeset.change(ctx.palette)))
    |> Component.assign(has_blocks?: false, block_changesets: %{}, collected_blocks: %{})
    |> Component.assign(:processing, true)
    |> Component.assign(:save_redirect_target, :self)
    |> Component.assign(:live_preview_active?, false)
    |> Component.assign(:fields_demanding_live_preview_reassign, [])
    |> then(fn socket ->
      Enum.reduce(overrides, socket, fn {k, v}, acc -> Component.assign(acc, k, v) end)
    end)
  end

  defp color_params(palette, name) do
    [color] = palette.colors
    %{"0" => %{"name" => name, "key" => color.key, "hex_value" => color.hex_value}}
  end

  describe "a kept field and an invalid row" do
    # Another editor's save replaced `instructions`, and the browser still
    # sends the value it showed before: an echo, for which the form keeps
    # its own value (`replaced_values`, `drop_echoes/4`, `keep_field/3`). A
    # color row in the same save has no name, which the row refuses.
    test "the save is refused, with the row's error, and the entry is left as it was", ctx do
      socket = palette_socket(ctx, replaced_values: %{instructions: ["From the old form"]})

      params = %{
        "palette" => %{
          "name" => ctx.palette.name,
          "instructions" => "From the old form",
          "colors" => color_params(ctx.palette, "")
        }
      }

      {{:noreply, socket}, _log} = with_log(fn -> Form.handle_event("save", params, socket) end)

      refute socket.assigns.processing
      changeset = socket.assigns.form.source
      refute changeset.valid?
      assert [row] = changeset |> Ecto.Changeset.get_change(:colors) |> Enum.reject(&(&1.action == :replace))
      refute row.valid?
      assert Keyword.has_key?(row.errors, :name)
      # The kept field is the form's, not the old form's
      assert Ecto.Changeset.get_field(changeset, :instructions) == ctx.palette.instructions

      saved = Brando.Repo.get!(Brando.Content.Palette, ctx.palette.id)
      assert Enum.map(saved.colors, & &1.name) == Enum.map(ctx.palette.colors, & &1.name)
    end
  end

  defp article(%{user: user}) do
    {:ok, article} =
      Brando.SyncTest.create_article(
        %{title: "Rows", slug: "rows", language: "en", status: "published", items: [%{label: "A", sequence: 0}]},
        user
      )

    %{article: Brando.Repo.preload(article, :items, force: true)}
  end

  # The alert the form pushed last
  defp alert_html(socket) do
    Enum.find_value(socket.private.live_temp[:push_events] || [], fn
      ["b:alert", %{html: html}] -> html
      _ -> nil
    end)
  end

  describe "a revision refused for a block" do
    alias Brando.SyncTest.Article

    setup :article

    # The block editor draws the blocks: their errors are the form's own,
    # listed once, with no list of fields the form does not show
    test "lists the block's error with the form's own", ctx do
      entry_block_schema = Article.__schema__(:association, :entry_blocks).related

      block =
        %Brando.Content.Block{children: []}
        |> change(%{})
        |> Ecto.Changeset.add_error(:module_id, "can't be blank", validation: :required)

      entry_block =
        entry_block_schema
        |> struct(sequence: 0, block: %Brando.Content.Block{children: []})
        |> change(%{})
        |> Ecto.Changeset.put_assoc(:block, block)

      article = Brando.Repo.preload(ctx.article, :entry_blocks)

      socket =
        %Phoenix.LiveView.Socket{private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}}
        |> Component.assign(:id, "article_form")
        |> Component.assign(:schema, Article)
        |> Component.assign(:singular, "article")
        |> Component.assign(:entry, article)
        |> Component.assign(:entry_id, article.id)
        |> Component.assign(:current_user, ctx.user)
        |> Component.assign(:form_blueprint, Article.__form__(:default))
        |> Component.assign(:form, Phoenix.Component.to_form(change(article, %{})))
        |> Component.assign(:block_changesets, %{blocks: nil})
        |> Component.assign(:collections, %{})

      {:noreply, socket} = Form.handle_event("store_revision", %{}, socket)
      assert_received {:collect_entry, "article_form", [:blocks], tag, _}
      reply = %{event: "provide_root_blocks", tag: tag, block_field: :blocks, root_changesets: [{"block", entry_block}]}
      {{:ok, socket}, log} = with_log(fn -> Form.update(reply, socket) end)

      html = alert_html(socket)
      assert length(String.split(html, ~s{class="error-keys"})) == 2
      assert html =~ "<li><b>Module ID</b> in “Block” is empty.</li>"
      refute log =~ "Could not get field"
    end
  end
end
