defmodule ArchetoWeb.CspTest do
  use ArchetoWeb.ConnCase, async: false

  test "CSP header drops fonts.googleapis.com and fonts.gstatic.com regardless of boundary_mode",
       %{
         conn: conn
       } do
    for boundary <- [false, true] do
      prev = Application.get_env(:archeto, :boundary_mode)
      Application.put_env(:archeto, :boundary_mode, boundary)

      try do
        conn = get(conn, "/login")
        assert [csp] = get_resp_header(conn, "content-security-policy")
        refute csp =~ "fonts.googleapis.com"
        refute csp =~ "fonts.gstatic.com"
        assert csp =~ "font-src 'self' data:"
        assert csp =~ "style-src 'self' 'unsafe-inline'"
      after
        if prev == nil,
          do: Application.delete_env(:archeto, :boundary_mode),
          else: Application.put_env(:archeto, :boundary_mode, prev)
      end
    end
  end

  test "bundled Inter and JetBrains Mono woff2 fonts are served locally", %{conn: conn} do
    for path <- [
          "/fonts/inter-latin-wght-normal.woff2",
          "/fonts/jetbrains-mono-latin-wght-normal.woff2"
        ] do
      resp = get(conn, path)
      assert resp.status == 200
      assert byte_size(resp.resp_body) > 1000
    end
  end
end
