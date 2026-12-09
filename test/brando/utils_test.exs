defmodule Brando.UtilsTest do
  # Not async: captures stderr, which is the node's
  use ExUnit.Case, async: false
  use Brando.ConnCase

  import Plug.Test
  import Brando.Utils
  import ExUnit.CaptureIO
  import Mox

  alias Brando.Factory
  alias Brando.Files
  alias Brando.UtilsTest.TestStruct

  doctest Brando.Utils

  defmodule TestStruct do
    defstruct a: "a", b: "b"
  end

  test "existing_atom_path keeps a segment no atom names as a string" do
    unknown = "no_atom_has_this_name_#{System.unique_integer([:positive])}"
    assert existing_atom_path(["title", 0, unknown, :cover]) == [:title, 0, unknown, :cover]
  end

  test "slugify basic stripping/no ending dash" do
    assert slugify("This is basic functionality!!!    ") == "this-is-basic-functionality"
  end

  test "slugify no starting dash" do
    assert slugify("-This is basic functionality!!!    ") == "this-is-basic-functionality"
  end

  test "slugify straße" do
    assert slugify("straße") == "strasse"
  end

  test "slugify strips symbols" do
    assert slugify("Is ♬ ♫ ♪ ♩ a melody or just noise?") == "is-a-melody-or-just-noise"
  end

  test "slugify strips accents" do
    assert slugify("Àddîñg áçćèńtš tô Éñgłïśh íš śīłłÿ!") == "adding-accents-to-english-is-silly"
  end

  test "slugify special characters" do
    assert slugify("special characters (#?@$%^*) are also ASCII") ==
             "special-characters-are-also-ascii"
  end

  test "slugify & -> and" do
    assert slugify("tom & jerry") == "tom-jerry"
  end

  test "slugify strip extraneous dashes" do
    assert slugify("so - just one then?") == "so-just-one-then"
  end

  test "slugify_filename/1" do
    assert slugify_filename("testing with spaces.jpeg") == "testing-with-spaces.jpeg"
    assert slugify_filename("-start æøå-.jpeg") == "start-aeoa.jpeg"
    assert slugify_filename("testing.JPG") == "testing.jpg"
  end

  describe "slugify_filename/1 edges" do
    test "a basename with nothing to slug keeps its extension under the fallback name" do
      assert slugify_filename("!!!.jpg") == "file.jpg"
      assert slugify_filename("..png") == "file.png"
      assert slugify_filename("🎉🎉.JPG") == "file.jpg"
      assert slugify_filename("!!!") == "file"
      # No name at all is left for the callers to refuse
      assert slugify_filename("") == ""
    end

    test "a unicode basename is transliterated" do
      assert slugify_filename("日本語.jpg") == "ri-ben-yu.jpg"
      assert slugify_filename("ÆØÅ.JPEG") == "aeoa.jpeg"
    end

    # `Path.extname/1` gives a name that starts with a dot no extension
    test "a dotfile name is slugged whole" do
      assert slugify_filename(".htaccess") == "htaccess"
      assert slugify_filename(".jpg") == "jpg"
    end

    test "an extension is slugged, and one with nothing to slug is dropped" do
      assert slugify_filename("photo.!!!") == "photo"
      assert slugify_filename("photo.") == "photo"
      assert slugify_filename("report.P D;F") == "report.pdf"
    end

    test "a long name is cut to fit a filesystem name with room for suffixes" do
      slugged = slugify_filename(String.duplicate("a", 300) <> "." <> String.duplicate("x", 40))
      assert slugged == String.duplicate("a", 200) <> "." <> String.duplicate("x", 16)

      slugged = slugify_filename(String.duplicate("word ", 80) <> ".jpg")
      assert String.length(slugged) <= 204
      assert slugged =~ ~r/^word(-word)*\.jpg$/
    end
  end

  test "random_filename/1" do
    f = random_filename("original-filename.jpg")
    refute f == "original-filename.jpg"
    assert f =~ ".jpg"

    f = random_filename("original-filename.JPG")
    refute f =~ ".JPG"
    assert f =~ ".jpg"
  end

  test "stringify_keys/1" do
    test_map_atom_keys = %{a: "a", b: %{c: "c", d: "d"}}
    test_map = %{"a" => "a", "b" => %{"c" => "c", "d" => "d"}}
    assert stringify_keys(nil) == nil
    assert stringify_keys(test_map_atom_keys) == test_map
    assert stringify_keys(test_map) == test_map
  end

  test "split_path/1" do
    assert split_path("test/dir/filename.jpg") == {"test/dir", "filename.jpg"}
    assert split_path("filename.jpg") == {"", "filename.jpg"}
  end

  test "split_filename/1" do
    assert split_filename("filename.jpg") == {"filename", ".jpg"}
    assert split_filename("file name.jpg") == {"file name", ".jpg"}
    assert split_filename("filename") == {"filename", ""}
    assert split_filename("test/filename.jpg") == {"filename", ".jpg"}
  end

  test "change_basename/2" do
    assert change_basename("old_name.jpg", "new_name") == "new_name.jpg"
  end

  test "try_path/2" do
    assert try_path(%{a: %{b: %{c: :d}}}, [:a, :b, :c]) == :d
    assert try_path(%{a: %{b: %{c: :d}}}, [:a, :b, :d]) == nil
  end

  test "to_atom_map/1" do
    assert to_atom_map(%{"user" => "test", "avatar" => "hello"}) == %{
             user: "test",
             avatar: "hello"
           }
  end

  test "escape_current_url" do
    conn = %Plug.Conn{request_path: "/the-url/?want=it"}
    assert escape_current_url(conn) == "http%3A%2F%2Flocalhost%2Fthe-url%2F%3Fwant%3Dit"
  end

  test "escape_and_prefix_host" do
    conn = %Plug.Conn{request_path: "/"}

    assert escape_and_prefix_host(conn, "something") ==
             "http%3A%2F%2Flocalhost%2Fsomething"
  end

  test "render_title" do
    assert render_title(nil, "hello", nil) == "hello"
    assert render_title("// ", "hello", nil) == "// hello"
    assert render_title("// ", "hello", " //") == "// hello //"
    assert render_title(nil, "hello", " //") == "hello //"
    assert render_title("MyCompany", "MyCompany", nil) == "MyCompany"
    assert render_title(nil, "MyCompany", "MyCompany") == "MyCompany"
    assert render_title("MyCompany", "MyCompany", "MyCompany") == "MyCompanyMyCompanyMyCompany"
  end

  test "file_url" do
    assert file_url(%Files.File{
             filename: "some/path.jpg",
             config_target: "file:Brando.BlueprintTest.Project:pdf"
           }) == "/media/files/projects/some/path.jpg"

    assert file_url("test") == ""
  end

  test "add_cache_string" do
    assert add_cache_string(cache: nil) == ""
    assert add_cache_string(cache: "test") == "?test"
    assert add_cache_string(cache: ~N[2020-01-01 12:00:00]) == "?1577880000"
  end

  test "unique_filename/1" do
    filename = "testing.jpg"
    refute unique_filename(filename) == filename
  end

  test "get_deps_versions" do
    vs = get_deps_versions()

    assert List.first(vs).app == :brando
  end

  test "changeset_has_no_errors" do
    u1 = Factory.insert(:random_user)
    cs1 = Ecto.Changeset.change(u1)
    assert changeset_has_no_errors(cs1) == {:ok, cs1}
  end

  test "media_url/1" do
    assert media_url("test") == "/media/test"
    assert media_url(nil) == "/media"
  end

  test "active_path?/2" do
    conn = conn(:get, "/some/link")
    assert active_path?(conn, "/some/link") == true
    assert active_path?(conn, "/some/*") == true
    assert active_path?(conn, "/some/other/link") == false
    assert active_path?(conn, "/some/other/*") == false

    conn = conn(:get, "/some/link/that/is/really/long")
    assert active_path?(conn, "/some/*") == true
    assert active_path?(conn, "/some/test/*") == false
  end

  test "img_url/2" do
    img = %{
      path: "images/file.jpg",
      cdn: false,
      sizes: %{"thumb" => "images/thumb/file.jpg"}
    }

    broken_img = %{
      path: "images/file.jpg",
      cdn: false,
      sizes: nil
    }

    assert capture_io(:stderr, fn -> img_url(broken_img, :xlarge) end) =~
             "Wrong size key for img_url function."

    assert img_url(img, :thumb) == "images/thumb/file.jpg"
    assert img_url(nil, :thumb, default: "default.jpg", prefix: "prefix") == "default.jpg"
    assert img_url(nil, :thumb, default: "default.jpg") == "default.jpg"
    assert img_url("", :thumb, default: "default.jpg") == "default.jpg"

    assert img_url(img, :thumb, default: "default.jpg", prefix: "prefix") ==
             "prefix/images/thumb/file.jpg"

    assert img_url(img, :thumb, default: "default.jpg") == "images/thumb/file.jpg"
    assert img_url(img, "thumb", default: "default.jpg") == "images/thumb/file.jpg"
    assert img_url(img, :original) == "images/file.jpg"
    assert img_url(img, :original, prefix: "prefix") == "prefix/images/file.jpg"

    org_cfg = Brando.config(Brando.Images)

    cdn_cfg = %Brando.CDN.Config{
      enabled: true,
      media_url: "https://cdn.com"
    }

    put_test_env(Brando.Images, Keyword.put(org_cfg, :cdn, cdn_cfg))

    assert img_url(%{img | cdn: true}, :thumb, prefix: "prefix") ==
             "https://cdn.com/prefix/images/thumb/file.jpg"

    img_without_cdn = %{
      path: "images/file.jpg",
      cdn: true,
      config_target: "image:Brando.BlueprintTest.Project:cover",
      sizes: %{"thumb" => "images/thumb/file.jpg"}
    }

    img_with_cdn = %{
      path: "images/file.jpg",
      cdn: true,
      config_target: "image:Brando.BlueprintTest.Project:cover_cdn",
      sizes: %{"thumb" => "images/thumb/file.jpg"}
    }

    img_with_cdn_cfg_but_cdn_false = %{
      path: "images/file.jpg",
      cdn: false,
      config_target: "image:Brando.BlueprintTest.Project:cover_cdn",
      sizes: %{"thumb" => "images/thumb/file.jpg"}
    }

    assert img_url(img_without_cdn, :thumb, prefix: "prefix") ==
             "https://cdn.com/prefix/images/thumb/file.jpg"

    assert img_url(img_without_cdn, :original, prefix: "prefix") ==
             "https://cdn.com/prefix/images/file.jpg"

    assert img_url(img_with_cdn, :original, prefix: "prefix") ==
             "https://mycustomcdn.com/prefix/images/file.jpg"

    assert img_url(img_with_cdn, :thumb, prefix: "prefix") ==
             "https://mycustomcdn.com/prefix/images/thumb/file.jpg"

    assert img_url(img_with_cdn, :original) ==
             "https://mycustomcdn.com/images/file.jpg"

    assert img_url(img_with_cdn, :thumb) ==
             "https://mycustomcdn.com/images/thumb/file.jpg"

    assert img_url(img_with_cdn_cfg_but_cdn_false, :thumb, prefix: media_url()) ==
             "/media/images/thumb/file.jpg"

    assert img_url(img_with_cdn_cfg_but_cdn_false, :thumb) ==
             "images/thumb/file.jpg"

    assert capture_io(:stderr, fn -> img_url(img, :notasize, default: "default.jpg") end) =~
             "Wrong size key for img_url function."
  end

  test "img_url with :largest resolves to the largest configured size" do
    # Image with config_target pointing to a schema with custom sizes
    # The BlueprintTest.Project :cover asset has sizes:
    # micro=25, thumb=150x150, small=300x300, medium=500x500, large=700x700, xlarge=900x900
    img = %{
      path: "images/file.jpg",
      cdn: false,
      config_target: "image:Brando.BlueprintTest.Project:cover",
      sizes: %{
        "micro" => "images/micro/file.jpg",
        "thumb" => "images/thumb/file.jpg",
        "small" => "images/small/file.jpg",
        "medium" => "images/medium/file.jpg",
        "large" => "images/large/file.jpg",
        "xlarge" => "images/xlarge/file.jpg"
      }
    }

    assert img_url(img, :largest) == "images/xlarge/file.jpg"
  end

  defmodule BlurBlueprint do
    def __blueprint__, do: true

    # A low-quality placeholder cut at the full width, sorting before it
    def blur_cfg do
      %{
        sizes: %{
          "blur" => %{"size" => "3000x2000", "quality" => 1, "crop" => true},
          "wide" => %{"size" => "3000x2000", "quality" => 75, "crop" => true}
        }
      }
    end

    # Only the sizes :smallest leaves out
    def thumb_only_cfg do
      %{
        sizes: %{
          "micro" => %{"size" => "25", "quality" => 20},
          "thumb" => %{"size" => "400x400", "quality" => 65, "crop" => true}
        }
      }
    end
  end

  test "img_url with :largest prefers the better quality when widths tie" do
    img = %{
      path: "images/file.jpg",
      cdn: false,
      config_target: "image:#{inspect(BlurBlueprint)}:function:blur_cfg",
      sizes: %{
        "blur" => "images/blur/file.jpg",
        "wide" => "images/wide/file.jpg"
      }
    }

    assert img_url(img, :largest) == "images/wide/file.jpg"
  end

  test "img_url with :largest uses default config when config_target is nil" do
    # Default config has: micro=25, thumb=400x400, small=700, medium=1100, large=1700, xlarge=2100
    img = %{
      path: "images/file.jpg",
      cdn: false,
      config_target: nil,
      sizes: %{
        "micro" => "images/micro/file.jpg",
        "thumb" => "images/thumb/file.jpg",
        "small" => "images/small/file.jpg",
        "medium" => "images/medium/file.jpg",
        "large" => "images/large/file.jpg",
        "xlarge" => "images/xlarge/file.jpg"
      }
    }

    assert img_url(img, :largest) == "images/xlarge/file.jpg"
  end

  test "img_url with :largest on meta_image uses only meta trait sizes" do
    # Meta trait only defines: micro=25, thumb=400x400, xlarge=2400x1260
    # Should NOT include default sizes like small, medium, large
    img = %{
      path: "images/meta/file.jpg",
      cdn: false,
      config_target: "image:Brando.Pages.Page:meta_image",
      sizes: %{
        "micro" => "images/meta/micro/file.jpg",
        "thumb" => "images/meta/thumb/file.jpg",
        "xlarge" => "images/meta/xlarge/file.jpg"
      }
    }

    assert img_url(img, :largest) == "images/meta/xlarge/file.jpg"
  end

  test "img_url with :smallest resolves correctly" do
    # :smallest drops "thumb" and "micro", then picks the smallest remaining
    # Default config has: small=700, medium=1100, large=1700, xlarge=2100
    img = %{
      path: "images/file.jpg",
      cdn: false,
      config_target: nil,
      sizes: %{
        "micro" => "images/micro/file.jpg",
        "thumb" => "images/thumb/file.jpg",
        "small" => "images/small/file.jpg",
        "medium" => "images/medium/file.jpg",
        "large" => "images/large/file.jpg",
        "xlarge" => "images/xlarge/file.jpg"
      }
    }

    assert img_url(img, :smallest) == "images/small/file.jpg"
  end

  test "img_url with :smallest on meta_image resolves to xlarge (only non-thumb/micro size)" do
    img = %{
      path: "images/meta/file.jpg",
      cdn: false,
      config_target: "image:Brando.Pages.Page:meta_image",
      sizes: %{
        "micro" => "images/meta/micro/file.jpg",
        "thumb" => "images/meta/thumb/file.jpg",
        "xlarge" => "images/meta/xlarge/file.jpg"
      }
    }

    assert img_url(img, :smallest) == "images/meta/xlarge/file.jpg"
  end

  test "img_url with :smallest falls back to :largest when only thumb and micro are configured" do
    img = %{
      path: "images/file.jpg",
      cdn: false,
      config_target: "image:#{inspect(BlurBlueprint)}:function:thumb_only_cfg",
      sizes: %{
        "micro" => "images/micro/file.jpg",
        "thumb" => "images/thumb/file.jpg"
      }
    }

    assert img_url(img, :smallest) == "images/thumb/file.jpg"
  end

  test "asset config with custom sizes does not inherit default sizes" do
    # The meta_image trait defines only micro, thumb, xlarge
    # It should NOT have small, medium, large from the default config
    alias Brando.Blueprint.Assets

    cfg = Assets.__asset_opts__(Brando.Pages.Page, :meta_image) |> Map.get(:cfg)
    size_keys = Map.keys(cfg.sizes) |> Enum.sort()

    assert size_keys == ["micro", "thumb", "xlarge"]
    refute Map.has_key?(cfg.sizes, "small")
    refute Map.has_key?(cfg.sizes, "medium")
    refute Map.has_key?(cfg.sizes, "large")
  end

  test "asset config with custom sizes still inherits non-sizes defaults" do
    # Custom asset cfg should still get defaults like allowed_mimetypes merged
    alias Brando.Blueprint.Assets

    cfg = Assets.__asset_opts__(Brando.Pages.Page, :meta_image) |> Map.get(:cfg)

    # The meta trait overrides allowed_mimetypes to only jpeg and png
    assert cfg.allowed_mimetypes == ["image/jpeg", "image/png"]
    # But random_filename should be inherited/set
    assert cfg.random_filename == true
  end

  test "get_now" do
    now = get_now()
    assert is_bitstring(now)
    assert String.length(now) == 19
  end

  test "get_date_now" do
    now = get_date_now()
    assert is_bitstring(now)
    assert String.length(now) == 10
  end

  test "split_by" do
    records = [
      %{name: "John", on_call: false},
      %{name: "Alice", on_call: true},
      %{name: "Liza", on_call: true},
      %{name: "Karen", on_call: true}
    ]

    result = split_by(records, :on_call)
    assert length(result[false]) == 1
    assert length(result[true]) == 3
  end

  test "get_page_title" do
    assert get_page_title(%{assigns: %{language: "en", page_title: "Test"}}) ==
             "CompanyName | Test"

    assert get_page_title(%{assigns: %{language: "en"}}) == "CompanyName | Welcome!"

    # A language with no identity yet has no prefix.
    assert get_page_title(%{assigns: %{language: "xx", page_title: "Test"}}) == "Test"
  end

  test "host_and_media_url" do
    assert host_and_media_url() == "http://localhost/media"
  end

  test "https_url" do
    mock_conn = %{port: 80, scheme: "http", host: "brando.com", request_path: "/hello"}
    assert https_url(mock_conn) == "https://brando.com/hello"
  end

  test "human_spaced_number" do
    assert human_spaced_number("10000000") == "10 000 000"
    assert human_spaced_number(10_000_000) == "10 000 000"
  end

  test "human_time" do
    assert human_time(1_000_000_000) == "11 days"
    assert human_time(10_000_000) == "2 hours"
    assert human_time(100_000) == "1 mins"
    assert human_time(1000) == "1 secs"
  end

  test "human_size" do
    assert human_size(100_000_000) == "95 MB"
    assert human_size(1_000_000) == "976 kB"
    assert human_size(10_000) == "10 000 B"
  end

  test "helpers" do
    mock_conn = %{private: %{phoenix_router: BrandoIntegrationWeb.Router}}
    assert helpers(mock_conn) == BrandoIntegrationWeb.Router.Helpers
  end

  test "coerce_struct" do
    simple_map = %{
      "name" => "Test Name",
      "email" => "my@email.com"
    }

    simple_struct = coerce_struct(simple_map, Brando.Users.User)
    assert Map.get(simple_struct, :name) == "Test Name"
    assert Map.get(simple_struct, :email) == "my@email.com"

    assoc_map = %{
      "title" => "My title",
      "uri" => "my-title",
      "creator" => simple_map
    }

    assoc_struct = coerce_struct(assoc_map, Brando.Pages.Page)
    assert Map.get(assoc_struct, :title) == "My title"
    assert Map.get(assoc_struct, :uri) == "my-title"
    assert Map.get(assoc_struct.creator, :name) == "Test Name"
    assert Map.get(assoc_struct.creator, :email) == "my@email.com"

    type_map = %{
      "title" => "My title",
      "uri" => "my-title",
      "status" => "published"
    }

    type_struct = coerce_struct(type_map, Brando.Pages.Page)
    assert Map.get(type_struct, :status, :published)

    limited_struct = coerce_struct(type_map, Brando.Pages.Page, :take_keys)

    assert limited_struct == %{
             title: "My title",
             uri: "my-title",
             status: :published
           }
  end

  describe "loaded_assoc?/2" do
    test "returns true for loaded association" do
      assert loaded_assoc?(%{image: %{id: 1, path: "test.jpg"}}, :image)
    end

    test "returns false for nil association" do
      refute loaded_assoc?(%{image: nil}, :image)
    end

    test "returns false for NotLoaded association" do
      refute loaded_assoc?(
               %{
                 image: %Ecto.Association.NotLoaded{
                   __field__: :image,
                   __owner__: Brando.Images.Image,
                   __cardinality__: :one
                 }
               },
               :image
             )
    end

    test "returns false for missing key" do
      refute loaded_assoc?(%{}, :image)
    end
  end

  # `build_upload_key/2` decides whether an upload writes to the key it wants or
  # to a renamed one, and it decides on a `HEAD` against a live bucket. The
  # question that matters is not what it does when the bucket answers cleanly —
  # it is what it does when the bucket answers something it cannot read.
  #
  # Nothing in *this* tree calls it: it is public API on a library, and the
  # upload path it guards is a **downstream consumer's**. That is the reason
  # these tests exist rather than an in-repo integration test — there is no
  # in-repo caller to integrate with, and a consumer inherits whatever this
  # function decides.
  #
  # A 403 is the realistic case: a bucket without `s3:ListBucket` masks 404 as
  # 403, so "absent" and "forbidden" are indistinguishable on the wire. Treating
  # that as "free" writes new bytes underneath an existing asset's row. Treating
  # it as "taken" costs a suffix. Only `{:error, :not_found}` is definitive.
  describe "build_upload_key/2 and the overwrite guard" do
    @field_cfg %{
      upload_path: Path.join(["images", "site", "logo"]),
      cdn: %{
        enabled: true,
        bucket: "testbucket",
        s3: %Brando.CDN.S3Config{
          access_key_id: "TESTKEY",
          secret_access_key: "TESTSECRET",
          scheme: "https://",
          host: "ams3.digitaloceanspaces.com",
          region: "ams3"
        }
      }
    }

    @wanted_key "media/images/site/logo/logo.jpg"

    setup :verify_on_exit!

    test "an absent key is written to as-is" do
      expect(Brando.CDN.Client.Mock, :head_object, fn "testbucket", @wanted_key, _cfg ->
        {:error, :not_found}
      end)

      assert build_upload_key("logo.jpg", @field_cfg) == @wanted_key
    end

    test "an occupied key is renamed" do
      expect(Brando.CDN.Client.Mock, :head_object, fn _bucket, _key, _cfg ->
        {:ok, %{status_code: 200, headers: []}}
      end)

      assert build_upload_key("logo.jpg", @field_cfg) != @wanted_key
    end

    # `overwrite: true` means "write over whatever is there". Consulting the
    # bucket and then renaming on a hit is precisely the outcome the option
    # exists to prevent, so the bucket must not be consulted at all — and no
    # `expect` on the mock is what asserts that: any `head_object/3` from here
    # is an unexpected call and fails the test on its own.
    test "an occupied key is written to as-is when the config says overwrite" do
      cfg = Map.put(@field_cfg, :overwrite, true)

      assert build_upload_key("logo.jpg", cfg) == @wanted_key
    end

    test "a forced filename under overwrite keeps the forced name" do
      cfg = Map.merge(@field_cfg, %{overwrite: true, force_filename: "brand.jpg"})

      assert build_upload_key("logo.jpg", cfg) == "media/images/site/logo/brand.jpg"
    end

    test "a key the bucket will not answer for is renamed, not overwritten" do
      expect(Brando.CDN.Client.Mock, :head_object, fn _bucket, _key, _cfg ->
        {:error, {:http_error, 403, %{status_code: 403, body: ""}}}
      end)

      key = build_upload_key("logo.jpg", @field_cfg)

      refute key == @wanted_key
      assert key =~ ~r|^media/images/site/logo/logo-[a-z0-9]+\.jpg$|
    end
  end
end
