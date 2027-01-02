defmodule BrandoAdmin.Components.Form.Chain do
  @moduledoc """
  A list for a function component that draws the first and calls itself with the
  rest, in place of a loop.

  LiveView has the templates of a live component from the one of its kind before
  it, but for those of a loop in it (`:for`, `inputs_for`): they go to the browser
  again with each component. In a list of a hundred rows that is most of what the
  page is sent.

  It looks into maps for what has changed, not into lists, so the rest is a map in
  the map. Read `@chain.first` and `@chain.rest` in the template itself: then only
  what has changed is drawn.
  """

  def new(list), do: List.foldr(list, nil, &%{first: &1, rest: &2})
end
