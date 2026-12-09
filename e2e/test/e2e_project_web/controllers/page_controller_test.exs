defmodule E2eProjectWeb.PageControllerTest do
  # Synchronous, though reading it found nothing it shares with the node: not yet tried as async
  use E2eProjectWeb.ConnCase

  test "GET /", %{conn: conn} do
    conn = get(conn, ~p"/")
    assert html_response(conn, 200) =~ "Peace of mind from prototype to production"
  end
end
