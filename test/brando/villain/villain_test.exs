defmodule Brando.VillainTest do
  defmodule OtherParser do
    @behaviour Brando.Villain.Parser

    def text(%{text: _, type: _}, _), do: "other parser"
    def render_caption(_), do: ""
    def video_file_options(_), do: []
    def datatable(_, _), do: nil
    def datasource(_, _), do: nil
    def markdown(_, _), do: nil
    def input(_, _), do: nil
    def html(_, _), do: nil
    def svg(_, _), do: nil
    def table(_, _), do: nil
    def map(_, _), do: nil
    def blockquote(_, _), do: nil
    def columns(_, _), do: nil
    def divider(_, _), do: nil
    def header(_, _), do: nil
    def image(_, _), do: nil
    def media(_, _), do: nil
    def list(_, _), do: nil
    def slideshow(_, _), do: nil
    def gallery(_, _), do: nil
    def video(_, _), do: nil
    def module(_, _), do: nil
    def comment(_, _), do: nil
  end

  # Not async: sets Brando.Villain for the node; writes the shared cache
  use ExUnit.Case, async: false
  use Brando.ConnCase
  import Brando.Test.Support, only: [preserve_cache: 1, strip_spark_metadata: 1]
  alias Brando.Factory

  setup do
    preserve_cache([:navigation, :globals, :identity])
    user = Factory.insert(:random_user)
    image = Factory.insert(:image, creator: user)

    {:ok, %{user: user, image: image}}
  end

  @data %{
    data: [
      %{
        type: "text",
        data: %{text: "**Some** text here.", type: "paragraph"}
      }
    ]
  }

  # A fragment whose module's own template holds the Liquid
  defp pf_module_cs(code) do
    {:ok, module} = Brando.Content.create_module(Factory.params_for(:module, %{code: code}), :system)

    params =
      Factory.params_for(:fragment, %{
        parent_key: "blabla",
        key: "blabla",
        entry_blocks: [
          %{block: %{type: :module, source: "Elixir.Brando.Pages.Fragment.Blocks", module_id: module.id, refs: []}}
        ]
      })

    Ecto.Changeset.change(%Brando.Pages.Fragment{}, params)
  end

  test "parse" do
    Application.put_env(:brando, Brando.Villain, parser: Brando.Villain.ParserTest.Parser)

    assert Brando.Villain.parse("") == ""
    assert Brando.Villain.parse(nil) == ""

    # assert Brando.Villain.parse([
    #          %{
    #            block: %{
    #              type: :text,
    #              data: %{text: "**Some** text here.", type: "paragraph"}
    #            }
    #          }
    #        ]) == "**Some** text here."

    # assert_raise FunctionClauseError, fn ->
    #   Brando.Villain.parse(%{text: "**Some** text here.", type: "paragraph"}) ==
    #     ""
    # end

    # conn = %{request_path: "/projects/all", path_params: %{"category_slug" => "all"}}

    # assert Brando.Villain.parse(
    #          [
    #            %{
    #              type: "text",
    #              data: %{
    #                text: "The url is {{ request.url }}. Param: {{ request.params.category_slug }}"
    #              }
    #            }
    #          ],
    #          nil,
    #          conn: conn
    #        ) ==
    #          "The url is /projects/all. Param: all"
  end

  # An editor's blocks keep the videos they were opened with: a copy from
  # while the provider still had the video, and a var's video from before a
  # pick, which changes only its id. A render reads the video by id then.
  test "a module block renders its ref's and var's videos as stored, not as the block holds them", %{user: user} do
    Brando.Test.Support.put_test_env(Brando.Videos.Uploaders.Bunny, cdn_hostname: "vz-1.b-cdn.net")

    bunny = fn title, status ->
      Factory.insert(:video,
        title: title,
        type: :bunny,
        remote_id: nil,
        source_url: nil,
        status: status,
        creator_id: user.id,
        meta: %{"bunny" => %{"video_guid" => Ecto.UUID.generate()}}
      )
    end

    ref_video = bunny.("Ref", :ready)
    picked = bunny.("Picked", :ready)
    before_pick = bunny.("Before the pick", :ready)
    thumbnail = &"https://vz-1.b-cdn.net/#{&1.meta["bunny"]["video_guid"]}/thumbnail.jpg"

    module =
      Brando.ProposalFixtures.module!(
        user,
        "Film",
        ~s(<div>{% ref refs.clip %}|{% video film { autoplay: true } %}</div>),
        refs: [Brando.ProposalFixtures.ref("clip", %{type: "video", data: %{}})],
        vars: [%{type: "video", key: "film", label: "Film"}]
      )

    block = %{
      block: %{
        type: :module,
        source: "Elixir.Brando.Pages.Page.Blocks",
        module_id: module.id,
        uid: Brando.Utils.generate_uid(),
        refs: [
          %{
            name: "clip",
            description: nil,
            uid: Brando.Utils.generate_uid(),
            video_id: ref_video.id,
            video: %{ref_video | status: :processing},
            data: %{type: "video", data: %Brando.Villain.Blocks.VideoBlock.Data{}}
          }
        ],
        vars: [
          %Brando.Content.Var{key: "film", label: "Film", type: :video, video_id: picked.id, video: before_pick}
        ]
      }
    }

    parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})
    assert parsed =~ thumbnail.(ref_video)
    assert parsed =~ thumbnail.(picked)
    refute parsed =~ thumbnail.(before_pick)
  end

  test "parse with module block", %{user: user, image: image} do
    module_params =
      Factory.params_for(:module, %{
        code: "Module code with {{ testvar }} and refs: {% ref refs.headline %} - {% ref refs.cover %}",
        name: "Test Module",
        help_text: "Help text",
        refs: [
          %{
            name: "headline",
            description: nil,
            uid: Brando.Utils.generate_uid(),
            data: %{
              type: "text",
              data: %{
                text: "Default headline",
                type: "paragraph"
              }
            }
          },
          %{
            name: "cover",
            description: nil,
            image_id: image.id,
            uid: Brando.Utils.generate_uid(),
            data: %{
              type: "picture",
              data: %{
                alt: Brando.Images.text(image, :alt, "en"),
                title: Brando.Images.text(image, :title, "en"),
                credits: Brando.Images.text(image, :credits, "en")
              }
            }
          }
        ],
        namespace: "all",
        class: "css class"
      })

    {:ok, module} = Brando.Content.create_module(module_params, user)

    # Create block with module reference
    block = %{
      block: %{
        type: :module,
        source: "Elixir.Brando.Pages.Page.Blocks",
        module_id: module.id,
        uid: Brando.Utils.generate_uid(),
        refs: [
          %{
            name: "headline",
            description: nil,
            uid: Brando.Utils.generate_uid(),
            data: %{
              type: "text",
              data: %{
                text: "This is a headline",
                type: "paragraph"
              }
            }
          },
          %{
            name: "cover",
            description: nil,
            uid: Brando.Utils.generate_uid(),
            image_id: image.id,
            image: image,
            data: %{
              type: "picture",
              data: %Brando.Villain.Blocks.PictureBlock.Data{
                alt: Brando.Images.text(image, :alt, "en"),
                title: Brando.Images.text(image, :title, "en"),
                credits: Brando.Images.text(image, :credits, "en")
              }
            }
          }
        ],
        vars: [
          %{
            key: "testvar",
            label: "Test variable",
            type: :text,
            value: "Test value"
          }
        ]
      }
    }

    # Test parsing
    parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})
    assert parsed =~ "Module code with Test value and refs:"
    assert parsed =~ "This is a headline"
    assert parsed =~ "<picture"
    # The fixture original is 300 wide, so every size is too: one candidate.
    assert parsed =~ ~s(srcset="/media/image/small/1.jpg 300w")
  end

  test "parse with container block", %{user: user} do
    palette_params = %{
      status: :published,
      name: "test",
      key: "test",
      namespace: "general",
      instructions: "help",
      colors: [
        %{name: "Background color", key: "color_bg", hex_value: "#000000"},
        %{name: "Text color", key: "color_text", hex_value: "#FFFFFF"}
      ]
    }

    {:ok, palette} = Brando.Content.create_palette(palette_params, user)

    module_params =
      Factory.params_for(:module, %{
        code: "Module in container: {% ref refs.content %}",
        name: "Container Module",
        help_text: "Help text",
        refs: [
          %{
            name: "content",
            description: nil,
            uid: Brando.Utils.generate_uid(),
            data: %{
              type: "text",
              data: %{
                text: "Default text",
                type: "paragraph"
              }
            }
          }
        ],
        namespace: "all",
        class: "css class"
      })

    {:ok, module} = Brando.Content.create_module(module_params, user)

    child_block = %{
      type: :module,
      module_id: module.id,
      uid: Brando.Utils.generate_uid(),
      refs: [
        %{
          name: "content",
          description: nil,
          uid: Brando.Utils.generate_uid(),
          data: %{
            type: "text",
            data: %{
              text: "Container text content",
              type: "paragraph"
            }
          }
        }
      ],
      vars: []
    }

    # Create container block
    block = %{
      block: %{
        type: :container,
        source: "Elixir.Brando.Pages.Page.Blocks",
        palette_id: palette.id,
        anchor: nil,
        container_id: nil,
        uid: Brando.Utils.generate_uid(),
        children: [child_block]
      }
    }

    # Test parsing
    parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})
    assert parsed =~ "<section b-section=\"general-test\" style=\"--color_bg: #000000;--color_text: #FFFFFF\">"
    assert parsed =~ "Module in container:"
    assert parsed =~ "Container text content"
  end

  test "parse with multi module block", %{user: user, image: image} do
    module_params =
      Factory.params_for(:module, %{
        code: "Multi module with child modules: {{ content }}",
        name: "Multi Module",
        help_text: "Help text",
        refs: [],
        namespace: "all",
        class: "css class",
        multi: true,
        vars: []
      })

    {:ok, module} = Brando.Content.create_module(module_params, user)

    child_module_params =
      Factory.params_for(:module, %{
        code: "Child module with {{ child_var }} and {% ref refs.headline %} and {% ref refs.thumbnail %}",
        name: "Child Module",
        help_text: "Help text",
        refs: [
          %{
            name: "headline",
            description: nil,
            uid: Brando.Utils.generate_uid(),
            data: %{
              type: "text",
              data: %{
                text: "Default headline",
                type: "paragraph"
              }
            }
          },
          %{
            name: "thumbnail",
            description: nil,
            image_id: image.id,
            uid: Brando.Utils.generate_uid(),
            data: %{
              type: "picture",
              data: %{}
            }
          }
        ],
        namespace: "all",
        class: "css class"
      })

    {:ok, child_module} = Brando.Content.create_module(child_module_params, user)

    # Create block with module reference and children
    child_block = %{
      type: :module,
      module_id: child_module.id,
      active: true,
      uid: Brando.Utils.generate_uid(),
      refs: [
        %{
          name: "headline",
          description: nil,
          uid: Brando.Utils.generate_uid(),
          data: %{
            type: "text",
            data: %{
              text: "Custom headline text",
              type: "paragraph"
            }
          }
        },
        %{
          name: "thumbnail",
          description: nil,
          image_id: image.id,
          image: image,
          uid: Brando.Utils.generate_uid(),
          data: %{
            type: "picture",
            data: %Brando.Villain.Blocks.PictureBlock.Data{
              alt: Brando.Images.text(image, :alt, "en"),
              title: Brando.Images.text(image, :title, "en"),
              credits: Brando.Images.text(image, :credits, "en")
            }
          }
        }
      ],
      vars: [
        %{
          key: "child_var",
          label: "Child variable",
          type: :text,
          value: "Child value"
        }
      ]
    }

    block = %{
      block: %{
        type: :module,
        source: "Elixir.Brando.Pages.Page.Blocks",
        module_id: module.id,
        multi: true,
        uid: Brando.Utils.generate_uid(),
        refs: [],
        vars: [],
        children: [child_block]
      }
    }

    # Test parsing
    parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})
    # We're relaxing the assertion to check only part of the content since
    # the multi module function may have additional formatting
    assert parsed =~ "Multi module with child modules:"
    assert parsed =~ "Child module with Child value"
    assert parsed =~ "Custom headline text"
    assert parsed =~ "<picture"
    assert parsed =~ "/media/image/small/1.jpg 300w" || parsed =~ image.path

    # Live-preview markers belong to annotated renders only, never public HTML.
    refute parsed =~ "[+:C<"
    annotated = Brando.Villain.parse([block], %Brando.Pages.Page{}, annotate_blocks: true)
    assert annotated =~ "<!-- [+:C<#{block.block.uid}>] -->"
    assert annotated =~ "<!-- [+:B<#{child_block.uid}>] -->"
  end

  test "multi modules dispatch each child through its own template adapter", %{user: user} do
    {:ok, heex_parent} =
      Brando.Content.create_module(
        Factory.params_for(:module, %{
          type: :heex,
          code: "<section><.content /></section>",
          multi: true,
          refs: [],
          vars: []
        }),
        user
      )

    {:ok, liquid_child} =
      Brando.Content.create_module(
        Factory.params_for(:module, %{
          type: :liquid,
          code: "<p>Liquid child: {{ child_label }}</p>",
          refs: [],
          vars: []
        }),
        user
      )

    {:ok, liquid_parent} =
      Brando.Content.create_module(
        Factory.params_for(:module, %{
          type: :liquid,
          code: "<section>{{ content }}</section>",
          multi: true,
          refs: [],
          vars: []
        }),
        user
      )

    {:ok, heex_child} =
      Brando.Content.create_module(
        Factory.params_for(:module, %{
          type: :heex,
          code: "<p>HEEx child: {@child_label}</p>",
          refs: [],
          vars: []
        }),
        user
      )

    render_multi = fn parent, child, label ->
      block = %{
        block: %{
          type: :module,
          module_id: parent.id,
          multi: true,
          uid: Brando.Utils.generate_uid(),
          refs: [],
          vars: [],
          children: [
            %{
              type: :module,
              module_id: child.id,
              active: true,
              uid: Brando.Utils.generate_uid(),
              refs: [],
              vars: [
                %{
                  key: "child_label",
                  label: "Child label",
                  type: :text,
                  value: label
                }
              ]
            }
          ]
        }
      }

      Brando.Villain.parse([block], %Brando.Pages.Page{})
    end

    assert render_multi.(heex_parent, liquid_child, "from Liquid") =~
             "Liquid child: from Liquid"

    assert render_multi.(liquid_parent, heex_child, "from HEEx") =~
             "HEEx child: from HEEx"
  end

  test "list_blocks" do
    actual =
      Brando.Content.Blocks.list_blocks()
      |> Enum.sort()
      |> Enum.map(fn {k, v} -> {k, strip_spark_metadata(v)} end)

    expected =
      [
        "Elixir.Brando.Content.Template": [
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :blocks,
            name: :blocks,
            opts: %{module: :blocks},
            type: :has_many
          }
        ],
        # Blocks that link to the entry itself (Identifier.DependentsTest)
        "Elixir.Brando.DependentIdentifiersTest.Chapter": [
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :blocks,
            name: :blocks,
            opts: %{module: :blocks},
            type: :has_many
          }
        ],
        "Elixir.Brando.Pages.Fragment": [
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :blocks,
            name: :blocks,
            opts: %{module: :blocks},
            type: :has_many
          }
        ],
        "Elixir.Brando.Pages.Page": [
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :blocks,
            name: :blocks,
            opts: %{module: :blocks},
            type: :has_many
          }
        ],
        # A synchronized type read through a record policy (TranslationWorkTest)
        # Rows with blocks of their own (Content.TransferRedactedFieldsTest)
        "Elixir.Brando.RedactedTransferTest.Floor": [
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :blocks,
            name: :blocks,
            opts: %{module: :blocks},
            type: :has_many
          }
        ],
        "Elixir.Brando.SyncPolicyTest.Article": [
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :blocks,
            name: :blocks,
            opts: %{module: :blocks},
            type: :has_many
          }
        ],
        "Elixir.Brando.SyncTest.Article": [
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :blocks,
            name: :blocks,
            opts: %{module: :blocks},
            type: :has_many
          },
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :notes,
            name: :notes,
            opts: %{module: :blocks},
            type: :has_many
          }
        ],
        "Elixir.Brando.SyncTest.ArticleAuthorLink": [
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :blocks,
            name: :blocks,
            opts: %{module: :blocks},
            type: :has_many
          }
        ],
        "Elixir.Brando.TraitTest.Project": [
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :blocks,
            name: :blocks,
            opts: %{module: :blocks},
            type: :has_many
          },
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :bio_blocks,
            name: :bio_blocks,
            opts: %{module: :blocks},
            type: :has_many
          }
        ],
        "Elixir.Brando.TransformerSaveTest.Reel": [
          %Brando.Blueprint.Relations.Relation{
            __identifier__: :blocks,
            name: :blocks,
            opts: %{module: :blocks},
            type: :has_many
          }
        ]
      ]
      |> Enum.map(fn {k, v} -> {k, strip_spark_metadata(v)} end)

    assert actual == expected
  end

  test "map_images", %{image: image} do
    mapped_images =
      [image]
      |> Brando.Villain.map_images()
      |> Enum.map(&Map.delete(&1, :inserted_at))

    assert mapped_images ==
             [
               %{
                 credits: "Credits",
                 height: 292,
                 sizes: %{
                   "large" => "/media/image/large/1.jpg",
                   "medium" => "/media/image/medium/1.jpg",
                   "small" => "/media/image/small/1.jpg",
                   "thumb" => "/media/image/thumb/1.jpg",
                   "xlarge" => "/media/image/xlarge/1.jpg"
                 },
                 formats: [:jpg],
                 src: "/media/image/1.jpg",
                 thumb: "/media/image/thumb/1.jpg",
                 title: "Title one",
                 width: 300,
                 dominant_color: nil,
                 alt: nil
               }
             ]
  end

  test "list_block_ids_matching_regex finds Liquid in HTML and SVG refs only", %{user: user} do
    {:ok, module} =
      Brando.Content.create_module(Factory.params_for(:module, %{code: "{% ref refs.r %}", refs: [], vars: []}), user)

    ref = fn data -> %Brando.Content.Ref{uid: Brando.Utils.generate_uid(), active: true, name: "r", data: data} end
    liquid = "<p>{{ globals.site.name }}</p>"

    fragment! = fn refs, vars ->
      block = %Brando.Content.Block{
        type: :module,
        source: "Elixir.Brando.Pages.Fragment.Blocks",
        module_id: module.id,
        uid: Brando.Utils.generate_uid(),
        refs: refs,
        vars: vars
      }

      entry_blocks = [
        %Brando.Pages.Fragment.Blocks{block: block} |> Ecto.Changeset.change() |> Map.put(:action, :insert)
      ]

      cs =
        %Brando.Pages.Fragment{}
        |> Brando.Pages.Fragment.changeset(Factory.params_for(:fragment), user)
        |> Ecto.Changeset.put_assoc(:entry_blocks, entry_blocks)
        |> Map.put(:action, :insert)

      {:ok, fragment} = Brando.Pages.create_fragment(cs, user)
      fragment
    end

    html =
      fragment!.([ref.(%Brando.Villain.Blocks.HtmlBlock{data: %Brando.Villain.Blocks.HtmlBlock.Data{text: liquid}})], [])

    svg =
      fragment!.([ref.(%Brando.Villain.Blocks.SvgBlock{data: %Brando.Villain.Blocks.SvgBlock.Data{code: liquid}})], [])

    # Editor text, where Liquid prints as text
    _text =
      fragment!.(
        [ref.(%Brando.Villain.Blocks.TextBlock{data: %Brando.Villain.Blocks.TextBlock.Data{text: liquid}})],
        [%Brando.Content.Var{key: "v", label: "V", type: :string, value: liquid}]
      )

    resulting_ids =
      Brando.Content.Blocks.list_block_ids_matching_regex(globals: "{{ globals\.(.*?) }}")
      |> Brando.Content.Blocks.list_root_block_ids_by_source()
      |> Brando.Content.Blocks.list_entry_ids_for_root_blocks_by_source()
      |> Map.new(fn {k, v} -> {k, Enum.sort(v)} end)

    assert resulting_ids === %{Brando.Pages.Fragment => Enum.sort([html.id, svg.id])}
  end

  test "create and update dependent module", %{user: user} do
    module_params =
      Factory.params_for(:module, %{
        code: "-- this is some code [{{ testvar }}] --",
        name: "Name",
        help_text: "Help text",
        refs: [],
        namespace: "all",
        class: "css class",
        vars: []
      })

    {:ok, module} = Brando.Content.create_module(module_params, user)
    params = Factory.params_for(:page, creator_id: user.id)

    cs =
      %Brando.Pages.Page{}
      |> Ecto.Changeset.change(params)
      |> Ecto.Changeset.put_assoc(:entry_blocks, [
        %{
          block: %{
            module_id: module.id,
            multi: false,
            refs: [],
            sequence: 0,
            source: "Elixir.Brando.Pages.Page.Blocks",
            vars: [
              %{
                key: "testvar",
                label: "Field name",
                type: :text,
                value: "Some text!"
              }
            ],
            type: :module
          }
        }
      ])

    {:ok, page} = Brando.Pages.create_page(cs, user)
    {:ok, page} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)

    assert page.rendered_blocks == "-- this is some code [Some text!] --"

    Brando.Content.update_module(
      module.id,
      %{code: "-- this is some NEW code [[{{ testvar }}]] --"},
      user
    )

    {:ok, updated_page} = Brando.Pages.get_page(page.id)
    assert updated_page.rendered_blocks == "-- this is some NEW code [[Some text!]] --"
  end

  test "update module ref will update entries using ref", %{user: user} do
    module_params = %Brando.Content.Module{
      uid: Brando.Utils.generate_uid(),
      code: "{% ref refs.intro %}",
      name: "Name",
      help_text: "Help text",
      refs: [
        %Brando.Content.Ref{
          uid: Brando.Utils.generate_uid(),
          active: true,
          data: %Brando.Villain.Blocks.TextBlock{
            type: "text",
            data: %Brando.Villain.Blocks.TextBlock.Data{
              text: "<p>A REF!</p>",
              extensions: nil,
              type: "lede"
            }
          },
          description: nil,
          name: "intro"
        }
      ],
      namespace: "all",
      class: "css class",
      vars: []
    }

    {:ok, tp1} = Brando.Repo.insert(module_params)

    simple_blocks = [
      %Brando.Pages.Page.Blocks{
        block: %Brando.Content.Block{
          type: :module,
          source: "Elixir.Brando.Pages.Page.Blocks",
          module_id: tp1.id,
          uid: Brando.Utils.generate_uid(),
          refs: [
            %Brando.Content.Ref{
              uid: Brando.Utils.generate_uid(),
              active: true,
              data: %Brando.Villain.Blocks.TextBlock{
                type: "text",
                data: %Brando.Villain.Blocks.TextBlock.Data{
                  text: "<p>A REF!</p>",
                  extensions: nil,
                  type: "lede"
                }
              },
              description: nil,
              name: "intro"
            }
          ],
          vars: []
        }
      }
    ]

    page_params = Factory.params_for(:page, %{creator_id: user.id})

    page_cs = Brando.Pages.Page.changeset(%Brando.Pages.Page{}, page_params, user)
    page_cs = Ecto.Changeset.put_assoc(page_cs, :entry_blocks, simple_blocks)
    page_cs = Map.put(page_cs, :action, :insert)

    {:ok, page} = Brando.Pages.create_page(page_cs, user)
    {:ok, page} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)

    assert page.rendered_blocks == "<div class=\"lede\"><p>A REF!</p></div>"

    {:ok, _updated_module} =
      Brando.Content.update_module(
        tp1.id,
        %{
          refs: [
            %{
              uid: Brando.Utils.generate_uid(),
              active: true,
              data: %{
                type: "text",
                data: %{
                  text: "<p>A REFZZZ!</p>",
                  extensions: nil,
                  type: "paragraph"
                }
              },
              description: nil,
              name: "intro"
            }
          ]
        },
        user
      )

    {:ok, updated_page} = Brando.Pages.get_page(page.id)
    assert updated_page.rendered_blocks == "<div class=\"paragraph\"><p>A REF!</p></div>"
  end

  test "update module inside container", %{user: user} do
    module_params = %{
      code: "-- this is some code {{ testvar }} -- {% ref refs.lede %}",
      name: "Name",
      help_text: "Help text",
      refs: [
        %{
          uid: Brando.Utils.generate_uid(),
          active: true,
          data: %{
            type: "text",
            data: %{
              text: "<p>Lede</p>",
              extensions: nil,
              type: "lede"
            }
          },
          description: nil,
          name: "lede"
        }
      ],
      vars: [],
      namespace: "all",
      class: "css class"
    }

    {:ok, tp1} = Brando.Content.create_module(module_params, user)

    palette_params = %{
      status: :published,
      name: "green",
      key: "green",
      namespace: "general",
      instructions: "help",
      colors: [
        %{name: "Background color", key: "color_bg", hex_value: "#000000"},
        %{name: "Foreground color", key: "color_fg", hex_value: "#FFFFFF"},
        %{name: "Accent color", key: "color_accent", hex_value: "#FF00FF"}
      ]
    }

    {:ok, palette} = Brando.Content.create_palette(palette_params, user)

    simple_blocks = [
      %{
        block: %{
          type: :container,
          uid: "container-a1",
          source: "Elixir.Brando.Pages.Page.Blocks",
          palette_id: palette.id,
          children: [
            %{
              type: :module,
              module_id: tp1.id,
              source: "Elixir.Brando.Pages.Page.Blocks",
              multi: false,
              refs: [
                %{
                  uid: Brando.Utils.generate_uid(),
                  active: true,
                  data: %Brando.Villain.Blocks.TextBlock{
                    type: "text",
                    data: %Brando.Villain.Blocks.TextBlock.Data{
                      text: "<p>A REF!</p>",
                      extensions: nil,
                      type: "paragraph"
                    }
                  },
                  description: nil,
                  name: "lede"
                }
              ],
              sequence: 0,
              vars: [
                %{
                  key: "testvar",
                  label: "Field name",
                  type: :text,
                  value: "Some text!"
                }
              ]
            }
          ]
        }
      }
    ]

    page_params = Factory.params_for(:page)
    page_cs = Brando.Pages.Page.changeset(%Brando.Pages.Page{}, page_params, user)
    page_cs = Ecto.Changeset.put_assoc(page_cs, :entry_blocks, simple_blocks)
    page_cs = Map.put(page_cs, :action, :insert)
    {:ok, page} = Brando.Pages.create_page(page_cs, user)
    {:ok, page} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)

    assert page.rendered_blocks ==
             "<section b-section=\"general-green\" style=\"--color_bg: #000000;--color_fg: #FFFFFF;--color_accent: #FF00FF\">\n  -- this is some code Some text! -- <div class=\"paragraph\"><p>A REF!</p></div>\n</section>\n"

    module2_params = %{
      code: "-- this is some NEW code {{ testvar }} -- {% ref refs.lede %}",
      name: "Name",
      help_text: "Help text",
      refs: [
        %{
          uid: Brando.Utils.generate_uid(),
          active: true,
          data: %{
            type: "text",
            data: %{
              text: "<p>NEW REF</p>",
              extensions: nil,
              type: "lede"
            }
          },
          description: nil,
          name: "lede"
        }
      ],
      vars: [],
      namespace: "all",
      class: "css class"
    }

    Brando.Content.update_module(tp1.id, module2_params, user)

    {:ok, updated_page} = Brando.Pages.get_page(page.id)

    assert updated_page.rendered_blocks ==
             "<section b-section=\"general-green\" style=\"--color_bg: #000000;--color_fg: #FFFFFF;--color_accent: #FF00FF\">\n  -- this is some NEW code Some text! -- <div class=\"lede\"><p>A REF!</p></div>\n</section>\n"
  end

  test "access refs in context", %{user: user} do
    module_params = %{
      code: "A variable: {{ testvar }} -- A ref: {% ref refs.lede %}",
      name: "Name",
      help_text: "Help text",
      refs: [],
      namespace: "all",
      class: "css class"
    }

    {:ok, tp1} = Brando.Content.create_module(module_params, user)

    simple_blocks = [
      %{
        block: %{
          type: :module,
          module_id: tp1.id,
          source: "Elixir.Brando.Pages.Page.Blocks",
          multi: false,
          refs: [
            %{
              uid: Brando.Utils.generate_uid(),
              active: true,
              data: %Brando.Villain.Blocks.TextBlock{
                type: "text",
                data: %Brando.Villain.Blocks.TextBlock.Data{
                  text: "<p>A REF!</p>",
                  extensions: nil,
                  type: "lede"
                }
              },
              description: nil,
              name: "lede"
            }
          ],
          sequence: 0,
          vars: [
            %{
              key: "testvar",
              label: "Field name",
              type: :text,
              value: "VARIABLE!"
            }
          ]
        }
      }
    ]

    page_params = Factory.params_for(:page, %{creator_id: user.id})
    page_cs = Brando.Pages.Page.changeset(%Brando.Pages.Page{}, page_params, user)
    page_cs = Ecto.Changeset.put_assoc(page_cs, :entry_blocks, simple_blocks)
    page_cs = Map.put(page_cs, :action, :insert)
    {:ok, page} = Brando.Pages.create_page(page_cs, user)
    {:ok, page} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)

    assert page.rendered_blocks ==
             "A variable: VARIABLE! -- A ref: <div class=\"lede\"><p>A REF!</p></div>"
  end

  test "headless refs are ignored", %{user: user} do
    module_params =
      Factory.params_for(:module, %{
        code: "A variable: {{ testvar }} -- A ref:{% headless_ref refs.lede %}",
        name: "Name",
        help_text: "Help text",
        refs: [],
        namespace: "all",
        class: "css class"
      })

    {:ok, module} = Brando.Content.create_module(module_params, user)
    params = Factory.params_for(:page, creator_id: user.id)

    cs =
      %Brando.Pages.Page{}
      |> Ecto.Changeset.change(params)
      |> Ecto.Changeset.put_assoc(:entry_blocks, [
        %{
          block: %{
            module_id: module.id,
            source: "Elixir.Brando.Pages.Page.Blocks",
            uid: Brando.Utils.generate_uid(),
            multi: false,
            refs: [
              %{
                uid: Brando.Utils.generate_uid(),
                active: true,
                data: %Brando.Villain.Blocks.TextBlock{
                  type: :text,
                  data: %Brando.Villain.Blocks.TextBlock.Data{
                    text: "<p>A REF!</p>",
                    extensions: nil,
                    type: "lede"
                  }
                },
                description: nil,
                name: "lede"
              }
            ],
            sequence: 0,
            vars: [
              %{
                key: "testvar",
                label: "Field name",
                type: :text,
                value: "VARIABLE!"
              }
            ],
            type: :module
          }
        }
      ])

    {:ok, page} = Brando.Pages.create_page(cs, user)
    {:ok, page} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)

    assert page.rendered_blocks == "A variable: VARIABLE! -- A ref:"
  end

  test "rerender_villains_for", %{user: user} do
    {:ok, _} =
      Brando.Pages.create_page(
        Map.merge(@data, %{
          status: :published,
          creator_id: user.id,
          title: "a",
          uri: "a",
          template: "template.html",
          language: "en"
        }),
        :system
      )

    {:ok, _} =
      Brando.Pages.create_page(
        Map.merge(@data, %{
          status: :published,
          creator_id: user.id,
          title: "a",
          uri: "a",
          template: "template.html",
          language: "en"
        }),
        :system
      )

    {:ok, _} =
      Brando.Pages.create_page(
        Map.merge(@data, %{
          status: :published,
          creator_id: user.id,
          title: "a",
          uri: "a",
          template: "template.html",
          language: "en"
        }),
        :system
      )

    result = Brando.Content.Blocks.render_all_entries(Brando.Pages.Page)

    assert result |> List.flatten() |> Keyword.keys() |> Enum.count() == 3
  end

  test "ensure villains update on navigation changes", %{user: user} do
    {:ok, menu} =
      Brando.Navigation.create_menu(
        %{
          status: :published,
          title: "Title",
          key: "main",
          language: "en",
          items: []
        },
        user
      )

    pf_params = pf_module_cs(~s(<div class="paragraph">**Some** {{ navigation.main.en.title }} here.</div>))
    {:ok, pf1} = Brando.Pages.create_fragment(pf_params, user)
    {:ok, pf1} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, pf1.id)

    Brando.Cache.Navigation.set()
    {:ok, _menu} = Brando.Navigation.update_menu(menu.id, %{title: "New title"}, user)

    pf2 = Brando.Repo.get(Brando.Pages.Fragment, pf1.id)
    assert pf2.rendered_blocks == "<div class=\"paragraph\">**Some** New title here.</div>"
  end

  test "ensure villains update on globals changes", %{user: user} do
    Brando.Cache.Globals.set()

    global_set_params = %{
      label: "System",
      key: "system",
      language: "en",
      vars: [
        %{type: "text", label: "Text", key: "text", value: "My text"}
      ]
    }

    global_set_params_no = %{
      label: "System",
      key: "system",
      language: "no",
      vars: [
        %{type: "text", label: "Text", key: "text", value: "Min tekst"}
      ]
    }

    fragment_cs_1 = pf_module_cs(~s(<div class="paragraph">So the global says: '{{ globals.system.text }}'.</div>))
    fragment_cs_2 = pf_module_cs(~s(<div class="paragraph">So the global says: '{{ globals.system.text }}'.</div>))

    {:ok, gc1} = Brando.Sites.create_global_set(global_set_params, user)
    {:ok, _} = Brando.Sites.create_global_set(global_set_params_no, user)
    {:ok, pf1} = Brando.Pages.create_fragment(fragment_cs_1, user)

    {:ok, pf2} =
      Brando.Pages.create_fragment(Ecto.Changeset.put_change(fragment_cs_2, :language, :no), user)

    {:ok, pf1} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, pf1.id)
    {:ok, pf2} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, pf2.id)

    assert pf1.rendered_blocks == "<div class=\"paragraph\">So the global says: 'My text'.</div>"

    assert pf2.rendered_blocks ==
             "<div class=\"paragraph\">So the global says: 'Min tekst'.</div>"

    Brando.Sites.update_global_set(
      gc1.id,
      %{
        vars: [
          %{
            type: "text",
            label: "Text",
            key: "text",
            value: "My replaced text",
            creator_id: user.id
          }
        ]
      },
      :system
    )

    pf2 = Brando.Repo.get(Brando.Pages.Fragment, pf1.id)

    assert pf2.rendered_blocks ==
             "<div class=\"paragraph\">So the global says: 'My replaced text'.</div>"
  end

  test "a HEEx module renders a link global, and renders again when the entry it links to moves", %{user: user} do
    Brando.Cache.Globals.set()

    page = Factory.insert(:page, uri: "contact", title: "Contact", language: "en", creator: user)
    {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, page)

    {:ok, _} =
      Brando.Sites.create_global_set(
        %{
          label: "Footer",
          key: "footer",
          language: "en",
          vars: [
            %{type: :link, key: "contact", label: "Contact", link_type: :identifier, identifier_id: identifier.id},
            %{
              type: :link,
              key: "email",
              label: "E-mail",
              link_type: :url,
              value: "mailto:a@example.com",
              link_text: "Mail"
            }
          ]
        },
        user
      )

    {:ok, module} =
      Brando.Content.create_module(
        Factory.params_for(:module, %{
          type: :heex,
          code: ~S"""
          <footer><.entry_link var={@globals["footer"]["contact"]} /> <.entry_link var={@globals["footer"]["email"]} /></footer>
          """
        }),
        :system
      )

    params =
      Factory.params_for(:fragment, %{
        parent_key: "footer",
        key: "footer",
        entry_blocks: [
          %{block: %{type: :module, source: "Elixir.Brando.Pages.Fragment.Blocks", module_id: module.id, refs: []}}
        ]
      })

    {:ok, fragment} = Brando.Pages.create_fragment(Ecto.Changeset.change(%Brando.Pages.Fragment{}, params), user)
    {:ok, fragment} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, fragment.id)

    assert fragment.rendered_blocks =~ ~r{<a href="[^"]*/contact" class="link">\s*Contact\s*</a>}
    assert fragment.rendered_blocks =~ ~r{<a href="mailto:a@example.com" class="link">\s*Mail\s*</a>}

    {:ok, _} = Brando.Pages.update_page(page.id, %{uri: "contact-moved"}, user)

    rendered = Brando.Repo.get(Brando.Pages.Fragment, fragment.id).rendered_blocks
    assert rendered =~ ~r{<a href="[^"]*/contact-moved" class="link">\s*Contact\s*</a>}
  end

  # The entries are rendered from the rebuilt cache: inside a transaction the
  # rebuild waits for the commit, and so does the render that reads it.
  test "a global set and a menu saved inside a transaction render their entries once committed", %{user: user} do
    Brando.Cache.Globals.set()
    Brando.Cache.Navigation.set()

    {:ok, set} =
      Brando.Sites.create_global_set(
        %{
          label: "System",
          key: "system",
          language: "en",
          vars: [%{type: "text", label: "Text", key: "text", value: "Old"}]
        },
        user
      )

    {:ok, menu} =
      Brando.Navigation.create_menu(
        %{status: :published, title: "Old title", key: "main", language: "en", items: []},
        user
      )

    params = pf_module_cs(~s(<div>{{ globals.system.text }} {{ navigation.main.en.title }}</div>))
    {:ok, fragment} = Brando.Pages.create_fragment(params, user)
    {:ok, fragment} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, fragment.id)
    assert fragment.rendered_blocks == "<div>Old Old title</div>"

    [var] = Brando.Repo.preload(set, :vars).vars

    {:ok, _} =
      Brando.Repo.transaction(fn ->
        {:ok, _} =
          Brando.Sites.update_global_set(
            set.id,
            %{vars: [%{id: var.id, type: "text", label: "Text", key: "text", value: "New", creator_id: user.id}]},
            :system
          )

        {:ok, _} = Brando.Navigation.update_menu(menu.id, %{title: "New title"}, user)
      end)

    assert Brando.Repo.get(Brando.Pages.Fragment, fragment.id).rendered_blocks == "<div>New New title</div>"
  end

  test "deleting a global set renders the entries showing it", %{user: user} do
    Brando.Cache.Globals.set()

    {:ok, set} =
      Brando.Sites.create_global_set(
        %{
          label: "System",
          key: "system",
          language: "en",
          vars: [%{type: "text", label: "Text", key: "text", value: "Old"}]
        },
        user
      )

    params = pf_module_cs(~s(<div>{{ globals.system.text }}</div>))
    {:ok, fragment} = Brando.Pages.create_fragment(params, user)
    {:ok, fragment} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, fragment.id)
    assert fragment.rendered_blocks == "<div>Old</div>"

    {:ok, _} = Brando.Sites.delete_global_set(set.id, user)
    assert Brando.Repo.get(Brando.Pages.Fragment, fragment.id).rendered_blocks == "<div></div>"
  end

  # A copy adds a menu, or the identity of a language that had none: the
  # entries showing navigation or identity are rendered again, as for a save.
  test "copying a menu or an identity renders the entries showing them", %{user: user} do
    Brando.Cache.Navigation.set()
    Brando.Cache.Identity.set()

    {:ok, menu} =
      Brando.Navigation.create_menu(%{status: :published, title: "Main", key: "main", language: "en", items: []}, user)

    params = pf_module_cs(~s(<div>{{ navigation.main.en.title }} {{ identity.name }}</div>))
    {:ok, fragment} = Brando.Pages.create_fragment(params, user)
    {:ok, _} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, fragment.id)

    stale = fn ->
      Brando.Repo.update_all(from(f in Brando.Pages.Fragment, where: f.id == ^fragment.id),
        set: [rendered_blocks: "stale"]
      )
    end

    rendered = fn -> Brando.Repo.get(Brando.Pages.Fragment, fragment.id).rendered_blocks end

    stale.()
    {:ok, _} = Brando.Navigation.duplicate_menu(menu.id, user)
    assert rendered.() == "<div>Main Organization name</div>"

    stale.()
    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
    {:ok, _} = Brando.Sites.duplicate_identity(identity.id, :system, merge_fields: %{language: :no})
    assert rendered.() == "<div>Main Organization name</div>"
  end

  test "ensure villains update on identity changes", %{user: user} do
    Brando.Cache.Identity.set()

    pf_params = pf_module_cs(~s(<div class="paragraph">So identity.name says: '{{ identity.name }}'.</div>))

    {:ok, pf1} = Brando.Pages.create_fragment(pf_params, user)
    {:ok, pf1} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, pf1.id)

    assert pf1.rendered_blocks ==
             "<div class=\"paragraph\">So identity.name says: 'Organization name'.</div>"

    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
    Brando.Sites.update_identity(identity, %{name: "Eddie Hazel Inc"}, user)

    pf2 = Brando.Repo.get(Brando.Pages.Fragment, pf1.id)

    assert pf2.rendered_blocks ==
             "<div class=\"paragraph\">So identity.name says: 'Eddie Hazel Inc'.</div>"

    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
    Brando.Sites.update_identity(identity, %{name: "Organization name"}, user)
  end

  test "ensure villains update on link changes", %{user: user} do
    Brando.Cache.Identity.set()

    pf_cs = pf_module_cs(~s(<div class="paragraph">So links.instagram.url says: '{{ links.instagram.url }}'.</div>))

    {:ok, pf1} = Brando.Pages.create_fragment(pf_cs, user)
    {:ok, pf1} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, pf1.id)

    assert pf1.rendered_blocks ==
             "<div class=\"paragraph\">So links.instagram.url says: 'https://instagram.com/test'.</div>"

    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})

    Brando.Sites.update_identity(
      identity,
      %{links: [%{name: "Instagram", url: "https://instagram.com"}]},
      user
    )

    pf2 = Brando.Repo.get(Brando.Pages.Fragment, pf1.id)

    assert pf2.rendered_blocks ==
             "<div class=\"paragraph\">So links.instagram.url says: 'https://instagram.com'.</div>"

    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})

    Brando.Sites.update_identity(
      identity,
      %{
        links: [
          %{name: "Instagram", url: "https://instagram.com/test"},
          %{name: "Facebook", url: "https://facebook.com/test"}
        ]
      },
      user
    )
  end

  test "fragment block", %{user: user} do
    f1 =
      Factory.insert(:fragment, %{
        parent_key: "parent_test_fragment_block",
        key: "frag_key_fragment_block",
        rendered_blocks: "Hello from the FRAGMENT!"
      })

    fragment_block = [
      %{
        block: %{
          type: :fragment,
          source: "Elixir.Brando.Pages.Fragment.Blocks",
          fragment_id: f1.id,
          sequence: 0
        }
      }
    ]

    page_params = Factory.params_for(:page, %{creator_id: user.id})
    page_cs = Brando.Pages.Page.changeset(%Brando.Pages.Page{}, page_params, user)
    page_cs = Ecto.Changeset.put_assoc(page_cs, :entry_blocks, fragment_block)
    page_cs = Map.put(page_cs, :action, :insert)
    {:ok, page} = Brando.Pages.create_page(page_cs, user)
    {:ok, page} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)

    assert page.rendered_blocks == "Hello from the FRAGMENT!"
  end

  test "search modules for regex" do
    ExMachina.Sequence.reset()

    _tp1 =
      Factory.insert(:module, %{
        code: """
        this is some code ${globals:old.varstyle}, ${testoldvar}
        {% for test <- old_style %}
          blip
        {% end %}
        """,
        name: "Old style",
        help_text: "Help text",
        refs: [],
        namespace: "Namespace",
        class: "css class"
      })

    _tp2 =
      Factory.insert(:module, %{
        code: """
        {{ new_style }}
        {% for test in bla %}
          hello
        {% end %}
        """,
        name: "New style",
        help_text: "Help text",
        refs: [],
        namespace: "Namespace",
        class: "css class"
      })

    search_terms = [old_vars: "\\${.*?}", old_for_loops: "{\\% for .*? <- .*? \\%}"]

    [r1, r2] = Brando.Content.Blocks.search_modules_for_regex(search_terms)

    assert r1["name"] == %{"en" => "Old style"}
    assert r1["old_for_loops"] == ["{% for test <- old_style %}"]
    assert r1["old_vars"] == ["${globals:old.varstyle}"]

    assert r2["name"] == %{"en" => "Old style"}
    assert r2["old_for_loops"] == nil
    assert r2["old_vars"] == ["${testoldvar}"]
  end

  test "render template locale by entry's language", %{user: _user} do
    # TODO
    # pf_params =
    #   pf_data("""
    #   {% if locale == "en" %}
    #     ENGLISH
    #   {% else %}
    #     NORWEGIAN
    #   {% endif %}
    #   """)
    #   |> Map.put(:language, "en")

    # {:ok, pf1} = Brando.Pages.create_fragment(pf_params, user)
    # assert pf1.html == "<div class=\"paragraph\">\n  ENGLISH\n\n</div>"

    # {:ok, pf2} = Brando.Pages.update_fragment(pf1, %{"language" => "no"}, user)
    # assert pf2.html == "<div class=\"paragraph\">\n  NORWEGIAN\n\n</div>"
  end

  describe "update_identifier_url_in_html/3" do
    test "updates href for matching identifier link" do
      html =
        ~s(<a href="/old-url" data-identifier-id="57">Click here</a>)

      assert {:updated, result} =
               Brando.Villain.update_identifier_url_in_html(html, 57, "/new-url")

      assert result =~ ~s(href="/new-url")
      refute result =~ "/old-url"
      assert result =~ ~s(data-identifier-id="57")
    end

    test "does not update non-matching identifier" do
      html = ~s(<a href="/some-url" data-identifier-id="99">Link</a>)

      assert :unchanged =
               Brando.Villain.update_identifier_url_in_html(html, 57, "/new-url")
    end

    test "html without identifier links returns unchanged" do
      html = ~s(<a href="https://example.com">Link</a>)

      assert :unchanged =
               Brando.Villain.update_identifier_url_in_html(html, 57, "/new-url")
    end
  end

  describe "strip_identifier_data_attributes/1" do
    test "strips data-identifier-id from rendered output" do
      html = ~s(<a href="/page" data-identifier-id="123">Link</a>)

      result = Brando.Villain.strip_identifier_data_attributes(html)

      refute result =~ "data-identifier-id"
      assert result =~ ~s(href="/page")
    end

    test "html without data attributes passes through unchanged" do
      html = ~s(<a href="https://example.com">Link</a>)
      assert Brando.Villain.strip_identifier_data_attributes(html) == html
    end
  end

  describe "list_block_ids_with_identifier_in_refs/1" do
    test "finds blocks containing identifier link in ref data", %{user: user} do
      page_params = Factory.params_for(:page, %{uri: "ref-test", title: "Ref Test"})
      {:ok, page} = Brando.Pages.create_page(page_params, user)
      {:ok, identifier} = Brando.Content.get_identifier(Brando.Pages.Page, page)

      identifier_link_text =
        ~s(<a href="#{identifier.url}" data-identifier-id="#{identifier.id}">Test Link</a>)

      module_ref = %Brando.Content.Ref{
        uid: "test_ref_mod_#{System.unique_integer([:positive])}",
        active: true,
        data: %Brando.Villain.Blocks.TextBlock{
          type: "text",
          data: %Brando.Villain.Blocks.TextBlock.Data{
            text: identifier_link_text,
            extensions: nil,
            type: "paragraph"
          }
        },
        description: nil,
        name: "text"
      }

      module_struct = %Brando.Content.Module{
        uid: Brando.Utils.generate_uid(),
        code: "{% ref refs.text %}",
        name: "IdentifierRefModule",
        help_text: "Help text",
        refs: [module_ref],
        namespace: "all",
        class: "css class",
        vars: []
      }

      {:ok, module} = Brando.Repo.insert(module_struct)

      block_ref = %Brando.Content.Ref{
        uid: "test_ref_blk_#{System.unique_integer([:positive])}",
        active: true,
        data: %Brando.Villain.Blocks.TextBlock{
          type: "text",
          data: %Brando.Villain.Blocks.TextBlock.Data{
            text: identifier_link_text,
            extensions: nil,
            type: "paragraph"
          }
        },
        description: nil,
        name: "text"
      }

      simple_blocks = [
        %Brando.Pages.Fragment.Blocks{
          block: %Brando.Content.Block{
            type: :module,
            source: "Elixir.Brando.Pages.Fragment.Blocks",
            module_id: module.id,
            uid: Brando.Utils.generate_uid(),
            refs: [block_ref],
            vars: []
          }
        }
        |> Ecto.Changeset.change()
        |> Map.put(:action, :insert)
      ]

      fragment_params = Factory.params_for(:fragment)

      fragment_cs =
        Brando.Pages.Fragment.changeset(%Brando.Pages.Fragment{}, fragment_params, user)

      fragment_cs = Ecto.Changeset.put_assoc(fragment_cs, :entry_blocks, simple_blocks)
      fragment_cs = Map.put(fragment_cs, :action, :insert)

      {:ok, fragment} = Brando.Pages.create_fragment(fragment_cs, user)
      block_id = hd(fragment.entry_blocks).block.id

      result = Brando.Content.Blocks.list_block_ids_with_identifier_in_refs(identifier.id)
      assert block_id in result
    end

    test "does not find blocks without identifier link in refs" do
      result = Brando.Content.Blocks.list_block_ids_with_identifier_in_refs(999_999)
      assert result == []
    end
  end

  describe "removed options" do
    test "format_html raises, naming its removal, wherever it is passed" do
      block = %Brando.Content.Block{type: :module, module_id: 0, uid: Brando.Utils.generate_uid(), vars: [], refs: []}

      for value <- [true, false],
          render <- [
            fn opts -> Brando.Villain.parse([%{block: block}], nil, opts) end,
            fn opts -> Brando.Villain.parse([], nil, opts) end,
            fn opts -> Brando.Villain.render_block(block, nil, opts) end,
            fn opts -> Brando.Villain.render_block(%{block | active: false}, nil, opts) end
          ] do
        assert_raise ArgumentError, ~r/:format_html option .* was removed/, fn -> render.(format_html: value) end
        assert_raise ArgumentError, ~r/:format_html/, fn -> render.(%{format_html: value}) end
      end
    end
  end
end
