defmodule Brando.Impact.Photos do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Brando.Repo
  alias Brando.SSG.{Build, BuildPath, Publishing}

  @salt "brando static review image"
  @types ~w(.jpg .jpeg .png .gif .webp .avif .ico)

  # Only raster formats. SVGs, fonts and styles stay in the sandboxed document.
  def raster?(file), do: String.downcase(Path.extname(file)) in @types

  def new(%URI{host: host, scheme: scheme} = origin, %{id: id}) when is_binary(host) and scheme in ~w(http https) do
    router = Brando.router()
    admin = if function_exported?(router, :__brando_admin_path__, 0), do: router.__brando_admin_path__(), else: "/admin"
    path = Path.join(admin, "config/publishing/review-image") <> "/"
    base = URI.to_string(%URI{scheme: scheme, host: host, port: origin.port, path: path})
    %{user: id, base: base, urls: %{}, file_ids: %{}}
  end

  def new(_, _), do: nil

  # The manifest already compared file contents. Reuse a URL across both
  # frames only when that path's bytes match, so an unchanged image doesn't
  # trigger a visual change or a second download.
  def next(nil, _), do: nil

  def next(photos, %{replaced: paths}) do
    %{photos | urls: Map.drop(photos.urls, for("/" <> file <- paths, do: file))}
  end

  def next(photos, _), do: %{photos | urls: %{}}

  def url(photos, build, file) do
    url =
      Map.get_lazy(photos.urls, file, fn ->
        token = Phoenix.Token.sign(Brando.endpoint(), @salt, {photos.user, build.site_id, build.id, file})
        photos.base <> token
      end)

    {url, %{photos | urls: Map.put(photos.urls, file, url)}}
  end

  def resolve("d-" <> token, user, _selected), do: Brando.Impact.Resources.resolve(token, user)

  # Another tab can switch the session's site while this comparison is
  # open. In Multi the signed site determines which access to check.
  def resolve(token, %{id: user_id} = user, %{id: selected_id}) do
    with {:ok, {^user_id, site_id, build_id, file}} <-
           Phoenix.Token.verify(Brando.endpoint(), @salt, token, max_age: 3600),
         true <- selected_id == site_id or Brando.Tenant.mode() == :multi,
         true <- raster?(file),
         {:ok, ^file} <- BuildPath.relative(String.split(file, "/")),
         {site, build} <- retained(site_id, build_id),
         access when access in [:read, :deploy] <- Publishing.review_access(site, user),
         true <- BuildPath.retained_directory?(site, build),
         true <- BuildPath.regular_file?(build.build_path, file) do
      {:ok, Path.join(build.build_path, file)}
    else
      _ -> :error
    end
  end

  def resolve(_, _, _), do: :error

  # A gallery can request many files. Check the site and build together
  # without preloading their environment, asset set or creator per image.
  defp retained(site_id, build_id) do
    from(b in Build,
      join: s in assoc(b, :site),
      where: s.id == ^site_id and s.delivery_mode == :static and s.status == :active,
      where: b.id == ^build_id and b.status in [:ready, :deployed] and is_nil(b.pruned_at),
      select: {struct(s, [:id, :key, :status, :delivery_mode]), struct(b, [:site_id, :version, :build_path, :pruned_at])}
    )
    |> Repo.one(prefix: "public")
  end
end
