defmodule BrandoAdmin.Components.Form.RecoveryAccessTest do
  # What an editor may have of unsaved work kept for them, by the rights and
  # the form there are now. The live tests reach the same rules through the
  # panel; here each is asked by itself.
  use ExUnit.Case, async: true

  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleQuote
  alias BrandoAdmin.Components.Form.RecoveryAccess
  alias BrandoAdmin.Components.Form.SharedText.Inputs

  @editor %{write?: true, superuser?: false, protected: [], roles: nil, publish?: true, schedule?: true}
  @superuser %{@editor | superuser?: true}

  defp member(form, access \\ @editor, opts \\ []) do
    entry = %Article{id: 1, title: "Stored", language: :en, quotes: [%ArticleQuote{id: "q1", text: "One"}]}
    blueprint = Article.__form__(form)
    socket = %{assigns: %{entry: entry, form_blueprint: blueprint}}
    source = Article.changeset(entry, opts[:params] || %{}, %{id: 1})

    Inputs.authorize(
      %{
        entry: entry,
        form: blueprint,
        frontend: opts[:frontend],
        user: %{id: 1},
        operations: %{},
        fields: Inputs.describe(socket)
      },
      Phoenix.Component.to_form(source, []),
      access
    )
  end

  defp field(member, name, value, actions \\ []), do: RecoveryAccess.allowed?(member, [name], %{name => value}, actions)

  describe "an edit" do
    test "of an input the form has open is there, and of a locked one only for who may change it" do
      assert field(member(:no_blocks), "title", "New")
      refute field(member(:no_blocks), "subtitle", "New")
      assert field(member(:no_blocks, @superuser), "subtitle", "New")
    end

    test "of an input this form lacks is there only as the editor's own action" do
      refute field(member(:no_blocks), "year", 2025)
      refute field(member(:no_blocks), "subtitle", "New", ["subtitle"])
      assert field(member(:no_blocks), "year", 2025, ["year"])
      refute field(member(:no_blocks), "no_such_field", "New", ["no_such_field"])
    end

    test "with a value the editor may no longer give is not there" do
      published = &field(member(:locked_slug, &1), "status", "published")
      assert published.(@editor)
      refute published.(%{@editor | publish?: false})
      assert field(member(:locked_slug, %{@editor | publish?: false}), "status", "draft")
    end

    test "in a row follows the row's own inputs" do
      leaf = &["rows", "leaf", "quotes", "id-q1", &1]
      allowed? = &RecoveryAccess.allowed?(member(:superuser_rows, &1), leaf.(&2), %{&2 => "x"})

      assert allowed?.(@editor, "text")
      refute allowed?.(@editor, "credit")
      assert allowed?.(@superuser, "credit")
      refute allowed?.(@superuser, "no_such_column")
    end

    test "of the rows of a list this form lacks is not there" do
      add = ["rows", "member", "quotes", "new-1"]
      move = ["rows", "order", "quotes"]

      assert RecoveryAccess.allowed?(member(:superuser_rows), add, %{"op" => "add"})
      assert RecoveryAccess.allowed?(member(:superuser_rows), move, %{"moves" => []})
      refute RecoveryAccess.allowed?(member(:no_blocks), add, %{"op" => "add"})
      refute RecoveryAccess.allowed?(member(:no_blocks), move, %{"moves" => []})
      refute RecoveryAccess.allowed?(member(:superuser_rows), ["rows", "member", "no_such_list", "new-1"], %{})
    end

    test "of a block is there in a form with the block's field" do
      block = ["blocks", "notes", "uid"]
      assert RecoveryAccess.allowed?(member(:notes), block, %{})
      refute RecoveryAccess.allowed?(member(:default), block, %{})
      refute RecoveryAccess.allowed?(member(:notes, @editor, frontend: %{input: :title}), block, %{})
    end
  end

  describe "what was typed" do
    defp typed(member, address, value), do: RecoveryAccess.typed?(member, address, value, [])

    test "in an input that a condition hides by now may be kept, though it isn't there" do
      hidden = member(:partial, @editor, params: %{"featured" => "false"})
      refute field(hidden, "subtitle", "New")
      assert typed(hidden, ["subtitle"], %{"subtitle" => "New"})
    end

    test "in a locked input, or as markup its rich text refuses, may not" do
      refute typed(member(:no_blocks), ["subtitle"], %{"subtitle" => "New"})
      quote = ["rows", "leaf", "quotes", "id-q1", "text"]
      assert typed(member(:rich_quotes), quote, %{"text" => "<p>New</p>"})
      refute typed(member(:rich_quotes), quote, %{"text" => ~s(<p onclick="example">New</p>)})
    end

    test "in a block on the site may, and in an entry's field there not in a block" do
      block = ["blocks", "notes", "uid"]
      refute RecoveryAccess.allowed?(member(:notes, @editor, frontend: %{target: "uid"}), block, %{})
      assert typed(member(:notes, @editor, frontend: %{target: "uid"}), block, %{})
      refute typed(member(:notes, @editor, frontend: %{input: :title}), block, %{})
    end
  end

  describe "a whole copy" do
    test "keeps what the editor may have now, and leaves out the rest" do
      payload = %{
        "main" => %{"title" => "New", "subtitle" => "Locked", "language" => "en", "secret_token" => "kept as it was"},
        "blocks" => %{"blocks" => [%{}], "notes" => [%{}]},
        "transformers" => %{"items" => [%{}]},
        "modules" => %{"local:1" => %{}}
      }

      assert RecoveryAccess.payload(member(:no_blocks), payload) == %{
               "main" => %{"title" => "New", "language" => "en", "secret_token" => "kept as it was"},
               "blocks" => %{},
               "transformers" => %{},
               "modules" => %{"local:1" => %{}}
             }
    end

    test "leaves out the locked values of its rows" do
      payload = %{"main" => %{"quotes" => [%{"id" => "q1", "text" => "New", "credit" => "Locked"}]}, "blocks" => %{}}

      allowed = RecoveryAccess.payload(member(:superuser_rows), payload)
      assert allowed["main"]["quotes"] == [%{"id" => "q1", "text" => "New"}]
      assert RecoveryAccess.payload(member(:superuser_rows, @superuser), payload) == payload
    end
  end
end
