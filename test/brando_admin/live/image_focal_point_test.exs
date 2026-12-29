defmodule BrandoAdmin.ImageFocalPointTest do
  # An image's focal point on its own form: one row without an id, whose
  # hidden inputs a click on the image writes.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]

  alias Brando.Images.Focal
  alias Brando.Images.Image

  setup c do
    attrs = [path: "images/focal/a.jpg", status: :processed, credits: %{"en" => "MyApp"}, focal: c[:focal]]
    image = Factory.insert(:image, attrs)
    %{image: image, a: open(image), b: open(image)}
  end

  defp open(image) do
    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    conn = log_in_user(Phoenix.ConnTest.build_conn(), user)
    {view, _} = live_form(conn, "/admin/assets/images/update/#{image.id}", "image_form")
    view
  end

  defp params(view), do: view |> render() |> form_params("#image_form_form")
  defp target(view), do: with_target(view, cid_of(view, "#image_form-el"))
  defp shown(view), do: view |> params() |> get_in(["image", "focal"]) |> then(&{&1["x"], &1["y"]})

  # A click writes both inputs, and sends a change that names each
  # (`assets/src/hooks/FocalPoint`)
  defp click(view, x, y) do
    view |> with_target(cid_of(view, ".focus-point")) |> render_hook("update_focal_point", %{x: x, y: y})
    params = view |> params() |> put_in(["image", "focal"], %{"x" => "#{x}", "y" => "#{y}"}) |> with_operation(view)
    for name <- ["x", "y"], do: validate(view, params, ["image", "focal", name])
  end

  defp credit(view, value) do
    path = ["image", "credits", "en"]
    view |> params() |> put_in(path, value) |> with_operation(view) |> then(&validate(view, &1, path))
  end

  defp validate(view, params, path),
    do: view |> target() |> render_hook("validate", Map.put(params, "_target", path))

  defp save(view) do
    view |> target() |> render_hook("save_redirect_target", %{})
    view |> element("#image_form_form") |> render_submit(view |> params() |> with_operation(view))
    settle(view)
  end

  defp stored(image) do
    %{focal: focal, credits: credits} = Repo.get!(Image, image.id)
    {focal && {focal.x, focal.y}, credits["en"]}
  end

  for {name, focal} <- [stored: %Focal{x: 50, y: 50}, none: nil] do
    describe "with a focal point stored: #{name}," do
      @describetag focal: focal

      test "a colleague's point stays through a save of something else", c do
        click(c.b, 10, 20)
        for view <- [c.a, c.b], do: await(fn -> shown(view) == {"10", "20"} end)
        save(c.b)
        assert stored(c.image) == {{10, 20}, "MyApp"}
        credit(c.a, "By A")
        save(c.a)
        assert stored(c.image) == {{10, 20}, "By A"}
        for view <- [c.a, c.b, open(c.image)], do: assert(shown(view) == {"10", "20"})
      end

      test "a point clicked before and after a colleague's save is the last one", c do
        click(c.a, 10, 20)
        await(fn -> shown(c.b) == {"10", "20"} end)
        credit(c.b, "By B")
        save(c.b)
        assert stored(c.image) == {{10, 20}, "By B"}
        click(c.b, 30, 40)
        await(fn -> shown(c.a) == {"30", "40"} end)
        click(c.a, 60, 70)
        await(fn -> shown(c.b) == {"60", "70"} end)
        save(c.b)
        save(c.a)
        assert stored(c.image) == {{60, 70}, "By B"}
      end
    end
  end

  @tag focal: %Focal{x: 10, y: 20, mode: :position}
  test "a save of something else leaves the point as it is, and a click sets its mode", c do
    credit(c.a, "By A")
    save(c.a)
    assert %{focal: %{x: 10, y: 20, mode: :position}} = Repo.get!(Image, c.image.id)
    click(c.a, 30, 20)
    save(c.a)
    assert %{focal: %{x: 30, y: 20, mode: :center}} = Repo.get!(Image, c.image.id)
  end
end
