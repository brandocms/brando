defmodule Brando.Blueprint.BlueprintTest do
  use ExUnit.Case, async: true
  import Brando.Test.Support, only: [strip_spark_metadata: 1]

  test "naming" do
    assert Brando.BlueprintTest.Project.__naming__().application == "Brando"
    assert Brando.BlueprintTest.Project.__naming__().domain == "Projects"
    assert Brando.BlueprintTest.Project.__naming__().schema == "Project"
    assert Brando.BlueprintTest.Project.__naming__().singular == "project"
    assert Brando.BlueprintTest.Project.__naming__().plural == "projects"
    assert Brando.Blueprint.get_singular(Brando.BlueprintTest.Project) == "Project"
    assert Brando.Blueprint.get_plural(Brando.BlueprintTest.Project) == "Projects"
  end

  test "lists application and built-in blueprints" do
    blueprints = Brando.Blueprint.list_blueprints(:include_brando)

    assert Brando.Pages.Page in blueprints
    assert Brando.Pages.Fragment in blueprints
  end

  # In Brando's own tests the application is :brando, whose modules hold Page
  # and Fragment too
  test "lists each blueprint once" do
    blueprints = Brando.Blueprint.list_blueprints(:include_brando)

    assert blueprints == Enum.uniq(blueprints)
  end

  test "does not import listing row components into every blueprint" do
    refute Brando.BlueprintTest.Project.__listing_components_imported__?()
  end

  test "preload compatibility APIs preserve their dedicated implementations" do
    schema = Brando.BlueprintTest.Project

    assert Brando.Blueprint.Assets.preloads_for(schema) == Brando.Blueprint.AssetPreloads.for_schema(schema)
    assert Brando.Blueprint.Relations.preloads_for(schema) == Brando.Blueprint.RelationPreloads.for_schema(schema)

    assert Brando.Blueprint.preloads_for(schema, skip_blocks: true) ==
             Brando.Blueprint.Preloads.for_schema(schema, skip_blocks: true)
  end

  test "modules" do
    assert Brando.BlueprintTest.Project.__modules__() == %{
             application: Brando,
             context: Brando.Projects,
             schema: Brando.Projects.Project,
             gettext: Brando.Gettext,
             admin_list_view: BrandoAdmin.Projects.ProjectListLive,
             admin_form_view: BrandoAdmin.Projects.ProjectFormLive
           }

    for {key, module} <- Brando.BlueprintTest.Project.__modules__() do
      assert Brando.BlueprintTest.Project.__modules__(key) == module
    end
  end

  test "generated join schemas reference the actual Blueprint owner" do
    module = Module.concat(__MODULE__, "NestedRecord#{System.unique_integer([:positive])}")

    Code.compile_quoted(
      quote do
        defmodule unquote(module) do
          use Brando.Blueprint,
            application: "Brando",
            domain: "DeclaredRegistry",
            schema: "Record",
            singular: "registry_record",
            plural: "registry_records",
            gettext_module: Brando.Gettext

          identifier false
          persist_identifier false

          relations do
            relation :related_entries, :entries
            relation :blocks, :has_many, module: :blocks
          end
        end
      end
    )

    assert module.__modules__().schema == Brando.DeclaredRegistry.Record
    assert module.__modules__(:schema) == Brando.DeclaredRegistry.Record

    identifier_join = Module.concat(module, "RelatedEntriesIdentifier")
    blocks_join = Module.concat(module, "Blocks")

    assert identifier_join.__schema__(:association, :parent).related == module
    assert blocks_join.__schema__(:association, :entry).related == module
  end

  test "traits" do
    assert Brando.BlueprintTest.Project.__traits__() == [
             {Brando.Trait.Creator, []},
             {Brando.Trait.SoftDelete, []},
             {Brando.Trait.Sequenced, []},
             {Brando.Trait.Status, []},
             {Brando.Trait.Timestamped, []},
             {Brando.Trait.Translatable, []}
           ]
  end

  test "changeset mutators" do
    mutated_cs =
      Brando.BlueprintTest.Project.changeset(
        %Brando.BlueprintTest.Project{},
        %{title: "my title", slug: "my-title"},
        %{id: 1}
      )

    assert mutated_cs.changes.creator_id == 1
    assert mutated_cs.changes.title == "my title"
  end

  test "__required_attrs__" do
    required_attrs = Brando.BlueprintTest.Project.__required_attrs__()
    assert required_attrs == [:language, :slug, :status]
  end

  test "__optional_attrs__" do
    optional_attrs = Brando.BlueprintTest.Project.__optional_attrs__()
    assert optional_attrs == [:deleted_at, :edited_at, :inserted_at, :sequence, :title, :updated_at]
  end

  test "attributes" do
    attrs = Brando.Blueprint.Attributes.__attributes__(Brando.BlueprintTest.Project)

    assert strip_spark_metadata(attrs) ==
             strip_spark_metadata([
               %Brando.Blueprint.Attributes.Attribute{
                 __identifier__: :edited_at,
                 name: :edited_at,
                 opts: %{},
                 type: :datetime
               },
               %Brando.Blueprint.Attributes.Attribute{
                 __identifier__: :status,
                 name: :status,
                 type: :status,
                 opts: %{required: true}
               },
               %Brando.Blueprint.Attributes.Attribute{
                 __identifier__: :language,
                 name: :language,
                 type: :language,
                 opts: %{values: [:no, :en], required: true}
               },
               %Brando.Blueprint.Attributes.Attribute{
                 __identifier__: :title,
                 name: :title,
                 opts: %{},
                 type: :string
               },
               %Brando.Blueprint.Attributes.Attribute{
                 __identifier__: :slug,
                 name: :slug,
                 opts: %{required: true},
                 type: :slug
               },
               %Brando.Blueprint.Attributes.Attribute{
                 __identifier__: :deleted_at,
                 name: :deleted_at,
                 opts: %{},
                 type: :datetime
               },
               %Brando.Blueprint.Attributes.Attribute{
                 __identifier__: :sequence,
                 name: :sequence,
                 opts: %{default: 0},
                 type: :integer
               },
               %Brando.Blueprint.Attributes.Attribute{
                 __identifier__: :inserted_at,
                 name: :inserted_at,
                 opts: %{},
                 type: :datetime
               },
               %Brando.Blueprint.Attributes.Attribute{
                 __identifier__: :updated_at,
                 name: :updated_at,
                 opts: %{},
                 type: :datetime
               }
             ])
  end

  test "attribute_opts" do
    attr_opts =
      Brando.Blueprint.Attributes.__attribute_opts__(Brando.BlueprintTest.Project, :slug)

    assert attr_opts == %{required: true}
  end

  test "assets" do
    assets = Brando.Blueprint.Assets.__assets__(Brando.BlueprintTest.Project)

    assert strip_spark_metadata(assets) ==
             strip_spark_metadata([
               %Brando.Blueprint.Assets.Asset{
                 __identifier__: :cover,
                 name: :cover,
                 opts: %{
                   cfg: %Brando.Type.ImageConfig{
                     allowed_mimetypes: ["image/jpeg", "image/png", "image/gif"],
                     cdn: nil,
                     default_size: "medium",
                     formats: [:original],
                     overwrite: false,
                     random_filename: true,
                     size_limit: 10_240_000,
                     sizes: %{
                       "crop_medium" => %{"crop" => true, "quality" => 65, "size" => "500x500"},
                       "crop_small" => %{"crop" => true, "quality" => 65, "size" => "300x300"},
                       "large" => %{"crop" => true, "quality" => 65, "size" => "700x700"},
                       "medium" => %{"crop" => true, "quality" => 65, "size" => "500x500"},
                       "micro" => %{"crop" => false, "quality" => 10, "size" => "25"},
                       "small" => %{"crop" => true, "quality" => 65, "size" => "300x300"},
                       "thumb" => %{"crop" => true, "quality" => 65, "size" => "150x150"},
                       "xlarge" => %{"crop" => true, "quality" => 65, "size" => "900x900"}
                     },
                     srcset: %{
                       cropped: [{"crop_small", "300w"}, {"crop_medium", "500w"}],
                       default: [
                         {"small", "300w"},
                         {"medium", "500w"},
                         {"large", "700w"},
                         {"xlarge", "900w"}
                       ]
                     },
                     upload_path: "images/avatars"
                   },
                   module: Brando.Images.Image
                 },
                 type: :image
               },
               %Brando.Blueprint.Assets.Asset{
                 __identifier__: :cover_cdn,
                 name: :cover_cdn,
                 opts: %{
                   cfg: %Brando.Type.ImageConfig{
                     allowed_mimetypes: ["image/jpeg", "image/png", "image/gif"],
                     cdn: %{enabled: true, media_url: "https://mycustomcdn.com", s3: :default},
                     default_size: "medium",
                     formats: [:original],
                     overwrite: false,
                     random_filename: true,
                     size_limit: 10_240_000,
                     sizes: %{
                       "xlarge" => %{"quality" => 65, "size" => "2800"},
                       "crop_xlarge" => %{"crop" => true, "quality" => 65, "size" => "1000x500"}
                     },
                     srcset: %{cropped: [{"crop_xlarge", "900w"}], default: [{"xlarge", "900w"}]},
                     upload_path: "images/avatars"
                   },
                   module: Brando.Images.Image
                 },
                 type: :image
               },
               %Brando.Blueprint.Assets.Asset{
                 __identifier__: :pdf,
                 name: :pdf,
                 opts: %{
                   cfg: %Brando.Type.FileConfig{
                     allowed_mimetypes: ["application/pdf"],
                     force_filename: nil,
                     overwrite: false,
                     random_filename: false,
                     size_limit: 10_240_000,
                     upload_path: "files/projects"
                   },
                   module: Brando.Files.File
                 },
                 type: :file
               }
             ])
  end

  test "asset_opts" do
    %{cfg: cfg} = Brando.Blueprint.Assets.__asset_opts__(Brando.BlueprintTest.Project, :cover)

    assert cfg == %Brando.Type.ImageConfig{
             allowed_mimetypes: ["image/jpeg", "image/png", "image/gif"],
             default_size: "medium",
             formats: [:original],
             overwrite: false,
             random_filename: true,
             size_limit: 10_240_000,
             sizes: %{
               "large" => %{"crop" => true, "quality" => 65, "size" => "700x700"},
               "medium" => %{"crop" => true, "quality" => 65, "size" => "500x500"},
               "micro" => %{"crop" => false, "quality" => 10, "size" => "25"},
               "small" => %{"crop" => true, "quality" => 65, "size" => "300x300"},
               "thumb" => %{"crop" => true, "quality" => 65, "size" => "150x150"},
               "xlarge" => %{"crop" => true, "quality" => 65, "size" => "900x900"},
               "crop_medium" => %{"crop" => true, "quality" => 65, "size" => "500x500"},
               "crop_small" => %{"crop" => true, "quality" => 65, "size" => "300x300"}
             },
             srcset: %{
               cropped: [
                 {"crop_small", "300w"},
                 {"crop_medium", "500w"}
               ],
               default: [
                 {"small", "300w"},
                 {"medium", "500w"},
                 {"large", "700w"},
                 {"xlarge", "900w"}
               ]
             },
             upload_path: "images/avatars"
           }
  end

  test "relations" do
    relations = Brando.Blueprint.Relations.__relations__(Brando.BlueprintTest.Project)

    assert strip_spark_metadata(relations) ==
             strip_spark_metadata([
               %Brando.Blueprint.Relations.Relation{
                 __identifier__: :creator,
                 name: :creator,
                 opts: %{module: Brando.Users.User, required: true},
                 type: :belongs_to
               },
               %Brando.Blueprint.Relations.Relation{
                 __identifier__: :updated_by,
                 name: :updated_by,
                 opts: %{module: Brando.Users.User},
                 type: :belongs_to
               },
               %Brando.Blueprint.Relations.Relation{
                 name: :alternates,
                 type: :has_many,
                 opts: %{module: :alternates},
                 __identifier__: :alternates
               },
               %Brando.Blueprint.Relations.Relation{
                 __identifier__: :properties,
                 name: :properties,
                 opts: %{
                   module: Brando.BlueprintTest.Property,
                   sort_param: :sort_properties_ids,
                   drop_param: :drop_properties_ids
                 },
                 type: :embeds_many
               }
             ])
  end

  test "ecto schema" do
    schema = Brando.BlueprintTest.Project.__schema__(:fields)

    assert schema == [
             :id,
             :edited_at,
             :status,
             :language,
             :title,
             :slug,
             :deleted_at,
             :sequence,
             :inserted_at,
             :updated_at,
             :cover_id,
             :cover_cdn_id,
             :pdf_id,
             :creator_id,
             :updated_by_id,
             :properties
           ]
  end
end
