defmodule Brando.Type.OpeningHoursTest do
  use ExUnit.Case, async: true

  alias Brando.Type.OpeningHours

  test "keeps the days with a time or that are closed" do
    posted = %{
      "monday" => %{"opens" => "10:00", "closes" => "16:00", "closed" => "false"},
      "tuesday" => %{"opens" => "", "closes" => "", "closed" => "false"},
      "wednesday" => %{"opens" => "12:00", "closes" => "", "closed" => "false"},
      "sunday" => %{"opens" => "", "closes" => "", "closed" => "true"}
    }

    assert OpeningHours.cast(posted) ==
             {:ok,
              %{
                "monday" => %{"opens" => "10:00", "closes" => "16:00", "closed" => "false"},
                "wednesday" => %{"opens" => "12:00", "closed" => "false"},
                "sunday" => %{"closed" => "true"}
              }}
  end

  test "reads hours written in code as a form writes them" do
    stored = %{"monday" => %{"opens" => "10:00", "closes" => "16:00", "closed" => "false"}}

    assert OpeningHours.load(%{"monday" => %{"opens" => "10:00", "closes" => "16:00", "closed" => false}}) ==
             {:ok, stored}

    assert OpeningHours.dump(%{monday: %{opens: "10:00", closes: "16:00"}}) == {:ok, stored}
  end

  test "nothing entered is no days, and anything but a map is refused" do
    assert OpeningHours.cast(nil) == {:ok, %{}}
    assert OpeningHours.cast("09:00") == :error
  end
end
