defmodule Mix.Tasks.Brando.Migrate55SubformControlsTest do
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :swoosh)
  use ExUnit.Case, async: false

  import Igniter.Test

  alias Mix.Tasks.Brando.Migrate55

  @formatter """
  [
    inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
    locals_without_parens: [
      trait: 1, identifier: 1, data_layer: 1, attribute: 2, attribute: 3, relation: 2, relation: 3,
      input: 2, input: 3, inputs_for: 1, inputs_for: 2, cardinality: 1, style: 1, component: 1
    ]
  ]
  """

  @product_path "lib/koi/shop/product.ex"
  @link_path "lib/koi/shop/link.ex"
  @item_path "lib/koi/shop/item.ex"

  @link """
  defmodule Koi.Shop.Link do
    use Brando.Blueprint,
      application: "Koi",
      domain: "Shop",
      schema: "Link",
      singular: "link",
      plural: "links"

    trait Brando.Trait.Sequenced

    attributes do
      attribute :url, :string
    end
  end
  """

  @item """
  defmodule Koi.Shop.Item do
    use Brando.Blueprint,
      application: "Koi",
      domain: "Shop",
      schema: "Item",
      singular: "item",
      plural: "items"

    data_layer :embedded

    attributes do
      attribute :title, :string
    end
  end
  """

  defp product(relations, subforms) do
    """
    defmodule Koi.Shop.Product do
      use Brando.Blueprint,
        application: "Koi",
        domain: "Shop",
        schema: "Product",
        singular: "product",
        plural: "products"

      alias Koi.Shop.Link

      relations do
    #{indent(relations, 4)}
      end

      forms do
        form do
          tab "Content" do
            fieldset do
    #{indent(subforms, 10)}
            end
          end
        end
      end
    end
    """
  end

  defp indent(text, columns) do
    text
    |> String.trim_trailing()
    |> String.split("\n")
    |> Enum.map_join("\n", fn
      "" -> ""
      line -> String.duplicate(" ", columns) <> line
    end)
  end

  defp many(name, extra \\ "") do
    """
    inputs_for :#{name} do
      cardinality :many
    #{extra}  input :title, :text
    end
    """
  end

  test "adds both options to a bare has_many with cast: true, and a second run changes nothing" do
    igniter =
      migrate(%{
        @product_path =>
          product("relation :links, :has_many, module: Link, cast: true, on_replace: :delete", many(:links)),
        @link_path => @link
      })

    # Igniter formats the files it changes, here over several lines.
    assert source(igniter, @product_path) =~
             ~r/relation :links, :has_many,\s+module: Link,\s+cast: true,\s+on_replace: :delete,\s+sort_param: :sort_links_ids,\s+drop_param: :drop_links_ids\n/

    assert_has_notice(
      igniter,
      &(&1 =~ "#{@product_path}:12: relation :links, sort_param: :sort_links_ids, drop_param: :drop_links_ids")
    )

    refute Enum.any?(igniter.warnings, &(&1 =~ "relation :links"))

    rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate55.igniter()
    assert_unchanged(rerun, @product_path)
    refute Enum.any?(rerun.notices, &(&1 =~ "relation :links"))
  end

  test "adds only drop_param beside a sort_param" do
    relation = "relation :links, :has_many, module: Link, cast: true, sort_param: :sort_rows"
    igniter = migrate(%{@product_path => product(relation, many(:links)), @link_path => @link})

    assert source(igniter, @product_path) =~ ~r/sort_param: :sort_rows,\s+drop_param: :drop_links_ids\n/
    refute source(igniter, @product_path) =~ "sort_links_ids"
  end

  test "adds the options to an embeds_many, inside its brackets" do
    igniter =
      migrate(%{
        @product_path => product("relation :items, :embeds_many, [module: Koi.Shop.Item]", many(:items)),
        @item_path => @item
      })

    assert source(igniter, @product_path) =~
             ~r/relation :items, :embeds_many,\s+\[?module: Koi.Shop.Item,\s+sort_param: :sort_items_ids,\s+drop_param: :drop_items_ids\]?\n/
  end

  test "puts the options on lines of their own after options given one per line" do
    relation = """
    relation :links, :has_many,
      module: Link,
      # The product's links
      cast: true
    """

    igniter = migrate(%{@product_path => product(relation, many(:links)), @link_path => @link})

    assert source(igniter, @product_path) =~ """
               relation :links, :has_many,
                 module: Link,
                 # The product's links
                 cast: true,
                 sort_param: :sort_links_ids,
                 drop_param: :drop_links_ids
           """
  end

  test "leaves transformer and custom component subforms, uncast has_many and complete relations alone" do
    relations = """
    relation :covers, :has_many, module: Link, cast: true
    relation :vars, :has_many, module: Link, cast: true
    relation :notes, :has_many, module: Link
    relation :links, :has_many, module: Link, cast: true, sort_param: :order, drop_param: :drop
    """

    subforms =
      Enum.join(
        [
          many(:covers, "  style {:transformer, :cover}\n"),
          many(:vars, "  component :page_vars\n"),
          many(:notes),
          many(:links)
        ],
        "\n"
      )

    files = %{@product_path => product(relations, subforms), @link_path => @link}
    igniter = migrate(files)

    assert_unchanged(igniter, @product_path)
    refute Enum.any?(igniter.notices ++ igniter.warnings, &(&1 =~ "drag handle"))
  end

  test "lists a relation whose options it cannot read, with the line to add" do
    relations = """
    @link_options [module: Link, cast: true]
    relation :links, :has_many, @link_options
    """

    igniter = migrate(%{@product_path => product(relations, many(:links)), @link_path => @link})

    assert_unchanged(igniter, @product_path)

    assert_has_warning(
      igniter,
      &(&1 =~ "#{@product_path}:13: relation :links, sort_param: :sort_links_ids, drop_param: :drop_links_ids")
    )
  end

  test "lists a subform whose relation a macro declares" do
    igniter = migrate(%{@product_path => product("link_relations()", many(:links)), @link_path => @link})

    assert_unchanged(igniter, @product_path)

    assert_has_warning(
      igniter,
      &(&1 =~ "#{@product_path}: Koi.Shop.Product declares no `relation :links`" and
          &1 =~ "sort_param: :sort_links_ids, drop_param: :drop_links_ids")
    )
  end

  test "lists a has_many whose related Blueprint is not Sequenced, which a reorder needs" do
    link = String.replace(@link, "  trait Brando.Trait.Sequenced\n\n", "")

    igniter =
      migrate(%{
        @product_path => product("relation :links, :has_many, module: Link, cast: true", many(:links)),
        @link_path => link
      })

    assert source(igniter, @product_path) =~ "sort_param: :sort_links_ids"
    assert_has_warning(igniter, &(&1 =~ "#{@product_path}:12: relation :links: Koi.Shop.Link is not Sequenced"))
  end

  test "reads trait :sequenced as Sequenced" do
    link = String.replace(@link, "trait Brando.Trait.Sequenced", "trait :sequenced")

    igniter =
      migrate(%{
        @product_path =>
          product("relation :links, :has_many, module: Link, cast: true, on_replace: :delete", many(:links)),
        @link_path => link
      })

    refute Enum.any?(igniter.warnings, &(&1 =~ "relation :links"))
  end

  test "lists a has_many whose related Blueprint's source it cannot find" do
    igniter =
      migrate(%{@product_path => product("relation :links, :has_many, module: Link, cast: true", many(:links))})

    assert_has_warning(igniter, &(&1 =~ "relation :links: the task cannot find the source of Koi.Shop.Link"))
  end

  defp holder(module, relation, subform) do
    """
    defmodule #{module} do
      use Brando.Blueprint,
        application: "Koi",
        domain: "Shop",
        schema: "#{module |> String.split(".") |> List.last()}",
        singular: "holder",
        plural: "holders"

      relations do
        #{relation}
      end

      forms do
        form do
          tab "Content" do
            fieldset do
    #{indent(subform, 10)}
            end
          end
        end
      end
    end
    """
  end

  test "edits every Blueprint in a file that holds two" do
    shop =
      holder("Koi.Shop.Alpha", "relation :items, :embeds_many, module: Koi.Shop.Item", many(:items)) <>
        "\n" <> holder("Koi.Shop.Beta", "relation :parts, :embeds_many, module: Koi.Shop.Item", many(:parts))

    igniter = migrate(%{"lib/koi/shop.ex" => shop, @item_path => @item})
    content = source(igniter, "lib/koi/shop.ex")

    assert content =~ ~r/relation :items, :embeds_many,\s+module: Koi.Shop.Item,\s+sort_param: :sort_items_ids/
    assert content =~ ~r/relation :parts, :embeds_many,\s+module: Koi.Shop.Item,\s+sort_param: :sort_parts_ids/
    refute Enum.any?(igniter.warnings, &(&1 =~ "could not edit"))
  end

  test "edits every Blueprint in a file that holds three, one nested in another" do
    nested =
      "relation :parts, :embeds_many, module: Koi.Shop.Item"
      |> then(&holder("Beta", &1, many(:parts)))
      |> indent(2)

    alpha =
      "Koi.Shop.Alpha"
      |> holder("relation :items, :embeds_many, module: Koi.Shop.Item", many(:items))
      |> String.replace("  relations do", nested <> "\n\n  relations do", global: false)

    shop =
      alpha <> "\n" <> holder("Koi.Shop.Gamma", "relation :rows, :embeds_many, module: Koi.Shop.Item", many(:rows))

    igniter = migrate(%{"lib/koi/shop.ex" => shop, @item_path => @item})
    content = source(igniter, "lib/koi/shop.ex")

    for name <- ~w(items parts rows) do
      assert content =~
               ~r/relation :#{name}, :embeds_many,\s+module: Koi.Shop.Item,\s+sort_param: :sort_#{name}_ids,\s+drop_param: :drop_#{name}_ids/
    end

    assert_has_notice(igniter, &(&1 =~ "relation :rows" and &1 =~ "relation :parts" and &1 =~ "relation :items"))
    refute Enum.any?(igniter.warnings, &(&1 =~ "could not edit"))
  end

  test "lists a has_many whose removed rows would raise, and not one that deletes them" do
    relations = """
    relation :links, :has_many, module: Link, cast: true
    relation :pages, :has_many, module: Link, cast: true, on_replace: :delete
    relation :items, :embeds_many, module: Koi.Shop.Item
    """

    subforms = Enum.map_join([many(:links), many(:pages), many(:items)], "\n", & &1)
    igniter = migrate(%{@product_path => product(relations, subforms), @link_path => @link, @item_path => @item})

    assert source(igniter, @product_path) =~ "drop_param: :drop_links_ids"

    assert_has_warning(
      igniter,
      &(&1 =~ "on_replace: :delete" and &1 =~ "#{@product_path}:12: relation :links" and
          not (&1 =~ "relation :pages") and not (&1 =~ "relation :items"))
    )
  end

  test "lists a relation whose cast: is not a literal, and changes nothing" do
    relations = """
    @cast_links true
    relation :links, :has_many, module: Link, cast: @cast_links
    """

    igniter = migrate(%{@product_path => product(relations, many(:links)), @link_path => @link})

    assert_unchanged(igniter, @product_path)

    assert_has_warning(
      igniter,
      &(&1 =~ "#{@product_path}:13: relation :links, sort_param: :sort_links_ids, drop_param: :drop_links_ids")
    )
  end

  test "lists a subform whose style is not a literal, and changes nothing" do
    relations = """
    @cover_style {:transformer, :cover}
    relation :covers, :has_many, module: Link, cast: true
    """

    igniter =
      migrate(%{
        @product_path => product(relations, many(:covers, "  style @cover_style\n")),
        @link_path => @link
      })

    assert_unchanged(igniter, @product_path)

    assert_has_warning(
      igniter,
      &(&1 =~ "inputs_for :covers" and
          &1 =~ "#{@product_path}:13: relation :covers, sort_param: :sort_covers_ids, drop_param: :drop_covers_ids")
    )
  end

  test "lists an unsequenced has_many that already has a sort_param" do
    link = String.replace(@link, "  trait Brando.Trait.Sequenced\n\n", "")
    relation = "relation :links, :has_many, module: Link, cast: true, sort_param: :sort_rows"

    igniter = migrate(%{@product_path => product(relation, many(:links)), @link_path => link})

    assert_has_warning(igniter, &(&1 =~ "#{@product_path}:12: relation :links: Koi.Shop.Link is not Sequenced"))
  end

  defp migrate(files) do
    [app_name: :koi, files: Map.put(files, ".formatter.exs", @formatter)]
    |> test_project()
    |> include_test_files()
    |> Migrate55.igniter()
  end

  defp source(igniter, path), do: igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)

  defp include_test_files(igniter) do
    igniter.assigns.test_files
    |> Map.keys()
    |> Enum.reduce(igniter, &Igniter.include_existing_file(&2, &1))
  end
end
