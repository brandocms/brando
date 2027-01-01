# Blueprint forms

A Blueprint's `forms` section describes the admin form for its entries: the
tabs, the fieldsets in them, and an input for each field. A form LiveView
renders it with `BrandoAdmin.Components.Form`, which loads the entry, builds
the changeset with the Blueprint's `changeset/5`, and saves through the
context.

Field declarations are in [Attributes, relations, and assets](blueprint_fields.md);
recipes for media inputs are in [Images, files, and galleries](media.md).

<!-- usage-rules:start -->

## A complete example

```elixir
forms do
  form do
    default_params %{"status" => "draft"}
    blocks :blocks

    tab t("Content") do
      alert :info, t("The title and slug are shown in listings and links.")

      fieldset do
        size :half
        input :status, :status
        input :title, :text, label: t("Title")
        input :slug, :slug, source: :title, show_url: true, label: t("Slug")
        input :section, :radios,
          label: t("Section"),
          options: [
            %{label: t("News"), value: :news},
            %{label: t("Essays"), value: :essays}
          ]
        input :external_url, :text, label: t("External URL"), show_if: {:section, :news}
      end

      fieldset do
        size :half
        shaded true
        input :cover, :image, label: t("Cover")
        input :category_id, :select,
          label: t("Category"),
          options: &__MODULE__.category_options/2,
          resetable: true
      end
    end

    tab t("Links") do
      fieldset do
        inputs_for :links do
          label t("Links")
          cardinality :many
          style :inline
          default &__MODULE__.default_link/2

          input :title, :text, label: t("Title", MyApp.Articles.Link)
          input :url, :text, label: t("URL", MyApp.Articles.Link)
        end
      end
    end
  end
end

def category_options(_form, _opts), do: MyApp.Articles.list_categories!(%{order: "asc name"})
def default_link(_entry, _asset), do: %{}
```

<!-- usage-rules:end -->

<!-- usage-rules:start topic="admin-ui" -->

## The form LiveView

```elixir
defmodule MyAppAdmin.Articles.ArticleFormLive do
  use BrandoAdmin.LiveView.Form, schema: MyApp.Articles.Article

  alias BrandoAdmin.Components.Form

  def render(assigns) do
    ~H"""
    <.live_component
      module={Form}
      id="article_form"
      entry_id={@entry_id}
      current_user={@current_user}
      presences={@presences}
      schema={@schema}
    />
    """
  end
end
```

