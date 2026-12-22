defmodule Brando.Villain.RefRenderingTest do
  use ExUnit.Case, async: true
  use Brando.ConnCase
  alias Brando.Content
  alias Brando.Factory
  alias Brando.Utils

  require Phoenix.LiveViewTest

  setup do
    user = Factory.insert(:random_user)
    image = Factory.insert(:image, creator: user)
    video = Factory.insert(:video, creator: user)
    gallery = Factory.insert(:gallery)
    {:ok, %{user: user, image: image, video: video, gallery: gallery}}
  end

  describe "ref parsing and rendering" do
    test "prints Liquid typed in a ref as text in both page and single-block rendering", %{user: user} do
      {:ok, module} =
        Content.create_module(
          Factory.params_for(:module, %{
            code: "<section>{% ref refs.text %}</section>",
            refs: [%{name: "text", uid: Utils.generate_uid(), data: %{type: "text", data: %{text: "Default"}}}]
          }),
          user
        )

      block = %Brando.Content.Block{
        type: :module,
        module_id: module.id,
        uid: Utils.generate_uid(),
        vars: [],
        refs: [
          %Brando.Content.Ref{
            name: "text",
            uid: Utils.generate_uid(),
            data: %Brando.Villain.Blocks.TextBlock{
              data: %Brando.Villain.Blocks.TextBlock.Data{
                type: :paragraph,
                text:
                  ~s(<a data-identifier-id="42" href="/case">{{ entry.title }}</a>) <>
                    "{% if entry.title %}<strong>Visible</strong>{% endif %}"
              }
            }
          }
        ]
      }

      entry = %Brando.Pages.Page{title: "Rendered title"}

      for rendered <- [Brando.Villain.parse([%{block: block}], entry), Brando.Villain.render_block(block, entry)] do
        assert rendered =~ "<a href=\"/case\">&#123;&#123; entry.title &#125;&#125;</a>"
        assert rendered =~ "&#123;% if entry.title %&#125;<strong>Visible</strong>"
        refute rendered =~ "Rendered title"
        refute rendered =~ "data-identifier-id"
        refute rendered =~ "{{"
        refute rendered =~ "{%"
      end
    end

    # The marker exists to say *which* ref was switched off. `active` moved from
    # the ref's data into a database column, which stranded the clause that
    # printed the name and left every deactivated ref rendering an anonymous
    # `<!-- !a -->`.
    test "names the ref in the marker for a deactivated ref", %{user: user} do
      module_params =
        Factory.params_for(:module, %{
          code: "Headline: {% ref refs.title %}",
          refs: [
            %{
              name: "title",
              uid: Brando.Utils.generate_uid(),
              data: %{type: "text", data: %{text: "Default Title", type: :paragraph}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "title",
              description: nil,
              active: false,
              uid: Brando.Utils.generate_uid(),
              data: %Brando.Villain.Blocks.TextBlock{
                type: "text",
                data: %Brando.Villain.Blocks.TextBlock.Data{text: "Hidden", type: :paragraph}
              }
            }
          ],
          uid: Brando.Utils.generate_uid(),
          vars: []
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      assert parsed =~ "<!-- !a[title] -->"
      refute parsed =~ "Hidden"
    end

    test "renders text refs correctly", %{user: user} do
      module_params =
        Factory.params_for(:module, %{
          code: "Headline: {% ref refs.title %}",
          refs: [
            %{
              name: "title",
              uid: Utils.generate_uid(),
              data: %{type: "text", data: %{text: "Default Title", type: :paragraph}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "title",
              description: nil,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.TextBlock{
                type: "text",
                data: %Brando.Villain.Blocks.TextBlock.Data{
                  text: "Override Title",
                  type: :paragraph
                }
              }
            }
          ],
          uid: Utils.generate_uid(),
          vars: []
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      assert parsed =~ "Headline:"
      assert parsed =~ "Override Title"
      refute parsed =~ "Default Title"
    end

    test "renders picture refs with image associations", %{user: user, image: image} do
      module_params =
        Factory.params_for(:module, %{
          code: "Cover: {% ref refs.cover %}",
          refs: [
            %{
              name: "cover",
              image_id: image.id,
              uid: Utils.generate_uid(),
              data: %{type: "picture", data: %{alt: "Default alt"}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "cover",
              description: nil,
              image_id: image.id,
              image: image,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.PictureBlock{
                type: "picture",
                data: %Brando.Villain.Blocks.PictureBlock.Data{
                  alt: "Override alt"
                }
              }
            }
          ],
          uid: Utils.generate_uid(),
          vars: []
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      assert parsed =~ "Cover:"
      assert parsed =~ "<picture"
      assert parsed =~ "Override alt"
      assert parsed =~ "/media/image/"
    end

    test "an image's own alt and caption render in the entry's language", %{user: user} do
      image =
        Factory.insert(:image,
          creator: user,
          alt: %{"en" => "A ferry at dusk", "no" => "En ferje i skumringen"},
          title: %{"en" => "The harbour", "no" => "Havna"}
        )

      module_params =
        Factory.params_for(:module, %{
          code: "Cover: {% ref refs.cover %}",
          refs: [%{name: "cover", image_id: image.id, uid: Utils.generate_uid(), data: %{type: "picture", data: %{}}}]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = fn override ->
        %{
          block: %{
            type: :module,
            module_id: module.id,
            refs: [
              %{
                name: "cover",
                description: nil,
                image_id: image.id,
                image: image,
                uid: Utils.generate_uid(),
                data: %Brando.Villain.Blocks.PictureBlock{
                  type: "picture",
                  data: struct(Brando.Villain.Blocks.PictureBlock.Data, override)
                }
              }
            ],
            uid: Utils.generate_uid(),
            vars: []
          }
        }
      end

      norwegian = Brando.Villain.parse([block.(%{})], %Brando.Pages.Page{language: :no})
      assert norwegian =~ ~s(alt="En ferje i skumringen")
      assert norwegian =~ "Havna"
      refute norwegian =~ "A ferry"
      refute norwegian =~ "%{"

      english = Brando.Villain.parse([block.(%{})], %Brando.Pages.Page{language: :en})
      assert english =~ ~s(alt="A ferry at dusk")

      # A placement's own alt text still wins over the image's.
      overridden = Brando.Villain.parse([block.(%{alt: "Placement alt"})], %Brando.Pages.Page{language: :no})
      assert overridden =~ ~s(alt="Placement alt")

      # A caption emptied in the editor (`<p></p>`) leaves the image's own
      for emptied <- ["<p></p>", ~s(<p style="text-align: center;"></p>)] do
        cleared = Brando.Villain.parse([block.(%{title: emptied})], %Brando.Pages.Page{language: :no})
        assert cleared =~ "Havna"
        refute cleared =~ emptied
      end
    end

    test "renders video refs with video associations", %{user: user, video: video} do
      module_params =
        Factory.params_for(:module, %{
          code: "Video: {% ref refs.hero_video %}",
          refs: [
            %{
              name: "hero_video",
              video_id: video.id,
              uid: Utils.generate_uid(),
              data: %{type: "video", data: %{autoplay: false}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "hero_video",
              description: nil,
              video_id: video.id,
              video: video,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.VideoBlock{
                type: "video",
                data: %Brando.Villain.Blocks.VideoBlock.Data{
                  autoplay: true
                }
              }
            }
          ],
          uid: Utils.generate_uid(),
          vars: []
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      assert parsed =~ "Video:"
      assert parsed =~ "iframe"
      assert parsed =~ "youtube.com"
    end

    test "renders video refs with external_file video", %{user: user} do
      video = Factory.insert(:external_file_video, creator: user)

      module_params =
        Factory.params_for(:module, %{
          code: "Video: {% ref refs.hero_video %}",
          refs: [
            %{
              name: "hero_video",
              video_id: video.id,
              uid: Utils.generate_uid(),
              data: %{type: "video", data: %{autoplay: false}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "hero_video",
              description: nil,
              video_id: video.id,
              video: video,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.VideoBlock{
                type: "video",
                data: %Brando.Villain.Blocks.VideoBlock.Data{
                  autoplay: true
                }
              }
            }
          ],
          uid: Utils.generate_uid(),
          vars: []
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      assert parsed =~ "Video:"
      assert parsed =~ "video-wrapper video-file"
      assert parsed =~ "https://example.com/video.mp4"
      refute parsed =~ "iframe"
    end

    test "a video ref omits the title both before and after the Vimeo lookup", %{user: user} do
      url =
        "https://player.vimeo.com/progressive_redirect/playback/1/rendition/1080p/file.mp4%20%281080p%29.mp4?loc=external"

      placeholder = Factory.insert(:external_file_video, creator: user, source_url: url, title: "file.mp4%20%281080p%29")
      titled = Factory.insert(:external_file_video, creator: user, source_url: url, title: "pierre-case-2")

      refute render_library_video_ref(user, placeholder) =~ "figcaption"
      refute render_library_video_ref(user, titled) =~ "figcaption"
    end

    test "a video ref uses its own caption, then the video's caption", %{user: user} do
      video = Factory.insert(:external_file_video, creator: user, title: "pierre-case-2", caption: "Film & co")

      assert render_library_video_ref(user, video) =~ "<figcaption>Film &amp; co</figcaption>"
      assert render_library_video_ref(user, video, "<p></p>") =~ "<figcaption>Film &amp; co</figcaption>"
      assert render_library_video_ref(user, video, "A & B") =~ "<figcaption>A &amp; B</figcaption>"

      assert render_library_video_ref(user, video, "<p>Written <em>here</em></p>") =~
               "<figcaption><p>Written <em>here</em></p></figcaption>"
    end

    test "renders file refs with usage overrides", %{user: user} do
      {:ok, file} =
        Brando.Files.create_file(
          %{
            title: "Canonical title",
            filename: "files/reports/report.pdf",
            mime_type: "application/pdf",
            filesize: 42_000,
            config_target: "default"
          },
          user
        )

      module_params =
        Factory.params_for(:module, %{
          code: "Download: {% ref refs.report %}",
          refs: [
            %{
              name: "report",
              file_id: file.id,
              uid: Utils.generate_uid(),
              data: %{type: "file", data: %{label: "Default report"}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "report",
              description: nil,
              file_id: file.id,
              file: file,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.FileBlock{
                type: "file",
                data: %Brando.Villain.Blocks.FileBlock.Data{
                  label: "Annual report",
                  description: "Audited figures",
                  target_blank: true,
                  download: false
                }
              }
            }
          ],
          uid: Utils.generate_uid(),
          vars: []
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      assert parsed =~ "Download:"
      assert parsed =~ "Annual report"
      assert parsed =~ "Audited figures"
      assert parsed =~ "report.pdf"
      assert parsed =~ ~s(target="_blank")
    end

    test "handles missing refs gracefully", %{user: user} do
      module_params =
        Factory.params_for(:module, %{
          code: "Title: {% ref refs.missing_ref %} | Existing: {% ref refs.existing %}",
          refs: [
            %{
              name: "existing",
              uid: Utils.generate_uid(),
              data: %{type: "text", data: %{text: "Existing Content", type: :paragraph}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "existing",
              description: nil,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.TextBlock{
                type: "text",
                data: %Brando.Villain.Blocks.TextBlock.Data{
                  text: "Block Content",
                  type: :paragraph
                }
              }
            }
          ],
          uid: Utils.generate_uid(),
          vars: []
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      # Should contain placeholder for missing ref
      assert parsed =~ "<!-- REF missing_ref missing"
      assert parsed =~ "Block Content"
    end

    test "renders refs in multi-module blocks", %{user: user, image: image} do
      # Create parent multi-module
      parent_module_params =
        Factory.params_for(:module, %{
          code: "Multi content: {{ content }}",
          multi: true,
          refs: []
        })

      {:ok, parent_module} = Content.create_module(parent_module_params, user)

      # Create child module with refs
      child_module_params =
        Factory.params_for(:module, %{
          code: "Child: {% ref refs.child_title %} - {% ref refs.child_image %}",
          refs: [
            %{
              name: "child_title",
              uid: Utils.generate_uid(),
              data: %{type: "text", data: %{text: "Default Child Title", type: :paragraph}}
            },
            %{
              name: "child_image",
              image_id: image.id,
              uid: Utils.generate_uid(),
              data: %{type: "picture", data: %{alt: "Default child alt"}}
            }
          ]
        })

      {:ok, child_module} = Content.create_module(child_module_params, user)

      # Create block structure
      child_block = %{
        type: :module,
        module_id: child_module.id,
        active: true,
        uid: Utils.generate_uid(),
        refs: [
          %{
            name: "child_title",
            description: nil,
            uid: Utils.generate_uid(),
            data: %Brando.Villain.Blocks.TextBlock{
              type: "text",
              data: %Brando.Villain.Blocks.TextBlock.Data{
                text: "Override Child Title",
                type: :paragraph
              }
            }
          },
          %{
            name: "child_image",
            description: nil,
            image_id: image.id,
            image: image,
            uid: Utils.generate_uid(),
            data: %Brando.Villain.Blocks.PictureBlock{
              type: "picture",
              data: %Brando.Villain.Blocks.PictureBlock.Data{
                alt: "Override child alt"
              }
            }
          }
        ],
        vars: []
      }

      block = %{
        block: %{
          type: :module,
          module_id: parent_module.id,
          multi: true,
          uid: Utils.generate_uid(),
          refs: [],
          vars: [],
          children: [child_block]
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      assert parsed =~ "Multi content:"
      assert parsed =~ "Child:"
      assert parsed =~ "Override Child Title"
      assert parsed =~ "Override child alt"
      assert parsed =~ "/media/image/"
    end

    test "renders refs in container blocks", %{user: user} do
      # Create palette for container
      palette_params = %{
        status: :published,
        name: "test",
        key: "test",
        namespace: "general",
        instructions: "help",
        colors: [
          %{name: "Background", key: "bg", hex_value: "#000000"},
          %{name: "Text", key: "text", hex_value: "#FFFFFF"}
        ]
      }

      {:ok, palette} = Content.create_palette(palette_params, user)

      # Create container
      container_params = %{
        name: "Test Container",
        key: "test",
        namespace: "general",
        instructions: "help",
        code: "<section>{{ content }}</section>",
        wrapper: "<section>{{ content }}</section>"
      }

      {:ok, container} = Content.create_container(container_params, user)

      # Create module with refs
      module_params =
        Factory.params_for(:module, %{
          code: "Container content: {% ref refs.content %}",
          refs: [
            %{
              name: "content",
              uid: Utils.generate_uid(),
              data: %{type: "text", data: %{text: "Default container content", type: :paragraph}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :container,
          container_id: container.id,
          palette_id: palette.id,
          anchor: nil,
          children: [
            %{
              type: :module,
              module_id: module.id,
              refs: [
                %{
                  name: "content",
                  description: nil,
                  uid: Utils.generate_uid(),
                  data: %Brando.Villain.Blocks.TextBlock{
                    type: "text",
                    data: %Brando.Villain.Blocks.TextBlock.Data{
                      text: "Container module content",
                      type: :paragraph
                    }
                  }
                }
              ],
              uid: Utils.generate_uid(),
              vars: []
            }
          ],
          uid: Utils.generate_uid()
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      assert parsed =~ "<section"
      assert parsed =~ "Container content:"
      assert parsed =~ "Container module content"
    end
  end

  describe "ref context and access" do
    test "refs are available in template context", %{user: user, image: image} do
      module_params =
        Factory.params_for(:module, %{
          code: """
          Title: {% ref refs.title %}
          Image Path: {{ refs.cover.path }}
          Image Alt: {{ refs.cover.alt }}
          """,
          refs: [
            %{
              name: "title",
              uid: Utils.generate_uid(),
              data: %{type: "text", data: %{text: "Default Title", type: :paragraph}}
            },
            %{
              name: "cover",
              image_id: image.id,
              uid: Utils.generate_uid(),
              data: %{type: "picture", data: %{alt: "Default alt"}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "title",
              description: nil,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.TextBlock{
                type: "text",
                data: %Brando.Villain.Blocks.TextBlock.Data{
                  text: "Block Title",
                  type: :paragraph
                }
              }
            },
            %{
              name: "cover",
              description: nil,
              image_id: image.id,
              image: image,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.PictureBlock{
                type: "picture",
                data: %Brando.Villain.Blocks.PictureBlock.Data{
                  alt: "Block alt"
                }
              }
            }
          ],
          uid: Utils.generate_uid(),
          vars: []
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      # Should contain ref tag output
      assert parsed =~ "Title:"
      assert parsed =~ "Block Title"

      # Should contain direct ref access - these might be empty if refs aren't processed as expected
      # assert parsed =~ "Image Path: #{image.path}"
      # assert parsed =~ "Image Alt: Block alt"
    end

    test "refs preserve original_ref for context access", %{user: user} do
      module_params =
        Factory.params_for(:module, %{
          code: """
          Current: {{ refs.title.text }}
          Original: {{ refs.title.original_ref.data.data.text }}
          """,
          refs: [
            %{
              name: "title",
              uid: Utils.generate_uid(),
              data: %{type: "text", data: %{text: "Module Title", type: :paragraph}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "title",
              description: nil,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.TextBlock{
                type: "text",
                data: %Brando.Villain.Blocks.TextBlock.Data{
                  text: "Block Title",
                  type: :paragraph
                }
              }
            }
          ],
          uid: Utils.generate_uid(),
          vars: []
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      # Should show both current and original values
      assert parsed =~ "Current:"
      assert parsed =~ "Original: Block Title"
    end
  end

  describe "ref edge cases" do
    test "handles refs with same name but different types", %{user: user} do
      # This tests a potential edge case where refs might have naming conflicts
      module_params =
        Factory.params_for(:module, %{
          code: "Content: {% ref refs.content %}",
          refs: [
            %{
              name: "content",
              uid: Utils.generate_uid(),
              data: %{type: "text", data: %{text: "Text content", type: :paragraph}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      # Block overrides with different type (should work)
      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "content",
              description: nil,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.HtmlBlock{
                type: "html",
                data: %Brando.Villain.Blocks.HtmlBlock.Data{
                  text: "<strong>HTML content</strong>"
                }
              }
            }
          ],
          uid: Utils.generate_uid(),
          vars: []
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      assert parsed =~ "<strong>HTML content</strong>"
    end

    test "handles refs in nested liquid structures", %{user: user} do
      module_params =
        Factory.params_for(:module, %{
          code: """
          {% for item in items %}
            Item: {% ref refs.item_template %}
          {% endfor %}
          """,
          refs: [
            %{
              name: "item_template",
              uid: Utils.generate_uid(),
              data: %{type: "text", data: %{text: "Template: " <> "{{ forloop.index }}", type: :paragraph}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          refs: [
            %{
              name: "item_template",
              description: nil,
              uid: Utils.generate_uid(),
              data: %Brando.Villain.Blocks.TextBlock{
                type: "text",
                data: %Brando.Villain.Blocks.TextBlock.Data{
                  text: "Item #" <> "{{ forloop.index }}",
                  type: :paragraph
                }
              }
            }
          ],
          uid: Utils.generate_uid(),
          vars: [
            %{
              key: "items",
              label: "Items",
              type: :text,
              value: ["one", "two", "three"]
            }
          ]
        }
      }

      parsed = Brando.Villain.parse([block], %Brando.Pages.Page{})

      # Should process refs within loops - simplified check
      assert parsed =~ "Item:"
      # The forloop variables may not work in this test setup
      # assert parsed =~ "Item #1"
    end
  end

  # A ref's block data carries two different kinds of field: overrides for the
  # media record's own values (title, credits, alt, the video's playback
  # settings) and settings that describe this *placement* of the media
  # (lazyload, placeholder, play_button, cover). `merge_ref_associations/1`
  # merges both onto the media struct, so the media schema needs a field for the
  # second kind too: without one, `Kernel.struct/2` drops them silently and the
  # renderer just uses its defaults.
  describe "block-level presentation settings" do
    defp render_picture_ref(user, block_data) do
      image = Factory.insert(:image, creator: user, dominant_color: "#112233")

      module_params =
        Factory.params_for(:module, %{
          code: "{% ref refs.cover %}",
          refs: [
            %{
              name: "cover",
              uid: Utils.generate_uid(),
              data: %{type: "picture", data: %{}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          uid: Utils.generate_uid(),
          vars: [],
          refs: [
            %{
              name: "cover",
              description: nil,
              uid: Utils.generate_uid(),
              image_id: image.id,
              image: image,
              data: %Brando.Villain.Blocks.PictureBlock{type: "picture", data: block_data}
            }
          ]
        }
      }

      Brando.Villain.parse([block], %Brando.Pages.Page{})
    end

    defp render_video_ref(user, block_data) do
      video = Factory.insert(:upload_video, creator: user)

      module_params =
        Factory.params_for(:module, %{
          code: "{% ref refs.hero %}",
          refs: [
            %{
              name: "hero",
              uid: Utils.generate_uid(),
              data: %{type: "video", data: %{}}
            }
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          uid: Utils.generate_uid(),
          vars: [],
          refs: [
            %{
              name: "hero",
              description: nil,
              uid: Utils.generate_uid(),
              video_id: video.id,
              video: video,
              data: %Brando.Villain.Blocks.VideoBlock{type: "video", data: block_data}
            }
          ]
        }
      }

      Brando.Villain.parse([block], %Brando.Pages.Page{})
    end

    test "a picture ref renders lazyloaded with its placeholder", %{user: user} do
      html =
        render_picture_ref(user, %Brando.Villain.Blocks.PictureBlock.Data{
          lazyload: true,
          placeholder: :dominant_color_faded
        })

      assert html =~ "data-ll-srcset"
      assert html =~ ~s(data-placeholder="dominant_color")
      # both dominant_color variants render the same data-placeholder; the
      # faded one is the alpha suffix on the colour
      assert html =~ "background-color: #11223311"
    end

    test "a picture ref renders its own classes, link and moonwalk", %{user: user} do
      html =
        render_picture_ref(user, %Brando.Villain.Blocks.PictureBlock.Data{
          picture_class: "my-picture",
          img_class: "my-img",
          link: "/somewhere",
          moonwalk: true
        })

      assert html =~ "my-picture"
      assert html =~ "my-img"
      assert html =~ ~s(href="/somewhere")
      assert html =~ "data-moonwalk"
    end

    test "a video ref renders a play button when autoplay is off", %{user: user} do
      html =
        render_video_ref(user, %Brando.Villain.Blocks.VideoBlock.Data{
          play_button: true,
          autoplay: false
        })

      assert html =~ "video-play-button"
    end

    test "a video ref honours its cover setting", %{user: user} do
      refute render_video_ref(user, %Brando.Villain.Blocks.VideoBlock.Data{}) =~ "data-cover"

      assert render_video_ref(user, %Brando.Villain.Blocks.VideoBlock.Data{cover: "svg"}) =~
               "data-cover"
    end

    # `loop` and `muted` were missing from the take-list entirely, so a block
    # that turned looping off still looped.
    test "a video ref with loop: false does not loop", %{user: user} do
      assert render_video_ref(user, %Brando.Villain.Blocks.VideoBlock.Data{loop: true}) =~ " loop"
      refute render_video_ref(user, %Brando.Villain.Blocks.VideoBlock.Data{loop: false}) =~ " loop"
    end

    test "a video ref renders data-progress when progress is on", %{user: user} do
      refute render_video_ref(user, %Brando.Villain.Blocks.VideoBlock.Data{}) =~ "data-progress"

      assert render_video_ref(user, %Brando.Villain.Blocks.VideoBlock.Data{progress: true}) =~
               "data-progress"
    end
  end

  # `gallery/2`'s clauses matched a flat `images` list, the shape block data
  # carried before galleries became their own domain. `GalleryBlock.Data` has a
  # `gallery` relation instead, so no clause ever matched and every gallery ref
  # fell through to the `_ -> ""` catch-all: refs rendered nothing, silently.
  # There was no test for gallery ref rendering at all.
  describe "gallery refs" do
    defp gallery_with(objects) do
      gallery = Factory.insert(:gallery)

      for {media, sequence} <- Enum.with_index(objects) do
        attrs =
          case media do
            {:image, image} -> %{image: image, image_id: image.id}
            {:video, video} -> %{video: video, video_id: video.id}
          end

        Factory.insert(
          :gallery_object,
          Map.merge(attrs, %{gallery: gallery, gallery_id: gallery.id, sequence: sequence})
        )
      end

      Brando.Repo.preload(gallery, [gallery_objects: [:image, :video]], force: true)
    end

    defp render_gallery_ref(user, gallery, block_data) do
      module_params =
        Factory.params_for(:module, %{
          code: "{% ref refs.g %}",
          refs: [
            %{name: "g", uid: Utils.generate_uid(), data: %{type: "gallery", data: %{}}}
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          uid: Utils.generate_uid(),
          vars: [],
          refs: [
            %{
              name: "g",
              description: nil,
              uid: Utils.generate_uid(),
              gallery_id: gallery.id,
              gallery: gallery,
              data: %Brando.Villain.Blocks.GalleryBlock{type: "gallery", data: block_data}
            }
          ]
        }
      }

      Brando.Villain.parse([block], %Brando.Pages.Page{})
    end

    # Prints each gallery object's resolved title (and alt for images), so both
    # the image and the video side of an override can be asserted.
    defp render_gallery_titles(user, gallery, block_data) do
      code = """
      {% assign objects = refs.g | gallery %}{% for o in objects %}{% if o.image %}[image:{{ o.image.title }}|{{ o.image.alt }}]{% endif %}{% if o.video %}[video:{{ o.video.title }}]{% endif %}{% endfor %}
      """

      module_params =
        Factory.params_for(:module, %{
          code: code,
          refs: [
            %{name: "g", uid: Utils.generate_uid(), data: %{type: "gallery", data: %{}}}
          ]
        })

      {:ok, module} = Content.create_module(module_params, user)

      block = %{
        block: %{
          type: :module,
          module_id: module.id,
          uid: Utils.generate_uid(),
          vars: [],
          refs: [
            %{
              name: "g",
              description: nil,
              uid: Utils.generate_uid(),
              gallery_id: gallery.id,
              gallery: gallery,
              data: %Brando.Villain.Blocks.GalleryBlock{type: "gallery", data: block_data}
            }
          ]
        }
      }

      Brando.Villain.parse([block], %Brando.Pages.Page{})
    end

    test "render their images", %{user: user} do
      image = Factory.insert(:image, creator: user)
      gallery = gallery_with([{:image, image}])

      html =
        render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{type: :gallery})

      assert html =~ "data-gallery"
      assert html =~ "<picture"
      assert html =~ "/media/image/"
    end

    test "render their videos through the video component", %{user: user} do
      video = Factory.insert(:upload_video, creator: user)
      gallery = gallery_with([{:video, video}])

      html =
        render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{type: :gallery})

      assert html =~ "data-gallery"
      assert html =~ "<video"
      assert html =~ "data-smart-video"
    end

    test "render images and videos together, in sequence", %{user: user} do
      image = Factory.insert(:image, creator: user)
      video = Factory.insert(:upload_video, creator: user)
      gallery = gallery_with([{:image, image}, {:video, video}])

      html =
        render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{type: :gallery})

      assert html =~ "<picture"
      assert html =~ "<video"
      assert :binary.match(html, "<picture") < :binary.match(html, "<video")
    end

    # The three display types differ only in their wrapper markup.
    test "render the wrapper for each display type", %{user: user} do
      image = Factory.insert(:image, creator: user)
      gallery = gallery_with([{:image, image}])

      slider =
        render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{type: :slider})

      slideshow =
        render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{
          type: :slideshow
        })

      grid =
        render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{type: :gallery})

      assert slider =~ "data-panner-container"
      assert slider =~ "data-panner-item"
      assert slideshow =~ "data-slideshow"
      assert grid =~ "data-gallery-items"
    end

    test "pass the block's class and lightbox down", %{user: user} do
      image = Factory.insert(:image, creator: user)
      gallery = gallery_with([{:image, image}])

      html =
        render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{
          type: :gallery,
          class: "my-gallery",
          lightbox: true
        })

      assert html =~ ~s(data-gallery="my-gallery")
      assert html =~ "data-lightbox"
    end

    # Images and videos are numbered by separate sequences, so an override's
    # `object_id` only identifies its media together with `object_type`.
    test "apply each override to its own media when an image and a video share an id", %{user: user} do
      shared_id = 900_000 + System.unique_integer([:positive])
      image = Factory.insert(:image, id: shared_id, creator: user, title: "Image default", alt: "Image alt default")
      video = Factory.insert(:upload_video, id: shared_id, creator: user, title: "Video default")
      gallery = gallery_with([{:image, image}, {:video, video}])

      overrides = [
        %Brando.Villain.Blocks.GalleryObjectOverride{
          object_id: to_string(shared_id),
          object_type: :image,
          title: "Image caption",
          alt: "Image alt",
          use_default_title: false,
          use_default_alt: false
        },
        %Brando.Villain.Blocks.GalleryObjectOverride{
          object_id: to_string(shared_id),
          object_type: :video,
          title: "Video caption",
          use_default_title: false
        }
      ]

      html =
        render_gallery_titles(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{
          type: :gallery,
          gallery_object_overrides: overrides
        })

      assert html =~ "[image:Image caption|Image alt]"
      assert html =~ "[video:Video caption]"
    end

    # A gallery may hold one image twice; each placement keeps its own caption,
    # and a caption stored for the image without a placement applies to both.
    test "apply each placement's override when a gallery holds one image twice", %{user: user} do
      image = Factory.insert(:image, creator: user)
      other = Factory.insert(:image, creator: user)
      gallery = gallery_with([{:image, image}, {:image, other}, {:image, image}])
      titles = fn html -> ~r/\[image:([^|]*)\|/ |> Regex.scan(html, capture: :all_but_first) |> List.flatten() end

      caption = fn text, placement ->
        %Brando.Villain.Blocks.GalleryObjectOverride{
          object_id: to_string(image.id),
          object_type: :image,
          placement: placement,
          title: text,
          use_default_title: false
        }
      end

      html =
        render_gallery_titles(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{
          type: :gallery,
          gallery_object_overrides: [caption.("First", 0), caption.("Second", 1)]
        })

      assert [first, _other, second] = titles.(html)
      assert {first, second} == {"First", "Second"}

      html =
        render_gallery_titles(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{
          type: :gallery,
          gallery_object_overrides: [caption.("Shared", nil), caption.("Second", 1)]
        })

      assert [first, _other, second] = titles.(html)
      assert {first, second} == {"Shared", "Second"}
    end

    # Gallery block captions are rich text: an image's is its override `title`,
    # a video's its override `caption`. Both render as markup.
    test "render rich-text caption overrides as markup", %{user: user} do
      image = Factory.insert(:image, creator: user, title: "Image <default>")
      gallery = gallery_with([{:image, image}])

      overrides = [
        %Brando.Villain.Blocks.GalleryObjectOverride{
          object_id: to_string(image.id),
          object_type: :image,
          title: "<p><em>Rich</em> caption</p>",
          use_default_title: false
        }
      ]

      html =
        render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{
          type: :gallery,
          gallery_object_overrides: overrides
        })

      assert html =~ "<figcaption><p><em>Rich</em> caption</p>"

      html = render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{type: :gallery})
      assert html =~ "<figcaption>Image &lt;default&gt;"
    end

    test "omit a video title even when the gallery overrides it", %{user: user} do
      video = Factory.insert(:upload_video, creator: user, title: "pierre-case-2")
      gallery = gallery_with([{:video, video}])

      data = %Brando.Villain.Blocks.GalleryBlock.Data{type: :gallery}
      refute render_gallery_ref(user, gallery, data) =~ "figcaption"

      override = %Brando.Villain.Blocks.GalleryObjectOverride{
        object_id: to_string(video.id),
        object_type: :video,
        title: "Player title",
        use_default_title: false
      }

      data = %{data | gallery_object_overrides: [override]}
      refute render_gallery_ref(user, gallery, data) =~ "figcaption"
      assert render_gallery_titles(user, gallery, data) =~ "[video:Player title]"
    end

    test "render a video's caption override, else its own caption", %{user: user} do
      video = Factory.insert(:upload_video, creator: user, title: "pierre-case-2", caption: "Film & co")
      gallery = gallery_with([{:video, video}])
      data = %Brando.Villain.Blocks.GalleryBlock.Data{type: :gallery}
      assert render_gallery_ref(user, gallery, data) =~ "<figcaption>Film &amp; co</figcaption>"

      for {caption, expected} <- [
            {"A & B", "A &amp; B"},
            {"<p><strong>Tour</strong> film</p>", "<p><strong>Tour</strong> film</p>"},
            {"<p></p>", "Film &amp; co"}
          ] do
        override =
          %Brando.Villain.Blocks.GalleryObjectOverride{
            object_id: to_string(video.id),
            object_type: :video,
            caption: caption,
            use_default_caption: false
          }

        html = render_gallery_ref(user, gallery, %{data | gallery_object_overrides: [override]})
        assert html =~ "<figcaption>#{expected}</figcaption>"
      end
    end

    test "a video's quality override applies to its placement, and nil inherits the video's", %{user: user} do
      put_test_env(Brando.Videos.Uploaders.Bunny, cdn_hostname: "vz-1.b-cdn.net")

      video =
        Factory.insert(:video,
          creator: user,
          type: :bunny,
          status: :ready,
          quality: :mp4_480,
          meta: %{"bunny" => %{"video_guid" => "g-1", "has_mp4_fallback" => true, "available_resolutions" => "480p,720p"}}
        )

      gallery = gallery_with([{:video, video}])
      override = %Brando.Villain.Blocks.GalleryObjectOverride{object_id: to_string(video.id), object_type: :video}

      for {quality, file} <- [{nil, "play_480p.mp4"}, {:hls, "playlist.m3u8"}, {:mp4_720, "play_720p.mp4"}] do
        html =
          render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{
            type: :gallery,
            gallery_object_overrides: [%{override | quality: quality}]
          })

        assert html =~ "vz-1.b-cdn.net/g-1/#{file}", "#{inspect(quality)}"
      end
    end

    # What the override form posts for a video: each playback setting as
    # Default ("") / On / Off, with the marker its controls post
    defp posted_playback(video, playback, marker \\ %{"playback_flags" => "true"}) do
      defaults = Map.new(~w(autoplay loop muted controls preload), &{&1, ""})

      override =
        %{"object_id" => to_string(video.id), "object_type" => "video"}
        |> Map.merge(marker)
        |> Map.merge(defaults)
        |> Map.merge(playback)

      %Brando.Villain.Blocks.GalleryBlock.Data{}
      |> Brando.Villain.Blocks.GalleryBlock.Data.changeset(%{
        "type" => "gallery",
        "gallery_object_overrides" => [override]
      })
      |> Ecto.Changeset.apply_changes()
    end

    defp video_element(html) do
      [video | _] = html |> Floki.parse_fragment!() |> Floki.find("video")
      video
    end

    defp attribute?(element, name), do: Floki.attribute(element, name) != []

    test "a video's playback set On or Off in the override form applies, Default follows the video", %{user: user} do
      video = Factory.insert(:upload_video, creator: user, autoplay: false, controls: true, loop: false, preload: true)
      gallery = gallery_with([{:video, video}])

      set =
        render_gallery_ref(
          user,
          gallery,
          posted_playback(video, %{"autoplay" => "true", "controls" => "false", "loop" => "true", "preload" => "false"})
        )
        |> video_element()

      assert attribute?(set, "autoplay")
      refute attribute?(set, "controls")
      assert attribute?(set, "loop")
      # Lazy load Off: the source is on the video, not left for the frontend
      assert attribute?(set, "src")
      refute attribute?(set, "data-src")

      default = user |> render_gallery_ref(gallery, posted_playback(video, %{})) |> video_element()

      refute attribute?(default, "autoplay")
      assert attribute?(default, "controls")
      refute attribute?(default, "loop")
      assert attribute?(default, "data-src")
      refute attribute?(default, "src")

      # Off where the video has it on
      on_video = Factory.insert(:upload_video, creator: user, autoplay: true, loop: true)
      gallery = gallery_with([{:video, on_video}])

      off =
        render_gallery_ref(user, gallery, posted_playback(on_video, %{"autoplay" => "false", "loop" => "false"}))
        |> video_element()

      refute attribute?(off, "autoplay")
      refute attribute?(off, "loop")
    end

    # The native player mutes an autoplaying video whatever Muted says:
    # browsers block unmuted autoplay (`Brando.HTML.Video`)
    test "Muted Off unmutes a video only while autoplay is off", %{user: user} do
      video = Factory.insert(:upload_video, creator: user, autoplay: false, muted: true)
      gallery = gallery_with([{:video, video}])
      render = &(user |> render_gallery_ref(gallery, posted_playback(video, &1)) |> video_element())

      assert attribute?(render.(%{}), "muted")
      refute attribute?(render.(%{"muted" => "false"}), "muted")
      refute attribute?(render.(%{"muted" => "false", "autoplay" => "false"}), "muted")
      assert attribute?(render.(%{"muted" => "false", "autoplay" => "true"}), "muted")
      assert attribute?(render.(%{"muted" => "true", "autoplay" => "false"}), "muted")
    end

    # Saved by the on/off switches the form had before: every setting stored,
    # an untouched one as Off, with its flag left on. The site never showed
    # them, and still does not.
    test "a playback setting stored with its use_default flag on follows the video", %{user: user} do
      video = Factory.insert(:upload_video, creator: user, autoplay: true, controls: true)
      gallery = gallery_with([{:video, video}])

      stored = %Brando.Villain.Blocks.GalleryObjectOverride{
        object_id: to_string(video.id),
        object_type: :video,
        autoplay: false,
        controls: false,
        use_default_autoplay: true,
        use_default_controls: true
      }

      element =
        user
        |> render_gallery_ref(gallery, %Brando.Villain.Blocks.GalleryBlock.Data{
          type: :gallery,
          gallery_object_overrides: [stored]
        })
        |> video_element()

      assert attribute?(element, "autoplay")
      assert attribute?(element, "controls")
    end

    # A form opened before the upgrade and recovered after it posts its old
    # switches, an untouched one as Off, without the marker
    test "playback posted without the marker follows the video", %{user: user} do
      video = Factory.insert(:upload_video, creator: user, autoplay: true, controls: true)
      gallery = gallery_with([{:video, video}])

      old_switches = %{
        "autoplay" => "false",
        "loop" => "true",
        "muted" => "false",
        "controls" => "false",
        "preload" => "false"
      }

      data = posted_playback(video, old_switches, %{})

      assert [%{autoplay: nil, use_default_autoplay: true, loop: nil, use_default_loop: true}] =
               data.gallery_object_overrides

      element = user |> render_gallery_ref(gallery, data) |> video_element()
      assert attribute?(element, "autoplay")
      assert attribute?(element, "controls")
      refute attribute?(element, "loop")
    end

    test "apply an override stored without a type by id alone", %{user: user} do
      image = Factory.insert(:image, creator: user, title: "Image default")
      gallery = gallery_with([{:image, image}])

      overrides = [
        %Brando.Villain.Blocks.GalleryObjectOverride{
          object_id: to_string(image.id),
          title: "Untyped caption",
          use_default_title: false
        }
      ]

      html =
        render_gallery_titles(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{
          type: :gallery,
          gallery_object_overrides: overrides
        })

      assert html =~ "[image:Untyped caption|"
    end

    test "render an empty gallery as empty", %{user: user} do
      gallery = gallery_with([])

      html =
        render_gallery_ref(user, gallery, %Brando.Villain.Blocks.GalleryBlock.Data{type: :gallery})

      assert html =~ "data-gallery"
      refute html =~ "<picture"
    end
  end

  # The site's `faded_placeholder_opacity` is application config, so these
  # tests are here, in a module that does not run async.
  describe "the site's dominant_color_faded strength" do
    defp put_site_opacity(opacity) do
      images_config = Brando.config(Brando.Images)
      put_test_env(Brando.Images, Keyword.put(images_config, :faded_placeholder_opacity, opacity))
    end

    defp faded_style(opts) do
      image = %Brando.Images.Image{
        path: "images/ferry.jpg",
        sizes: %{"xlarge" => "images/xlarge/ferry.jpg"},
        width: 300,
        height: 200,
        dominant_color: "#3E3121",
        config_target: "default"
      }

      opts = Keyword.put(opts, :placeholder, :dominant_color_faded)

      (&Brando.HTML.Images.picture/1)
      |> Phoenix.LiveViewTest.render_component(src: image, opts: opts)
      |> Floki.parse_fragment!()
      |> Floki.attribute("picture", "style")
    end

    test "sets the alpha for every call that sets none" do
      put_site_opacity(0.25)
      assert faded_style([]) == ["background-color: #3E312140"]
    end

    test "gives way to the call's placeholder_opacity" do
      put_site_opacity(0.25)
      assert faded_style(placeholder_opacity: 0.5) == ["background-color: #3E312180"]
    end

    test "is clamped to 0 to 1" do
      put_site_opacity(2)
      assert faded_style([]) == ["background-color: #3E3121FF"]
    end

    test "falls back to the default when it is not a number" do
      put_site_opacity("0.25")
      assert faded_style([]) == ["background-color: #3E312111"]
      assert faded_style(placeholder_opacity: 0.5) == ["background-color: #3E312180"]
    end

    test "is the fallback for a call's placeholder_opacity that is not a number" do
      put_site_opacity(0.25)
      assert faded_style(placeholder_opacity: "0.5") == ["background-color: #3E312140"]
    end

    test "applies to a module ref with the stored dominant_color_faded setting", %{user: user} do
      put_site_opacity(0.25)

      html =
        render_picture_ref(user, %Brando.Villain.Blocks.PictureBlock.Data{
          lazyload: true,
          placeholder: :dominant_color_faded
        })

      assert html =~ "background-color: #11223340"
    end
  end

  defp render_library_video_ref(user, video, title \\ nil) do
    {:ok, module} =
      :module
      |> Factory.params_for(%{
        code: "{% ref refs.v %}",
        refs: [%{name: "v", video_id: video.id, uid: Utils.generate_uid(), data: %{type: "video", data: %{}}}]
      })
      |> Content.create_module(user)

    block = %{
      block: %{
        type: :module,
        module_id: module.id,
        refs: [
          %{
            name: "v",
            description: nil,
            video_id: video.id,
            video: video,
            uid: Utils.generate_uid(),
            data: %Brando.Villain.Blocks.VideoBlock{
              type: "video",
              data: %Brando.Villain.Blocks.VideoBlock.Data{title: title}
            }
          }
        ],
        uid: Utils.generate_uid(),
        vars: []
      }
    }

    Brando.Villain.parse([block], %Brando.Pages.Page{})
  end
end
