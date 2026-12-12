import exception
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/http/request
import gleam/option.{None, Some}
import gleam/string
import glisten/socket.{type ListenSocket, type Socket}
import glisten/tcp
import glisten/transport
import gramps/websocket.{Complete, Continuation, Data, Incomplete, TextFrame}
import mist
import mist/internal/http as internal_http
import mist/internal/next
import mist/internal/websocket as internal_websocket

const socket_timeout_ms = 2000

const normal_close_frame = <<0x88, 0x02, 0x03, 0xE8>>

const unexpected_condition_close_frame = <<0x88, 0x02, 0x03, 0xF3>>

pub fn it_should_combine_continuation_frames_test() {
  let one = <<"Hello":utf8>>
  let two = <<", ":utf8>>
  let three = <<"world!":utf8>>
  let messages = [
    Incomplete(Data(TextFrame(one))),
    Incomplete(Continuation(bit_array.byte_size(two), two)),
    Complete(Continuation(bit_array.byte_size(three), three)),
  ]

  let combined = <<"Hello, world!":utf8>>

  assert websocket.aggregate_frames(messages, None, [])
    == Ok([Data(TextFrame(combined))])
}

pub fn it_returns_400_for_malformed_upgrade_request_test() {
  use port <- with_mist_server(fn(req) {
    mist.websocket(
      request: req,
      on_init: fn(_) { #(Nil, None) },
      on_close: fn(_) { Nil },
      handler: fn(state, _msg, _conn) { mist.continue(state) },
    )
  })

  let socket = connect_loopback(port)
  use <- exception.defer(fn() { close_client_socket(socket) })

  let raw_request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
  send_raw(socket, bit_array.from_string(raw_request))
  let assert Ok(headers) = bit_array.to_string(read_headers(socket, <<>>))

  assert string.starts_with(headers, "HTTP/1.1 400 ")
  assert string.contains(headers, "content-length: 0\r\n")
}

pub fn it_sends_1011_close_frame_and_eof_when_on_init_panics_test() {
  use port <- with_mist_server(fn(req) {
    mist.websocket(
      request: req,
      on_init: fn(_) { panic as "boom in websocket on_init" },
      on_close: fn(_) { Nil },
      handler: fn(state, _msg, _conn) { mist.continue(state) },
    )
  })

  let #(headers, body) =
    send_raw_request_until_eof(
      port,
      websocket_upgrade_request(Some("permessage-deflate")),
    )

  assert string.starts_with(headers, "HTTP/1.1 101 ")
  assert body == unexpected_condition_close_frame
}

pub fn it_sends_1011_close_frame_and_eof_when_on_init_times_out_test() {
  use port <- with_mist_server(fn(req) {
    mist.websocket(
      request: req,
      on_init: fn(_) {
        process.sleep(1000)
        #(Nil, None)
      },
      on_close: fn(_) { Nil },
      handler: fn(state, _msg, _conn) { mist.continue(state) },
    )
  })

  let #(headers, body) =
    send_raw_request_until_eof(port, websocket_upgrade_request(None))

  assert string.starts_with(headers, "HTTP/1.1 101 ")
  assert body == unexpected_condition_close_frame
}

pub fn it_handles_early_stop_from_on_init_message_without_handoff_crash_test() {
  let dead_pid = spawn_exited_process()
  let closed = process.new_subject()

  use port <- with_mist_server(fn(req) {
    mist.websocket(
      request: req,
      on_init: fn(_) {
        let monitor = process.monitor(dead_pid)
        let selector =
          process.new_selector()
          |> process.select_specific_monitor(monitor, fn(_) { Nil })
        #(Nil, Some(selector))
      },
      on_close: fn(_) { process.send(closed, Nil) },
      handler: fn(state, msg, _conn) {
        case msg {
          mist.Custom(Nil) -> mist.stop()
          _ -> mist.continue(state)
        }
      },
    )
  })

  repeat(20, fn() {
    let #(headers, body) =
      send_raw_request_until_eof(port, websocket_upgrade_request(None))

    assert string.starts_with(headers, "HTTP/1.1 101 ")
    assert body == normal_close_frame
    assert process.receive(closed, 1000) == Ok(Nil)
  })
}

pub fn it_delivers_on_init_messages_in_order_and_handles_frames_test() {
  let closed = process.new_subject()

  use port <- with_mist_server(fn(req) {
    mist.websocket(
      request: req,
      on_init: fn(_) {
        let subj = process.new_subject()
        process.send(subj, "first")
        process.send(subj, "second")
        let selector = process.new_selector() |> process.select(subj)
        #(Nil, Some(selector))
      },
      on_close: fn(_) { process.send(closed, Nil) },
      handler: fn(state, msg, conn) {
        case msg {
          mist.Custom(text) -> {
            let assert Ok(Nil) = mist.send_text_frame(conn, text)
            mist.continue(state)
          }
          mist.Text(text) -> {
            let assert Ok(Nil) = mist.send_text_frame(conn, "echo:" <> text)
            mist.stop()
          }
          _ -> mist.continue(state)
        }
      },
    )
  })

  let socket = connect_loopback(port)
  use <- exception.defer(fn() { close_client_socket(socket) })

  send_raw(socket, bit_array.from_string(websocket_upgrade_request(None)))
  let assert Ok(headers) = bit_array.to_string(read_headers(socket, <<>>))
  assert string.starts_with(headers, "HTTP/1.1 101 ")

  // Send a masked Text frame with payload "hi" (mask key 0,0,0,0 leaves bytes unchanged).
  send_raw(socket, <<0x81, 0x82, 0, 0, 0, 0, "hi":utf8>>)
  let body = read_until_eof(socket, <<>>)

  let expected =
    bytes_tree.new()
    |> bytes_tree.append_tree(websocket.encode_text_frame("first", None, None))
    |> bytes_tree.append_tree(websocket.encode_text_frame("second", None, None))
    |> bytes_tree.append_tree(websocket.encode_text_frame("echo:hi", None, None))
    |> bytes_tree.append(normal_close_frame)
    |> bytes_tree.to_bit_array

  assert body == expected
  assert process.receive(closed, 1000) == Ok(Nil)
}

pub fn it_closes_cleanly_when_socket_handoff_fails_for_dead_process_test() {
  // Case 1: handoff subject was sent, then the WebSocket process exited before controlling_process.
  {
    use server_socket, client_socket <- with_loopback_socket_pair
    let dead_pid = spawn_exited_process()
    let handoff_reply = process.new_subject()
    let dummy_handoff = process.new_subject()
    process.send(handoff_reply, dummy_handoff)

    assert internal_websocket.handoff_socket(
        server_socket,
        transport.Tcp,
        dead_pid,
        handoff_reply,
      )
      == Error(Nil)
    assert read_until_eof(client_socket, <<>>) == <<>>
  }

  // Case 2: WebSocket process exited without sending a handoff subject.
  {
    use server_socket, client_socket <- with_loopback_socket_pair
    let dead_pid = spawn_exited_process()
    let handoff_reply = process.new_subject()

    assert internal_websocket.handoff_socket(
        server_socket,
        transport.Tcp,
        dead_pid,
        handoff_reply,
      )
      == Error(Nil)
    assert read_until_eof(client_socket, <<>>) == <<>>
  }
}

pub fn it_aborts_live_websocket_actor_without_running_init_when_controlling_process_fails_test() {
  use server_socket, _client_socket <- with_loopback_socket_pair
  let init_called = process.new_subject()
  let closed = process.new_subject()
  let handoff_reply = process.new_subject()

  let assert Ok(started) =
    internal_websocket.initialize_connection(
      fn(_) {
        process.send(init_called, Nil)
        #(Nil, None)
      },
      fn(_) { process.send(closed, Nil) },
      fn(state, _msg, _conn) { next.Continue(state, None) },
      server_socket,
      transport.Tcp,
      [],
      process.self(),
      handoff_reply,
    )
  let ws_monitor = process.monitor(started.data)

  // Closing the server socket causes controlling_process to fail with Error(Closed)
  // while the WebSocket actor is still alive and waiting in PendingHandoff.
  let assert Ok(Nil) = tcp.close(server_socket)

  assert internal_websocket.handoff_socket(
      server_socket,
      transport.Tcp,
      started.data,
      handoff_reply,
    )
    == Error(Nil)
  assert await_monitor_down(ws_monitor) == process.Normal
  assert process.receive(init_called, 50) == Error(Nil)
  assert process.receive(closed, 50) == Error(Nil)
}

pub fn it_runs_on_close_and_exits_normally_when_set_active_fails_after_handoff_test() {
  use server_socket, _client_socket <- with_loopback_socket_pair
  let closed = process.new_subject()
  let handoff_reply = process.new_subject()
  let init_reply = process.new_subject()

  let assert Ok(started) =
    internal_websocket.initialize_connection(
      fn(_) { #(Nil, None) },
      fn(_) { process.send(closed, Nil) },
      fn(state, _msg, _conn) { next.Continue(state, None) },
      server_socket,
      transport.Tcp,
      [],
      process.self(),
      handoff_reply,
    )
  let ws_monitor = process.monitor(started.data)
  let assert Ok(handoff_subject) = process.receive(handoff_reply, 1000)
  let assert Ok(Nil) =
    transport.controlling_process(transport.Tcp, server_socket, started.data)

  // Close the socket after transferring ownership so set_active returns Error(Closed).
  let assert Ok(Nil) = tcp.close(server_socket)
  process.send(handoff_subject, internal_websocket.HandoffReady(init_reply))

  assert process.receive(init_reply, 1000) == Ok(Error(Nil))
  assert process.receive(closed, 1000) == Ok(Nil)
  assert await_monitor_down(ws_monitor) == process.Normal
}

pub fn it_exits_normally_without_running_init_when_http_caller_exits_before_handoff_test() {
  use server_socket, _client_socket <- with_loopback_socket_pair
  let init_called = process.new_subject()
  let closed = process.new_subject()
  let handoff_reply = process.new_subject()
  let caller_control = process.new_subject()

  let caller =
    process.spawn_unlinked(fn() {
      let release = process.new_subject()
      process.send(caller_control, release)
      let _ = process.receive(release, 1000)
      Nil
    })
  let assert Ok(release_caller) = process.receive(caller_control, 1000)

  let assert Ok(started) =
    internal_websocket.initialize_connection(
      fn(_) {
        process.send(init_called, Nil)
        #(Nil, None)
      },
      fn(_) { process.send(closed, Nil) },
      fn(state, _msg, _conn) { next.Continue(state, None) },
      server_socket,
      transport.Tcp,
      [],
      caller,
      handoff_reply,
    )
  let ws_monitor = process.monitor(started.data)
  let assert Ok(_handoff_subject) = process.receive(handoff_reply, 1000)

  process.send(release_caller, Nil)

  assert await_monitor_down(ws_monitor) == process.Normal
  assert process.receive(init_called, 50) == Error(Nil)
  assert process.receive(closed, 50) == Error(Nil)
}

pub fn it_times_out_blocked_on_init_even_when_http_caller_exits_test() {
  use server_socket, client_socket <- with_loopback_socket_pair
  let init_started = process.new_subject()
  let caller_ready = process.new_subject()

  let caller =
    process.spawn_unlinked(fn() {
      let handoff_reply = process.new_subject()
      let start_handoff = process.new_subject()
      process.send(caller_ready, #(handoff_reply, start_handoff))
      let assert Ok(ws_pid) = process.receive(start_handoff, 1000)
      let _ =
        internal_websocket.handoff_socket(
          server_socket,
          transport.Tcp,
          ws_pid,
          handoff_reply,
        )
      Nil
    })
  let caller_monitor = process.monitor(caller)
  let assert Ok(#(handoff_reply, start_handoff)) =
    process.receive(caller_ready, 1000)
  let assert Ok(Nil) =
    transport.controlling_process(transport.Tcp, server_socket, caller)

  let assert Ok(started) =
    internal_websocket.initialize_connection(
      fn(_) {
        process.send(init_started, Nil)
        process.sleep(5000)
        #(Nil, None)
      },
      fn(_) { Nil },
      fn(state, _msg, _conn) { next.Continue(state, None) },
      server_socket,
      transport.Tcp,
      [],
      caller,
      handoff_reply,
    )
  process.unlink(started.data)
  let ws_monitor = process.monitor(started.data)
  process.send(start_handoff, started.data)

  assert process.receive(init_started, 1000) == Ok(Nil)

  // Kill the HTTP caller while on_init is blocked inside the WebSocket actor.
  process.kill(caller)
  assert await_monitor_down(caller_monitor) == process.Killed
  assert process.is_alive(started.data)

  assert read_until_eof(client_socket, <<>>) == unexpected_condition_close_frame
  assert await_monitor_down(ws_monitor) == process.Killed
}

pub fn it_sends_1011_close_frame_and_eof_when_factory_start_exits_test() {
  let stopped_factory = process.new_name("stopped_mist_factory")

  use port <- with_mist_server(fn(req) {
    let broken_req =
      request.set_body(
        req,
        internal_http.Connection(..req.body, factory_name: stopped_factory),
      )
    mist.websocket(
      request: broken_req,
      on_init: fn(_) { #(Nil, None) },
      on_close: fn(_) { Nil },
      handler: fn(state, _msg, _conn) { mist.continue(state) },
    )
  })

  let #(headers, body) =
    send_raw_request_until_eof(port, websocket_upgrade_request(None))

  assert string.starts_with(headers, "HTTP/1.1 101 ")
  assert body == unexpected_condition_close_frame
}

pub fn it_handles_tls_websocket_handoff_on_init_messages_and_frames_test() {
  let closed = process.new_subject()

  use port <- with_tls_mist_server(fn(req) {
    mist.websocket(
      request: req,
      on_init: fn(_) {
        let subj = process.new_subject()
        process.send(subj, "first")
        process.send(subj, "second")
        let selector = process.new_selector() |> process.select(subj)
        #(Nil, Some(selector))
      },
      on_close: fn(_) { process.send(closed, Nil) },
      handler: fn(state, msg, conn) {
        case msg {
          mist.Custom(text) -> {
            let assert Ok(Nil) = mist.send_text_frame(conn, text)
            mist.continue(state)
          }
          mist.Text(text) -> {
            let assert Ok(Nil) = mist.send_text_frame(conn, "echo:" <> text)
            mist.stop()
          }
          _ -> mist.continue(state)
        }
      },
    )
  })

  let socket = connect_tls_loopback(port)
  use <- exception.defer(fn() { close_client_socket(socket) })

  send_raw(socket, bit_array.from_string(websocket_upgrade_request(None)))
  let assert Ok(headers) = bit_array.to_string(read_headers(socket, <<>>))
  assert string.starts_with(headers, "HTTP/1.1 101 ")

  // Send a masked Text frame with payload "hi" immediately after 101.
  send_raw(socket, <<0x81, 0x82, 0, 0, 0, 0, "hi":utf8>>)
  let body = read_until_eof(socket, <<>>)

  let expected =
    bytes_tree.new()
    |> bytes_tree.append_tree(websocket.encode_text_frame("first", None, None))
    |> bytes_tree.append_tree(websocket.encode_text_frame("second", None, None))
    |> bytes_tree.append_tree(websocket.encode_text_frame("echo:hi", None, None))
    |> bytes_tree.append(normal_close_frame)
    |> bytes_tree.to_bit_array

  assert body == expected
  assert process.receive(closed, 1000) == Ok(Nil)
}

pub fn it_handles_tls_websocket_post_101_failures_and_early_stop_test() {
  let dead_pid = spawn_exited_process()
  let stopped_factory = process.new_name("stopped_tls_mist_factory")
  let closed = process.new_subject()

  use port <- with_tls_mist_server(fn(req) {
    case req.path {
      "/panic" ->
        mist.websocket(
          request: req,
          on_init: fn(_) { panic as "boom in tls websocket on_init" },
          on_close: fn(_) { Nil },
          handler: fn(state, _msg, _conn) { mist.continue(state) },
        )
      "/factory-down" -> {
        let broken_req =
          request.set_body(
            req,
            internal_http.Connection(..req.body, factory_name: stopped_factory),
          )
        mist.websocket(
          request: broken_req,
          on_init: fn(_) { #(Nil, None) },
          on_close: fn(_) { Nil },
          handler: fn(state, _msg, _conn) { mist.continue(state) },
        )
      }
      _ ->
        mist.websocket(
          request: req,
          on_init: fn(_) {
            let monitor = process.monitor(dead_pid)
            let selector =
              process.new_selector()
              |> process.select_specific_monitor(monitor, fn(_) { Nil })
            #(Nil, Some(selector))
          },
          on_close: fn(_) { process.send(closed, Nil) },
          handler: fn(state, msg, _conn) {
            case msg {
              mist.Custom(Nil) -> mist.stop()
              _ -> mist.continue(state)
            }
          },
        )
    }
  })

  let #(panic_headers, panic_body) =
    send_tls_request_until_eof(
      port,
      websocket_upgrade_request_for_path("/panic", Some("permessage-deflate")),
    )
  assert string.starts_with(panic_headers, "HTTP/1.1 101 ")
  assert panic_body == unexpected_condition_close_frame

  let #(factory_headers, factory_body) =
    send_tls_request_until_eof(
      port,
      websocket_upgrade_request_for_path("/factory-down", None),
    )
  assert string.starts_with(factory_headers, "HTTP/1.1 101 ")
  assert factory_body == unexpected_condition_close_frame

  repeat(10, fn() {
    let #(headers, body) =
      send_tls_request_until_eof(
        port,
        websocket_upgrade_request_for_path("/early-stop", None),
      )
    assert string.starts_with(headers, "HTTP/1.1 101 ")
    assert body == normal_close_frame
    assert process.receive(closed, 1000) == Ok(Nil)
  })
}

fn with_mist_server(handler, run: fn(Int) -> a) -> a {
  let ready = process.new_subject()
  let assert Ok(server) =
    handler
    |> mist.new
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ready, port) })
    |> mist.start
  use <- exception.defer(fn() { stop_process(server.pid) })

  let assert Ok(port) = process.receive(ready, 1000)
  run(port)
}

fn with_tls_mist_server(handler, run: fn(Int) -> a) -> a {
  let #(certfile, keyfile, dir) = create_tls_files()
  use <- exception.defer(fn() { cleanup_tls_files(dir) })

  let ready = process.new_subject()
  let assert Ok(server) =
    handler
    |> mist.new
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.with_tls(certfile:, keyfile:)
    |> mist.after_start(fn(port, _, _) { process.send(ready, port) })
    |> mist.start
  use <- exception.defer(fn() { stop_process(server.pid) })

  let assert Ok(port) = process.receive(ready, 1000)
  run(port)
}

fn with_loopback_socket_pair(run: fn(Socket, ClientSocket) -> a) -> a {
  let assert Ok(listener) = tcp.listen(0, [])
  use <- exception.defer(fn() {
    let _ = tcp.close(listener)
    Nil
  })
  let assert Ok(port) = listener_port(listener)

  let parent = process.self()
  let accepted = process.new_subject()
  let _acceptor =
    process.spawn_unlinked(fn() {
      let assert Ok(server_socket) = tcp.accept(listener)
      let assert Ok(Nil) =
        transport.controlling_process(transport.Tcp, server_socket, parent)
      process.send(accepted, server_socket)
    })

  let client_socket = connect_loopback(port)
  use <- exception.defer(fn() { close_client_socket(client_socket) })

  let assert Ok(server_socket) = process.receive(accepted, 1000)
  use <- exception.defer(fn() {
    let _ = tcp.close(server_socket)
    Nil
  })

  run(server_socket, client_socket)
}

fn repeat(times: Int, run: fn() -> Nil) -> Nil {
  case times {
    0 -> Nil
    n -> {
      run()
      repeat(n - 1, run)
    }
  }
}

fn spawn_exited_process() -> Pid {
  let pid = process.spawn_unlinked(fn() { Nil })
  let monitor = process.monitor(pid)
  let _ = await_monitor_down(monitor)
  pid
}

fn await_monitor_down(monitor: process.Monitor) -> process.ExitReason {
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down.reason })
  let assert Ok(reason) = process.selector_receive(selector, 1000)
  reason
}

fn stop_process(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.send_exit(pid)
  let _ = await_monitor_down(monitor)
  Nil
}

fn websocket_upgrade_request(extensions: option.Option(String)) -> String {
  websocket_upgrade_request_for_path("/", extensions)
}

fn websocket_upgrade_request_for_path(
  path: String,
  extensions: option.Option(String),
) -> String {
  let ext_header = case extensions {
    Some(value) -> "Sec-WebSocket-Extensions: " <> value <> "\r\n"
    None -> ""
  }
  "GET "
  <> path
  <> " HTTP/1.1\r\n"
  <> "Host: localhost\r\n"
  <> "Connection: Upgrade\r\n"
  <> "Upgrade: websocket\r\n"
  <> "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
  <> "Sec-WebSocket-Version: 13\r\n"
  <> ext_header
  <> "\r\n"
}

type RawSocket

type TlsSocket

type ClientSocket {
  TcpClient(RawSocket)
  TlsClient(TlsSocket)
}

fn send_raw_request_until_eof(
  port: Int,
  raw_request: String,
) -> #(String, BitArray) {
  send_request_until_eof(fn() { connect_loopback(port) }, raw_request)
}

