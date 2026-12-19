defmodule Brando.Cache.GlobalsTest do
  # Not async: writes the shared cache
  use ExUnit.Case
  use Brando.ConnCase
  use BrandoIntegration.TestCase

  alias Brando.Cache.Globals
  alias Brando.Content.Var
  alias Brando.Factory
  alias Brando.Repo
  alias Brando.Sites
  alias Brando.Villain.Filters

  setup do
    preserve_cache(:globals)
    ExMachina.Sequence.reset()
    user = Factory.insert(:user)
    {:ok, %{user: user}}
  end

  test "set and get", %{user: user} do
    assert Brando.Cache.Globals.set()
    assert Brando.Cache.Globals.get("en") == %{}

    category_params =
      :global_set
      |> Factory.params_for(creator_id: user.id)
      |> Brando.Utils.map_from_struct()

    {:ok, _category} = Sites.create_global_set(category_params, user)

    assert Brando.Cache.Globals.update({:ok, :dummy}) === {:ok, :dummy}

    global_map = Brando.Cache.Globals.get("en")
    assert Map.keys(global_map) === ["system"]

    assert get_in(global_map, [Access.key("system"), Access.key("key-0"), Access.key(:key)]) ===
             "key-0"

    assert get_in(global_map, [Access.key("system"), Access.key("key-1"), Access.key(:key)]) ===
             "key-1"
  end

  test "batches each association across sets and languages", %{user: user} do
    en = mixed_set(:en, user)
    {_, queries} = load_with_query_count()
    no = mixed_set(:no, user)
    {globals, both_queries} = load_with_query_count()

    assert queries > 0
    assert both_queries == queries

    for {language, expected} <- [{"en", en}, {"no", no}] do
      vars = globals[language]["footer"]
      assert vars["logo"].image.id == expected.image.id
      assert vars["signup"].form.id == expected.form.id
      assert vars["contact"].identifier.id == expected.identifier.id
      assert Filters.link_text(vars["contact"]) == "Write to us"
      assert vars["url"].identifier == vars["contact"].identifier
      assert Filters.link_url(vars["url"]) == "/elsewhere"
      assert vars["clip"].video.thumbnail.id == expected.image.id
      assert vars["clip"].video.file.id == expected.file.id
      assert [first, second] = vars["media"].gallery.gallery_objects
      assert first.image.id == expected.image.id
      assert second.video == vars["clip"].video
      refute Ecto.assoc_loaded?(vars["contact"].image)
      refute Ecto.assoc_loaded?(vars["logo"].identifier)
    end
  end

  defp mixed_set(language, user) do
    image = Factory.insert(:image)
    file = Repo.insert!(%Brando.Files.File{filename: "clip.mp4", filesize: 1, config_target: "default"})
    video = Factory.insert(:upload_video, thumbnail_id: image.id, file_id: file.id)
    gallery = Factory.insert(:gallery)
    Factory.insert(:gallery_object, gallery_id: gallery.id, video_id: video.id, sequence: 2)
    Factory.insert(:gallery_object, gallery_id: gallery.id, image_id: image.id, sequence: 1)
    form = Repo.insert!(%Brando.Forms.Form{key: "signup", title: "Signup", language: language, creator_id: user.id})
    page = Factory.insert(:page, uri: "contact", language: language, creator: user)
    {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, page)

    vars = [
      %Var{key: "logo", type: :image, image_id: image.id},
      %Var{key: "clip", type: :video, video_id: video.id},
      %Var{key: "media", type: :gallery, gallery_id: gallery.id},
      %Var{key: "signup", type: :form, form_id: form.id},
      %Var{key: "contact", type: :link, link_type: :identifier, identifier_id: identifier.id, link_text: "Write to us"},
      %Var{key: "url", type: :link, link_type: :url, identifier_id: identifier.id, value: "/elsewhere"}
    ]

    Factory.insert(:global_set, key: "footer", language: language, creator: user, vars: vars)
    %{image: image, file: file, form: form, identifier: identifier}
  end

  defp load_with_query_count do
    id = make_ref()
    counter = :counters.new(1, [])
    event = Repo.repo().config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(id, event, &__MODULE__.count_query/4, {self(), counter})

    try do
      [globals: globals] = Globals.load()
      {globals, :counters.get(counter, 1)}
    after
      :telemetry.detach(id)
    end
  end

  def count_query(_event, _measurements, _metadata, {test, counter}) do
    # Ecto can run sibling preloads in Tasks.
    if self() == test or test in Process.get(:"$callers", []), do: :counters.add(counter, 1, 1)
  end

  test "keeps empty sets and resolves duplicate keys in the set's original order", %{user: user} do
    image = Factory.insert(:image)
    Factory.insert(:global_set, key: "empty", creator: user, vars: [])

    vars = [
      %Var{key: "logo", type: :image, sequence: 2, image_id: image.id},
      %Var{key: "logo", type: :text, sequence: 1, value: "First"},
      %Var{key: "title", type: :text, value: "Title", image_id: image.id},
      %Var{key: "missing", type: :link, link_type: :identifier}
    ]

    Factory.insert(:global_set, key: "footer", creator: user, vars: vars)
    [globals: %{"en" => %{"empty" => [], "footer" => footer}}] = Globals.load()
    assert footer["logo"].image.id == image.id
    assert %Var{value: "Title"} = footer["title"]
    refute Ecto.assoc_loaded?(footer["title"].image)
    assert footer["missing"].identifier == nil
  end

  describe "link globals" do
    defp link_global_set(identifier, user) do
      {:ok, _} =
        Sites.create_global_set(
          %{
            label: "Footer",
            key: "footer",
            language: "en",
            vars: [
              %{type: :link, key: "contact", label: "Contact", link_type: :identifier, identifier_id: identifier.id}
            ]
          },
          user
        )

      assert Brando.Cache.Globals.update({:ok, :dummy}) === {:ok, :dummy}
    end

    defp cached_link, do: Brando.Cache.Globals.get("en")["footer"]["contact"]

    test "hold the identifier of a link to an entry", %{user: user} do
      page = Factory.insert(:page, uri: "contact", title: "Contact us", language: "en", creator: user)
      {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, page)
      link_global_set(identifier, user)

      assert Brando.Villain.Filters.link_url(cached_link()) =~ "/contact"
      assert Brando.Villain.Filters.link_text(cached_link()) == "Contact us"
    end

    test "follow the entry when its URL changes", %{user: user} do
      page = Factory.insert(:page, uri: "contact", title: "Contact us", language: "en", creator: user)
      {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, page)
      link_global_set(identifier, user)

      {:ok, _} = Brando.Pages.update_page(page.id, %{uri: "contact-moved"}, user)

      assert Brando.Villain.Filters.link_url(cached_link()) =~ "/contact-moved"
    end

    test "follow the entry's title, the link's default text", %{user: user} do
      page = Factory.insert(:page, uri: "contact", title: "Contact", language: "en", creator: user)
      {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, page)
      link_global_set(identifier, user)

      {:ok, _} = Brando.Pages.update_page(page.id, %{title: "Contact us"}, user)

      assert Brando.Villain.Filters.link_text(cached_link()) == "Contact us"
    end

    test "let go of an entry that is deleted", %{user: user} do
      page = Factory.insert(:page, uri: "contact", title: "Contact", language: "en", creator: user)
      {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, page)
      link_global_set(identifier, user)

      {:ok, _} = Brando.Pages.delete_page(page.id, user)

      assert cached_link().identifier == nil
      assert Brando.Villain.Filters.link_url(cached_link()) == nil
    end
  end
end
