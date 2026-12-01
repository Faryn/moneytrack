defmodule MoneyTrackWeb.RequestLimitsTest do
  use MoneyTrackWeb.ConnCase, async: true

  # Multipart framing must consume the endpoint's byte budget even when parts
  # contribute no named fields (GHSA-qj4r-jh2r-rw3f).
  for {name, headers} <- [{"empty parts", ""}, {"empty header names", ":\r\n"}] do
    test "rejects oversized multipart #{name} before login", %{conn: conn} do
      boundary = "spendie-limit"
      part = "--#{boundary}\r\n" <> unquote(headers) <> "\r\n\r\n"
      body = String.duplicate(part, div(1_000_000, byte_size(part)) + 1) <> "--#{boundary}--\r\n"

      conn = put_req_header(conn, "content-type", "multipart/form-data; boundary=#{boundary}")

      assert_error_sent 413, fn -> post(conn, "/api/v1/sessions", body) end
    end
  end
end
