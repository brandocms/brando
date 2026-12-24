defmodule Brando.Content.Proposals.Tools do
  @moduledoc """
  The tools a content agent uses: read the actor's content, then prepare a
  proposal for review.

  Every tool runs with the authenticated actor in `Context`; nothing a model
  sends can choose the user, site or environment. The tools read, except
  `prepare_proposal`, which stores a proposal version for the user to review,
  and `cancel_proposal`, which cancels a connected tool's own proposal under
  review. `preview_proposal` stores only a short-lived snapshot of a
  proposal's page, which changes no content. No tool approves or applies —
  that takes the user's click in the admin.

  The same registry serves the admin's embedded agent and BrandoMCP's
  in-process content tools. Results are compact maps, bounded in size, so a
  model does not pay for whole entries.

  A proposal records where it came from (`Context`'s `origin` and `client`).
  The admin's agent works in a conversation; a call without one comes from
  outside the admin and is recorded as `:mcp` unless the caller names another
  origin. Such proposals are reviewed in the Assistant under "From connected
  tools", and `prepare_proposal`'s result says where: `review_url`, and
  `preview_url` when an entry has a page preview (`Review.preview_key/1`).
  """
  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Boundary
  alias Brando.Content
  alias Brando.Content.BlockSlots
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.AutoApply
  alias Brando.Content.Proposals.BlockTree
  alias Brando.Content.Proposals.Codec
  alias Brando.Content.Proposals.EntryFields
  alias Brando.Content.Proposals.RefConfig
  alias Brando.Content.Proposals.Review
  alias Brando.Content.Proposals.TranslationWork
  alias Brando.Content.Transfer.{Catalog, Dependencies, Error}
  alias Brando.Content.Var
  alias Brando.Media.Folders
  alias Brando.Type.I18nString
  alias BrandoAdmin.Components.Form.LockedFields

  defmodule Context do
    @moduledoc """
    The authenticated side of a tool call.

    `attachments` maps aliases such as `"image1"` to
    `%{kind: :image | :video, id: id, label: label}`. `proposal_id` is the
    conversation's proposal under review; `prepare_proposal` refines it.

    `origin` is where the call comes from: `:assistant` or `:mcp`. Without
    one, a call in a conversation is the Assistant's and any other is
    `:mcp`. `client` names the connected tool, such as "Claude Code", from
    the MCP client's `clientInfo`; the admin shows it with the proposal.

    `grant_id` and `tenant` are the connection (`Brando.MCP.Grant`) that
    authenticated the call and its site environment, set by `Brando.MCP.Tools`
    only. A `prepare_proposal` call without them is never applied without
    review (`Brando.Content.Proposals.AutoApply`).
    """
    @type t :: %__MODULE__{}
    defstruct [:actor, :conversation_id, :proposal_id, :origin, :client, :grant_id, :tenant, attachments: %{}]
  end

  @max_results 20
  # `Brando.Media.Folders.max_page/0`; a literal keeps this module free of a
  # compile-time dependency on it.
  @max_folder_page 100
  @text_limit 160
  # Blocks an outline describes in full, tried in turn until the outline fits
  # `@outline_bytes`; the rest are listed by uid and module only, so a long
  # page stays within a model's budget.
  @outline_budgets [150, 80, 40, 20, 10, 0]
  @outline_bytes 20_000
  @system_fields ~w(id status publish_at unpublish_at deleted_at marked_as_deleted creator_id updated_by_id
                    inserted_at updated_at sequence edited_at content_modified_at rendered_blocks rendered_blocks_at)

  @statuses ~w(published draft disabled pending)

  @proposal_limit 20
  @max_proposal_limit 50
  # The most characters of a summary list_proposals gives, so one long
  # summary cannot push a list over the result limit
  @listed_summary 300

  @definitions [
    %{
      name: "list_content_types",
      description:
        "List the content types the user can edit that have block fields, with their block fields and whether a page preview exists.",
      parameters: %{type: "object", properties: %{}}
    },
    %{
      name: "describe_content_type",
      description:
        "Describe a content type's editable fields (name, type, required, and a description from the admin form: the field's label as editors see it, and its instructions; `default` is what a new entry gets when create_entry leaves the field out; `languages` lists the languages a `language` field takes, by code and name) and block fields. " <>
          "Use the descriptions to tell where text belongs: a heading or introduction the entry has as a field goes in that field, not in a block. New entries are always created as drafts.",
      parameters: %{
        type: "object",
        properties: %{content_type: %{type: "string"}},
        required: ["content_type"]
      }
    },
    %{
      name: "search_entries",
      description:
        "Search entries the user can edit by title or name, in every content type, and the palettes the user " <>
          "can read. Returns ids to use as proposal targets and in links; palettes, which list_content_types " <>
          "does not list, can only be picked, not changed. An empty query with a content_type lists that type's entries.",
      parameters: %{
        type: "object",
        properties: %{
          query: %{type: "string"},
          content_type: %{type: "string", description: "Limit to one content type."},
          limit: %{type: "integer", maximum: @max_results}
        },
        required: ["query"]
      }
    },
    %{
      name: "entry_outline",
      description:
        "Read one entry: its fields, its own media (such as a listing image) and an outline of its blocks — root blocks and their children, nested (uid, module, active, the first 160 characters of each text without markup (with block_uid, whole), media, refs_off, settings that differ from the defaults, variable values, anchor, description). Media carries width, height and orientation. refs_off lists refs that are switched off. Children are the entries of a multi module, or the blocks of a container or slot. Use block uids for placement and block edits; every block at any depth can be edited, switched on or off, moved or deleted.",
      parameters: %{
        type: "object",
        properties: %{
          content_type: %{type: "string"},
          id: %{type: "integer"},
          block_uid: %{
            type: "string",
            description:
              "Read only this block and everything below it, in full: texts whole, as stored (rich text as HTML, Markdown as Markdown)."
          }
        },
        required: ["content_type", "id"]
      }
    },
    %{
      name: "translation_work",
      description:
        "Read what a synchronized translation needs: its open work as units, from its pending version (what the editor's form opens), not the saved entry. " <>
          "Each unit has a key (stable across reads), kind (translate: text copied from the source; review: the source's text changed), label, format (plain, html or markdown: keep the markup), source (the source's current text), current (the translation's text, left out when it is the same as source, as a copy to translate is), for review where it is known source_previous (the source's text before the change: change current only as the source changed) and, in a block, block_uid. A text too long for a result is listed with too_long and a reason instead of its text: it is not answerable here, and is translated in the admin. " <>
          "Long entries come in batches: each has its own source_digest, the token an answer to it is checked against; read the next with after: the previous result's next_after (a key: the next batch follows its place in the entry, so applying a batch moves nothing). " <>
          "Answer a batch with a translate operation in prepare_proposal, with the batch's source_digest. " <>
          "On a synchronized source (or an entry of a synchronized type without translations), it lists the language versions with their open work and the languages without one; with language, the units a new translation in that language would have, which create_translation and translate on {\"new\": ref} in one proposal create and fill in. " <>
          "Other entries are described with a message.",
      parameters: %{
        type: "object",
        properties: %{
          content_type: %{type: "string"},
          id: %{type: "integer"},
          language: %{
            type: "string",
            description: "On a source: a language without a version, to read the units its new translation would have."
          },
          after: %{type: "string", description: "Where the batch starts: after this key, an earlier result's next_after."}
        },
        required: ["content_type", "id"]
      }
    },
    %{
      name: "list_modules",
      description:
        "List the modules that may be inserted at the root of a content type's block field. Multi modules (multi: true) hold entries: insert the multi block with a uid of your own, then its entries with parent set to that uid (describe_module lists them).",
      parameters: %{
        type: "object",
        properties: %{content_type: %{type: "string"}, field: %{type: "string", default: "blocks"}},
        required: ["content_type"]
      }
    },
    %{
      name: "describe_module",
      description:
        "Describe a module's contract: its slots — what each takes (text, media) and the settings it has, such as a heading's level or a picture's alt text — and its variables with their types and options. For a multi module it also describes its entry modules, which its blocks hold as children.",
      parameters: %{type: "object", properties: %{module: %{type: "string"}}, required: ["module"]}
    },
    %{
      name: "request_media",
      description:
        "Ask the editor for images or videos a request needs and that you do not have — for example photos of a typeface for an article about it. The editor sees your reason and library suggestions for query, and can pick some, browse the library, upload, or tell you to choose. Then end your turn with a short question and wait. Their picks arrive as attachments.",
      parameters: %{
        type: "object",
        properties: %{
          kind: %{type: "string", enum: ["image", "video"]},
          reason: %{type: "string", description: "One sentence the editor reads: what the media is for."},
          query: %{type: "string", description: "Words to suggest library media by (title, file name, folder)."},
          from_entry: %{
            type: "object",
            description:
              ~s(An entry whose media to suggest first, such as the project an article is about: {"content_type":T,"id":N}.)
          },
          count: %{type: "integer", description: "How many you need, if you know."}
        },
        required: ["kind", "reason"]
      }
    },
    %{
      name: "look_at_media",
      description:
        "See images or videos (a video by its thumbnail), when you choose media by what they show — which photos show the typeface, which cover suits a case. You get small pictures, in the order of ids, after this result. Look only among candidates you are choosing between; up to 24 at a time.",
      parameters: %{
        type: "object",
        properties: %{
          kind: %{type: "string", enum: ["image", "video"]},
          ids: %{type: "array", items: %{type: "integer"}, maxItems: 24}
        },
        required: ["kind", "ids"]
      }
    },
    %{
      name: "list_entry_media",
      description:
        "List the images and videos an entry uses — in its blocks, galleries and media fields — with title, width, height and orientation. Use it to choose media for related content, such as an article about a project.",
      parameters: %{
        type: "object",
        properties: %{
          content_type: %{type: "string"},
          id: %{type: "integer"},
          kind: %{type: "string", enum: ["image", "video"]}
        },
        required: ["content_type", "id"]
      }
    },
    %{
      name: "list_selection_options",
      description:
        "List the entries a datasource block that shows chosen entries can pick from (describe_module says datasource: selection or single), as identifier ids for set_block_selection.",
      parameters: %{
        type: "object",
        properties: %{
          module: %{type: "string"},
          language: %{type: "string", description: "The entry's language; the options are per language."},
          query: %{type: "string", description: "Filter by title."}
        },
        required: ["module"]
      }
    },
    %{
      name: "list_attachments",
      description: "List the media the user attached to this conversation, by alias (image1, video1, …).",
      parameters: %{type: "object", properties: %{}}
    },
    %{
      name: "search_assets",
      description: "Search the media library for images, videos or files by title or filename.",
      parameters: %{
        type: "object",
        properties: %{
          kind: %{type: "string", enum: ["image", "video", "file"]},
          query: %{type: "string"},
          limit: %{type: "integer", maximum: @max_results}
        },
        required: ["kind"]
      }
    },
    %{
      name: "find_media_folders",
      description:
        "Find media library folders by name or path. Returns each folder's id, full path and how many images or videos it holds, with and without its subfolders. Several results mean the name is ambiguous: ask the user which folder.",
      parameters: %{
        type: "object",
        properties: %{kind: %{type: "string", enum: ["image", "video"]}, name: %{type: "string"}},
        required: ["kind", "name"]
      }
    },
    %{
      name: "attach_folder",
      description:
        "Attach the images or videos in one folder to this conversation, as aliases (image1, image2, …) in a fixed order: images by file name, videos in upload order. Already attached media keeps its alias. Returns the total and one page; when next_offset is set, call again with it to attach the rest. Subfolders are only included with subfolders: true.",
      parameters: %{
        type: "object",
        properties: %{
          kind: %{type: "string", enum: ["image", "video"]},
          folder_id: %{type: "integer"},
          subfolders: %{type: "boolean", default: false},
          offset: %{type: "integer", default: 0},
          limit: %{type: "integer", maximum: @max_folder_page}
        },
        required: ["kind", "folder_id"]
      }
    },
    %{
      name: "prepare_proposal",
      description: """
      Validate a complete set of changes and store it for the user to review. Nothing is saved until the user approves it in the admin, except a proposal of unpublished translations applied with "apply" (below). In an Assistant conversation, calling this again replaces the proposal under review with a new version. A connected tool's call replaces its latest proposal under review when that one has problems or touches the same entries, and otherwise stores a separate proposal; pass "replaces" with an earlier result's proposal_id to choose the one to replace. The result's "replaced" is the id of the proposal it replaced, with "replaced_summary" and "replaced_version": check them, and if it replaced the wrong one, prepare that proposal again; nothing else undoes it. A created entry counts as the same entry when it has the same content type, language and slug (or uri for pages, key and parent_key for fragments, or else title); its ref does not count. A ref is at most 128 characters. Operations:
      {"op":"create_entry","content_type":T,"ref":R,"fields":{}}
      {"op":"create_translation","source":{"content_type":T,"id":N},"language":L,"ref":R}
      {"op":"set_fields","target":{"content_type":T,"id":N},"fields":{}}
      {"op":"insert_block","target":{"content_type":T,"id":N}|{"new":R},"field":"blocks","module":"local:N","parent":UID?,"placement":"append"|{"before":UID}|{"after":UID},"values":{},"texts":{},"media":{"slot":"image1"},"uid":UID?}
      {"op":"set_block_text","target":…,"block_uid":UID,"ref":NAME,"text":TEXT}
      {"op":"set_block_media","target":…,"block_uid":UID,"ref":NAME,"asset":"image1"|{"kind":"image","id":N}}
      {"op":"set_block_values","target":…,"block_uid":UID,"values":{}}
      {"op":"move_block","target":…,"block_uid":UID,"placement":"append"|{"before":UID}|{"after":UID}|{"into":UID}}
      {"op":"set_block_active","target":…,"block_uid":UID,"ref":NAME?,"active":true|false}
      {"op":"delete_block","target":…,"block_uid":UID}
      {"op":"copy_block","target":…,"block_uid":UID,"placement":"append"|{"before":UID}|{"after":UID}|{"into":UID},"uid":UID?}
      {"op":"set_block_details","target":…,"block_uid":UID,"anchor":TEXT?,"description":TEXT?}
      {"op":"set_ref_config","target":…,"block_uid":UID,"ref":NAME,"config":{}}
      {"op":"set_block_table","target":…,"block_uid":UID,"rows":[{KEY:VALUE}]}
      {"op":"set_block_selection","target":…,"block_uid":UID,"identifiers":[ID]}
      {"op":"replace_image_file","asset":{"kind":"image","id":OLD},"with":{"kind":"image","id":NEW}}
      {"op":"translate","target":{"content_type":T,"id":N}|{"new":R},"source_digest":D,"texts":{KEY:TEXT},"reviewed":[KEY]}
      {"op":"sync_translation","target":{"content_type":T,"id":N}}
      Media ("media" in insert_block, "asset" in set_block_media) is "image1", {"kind":"image"|"video"|"file","id":N}, or {"gallery":[media, …]} for a gallery ref: its full content, in order. texts and set_block_text take what describe_module lists for the slot, or {"from":{"block_uid":UID,"ref":NAME}}: that saved block's text in the same entry and field, copied whole with its markup — to change a block's module, insert_block the new one with its texts from the old block, then delete_block the old one. copy_block copies a block with everything below it ("append" puts the copy last among the original's siblings); with "to":{"content_type":T,"id":N}|{"new":R} (and "to_field") it copies a saved block to another entry or block field — to move it there, copy it and delete_block the original. set_block_table replaces a table block's rows (describe_module lists the row variables). set_block_selection sets the entries a selection datasource block shows. In any text, link to an entry with <a href="entry:CONTENT_TYPE:ID">; it becomes a link that follows the entry's address. List fields (describe_content_type: "list of …") take the whole list: ids, or entries as {"content_type":T,"id":N}. set_block_details sets the block's anchor (the id a link jumps to) and description (the editor's label); "" clears one. set_ref_config changes a slot's settings as describe_module lists them (insert_block takes "configs":{slot:{…}} too). Entry fields in create_entry and set_fields take media the same way for image, video and file fields (such as meta_image_id). In create_entry, set "language" to the language the entry's content is written in, one of the languages describe_content_type lists for the field; left out, the entry gets the default language. replace_image_file gives library image OLD the file of image NEW (a better copy of the same picture, uploaded with brando_media_finish_upload or brando_media_import_url): on approval OLD keeps its id, focal point, title, alt, credits, folder and every place it is used, and takes NEW's file, dimensions and type; its sizes are made again, and NEW's record is removed. So NEW must be used nowhere yet, its file must be one OLD's field takes, and an SVG only replaces an SVG. Every entry that shows OLD changes, so the person needs to be able to change each one; the review lists them. Crops and the focal point carry over unchanged, so keep the proportions. To change some uses only and keep OLD, set_block_media and set_fields to NEW instead.
      create_translation creates the version of a synchronized entry in another language, as the editor's Create translation does: when the proposal is applied, an unpublished copy of the source joins its translation group, linked as an alternate, with every text it copied marked to translate. One operation per language; name the group's source (entry_outline lists an entry's language versions). The copy is made from its source as the proposal is applied, and its structure follows the source, so only translate can name it as {"new":R}. For a content type that is not synchronized, create the other language's entry with create_entry.
      translate answers one batch of a synchronized translation's work as translation_work read it: source_digest is the batch's token, texts gives each unit's translation by its key, and reviewed lists the keys of units that are right as they are (a name the same in both languages). Answer every answerable unit of the batch once, in texts or reviewed; a long entry is several translate operations, one per batch, in one proposal. Keep each unit's format: html keeps the source's tags and attributes in order, markdown stays Markdown, and template placeholders ({{ }}, {% %}, <% %>) stay exactly as the source has them; any other { is refused. Problems name the unit's key: correct those units and call again, or read translation_work again when the source changed. Applied, the translation is saved as its form saves it: its structure and media still follow its source, a published translation stays published, and each answered unit's work is resolved. sync_translation takes a synchronized translation's other work items (translation_work's other: links now pointing at this language's versions, media and source-controlled values the source changed) by saving its pending version as it is, as saving its form without editing does; its texts stay to translate, and a link waiting for its target's translation stays open. It is refused on a translation with nothing to take, on {"new":R}, in a proposal that also changes the translation's source, and a second time on one translation. With translate on the same translation, the two are one save. translate and sync_translation are the only operations a proposal may have on the translation they save. On any synchronized translation (entry_outline's language note says which entries are), every operation other than translate and sync_translation is refused, except set_fields on the fields that are its own, such as its status or slug: change its structure, media, source-controlled fields and anything copied into it in the source, and its text with translate. To create a translation and fill it in, put create_translation and translate on {"new":R} in one proposal, with the source_digest translation_work gave for that language on the source.
      block_uid is any block in the field, at any depth. Without "parent", insert_block adds a root block (multi modules too); with "parent" it adds a child to that block: an entry module of a multi block, or a module in a container or slot. insert_block's placement anchors are siblings under that parent. move_block keeps the block and its content: "append" moves it last among its siblings, {"before"/"after":UID} moves it next to any block — into that block's parent — and {"into":UID} to the end of a block's children; the new parent must accept the module. set_block_active switches a block off or on, or with "ref" one of its refs (for example a cover image, so a template can fall back to something else); switched-off content is kept. Values follow describe_module's "settable" for each variable. Operations apply in order, so later ones see earlier moves, deletions and inserts; give insert_block a "uid" of your own to address the new block later (letters, digits, - and _, not ending with -, at most 128 characters). Uids are unique across the site, not only in the entry: prefix yours, for example with the entry's ref or slug. Returns problems to fix; call again with the corrected operations. Outside an Assistant conversation it also returns review_url, where the user reviews the proposal, and preview_url when an entry has a page preview: the review opened on that page. Give the user preview_url when there is one.
      Outside an Assistant conversation, preview_proposal gives a link to the proposed page that your browser can open without a login, to compare it with its design before the person approves it.
      Outside an Assistant conversation, list_proposals tells whether the person has approved, applied or cancelled your proposals, and cancel_proposal withdraws one still under review: check there instead of asking the person.
      With "apply":"if_allowed", a proposal that only creates unpublished translations (every operation create_translation, or translate of {"new":R} a create_translation in it makes) is applied at once, without review, when the person's connection is set to allow it: the result then has applied: true, status "applied" and created (each ref's new entry id), and no review_url. Otherwise it is stored for review as usual, with applied: false and not_applied (why); when the person cancelled or applied it in the admin meanwhile, the result has its status instead of a review_url. If the answer to a call never arrives, call list_proposals before you call again: a second call stores a second proposal.
      """,
      parameters: %{
        type: "object",
        properties: %{
          summary: %{type: "string", description: "One sentence describing the change for the reviewer."},
          operations: %{type: "array", items: %{type: "object"}},
          replaces: %{
            type: "string",
            description:
              "Outside an Assistant conversation: the proposal_id of your earlier proposal, still under review, that this one replaces."
          },
          apply: %{
            type: "string",
            enum: ["if_allowed"],
            description:
              "Over MCP: apply the proposal at once, without review, if it only creates unpublished translations and the connection allows it."
          }
        },
        required: ["summary", "operations"]
      }
    },
    %{
      name: "list_proposals",
      origins: [:mcp],
      description:
        "List your own proposals: those this tool prepared for this person in this site environment, newest first, in every status. " <>
          "status is pending (waiting for review), approved (approved, not yet applied), applied (saved), undone (applied, then undone), " <>
          "superseded (replaced by a newer version, superseded_by) or cancelled. " <>
          "Check here whether the person has approved or applied a proposal before a next step depends on it, instead of asking, " <>
          "and whether a proposal is still under review before you pass it as replaces. " <>
          "Each proposal has proposal_id, version, summary (cut to #{@listed_summary} characters, with summary_cut: true, when longer), status, changed_at (when its status or its problems last changed), " <>
          "changed_by where it is known (\"person\": the person approved, applied or undid it in the admin; " <>
          "\"connection\": it was applied without review, as the connection allows), " <>
          "applied_automatically: true when it was applied without review (and perhaps undone by the person since), " <>
          "not_applied: why one you asked to apply without review waits for review instead, " <>
          "expires_at, expired: true when a pending or approved proposal can no longer be approved (prepare it again), " <>
          "and entries: those it changes ({content_type, id}) and creates ({content_type, ref}, with id once it is applied: the saved entry's id). " <>
          "A proposal that replaces an image's file lists it in replaced_images ({kind, id, with: {kind, id}}: the library image that takes the file of the one in with), " <>
          "not in entries; the entries using that image are not listed. " <>
          "A proposal with sync_translation lists synced_translations ({content_type, id, links, media, values, left}: what each translation's save takes from its source, counted when it was prepared; left counts the changes in block fields its main form does not show, which it leaves open).",
      parameters: %{
        type: "object",
        properties: %{
          status: %{type: "string", enum: Proposals.Record.statuses(), description: "Only proposals in this status."},
          proposal_id: %{type: "string", description: "Only this proposal."},
          limit: %{type: "integer", default: @proposal_limit, maximum: @max_proposal_limit}
        }
      }
    },
    %{
      name: "cancel_proposal",
      origins: [:mcp],
      description:
        "Cancel one of your own proposals while it is pending or approved, such as a duplicate or one you no longer need. " <>
          "Content is untouched, as when the person cancels it in the admin. An applied, undone, superseded or cancelled proposal " <>
          "cannot be cancelled: the error names its status. Tell the person which proposal you cancelled and why.",
      parameters: %{
        type: "object",
        properties: %{
          proposal_id: %{type: "string", description: "The proposal_id from prepare_proposal or list_proposals."}
        },
        required: ["proposal_id"]
      }
    },
    %{
      name: "preview_proposal",
      origins: [:mcp],
      description:
        "A link to one entry's page as one of your own proposals would make it, before the person approves it, " <>
          "rendered by the site's own templates, CSS and layout; no content is saved. " <>
          "Open url in a browser: it needs no login, so you can compare the page with its design (a Figma frame) and refine the proposal. " <>
          "It works for 15 minutes (expires_at) and only while the proposal is pending or approved: " <>
          "once the proposal is applied, replaced, cancelled or expired the link stops working. Every call gives a new link; earlier ones keep working until they expire. " <>
          "target is an entry the proposal changes ({content_type, id}) or creates ({new: ref}). " <>
          "version \"before\" shows the entry as it is saved now, to compare; a new entry has none. " <>
          "preview_target names one of the content type's preview views; left out, its default view.",
      parameters: %{
        type: "object",
        properties: %{
          proposal_id: %{type: "string", description: "The proposal_id from prepare_proposal or list_proposals."},
          target: %{
            type: "object",
            description: "{\"content_type\":T,\"id\":N} or {\"new\":R}, as in the proposal's operations."
          },
          version: %{type: "string", enum: ["proposed", "before"], default: "proposed"},
          preview_target: %{type: "string", description: "A preview view of the content type, such as \"default\"."}
        },
        required: ["proposal_id", "target"]
      }
    }
  ]

  @names Enum.map(@definitions, & &1.name)

  # A definition with `origins` is offered only to calls from those origins;
  # the others are offered to all.
  @origins Map.new(@definitions, &{&1.name, Map.get(&1, :origins)})

  @doc """
  Tool definitions: name, description and JSON-schema parameters, and
  `origins` on a tool offered only to calls from those origins (such as
  `list_proposals`, for a tool connected over MCP).
  """
  @spec definitions() :: [map()]
  def definitions, do: @definitions

  @doc "The definitions of the tools offered to calls from `origin` (`:assistant` or `:mcp`)."
  @spec definitions(atom()) :: [map()]
  def definitions(origin), do: Enum.filter(@definitions, &offered?(&1.name, origin))

  defp offered?(name, origin), do: @origins[name] in [nil, []] or origin in @origins[name]

  @doc "Call tool `name` with decoded JSON `args`."
  @spec call(String.t(), map(), Context.t()) :: {:ok, map()} | {:error, String.t()}
  def call(name, args, context) do
    case call_with_entries(name, args, context) do
      {:ok, {data, _entries}} -> {:ok, data}
      result -> result
    end
  end

  # The remote endpoint needs the entries the call actually reached, kept
  # apart from the result sent to the client. A search or a listing doesn't
  # count as working on every entry it happens to return.
  @doc false
  def call_with_entries(name, args, %Context{actor: actor} = context) when name in @names and not is_nil(actor) do
    if offered?(name, origin(context)),
      do: Error.protect(fn -> run(name, args || %{}, context) end),
      else: {:error, "Unknown tool #{inspect(name)}."}
  end

  def call_with_entries(name, _args, %Context{actor: nil}) when name in @names,
    do: {:error, "Content tools need an authenticated user."}

  def call_with_entries(name, _args, _context), do: {:error, "Unknown tool #{inspect(name)}."}

  defp run("list_content_types", _args, %{actor: actor}) do
    types =
      for schema <- Catalog.proposable_schemas(),
          Brando.Authorization.Boundary.authorize(actor, :update, schema) == :ok do
        %{
          content_type: Codec.content_type(schema),
          label: Brando.Blueprint.get_singular(schema),
          block_fields: block_fields(schema),
          page_preview: Brando.LivePreview.has_live_preview_target(schema)
        }
      end

    %{content_types: types}
  end

  defp run("describe_content_type", args, %{actor: actor}) do
    schema = readable_schema!(args["content_type"], actor)

    attributes =
      for %{name: name, type: type, opts: opts} <- Brando.Blueprint.Attributes.__attributes__(schema),
          to_string(name) not in @system_fields do
        %{name: to_string(name), type: inspect_type(type), required: !!(opts || %{})[:required]}
      end

    references =
      for %{name: name, type: :belongs_to} = relation <- Brando.Blueprint.Relations.__relations__(schema),
          name not in [:creator, :updated_by] do
        %{name: "#{name}_id", type: "id", required: !!(relation.opts || %{})[:required]}
      end

    assets =
      for %{name: name, type: type} <- Brando.Blueprint.Assets.__assets__(schema), type in [:image, :video] do
        %{name: "#{name}_id", type: "#{type} id", required: false}
      end

    status =
      if Brando.Blueprint.publication_status?(schema),
        do: [%{name: "status", type: "one of #{Enum.join(@statuses, ", ")}", required: false}],
        else: []

    # A proposal that names a field locked for this actor is refused
    locked = locked_field_names(schema, actor)
    fields = attributes ++ references ++ assets ++ EntryFields.describe(schema) ++ status

    %{
      content_type: Codec.content_type(schema),
      label: Brando.Blueprint.get_singular(schema),
      fields:
        fields |> Enum.reject(&(&1.name in locked)) |> with_descriptions(schema) |> Enum.map(&with_default(&1, schema)),
      block_fields: block_fields(schema),
      publication: publication("status" in locked)
    }
  end

  defp run("search_entries", args, %{actor: actor}) do
    schemas = if type = args["content_type"], do: [to_string(schema!(type))]

    query = to_string(args["query"] || "")

    # Entries the user may change, and palettes, which a proposal only
    # picks, that the user may read.
    results =
      (Catalog.search(actor, query, action: :update, schemas: schemas, proposable: true) ++
         Catalog.search(actor, query, action: :read, schemas: schemas, reference_only: true))
      |> Enum.sort_by(&{&1.title, &1.schema, &1.id})
      |> Enum.take(limit(args))
      |> Enum.map(fn entry ->
        %{
          content_type: entry.schema |> Codec.schema() |> elem(1) |> Codec.content_type(),
          id: entry.id,
          title: entry.title,
          status: entry.status,
          language: entry.language,
          url: entry.url
        }
      end)

    %{entries: results}
  end

  defp run("entry_outline", args, %{actor: actor}) do
    schema = schema!(args["content_type"])
    entry = schema |> Catalog.load!(args["id"], actor, :read) |> EntryFields.preload()

    roots =
      Map.new(schema.__blocks_fields__(), fn %{name: name} ->
        {name, Enum.map(Map.fetch!(entry, :"entry_#{name}"), & &1.block)}
      end)

    roots = outline_part(roots, args["block_uid"])

    assets = entry_assets(schema, entry)
    blocks = roots |> Map.values() |> List.flatten()

    # Entries the blocks choose or link to are named only when the actor may
    # read them; `details/2` finds the readable ones under `:identifiers`.
    dimensions =
      blocks
      |> dimensions(Map.values(assets))
      |> Map.put(:identifiers, blocks |> linked_identifier_ids() |> readable_identifiers(actor))

    head =
      %{
        content_type: Codec.content_type(schema),
        id: entry.id,
        title: Catalog.describe(entry).title,
        status: to_string(Map.get(entry, :status)),
        live: Map.get(entry, :status) == :published,
        fields: scalar_fields(entry),
        lists: outline_lists(schema, entry, actor),
        media: Map.new(assets, fn {name, {kind, id}} -> {name, media_summary(kind, id, dimensions)} end)
      }
      |> put_present(:languages, languages(entry, actor))

    # A part shows its texts whole, as stored, unless that does not fit.
    attempts = for budget <- @outline_budgets, do: {budget, false}
    attempts = if Map.has_key?(roots, :part), do: [{hd(@outline_budgets), true} | attempts], else: attempts

    result =
      Enum.find_value(attempts, fn {budget, whole?} -> fitting_outline(head, roots, dimensions, budget, whole?) end)

    on_entry(result, {schema, entry.id})
  end

  defp run("translation_work", args, %{actor: actor}) do
    result = TranslationWork.run(args, actor)
    schema = schema!(result.content_type)

    case result do
      %{source: %{id: source_id}} -> {result, [{schema, result.id}, {schema, source_id}]}
      _ -> on_entry(result, {schema, result.id})
    end
  end

  defp run("list_modules", args, %{actor: actor}) do
    schema = readable_schema!(args["content_type"], actor)
    field = args["field"] || "blocks"

    unless Enum.any?(schema.__blocks_fields__(), &(to_string(&1.name) == field)),
      do: Error.fail!("#{args["content_type"]} has no block field #{field}.")

    set = Proposals.module_set(schema, field)

    modules =
      (BlockSlots.modules(set) ++ multi_modules(set))
      |> Enum.sort_by(&{&1.sequence, &1.id})
      |> Enum.map(fn module ->
        %{
          module: "local:#{module.id}",
          name: label(module.name),
          namespace: label(module.namespace),
          help: shorten(label(module.help_text)),
          slots: Enum.map(module.refs || [], &"#{&1.name} (#{&1.data.type})")
        }
        |> then(&if(module.multi, do: Map.put(&1, :multi, true), else: &1))
      end)

    %{modules: modules}
  end

  defp run("describe_module", args, %{actor: actor}) do
    editor!(actor)
    {origin, id} = Content.SharedLibrary.reference(args["module"])
    module = Content.fetch_module(id, origin) || Error.fail!("Unknown module #{inspect(args["module"])}.")
    description = describe_module(module, origin)

    cond do
      module.multi ->
        Map.merge(description, %{
          entries: module |> entry_modules(origin) |> Enum.map(&describe_module(&1, origin)),
          note:
            "Blocks of this module hold their entries as children (see entry_outline). Change an entry with its own block_uid; add one with insert_block and parent set to the multi block's uid."
        })

      module.parent_id ->
        Map.put(description, :entry_of, "#{origin}:#{module.parent_id}")

      true ->
        description
    end
  end

  defp run("request_media", args, %{actor: actor}) do
    kind = media_kind!(args["kind"])

    from_entry =
      case args["from_entry"] do
        %{"content_type" => type, "id" => id} -> for {^kind, id} <- entry_media(schema!(type), id, actor), do: id
        _ -> []
      end

    suggested = Enum.take(Enum.uniq(from_entry ++ library_search(kind, args["query"], actor)), 24)

    %{
      asked: true,
      kind: kind,
      suggested: suggested,
      note:
        "The editor is asked, with #{length(suggested)} library suggestions. End your turn with a short question and wait for their reply; what they pick arrives as attachments (list_attachments)."
    }
  end

  # The pictures are not in the result: `Brando.AI.Agent.Loop` attaches them
  # from `look`, so the stored conversation holds references only.
  defp run("look_at_media", args, %{actor: actor}) do
    kind = media_kind!(args["kind"])
    ids = args["ids"] |> List.wrap() |> Enum.map(&integer/1) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.take(24)

    readable =
      Enum.filter(ids, fn id ->
        match?({:ok, _}, Error.protect(fn -> Dependencies.load!(to_string(kind), id, actor) end))
      end)

    dimensions = dimensions([], Enum.map(readable, &{kind, &1}))
    titles = titles(kind, readable)

    %{
      look: Enum.map(readable, &[to_string(kind), &1]),
      media:
        readable
        |> Enum.with_index(1)
        |> Enum.map(fn {id, n} ->
          Map.merge(%{picture: n, kind: kind, id: id, title: titles[id]}, Map.get(dimensions, {kind, id}, %{}))
        end),
      unavailable: ids -- readable,
      note: "The pictures follow, numbered in this order."
    }
  end

  defp run("list_entry_media", args, %{actor: actor}) do
    schema = schema!(args["content_type"])
    id = Catalog.id!(args["id"])
    media = entry_media(schema, id, actor)
    media = if kind = args["kind"], do: Enum.filter(media, &(elem(&1, 0) == media_kind!(kind))), else: media
    dimensions = dimensions([], media)
    titles = Map.new([:image, :video], fn kind -> {kind, titles(kind, for({^kind, id} <- media, do: id))} end)

    result = %{
      media:
        media
        |> Enum.take(60)
        |> Enum.map(fn {kind, id} ->
          Map.merge(%{kind: kind, id: id, title: titles[kind][id]}, Map.get(dimensions, {kind, id}, %{}))
        end),
      total: length(media)
    }

    on_entry(result, {schema, id})
  end

  defp run("list_selection_options", args, %{actor: actor}) do
    editor!(actor)
    {origin, id} = Content.SharedLibrary.reference(args["module"])
    module = Content.fetch_module(id, origin) || Error.fail!("Unknown module #{inspect(args["module"])}.")

    unless module.datasource && module.datasource_type in [:selection, :single],
      do: Error.fail!("This module does not show chosen entries.")

    query = String.downcase(to_string(args["query"] || ""))

    options =
      module
      |> Proposals.selection_options(args["language"])
      |> readable_options(actor)
      |> Enum.filter(&String.contains?(String.downcase(option_title(&1)), query))

    %{
      total: length(options),
      options:
        options
        |> Enum.take(100)
        |> Enum.map(&selection_option/1),
      note: if(length(options) > 100, do: "Only the first 100 are listed. Narrow with query.")
    }
  end

  defp run("list_attachments", _args, %{attachments: attachments}) do
    %{
      attachments:
        attachments
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(fn {alias, attachment} ->
          %{alias: alias, kind: to_string(attachment.kind), id: attachment.id, label: attachment[:label]}
        end)
    }
  end

  defp run("search_assets", %{"kind" => kind} = args, %{actor: actor}) when kind in ~w(image video file) do
    kind = String.to_existing_atom(kind)

    ids =
      if to_string(args["query"] || "") == "",
        do: kind |> to_string() |> Dependencies.options(actor, "") |> Enum.map(& &1.id),
        else: library_search(kind, args["query"], actor)

    ids = Enum.take(ids, limit(args))

    titles = titles(kind, ids)
    dimensions = if kind in [:image, :video], do: dimensions([], Enum.map(ids, &{kind, &1})), else: %{}

    %{assets: Enum.map(ids, &Map.merge(%{kind: kind, id: &1, label: titles[&1]}, Map.get(dimensions, {kind, &1}, %{})))}
  end

  defp run("search_assets", _args, _context), do: Error.fail!("kind is image, video or file.")

  defp run("find_media_folders", args, %{actor: actor}),
    do: Folders.find(media_kind!(args["kind"]), args["name"], actor)

  defp run("attach_folder", _args, %{conversation_id: nil}),
    do: Error.fail!("Media can only be attached in a conversation.")

  defp run("attach_folder", args, %{actor: actor, conversation_id: conversation_id}) do
    kind = media_kind!(args["kind"])
    offset = max(integer(args["offset"]) || 0, 0)

    page =
      Folders.assets(kind, integer(args["folder_id"]), actor,
        subfolders: args["subfolders"] == true,
        offset: offset,
        limit: integer(args["limit"])
      )

    {:ok, %{attached: attached, unavailable: unavailable}} =
      case Brando.AI.Agent.attach_many(conversation_id, Enum.map(page.ids, &{kind, &1}), actor) do
        {:ok, _} = ok -> ok
        {:error, message} -> Error.fail!(message)
      end

    next = offset + length(page.ids)

    %{
      folder: page.folder,
      subfolders: args["subfolders"] == true,
      total: page.total,
      offset: offset,
      attached: Enum.map(attached, &Map.take(&1, [:alias, :id, :label, :new])),
      unavailable: Enum.map(unavailable, &Map.take(&1, [:id, :reason])),
      next_offset: if(next < page.total, do: next),
      remaining: max(page.total - next, 0)
    }
    |> Map.put(:note, folder_note(page.total, next))
  end

  defp run("prepare_proposal", args, context) do
    aliases = Map.new(context.attachments, fn {alias, a} -> {alias, {a.kind, a.id}} end)
    auto? = auto_apply?(args["apply"])

    with {:ok, operations} <- Codec.decode_all(List.wrap(args["operations"]), aliases),
         {:ok, proposal} <-
           Proposals.propose(operations, context.actor,
             conversation_id: context.conversation_id,
             supersedes: refinable(context),
             replaces: replaces(context, args),
             summary: args["summary"],
             origin: origin(context),
             client: context.client
           ) do
      result = if auto?, do: auto_apply(proposal, context), else: review(proposal)
      {result, prepared_entries(proposal)}
    else
      {:error, message} -> Error.fail!(message)
    end
  end

  # A connected tool's own proposals (`Proposals.connection_proposal/4` says whose)
  defp run("list_proposals", args, context) do
    status = args["status"]

    if not is_nil(status) and status not in Proposals.Record.statuses(),
      do: Error.fail!("status is one of #{Enum.join(Proposals.Record.statuses(), ", ")}, not #{inspect(status)}.")

    if not is_nil(args["proposal_id"]) and not is_binary(args["proposal_id"]),
      do: Error.fail!("proposal_id is a proposal_id from prepare_proposal, not #{inspect(args["proposal_id"])}.")

    proposals =
      Proposals.list_connection(context.actor, context.client,
        status: status,
        id: args["proposal_id"],
        limit: proposal_limit(args["limit"])
      )

    %{proposals: Enum.map(proposals, &listed_proposal/1)}
  end

  defp run("cancel_proposal", args, context) do
    case Proposals.cancel_connection(args["proposal_id"], context.actor, context.client) do
      {:ok, record} ->
        entries =
          for {type, id} when is_integer(id) <- Proposals.Record.entries(record.operations),
              {:ok, schema} <- [Codec.schema(type)],
              :ok == Boundary.authorize_record(context.actor, :read, schema, id),
              do: {schema, id}

        result = %{
          proposal_id: record.id,
          version: record.version,
          status: record.status,
          note: "Cancelled. Content is untouched."
        }

        {result, entries}

      {:error, message} ->
        Error.fail!(message)
    end
  end

  # A connected tool's own proposal: whose is decided from the stored record
  # before the proposal is rebuilt, so another's id answers as unknown
  defp run("preview_proposal", args, context) do
    record =
      case Proposals.connection_proposal(args["proposal_id"], context.actor, context.client) do
        {:ok, record} -> record
        {:error, message} -> Error.fail!(message)
      end

    under_review!(record)
    version = preview_version!(args["version"])
    target = preview_entry!(args["target"])

    unless is_nil(args["preview_target"]) or is_binary(args["preview_target"]),
      do: Error.fail!("preview_target is the name of a preview view, such as \"default\".")

    proposal =
      case Proposals.get(record.id, context.actor) do
        {:ok, proposal} -> proposal
        {:error, message} -> Error.fail!(message)
      end

    case Proposals.Preview.snapshot(proposal, target, context.actor,
           version: version,
           preview_target: args["preview_target"]
         ) do
      {:ok, url, expires_at} ->
        result = %{
          url: url,
          expires_at: expires_at,
          proposal_id: record.id,
          shows: to_string(version),
          note:
            "Opens without a login until expires_at, while the proposal is pending or approved. Nothing is saved. " <>
              "Do not share it beyond the person: anyone with the link can see the page."
        }

        on_entry(result, target)

      {:error, reason} ->
        Error.fail!(preview_error(reason, proposal, target))
    end
  end

  # Creating a translation reads its source without holding a fingerprint.
  # A rejected operation may never have reached or been allowed to read it.
  defp prepared_entries(proposal) do
    sources =
      for {%Proposals.CreateTranslation{source: source}, index} <- Enum.with_index(proposal.operations),
          not Enum.any?(proposal.problems, &(&1[:operation] == index)),
          do: source

    Enum.uniq(Map.keys(proposal.fingerprints) ++ sources)
  end

  # A preview may be of an entry that exists only in the proposal.
  defp on_entry(result, {:new, _ref}), do: result
  defp on_entry(result, entry), do: {result, [entry]}

  # One part of a long entry, in full: a block and everything below it.
  defp outline_part(roots, uid) when is_binary(uid) do
    case roots |> Map.values() |> List.flatten() |> BlockTree.find_saved(uid) do
      {block, _parent, _index} -> %{part: [block]}
      nil -> Error.fail!("No block #{uid} in this entry.")
    end
  end

  defp outline_part(roots, _uid), do: roots

  # The outline at `budget`, or nil when it does not fit in the reply
  defp fitting_outline(head, roots, dimensions, budget, whole?) do
    dimensions = Map.put(dimensions, :whole_texts, whole?)

    {blocks, described} =
      Enum.map_reduce(roots, 0, fn {name, blocks}, described ->
        {blocks, described} = outline(blocks, dimensions, described, budget)
        {{name, blocks}, described}
      end)

    outline = Map.put(head, :blocks, Map.new(blocks))
    notes = outline_notes(described > budget && budget, Map.has_key?(roots, :part) and not whole?)
    outline = if notes == [], do: outline, else: Map.put(outline, :note, Enum.join(notes, " "))

    if budget == 0 or byte_size(Jason.encode!(outline)) <= @outline_bytes, do: outline
  end

  defp auto_apply?(nil), do: false
  defp auto_apply?("if_allowed"), do: true
  defp auto_apply?(other), do: Error.fail!(~s(apply is "if_allowed" or left out, not #{inspect(other)}.))

  # Stored and committed already; applied now when the connection and the
  # operations allow it, else it waits for review as any proposal does.
  # A proposal with problems is not tried.
  defp auto_apply(proposal, context) do
    outcome =
      if proposal.problems == [],
        do: AutoApply.run(proposal.id, proposal.version, context.actor, context.grant_id, context.tenant),
        else: AutoApply.with_problems(proposal.id, proposal.version)

    case outcome do
      # What it replaced and what changes nothing, as a review says them
      {:applied, receipt} ->
        %{
          proposal_id: proposal.id,
          version: proposal.version,
          status: "applied",
          applied: true,
          applicable: true,
          created: receipt.mappings["created"] || %{},
          note: "Applied without review, as this connection allows: the translations are saved as unpublished drafts."
        }
        |> Map.merge(replaced(proposal))
        |> Map.merge(unchanged(proposal))

      {:waiting, reason} ->
        proposal |> review() |> Map.merge(%{applied: false, not_applied: reason})

      # Settled in the admin meanwhile: nothing left to review
      {:settled, status, reason} ->
        %{proposal_id: proposal.id, version: proposal.version, status: status, applied: false, not_applied: reason}
    end
  end

  defp origin(%{origin: origin}) when not is_nil(origin), do: origin
  defp origin(%{conversation_id: nil}), do: :mcp
  defp origin(_context), do: :assistant

  # Refine the conversation's proposal while it is under review; after it is
  # applied or cancelled, a new proposal starts at version 1.
  defp refinable(%{proposal_id: nil}), do: nil

  defp refinable(%{proposal_id: id, actor: actor}) do
    case Proposals.get(id, actor) do
      {:ok, %{status: status}} when status in ~w(pending approved) -> id
      _ -> nil
    end
  end

  # A connected tool, outside a conversation, names the proposal it refines
  # with `replaces`; without it, its latest proposal is refined when it has
  # problems or touches the same entries (`Proposals.propose/3`).
  defp replaces(%{conversation_id: nil, proposal_id: nil}, args) do
    case args["replaces"] do
      id when is_binary(id) and id != "" -> id
      nil -> :latest
      "" -> :latest
      other -> Error.fail!("replaces is a proposal_id from an earlier prepare_proposal result, not #{inspect(other)}.")
    end
  end

  defp replaces(_context, _args), do: nil

  defp under_review!(record) do
    cond do
      record.status not in ~w(pending approved) ->
        Error.fail!(
          "Proposal #{record.id} is #{record.status}, so it has no preview. Only a pending or approved proposal has one."
        )

      DateTime.compare(record.expires_at, DateTime.utc_now()) == :lt ->
        Error.fail!("Proposal #{record.id} has expired and can no longer be approved. Prepare it again to preview it.")

      true ->
        :ok
    end
  end

  defp preview_version!(nil), do: :proposed
  defp preview_version!("proposed"), do: :proposed
  defp preview_version!("before"), do: :before
  defp preview_version!(version), do: Error.fail!(~s(version is "proposed" or "before", not #{inspect(version)}.))

  defp preview_entry!(%{"new" => ref}) when is_binary(ref), do: {:new, ref}

  defp preview_entry!(%{"content_type" => name, "id" => id}) do
    schema =
      case Codec.schema(name) do
        {:ok, schema} -> schema
        :error -> Error.fail!("This entry is not part of the proposal.")
      end

    case integer(id) do
      id when is_integer(id) and id > 0 -> {schema, id}
      _ -> Error.fail!("target needs a numeric id.")
    end
  end

  defp preview_entry!(_target),
    do: Error.fail!(~s(target is an entry of the proposal: {"content_type":T,"id":N} or {"new":R}.))

  defp preview_error(:not_created, _proposal, _target),
    do: "The proposal creates this entry, so it has no version before it. Leave out version, or use \"proposed\"."

  defp preview_error(:no_preview_target, _proposal, _target), do: "This content type has no page preview."

  defp preview_error(:problems, _proposal, _target),
    do:
      "The proposal has problems, so its page is not rendered. Fix them and call prepare_proposal again with replaces; version \"before\" still shows the saved page."

  defp preview_error(:forbidden, _proposal, _target), do: "You may not edit this entry, so it has no preview."

  defp preview_error(:missing_site_context, _proposal, _target),
    do: "This connection's site or environment could not be found, so the page has no link. Nothing was stored."

  defp preview_error(message, _proposal, _target) when is_binary(message), do: message
  defp preview_error(reason, _proposal, _target), do: "The page could not be stored: #{inspect(reason)}."

  defp proposal_limit(limit) when is_integer(limit), do: limit |> max(1) |> min(@max_proposal_limit)
  defp proposal_limit(_limit), do: @proposal_limit

  defp listed_proposal(%{record: record, created: created, superseded_by: superseded_by}) do
    expired? =
      record.status in ~w(pending approved) and DateTime.compare(record.expires_at, DateTime.utc_now()) == :lt

    %{
      proposal_id: record.id,
      version: record.version,
      status: record.status,
      changed_at: record.updated_at,
      expires_at: record.expires_at,
      entries: proposal_entries(record.operations, created)
    }
    |> Map.merge(listed_summary(record.summary))
    # Why it was not applied without review, while it waits
    |> Map.merge(
      if(record.auto_apply_reason && record.status in ~w(pending approved),
        do: %{not_applied: record.auto_apply_reason},
        else: %{}
      )
    )
    |> Map.merge(replaced_images(record.operations))
    |> Map.merge(synced_translations(record.operations))
    |> Map.merge(if(expired?, do: %{expired: true}, else: %{}))
    |> Map.merge(if(superseded_by, do: %{superseded_by: superseded_by}, else: %{}))
    # Only the person can approve, apply or undo their proposal, except one
    # their connection applied without review. Who stored a version or
    # cancelled one is not kept.
    |> Map.merge(changed_by(record))
  end

  defp changed_by(%{status: "applied", auto_applied_grant_id: id}) when is_integer(id),
    do: %{changed_by: "connection", applied_automatically: true}

  defp changed_by(%{status: "undone", auto_applied_grant_id: id}) when is_integer(id),
    do: %{changed_by: "person", applied_automatically: true}

  defp changed_by(%{status: status}) when status in ~w(approved applied undone), do: %{changed_by: "person"}
  defp changed_by(_record), do: %{}

  defp listed_summary(summary) when is_binary(summary) do
    if String.length(summary) > @listed_summary,
      do: %{summary: String.slice(summary, 0, @listed_summary - 1) <> "…", summary_cut: true},
      else: %{summary: summary}
  end

  defp listed_summary(summary), do: %{summary: summary}

  # The library images a stored proposal gives another image's file. The
  # entries using them are not looked up.
  defp replaced_images(operations) do
    replaced =
      for %{"op" => "replace_image_file", "asset" => asset, "with" => with} <- List.wrap(operations),
          do: Map.put(stored_asset(asset), :with, stored_asset(with))

    if replaced == [], do: %{}, else: %{replaced_images: Enum.uniq(replaced)}
  end

  # What each sync_translation takes, as counted when it was prepared
  defp synced_translations(operations) do
    synced =
      for %{"op" => "sync_translation", "target" => %{"content_type" => type, "id" => id}} = op <- List.wrap(operations) do
        takes = op["takes"] || %{}

        %{
          content_type: type,
          id: id,
          links: takes["links"] || 0,
          media: takes["media"] || 0,
          values: takes["values"] || 0,
          left: takes["left"] || 0
        }
      end

    if synced == [], do: %{}, else: %{synced_translations: synced}
  end

  defp stored_asset(%{"kind" => kind, "id" => id}), do: %{kind: kind, id: id}
  defp stored_asset(_asset), do: %{}

  # The entries a stored proposal changes and creates, read from its frozen
  # operations without decoding them, so a proposal naming a content type
  # the catalogue no longer lists is still listed.
  defp proposal_entries(operations, created) do
    operations = Enum.filter(List.wrap(operations), &is_map/1)
    created_types = Map.new(for(op <- operations, {ref, type} <- created_entry(op), do: {ref, type}))

    operations
    |> Proposals.Record.entries()
    |> Enum.map(fn
      {:new, ref} ->
        entry = %{content_type: created_types[ref], ref: ref}
        if is_integer(created[ref]), do: Map.put(entry, :id, created[ref]), else: entry

      {content_type, id} ->
        %{content_type: content_type, id: id}
    end)
  end

  defp created_entry(%{"op" => "create_entry", "ref" => ref, "content_type" => type}), do: [{ref, type}]

  defp created_entry(%{"op" => "create_translation", "ref" => ref, "source" => %{"content_type" => type}}),
    do: [{ref, type}]

  defp created_entry(_op), do: []

  @doc "A compact review of a stored proposal, as `prepare_proposal` returns it."
  @spec review(Proposals.Proposal.t()) :: map()
  def review(proposal) do
    %{
      proposal_id: proposal.id,
      version: proposal.version,
      applicable: proposal.problems == [],
      problems:
        Enum.map(proposal.problems, fn problem ->
          %{operation: problem[:operation], code: problem.code, message: problem.message}
          |> Map.merge(if(problem[:target], do: %{target: target_key(problem.target)}, else: %{}))
          # The translation unit a translate problem is about; its label in
          # the message repeats for every block of the same module.
          |> Map.merge(if(problem[:key], do: %{key: problem.key}, else: %{}))
        end),
      effects:
        proposal.effects
        |> Map.update!(:live, fn live -> Enum.map(live, &target_key/1) end)
        # Said only of a proposal that replaces an image's file
        |> Map.reject(fn {key, count} -> key == :replaced_images and count in [0, nil] end),
      note: "The user reviews and approves this in the admin. Nothing is saved yet."
    }
    |> Map.merge(review_place(proposal))
    |> Map.merge(unchanged(proposal))
  end

  defp unchanged(proposal) do
    case Proposals.notes(proposal) do
      [] -> %{}
      notes -> %{unchanged: %{operations: notes, advice: "These change nothing. Drop them, or tell the editor why."}}
    end
  end

  # The connected tool's earlier proposal this one replaced
  defp replaced(%{supersedes_id: id} = proposal) when not is_nil(id),
    do: %{replaced: id, replaced_summary: proposal.supersedes_summary, replaced_version: proposal.version - 1}

  defp replaced(_proposal), do: %{}

  # A proposal from outside the admin is reviewed under "From connected tools".
  # With an entry whose page can be previewed, and no problems (the preview
  # waits for them, and hides the cards listing them), `preview_url` opens
  # the review on that page.
  defp review_place(%{conversation_id: nil, id: id} = proposal) when is_binary(id) do
    path = "/admin/assistant/connected/#{id}"

    place = %{
      note:
        "The user reviews and approves this in the Brando admin, under Assistant → From connected tools. Nothing is saved yet.",
      review_url: review_url(path)
    }

    place = Map.merge(place, replaced(proposal))

    case proposal.problems in [nil, []] && Review.preview_key(proposal) do
      key when is_binary(key) -> Map.put(place, :preview_url, review_url(Review.preview_path(path, key)))
      _ -> place
    end
  end

  defp review_place(_proposal), do: %{}

  defp review_url(path) do
    Brando.endpoint().url() <> path
  rescue
    _ -> path
  end

  defp target_key(target) when is_binary(target), do: target
  defp target_key(target), do: Proposals.Proposal.key(target)

  # Every image and video an entry uses, in the order its blocks show them.
  defp entry_media(schema, id, actor) do
    entry = Catalog.load!(schema, id, actor, :read)
    blocks = schema.__blocks_fields__() |> Enum.flat_map(&Map.fetch!(entry, :"entry_#{&1.name}")) |> Enum.map(& &1.block)

    blocks
    |> block_media()
    |> Enum.concat(Map.values(entry_assets(schema, entry)))
    |> Enum.uniq()
  end

  # Library media for `query`, word by word: titles and file names, then the
  # media in folders named after a word. Media matching more words come first.
  defp library_search(kind, query, actor) do
    words = query |> to_string() |> String.split(~r/[\s,]+/, trim: true) |> Enum.filter(&(String.length(&1) >= 3))

    # Without words there is nothing to go by.
    if words == [] do
      []
    else
      by_name =
        Enum.flat_map(words, fn word -> kind |> to_string() |> Dependencies.options(actor, word) |> Enum.map(& &1.id) end)

      in_folders = Enum.flat_map(words, &folder_asset_ids(kind, &1, actor))

      (by_name ++ in_folders)
      |> Enum.frequencies()
      |> Enum.sort_by(fn {id, count} -> {-count, id} end)
      |> Enum.map(&elem(&1, 0))
    end
  end

  defp folder_asset_ids(kind, word, actor) do
    for folder <- Enum.take(Folders.find(kind, word, actor).folders, 2),
        id <- Folders.assets(kind, folder.id, actor, subfolders: true, limit: 12).ids,
        do: id
  end

  defp titles(:file, ids),
    do: Map.new(Brando.Repo.all(from(f in Brando.Files.File, where: f.id in ^ids)), &{&1.id, &1.title || &1.filename})

  defp titles(kind, ids) do
    schema = if kind == :video, do: Brando.Videos.Video, else: Brando.Images.Image

    Map.new(Brando.Repo.all(from(m in schema, where: m.id in ^ids, select: {m.id, m.title})), fn {id, title} ->
      {id, plain(title)}
    end)
  end

  defp plain(%{} = text), do: text["en"] || text |> Map.values() |> List.first()
  defp plain(text), do: text

  # A datasource lists whatever its code queries, whoever asks. Keep the
  # options the actor may read; an option's id is the identifier it chooses.
  defp readable_options(options, actor) do
    readable = options |> Enum.map(&Map.get(&1, :id)) |> readable_identifiers(actor)
    Enum.filter(options, &readable?(readable, Map.get(&1, :id)))
  end

  # The entry's lists, as `actor` may read them.
  defp outline_lists(schema, entry, actor) do
    Boundary.with_scope(Boundary.actor_scope(actor), fn ->
      for {name, _} <- EntryFields.lists(schema),
          current = EntryFields.current(entry, name),
          current not in [nil, ""],
          into: %{},
          do: {name, current}
    end)
  end

  # The identifiers among `ids` that `actor` may read, filtered as search and
  # the admin's pickers filter them (`Boundary.identifiers/1`), in the
  # actor's scope. Without group authorization, all of them.
  defp readable_identifiers(ids, actor) do
    ids = ids |> Enum.filter(&is_integer/1) |> Enum.uniq()

    cond do
      not Brando.Authorization.enabled?() ->
        :all

      ids == [] ->
        MapSet.new()

      true ->
        Boundary.with_scope(Boundary.actor_scope(actor), fn ->
          from(i in Brando.Content.Identifier, where: i.id in ^ids, select: i.id)
          |> Boundary.identifiers()
          |> Brando.Repo.all()
          |> MapSet.new()
        end)
    end
  end

  defp readable?(:all, _id), do: true
  defp readable?(%MapSet{} = readable, id), do: MapSet.member?(readable, id)
  defp readable?(_readable, _id), do: false

  # The identifiers that blocks, their table rows and their children choose
  # (a datasource selection) or link to (link variables).
  defp linked_identifier_ids(blocks) do
    Enum.flat_map(blocks, fn block ->
      vars = loaded(Map.get(block, :vars)) ++ Enum.flat_map(loaded(Map.get(block, :table_rows)), &loaded(&1.vars))

      Enum.map(loaded(Map.get(block, :block_identifiers)), & &1.identifier_id) ++
        for(%{type: :link} = var <- vars, {:identifier, id} <- [Var.link_target(var)], do: id) ++
        linked_identifier_ids(loaded(Map.get(block, :children)))
    end)
  end

  defp loaded(list) when is_list(list), do: list
  defp loaded(_not_loaded), do: []

  # Datasources usually list identifiers; a custom one may list its own maps.
  defp selection_option(%Brando.Content.Identifier{} = identifier) do
    %{
      identifier_id: identifier.id,
      title: identifier.title,
      content_type: inspect(identifier.schema),
      id: identifier.entry_id,
      language: identifier.language
    }
  end

  defp selection_option(option), do: %{identifier_id: option.id, title: option_title(option)}

  defp option_title(option), do: to_string(Map.get(option, :title) || Map.get(option, :label) || "")

  defp block_fields(schema) do
    Enum.map(schema.__blocks_fields__(), fn %{name: name} ->
      %{field: to_string(name), module_set: Proposals.module_set(schema, to_string(name)) || "all"}
    end)
  end

  defp scalar_fields(entry) do
    for {name, value} <- Map.from_struct(entry),
        is_binary(value) or is_number(value) or is_boolean(value),
        to_string(name) not in @system_fields,
        into: %{},
        do: {name, shorten(value)}
  end

  defp describe_module(module, origin) do
    %{
      module: "#{origin}:#{module.id}",
      name: label(module.name),
      help: label(module.help_text),
      insertable: BlockSlots.suitable_module?(module),
      slots:
        Enum.map(module.refs || [], fn ref ->
          %{
            name: ref.name,
            kind: ref.data.type,
            description: ref.description,
            settings: RefConfig.describe(ref),
            settable:
              cond do
                text = text_slot(ref.data.type) -> text
                html_values?(ref) -> "its parameters' values (settings), with set_ref_config"
                Proposals.accepts(ref) != [] -> Enum.map_join(Proposals.accepts(ref), " or ", &to_string/1)
                true -> "no"
              end
          }
        end),
      variables:
        Enum.map(module.vars || [], fn var ->
          %{
            key: var.key,
            type: to_string(var.type),
            label: I18nString.localized(var.label),
            instructions: I18nString.localized(var.instructions),
            options: if(var.type == :select, do: Enum.map(var.options || [], &option/1)),
            settable: settable(var)
          }
        end)
    }
    |> put_present(:table, table_description(module))
    |> put_present(:datasource, datasource_description(module))
  end

  # A table's rows each have the variables of the module's table template.
  defp table_description(module) do
    for var <- Proposals.table_vars(module) do
      %{key: var.key, type: to_string(var.type), label: I18nString.localized(var.label), settable: settable(var.type)}
    end
  end

  defp datasource_description(%{datasource: true, datasource_type: type}) when type in [:selection, :single],
    do: %{
      type: to_string(type),
      note: "Choose its entries with set_block_selection, from list_selection_options."
    }

  defp datasource_description(%{datasource: true, datasource_type: type}),
    do: %{type: to_string(type), note: "It lists entries by itself; nothing to choose."}

  defp datasource_description(_module), do: nil

  defp text_slot("text"), do: "text: simple HTML"
  defp text_slot("header"), do: "text: plain"
  defp text_slot("markdown"), do: "text: markdown"
  defp text_slot("map"), do: "text: an https Google Maps embed address"
  defp text_slot(_), do: nil

  defp html_values?(%{data: %{type: "html", data: data}}),
    do: Brando.Villain.Blocks.HtmlBlock.params_by_key(data || %{}) != %{}

  defp html_values?(_ref), do: false

  defp settable(%{type: :link, link_allow_custom_text: false}),
    do:
      ~s(a URL, an entry {"content_type":T,"id":N}, {"link":URL, entry or null,"new_tab":true|false}, or null for no link; ) <>
        "the module gives it its text"

  defp settable(%{type: type}), do: settable(type)

  defp settable(type) when type in [:string, :text, :rich_text], do: "a string"
  defp settable(:boolean), do: "true or false"
  defp settable(:select), do: "one of the options"
  defp settable(:color), do: "a colour such as #1a2b3c"
  defp settable(:date), do: "an ISO date, 2026-09-26"
  defp settable(:datetime), do: "an ISO datetime, 2026-09-26T12:00:00Z"
  defp settable(:image), do: ~s({"kind":"image","id":N} or {"asset":"image1"})
  defp settable(:video), do: ~s({"kind":"video","id":N} or {"asset":"video1"})

  defp settable(:link),
    do:
      ~s(a URL, an entry {"content_type":T,"id":N}, null for no link, or {"link":URL, entry or null,"text":T,"new_tab":true|false}: ) <>
        ~s(the text the link or button shows, plain, "" for the default; without "link" it keeps where it points)

  defp settable(:file), do: ~s({"kind":"file","id":N})
  defp settable(:gallery), do: ~s({"gallery":[media, …]}, images and videos in order)
  defp settable(_), do: "no"

  defp option(%{label: label, value: value}) do
    case I18nString.localized(label) do
      text when text in [nil, value] -> value
      text -> %{value: value, label: text}
    end
  end

  # Multi modules the field allows at its root. Their blocks start empty; the
  # entries are inserted as children.
  defp multi_modules(set) when set in [nil, "", "all"] do
    case Content.list_modules(%{preload: [:refs], order: "asc sequence"}) do
      {:ok, modules} -> Enum.filter(modules, &(&1.multi && is_nil(&1.parent_id)))
      _ -> []
    end
  end

  defp multi_modules(set) do
    case Content.get_module_set(%{matches: %{title: set}, preload: [module_set_modules: [module: :refs]]}) do
      {:ok, set} -> set.module_set_modules |> Enum.map(& &1.module) |> Enum.filter(&(&1.multi && is_nil(&1.parent_id)))
      _ -> []
    end
  end

  # The modules a multi module takes as entries.
  defp entry_modules(module, :local) do
    case Content.list_modules(%{filter: %{parent_id: module.id}, preload: [:vars, :refs], order: "asc sequence"}) do
      {:ok, modules} -> modules
      _ -> []
    end
  end

  defp entry_modules(_module, _origin), do: []

  # Outline `blocks` and their children, depth first. `described` counts the
  # blocks outlined in full, against `@outline_budget`.
  defp outline(blocks, dimensions, described, budget) do
    Enum.map_reduce(blocks, described, fn block, described ->
      {children, after_children} = outline(block.children || [], dimensions, described + 1, budget)

      summary =
        block
        |> block_summary(dimensions, described < budget)
        |> put_kind(block)
        |> then(&if(children == [], do: &1, else: Map.put(&1, :children, children)))

      {summary, after_children}
    end)
  end

  defp block_summary(block, dimensions, full?) do
    module = block.module_id && Content.fetch_module(block.module_id, block.module_origin || :local)
    summary = %{uid: block.uid, type: to_string(block.type), module_name: module && label(module.name)}
    if full?, do: Map.merge(summary, details(block, dimensions)), else: summary
  end

  defp outline_notes(budget, shortened?) do
    [
      budget &&
        "Only the first #{budget} blocks are described in full; the rest show uid and module. Read one part in full with entry_outline and block_uid.",
      shortened? &&
        ~s(This part is too long to show its texts whole, so they are shortened. Read a smaller part, or copy a text to another block with {"from":{"block_uid":UID,"ref":NAME}} in prepare_proposal.)
    ]
    |> Enum.filter(& &1)
  end

  defp details(block, dimensions) do
    %{
      module: block.module_id && "#{block.module_origin || :local}:#{block.module_id}",
      active: block.active,
      texts: ref_texts(block.refs, dimensions[:whole_texts]),
      media: ref_media(block.refs, dimensions),
      values: var_values(block.vars, dimensions)
    }
    |> put_present(:table, table_rows(block, dimensions))
    |> put_present(:selection, selection(block, dimensions))
    |> put_present(:anchor, block.anchor)
    |> put_present(:description, block.description)
    |> put_present(:settings, ref_settings(block.refs))
    |> put_present(:refs_off, for(%{active: false, name: name} <- block.refs, do: name))
  end

  defp table_rows(%{table_rows: rows}, dimensions) when is_list(rows),
    do:
      Enum.map(rows, fn row -> Map.new(row.vars || [], &{&1.key, var_value(&1, Map.take(dimensions, [:identifiers]))}) end)

  defp table_rows(_block, _dimensions), do: nil

  # A chosen entry the actor may not read keeps its place, without its title.
  defp selection(%{block_identifiers: [_ | _] = chosen}, dimensions) do
    Enum.map(chosen, fn %{identifier_id: id} = chosen ->
      if readable?(dimensions[:identifiers], id),
        do: %{identifier_id: id, title: chosen.identifier && chosen.identifier.title},
        else: %{identifier_id: id}
    end)
  end

  defp selection(_block, _dimensions), do: nil

  defp ref_settings(refs),
    do: for(ref <- refs, current = RefConfig.current(ref), current != %{}, into: %{}, do: {ref.name, current})

  # Other language versions the actor may read, and whether they follow this
  # entry by sync.
  defp languages(entry, actor) do
    case Brando.Content.Proposals.Languages.versions(entry) do
      {_role, []} ->
        nil

      {role, versions} ->
        language_versions(role, readable_versions(entry, versions, actor), follows_source?(entry, role))
    end
  end

  # From the entry's own membership: the versions listed are only those the
  # actor may read, and the source may not be among them
  defp follows_source?(%schema{id: id}, :target),
    do: match?(%{synchronized: true}, Brando.Translations.get_member(schema, id))

  defp follows_source?(_entry, _role), do: false

  defp language_versions(_role, [], false), do: nil

  defp language_versions(role, versions, follows?) do
    %{
      role: role && to_string(role),
      versions: versions,
      note: language_note(role, follows?)
    }
  end

  defp language_note(:source, _versions),
    do:
      "Synchronized versions get this entry's structure and media when a proposal is applied, with its new text to translate. " <>
        "A proposal changes a synchronized version only with translate (its text), sync_translation (the links, media and " <>
        "source-controlled values its source changed) and set_fields on its own fields, such as its status or slug."

  defp language_note(:target, true),
    do:
      "This entry is a synchronized translation: it follows its source. Write its text with translate (read translation_work first), " <>
        "and take what its source changed besides text (translation_work's other) with sync_translation; " <>
        "set_fields may set only its own fields, such as its status or slug. Change its structure, media and other fields in the source: " <>
        "any other operation on this entry is refused."

  defp language_note(_role, _follows?),
    do: "Change another language version only when the editor asks; it is its own entry."

  defp readable_versions(%schema{}, versions, actor) do
    if Brando.Authorization.enabled?() do
      ids = Enum.map(versions, & &1.id)

      readable =
        from(e in schema, where: e.id in ^ids, select: e.id)
        |> Catalog.scoped_query(schema, actor, :read)
        |> Brando.Repo.all()
        |> MapSet.new()

      Enum.filter(versions, &MapSet.member?(readable, &1.id))
    else
      versions
    end
  end

  defp put_present(map, _key, value) when value in [nil, "", [], %{}], do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp put_kind(summary, %{type: :slot, slot_name: name}), do: Map.put(summary, :slot, name)
  defp put_kind(summary, %{multi: true}), do: Map.put(summary, :multi, true)
  defp put_kind(summary, _block), do: summary

  defp ref_texts(refs, whole?) do
    for %{data: %{type: type, data: data}} = ref <- refs,
        text = ref_text(type, data, whole?),
        into: %{},
        do: {ref.name, text}
  end

  # Whole, a text is what `set_block_text` takes: rich text and Markdown with
  # their markup, so it can be written back or copied without losing any.
  defp ref_text(type, %{text: text}, true) when type in ["text", "header", "markdown"] and is_binary(text),
    do: text

  defp ref_text(type, data, _whole?), do: ref_text(type, data)

  defp ref_text(type, data) when type in ["text", "header", "markdown", "html"],
    do: shorten(HtmlSanitizeEx.strip_tags(data.text || ""))

  defp ref_text("svg", %{code: code}) when is_binary(code), do: "<svg> (#{byte_size(code)} bytes)"
  defp ref_text("map", %{embed_url: url}), do: url
  defp ref_text(_, _), do: nil

  defp ref_media(refs, dimensions) do
    for ref <- refs, summary = ref_media_summary(ref, dimensions), into: %{}, do: {ref.name, summary}
  end

  defp ref_media_summary(ref, dimensions) do
    cond do
      id = Map.get(ref, :image_id) -> media_summary(:image, id, dimensions)
      id = Map.get(ref, :video_id) -> media_summary(:video, id, dimensions)
      id = Map.get(ref, :file_id) -> %{kind: :file, id: id}
      items = gallery_items(Map.get(ref, :gallery)) -> gallery_summary(items, dimensions)
      true -> nil
    end
  end

  defp gallery_items(%{gallery_objects: [_ | _] = objects}),
    do: Enum.map(objects, &if(&1.video_id, do: {:video, &1.video_id}, else: {:image, &1.image_id}))

  defp gallery_items(_), do: nil

  defp gallery_summary(items, dimensions),
    do: %{kind: :gallery, items: Enum.map(items, fn {kind, id} -> media_summary(kind, id, dimensions) end)}

  # The entry's own image and video fields, such as a listing image.
  defp entry_assets(schema, entry) do
    for %{name: name, type: kind} <- Brando.Blueprint.Assets.__assets__(schema),
        kind in [:image, :video],
        id = Map.get(entry, :"#{name}_id"),
        into: %{},
        do: {to_string(name), {kind, id}}
  end

  defp media_summary(kind, id, dimensions), do: Map.merge(%{kind: kind, id: id}, Map.get(dimensions, {kind, id}, %{}))

  # Width, height and orientation of the media in `blocks`, in one query per kind.
  defp dimensions(blocks, extra) do
    ids =
      blocks
      |> block_media()
      |> Enum.concat(extra)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    for {kind, schema} <- [image: Brando.Images.Image, video: Brando.Videos.Video],
        ids = Map.get(ids, kind, []),
        ids != [],
        {id, width, height} <-
          Brando.Repo.all(from(m in schema, where: m.id in ^ids, select: {m.id, m.width, m.height})),
        into: %{},
        do: {{kind, id}, %{width: width, height: height, orientation: orientation(width, height)}}
  end

  # `{kind, id}` for every image and video in `blocks`, in the order they show them.
  defp block_media(blocks) do
    blocks
    |> Enum.flat_map(&tree_media/1)
    |> Enum.flat_map(&media_rows/1)
    |> Enum.flat_map(fn row -> for kind <- [:image, :video], id = Map.get(row, :"#{kind}_id"), do: {kind, id} end)
  end

  # A gallery's objects hold media too.
  defp media_rows(row) do
    case Map.get(row, :gallery) do
      %{gallery_objects: objects} when is_list(objects) -> [row | objects]
      _ -> [row]
    end
  end

  # Refs and vars both hold media.
  defp tree_media(block),
    do: (block.refs || []) ++ (block.vars || []) ++ Enum.flat_map(block.children || [], &tree_media/1)

  defp orientation(width, height) when is_integer(width) and is_integer(height) and width > 0 and height > 0 do
    cond do
      width > height -> "landscape"
      width < height -> "portrait"
      true -> "square"
    end
  end

  defp orientation(_, _), do: nil

  defp var_values(vars, dimensions) do
    for var <- vars, into: %{} do
      {var.key, var_value(var, dimensions)}
    end
  end

  defp var_value(%{type: :boolean} = var, _), do: var.value_boolean

  # A link names the entry it points to; the editor knows a project by its
  # title. Of an entry the actor may not read, it says only that. It reads
  # as the page renders it (`Var.link_target/1`).
  defp var_value(%{type: :link} = var, dimensions) do
    case Var.link_target(var) do
      {:identifier, id} -> var |> link_value(readable?(dimensions[:identifiers], id)) |> link_details(var)
      url -> url |> shorten() |> link_details(var)
    end
  end

  defp var_value(%{type: kind} = var, dimensions) when kind in [:image, :video] do
    case Map.get(var, :"#{kind}_id") do
      nil -> nil
      id -> media_summary(kind, id, dimensions)
    end
  end

  defp var_value(%{type: :file, file_id: id}, _), do: id && %{kind: :file, id: id}

  defp var_value(%{type: :gallery} = var, dimensions) do
    case gallery_items(Map.get(var, :gallery)) do
      nil -> nil
      items -> gallery_summary(items, dimensions)
    end
  end

  defp var_value(var, _), do: shorten(var.value)

  defp link_value(_var, false), do: %{unreadable: true}

  defp link_value(%{identifier: %{title: title} = identifier}, true) when is_binary(title),
    do: %{entry: shorten(title), content_type: Codec.content_type(identifier.schema), id: identifier.entry_id}

  defp link_value(var, true), do: shorten(var.value)

  # The text a link shows instead of its default, and a new tab, when set.
  defp link_details(target, %{link_text: text, link_target_blank: new_tab})
       when (is_binary(text) and text != "") or new_tab do
    target
    |> case do
      %{} = target -> target
      url -> %{url: url}
    end
    |> put_present(:text, text)
    |> then(&if(new_tab, do: Map.put(&1, :new_tab, true), else: &1))
  end

  defp link_details(target, _var), do: target

  # A content type the actor may read, described as unknown otherwise, so a
  # tool tells nothing about types the actor cannot see.
  defp readable_schema!(name, actor) do
    schema = schema!(name)

    if Brando.Authorization.Boundary.authorize(actor, :read, schema) == :ok,
      do: schema,
      else: Error.fail!("Unknown content type #{inspect(name)}. Use list_content_types.")
  end

  # Modules belong to the block fields of content types: only someone who
  # may edit one of those (`list_content_types`) may read them.
  defp editor!(actor) do
    editable? =
      Enum.any?(Catalog.proposable_schemas(), &(Brando.Authorization.Boundary.authorize(actor, :update, &1) == :ok))

    unless editable?, do: Error.fail!("There are no modules you can use.")
  end

  defp schema!(name) do
    case Codec.schema(name) do
      {:ok, schema} -> schema
      :error -> Error.fail!("Unknown content type #{inspect(name)}. Use list_content_types.")
    end
  end

  defp media_kind!("image"), do: :image
  defp media_kind!("video"), do: :video
  defp media_kind!(_), do: Error.fail!("kind is image or video.")

  defp integer(value) when is_integer(value), do: value

  defp integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp integer(_), do: nil

  defp folder_note(0, _next), do: "The folder is empty."
  defp folder_note(total, next) when next >= total, do: "All #{total} are attached."

  defp folder_note(total, next),
    do: "#{next} of #{total} are attached so far. Call attach_folder again with next_offset to attach the rest."

  defp limit(args), do: min(max(args["limit"] || 10, 1), @max_results)

  defp label(%{} = map), do: map["en"] || map |> Map.values() |> List.first()
  defp label(value), do: value

  defp shorten(nil), do: nil

  defp shorten(value) when is_binary(value) and byte_size(value) > @text_limit,
    do: String.slice(value, 0, @text_limit) <> "…"

  defp shorten(value), do: value

  defp locked_field_names(schema, actor) do
    if Boundary.superuser?(actor),
      do: [],
      else: schema |> LockedFields.held_keys(nil) |> Enum.map(&to_string/1)
  end

  defp publication(true), do: "New entries are created as drafts."

  defp publication(false) do
    "New entries are created as drafts. Set an existing entry's status to change it: published shows it, " <>
      "disabled deactivates it (hidden from the site, kept in the admin), draft takes it back to work on."
  end

  defp inspect_type(type) when is_atom(type), do: to_string(type)
  defp inspect_type(type), do: inspect(type)

  # A language field lists the languages it takes on this site. A new entry
  # left without one gets the default (`Proposals.new_entry_fields/2`).
  defp with_default(%{name: "language"} = field, schema) do
    field
    |> put_present(:languages, Proposals.entry_languages(schema))
    |> put_present(:default, Proposals.new_entry_language(schema))
  end

  defp with_default(field, _schema), do: field

  # Each field's label and instructions from the Blueprint's admin form, as
  # editors read them: "Introduction — Used for case listings". A field the
  # form does not show, or shows without a label, has none.

  defp with_descriptions(fields, schema) do
    descriptions = form_descriptions(schema)

    Enum.map(fields, fn %{name: name} = field ->
      case Map.get(descriptions, name) || Map.get(descriptions, String.replace_suffix(name, "_id", "")) do
        nil -> field
        description -> Map.put(field, :description, description)
      end
    end)
  end

  @description_limit 300

  defp form_descriptions(schema) do
    case function_exported?(schema, :__form__, 0) && schema.__form__() do
      %Brando.Blueprint.Forms.Form{tabs: tabs} ->
        for %{fields: fieldsets} <- tabs,
            %Brando.Blueprint.Forms.Fieldset{fields: inputs} <- fieldsets,
            {name, label, instructions} <- Enum.map(inputs, &form_text/1),
            description = description(schema, label, instructions),
            description,
            into: %{},
            do: {to_string(name), description}

      _ ->
        %{}
    end
  end

  defp form_text(%Brando.Blueprint.Forms.Input{name: name, opts: opts}),
    do: {name, opts[:label], opts[:instructions]}

  defp form_text(%Brando.Blueprint.Forms.Subform{name: name, label: label, instructions: instructions}),
    do: {name, label, instructions}

  defp form_text(_element), do: {nil, nil, nil}

  defp description(schema, label, instructions) do
    [label, instructions]
    |> Enum.map(&form_string(schema, &1))
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
    |> case do
      [] -> nil
      texts -> texts |> Enum.join(" — ") |> String.slice(0, @description_limit)
    end
  end

  # Labels and instructions are msgids in the Blueprint's Gettext domain
  defp form_string(schema, text) when is_binary(text) do
    %{domain: domain, schema: name} = schema.__naming__()
    translated = Gettext.dgettext(schema.__modules__(:gettext), String.downcase("#{domain}_#{name}"), text)
    translated |> String.replace(~r/<[^>]*>/, "") |> String.trim()
  end

  defp form_string(_schema, _text), do: nil
end
