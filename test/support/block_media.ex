defmodule Brando.BlockMedia do
  @moduledoc """
  What the browser does with a block's media fields, through a real LiveView
  (`Brando.LiveCase`): an upload delivered by the upload manager, and a button
  that posts its block's form with its own name and value.
  """

  import Phoenix.LiveViewTest, only: [element: 2, render: 1, render_change: 2]

  @doc """
  An upload delivered as the upload manager delivers it, to the target the
  block's upload field names: `field` is a ref kind (`"block_ref_picture"`)
  or a selector for a var's field. The target is what the `UploadTrigger`
  hook reads from the field, `expected_asset_id` included: a single-asset
  field names the asset it shows, or `"none"`, and the delivery replaces
  only that one.
  """
  def deliver(view, uid, "block_" <> _ = kind, asset), do: deliver(view, uid, ~s([data-kind="#{kind}"]), asset)

  def deliver(view, uid, field, asset) do
    [{_, attrs, _} | _] = view |> render() |> Floki.parse_document!() |> Floki.find("#block-#{uid} #{field}")
    attrs = Map.new(attrs)

    target = %{
      "kind" => attrs["data-kind"],
      "component_id" => attrs["data-component-id"],
      "var_key" => attrs["data-var-key"],
      "asset_type" => attrs["data-asset-type"],
      "path" => Jason.decode!(attrs["data-path"] || "[]"),
      "row_key" => nil,
      "expected_asset_id" =>
        if(attrs["data-max-files"] == "1",
          do: attrs["data-asset-id"] || "none",
          else: attrs["data-expected-asset-id"]
        )
    }

    send(view.pid, {:asset_ready, target, asset})
    Brando.LiveCase.settle(view)
  end

  @doc """
  A button whose `JS.dispatch("change")` posts its block's form with its own
  name and value added (a gallery's delete-x).
  """
  def click_drop(view, uid, button) do
    selector = "#entry_block_form-#{uid}"
    html = render(view)
    [{_, attrs, _}] = html |> Floki.parse_document!() |> Floki.find(button)
    attrs = Map.new(attrs)
    name = String.trim_trailing(attrs["name"], "[]")
    path = name |> Plug.Conn.Query.decode() |> key_path()

    params =
      html
      |> Brando.LiveCase.form_params(selector)
      |> update_in(path, &(List.wrap(&1) ++ [attrs["value"]]))
      |> Map.put("_target", path)

    view |> element(selector) |> render_change(params)
    Brando.LiveCase.settle(view)
  end

  defp key_path(map) when is_map(map) and map_size(map) == 1,
    do: map |> Enum.at(0) |> then(fn {k, v} -> [k | key_path(v)] end)

  defp key_path(_), do: []
end
