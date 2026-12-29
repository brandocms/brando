defmodule Brando.EditSession.RowKey do
  @moduledoc """
  Guard for the register keys of `Brando.EditSession.Rows`. It needs no other
  module, so importing it adds no compile-time dependency on the session.
  """

  defguard is_row_key(key) when is_tuple(key) and tuple_size(key) == 4 and elem(key, 0) in [:member, :order, :leaf]
end
