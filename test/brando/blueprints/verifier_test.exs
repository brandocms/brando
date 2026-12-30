defmodule Brando.Blueprint.VerifierTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO, only: [capture_io: 2]

  defmodule MediaItem do
    use Brando.Blueprint,
      application: "Brando",
      domain: "VerifierTest",
      schema: "MediaItem",
      singular: "media_item",
      plural: "media_items",
      gettext_module: Brando.Gettext

    attributes do
      attribute :title, :string
    end

    assets do
      asset :cover, :image, cfg: :default
      asset :video, :video, cfg: :default
      asset :document, :file, cfg: :default
    end
  end

  test "rejects malformed unique options at compile time" do
    assert_raise Spark.Error.DslError, ~r/`:unique` must be a boolean or keyword list/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, unique: "yes"
          end
        end
      )
    end
  end

  test "rejects a bare array type before Ecto schema generation" do
    assert_raise Spark.Error.DslError, ~r/bare.*array.*invalid/i, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :tags, :array
          end
        end
      )
    end
  end

  test "maps Blueprint UUID and timestamp attributes to valid Ecto types" do
    module =
      compile_blueprint(
        quote do
          attributes do
            attribute :external_id, :uuid
            attribute :published_at, :timestamp
          end
        end
      )

    assert module.__schema__(:type, :external_id) == Ecto.UUID
    assert module.__schema__(:type, :published_at) == :naive_datetime
  end

  test "maps scalar and array enum declarations to their configured Ecto storage types" do
    module =
      compile_blueprint(
        quote do
          attributes do
            attribute :visibility, :enum, values: [public: "public", private: "private"], default: :private
            attribute :priority, Ecto.Enum, values: [low: 1, high: 2], default: :low
            attribute :formats, {:array, :enum}, values: [:jpg, :png], default: [:jpg]
          end
        end
      )

    assert module.__schema__(:type, :visibility) |> Ecto.Type.type() == :string
    assert module.__schema__(:type, :priority) |> Ecto.Type.type() == :integer
    assert module.__schema__(:type, :formats) |> Ecto.Type.type() == {:array, :string}
    assert Ecto.Enum.values(module, :formats) == [:jpg, :png]

    assert struct(module) |> Map.take([:visibility, :priority, :formats]) == %{
             visibility: :private,
             priority: :low,
             formats: [:jpg]
           }
  end

  test "built-in type aliases preserve custom casting and module declarations" do
    module =
      compile_blueprint(
        quote do
          attributes do
            attribute :aliases, :string_list, default: []
            attribute :module_aliases, Brando.Type.StringList, default: []
            attribute :description, :i18n_string
            attribute :module_description, Brando.Type.I18nString
          end
        end
      )

    for field <- [:aliases, :module_aliases] do
      assert module.__schema__(:type, field) == Brando.Type.StringList

      for input <- [
            [" first ", "", "second"],
            " first, ,second ",
            %{"10" => "second", "2" => " first ", "3" => ""}
          ] do
        changeset = module.changeset(struct(module), %{field => input})
        assert changeset.valid?
        assert Ecto.Changeset.get_field(changeset, field) == ["first", "second"]
      end

      changeset = module.changeset(struct(module, [{field, ["old"]}]), %{field => []})
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, field) == []
    end

    for field <- [:description, :module_description] do
      assert module.__schema__(:type, field) == Brando.Type.I18nString
      translations = %{"en" => "Description", "no" => "Beskrivelse"}
      changeset = module.changeset(struct(module), %{field => translations})
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, field) == translations
    end
  end

  test "the string-list alias keeps the module's migration storage and dumped defaults" do
    [alias_schema, module_schema] =
      for type <- [:string_list, Brando.Type.StringList] do
        module =
          compile_blueprint(
            quote do
              attributes do
                attribute :aliases, unquote(type), default: [" first ", "", "second"], null: false
              end
            end
          )

        Brando.Blueprint.Migrations.Schema.build(module)
      end

    assert alias_schema == module_schema
    assert [column] = alias_schema.columns
    assert column.type == {:array, :string}
    assert column.opts == %{default: ["first", "second"], null: false}
    assert {:ok, diff} = Brando.Blueprint.Migrations.Diff.compare(alias_schema, module_schema)
    assert Brando.Blueprint.Migrations.Diff.empty?(diff)
  end

  test "keeps migration-only column options out of Ecto schema field options" do
    module =
      compile_blueprint(
        quote do
          attributes do
            attribute :amount, :decimal, null: false, precision: 12, scale: 4
          end

          relations do
            relation :owner, :belongs_to, module: unquote(MediaItem), null: false
          end
        end
      )

    assert module.__schema__(:type, :amount) == :decimal
    assert module.__schema__(:type, :owner_id) == :id
  end

  test "rejects malformed and misplaced attribute field options contextually" do
    invalid_declarations = [
      {quote(do: attribute(:title, :string, requried: true)), ~r/unsupported options \[:requried\]/},
      {quote(do: attribute(:title, :string, null: :no)), ~r/`:null` must be a boolean/},
      {quote(do: attribute(:title, :string, precision: 12)), ~r/only valid for decimal attributes/},
      {quote(do: attribute(:amount, :decimal, scale: 2)), ~r/`:scale` requires `:precision`/},
      {quote(do: attribute(:amount, :decimal, precision: 2, scale: 3)), ~r/exceeds `:precision`/},
      {quote(do: attribute(:status, :enum, values: [])), ~r/`:values` must be a non-empty/},
      {quote(do: attribute(:status, :enum, values: [:one, :one])), ~r/`:values` must be a non-empty/},
      {quote(do: attribute(:status, :enum, values: [one: 1, two: "2"])), ~r/`:values` must be a non-empty/},
      {quote(do: attribute(:status, :enum, values: [:one], embed_as: :atoms)), ~r/`:embed_as` must be/},
      {quote(do: attribute(:title, :string, values: [:one])), ~r/unsupported options \[:values\]/},
      {quote(do: attribute(:title, :string, writable: :sometimes)), ~r/`:writable` must be/},
      {quote(do: attribute(:inserted_at, :datetime, null: false)), ~r/timestamp attributes do not support/},
      {quote(do: attribute(:scratch, :string, virtual: true, null: false)), ~r/virtual attributes do not support/},
      {quote(do: attribute(:id, :integer, primary_key: true)), ~r/unsupported options \[:primary_key\]/}
    ]

    for {declaration, message} <- invalid_declarations do
      assert_raise Spark.Error.DslError, message, fn ->
        compile_blueprint(
          quote do
            attributes do
              unquote(declaration)
            end
          end
        )
      end
    end
  end

  test "rejects malformed language configuration before Ecto enum initialization" do
    assert_raise Spark.Error.DslError, ~r/language attribute `:languages` must be a list/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :language, :language, languages: [[value: "en"]]
          end
        end
      )
    end
  end

  test "rejects unsupported constraints at compile time" do
    assert_raise Spark.Error.DslError, ~r/unsupported options \[:minimum\]/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, constraints: [minimum: 2]
          end
        end
      )
    end
  end

  test "accepts cross-field constraints on attributes and assets" do
    # The verifier runs during compilation, so compiling at all is the assertion.
    module =
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, constraints: [one_of: [:title, :subtitle], one_of_message: "need one"]

            attribute :subtitle, :string
          end

          assets do
            asset :cover, :image,
              constraints: [
                exactly_one_of: [:cover, :clip],
                check: [one_media_type: "image or video"]
              ],
              cfg: :default

            asset :clip, :video, cfg: :default
          end
        end
      )

    assert module.__schema__(:type, :cover_id) == :id
  end

  test "rejects a typo in an asset constraint at compile time" do
    # Assets run through constraint verification, so a typo here fails
    # compilation rather than raising from the changeset.
    assert_raise Spark.Error.DslError, ~r/unsupported options \[:one_off\]/, fn ->
      compile_blueprint(
        quote do
          assets do
            asset :cover, :image, constraints: [one_off: [:cover]], cfg: :default
          end
        end
      )
    end
  end

  test "rejects length constraints on assets, which have no length" do
    assert_raise Spark.Error.DslError, ~r/unsupported options \[:min_length\]/, fn ->
      compile_blueprint(
        quote do
          assets do
            asset :cover, :image, constraints: [min_length: 2], cfg: :default
          end
        end
      )
    end
  end

  test "rejects malformed constraint values" do
    assert_raise Spark.Error.DslError, ~r/unsupported value/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, constraints: [one_of: "not a list"]
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/unsupported value/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, constraints: [check: [bad_message: :not_a_string]]
          end
        end
      )
    end
  end

  test "accepts format_message beside format" do
    module =
      compile_blueprint(
        quote do
          attributes do
            attribute :tagline, :string, constraints: [format: ~r/\.\z/, format_message: "ends with a full stop"]
          end
        end
      )

    assert module.__schema__(:type, :tagline) == :string
  end

  test "rejects format_message without format" do
    assert_raise Spark.Error.DslError, ~r/:format_message needs a :format constraint/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :tagline, :string, constraints: [format_message: "ends with a full stop"]
          end
        end
      )
    end
  end

  test "rejects a format_message that is not a string" do
    assert_raise Spark.Error.DslError, ~r/constraint :format_message has an unsupported value/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :tagline, :string, constraints: [format: ~r/\.\z/, format_message: :full_stop]
          end
        end
      )
    end
  end

  test "rejects format_message on an asset, which has no format" do
    assert_raise Spark.Error.DslError, ~r/unsupported options \[:format_message\]/, fn ->
      compile_blueprint(
        quote do
          assets do
            asset :cover, :image, constraints: [format_message: "unused"], cfg: :default
          end
        end
      )
    end
  end

  test "rejects cast callbacks the changeset runner cannot execute" do
    assert_raise Spark.Error.DslError, ~r/unsupported `:cast` option/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :location, :belongs_to,
              module: Brando.BlueprintTest.P1.Location,
              cast: [using: {Brando.BlueprintTest.P1.Location, :changeset}]
          end
        end
      )
    end
  end

  test "rejects ambiguous rename declarations" do
    assert_raise Spark.Error.DslError, ~r/points at declared attribute :old_title/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :old_title, :string
            attribute :title, :string, rename_from: :old_title
          end
        end
      )
    end
  end

  test "rejects non-boolean required and virtual options" do
    assert_raise Spark.Error.DslError, ~r/`:required` must be a boolean/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, required: :yes
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/`:virtual` must be a boolean/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, virtual: :yes
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/`:required` must be a boolean/, fn ->
      compile_blueprint(
        quote do
          assets do
            asset :cover, :image, cfg: :default, required: "yes"
          end
        end
      )
    end
  end

  test "rejects unsupported asset options instead of silently ignoring them" do
    assert_raise Spark.Error.DslError, ~r/unsupported options \[:requried\]/, fn ->
      compile_blueprint(
        quote do
          assets do
            asset :cover, :image, cfg: :default, requried: true
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/unsupported options \[:on_replace\]/, fn ->
      compile_blueprint(
        quote do
          assets do
            asset :gallery, :gallery, cfg: :default, on_replace: :delete
          end
        end
      )
    end
  end

  test "rejects uniqueness scopes that are not persisted fields" do
    assert_raise Spark.Error.DslError, ~r/unknown persisted fields \[:missing\]/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, unique: [with: :missing]
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/unknown persisted fields \[:missing\]/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :slug, :slug, unique: [prevent_collision: :missing]
          end
        end
      )
    end
  end

  test "rejects uniqueness scopes that repeat persisted fields" do
    assert_raise Spark.Error.DslError, ~r/repeats persisted fields \[:title\]/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, unique: [with: :title]
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/repeats persisted fields \[:tenant_id\]/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :tenant_id, :integer
            attribute :title, :string, unique: [with: [:tenant_id, :tenant_id]]
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/repeats persisted fields \[:slug\]/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :slug, :slug, unique: [prevent_collision: :slug]
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/repeats persisted fields \[:location_ref\]/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :location, :belongs_to,
              module: Brando.BlueprintTest.P1.Location,
              foreign_key: :location_ref,
              unique: [with: :location_ref]
          end
        end
      )
    end
  end

  test "rejects uniqueness configurations that cannot be enforced" do
    assert_raise Spark.Error.DslError, ~r/virtual attributes cannot be unique/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :temporary, :string, virtual: true, unique: true
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/arity-one function/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :slug, :slug, unique: [prevent_collision: fn -> :invalid end]
          end
        end
      )
    end

    for type <- [:integer, :string_list] do
      assert_raise Spark.Error.DslError, ~r/`prevent_collision` requires a string/, fn ->
        compile_blueprint(
          quote do
            attributes do
              attribute :value, unquote(type), unique: [prevent_collision: true]
            end
          end
        )
      end
    end
  end

  test "only collision callbacks may combine persisted scopes and messages" do
    module =
      compile_blueprint(
        quote do
          attributes do
            attribute :language, :language

            attribute :slug, :slug,
              unique: [
                prevent_collision: fn _changeset -> __MODULE__ end,
                with: :language,
                message: "must be unique in this language"
              ]
          end
        end
      )

    assert %{opts: %{unique: unique_opts}} = Brando.Blueprint.Attributes.__attribute__(module, :slug)
    assert Keyword.get(unique_opts, :with) == :language
    assert is_function(Keyword.get(unique_opts, :prevent_collision), 1)

    assert_raise Spark.Error.DslError, ~r/can only be combined.*arity-one callback/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :slug, :slug, unique: [prevent_collision: true, message: "must be unique"]
          end
        end
      )
    end
  end

  test "rejects fields that collide with the implicit primary key" do
    assert_raise Spark.Error.DslError, ~r/duplicate Ecto field :id/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :id, :integer
          end
        end
      )
    end
  end

  test "validates relation storage options before Ecto schema generation" do
    media_item = MediaItem

    assert_raise Spark.Error.DslError, ~r/`:module` must be a module atom/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :owner, :belongs_to, module: nil
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/`:required` must be a boolean/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :owner, :belongs_to,
              module: unquote(media_item),
              required: :yes
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/`:null` must be a boolean/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :owner, :belongs_to,
              module: unquote(media_item),
              null: :no
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/`:foreign_key` must be an atom/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :owner, :belongs_to,
              module: unquote(media_item),
              foreign_key: "owner_id"
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/`:through` must be a non-empty atom list/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :items, :has_many,
              module: unquote(media_item),
              through: []
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/`:join_through` is only valid for :many_to_many relations/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :items, :has_many,
              module: unquote(media_item),
              join_through: "items_join"
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/`:unique` is only valid for :belongs_to, :many_to_many relations/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :items, :has_many,
              module: unquote(media_item),
              unique: true
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/constraint :min_length has an unsupported value/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :owner, :belongs_to,
              module: unquote(media_item),
              constraints: [min_length: 1]
          end
        end
      )
    end
  end

  test "rejects unknown, misplaced, and ineffective relation options contextually" do
    media_item = MediaItem

    invalid_declarations = [
      {quote(do: relation(:items, :has_many, module: unquote(media_item), prelod_order: [:id])),
       ~r/unsupported options \[:prelod_order\]/},
      {quote(do: relation(:config, :embeds_one, module: unquote(media_item), cast: true)), ~r/`:cast` is only valid/},
      {quote(do: relation(:config, :embeds_one, module: unquote(media_item), sort_param: :sort_config)),
       ~r/`:sort_param` is only valid/},
      {quote(do: relation(:owner, :belongs_to, module: unquote(media_item), on_delete: :cascade)),
       ~r/`:on_delete` must be one of/},
      {quote(do: relation(:owner, :belongs_to, module: unquote(media_item), on_replace: :truncate)),
       ~r/`:on_replace` must be one of/},
      {quote(do: relation(:owner, :belongs_to, module: unquote(media_item), primary_key: :yes)),
       ~r/`:primary_key` must be a boolean/},
      {quote(do: relation(:items, :has_many, module: unquote(media_item), where: %{})),
       ~r/`:where` must be a keyword list/},
      {quote(
         do:
           relation(:items, :many_to_many,
             module: unquote(media_item),
             join_through: "owners_items",
             join_keys: [owner_id: :id]
           )
       ), ~r/`:join_keys` must contain exactly two/},
      {quote(
         do:
           relation(:items, :many_to_many,
             module: unquote(media_item),
             join_through: "owners_items",
             join_defaults: [active: true]
           )
       ), ~r/`:join_defaults` requires a schema module/},
      {quote(
         do:
           relation(:items, :many_to_many,
             module: unquote(media_item),
             join_through: "owners_items",
             unique: [with: :tenant_id]
           )
       ), ~r/`:unique` must be a boolean for many-to-many/},
      {quote(do: relation(:item, :has_one, module: unquote(media_item), required: true)),
       ~r/`:required` on :has_one requires `cast: true`/},
      {quote(
         do:
           relation(:items, :has_many,
             module: unquote(media_item),
             through: [:owner, :items],
             cast: true
           )
       ), ~r/`:through` relations cannot use `cast: true`/},
      {quote(
         do:
           relation(:items, :has_many,
             module: unquote(media_item),
             through: [:owner, :items],
             preload_order: [asc: :id]
           )
       ), ~r/`:through` relations do not support ignored Ecto options \[:preload_order\]/},
      {quote(do: relation(:items, :has_many, module: unquote(media_item), preload_order: [sideways: :id])),
       ~r/`:preload_order` must be/}
    ]

    for {declaration, message} <- invalid_declarations do
      assert_raise Spark.Error.DslError, message, fn ->
        compile_blueprint(
          quote do
            relations do
              unquote(declaration)
            end
          end
        )
      end
    end
  end

  test "supports has-one through associations without leaking Blueprint metadata to Ecto" do
    media_item = MediaItem

    module =
      compile_blueprint(
        quote do
          relations do
            relation :media_item, :belongs_to, module: unquote(media_item)

            relation :cover, :has_one,
              module: Brando.Images.Image,
              through: [:media_item, :cover]
          end
        end
      )

    association = module.__schema__(:association, :cover)
    assert association.__struct__ == Ecto.Association.HasThrough
    assert association.through == [:media_item, :cover]
  end

  test "supports manually declared custom foreign-key fields" do
    media_item = MediaItem

    module =
      compile_blueprint(
        quote do
          attributes do
            attribute :owner_ref, :id
          end

          relations do
            relation :owner, :belongs_to,
              module: unquote(media_item),
              foreign_key: :owner_ref,
              define_field: false,
              required: true
          end
        end
      )

    assert Enum.count(module.__schema__(:fields), &(&1 == :owner_ref)) == 1
    assert module.__schema__(:association, :owner).owner_key == :owner_ref
    assert module.__castable_relations__() == [:owner_ref]
    assert module.__required_relations__() == [:owner_ref]
  end

  test "rejects define_field false without a persisted foreign-key field" do
    media_item = MediaItem

    assert_raise Spark.Error.DslError, ~r/no persisted field :owner_ref is declared/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :owner, :belongs_to,
              module: unquote(media_item),
              foreign_key: :owner_ref,
              define_field: false
          end
        end
      )
    end
  end

  test "requires manual foreign-key storage options on the declared attribute" do
    media_item = MediaItem

    assert_raise Spark.Error.DslError, ~r/configure \[:null, :source\] on foreign-key attribute :owner_ref/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :owner_ref, :id, source: :owner_column, null: false
          end

          relations do
            relation :owner, :belongs_to,
              module: unquote(media_item),
              foreign_key: :owner_ref,
              define_field: false,
              source: :owner_column,
              null: false
          end
        end
      )
    end
  end

  test "validates and preserves physical field sources" do
    media_item = MediaItem

    module =
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, source: :headline
          end

          relations do
            relation :owner, :belongs_to, module: unquote(media_item), source: :owner_ref
            relation :metadata, :embeds_one, module: unquote(media_item), source: :payload
          end
        end
      )

    assert module.__schema__(:field_source, :title) == :headline
    assert module.__schema__(:field_source, :owner_id) == :owner_ref
    assert module.__schema__(:field_source, :metadata) == :payload

    assert_raise Spark.Error.DslError, ~r/`:source` must be an atom/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, source: "headline"
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/virtual attributes cannot declare a database `:source`/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :temporary, :string, virtual: true, source: :stored_temporary
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/timestamp attributes do not support `:source`/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :inserted_at, :datetime, source: :created_at
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/`:source` is only valid for/, fn ->
      compile_blueprint(
        quote do
          relations do
            relation :items, :has_many, module: unquote(media_item), source: :stored_items
          end
        end
      )
    end
  end

  test "rejects physical source collisions before Ecto schema generation" do
    assert_raise Spark.Error.DslError, ~r/duplicate database source "shared_column"/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, source: :shared_column
            attribute :subtitle, :string, source: :shared_column
          end
        end
      )
    end

    shared_prefix = String.to_atom(String.duplicate("a", 63) <> "first")
    colliding_prefix = String.to_atom(String.duplicate("a", 63) <> "second")

    assert_raise Spark.Error.DslError, ~r/duplicate database source/, fn ->
      compile_blueprint(
        quote do
          attributes do
            attribute :title, :string, source: unquote(shared_prefix)
            attribute :subtitle, :string, source: unquote(colliding_prefix)
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/duplicate database source "shared_primary_key"/, fn ->
      compile_blueprint(
        quote do
          primary_key {:id, :id, source: :shared_primary_key}

          attributes do
            attribute :title, :string, source: :shared_primary_key
          end
        end
      )
    end

    assert_raise Spark.Error.DslError, ~r/duplicate database source "inserted_at"/, fn ->
      compile_blueprint(
        quote do
          trait Brando.Trait.Timestamped

          attributes do
            attribute :created_by_import, :datetime, source: :inserted_at
          end
        end
      )
    end
  end

  test "reports form inputs for unknown schema fields" do
    assert_form_error(
      quote do
        attributes do
          attribute :title, :string
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                input :titel, :text
              end
            end
          end
        end
      end,
      ~r/references unknown schema field :titel/
    )
  end

  test "reports form options that reference unknown schema fields" do
    assert_form_error(
      quote do
        attributes do
          attribute :title, :string
          attribute :slug, :slug
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                input :slug, :slug, source: :missing
              end
            end
          end
        end
      end,
      ~r/:source referencing unknown schema field :missing/
    )
  end

  test "reports show_if referencing an unknown schema field" do
    assert_form_error(
      quote do
        attributes do
          attribute :title, :string
          attribute :url, :string
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                input :url, :text, show_if: {:kind, [:url]}
              end
            end
          end
        end
      end,
      ~r/:show_if referencing unknown schema field :kind/
    )
  end

  test "reports static form queries with invalid matches" do
    assert_form_error(
      quote do
        forms do
          form do
            query %{matches: :invalid}
          end
        end
      end,
      ~r/static query :matches must be a map/
    )
  end

  test "reports inputs_for without a relation" do
    assert_form_error(
      quote do
        forms do
          form do
            tab "Content" do
              fieldset do
                inputs_for :items do
                  cardinality :many
                end
              end
            end
          end
        end
      end,
      ~r/must reference a declared relation/
    )
  end

  test "reports inputs_for cardinality that disagrees with its relation" do
    media_item = MediaItem

    assert_form_error(
      quote do
        relations do
          relation :items, :has_many, module: unquote(media_item)
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                inputs_for :items
              end
            end
          end
        end
      end,
      ~r/cardinality :one for :has_many relation/
    )
  end

  test "reports unknown nested form fields" do
    media_item = MediaItem

    assert_form_error(
      quote do
        relations do
          relation :items, :has_many, module: unquote(media_item)
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                inputs_for :items do
                  cardinality :many
                  input :caption, :text
                end
              end
            end
          end
        end
      end,
      ~r/unknown field :caption on .*MediaItem/
    )
  end

  test "reports invalid transformer asset fields" do
    media_item = MediaItem

    assert_form_error(
      quote do
        relations do
          relation :items, :has_many, module: unquote(media_item)
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                inputs_for :items do
                  cardinality :many
                  style {:transformer, :missing}
                end
              end
            end
          end
        end
      end,
      ~r/unknown asset :missing/
    )
  end

  test "accepts a mixed-media transformer with valid related fields" do
    media_item = MediaItem

    module =
      compile_blueprint(
        quote do
          relations do
            relation :items, :has_many, module: unquote(media_item)
          end

          forms do
            form do
              tab "Content" do
                fieldset do
                  inputs_for :items do
                    cardinality :many
                    style {:transformer, [:cover, :video]}
                    default %{}

                    input :cover, :image
                    input :video, :video
                    input :title, :text
                  end
                end
              end
            end
          end
        end
      )

    assert %{style: {:transformer, [:cover, :video]}} =
             module.__form__().tabs |> hd() |> Map.fetch!(:fields) |> hd() |> Map.fetch!(:fields) |> hd()

    assert module.__form__().transformers == [{:items, [:cover, :video], %{}}]
  end

  test "transformers default to offering an add entry button" do
    media_item = MediaItem

    module =
      compile_blueprint(
        quote do
          relations do
            relation :items, :has_many, module: unquote(media_item)
          end

          forms do
            form do
              tab "Content" do
                fieldset do
                  inputs_for :items do
                    cardinality :many
                    style {:transformer, [:cover, :video]}

                    input :cover, :image
                  end
                end
              end
            end
          end
        end
      )

    assert %{add_entry: true} = first_subform(module)
  end

  test "accepts a transformer that suppresses the add entry button" do
    media_item = MediaItem

    module =
      compile_blueprint(
        quote do
          relations do
            relation :items, :has_many, module: unquote(media_item)
          end

          forms do
            form do
              tab "Content" do
                fieldset do
                  inputs_for :items do
                    cardinality :many
                    style {:transformer, [:cover, :video]}
                    add_entry false

                    input :cover, :image
                  end
                end
              end
            end
          end
        end
      )

    assert %{add_entry: false} = first_subform(module)
    assert :ok = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
  end

  test "accepts listing subforms and rejects missing summaries" do
    media_item = MediaItem

    blueprint = fn listing ->
      quote do
        relations do
          relation :items, :has_many, module: unquote(media_item)
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                inputs_for :items do
                  cardinality :many
                  style :listing
                  unquote(listing)
                  input :title, :text
                end
              end
            end
          end
        end
      end
    end

    module = compile_blueprint(blueprint.(quote do: listing(fn _assigns -> "Summary" end)))
    assert %{style: :listing, listing: listing} = first_subform(module)
    assert is_function(listing, 1)
    assert :ok = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())

    assert_form_error(blueprint.(nil), ~r/listing style requires a listing function component/)
  end

  defmodule Tagging do
    use Brando.Blueprint,
      application: "Brando",
      domain: "VerifierTest",
      schema: "Tagging",
      singular: "tagging",
      plural: "taggings",
      gettext_module: Brando.Gettext

    relations do
      relation :media_item, :belongs_to, module: Brando.Blueprint.VerifierTest.MediaItem
    end
  end

  describe "blocks placement" do
    defp blocks_blueprint(form_body) do
      quote do
        trait :blocks

        attributes do
          attribute :title, :string
        end

        relations do
          relation :entry_blocks, :has_many, module: :blocks
          relation :items, :embeds_many, module: Brando.Blueprint.VerifierTest.MediaItem
        end

        forms do
          form do
            unquote(form_body)
          end
        end
      end
    end

    test "compiles a block field declared directly under form" do
      module =
        compile_blueprint(
          blocks_blueprint(
            quote do
              blocks :entry_blocks, module_set: "Articles"

              tab "Content" do
                fieldset do
                  input :title, :text
                end
              end
            end
          )
        )

      assert [%Brando.Blueprint.Forms.Input{name: :entry_blocks, type: :blocks}] = module.__form__().blocks
    end

    for {container, body} <- [
          {"a `fieldset`",
           quote do
             tab "Content" do
               fieldset do
                 input :title, :text
                 blocks :entry_blocks
               end
             end
           end},
          {"a `tab`",
           quote do
             tab "Content" do
               blocks :entry_blocks, module_set: "Articles"

               fieldset do
                 input :title, :text
               end
             end
           end},
          {"an `inputs_for`",
           quote do
             tab "Content" do
               fieldset do
                 inputs_for :items do
                   cardinality :many
                   blocks :entry_blocks
                 end
               end
             end
           end}
        ] do
      @body body
      @container container
      test "fails the build for a block field inside #{container}" do
        error =
          assert_raise Spark.Error.DslError, fn ->
            compile_blueprint(blocks_blueprint(@body))
          end

        message = Exception.message(error)
        assert message =~ "`blocks :entry_blocks` is declared inside #{@container}"
        assert message =~ "Declare it directly under `form do`"
        assert message =~ "renders as its own form"
      end
    end
  end

  describe "slug source" do
    for key <- [:from, :for] do
      @key key
      test "fails the build for `#{key}:` on a slug input, naming `source:`" do
        error =
          assert_raise Spark.Error.DslError, fn ->
            compile_blueprint(
              quote do
                attributes do
                  attribute :title, :string
                  attribute :slug, :slug
                end

                forms do
                  form do
                    tab "Content" do
                      fieldset do
                        input :slug, :slug, [{unquote(@key), :title}, label: "Slug"]
                      end
                    end
                  end
                end
              end
            )
          end

        message = Exception.message(error)
        assert message =~ "slug input :slug has `#{@key}:`, which the slug input does not read"
        assert message =~ "`input :slug, :slug, source: :title`"
      end
    end

    test "reads source: as the slug's field" do
      module =
        compile_blueprint(
          quote do
            attributes do
              attribute :title, :string
              attribute :slug, :slug
            end

            forms do
              form do
                tab "Content" do
                  fieldset do
                    input :slug, :slug, source: :title
                  end
                end
              end
            end
          end
        )

      assert :ok = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
      assert [source: :title] = first_subform(module).opts
    end
  end

  describe "multi_select on a has_many relation" do
    defp multi_select_blueprint(options) do
      tagging = Tagging

      quote do
        relations do
          relation :taggings, :has_many, module: unquote(tagging)
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                input :taggings, :multi_select, unquote([{:options, []} | options])
              end
            end
          end
        end
      end
    end

    test "needs relation:, and the error names the belongs_to it should be" do
      error =
        assert_raise Spark.Error.DslError,
                     ~r/input :taggings, :multi_select on the :has_many relation :taggings needs `relation:`/,
                     fn -> compile_blueprint(multi_select_blueprint(relation_key: :media_item_id)) end

      assert Exception.message(error) =~ "Add `relation: :media_item`"
      assert Exception.message(error) =~ "forms -> default -> taggings"
    end

    test "needs relation_key:" do
      assert_raise Spark.Error.DslError, ~r/needs `relation_key:`.*`relation_key: :media_item_id`/s, fn ->
        compile_blueprint(multi_select_blueprint(relation: :media_item))
      end
    end

    test "compiles with both" do
      module = compile_blueprint(multi_select_blueprint(relation_key: :media_item_id, relation: :media_item))
      assert :ok = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
    end

    test "is checked in inputs_for once the subform's schema has compiled" do
      tagging = Tagging

      parent =
        compile_blueprint(
          quote do
            relations do
              relation :taggings, :has_many, module: unquote(tagging)
            end
          end
        )

      assert_form_error(
        quote do
          relations do
            relation :parents, :has_many, module: unquote(parent)
          end

          forms do
            form do
              tab "Content" do
                fieldset do
                  inputs_for :parents do
                    cardinality :many
                    input :taggings, :multi_select, options: [], relation_key: :media_item_id
                  end
                end
              end
            end
          end
        end,
        ~r/input :taggings, :multi_select on the :has_many relation :taggings needs `relation:`/
      )
    end
  end

  # `BrandoAdmin.FormRowIdsTest` has those of the entry itself
  test "reports rows without an id in a subform's row, and not embedded ones" do
    parent =
      compile_blueprint(
        quote do
          relations do
            relation :lines, :has_many, module: Brando.RowsTest.LedgerLine, cast: true
            relation :colors, :embeds_many, module: Brando.RowsTest.Color, on_replace: :delete
          end
        end
      )

    blueprint = fn field, input ->
      quote do
        relations do
          relation :colors, :embeds_many, module: Brando.RowsTest.Color, on_replace: :delete
          relation :parents, :has_many, module: unquote(parent)
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                inputs_for :colors do
                  cardinality :many
                  input :name, :text
                end

                inputs_for :parents do
                  cardinality :many
                  input unquote(field), unquote(input), options: [], relation_key: :module_id, relation: :module
                end
              end
            end
          end
        end
      end
    end

    error = assert_form_error(blueprint.(:lines, :multi_select), ~r/draws the rows of Brando.RowsTest.LedgerLine/)
    assert error.path == [:forms, :default, :parents, :lines]

    module = compile_blueprint(blueprint.(:colors, :hidden))
    refute match?({:error, _}, Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config()))
  end

  describe "entries sources" do
    defp entries_blueprint(sources) do
      quote do
        attributes do
          attribute :title, :string
        end

        relations do
          relation :related_entries, :entries
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                input :related_entries, :entries, sources: unquote(Macro.escape(sources))
              end
            end
          end
        end
      end
    end

    test "rejects options identifiers do not have, as a 0.53 `for:` carried over" do
      error =
        assert_raise Spark.Error.DslError,
                     ~r/input :related_entries, :entries has `sources:` options for .*MediaItem that the identifiers it lists do not take/,
                     fn ->
                       compile_blueprint(
                         entries_blueprint([{MediaItem, %{preload: [:categories], order: "asc language, asc sequence"}}])
                       )
                     end

      message = Exception.message(error)
      assert message =~ "`preload: [:categories]`"
      assert message =~ "`order` by sequence"
      assert message =~ ~s(%{order: "asc language"})
    end

    test "rejects keys the identifier query does not run" do
      assert_raise Spark.Error.DslError, ~r/`filter: %\{title: "x"\}`/, fn ->
        compile_blueprint(entries_blueprint([{MediaItem, %{filter: %{title: "x"}}}]))
      end
    end

    test "rejects an order through an association, which identifiers do not have" do
      for order <- ["asc cover.path", [{:asc, {:cover, :path}}], {:desc, {:status, :x, :y}}] do
        assert_raise Spark.Error.DslError, ~r/`order` by (cover\.path|status\.x\.y)/, fn ->
          compile_blueprint(entries_blueprint([{MediaItem, %{order: order}}]))
        end
      end
    end

    test "rejects a select:, which leaves out fields the picker reads" do
      for select <- [{:struct, [:id, :title]}, [:id, :title, :entry_id, :schema]] do
        assert_raise Spark.Error.DslError, ~r/`select: /, fn ->
          compile_blueprint(entries_blueprint([{MediaItem, %{select: select}}]))
        end
      end
    end

    test "rejects a select: of columns identifiers do not have" do
      assert_raise Spark.Error.DslError, ~r/`select: \[:id, :sequence\]`/, fn ->
        compile_blueprint(entries_blueprint([{MediaItem, %{select: [:id, :sequence]}}]))
      end
    end

    test "checks sources: in inputs_for once the subform's schema has compiled" do
      parent =
        compile_blueprint(
          quote do
            relations do
              relation :related_entries, :entries
            end
          end
        )

      assert_form_error(
        quote do
          relations do
            relation :parents, :has_many, module: unquote(parent)
          end

          forms do
            form do
              tab "Content" do
                fieldset do
                  inputs_for :parents do
                    cardinality :many
                    input :related_entries, :entries, sources: [{unquote(parent), %{order: "asc sequence"}}]
                  end
                end
              end
            end
          end
        end,
        ~r/input :related_entries, :entries has `sources:` options .*`order` by sequence/
      )
    end

    test "suggests the options without an order by a column identifiers lack, written as a tuple" do
      assert_raise Spark.Error.DslError, ~r/`order` by sequence.*Write `\{.*MediaItem, %\{status: :published\}\}`/s, fn ->
        compile_blueprint(entries_blueprint([{MediaItem, %{order: {:asc, :sequence}, status: :published}}]))
      end
    end

    test "rejects sources that are not {module, map} pairs, and a missing sources:" do
      assert_raise Spark.Error.DslError, ~r/`sources:` takes a list of \{module, options\}/, fn ->
        compile_blueprint(entries_blueprint([MediaItem]))
      end

      assert_raise Spark.Error.DslError, ~r/needs `sources:`/, fn -> compile_blueprint(entries_blueprint(nil)) end
    end

    test "checks against the identifier schema's columns" do
      assert Brando.Blueprint.SecondaryVerifier.FormInputs.identifier_columns() ==
               Enum.map(Brando.Content.Identifier.__schema__(:fields), &Atom.to_string/1)
    end

    test "accepts options on the identifiers' own columns" do
      for options <- [
            %{order: "asc language, asc title", status: :published},
            %{preload: [], order: "asc title", status: :published},
            %{order: [{:desc, :updated_at}], language: "en", limit: 20},
            # The list query skips these.
            %{preload: nil, paginate: true, with_deleted: true},
            %{join: [], include: []},
            %{}
          ] do
        module = compile_blueprint(entries_blueprint([{MediaItem, options}]))
        assert :ok = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
      end
    end
  end

  describe "ai_actions" do
    defp ai_actions_blueprint(input) do
      quote do
        attributes do
          attribute :title, :string
          attribute :summary, :text
          attribute :year, :integer
        end

        relations do
          relation :items, :has_many, module: Brando.Blueprint.VerifierTest.MediaItem
        end

        forms do
          form do
            tab "Content" do
              fieldset do
                unquote(input)
              end
            end
          end
        end
      end
    end

    test "builds each action on the input, and keeps it out of the input's options" do
      module =
        compile_blueprint(
          ai_actions_blueprint(
            quote do
              input :summary, :textarea,
                label: "Summary",
                ai_actions: [
                  summarize: [prompt: "Summarize.", from: :title, max: 160, tone: "plain", label: "Summarize"],
                  translate: [prompt: "Translate.", from: [:title, :summary], language: "en", model: :fast]
                ]
            end
          )
        )

      assert :ok = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())

      assert %{opts: [label: "Summary"], actions: [summarize, translate]} =
               Brando.Blueprint.Forms.get_field(:summary, module.__form__())

      assert %Brando.Blueprint.Forms.AIAction{
               name: :summarize,
               prompt: "Summarize.",
               from: [:title],
               max: 160,
               tone: "plain",
               label: "Summarize"
             } = summarize

      assert %{name: :translate, from: [:title, :summary], language: "en", model: :fast} = translate
    end

    test "reports an action reading an unknown field" do
      assert_form_error(
        ai_actions_blueprint(
          quote do
            input :summary, :textarea, ai_actions: [summarize: [prompt: "Summarize.", from: [:title, :body]]]
          end
        ),
        ~r/ai_actions :summarize reading unknown field :body in :from/
      )
    end

    test "reports an action reading an association" do
      assert_form_error(
        ai_actions_blueprint(
          quote do
            input :summary, :textarea, ai_actions: [summarize: [prompt: "Summarize.", from: [:title, :items]]]
          end
        ),
        ~r/ai_actions :summarize reading :items in :from, which is not a text or block field/
      )
    end

    test "reads :blocks only where the schema has a block field" do
      assert_form_error(
        ai_actions_blueprint(
          quote do
            input :summary, :textarea, ai_actions: [summarize: [prompt: "Summarize.", from: [:blocks]]]
          end
        ),
        ~r/reading unknown field :blocks/
      )

      module =
        compile_blueprint(
          quote do
            attributes do
              attribute :summary, :text
            end

            relations do
              relation :entry_blocks, :has_many, module: :blocks
            end

            forms do
              form do
                tab "Content" do
                  fieldset do
                    input :summary, :textarea,
                      ai_actions: [
                        summarize: [prompt: "Summarize.", from: [:blocks]],
                        # A block field by its own name
                        outline: [prompt: "Outline.", from: [:entry_blocks]]
                      ]
                  end
                end
              end
            end
          end
        )

      assert :ok = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
    end

    for {name, input, message} <- [
          {"a missing prompt", quote(do: input(:summary, :textarea, ai_actions: [summarize: [from: [:title]]])),
           ~r/ai_actions :summarize: required :prompt option not found/},
          {"a blank prompt",
           quote(do: input(:summary, :textarea, ai_actions: [summarize: [prompt: " ", from: [:title]]])),
           ~r/prompt must not be empty/},
          {"no fields to read", quote(do: input(:summary, :textarea, ai_actions: [summarize: [prompt: "S", from: []]])),
           ~r/from must name at least one field/},
          {"a length that is not a positive integer",
           quote(do: input(:summary, :textarea, ai_actions: [summarize: [prompt: "S", from: [:title], max: 0]])),
           ~r/invalid value for :max option: expected positive integer/},
          {"an unknown option",
           quote(do: input(:summary, :textarea, ai_actions: [summarize: [prompt: "S", from: [:title], lenght: 3]])),
           ~r/unknown options \[:lenght\]/},
          {"options that are not a keyword list", quote(do: input(:summary, :textarea, ai_actions: [:summarize])),
           ~r/ai_actions must be a keyword list/},
          {"an action declared twice",
           quote(
             do:
               input(:summary, :textarea,
                 ai_actions: [summarize: [prompt: "S", from: [:title]], summarize: [prompt: "T", from: [:title]]]
               )
           ), ~r/declares the action :summarize more than once/},
          {"an input type without text",
           quote(do: input(:year, :number, ai_actions: [count: [prompt: "S", from: [:title]]])),
           ~r/ai_actions work on :text, :textarea, :rich_text inputs and :hidden inputs for meta fields, not :number/}
        ] do
      @input input
      @message message
      test "rejects #{name} when the Blueprint compiles" do
        assert_raise Spark.Error.DslError, @message, fn ->
          compile_blueprint(ai_actions_blueprint(@input))
        end
      end
    end

    test "runs a deprecated ai: as the action :generate, with a warning that shows the ai_actions to write" do
      module =
        compile_blueprint(
          ai_actions_blueprint(
            quote do
              input :summary, :textarea,
                label: "Summary",
                ai: [prompt: "Summarize the title.", context: [:title], model: :fast, temperature: 0.2, api_key: "k"]
            end
          )
        )

      assert %{opts: [label: "Summary"], actions: [generate]} =
               Brando.Blueprint.Forms.get_field(:summary, module.__form__())

      assert %Brando.Blueprint.Forms.AIAction{
               name: :generate,
               label: nil,
               prompt: "Summarize the title.",
               from: [:title],
               model: :fast,
               origin: :ai,
               request_opts: [temperature: 0.2, api_key: "k"]
             } = generate

      assert Brando.AI.FieldAction.ai_opts(generate) == [model: :fast, temperature: 0.2, api_key: "k"]

      assert {:warn, [{message, _location}]} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
      assert message =~ "input :summary has `ai:`, which is deprecated"

      assert message =~ """
                 ai_actions: [
                   generate: [
                     label: t("Generate"),
                     prompt: "Summarize the title.",
                     from: [:title],
                     model: :fast
                   ]
                 ]
             """

      assert message =~ "`ai_actions:` takes no `temperature`, `api_key`"
    end

    test "the ai_actions a deprecated ai: prints compile, and run the same action" do
      ai =
        compile_blueprint(
          ai_actions_blueprint(
            quote(do: input(:summary, :textarea, ai: [prompt: "Summarize.", context: [:title, :summary]]))
          )
        )

      {:warn, [{message, _}]} = Brando.Blueprint.Forms.Verifier.verify(ai.spark_dsl_config())
      [_, source] = Regex.run(~r/^    (ai_actions: \[.*?^    \])$/ms, message)
      written = Code.string_to_quoted!("[" <> String.replace(source, ~r/^    /m, "") <> "]")

      # `t/1` is the Blueprint's own gettext marker
      actions =
        compile_blueprint(ai_actions_blueprint(quote(do: input(:summary, :textarea, unquote(written)))))

      assert :ok = Brando.Blueprint.Forms.Verifier.verify(actions.spark_dsl_config())
      [converted] = Brando.Blueprint.Forms.get_field(:summary, ai.__form__()).actions
      [declared] = Brando.Blueprint.Forms.get_field(:summary, actions.__form__()).actions

      assert Map.take(converted, [:name, :prompt, :from, :model]) ==
               Map.take(declared, [:name, :prompt, :from, :model])

      assert declared.label == "Generate"
    end

    test "a deprecated ai: without context still runs, and the warning asks for from:" do
      module =
        compile_blueprint(ai_actions_blueprint(quote(do: input(:summary, :textarea, ai: [prompt: "Write a summary."]))))

      assert [%{name: :generate, from: []}] = Brando.Blueprint.Forms.get_field(:summary, module.__form__()).actions
      assert {:warn, [{message, _}]} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
      assert message =~ "Add `from:` with the fields the prompt reads"
    end

    test "a deprecated ai: that cannot run says so, without failing the compile" do
      for {input, reason} <- [
            {quote(do: input(:year, :number, ai: [prompt: "Count."])), "does nothing on a :number input"},
            {quote(do: input(:summary, :textarea, ai: [context: [:title]])), "has no prompt"},
            {quote(
               do:
                 input(:summary, :textarea,
                   ai: [prompt: "Old."],
                   ai_actions: [generate: [prompt: "New.", from: [:title]]]
                 )
             ), "already has a :generate action"}
          ] do
        module = compile_blueprint(ai_actions_blueprint(input))
        assert {:warn, [{message, _}]} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
        assert message =~ reason
        assert message =~ "Remove it."
      end
    end

    test "a deprecated ai: on rich text is Write with AI's, and the warning prints write_with_ai:" do
      module =
        compile_blueprint(
          ai_actions_blueprint(
            quote do
              input :summary, :rich_text,
                ai: [prompt: "Keep the tone.", context: [:title], model: :fast, temperature: 0.3]
            end
          )
        )

      input = Brando.Blueprint.Forms.get_field(:summary, module.__form__())
      assert input.actions == []
      refute Keyword.has_key?(input.opts, :ai)

      assert input.opts[:write_with_ai] == [prompt: "Keep the tone.", from: [:title], model: :fast, temperature: 0.3]

      assert {:warn, [{message, _}]} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
      assert message =~ "turns on Write with AI, with its instructions and model"

      assert message =~ """
                 write_with_ai: [
                   prompt: "Keep the tone.",
                   from: [:title],
                   model: :fast
                 ]
             """

      assert message =~ "`write_with_ai:` takes no `temperature`"
      refute message =~ "ai_actions:"
    end

    test "write_with_ai: written out wins over ai: on rich text" do
      module =
        compile_blueprint(
          ai_actions_blueprint(quote(do: input(:summary, :rich_text, write_with_ai: false, ai: [prompt: "Old."])))
        )

      assert Brando.Blueprint.Forms.get_field(:summary, module.__form__()).opts[:write_with_ai] == false
      assert {:warn, [{message, _}]} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
      assert message =~ "`write_with_ai:` is set, so it is ignored"
    end

    # One failed compile per test: Spark keeps state from a failed one.
    test "write_with_ai: works only on rich text" do
      assert_raise Spark.Error.DslError, ~r/write_with_ai works on :rich_text inputs, not :textarea/, fn ->
        compile_blueprint(ai_actions_blueprint(quote(do: input(:summary, :textarea, write_with_ai: false))))
      end
    end

    test "write_with_ai: options are checked when the Blueprint compiles" do
      assert_raise Spark.Error.DslError, ~r/write_with_ai: unknown options \[:lenght\]/, fn ->
        compile_blueprint(ai_actions_blueprint(quote(do: input(:summary, :rich_text, write_with_ai: [lenght: 3]))))
      end
    end

    test "write_with_ai: takes one field in from:, as a list" do
      module =
        compile_blueprint(
          ai_actions_blueprint(quote(do: input(:summary, :rich_text, write_with_ai: [prompt: "Plain.", from: :title])))
        )

      assert :ok = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())

      assert Brando.Blueprint.Forms.get_field(:summary, module.__form__()).opts[:write_with_ai] ==
               [prompt: "Plain.", from: [:title]]
    end

    test "write_with_ai: from: needs a prompt" do
      assert_raise Spark.Error.DslError, ~r/from: needs a prompt/, fn ->
        compile_blueprint(ai_actions_blueprint(quote(do: input(:summary, :rich_text, write_with_ai: [from: [:title]]))))
      end
    end

    test "ai: true on rich text keeps Write with AI on, and the warning prints write_with_ai: true" do
      module = compile_blueprint(ai_actions_blueprint(quote(do: input(:summary, :rich_text, ai: true))))

      assert Brando.Blueprint.Forms.get_field(:summary, module.__form__()).opts[:write_with_ai] == []
      assert {:warn, [{message, _}]} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
      assert message =~ "turns on Write with AI, and Write with AI is off unless the input asks for it"
      assert message =~ "    write_with_ai: true"
      refute message =~ "write_with_ai: ["
    end

    test "ai: with only request options on rich text prints write_with_ai: true and says where they go" do
      module = compile_blueprint(ai_actions_blueprint(quote(do: input(:summary, :rich_text, ai: [temperature: 0.2]))))

      assert {:warn, [{message, _}]} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
      assert message =~ "    write_with_ai: true"
      assert message =~ "`temperature`"
    end

    test "write_with_ai: is off when left out or false, and on with true or options" do
      for {opts, stored, config} <- [
            {[], nil, :off},
            {[write_with_ai: false], false, :off},
            {[write_with_ai: true], true, []},
            {[write_with_ai: [model: :fast]], [model: :fast], [model: :fast]}
          ] do
        module = compile_blueprint(ai_actions_blueprint(quote(do: input(:summary, :rich_text, unquote(opts)))))

        assert :ok = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
        input_opts = Brando.Blueprint.Forms.get_field(:summary, module.__form__()).opts
        assert input_opts[:write_with_ai] == stored
        assert BrandoAdmin.Components.Form.RichTextAI.input_config(input_opts) == config
      end
    end

    test "write_with_ai: reads text and block fields only" do
      assert_form_error(
        ai_actions_blueprint(quote(do: input(:summary, :rich_text, write_with_ai: [prompt: "P", from: [:items]]))),
        ~r/has write_with_ai reading :items in :from, which is not a text or block field/
      )
    end

    test "a deprecated ai: on a hidden meta input is the Meta drawer's action" do
      module =
        compile_blueprint(
          quote do
            trait :meta

            attributes do
              attribute :title, :string
            end

            forms do
              form do
                tab "Content" do
                  fieldset do
                    input :title, :text
                    input :meta_title, :hidden, ai: [prompt: "Write a meta title.", context: [:title]]
                    input :meta_description, :hidden, ai_actions: [shorten: [prompt: "Shorten.", from: :title]]
                  end
                end
              end
            end
          end
        )

      assert [%{name: :generate, origin: :ai, from: [:title]}] =
               Brando.Blueprint.Forms.get_field(:meta_title, module.__form__()).actions

      assert {[%{name: :generate}], :text, _opts} =
               Brando.AI.FieldAction.for_field(module, module.__form__(), :meta_title)

      assert {[%{name: :shorten}], :textarea, _opts} =
               Brando.AI.FieldAction.for_field(module, module.__form__(), :meta_description)

      assert {:warn, [{message, _}]} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
      assert message =~ "input :meta_title has `ai:`"
      assert message =~ "ai_actions: ["
    end

    test "a custom component keeps ai: in its options, without a warning" do
      module =
        compile_blueprint(
          ai_actions_blueprint(
            quote(do: input(:summary, {:live_component, Brando.Blueprint.VerifierTest.MediaItem}, ai: [prompt: "P"]))
          )
        )

      assert Brando.Blueprint.Forms.get_field(:summary, module.__form__()).opts[:ai] == [prompt: "P"]
      assert :ok = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
    end

    test "a deprecated ai: in a subform is a warning, not the error ai_actions are" do
      module =
        compile_blueprint(
          ai_actions_blueprint(
            quote do
              inputs_for :items do
                cardinality :many
                input :title, :text, ai: [prompt: "Shorten.", context: [:title]]
              end
            end
          )
        )

      assert {:warn, [{message, _}]} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
      assert message =~ "in inputs_for has `ai:`, which is deprecated and does nothing there"
    end

    test "a deprecated ai: reading a field ai_actions would refuse still compiles" do
      module =
        compile_blueprint(
          ai_actions_blueprint(quote(do: input(:summary, :textarea, ai: [prompt: "Summarize.", context: [:items]])))
        )

      assert {:warn, [_]} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
    end

    test "reports actions in a subform" do
      assert_form_error(
        ai_actions_blueprint(
          quote do
            inputs_for :items do
              cardinality :many
              input :title, :text, ai_actions: [shorten: [prompt: "Shorten.", from: [:title]]]
            end
          end
        ),
        ~r/ai_actions work only on top-level inputs/
      )
    end
  end

  describe "trait :meta, ai: (renamed ai_prompts: in 0.55)" do
    test "still works, and warns when the Blueprint compiles with the ai_prompts: to write" do
      warning =
        capture_io(:stderr, fn ->
          Process.put(
            :compiled_blueprint,
            do_compile_blueprint(
              quote do
                trait :meta, ai: [meta_description: [prompt: "Write an SEO description", context: [:title]]]

                attributes do
                  attribute :title, :string
                end
              end
            )
          )
        end)

      module = Process.delete(:compiled_blueprint)

      assert warning =~ "`trait :meta, ai:` is deprecated"

      assert warning =~ """
                 trait :meta,
                   ai_prompts: [meta_description: [prompt: "Write an SEO description", context: [:title]]]
             """

      assert Brando.AI.field_ai_opts(module, :meta_description) ==
               [prompt: "Write an SEO description", context: [:title]]
    end

    test "ai_prompts: wins over ai:, which the warning says to remove" do
      warning =
        capture_io(:stderr, fn ->
          Process.put(
            :compiled_blueprint,
            do_compile_blueprint(
              quote do
                trait :meta, ai: [meta_title: [prompt: "Old"]], ai_prompts: [meta_title: [prompt: "New"]]

                attributes do
                  attribute :title, :string
                end
              end
            )
          )
        end)

      module = Process.delete(:compiled_blueprint)

      assert warning =~ "`ai_prompts:` is set, so `ai:` is ignored. Remove it."
      assert Brando.AI.field_ai_opts(module, :meta_title) == [prompt: "New"]
    end
  end

  defp first_subform(module) do
    module.__form__().tabs
    |> hd()
    |> Map.fetch!(:fields)
    |> hd()
    |> Map.fetch!(:fields)
    |> hd()
  end

  defp assert_form_error(body, message_pattern) do
    capture_io(:stderr, fn -> Process.put(:compiled_invalid_blueprint, compile_blueprint(body)) end)
    module = Process.delete(:compiled_invalid_blueprint)

    assert {:error, error} = Brando.Blueprint.Forms.Verifier.verify(module.spark_dsl_config())
    assert Regex.match?(message_pattern, Exception.message(error))
    error
  end

  # A deprecated `ai:` warns when the module is verified, after it compiles.
  defp compile_blueprint(body) do
    capture_io(:stderr, fn -> Process.put(:compiled_blueprint, do_compile_blueprint(body)) end)
    Process.delete(:compiled_blueprint)
  end

  @doc false
  def do_compile_blueprint(body) do
    unique = System.unique_integer([:positive])
    module = Module.concat(__MODULE__, "Invalid#{unique}")
    schema = "Invalid#{unique}"

    Code.compile_quoted(
      quote do
        defmodule unquote(module) do
          use Brando.Blueprint,
            application: "Brando",
            domain: "VerifierTest",
            schema: unquote(schema),
            singular: "invalid",
            plural: "invalids",
            gettext_module: Brando.Gettext

          unquote(body)
        end
      end
    )

    module
  end
end

defmodule Brando.Blueprint.VerifierWarningsTest do
  # Not async: refutes a warning on stderr, where another test's compile
  # warning would land too
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO, only: [capture_io: 2]

  alias Brando.Blueprint.VerifierTest

  describe "trait :meta, ai: (renamed ai_prompts: in 0.55)" do
    test "ai_prompts: compiles without a warning" do
      warning =
        capture_io(:stderr, fn ->
          VerifierTest.do_compile_blueprint(
            quote do
              trait :meta, ai_prompts: [meta_title: [prompt: "New"]]

              attributes do
                attribute :title, :string
              end
            end
          )
        end)

      refute warning =~ "deprecated"
    end
  end
end
