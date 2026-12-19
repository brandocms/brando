defmodule Brando.Villain.Parser.SelectionMetaTest do
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Pages.Fragment
  alias Brando.Pages.Page
  alias Brando.Villain.Parser

  test "an empty selection needs no metadata field" do
    assert Parser.add_meta_to_entries([], %{}) == []
  end

  test "matches by schema and id, keeping the selection order, duplicates and missing metadata" do
    page = %Page{id: 3}
    fragment = %Fragment{id: 3}
    other = %Page{id: 1}

    block = %Block{
      identifier_metas: %{
        "Brando.Pages.Page_3" => %{"caption" => "Page"},
        "Brando.Pages.Fragment_3" => %{"caption" => "Fragment"}
      }
    }

    assert Parser.add_meta_to_entries([page, other, fragment, page], block) == [
             %{entry: page, meta: %{"caption" => "Page"}},
             %{entry: other, meta: nil},
             %{entry: fragment, meta: %{"caption" => "Fragment"}},
             %{entry: page, meta: %{"caption" => "Page"}}
           ]
  end

  test "wraps every entry even when the block has no metadata" do
    page = %Page{id: 1}

    for metas <- [nil, %{}, [], false] do
      assert Parser.add_meta_to_entries([page], %{identifier_metas: metas}) == [%{entry: page, meta: nil}]
    end
  end

  test "a list of metadata pairs keeps the first match for a repeated key" do
    page = %Page{id: 3}
    pairs = [{"Brando.Pages.Page_3", %{"day" => "Friday"}}, {"Brando.Pages.Page_3", %{"day" => "Sunday"}}]

    assert Parser.add_meta_to_entries([page], %{identifier_metas: pairs}) == [
             %{entry: page, meta: %{"day" => "Friday"}}
           ]
  end
end
