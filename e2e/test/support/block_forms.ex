defmodule E2eProject.BlockForms do
  @moduledoc "A block's form in the entry editor, driven as the browser drives it."

  import Phoenix.LiveViewTest, only: [form: 3, render_change: 2]

  @doc "A change to one field of the block's form, as the browser sends it."
  def change(view, uid, path, value) do
    change = path |> Enum.reverse() |> Enum.reduce(value, &%{&1 => &2})
    view |> form("#entry_block_form-#{uid}", change) |> render_change(%{"_target" => path})
  end
end
