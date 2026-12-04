import gleam/http
import gleam/http/request
import gleam/option.{Some}
import mist/internal/http2/stream

// HPACK decodes pseudo-header names with their leading colon.
pub fn it_reads_the_pseudo_headers_of_a_request_test() {
  let assert Ok(req) =
    stream.make_request(
      [
        #(":method", "POST"),
        #(":scheme", "https"),
        #(":authority", "example.com"),
        #(":path", "/items?page=2"),
        #("content-type", "text/plain"),
      ],
      request.new(),
    )
  assert req.method == http.Post
  assert req.scheme == http.Https
  assert req.path == "/items"
  assert req.query == Some("page=2")
  assert req.headers == [#("content-type", "text/plain")]
}