fn send_tls_request_until_eof(
  port: Int,
  raw_request: String,
) -> #(String, BitArray) {
  send_request_until_eof(fn() { connect_tls_loopback(port) }, raw_request)
}

fn send_request_until_eof(
  connect: fn() -> ClientSocket,
  raw_request: String,
) -> #(String, BitArray) {
  let socket = connect()
  use <- exception.defer(fn() { close_client_socket(socket) })

  send_raw(socket, bit_array.from_string(raw_request))
  let assert Ok(headers) = bit_array.to_string(read_headers(socket, <<>>))
  let body = read_until_eof(socket, <<>>)
  #(headers, body)
}

fn connect_loopback(port: Int) -> ClientSocket {
  let options = [
    #(atom.create("mode"), atom.create("binary")),
    #(atom.create("active"), atom.create("false")),
  ]
  let assert Ok(socket) =
    gen_tcp_connect(#(127, 0, 0, 1), port, options, socket_timeout_ms)
  TcpClient(socket)
}

fn connect_tls_loopback(port: Int) -> ClientSocket {
  let assert Ok(socket) = tls_connect(port, socket_timeout_ms)
  TlsClient(socket)
}

fn recv_client(socket: ClientSocket, length: Int) -> Result(BitArray, Atom) {
  case socket {
    TcpClient(raw) -> gen_tcp_recv(raw, length, socket_timeout_ms)
    TlsClient(tls) -> tls_recv(tls, length, socket_timeout_ms)
  }
}

fn read_headers(socket: ClientSocket, headers: BitArray) -> BitArray {
  let assert Ok(byte) = recv_client(socket, 1)
  let headers = bit_array.append(headers, byte)
  let end = bit_array.byte_size(headers) - 4
  case bit_array.slice(headers, end, 4) {
    Ok(<<"\r\n\r\n":utf8>>) -> headers
    _ -> read_headers(socket, headers)
  }
}

fn read_until_eof(socket: ClientSocket, acc: BitArray) -> BitArray {
  case recv_client(socket, 0) {
    Ok(chunk) -> read_until_eof(socket, bit_array.append(acc, chunk))
    Error(reason) -> {
      assert reason == atom.create("closed")
      acc
    }
  }
}

fn send_raw(socket: ClientSocket, bytes: BitArray) -> Nil {
  let result = case socket {
    TcpClient(raw) -> gen_tcp_send(raw, bytes)
    TlsClient(tls) -> tls_send(tls, bytes)
  }
  assert result == atom.to_dynamic(atom.create("ok"))
}

fn close_client_socket(socket: ClientSocket) -> Nil {
  case socket {
    TcpClient(raw) -> {
      let _ = gen_tcp_close(raw)
      Nil
    }
    TlsClient(tls) -> close_tls_socket(tls)
  }
}

@external(erlang, "inet", "port")
fn listener_port(listener: ListenSocket) -> Result(Int, Atom)

@external(erlang, "gen_tcp", "connect")
fn gen_tcp_connect(
  address: #(Int, Int, Int, Int),
  port: Int,
  options: List(#(Atom, Atom)),
  timeout: Int,
) -> Result(RawSocket, Atom)

@external(erlang, "gen_tcp", "recv")
fn gen_tcp_recv(
  socket: RawSocket,
  length: Int,
  timeout: Int,
) -> Result(BitArray, Atom)

@external(erlang, "gen_tcp", "send")
fn gen_tcp_send(socket: RawSocket, bytes: BitArray) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn gen_tcp_close(socket: RawSocket) -> Atom

@external(erlang, "websocket_tls_ffi", "create_tls_files")
fn create_tls_files() -> #(String, String, String)

@external(erlang, "websocket_tls_ffi", "cleanup_tls_files")
fn cleanup_tls_files(dir: String) -> Nil

@external(erlang, "websocket_tls_ffi", "connect")
fn tls_connect(port: Int, timeout: Int) -> Result(TlsSocket, Dynamic)

@external(erlang, "websocket_tls_ffi", "recv")
fn tls_recv(
  socket: TlsSocket,
  length: Int,
  timeout: Int,
) -> Result(BitArray, Atom)

@external(erlang, "websocket_tls_ffi", "send")
fn tls_send(socket: TlsSocket, bytes: BitArray) -> Dynamic

@external(erlang, "websocket_tls_ffi", "close")
fn close_tls_socket(socket: TlsSocket) -> Nil
