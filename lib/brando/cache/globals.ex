defmodule Brando.Cache.Globals do
  @moduledoc """
  Interaction with globals cache

  Globals get stored as a map with a key path
  """
  use Brando.Tracing.Decorator

  alias Brando.Cache
  alias Brando.Repo
  alias Brando.Sites
  alias Brando.Utils

  @type changeset :: Ecto.Changeset.t()

  @doc """
  Get globals from cache
  """
  @spec get(binary()) :: map()
  def get(language) do
    globals_map =
      case Cache.get_site(:globals) do
        nil -> set()
        cache -> cache
      end

    Map.get(globals_map || %{}, language, %{})
  end

  @doc """
  Set initial globals cache. Called on startup
  """
  @spec set :: map()
  @decorate span("brando.cache.set_globals")
  def set do
    if Brando.Tenant.outside_site?(), do: %{}, else: Cache.fill(:globals)[:globals]
  end

  @doc """
  Update globals cache, once the transaction around the caller has
  committed (`Brando.Cache.rebuild_after_commit/1`)
  """
  @spec update({:ok, any()} | {:error, changeset}) ::
          {:ok, map()} | {:error, changeset}
  def update({:ok, global_set}) do
    Cache.rebuild_after_commit(:globals)
    {:ok, global_set}
  end

  def update({:error, changeset}), do: {:error, changeset}

  @doc "Load the stored global variables for the site cache."
  def load do
    {:ok, global_sets} = Sites.list_global_sets()
    [globals: process_globals(global_sets)]
  end

  @doc "Resolve the proposed values of one set without updating the site cache."
  def preview(set), do: process_globals([set]) |> get_in([to_string(set.language), set.key])

  defp process_globals(global_sets) do
    preloaded = preload_vars(global_sets)

    Enum.reduce(global_sets, %{}, fn set, acc ->
      path = [Utils.access_map(to_string(set.language)), Utils.access_map(set.key)]
      put_in(acc, path, vars_by_key(set.vars, preloaded))
    end)
  end

  defp vars_by_key(vars, _preloaded) when vars in [nil, []], do: []

  # Keep the set's sequence and id order so the last var with a given key wins.
  defp vars_by_key(vars, preloaded) do
    Map.new(vars, fn var -> {var.key, Map.get(preloaded, var.id, var)} end)
  end

  @preloads %{
    image: :image,
    video: [video: [:thumbnail, :file]],
    gallery: [gallery: [gallery_objects: [:image, video: [:thumbnail, :file]]]],
    form: :form,
    # An entry link's URL and default text follow the identifier
    # (Brando.Sites.refresh_globals_for_identifier/1).
    link: :identifier
  }

  defp preload_vars(global_sets) do
    vars = for set <- global_sets, var <- set.vars || [], is_map_key(@preloads, var.type), do: var

    for {type, group} <- Enum.group_by(vars, & &1.type),
        var <- Repo.preload(group, Map.fetch!(@preloads, type)),
        into: %{},
        do: {var.id, var}
  end
end
