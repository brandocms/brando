defmodule Brando.Impact.Resources do
  @moduledoc """
  Public files available to a dynamic comparison. No network requests or
  cross-site search. A photo URL names its environment even if another tab
  subsequently changes the admin session.
  """
  alias Brando.Assets.SiteAssets
  alias Brando.Authorization.{Boundary, Scope}
  alias Brando.Impact.Photos
  alias Brando.SSG.BuildPath
  alias Brando.Tenant
  alias Brando.Tenant.{AdminContext, Registry, Storage}

  @salt "dynamic review image"

  def scope do
    case Scope.current(nil) do
      %{kind: :site, site_id: site, environment_id: env} -> {site, env}
      %{kind: :standalone} -> :classic
      _ -> :unavailable
    end
  end

  def within(:classic, _user, fun) do
    if Tenant.mode() == :none, do: fun.(), else: :error
  end

  def within({site_id, env_id}, user, fun) do
    with true <- Tenant.enabled?(),
         %{status: :active} = site <- Registry.get_site(site_id),
         %{site_id: ^site_id} = env <- Registry.get_environment(env_id),
         true <- AdminContext.allowed?(site, user) do
      Tenant.with_prefix(Tenant.prefix(site, env), fn ->
        Boundary.with_scope(Scope.site(user, site, env), fun)
      end)
    else
      _ -> :error
    end
  end

  def index(scope, records) do
    env = SiteAssets.current_environment()
    hosts = [env && env.domain, Brando.endpoint().host()] |> Enum.reject(&is_nil/1) |> Enum.map(&String.downcase/1)
    %{hosts: hosts, dynamic: {scope, records}}
  end

  def lookup(parts) do
    with {:ok, file} <- BuildPath.relative(parts),
         true <- String.valid?(file),
         path when is_binary(path) <- path(file) do
      {:file, file}
    else
      _ -> :missing
    end
  end

  def path("media/" <> file) do
    if "brando-private" not in Path.split(file), do: regular(Storage.current_media_root(), file)
  end

  def path(file) do
    # Never fall through to a tenant's uploads under the release's priv/static.
    release = Application.app_dir(Brando.endpoint().config(:otp_app), "priv/static")
    root = SiteAssets.current_root()

    cond do
      root && SiteAssets.current_file(file) -> regular(root, file)
      String.starts_with?(file, ~w(assets/ fonts/ images/ css/ static/)) -> release_file(release, file)
      true -> nil
    end
  end

  defp release_file(root, file) do
    media = Brando.config(:media_path)

    if !media ||
         !List.starts_with?(
           Path.split(Brando.Utils.real_path(Path.join(root, file))),
           Path.split(Brando.Utils.real_path(media))
         ) do
      regular(root, file)
    end
  end

  defp regular(root, file) when is_binary(root) do
    with {:ok, ^file} <- BuildPath.relative(String.split(file, "/")),
         true <- BuildPath.regular_file?(root, file) do
      Path.join(root, file)
    else
      _ -> nil
    end
  end

  defp regular(_, _), do: nil

  def url(photos, {scope, records}, file) do
    key = {scope, records, file}

    case photos.urls do
      %{^key => url} -> {url, photos}
      _ -> photo_url(photos, key)
    end
  end

  # The two frames share media, but environment asset sets may serve
  # different files at the same URL. Number resolved paths locally to this
  # comparison without exposing paths or reading image contents.
  defp photo_url(photos, {scope, records, file} = key) do
    path = path(file) || key
    id = Map.get(photos.file_ids, path, to_string(map_size(photos.file_ids)))
    token = Phoenix.Token.sign(Brando.endpoint(), @salt, {photos.user, scope, records, file, id})
    url = photos.base <> "d-" <> id <> "." <> token
    {url, %{photos | urls: Map.put(photos.urls, key, url), file_ids: Map.put(photos.file_ids, path, id)}}
  end

  def resolve(token, %{id: id} = user) when is_binary(token) do
    with [file_id, signed] <- :binary.split(token, "."),
         {:ok, {^id, scope, records, file, ^file_id}} <-
           Phoenix.Token.verify(Brando.endpoint(), @salt, signed, max_age: 3600),
         true <- Photos.raster?(file) do
      within(scope, user, fn -> authorized_path(records, user, file) end)
    else
      _ -> :error
    end
  end

  def resolve(_, _), do: :error

  defp authorized_path(records, user, file) do
    with true <- Enum.all?(records, &readable?(&1, user)),
         path when is_binary(path) <- path(file) do
      {:ok, path}
    else
      _ -> :error
    end
  end

  defp readable?({schema, nil}, user), do: Boundary.authorize(user, :create, schema) == :ok
  defp readable?({schema, id}, user), do: Boundary.authorize_record(user, :read, schema, id) == :ok
end
