defmodule BrandoAdmin.TransformerLateUploadTest do
  # An image upload that lands after its card stopped waiting for it: the
  # card was removed, or a second file was dropped on it. The file adds no
  # row. One whose card is there still lands on it, also when a draft has been
  # restored meanwhile.
  use Brando.LiveCase, async: true

  @moduletag :capture_log

  import Brando.Test.EditSessionFlushes, only: [drafts: 1]

  alias Brando.SyncTest
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Transformer

  setup %{conn: conn, current_user: me} do
    {:ok, article} =
      SyncTest.create_article(
        %{
          title: "Rows",
          slug: "rows",
          language: "en",
          status: "published",
          items: [%{label: "A", sequence: 0}, %{label: "B", sequence: 1}]
        },
        me
      )

    params = %{"brando_tab" => "a", "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
    {view, _} = conn |> put_connect_params(params) |> live_form("/admin/albums/update/#{article.id}", "album_form")
    form = %{view: view, id: "album_form"}
    await(fn -> form_assigns(form).tab_editing? end)
    %{form: form, article: article}
  end

  defp components(%{view: view}) do
    {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
    components
  end

  defp form_assigns(%{id: id} = form), do: Enum.find(components(form), &(&1.module == Form and &1.id == id)).assigns

  defp transformer(form), do: Enum.find(components(form), &(&1.module == Transformer)).assigns

  defp form_target(%{view: view, id: id}), do: with_target(view, cid_of(view, "##{id}-el"))

  defp transformer_target(%{view: view} = form),
    do: with_target(view, cid_of(view, "##{transformer(form).id}-uploader"))

  defp await(fun, tries \\ div(ExUnit.configuration()[:assert_receive_timeout], 20)) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never came true")
      true -> Process.sleep(20) && await(fun, tries - 1)
    end
  end

  defp dom_id_of(form, label), do: Enum.find_value(transformer(form).items, &(shown(&1, :label) == label && &1.dom_id))

  defp shown(item, field), do: Map.get(item.entry, field)

  defp file(ref), do: %{"ref" => ref, "filename" => "#{ref}.jpg", "size" => 10, "kind" => "image"}

  defp replace(form, label, ref) do
    form
    |> transformer_target()
    |> render_hook("register_replacement", %{"dom_id" => dom_id_of(form, label), "file" => file(ref)})
  end

  # The sticky UploadManager hands a finished upload to the transformer
  defp deliver_upload(%{view: view} = form, ref, asset) do
    Phoenix.LiveView.send_update(view.pid, Transformer,
      id: transformer(form).id,
      event: "upload_complete",
      ref: ref,
      asset: asset
    )

    settle(view)
  end

  defp labels(form), do: Enum.map(transformer(form).items, &shown(&1, :label))

  defp image_ids(form), do: Enum.map(transformer(form).items, &shown(&1, :cover_id))

  test "a card removed while its replacement uploads adds no row when the file lands", %{form: form} do
    replace(form, "B", "tf-removed")
    form |> transformer_target() |> render_hook("remove_entry", %{"dom_id" => dom_id_of(form, "B")})
    assert_push_event(form.view, "transformer:abort_upload", %{ref: "tf-removed"})

    deliver_upload(form, "tf-removed", Factory.insert(:image))
    assert labels(form) == ["A"]
  end

  test "a first replacement that lands after a second file was dropped on the card adds no row", %{form: form} do
    replace(form, "B", "tf-first")
    replace(form, "B", "tf-second")
    assert_push_event(form.view, "transformer:abort_upload", %{ref: "tf-first"})

    deliver_upload(form, "tf-first", Factory.insert(:image))
    assert labels(form) == ["A", "B"]

    second = Factory.insert(:image)
    deliver_upload(form, "tf-second", second)
    assert labels(form) == ["A", "B"]
    assert image_ids(form) == [nil, second.id]
  end

  test "an upload running when a draft is restored lands on its card", %{form: form, conn: conn, article: article} do
    form
    |> transformer_target()
    |> render_hook("update_field", %{"dom_id" => dom_id_of(form, "A"), "field" => "label", "value" => "A, edited"})

    [draft] = drafts(form_assigns(form).current_user)
    kill_live(form.view)
    {view, _} = live_form(conn, "/admin/albums/update/#{article.id}", "album_form")
    form = %{form | view: view}
    replace(form, "B", "tf-restored")
    form |> transformer_target() |> render_hook("register_batch", %{"files" => [file("tf-batch")]})
    assert labels(form) == ["A", "B", nil]

    form |> form_target() |> render_hook("draft_restore", %{"id" => draft.id})
    settle(form.view)
    assert labels(form) == ["A, edited", "B", nil]

    [replaced, added] = for _ <- 1..2, do: Factory.insert(:image)
    deliver_upload(form, "tf-restored", replaced)
    deliver_upload(form, "tf-batch", added)
    assert image_ids(form) == [nil, replaced.id, added.id]
  end

  test "an upload to a new card still adds its row", %{form: form} do
    form |> transformer_target() |> render_hook("register_batch", %{"files" => [file("tf-new")]})
    image = Factory.insert(:image)
    deliver_upload(form, "tf-new", image)

    assert [_, _, _] = labels(form)
    assert image_ids(form) == [nil, nil, image.id]
  end
end
