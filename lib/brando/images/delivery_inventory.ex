defmodule Brando.Images.DeliveryInventory do
  @moduledoc """
  Read-only comparison of a site's managed object prefixes with every
  environment, including trashed images, pending generations and retained
  originals. A candidate may still be linked by an archive or cached page.
  """
  import Ecto.Query, only: [from: 2]

  alias Brando.CDN
  alias Brando.Images
  alias Brando.Images.Delivery
  alias Brando.Tenant
  alias Brando.Tenant.Registry

  @doc "Inspect the configured bucket. Pass a field's image config for a separate bucket."
  def report(cfg \\ %{}) do
    with %{enabled: true, versioned: true} = cdn <- Images.effective_cdn(cfg),
         {:ok, prefixes} <- environment_prefixes() do
      references = Enum.reduce(prefixes, MapSet.new(), &references(&1, &2, cdn.bucket))
      options = CDN.get_s3_config(%{cdn: cdn}, as: :keyword_list)

      keys =
        for root <- ["brando-images", "brando-sources"],
            prefix = "media/#{root}/#{Delivery.site()}/",
            object <- ExAws.stream!(ExAws.S3.list_objects_v2(cdn.bucket, prefix: prefix), options),
            String.starts_with?(object.key, prefix),
            into: MapSet.new(),
            do: object.key

      {:ok,
       %{
         bucket: cdn.bucket,
         objects: MapSet.size(keys),
         referenced: MapSet.size(references),
         missing: difference(references, keys),
         unreferenced: difference(keys, references)
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :versioning_disabled}
    end
  end

  defp difference(a, b), do: a |> MapSet.difference(b) |> Enum.sort()

  def environment_prefixes do
    if Tenant.enabled?() do
      with key when is_binary(key) <- Tenant.current_site_key(),
           %Brando.Sites.Site{} = site <- Registry.get_site_by_key(key),
           [_ | _] = envs <- Registry.list_environments(site) do
        {:ok, Enum.map(envs, &Tenant.prefix(site, &1))}
      else
        _ -> {:error, :site_unavailable}
      end
    else
      {:ok, [nil]}
    end
  end

  defp references(prefix, acc, bucket) do
    from(i in Images.Image, where: not is_nil(i.delivery), select: i.delivery)
    |> Brando.Repo.all(prefix: prefix)
    |> Enum.reduce(acc, fn delivery, keys ->
      for name <- ["active", "pending"],
          %{"bucket" => ^bucket} = generation <- [delivery[name]],
          key <- [generation["source"] | generation["keys"]] ++ (delivery["originals"] || []),
          into: keys,
          do: key
    end)
  end

  # A cloned environment can still depend on the same local files.
  def shared?(image) do
    case environment_prefixes() do
      {:ok, prefixes} -> Enum.any?(prefixes, &referenced?(&1, image))
      _ -> true
    end
  end

  defp referenced?(prefix, image) do
    query = from i in Images.Image, where: i.path == ^image.path, select: true, limit: 1
    query = if prefix == Tenant.current_prefix(), do: from(i in query, where: i.id != ^image.id), else: query
    Brando.Repo.one(query, prefix: prefix) == true
  end
end
