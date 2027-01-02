defmodule BrandoAdmin.Components.Form.Kind do
  @moduledoc """
  Tells LiveView which live components are alike.

  A component that comes has the templates of the first one on the page with the
  same module and the same outermost template, whatever there is in that one.
  Where the two differ, its own go to the browser with it, every time. With
  `of/2` the first one is always one of its kind.

  The first of a kind has all its templates with it, also those that another
  kind has too. So this is for kinds with little in common, or of which there
  are several.
  """

  alias Phoenix.LiveView.Rendered

  @doc "What a component renders, as one of `kind`: nil is for those of no kind."
  def of(rendered, nil), do: rendered

  def of(%Rendered{fingerprint: fingerprint} = rendered, kind),
    do: %{rendered | fingerprint: fingerprint + :erlang.phash2(kind) + 1}
end
