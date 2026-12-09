defmodule Brando.Sites.RedirectsTest do
  # Not async: it updates the seeded identity or SEO rows, which every test's
  # sandbox shares: two tests that update one at once wait on its lock, or deadlock
  use ExUnit.Case
  use Brando.ConnCase
  use BrandoIntegration.TestCase
  alias Brando.Sites
  alias Brando.Sites.Redirects
  @test_path ["test", "projects"]
  @seo_params %{
    "redirects" => [
      %{"from" => "/test/:slug", "to" => "/new/:slug", "code" => "302"},
      %{"from" => "/teststart", "to" => "/new/teststart", "code" => "301"},
      %{"from" => "/test-final$", "to" => "/new/test-final", "code" => "301"}
    ]
  }

  setup do
    preserve_cache(:seo)
    Brando.Cache.SEO.set()
    :ok
  end

  test "redirects" do
    assert Redirects.test_redirect(@test_path, "en") == {:error, {:redirects, :no_match}}
    {:ok, seo} = Brando.Sites.get_seo(%{matches: %{language: "en"}})
    Sites.update_seo(seo, @seo_params, :system)

    assert Redirects.test_redirect(@test_path, "en") == {:ok, {:redirect, {"/new/projects", 302}}}

    assert Redirects.test_redirect(["something", "teststart"], "en") ==
             {:error, {:redirects, :no_match}}

    assert Redirects.test_redirect(["teststart"], "en") ==
             {:ok, {:redirect, {"/new/teststart", 301}}}

    assert Redirects.test_redirect(["teststart", "more"], "en") ==
             {:ok, {:redirect, {"/new/teststart", 301}}}

    assert Redirects.test_redirect(["test-final"], "en") ==
             {:ok, {:redirect, {"/new/test-final", 301}}}

    assert Redirects.test_redirect(["test-final", "more"], "en") ==
             {:error, {:redirects, :no_match}}
  end

  test "confirmed permalinks match the exact literal path and refresh the cache" do
    proposal = %{from: "/old.v1/:literal", to: "/new", language: "en"}
    assert {:ok, _} = Redirects.create_permalink_redirect(proposal, :system)
    assert Redirects.test_redirect(["old.v1", ":literal"], "en") == {:ok, {:redirect, {"/new", 301}}}
    assert Redirects.test_redirect(["oldXv1", ":literal"], "en") == {:error, {:redirects, :no_match}}
    assert Redirects.test_redirect(["old.v1", "anything"], "en") == {:error, {:redirects, :no_match}}
    assert Redirects.test_redirect(["old.v1", ":literal", "child"], "en") == {:error, {:redirects, :no_match}}
    assert Redirects.test_redirect(["old.v1", ":literal"], "no") == {:error, {:redirects, :no_match}}
  end

  test "preserves unrelated rules and replaces duplicate sources" do
    {:ok, seo} = Sites.get_seo(%{matches: %{language: "en"}})
    assert {:ok, _} = Sites.update_seo(seo, @seo_params, :system)
    proposal = %{from: "/old", to: "/new", language: "en"}
    assert {:ok, _} = Redirects.create_permalink_redirect(proposal, :system)
    assert {:ok, seo} = Redirects.create_permalink_redirect(%{proposal | to: "/newer"}, :system)
    assert length(seo.redirects) == 4
    assert Redirects.test_redirect(["old"], "en") == {:ok, {:redirect, {"/newer", 301}}}
    assert Redirects.test_redirect(@test_path, "en") == {:ok, {:redirect, {"/new/projects", 302}}}
  end

  test "successive renames avoid redirect chains and renaming back avoids a loop" do
    assert {:ok, _} = Redirects.create_permalink_redirect(%{from: "/a", to: "/b", language: "en"}, :system)
    assert {:ok, _} = Redirects.create_permalink_redirect(%{from: "/b", to: "/c", language: "en"}, :system)
    assert Redirects.test_redirect(["a"], "en") == {:ok, {:redirect, {"/c", 301}}}
    assert {:ok, _} = Redirects.create_permalink_redirect(%{from: "/c", to: "/a", language: "en"}, :system)
    assert Redirects.test_redirect(["a"], "en") == {:error, {:redirects, :no_match}}
    assert Redirects.test_redirect(["b"], "en") == {:ok, {:redirect, {"/a", 301}}}
    assert Redirects.test_redirect(["c"], "en") == {:ok, {:redirect, {"/a", 301}}}
  end

  test "reports missing SEO settings without creating a redirect in another language" do
    assert {:error, :seo_not_found} =
             Redirects.create_permalink_redirect(%{from: "/old", to: "/new", language: "no"}, :system)
  end

  test "cleanup removes only the exact destination rule and refreshes the cache" do
    {:ok, seo} = Sites.get_seo(%{matches: %{language: "en"}})
    assert {:ok, _} = Sites.update_seo(seo, @seo_params, :system)

    assert {:ok, _} =
             Redirects.create_permalink_redirect(%{from: "/old.v1/:literal", to: "/new", language: "en"}, :system)

    assert {:ok, seo} = Redirects.delete_permalink_redirect("https://example.com/old.v1/:literal", "en", :system)
    assert length(seo.redirects) == 3
    assert Redirects.test_redirect(["old.v1", ":literal"], "en") == {:error, {:redirects, :no_match}}
    assert Redirects.test_redirect(@test_path, "en") == {:ok, {:redirect, {"/new/projects", 302}}}

    assert {:ok, unchanged} = Redirects.delete_permalink_redirect("/test/projects", "en", :system)
    assert unchanged.redirects == seo.redirects
    assert {:ok, nil} = Redirects.delete_permalink_redirect("/new", "no", :system)
  end

  describe "a redirect's pattern" do
    test "must compile to be saved" do
      {:ok, seo} = Sites.get_seo(%{matches: %{language: "en"}})

      assert {:error, changeset} =
               Sites.update_seo(
                 seo,
                 %{"redirects" => [%{"from" => "/blog(/moved", "to" => "/x", "code" => "301"}]},
                 :system
               )

      assert %{redirects: [%{from: [_]}]} = Ecto.Changeset.traverse_errors(changeset, fn {message, _} -> message end)
      assert Redirects.compile("/blog/:slug") |> elem(0) == :ok
      assert Redirects.compile("/blog(/moved") == :error
    end

    # Rules saved before `from` was checked
    test "that does not compile matches nothing, and the others still match" do
      {:ok, seo} = Sites.get_seo(%{matches: %{language: "en"}})

      redirects = [
        %Brando.Sites.Redirect{from: "/blog(/moved-page", to: "/en/moved-page", code: 301},
        %Brando.Sites.Redirect{from: "/teststart", to: "/new/teststart", code: 301}
      ]

      {:ok, _} =
        seo |> Ecto.Changeset.change() |> Ecto.Changeset.put_embed(:redirects, redirects) |> Sites.update_seo(:system)

      Brando.Cache.SEO.set()

      assert Redirects.test_redirect(["nothing-here"], "en") == {:error, {:redirects, :no_match}}
      assert Redirects.test_redirect(["teststart"], "en") == {:ok, {:redirect, {"/new/teststart", 301}}}
    end
  end

  # The 404 log keeps the first 1000 characters of a URL
  test "a 404 the log cut short becomes a rule for every path it begins" do
    short = "/old"
    assert Redirects.not_found_source(short) == "/old$"

    long = "/" <> String.duplicate("a", Brando.Sites.FourOhFour.max_url_length() - 1)
    assert String.length(long) == Brando.Sites.FourOhFour.max_url_length()
    assert Redirects.not_found_source(long) == Redirects.exact_source(long) |> String.trim_trailing("$")
  end

  test "a 404 the log cut short after a $ still compiles, and matches the paths it begins" do
    long = "/" <> String.duplicate("a", Brando.Sites.FourOhFour.max_url_length() - 2) <> "$"

    source = Redirects.not_found_source(long)
    assert source == Redirects.exact_source(long) |> String.replace_suffix("$", "")

    assert {:ok, regex} = Redirects.compile(source)
    assert Regex.match?(regex, long <> "more")
  end
end
