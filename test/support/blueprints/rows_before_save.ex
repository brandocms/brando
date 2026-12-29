defmodule Brando.RowsTest.BeforeSave do
  @moduledoc false
  # A test can act when a save has collected its rows, and has yet to write them
  use Brando.Trait

  def before_save(changeset, _user) do
    if act = Process.delete({:rows_test, :before_save}), do: act.(changeset), else: changeset
  end
end
