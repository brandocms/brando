defmodule Brando.Blueprint.Forms.SharedOptions do
  @moduledoc """
  Which options functions of a Blueprint give every input the same options.

      def category_options(_form, _opts), do: MyApp.Articles.list_categories!()

  An options function takes the form it is for. One that leaves it alone
  returns the same for each row of a list, and the form reads its options once
  for all of them (`BrandoAdmin.Components.Form.Input.OptionReads`). The function's
  own definition says so: in each of its clauses the first argument is
  a variable that nothing in the clause reads. One that matches on the form,
  hands it on or can't be looked into is not among them.
  """

  @doc "The names of `module`'s options functions that don't take the form. While `module` compiles."
  def names(module) do
    for {name, 2} <- Module.definitions_in(module, :def),
        {:v1, :def, _meta, [_ | _] = clauses} <- [Module.get_definition(module, {name, 2})],
        Enum.all?(clauses, &leaves_form?/1),
        do: name
  end

  @doc "Whether an options function gives every form the same options."
  def shared?(fun) do
    with {:type, :external} <- Function.info(fun, :type),
         {:module, module} <- Function.info(fun, :module),
         {:name, name} <- Function.info(fun, :name) do
      is_function(fun, 2) and Code.ensure_loaded?(module) and function_exported?(module, :__shared_options__, 0) and
        name in module.__shared_options__()
    else
      _ -> false
    end
  end

  defp leaves_form?({_meta, [{:_, _, context}, _opts], _guards, _body}) when is_atom(context), do: true

  defp leaves_form?({_meta, [{name, meta, context}, opts], guards, body}) when is_atom(name) and is_atom(context),
    do: not reads?([opts, guards, body], {name, meta[:counter], context})

  defp leaves_form?(_clause), do: false

  # A variable of the same name made by another macro is another one
  defp reads?(ast, variable) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {name, meta, context} = node, found? when is_atom(name) and is_atom(context) ->
          {node, found? or {name, meta[:counter], context} == variable}

        node, found? ->
          {node, found?}
      end)

    found?
  end
end