`use BrandoAdmin.LiveView.Form` takes `schema:` (required) and
`skip_image_hooks:` (a boolean, default `false`). It assigns `@schema`,
`@entry_id` (from the route's `entry_id` param, `nil` on create),
`@current_user` and `@presences`, and sets up presence, locking and sync for
the entry.

<!-- usage-rules:end -->

Give `BrandoAdmin.Components.Form`:

* `id`: always `"<singular>_form"`, such as `"article_form"`. Inputs and
  subforms send updates to the form by this id.
* `schema`, `entry_id`, `current_user` and `presences`.
* `name`: the [named form](#named-forms) to render. Default `:default`.
* `initial_params`: params for a new entry. When given and not empty, they
  replace the form's `default_params`.
* `layout`: `:entry` (default) heads the form with the entry's title, a
  breadcrumb with the content type and language, and the status control
  beside the title; Save and close sits in the toolbar. A new entry is headed
  "New" and the blueprint's singular name. Where "new" must agree with the
  noun, translate the msgid `"New %{type}"` in the blueprint's own Gettext
  domain (`projects_project.po`: `msgstr "Nytt %{type}"`); the blueprint's
  wording replaces the default. `:settings` is for a
  singleton settings screen: the form renders no heading (put a
  `Workspace.header` above it), shows its tabs as plain pill tabs, and saves
  in place from a sticky bar at the bottom.
* slots: the optional `:instructions` and `:footer`. A `:header` slot is
  accepted and not shown.

## Editing an entry together

When two people open the same saved entry, each sees the other's field
changes as the form validates them. This works on forms with or without
blocks, and on settings screens. The latest edit to a field wins. A required title left blank or
an invalid date also reaches the other editor, who can correct it.
Each language of a translated field has its own edit. If you type in
Norwegian while offline, reconnecting keeps a colleague's English edit.
If a colleague has changed the field you typed in while you were offline, their
change stays, and yours is offered as a [recovery copy](revisions.md#draft-recovery).
An array of tags selected with `:multi_select` counts as one field.

Passwords, redacted fields and rejected rich text stay out of the session
and recovery copies. A colleague's save leaves these edits on your open
form. Seeing a colleague's work alone creates no private recovery copy.
With collaborative text enabled, everyone who has unsaved edits in the
same field can recover the merged text.

Save includes unsaved changes from both editors in the fields the saving
form can write. A named form that omits the subtitle, for example, leaves
an edit to that field pending in forms that offer it. If a save leaves
one of your edits pending, your recovery copy keeps it, including on an
entry's first save. A custom control can also set an omitted field on
the server. Brando keeps that change in the author's copy and checks
their permissions again on restore.

A block's fields, its place and its removal are saved when your context
wrote them and the entry still has them after its callbacks. A change that
your context leaves out, or that the saving editor may not make, stays unsaved
in every open form, as the work of whoever made it, until a save stores it. That
includes a change your context turns back into the value there was, such as a
trailing space it trims. If your context stores another value than the one it was
given, the forms show the stored one. Return the entry with its blocks, as the
generated functions do: without them, any other value that is stored counts as
one that replaced the editor's, whose change then stays unsaved.

Edits made while a save is being written or after another editor opened
a revision as a working copy stay in the editor for the next save. This
also applies when the editor takes over the working copy in another tab
or restores it after reloading.

A row someone adds to a table in a block is there for everyone at once.
Others can type in it, pick or upload an image, file or video for it, move
it and save it before the editor who added it has saved. Removing a row
stands: typing that reaches the server afterwards does not bring it back,
and an upload that finishes afterwards stays in the library. A form that
comes back after a lost connection or a server restart keeps the rows its
editor removed or moved without saving, and leaves out rows others have
deleted in the meantime.

### Rows

Every row of a subform, and every input in it, is an edit of its own, whether
the entry stores its rows (`embeds_many`, `embeds_one`) or they have a table of
their own (`has_many`, `has_one`), and whether the form draws them as a table,
as cards of a [transformer](#transformers) or with a component of your own. Two
editors can add, move, remove and fill in rows at the same time. Both see the
same list, and the row you are in stays the row you are in when others change
around it.

* If someone removes a row you typed in, the row goes. The form shows you
  your text above the fields, so you can copy it into another row or discard
  it. Typing doesn't bring the row back.
* A save writes the rows as everyone sees them, a colleague's unsaved ones
  too. A new row with something in an input your form locks or doesn't have
  waits, whole, until someone who may write it saves.
* Saves of the same entry's rows run one after the other. If a save can't get
  its turn in time, the form stays open and nothing is saved. Set the wait
  with `config :brando, Brando.EditSession, turn_timeout: 10_000`
  (milliseconds).
* If your context sorts, changes or replaces rows as it saves, every open form
  takes its result. A value it drops stays unsaved in the forms.
* A recovery copy holds the rows you added, moved or removed and what you
  typed. Restoring it applies that to the rows there are by then.
* What you pick in a multi-select over a join table, or as a related entry, is
  a row too. If two editors pick the same thing, it is picked once.
* The pictures of a gallery are rows too, and so are those of a gallery on the
  entry itself or in a block. An image used twice is two pictures, each with its
  own place, caption and alt text. Two editors who pick the same image at the
  same moment get it twice.
* A relation that the form's `query` leaves out is left alone, on the screen and
  by a save.

An embedded row stores its own columns only. Picking an image, video or
file for it saves the asset's id. Keep galleries and related lists on the
entry, or in rows with a table of their own. A `virtual: true` attribute is
cast and validated with its row, and its input is empty again after a save.

When the entry's language changes, everyone editing that row stays together.
Translations with their own IDs have separate sessions, as do new entries
before their first save and a revision someone has opened as a working copy.

Route editors of the same entry to the same node. Their session runs in
memory on that node. Sites and environments have separate sessions.
If the editor cannot collect the fields in time, the form stays
open and nothing is saved. Try saving again.

If you press Save again while Brando collects the entry or waits for
your browser to send the form, only the first save runs. If you type
during that time, Brando keeps the editor open even if you chose
**Save and close** or **Save and create new**. Save again to include
any block edits you made after Brando collected the blocks.

If two saves overlap and the older text is written last, you can
keep typing and save the newer text from either tab. If the
server adjusts a value, such as a URI that was already taken, both
editors see the adjusted value unless someone has edited the field
again. If an older save then writes its URI, the adjusted URI stays
pending in both tabs for the next save.

## Editing text together

With `:collaborative_text` enabled, two editors can also type in the same
text field at once. Each sees the merged text as they work. In rich text
a coloured caret shows where the other editor is working. Undo acts on
your edits. The form saves the merged text of the fields it can write.

Shared text follows its row when you reorder a table or save a new
subform row. You can open another field in that row or keep typing while
other editors save it. When several editors save the same new row, its
text and undo history follow the row that survives, even if the save
notices arrive out of order. An editor who opens the entry during a
save joins the same text, even if other tabs still show the new row
without its saved ID. If another editor adds a sibling row, you keep
editing the row you opened.

An outside save updates fields with no pending edits. For example, if
someone restores an earlier title while a form is finishing a save,
both editors see the restored title, even if their tabs receive
earlier save notices after the session restarts. If the form fails validation,
the restored title and the errors on other inputs stay visible. Saving
a different field keeps the title. When the outside save includes
subform rows, both editors see the updated text even if they first
opened the field while Brando was checking that save.

If a writer disconnects before reporting what it stored, Brando may
be unable to tell whether an older save or an outside update changed
the field. Both tabs keep the newer text pending for the next save,
even if another writer finishes in the meantime.

If you undo a change after a form collects the text, even while it
renders blocks, the undo stays pending until a save stores it. If you
restore the original title and save before your tab sees another
editor’s save, the database may still hold their title. Both tabs keep
your undo through unrelated updates, and either editor can save it
again. This also applies to an undo in a subform row when an outside
update changes only the entry title. Once the text is saved, receiving
the same edit again doesn’t make it pending or prevent an outside
update.

You see changes to the text, and to the order of the rows, immediately.

Restoring a recovery copy makes only the changes it holds: rows you added are
there again, rows you removed go, and the text you typed is in its rows. A
translation fill replaces the text in the affected fields. Other rows keep their
editing history.

When a note crosses the edge of a link, button or jump anchor, Brando
keeps the link or anchor intact and marks both parts of the note with
the same note ID.

You can type while a plain input connects unless another form uses rich
text for the same field. In that case the plain input waits for the
session to confirm it can accept plain text. If a field you edited is
still connecting, Brando sends your latest edit before it saves the
entry, stores a revision, shows a review, opens a preview or shares
one. If the field fails to connect, Brando cancels the action and asks
you to try again. If the shared editor failed to load, the next attempt
downloads it again. Check the merged text before you save.
A rich text editor that was still loading when the connection dropped
opens after you reconnect. You can reset a caption to its default while
the editor loads. Saving waits for the reset to reach the shared text.

Brando uses the browser’s selection and the other editor’s latest
deletion to distinguish edits to repeated characters. Several separate
edits before the input connects can still be ambiguous. Check the merged
text before saving in that case.

This feature is off by default. To try it, rebuild the application's
backend assets with the matching Brando release, set the following option
and restart the application. Have editors save and close their forms
before switching it on or off.

```elixir
config :brando, :collaborative_text, true
```

Start on a single node with two accounts and check your own forms,
including restricted accounts, rich text styles and recovery copies.
To turn off character-level editing, remove the option or set it to
`false`. No database migration is needed. The ordinary editor continues
to share whole fields over LiveView without allocating a Yjs document.

* Brando shares plain and localized text inputs, textareas and Tiptap fields in the entry
  form and in keyed subform rows. In blocks it shares text variables,
  including table cells and child blocks, headings, body text, comments,
  descriptions, anchors and text overrides on media references. CodeMirror
  keeps field presence and the last value sent. So do controls in custom
  forms and the inputs on a transformer's cards.
* The server checks access on every edit. Only the active editing tab can
  write. Opening a revision as a working copy takes that form out of the
  shared document until the editor returns to the saved entry.
* Stored rich text that the shared editor cannot represent stays read-only.
  If someone restores such a value while the shared field is open, the
  editor shows the restored text. Saving other fields preserves the
  original HTML. If an earlier save overwrites a restored working copy,
  the restored text stays pending for the next save. Tiptap resumes
  editing when someone restores supported content. To edit the original
  HTML, open the form with sharing disabled.
* While the session shares a field as rich text, a form that shows it as
  a plain input marks it read-only. Saving other fields preserves line
  breaks even when the plain input can show only one line. Use the rich
  text editor to make changes. Read-only fields cannot run or accept AI
  suggestions, including when you reopen an entry with unsupported formatting.
* The entry session starts each field with the form’s text on first use.
  If another editor has already saved a new row and your form is still
  showing the temporary row, the field starts with the saved text.
  If a save fails validation, a new row stays in the form for correction.
  If the writer disconnects after storing the row but before announcing
  the save, an editor opening it during the session’s grace period can
  continue in the same shared field.
  The session holds one Yjs document in memory for that entry. Localized
  inputs keep a separate value for each language. Browser bindings
  receive only the field they open over
  the existing LiveView connection. Block order and nesting stay in the
  ordered block store.
  When the last editor leaves and the session's grace period expires, its
  text history goes away. The saved columns hold ordinary strings and HTML.
  A page that reconnects gets its own unsaved text back. Text typed offline in
  a field that others have open in the meantime is not merged into theirs: it
  is offered as a [recovery copy](revisions.md#draft-recovery).

## The form

```elixir
forms do
  form do
    default_params %{"status" => "draft"}
    query %{preload: [:category, :cover]}
    after_save &__MODULE__.notify_editors/2
    redirect_on_save &__MODULE__.after_save_path/3
    # tabs and blocks
  end
end
```

A `form` takes an optional name and these options:

* `default_params`: params cast into a new entry when the form opens on
  create. Use one kind of key throughout, all strings or all atoms; Ecto
  rejects a map that mixes them.
* `query`: how an existing entry is loaded. See
  [Loading the entry](#loading-the-entry).
* `after_save`: a function called with the saved entry and the current user
  after every save from this form. Its return value is ignored. It runs after
  the traits' `after_save/3` callbacks and does not run for saves made
  elsewhere, such as through the context.
* `redirect_on_save`: a function called with the socket, the saved entry and
  `:create` or `:update`. It returns the path to navigate to after **Save and
  close**. Without it, that button returns to the listing. **Save and
  continue** and **Save and create new** do not use it.

`query`, `after_save` and `redirect_on_save` accept a function capture or a
`{module, function, extra_args}` tuple. The runtime arguments come first and
`extra_args` are appended, so `{MyApp.Articles, :notify, [:editors]}` calls
`MyApp.Articles.notify(entry, user, :editors)`.

### Loading the entry

Without `query`, the form loads the entry with `%{matches: %{id: id}}` and
preloads every relation, asset and block field the Blueprint declares
(`Brando.Blueprint.preloads_for/1`).

A static map adds options to that query. Brando puts the entry ID into its
`:matches`, which must itself be a map when given:

```elixir
query %{preload: [:category, :cover, :links, project_gallery: [gallery_objects: :image]]}
```

A function receives the ID and returns the whole query, for loading that
depends on it:

```elixir
query &__MODULE__.form_query/1

def form_query(id), do: %{matches: %{id: id}, preload: [:category, :cover]}
```

<!-- usage-rules:start topic="admin-ui" -->

With either form, the automatic preloads are off: list every association the
form shows, including asset fields, galleries and `alternate_entries` for
translatable schemas. The ID is the route parameter, a string, until a new
entry is first saved. Brando always adds `with_deleted: true`, so a
soft-deleted entry can still be opened.

<!-- usage-rules:end -->

### Named forms

A Blueprint can declare more than one form, for example a short form for a
different workflow:

```elixir
forms do
  form do
    # the full form
  end

  form :password do
    tab t("Password") do
      fieldset do
        input :password, :password, label: t("Password"), confirmation: true
      end
    end
  end
end
```

The form component renders the one named in its `name` attribute:
`<.live_component module={Form} name={:password} ... />`. A missing name
raises when the form mounts. Form names must be unique.

## Tabs, alerts, and fieldsets

A form holds tabs; a tab holds alerts and fieldsets; a fieldset holds inputs
and subforms.

### Tabs

```elixir
tab t("Content") do
  # alerts and fieldsets
end
```

`tab` takes a name, shown on the tab button and translated through the
Blueprint's Gettext domain. The first tab opens first. When a save fails, the
form switches to the tab of the first field with an error. The error summary
names fields by their input's `label` (or the humanized field name), and
errors on a foreign key such as `cover_id` belong to the `cover` input.

### Alerts

```elixir
alert :info, t("The title and slug are shown in listings and links.")
alert :warning, &__MODULE__.quota_notice/1
alert :warning, {MyAppAdmin.FormAlerts, :quota_notice, [limit: 10]}
alert :warning, t("Templates look this fragment up by its key."), show_if: &__MODULE__.key_changed?/1
```

`alert` takes a type (`:info`, `:warning` or `:error`) and the content: a
string, translated like other labels, or a one-arity function component, as
a capture or an MFA tuple. The component receives `form`, `schema`,
`current_user`, `form_cid` and `form_id`.

`show_if:` takes a one-arity function. It receives the form and the alert
shows while it returns `true`, such as a warning that appears once an editor
starts changing something risky. An exception in it hides the alert.

A tab's alerts render above its fieldsets, wherever they are declared.
Alerts belong in tabs only, not in fieldsets.

### Fieldsets

```elixir
fieldset do
  label t("Publishing")
  size :half
  shaded true
  input :status, :status
end
```

Fieldset options are written inside the block:

* `size`: `:full` (the default), `:half` or `:third`. `:quarter` is accepted
  but has no styling and renders full width.
* `align`: `:start` (the default) or `:end`, which aligns the fieldset to
  the bottom of the row. `:center` is accepted and does nothing.
* `shaded`: a grey background. Default `false`.
* `style`: `:regular` (the default) or `:inline`, which places the inputs
  side by side.
* `label`: a section heading, translated.
* `superuser`: `true` renders the fieldset only for superusers, for
  technical settings editors have no use for. Other users do not get it at
  all, and a save from them ignores any value sent for its fields.
* `component`: a one-arity function component rendered above the inputs,
  such as an SEO preview. It receives `form`, `fieldset`, `relations`,
  `current_user`, `form_cid`, `form_id` and `id`, and renders read-only
  content; it does not own form state.

## Inputs

```elixir
input :title, :text, label: t("Title"), instructions: t("Shown in listings")
```

<!-- usage-rules:start -->

`input` takes the field name, a type, and options. The name must be a schema
field, a virtual field, an association or an embed of the Blueprint, and
appear once in the form.

<!-- usage-rules:end -->

### Common options

Every input type reads these:

* `label`: the label, translated through the Blueprint's Gettext domain.
  Without it the humanized field name is used; `label: :hidden` hides it.
* `instructions`: help text under the input, translated.
* `placeholder`: placeholder text, translated, for inputs that show one.
* `disabled`: `true` locks the field for everyone, `:unless_superuser` for
  everyone but superusers. A superuser is a user with the `:superuser` role,
  or with group authorization a member of the Superuser group, whatever role
  the account has (see the authorization guide).
* `readonly`: locks the field like `disabled`, with the same values.

  Every input type renders a locked field the same way: a lock after its
  label, and controls that take no edit. Text inputs (`:text`, `:textarea`,
  `:number`, `:email`, `:phone`, `:password`, `:slug`, the translated
  inputs and `:rich_text`) are read only, so their text can still be
  selected and a translated input's languages read; every other control is
  inert and faded, and a screen reader reads its value out with the label.
  A custom input component reads the lock as `@locked` (set by
  `prepare_input_component/1`) and passes it to `Primitives.field_base/1`
  as `locked`; a control that isn't text passes its value as text in the
  `:value` slot.

  A save ignores any value sent for a locked top-level input. The field
  keeps its saved value, or one Brando set: a new entry's `default_params`,
  a translation or, for a superuser, a revision's working copy. A restored recovery copy
  doesn't change it. An empty field takes the input's `default:`. A locked
  `:image`, `:file`, `:video` or `:gallery` input keeps its asset too: a
  picker's selection, an upload, removing it or resetting its drawer, a new
  copy from the image editor, a gallery edit and a recovery copy leave it as
  it is.

  A locked `:slug` input that is empty, as on a new entry, is generated
  from its `source` on the server, as an unlocked one is while
  editors type. A saved entry's locked slug stays as it is.

  A locked input in a subform's row (`has_many`, `has_one`, `embeds_many`
  or `embeds_one`) is kept the same way when the form saves, for the same
  users: a saved row keeps its value, found by the row's id wherever the
  row has moved, or its `default:` while that is empty; a new row takes
  the value the subform's `default` row gives it, else the input's
  `default:`, else a value the row's own changeset sets (a uid from
  `trait :ensure_uid`), and a locked `:slug` input in it is generated
  from its `source` in the row. The row's changeset validates these
  values, so a required locked input left empty fails the save. A
  `has_one` or `embeds_one` row the save replaces (one sent with another
  id, unless the relation is `on_replace: :update`) is a new row. Editors
  still add, remove and reorder rows, a transformer's too. A locked input
  whose field is itself an embed or a relation of the row (other than a
  media input) is kept from changing, and a new row has it empty. An `embeds_many` whose embedded schema has no primary
  key gives a save nothing to tell its rows apart by: a locked input in
  it is shown locked but saved as sent, and the form warns when it
  compiles (`mix brando.doctor` warns too, also when the Blueprint did
  not compile again after the embedded schema changed). Restoring a
  revision keeps a row's locked inputs as the form's save does. A content
  proposal by anyone but a superuser is refused when it sets one or translates
  the text in one, and a row it adds has them as a new row in the form does.
  Importing a [transfer bundle](content_transfer.md) keeps them too: a row of the
  bundle is the saved one that has the same in every other input and points at the
  same records.
* `monospace`: a monospace font, for keys and codes.
* `class`: extra classes on the input's wrapper.
* `debounce`: milliseconds after the last keystroke before validation.
  Entry and block text fields default to 120, the code editor to 300.
  Set `debounce: 500` to wait half a second on a particular field or
  `debounce: "blur"` to validate when the editor leaves it.
* `size`: the input's width inside its fieldset: `:full` (default), `:half`
  or `:third`.
* `hidden` and `show_if`: see [Showing a field depending on
  another](#showing-a-field-depending-on-another).

<!-- usage-rules:start -->

Options are not checked when the Blueprint compiles; a misspelled option is
ignored.

<!-- usage-rules:end -->

### Showing a field depending on another

<!-- usage-rules:start -->

`show_if:` shows an input only while another field has one of the given
values. `hidden:` does the opposite, and also takes `true` or a function:

* `show_if: {:kind, :url}` or `show_if: {:kind, [:url, :email]}`;
* `hidden: {:kind, :pdf}` or `hidden: {:kind, [:pdf, :audio]}`;
* `hidden: true`, which never shows the input;
* `hidden: &__MODULE__.hide_quote?/1`, which receives the form and hides the
  input while it returns `true`.

<!-- usage-rules:end -->

```elixir
input :kind, :radios, options: [%{label: t("Web link"), value: :url}, %{label: t("PDF"), value: :pdf}]
input :url, :text, show_if: {:kind, :url}
input :file, :file, show_if: {:kind, [:pdf, :audio]}
```

<!-- usage-rules:start topic="admin-ui" -->

Atoms and strings compare equal, so `{:kind, :url}` matches the param
`"url"`; other values must match exactly, so `{:count, 1}` does not match the
param `"1"`. The field in a tuple is checked when the Blueprint compiles.
`show_if` takes tuples only; a function there is ignored and the input always
shows. Use `hidden:` for a function.

<!-- usage-rules:end -->

The rules work the same in top-level fieldsets, subform rows and transformer
entries, where the field is one of the row's own. A hidden input is not
rendered, so it submits nothing and the entry keeps its current value. For a
value that must be submitted without being shown, use the `:hidden` input
type.

### Text and numbers

* `:text`: a single line. Reads [`ai_actions`](#ai-actions-on-a-field).
* `:textarea`: several lines. `rows:` sets the height (default 3). Reads
  `ai_actions`.
* `:number`: a number field.
* `:email`: an email field.
* `:phone`: a text field for phone numbers.
* `:password`: never shows the stored value. `confirmation: true` adds a
  second field, `<name>_confirmation`, for the changeset's
  `confirmation` constraint.
* `:code`: a code editor for source text such as HTML or Liquid.
* `:string_list`: a list of short strings edited one per row, for an
  attribute declared with [`:string_list`](blueprint_fields.md#string-lists)
  (or `Brando.Type.StringList`).
* `:disclosed_text`: shows "Label: value" and opens a text field on click,
  for values that rarely change.
* `:hidden`: a hidden input. `:hidden_i18n` does the same for each language
  of an `:i18n_string` field.

### Slugs

```elixir
input :slug, :slug, source: :title, show_url: true
```

`:slug` fills itself from another field while editors type, until they edit
the slug themselves on a new entry. If the editor changes the source
offline, the generated slug follows it on reconnect. A slug
[locked](#common-options) for the editor (`readonly` or `disabled`) is
generated the same way on the server, from the values the form saves,
while it is empty:

* `source`: the field, or list of fields, to build the slug from. The
  fields are checked when the Blueprint compiles.
* `camel_case: true`: builds `camelCase` instead of `kebab-case`.
* `show_url: true`: shows the entry's [absolute URL](blueprints.md#absolute-url)
  under the field.
* `prefix`: a string, or a function of the form's changeset, put in front of
  the generated slug. Pages use it to start a child page's URI with its
  parent's.

`from:` and `for:` are compile errors on a slug input; use `source:`.

### Choices

* `:toggle`: an on/off switch for a boolean. `compact: true` makes it smaller.
* `:checkbox`: a checkbox. `text:` sets the text beside it.
* `:status`: the four statuses (draft, pending, published, deactivated) as
  radio buttons, or as a dropdown with `compact: true`. Use it with
  `trait :status`.
* `:radios`: one radio button per option. See [Options](#options).
* `:select` and `:multi_select`: see below.
* `:color`: a color picker. `picker: false` hides the free picker,
  `palette_id:` offers the colors of a palette, and `opacity: true` allows
  transparency. `default:` sets the color of a new entry or row.
* `:date` and `:datetime`: date and date-time pickers. `default:` takes a
  value or a zero-arity function, for a new entry or row. One saved with the
  field empty stays empty, but for a row of an embedded schema without a
  primary key that holds nothing at all: it is taken for a new one.

### Options

<!-- usage-rules:start -->

`:radios`, `:select` and `:multi_select` take `options:`:

* a list of `%{label: ..., value: ...}` maps. Labels are translated through
  the Blueprint's Gettext domain, so use `t/1`;
* a list of entries, labelled by their identifiers and valued by their IDs;
* `:languages` or `:admin_languages`, for the configured content or admin
  languages;
* a function receiving the form and the input's options, returning one of
  the lists above:

```elixir
input :category_id, :select, options: &__MODULE__.category_options/2

def category_options(_form, _opts), do: MyApp.Articles.list_categories!(%{order: "asc name"})
```

Options are maps or entries; `{label, value}` tuples are not supported in
forms.

Labels are text: markup in a label shows as written, since labels often come
from data other admins control (entry titles, user names). A label built in
code that needs markup, such as a colour swatch, is passed as
`Phoenix.HTML.raw(html)` with any stored value in it escaped
(`Phoenix.HTML.html_escape/1`). Never wrap a stored value itself.

<!-- usage-rules:end -->

Select and multi-select run the function when the picker opens, so the list is
current. While the picker is closed they keep only the options they show, the
selected ones, and run the function to name those: when the form opens, on an
explicit refresh, and when a value they haven't shown before is selected. They
don't run it on every change. When its options depend on other fields, list them in
`options_depends_on:` so the options also reload when those values change:

```elixir
input :parent_id, :select,
  options: &__MODULE__.parent_options/2,
  options_depends_on: [:id, :language]
```

The list controls automatic reloads. Opening or explicitly refreshing
a picker gives its options function the current form, including fields
outside the list.

The selects in the rows of a list usually have the same options. A function of a
Blueprint that leaves the form alone in all its clauses, as `category_options/2` above
does, runs once for all the rows. One that reads the form, or that is not in a
Blueprint, runs once for each: in a long list, write it in the Blueprint and without
the form where you can.

Radios have no cache: their function runs whenever the input renders, so
keep it to a constant list or one built from config, not a query.
For a radio group whose options function reads no fields, set
`options_depends_on: []` to skip it on edits to other inputs.

### Select

```elixir
input :client_id, :select,
  label: t("Client"),
  options: &__MODULE__.client_options/2,
  update_relation: {:client, &__MODULE__.get_client/1},
  resetable: true
```

`:select` picks one value in a dialog. It reads:

* `options` and `options_depends_on`, as above;
* `resetable: true`: a button that sets the value to `nil`;
* `filter`: a search field over the options. Default `true`;
* `narrow`: a narrower dialog;
* `inline`: the options inline instead of in a dialog;
* `allow_custom: true`: also accepts a value typed by the editor;
* `update_relation: {relation, fetcher}`: for a `belongs_to` foreign key,
  the fetcher receives the chosen ID and returns `{:ok, entry}` or the entry
  (a `get_x!` query), which is put on the relation so the form and the live
  preview show it without a reload, also when another editor picks it. The
  relation must declare `module:`. It works on top-level inputs only;
* `form: {Module, :form_name}`: a **Create** button, in the dialog's header
  or at the top of an inline list. It opens `Module`'s `:form_name` form in
  a dialog and creates the entry through `Module`'s context, as the regular
  form creates one: the form's `default_params` apply, and a field it locks
  for the editor keeps the value Brando gives it. The new entry becomes the
  field's value when the options, loaded again, hold it; options from a
  function that filters them, a static list or values that are not IDs may
  not, and the field then keeps its value. The context decides who may
  create: an editor it refuses gets a notice, and the dialog stays open.

### Multi-select

```elixir
input :article_categories, :multi_select,
  label: t("Categories"),
  options: &__MODULE__.category_options/2,
  relation_key: :category_id,
  relation: :category,
  resetable: true
```

<!-- usage-rules:start topic="admin-ui" -->

`:multi_select` picks several values. It works with two kinds of field:

* an array attribute, such as `{:array, :string}`, storing the chosen values;
* a `has_many` relation to a join schema, storing one join entry per choice.
  Set `relation_key:` to the join schema's foreign key and `relation:` to its
  association to the chosen schema; a Blueprint that leaves out either does
  not compile. The join schema needs an `id` and `@allow_mark_as_deleted true`,
  and the relation `cast: true`.

To let editors reorder the chosen entries, give the join schema
`trait :sequenced` and the relation `sort_param:` and `drop_param:`.
`many_to_many`, `belongs_to`, `has_one` and embedded fields are not
supported; use a join schema.

<!-- usage-rules:end -->

It also reads `options_depends_on`, `resetable`, `filter`, `narrow` and
`wrapped_labels: true` (labels wrap instead of being cut off). `form: {Module,
:form_name}` adds a **Create** button that creates a new entry of `Module`
with that form, as for `:select`, and adds it to the selection.

### Related entries

```elixir
input :related_entries, :entries,
  label: t("Related"),
  sources: [
    {MyApp.Articles.Article, %{status: :published, order: "asc title"}},
    {Brando.Pages.Page, %{}}
  ]
```

`:entries` is the input for an `:entries` relation: a list of entries of any
Blueprint with persisted identifiers. `sources:` (required) lists the
schemas editors can pick from, each with a map of options for the list of
choices. `filter_language: true` offers only entries in the same language as
the entry being edited. The relation's `constraints: [max_length: n]` and
`min_length` limit how many can be picked.

The input also works in a subform's rows (`inputs_for`, other than a
transformer's), for an `:entries` relation of the row's schema, where a
pick changes the row. The default
preloads load the rows' entries with their identifiers; a form `query` that
preloads the rows' entries without them works too, and the input reads them
by id. The picker reads its list of choices when it opens.

The picker lists the schema's identifiers (`Brando.Content.Identifier`), not
its entries, so the options apply to the identifiers: `order:` by their
columns (`id`, `entry_id`, `schema`, `title`, `status`, `language`, `cover`, `url`,
`updated_at`), `status:`, `language:`, `exclude_language:`, `limit:` and
`offset:`. Identifiers have no associations and no filters, so `filter:`, a
`preload:`, `join:` or `include:` that is not empty, and an order by
another column (`sequence`) or through an association (`"asc cover.path"`)
fail the compile, as does `select:`, since the picker reads every field; in `inputs_for` they are
compile warnings. Without `order:`, choices are ordered by language and
title.

### Media

* `:image`, `:video` and `:file` edit an asset of that type. `editable:
  false` shows the asset without letting editors change it. `:video` also
  takes `defaults:`, a map of video fields new videos start with.
* `:gallery` edits a gallery asset. `layout: :grid` shows thumbnails in a
  grid instead of a list.

See [Images, files, and galleries](media.md) and [Videos](videos.md).

### Translated strings

`:i18n_text` and `:i18n_textarea` edit an `:i18n_string` attribute with one
tab per language. They offer the admin languages by default;
`languages: :content` offers the site's content languages. `:i18n_textarea`
takes `rows:`. See [Translated strings in one field](i18n.md#translated-strings-in-one-field).

### Links

`:link` edits a link (URL, entry or file) stored as a `Brando.Content.Var`.
Brando's menu items use it through a `has_one` relation whose foreign key,
`menu_item_id`, is a column of Brando's vars table. The vars table has no
column for a site's own schemas, so a site Blueprint stores a link as a URL
attribute or an `:entries` relation instead.

### Custom input components

A type can also be a component of your own:

```elixir
input :rating, {:live_component, MyAppAdmin.Inputs.Rating}
input :swatch, &MyAppAdmin.Inputs.swatch/1
```

A LiveComponent receives `field`, `label`, `instructions`, `placeholder`,
`opts`, `current_user`, `form_id`, `on_change` and `path`, among others. A
function component receives the field and options as given; pass them
through `prepare_input_component/1` from the BrandoAdmin.Utils module to resolve labels and
instructions like the built-in inputs.

Both kinds of custom input receive the current form in `@field.form` when
another field changes. Inside a subform this is the form for that row, and it
comes when the row changes or moves. Its `index` is the row's place in the list,
counted from 0.

In a row of a subform, the index in `@field.name`, `@field.id` and `path` is a
number the row keeps when rows are added, moved or removed. It isn't the row's
place. An input that sends the form its `path`, as one that opens a media drawer
does, sends the row's key with it:
`row_key: BrandoAdmin.Components.Form.Input.SubformHelpers.row_key(@field.form)`.

A script that puts a value in a hidden input does it with `writeInput`, and sends
the `input` event after that:

```js
import { writeInput } from '@brandocms/brandojs'

writeInput(input, '4')
input.dispatchEvent(new Event('input', { bubbles: true }))
```

The page then knows what the value replaced. An editor who was offline is asked
when a colleague has changed that meanwhile. Without `writeInput` they are asked only
while the colleague's change isn't saved, and one that is saved is replaced.

Send the event on the input the script sets, each time. In a block, a value that comes
with the event of another input is left out when its own input has had that value before
somebody changed it. For a toggle, that is soon both.

An atom type names a built-in input. An unknown atom is not caught when the
Blueprint compiles; the form fails when it renders.

## Rich text

```elixir
input :introduction, :rich_text,
  extensions: ["p", "h2", "bold", "italic", "list", "orderedList", "link"],
  styles: [
    %{element: "p", class: "lede", label: "Introduction"},
    %{element: "span", class: "small-caps", label: "Small caps"}
  ],
  label_mode: "compact"
```

`:rich_text` stores HTML. Configure its tools and named styles on the input.
Existing markup stays readable when a tool is turned off. If another form
stores plain text or markup the rich editor cannot display, saving without
editing the field keeps the original source. While your edit is on its
way to the server, the form keeps your HTML even if an incoming update
shows the same text. If a colleague saves your edit and someone then
restores earlier text, you see it even with the cursor still in the field.
This also applies to edits recovered when you reconnect.

The HTML is sanitized when it is saved, and unsafe markup (scripts, event
handlers, script addresses) is a validation error on the field: see the
[changeset pipeline](blueprints.md#the-changeset). The admin form checks the
`:rich_text` inputs of the form the editor saves from, those in its subforms'
rows included, so an input that only a named form declares as rich text is
checked when that form saves; any other save checks the default form's.
The form checks as the editor types, and text it writes itself (Translate
with AI) the same way. A value it refuses stays in that editor's form: the
other editors of the entry see the field marked as being edited, and keep the
last value it sent them until the editor corrects it. The value goes along,
with its error, when the editor's other tab takes over. After a reconnect, a
value typed while offline stays, unless another editor has changed the field
meanwhile; one typed before the connection dropped gives way to such an edit.

A template prints a top-level field as rich text when the default form draws
it as a `:rich_text` input, or when only named forms draw it, each as a
`:rich_text` input; when forms disagree, the default form decides. A field in
a subform's rows follows the same rule, read from the subforms on that
relation: when forms disagree, the default form's subform decides, and a row
field it does not draw prints as text. A row a template reaches through its
owner prints by the owner's subforms alone, also through an index, a filter,
`assign` or `{% editable_field %}`: a `has_many` or `has_one` row's field that the row schema's own
forms draw as rich text prints as text when the owner's subform draws it as
plain text. Draw it as `:rich_text` in the owner's subform to print its
markup. The same record printed as an entry of its own (in its own listing or
detail template), or reached through a relation no form of the owner has a
subform on, prints by its own schema's forms; so do the rows of a subform a
component draws (`component` with no inputs). A record reached through two
owners and combined in one list (`concat`) prints a field as rich text only
when both owners' subforms do.

Omitted `extensions`, `nil` and `["all"]` use the default tools: `p`, `h1` to
`h4`, `list`, `orderedList`, `link`, `button`, `bold`, `italic`, `sub`,
`sup`, `color`, `unsetMarks`, `jumpAnchor`, `smartText` and `align`. An
explicit `[]` means no optional formatting tools. `"list"` enables bullets
and `"orderedList"` numbering; Tab and Shift-Tab indent and outdent where
applicable. `"blockquote"` is opt-in and in no preset. `"action_button"` is
read as `"button"`.

The module reference editor offers **Basic**, **Caption** and **Article**
presets next to the individual controls. A preset adds tools to the current
selection and never removes any. The same union is available as
`Brando.Blueprint.Forms.RichText.add_preset(extensions, :article)`.

A style is identified by its element and class, not its label. Internal
extension keys never enter stored HTML. `label_mode` sets how the paragraph
menu is labelled: `"compact"` (the default, `¶` / `H2`), `"icon"` or
`"full"`. Removing `"smartText"` disables typography substitutions;
`typography: [emDash: false]` turns single ones off. `readonly: true` or
`disabled: true` prevents editing. The toolbar offers
[Write with AI](#write-with-ai) when AI is configured; `write_with_ai: false`
leaves it out.

Content links keep their target's identifier alongside the URL. When the
target's URL changes, Brando updates the link in block text, in rich-text
vars and in the `:rich_text` inputs of every form of each Blueprint with a
table, whether it stores identifiers or not: at the top of a form and in its
subform rows (`embeds_one`, `embeds_many`, `has_one` and `has_many`). It
writes only the rows that hold a link to the target, keeps the link text as
written, and re-renders the entries that hold them; a row in a table several
Blueprints share is re-rendered for each of them. Not followed: subform
rows nested inside other subform rows, a table every site shares
(`Brando.Tenant.SharedTables`), whether a form or a subform draws its rows,
unless its Blueprint stores identifiers, and
Brando's own schemas other than pages and fragments, which keep their rich
text in blocks. Block text, vars and each schema are updated separately: one
that fails is logged and keeps the old address until the target's URL
changes again, and the rest are still updated.
The link dialog also takes external and relative URLs, page anchors, button
appearance, new-tab behaviour and nofollow. Unsafe destinations are refused.
Pasting keeps supported formatting and turns the rest into text.

Alt-F10 focuses the toolbar, arrow keys move between its controls, and Escape
closes the current menu or the expanded editor. The expanded editor edits the
same document with the same undo history; its **Done** returns to the form,
and the form's save button saves the entry.

### Footnotes

```elixir
relations do
  relation :introduction_notes, :has_many, module: :blocks
end

forms do
  form do
    tab t("Content") do
      fieldset do
        input :introduction, :rich_text,
          footnotes: [blocks: :introduction_notes, module_set: "Footnotes"]
      end
    end
  end
end
```

`footnotes:` lets editors attach notes to a rich-text field. `blocks` names a
block relation that stores the notes, and `module_set` the module set notes
are written with; `enabled: false` keeps the configuration but turns the
feature off. The relation must not also have its own `blocks` editor, the
schema needs `trait :blocks`, and footnotes work only on top-level inputs, not
in subforms. See [Footnotes and block regions](footnotes.md#on-a-blueprint-rich-text-field).

## AI actions on a field

`ai_actions:` on a `:text`, `:textarea` or `:rich_text` input declares named
actions an editor can run on the field: each a prompt, the fields it reads,
and limits on the result.

```elixir
input :summary, :textarea,
  label: t("Summary"),
  ai_actions: [
    summarize: [
      label: t("Summarize the article"),
      prompt: "Summarize the article for a listing.",
      from: [:title, :blocks],
      max: 160,
      tone: "plain and factual"
    ],
    shorten: [
      label: t("Shorten"),
      prompt: "Shorten the summary, keeping its meaning.",
      from: :summary,
      max: 100
    ]
  ]
```

Each action takes:

* `prompt` (required): the instruction sent to the model.
* `from` (required): the fields it reads, one or a list: the schema's own
  values and its block fields, not associations or embeds. They are read from
  the form as the editor has it, saved or not. `:blocks` reads the block
  editor's content in every block field the form shows, and a block field's
  own name (`:body`) that field's alone, up to 2000 characters per block
  field. An action can read its own field, to shorten or rewrite it.
* `label`: the menu label, translated through the Blueprint's Gettext domain.
  Without it the humanized action name is shown.
* `max`: the longest result, in characters. The prompt asks for it and the
  suggestion shows its length against it; a longer reply is not cut.
* `tone`: how the result should read, such as `"plain and friendly"`.
* `language`: a language code to write in. By default a translatable entry is
  written in its own language, as the form has it; other entries in the
  language of the fields the action reads.
* `model`: a `"provider:model"` spec or a name from the `models:` config.

<!-- usage-rules:start topic="admin-ui" -->

An action asks for nothing until an editor runs it, and its result is a
suggestion: it appears under the field, where the editor can change it, and
reaches the field only when they accept it, as unsaved input like typing. If
the field changed after the action ran, by this editor or another, Accept
asks before replacing it. A `:text` input gets the result on one line. A
`:rich_text` input gets plain paragraphs, so the suggestion warns when the
field's formatting, links or footnotes would be replaced. An action whose
fields are all empty says so without asking the model.

One action shows as a button beside the field's label, several as a menu.
They show only on top-level inputs of an entry form and on the meta fields
in its Meta drawer, not in subforms or blocks, not on inputs that are
`readonly` or `disabled` for the editor, and only when `Brando.AI` is
configured for the action's model (which needs the optional `req_llm`
dependency, see [Content assistant](content_assistant.md#configure-a-model));
anyone else who can edit the entry can run them. The prompt, the model and its key stay on the server.

The options are checked when the Blueprint compiles: a missing prompt or
`from`, an unknown option, a `max` that is not a positive integer, a name
used twice, an input type without text or actions in `inputs_for` stop the
compilation, and a field in `from` that the schema does not have, or that is
an association or an embed, is reported with the other form errors.

Write new per-field AI as `ai_actions:`: `ai:` on an input is
[deprecated](#ai-on-an-input-deprecated). Write with AI in rich text is off
unless the input asks for it with `write_with_ai: true` or its options, and
in block text unless the module turns it on in the module editor.

<!-- usage-rules:end -->

### Meta fields

`meta_title` and `meta_description` from `trait :meta` are edited in the
form's Meta drawer, not in a tab. Each gets a **Generate** action from its
[site prompt](#site-prompts), and the actions of an input for it, usually a
`:hidden` one:

```elixir
input :meta_description, :hidden,
  ai_actions: [
    shorten: [label: t("Shorten"), prompt: "Shorten the description.", from: :meta_description, max: 155]
  ]
```

The input's own actions come first. An action named `generate` replaces the
site prompt's. In the drawer the meta title is a text field and the meta
description a textarea, whatever the input's type, and a suggestion is
written as one: the meta title gets it on one line. A meta field that is also
an input in a tab has its actions in both places, each with its own
suggestion.

## Write with AI

A `:rich_text` toolbar can offer **Write with AI**: Rewrite, Shorten or
Continue the selection, or the whole text without one, with the editor's
own instruction. Every request is a paid call to the AI service, so it is
off unless asked for. A top-level `:rich_text` input of an entry form turns
it on with `write_with_ai: true`:

```elixir
input :body, :rich_text, write_with_ai: true
```

or with instructions for its requests, the fields they read and a model:

```elixir
input :body, :rich_text,
  write_with_ai: [prompt: "Keep the magazine's plain tone.", from: [:title], model: :fast]
```

`false`, or no `write_with_ai:`, leaves it off. It shows only where
`Brando.AI` is configured for its model, and anyone who can edit the field
can use it.

* `prompt`: instructions every request starts with.
* `from`: fields whose values, as the form has them, follow the
  instructions, as an action's `from:`; it needs a `prompt`. Checked when
  the Blueprint compiles.
* `model`: a `"provider:model"` spec or a name from the `models:` config.

In block text, a module turns it on for its text blocks with **Write with
AI** under Overview in the module editor (`write_with_ai true` in a
[module definition](module_definitions.md)). It is off by default. The [`block_text` site prompt](#site-prompts) adds its instructions
to every request there and picks the model, and
`prompts: [block_text: [write_with_ai: false]]` turns it off in every module.

The result shows in the text as a suggestion the editor can change; Accept
inserts it and Discard leaves the document unchanged, and one Undo reverses
an accepted suggestion. Suggestions are left out of saved HTML, recovery
copies and the preview until accepted, and a response does not overwrite
text edited while it was being generated. The editor inserts plain text and
paragraphs.

## Site prompts

Site prompts are the site's own instructions for the AI jobs that are not a
field's action: they write the meta fields' **Generate** in the Meta drawer,
the meta descriptions and titles of the Content SEO batch, image alt text,
and the instructions every Write with AI request in block text starts with.
Each is a prompt, the fields it reads (`context:`) and the model options.

`trait :meta, ai_prompts:` holds a Blueprint's prompts for its meta fields:

```elixir
trait :meta,
  ai_prompts: [
    meta_title: [prompt: "Write an SEO title from the title", context: [:title]],
    meta_description: [prompt: "Write an SEO description", context: [:title, :blocks]]
  ]
```

The app config holds the rest, by name, and fills in what a Blueprint's
prompt leaves out, such as a `model:`. Like every AI job, site prompts need
the optional `{:req_llm, "~> 1.29"}` dependency in the site's `mix.exs`:

```elixir
config :brando, Brando.AI,
  enabled: true,
  models: [
    default: "openai:gpt-4o-mini",
    image: "openai:gpt-4o-mini"
  ],
  providers: [
    openai: [api_key: System.get_env("OPENAI_API_KEY")]
  ],
  prompts: [
    meta_description: [model: :default],
    block_text: [prompt: "Keep the site's plain, friendly tone."],
    alt: [prompt: "Describe what the photo shows for a screen reader."]
  ],
  default_opts: [temperature: 0.4]
```

* `meta_title`, `meta_description`: the Meta drawer's **Generate** and the
  Content SEO batch. The SEO review (critique) uses `meta_description`'s
  model.
* `block_text`: added before every Write with AI request in block text, in
  the modules that turn it on; `write_with_ai: false` turns Write with AI
  off in every module.
* `alt`: image alt text, by default with the `:image` model.

Each takes `prompt`, `context` (the fields it reads; `:blocks` is the
rendered block content), `model` (a `"provider:model"` spec or a name from
`models:`), `api_key`, and the request options passed to the model:
`temperature`, `max_tokens`, `top_p`, `presence_penalty`,
`frequency_penalty`, `tool_choice`, `tools`, `system_prompt`,
`provider_options`, `receive_timeout` and `thinking_timeout`.

`models:` names the models a site uses: `:default` for everything, and a name
per kind of job (alt text asks for `:image`) that falls back to `:default`.
`default_model: "..."` is read as `models: [default: "..."]`. Model and
provider settings and credentials stay on the server.

`fields:` is a deprecated name for `prompts:`, and `trait :meta, ai:` for
`trait :meta, ai_prompts:`. Brando warns at boot about `fields:`, and the
Blueprint warns when it compiles about `ai:`, each with the name to write
instead. They are removed in a later release.

## `ai:` on an input (deprecated)

`ai:` on an input takes one prompt. It works as one action named
**Generate** whose result is a suggestion like any other, and the Blueprint
warns when it compiles, with the `ai_actions:` to write instead. It is
removed in a later release.

```elixir
# Deprecated
input :summary, :textarea,
  ai: [prompt: "Summarize the article.", context: [:title, :blocks]]

# Instead
input :summary, :textarea,
  ai_actions: [
    generate: [label: t("Generate"), prompt: "Summarize the article.", from: [:title, :blocks]]
  ]
```

`context:` becomes `from:`, which `ai_actions:` requires. `model:` carries
over. `api_key:` and request options such as `temperature:` have no place in
`ai_actions:`: set keys under `providers:` and request options under
`default_opts:`. Until the input is changed, the action keeps them and sends
its prompt even when the fields it reads are empty.

`ai:` keeps its meaning elsewhere too:

* On a `:rich_text` input it turns on Write with AI with its instructions,
  context and model: it is read as `write_with_ai: [prompt:, from:, model:]`,
  or `write_with_ai: true` when it has none, and the warning prints that.
* On a `:hidden` input for a meta field it is the Meta drawer's Generate, an
  action on that input.
* A custom component (`{:live_component, module}` or a function) gets it in
  its options, without a warning.

<!-- usage-rules:start topic="admin-ui" -->

## Block editors

```elixir
relations do
  relation :blocks, :has_many, module: :blocks
end

forms do
  form do
    blocks :blocks, module_set: "Articles", template_namespace: "articles"
    # tabs
  end
end
```

`blocks` adds a block editor for a block relation. It is declared directly
under `form do`, and renders below the tabs. A block editor is its own form
next to the entry form, not part of it: inside the entry form it would be a
form nested in a form, which HTML does not allow, and each change to an entry
field would send every block over the wire again. A `blocks` inside a `tab`,
`fieldset` or `inputs_for` therefore fails to compile, and the error says
where to move it. The schema needs `trait :blocks`, and the name must be a
`has_many` relation with `module: :blocks`. Options:

* `module_set`: offer only the modules of this set. A site can set it in
  config instead, per schema and field:
  `config :brando, MyApp.Articles.Article, module_sets: [blocks: "Articles"]`.
  Without either, every module is offered.
* `template_namespace`: an empty editor offers the content templates of this
  namespace to start from. Without it, the namespace named after the schema
  is used. See `Brando.Content.StartingTemplates`.
* `starts_with`: module classes an empty editor offers first. See
  [Starting modules](blueprint_fields.md#starting-modules).
* `hidden`: as for inputs: `true`, `{field, value}` or a function of the
  form. A hidden editor stays mounted.

`label` and `palette_namespace` are accepted and not used. See the
[Block editor](block_editor.md) guide.

<!-- usage-rules:end -->

## Subforms

`inputs_for` edits a relation or embed in place: one nested form for a
`belongs_to`, `has_one` or `embeds_one`, and a list of them for a `has_many`,
`embeds_many` or `many_to_many`.

```elixir
inputs_for :links do
  label t("Links")
  instructions t("Shown below the article")
  cardinality :many
  style :inline
  default &__MODULE__.default_link/2

  input :title, :text, label: t("Title", MyApp.Articles.Link)
  input :url, :text, label: t("URL", MyApp.Articles.Link)
end
```

Write the options inside the block. `inputs_for :links, label: "Links" do`
calls a deprecated three-argument macro that prints a warning and drops the
whole subform.

* `cardinality`: `:one` (the default) or `:many`. It must match the
  relation: `:many` for `has_many`, `embeds_many`, `many_to_many` and
  `entries`; `:one` for `belongs_to`, `has_one` and `embeds_one`.
* `style`: `:regular` (the default), `:inline`, `:listing`, or
  `{:transformer, fields}`. See below.
* `default`: the entry **Add entry** creates: a map, a struct, or a
  function receiving the parent entry and `nil`. Give one for `:many`
  subforms: without it, **Add entry** adds `nil` instead of an entry and the
  form fails. Prefer a function or a
  map to a `%Struct{}` literal of another Blueprint: a literal makes this
  Blueprint compile against that one, which can close a compile-time cycle.
* `label` and `instructions`: shown above the subform, translated through
  the parent Blueprint's domain. With `cardinality :one` they are also the
  fallback label of every input in it.
* `add_entry: false`: hides the **Add entry** button while keeping editing,
  ordering and removal.
* `listing`, `layout` and `listing_context`: see the styles below.
* `component`: a custom renderer, see [Custom subform
  components](#custom-subform-components).
* `size` is accepted and ignored.

The inputs inside take the related schema's field names and are checked
against that schema. Their labels are translated in the parent's Gettext
domain; name the related schema, as in `t("Title", MyApp.Articles.Link)`, to
use its domain instead. A subform contains only `input`s: subforms do not
nest and cannot hold block editors.

For `:many` subforms, new rows are cast through the relation, so the relation
needs `cast: true` (embeds are always cast). Reordering needs the relation's
`sort_param:` and removing needs its `drop_param:`: the cast reads the new
order and the removed rows from those params. An `embeds_many` or
`has_many, cast: true` subform draws its drag handle only when the relation
has `sort_param:`, and its remove button only when it has `drop_param:`; a
relation without them gets a compile warning that names the line to add. Rows
can be added either way. A transformer subform and one drawn by a custom
`component` keep their own controls and get no warning.

```elixir
relation :links, :embeds_many,
  module: MyApp.Articles.Link,
  on_replace: :delete,
  sort_param: :sort_links_ids,
  drop_param: :drop_links_ids
```

Rows can be dragged into order when the relation has `sort_param:` and the
related schema has `trait :sequenced` or the relation is an `embeds_many`.

What a subform input cannot do: generate with `ai:`, use `update_relation:`
on a select, or carry footnotes. It can be locked with `readonly:` or
`disabled:`, `:unless_superuser` included: see [Common
options](#common-options) for what a save keeps.

<!-- usage-rules:start -->

### Rules

* Write subform options inside the `inputs_for` block; `inputs_for :links,
  label: "Links" do` drops the whole subform.
* `cardinality :many` for `has_many`, `embeds_many`, `many_to_many` and
  `entries`; `:one` (the default) for `belongs_to`, `has_one` and
  `embeds_one`.
* A `:many` subform needs a `default`, and its relation needs `cast: true`
  unless it is an embed, and `sort_param:` and `drop_param:` to reorder and
  remove rows.
* The rows of a `has_many`, `has_one` or `many_to_many` need an `id`: a form
  tells them apart by it, and one that draws the rows of a schema with
  `primary_key false` does not open. Embedded rows need none.
* A subform holds only `input`s: no nested subforms and no block editors.

<!-- usage-rules:end -->

### Regular and inline

`style :regular` shows each entry as a complete form with its own remove
button. `style :inline` with `cardinality :many` shows a table, one row per
entry and one column per input, headed by the input labels; `:hidden` inputs
get no column. Media inputs in an inline row are compact.

### Listing style

For longer collections, `style :listing` shows the entries as one list, a
row per entry with its summary, an **Edit** button and a remove button, and
the fields of the entry being edited open under its row:

```elixir
inputs_for :prices do
  cardinality :many
  style :listing
  listing &__MODULE__.price_summary/1
  default &__MODULE__.default_price/2

  input :title, :text, label: t("Title")
  input :price, :text, label: t("Price")
end

def price_summary(assigns) do
  ~H"""
  <strong>{@entry.title || "New price"}</strong>
  <small>{@entry.price || "Set a price"}</small>
  """
end
```

The `listing` function component receives `@entry`, with pending changes
applied. Keep the summary short: what tells this entry from its neighbours.
A `<strong>` is the row's name and a `<small>` the line under it; a
`<span class="badge">` beside the name marks a kind or type.
New entries open for editing, and validation errors open the entries that
have them. A collapsed entry keeps its fields in the form, so unsaved values
are still submitted. **Done** collapses the editor; save the parent form to
store the changes. `style :listing` needs `cardinality :many`, a `listing`
function, and no `component`.

### Transformers

A transformer turns uploaded or picked images and videos into entries of a
related Blueprint, one entry per file, for collections where each entry
carries media, such as a project's clients with their logos:

```elixir
inputs_for :clients do
  label t("Clients")
  cardinality :many
  style {:transformer, :logo}
  default &__MODULE__.default_client/2
  listing &__MODULE__.client_listing/1

  input :logo, :image
  input :name, :text, label: t("Name", MyApp.Projects.Client)
end

def default_client(_project, _image), do: %{}

def client_listing(assigns) do
  ~H"""
  <div>{@entry.name}</div>
  """
end
```

`style {:transformer, field}` names an image or video asset of the related
Blueprint; `{:transformer, [:image, :video]}` takes one image and one video
field for mixed media. The relation must be a `has_many` or `embeds_many` to
another Blueprint, and the subform needs `cardinality :many`.

Files can be dropped anywhere on the transformer or picked with its buttons.
A batch is ordered by filename and every file gets a placeholder entry at
once, so entries appear in a predictable order. `default` builds each new
entry: a map, a struct, or a function receiving the parent entry and the
uploaded asset (`nil` when adding an empty entry). Without it, each entry
starts as an empty struct of the related schema.

A single file dropped on an entry replaces its image or video. The entry keeps
the one it has until the file has arrived, and is saved with that. If someone
picks another one for the entry in the meantime, or removes the one it has,
that stands and the file stays in the library.

* `listing`: a summary component. It receives `@entry` (the related struct
  with its assets), `@dom_id` and `@target`. A button can change a field in
  place with `BrandoAdmin.Components.Form.Transformer.set_field(@target,
  @dom_id, :size, :large)`. Without `listing`, every entry shows its fields
  directly.
* `layout`: `:list` (the default), rows; or `:grid`, cards with the media on
  top. `:grid` needs `listing`; without it entries show as a list.
* `listing_context: true`: the listing also gets `@index` (from 0) and
  `@entries`, and every entry re-renders when one changes. Leave it off
  unless the summary depends on its neighbours.
* `add_entry: false`: removes **Add entry**, for schemas where an entry
  without media is never valid.

Expanding an entry offers a picker for each of its asset fields, so media can
be swapped or removed without uploading again.

Entry inputs also support translated text and textareas, and array values
such as `:string_list` and array-backed `:multi_select`. Saving waits for the
last choice in a multi-select. You can close a card as soon as you finish
typing in a `:code` field, even with a long validation delay.

### Custom subform components

```elixir
inputs_for :vars do
  label t("Variables")
  component :vars
end
```

`component` replaces the built-in subform with a LiveComponent. Brando's own
are available as tokens: `:vars`, `:page_vars`, `:gallery_objects`,
`:identity_type_config`, `:image_focal` and `:form_fields`. Tokens keep the
Blueprint from compiling against the admin component tree. Any other value
must be a module. The component receives `field`, `subform`, `label`,
`instructions`, `placeholder`, `current_user`, `form_cid`, `form_id` and
`read_generation`. The cardinality check is skipped for subforms with a
component.

An input you post belongs to the row the page drew at its index, also when the
rows have moved since. The hidden inputs `<.inputs_for>` adds tell which row
that is, so if you pass `skip_hidden`, render them inside the row. A row you
post without them, among rows that have them, is a new row in that place. Move
and remove rows with the relation's sort and drop params. If rows can be
dragged, give each an `id` (`"#{row.id}-entry"`), so that the row being dragged
stays itself when a colleague's change arrives.

Say which row it is on the element around each row's inputs, its input for the
sort param included:

```heex
<.inputs_for :let={row} field={@field}>
  <div id={"#{row.id}-entry"} {SubformHelpers.row_attrs(row, @field)}>
    …
  </div>
</.inputs_for>
```

`SubformHelpers` is `BrandoAdmin.Components.Form.Input.SubformHelpers`. By then
the row can have another place in the list, so text that was typed while the
connection was down goes back into a row that says so and into no other: without
it the editor is offered the text as a recovery copy.

An input can have a name that is no field of the row's schema, if the row's own
`changeset` makes fields of it. The form keeps those fields, not the input.

An event changes the input it names. One that your component or its script
writes, such as the hidden one of a picker, needs an `input` event of its own:
`input.dispatchEvent(new Event("input", { bubbles: true }))`. The page keeps
what such an event carried until it is stored, also while the connection is
down. A script that
moves a row sends it on the row's input for the sort param. Take the form's
value whenever it changes. An input that keeps an older one is read when the
form is saved, and puts it back over a colleague's.

A component that hands the form a changeset builds it on the one it was given,
`@field.form.source`. That one says which rows the component had. From a
changeset built on a copy of the entry, the form takes the rows it adds and the
values it changes, and removes and moves nothing.

`read_generation` changes when what the editor may read can have changed: a
change of permissions, or the form reading its entry again. A component that
renders `:entries` inputs in its rows reads it inside the rows (passing it to
each row's inputs is enough), so they render again and check which selected
entries the editor may see.

## How traits change the form

* `trait :meta`: a **Meta** button and drawer with `meta_title`,
  `meta_description` and `meta_image`.
* `trait :revisioned`: a **History** button with the revisions drawer.
* `trait :scheduled_publishing`: a drawer to set `publish_at`.
* `trait :translatable`: on saved entries with alternates, a languages drawer
  linking the translations. In synchronized mode, a translation panel and
  locked source-controlled fields. When creating an entry in a
  multi-language site with no `:language` input, a notice names the language
  it is created in.
* `trait :blocks`: required for `blocks` editors and footnotes.
* `trait :sequenced` on a related schema: drag handles in its subform.
* `trait :creator`: saves from the form record the editor and edit time.

`trait :status` adds no input; declare `input :status, :status`. A
[live preview](live_preview.md) configured for the schema adds preview and
share buttons.

## Compile-time checks

Form declarations are checked after the Blueprint and the schemas it refers
to have compiled. A mistake is reported as a **compile warning**, naming the
form and field, and the module still compiles. Build with `mix compile
--warnings-as-errors` so these stop the build. The checks:

* a static `query`'s `:matches` is a map;
* top-level inputs and subforms name schema fields, and each appears once;
* `hidden:` and `show_if:` tuples, and `source:` options, name schema
  fields;
* `inputs_for` names a relation whose module is a loaded Ecto schema, its
  `cardinality` matches the relation, and its inputs name fields of the
  related schema;
* `style :listing` has `cardinality :many`, a `listing` and no `component`;
* transformers target a `has_many` or `embeds_many` relation to a Blueprint,
  and name existing image and video assets, at most one of each;
* `blocks` names a `has_many` relation with `module: :blocks`, on a schema
  with `trait :blocks`.

Input types, most input options, and whether an input type suits its field are
not checked. These raise when the Blueprint compiles, as errors rather than
warnings: footnote configuration errors, a `blocks` anywhere but directly
under `form do`, and `from:` or `for:` on a slug input.
