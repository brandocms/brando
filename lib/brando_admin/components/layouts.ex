defmodule BrandoAdmin.Layouts do
  @moduledoc false
  use BrandoAdmin, :html
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Form.Input.RichTextLabels

  embed_templates "layouts/*"
end
