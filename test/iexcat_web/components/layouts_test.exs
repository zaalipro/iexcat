defmodule IexcatWeb.LayoutsTest do
  use IexcatWeb.ConnCase, async: true

  test "the root layout links the favicons, and each one is served", %{conn: conn} do
    head = conn |> get(~p"/login") |> html_response(200) |> LazyHTML.from_document()
    hrefs = fn selector -> head |> LazyHTML.query(selector) |> LazyHTML.attribute("href") end

    # The .ico comes first and declares a size, so Chrome still picks the SVG.
    assert [ico, svg] = hrefs.(~s(link[rel="icon"]))
    assert hrefs.(~s(link[rel="icon"][sizes="32x32"])) == [ico]
    assert hrefs.(~s(link[rel="icon"][type="image/svg+xml"])) == [svg]
    assert [touch] = hrefs.(~s(link[rel="apple-touch-icon"]))

    for {href, format} <- [{ico, :ico}, {svg, :svg}, {touch, :png}] do
      icon = get(build_conn(), href)
      assert icon.status == 200
      assert response_content_type(icon, format)
    end
  end
end
