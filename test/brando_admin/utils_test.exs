defmodule BrandoAdmin.UtilsTest do
  use ExUnit.Case, async: true

  alias BrandoAdmin.Components.Form.Block.Render

  doctest BrandoAdmin.Utils

  test "a cell's ID can be in a selector, whatever its row is named" do
    ids = for name <- ["28saXY", "a.b", "a/b"], do: Render.table_row_var_id("block", "row-#{name}", "name")
    assert ids == Enum.uniq(ids)
    assert Enum.all?(ids, &(&1 =~ ~r/\A[\w-]+\z/))
  end
end
