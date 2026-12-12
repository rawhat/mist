import exception
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Monitor, type Pid, type Selector, type Subject}
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import glisten.{type Socket, type SocketReason}
import glisten/socket/options
import glisten/transport.{type Transport}
import gramps/websocket.{type Frame, CloseFrame, Control, PingFrame}
import gramps/websocket/compression.{type Compression, type Context}
import logging
import mist/internal/next.{type Next, AbnormalStop, Continue, NormalStop}

pub type ValidMessage(user_message) {
  SocketMessage(BitArray)
  SocketClosedMessage
  UserMessage(user_message)
}

pub type Handoff {
  HandoffReady(init_reply: Subject(Result(Nil, Nil)))
  HandoffAbort
}

pub type WebsocketMessage(user_message) {
  Valid(ValidMessage(user_message))
  Invalid
  Handoff(Handoff)
  HandoffCallerExited
}

pub type WebsocketConnection {
  WebsocketConnection(
    socket: Socket,
    transport: Transport,
    deflate: Option(Context),
  )
}

pub type HandlerMessage(user_message) {
  Internal(Frame)
  User(user_message)
}

pub type WebsocketState(state) {
  WebsocketState(
    buffer: BitArray,
    user: state,
    permessage_deflate: Option(Compression),
  )
}

type ActorState(state) {
  PendingHandoff(caller_monitor: Monitor)
  Active(WebsocketState(state))
}

pub type Handler(state, message) =
  fn(state, HandlerMessage(message), WebsocketConnection) ->
    Next(state, message)

// TODO: this is pulled straight from glisten, prob should share it
fn message_selector() -> Selector(WebsocketMessage(user_message)) {
  process.new_selector()
  |> process.select_record(atom.create("tcp"), 2, fn(record) {
    {
      use data <- decode.field(2, decode.bit_array)
      decode.success(SocketMessage(data))
    }
    |> decode.run(record, _)
    |> result.replace_error(Nil)
    |> result.map(Valid)
    |> result.unwrap(Invalid)
  })
  |> process.select_record(atom.create("ssl"), 2, fn(record) {
    {
      use data <- decode.field(2, decode.bit_array)
      decode.success(SocketMessage(data))
    }
    |> decode.run(record, _)
    |> result.replace_error(Nil)
    |> result.map(Valid)
    |> result.unwrap(Invalid)
  })
  |> process.select_record(atom.create("ssl_closed"), 1, fn(_nil) {
    Valid(SocketClosedMessage)
  })
  |> process.select_record(atom.create("tcp_closed"), 1, fn(_nil) {
    Valid(SocketClosedMessage)
  })
}

pub fn initialize_connection(
  on_init: fn(WebsocketConnection) -> #(state, Option(Selector(user_message))),
  on_close: fn(state) -> Nil,
  handler: Handler(state, user_message),
  socket: Socket,
  transport: Transport,
  extensions: List(String),
  caller: Pid,
  handoff_reply: Subject(Subject(Handoff)),
) -> Result(actor.Started(Pid), actor.StartError) {
  actor.new_with_initialiser(500, fn(subject) {
    let caller_monitor = process.monitor(caller)
    let handoff_subject = process.new_subject()
    process.send(handoff_reply, handoff_subject)

    let pending_selector =
      process.new_selector()
      |> process.select_map(handoff_subject, Handoff)
      |> process.select_specific_monitor(caller_monitor, fn(_) {
        HandoffCallerExited
      })

    PendingHandoff(caller_monitor:)
    |> actor.initialised
    |> actor.selecting(pending_selector)
    |> actor.returning(subject)
    |> Ok
  })
  |> actor.on_message(fn(actor_state, msg) {
    case actor_state {
      PendingHandoff(caller_monitor) ->
        handle_pending_handoff(
          caller_monitor,
          msg,
          on_init,
          on_close,
          socket,
          transport,
          extensions,
        )
      Active(state) -> {
        let connection =
          WebsocketConnection(
            socket:,
            transport:,
            deflate: option.map(state.permessage_deflate, fn(compression) {
              compression.deflate
            }),
          )
        case msg {
          Handoff(_) | HandoffCallerExited -> actor.continue(Active(state))
          Valid(SocketMessage(data)) -> {
            let #(frames, rest) =
              websocket.decode_many_frames(
                <<state.buffer:bits, data:bits>>,
                option.map(state.permessage_deflate, fn(compression) {
                  compression.inflate
                }),
                [],
              )
            frames
            |> websocket.aggregate_frames(None, [])
            |> result.map(fn(frames) {
              let next =
                apply_frames(
                  frames,
                  handler,
                  connection,
                  Continue(state.user, None),
                  on_close,
                )
              case next {
                Continue(user_state, selector) -> {
                  let next =
                    actor.continue(Active(
                      WebsocketState(..state, buffer: rest, user: user_state),
                    ))
                  case selector {
                    Some(selector) -> actor.with_selector(next, selector)
                    _ -> next
                  }
                }
                NormalStop -> {
                  let _ =
                    option.map(state.permessage_deflate, fn(contexts) {
                      compression.close(contexts.deflate)
                      compression.close(contexts.inflate)
                    })
                  actor.stop()
                }
                AbnormalStop(reason) -> {
                  let _ =
                    option.map(state.permessage_deflate, fn(contexts) {
                      compression.close(contexts.deflate)
                      compression.close(contexts.inflate)
                    })
                  actor.stop_abnormal(reason)
                }
              }
            })
            |> result.lazy_unwrap(fn() {
              logging.log(logging.Error, "Received a malformed WebSocket frame")
              on_close(state.user)
              let _ =
                option.map(state.permessage_deflate, fn(contexts) {
                  compression.close(contexts.deflate)
                  compression.close(contexts.inflate)
                })
              actor.stop_abnormal("WebSocket received a malformed message")
            })
          }
          Valid(UserMessage(msg)) -> {
            exception.rescue(fn() { handler(state.user, User(msg), connection) })
            |> result.map(fn(cont) {
              case cont {
                Continue(user_state, selector) -> {
                  let selector =
                    selector
                    |> map_user_selector
                    |> option.map(fn(with_user) {
                      process.merge_selector(message_selector(), with_user)
                    })
                  let next =
                    actor.continue(Active(
                      WebsocketState(..state, user: user_state),
                    ))
                  case selector {
                    Some(selector) -> actor.with_selector(next, selector)
                    _ -> next
                  }
                }
                NormalStop -> {
                  let _ =
                    transport.send(
                      connection.transport,
                      connection.socket,
                      websocket.encode_close_frame(websocket.Normal(<<>>), None),
                    )
                  let _ =
                    option.map(state.permessage_deflate, fn(contexts) {
                      compression.close(contexts.deflate)
                      compression.close(contexts.inflate)
                    })
                  on_close(state.user)
                  actor.stop()
                }
                AbnormalStop(reason) -> {
                  let _ =
                    transport.send(
                      connection.transport,
                      connection.socket,
                      websocket.encode_close_frame(
                        websocket.CustomCloseReason(
                          4000,
                          bit_array.from_string(reason),
                        ),
                        None,
                      ),
                    )
                  let _ =
                    option.map(state.permessage_deflate, fn(contexts) {
                      compression.close(contexts.deflate)
                      compression.close(contexts.inflate)
                    })
                  on_close(state.user)
                  actor.stop_abnormal(reason)
                }
              }
            })
            |> result.map_error(fn(_err) {
              logging.log(logging.Error, "Caught error in websocket handler")
            })
            |> result.lazy_unwrap(fn() {
              let _ =
                option.map(state.permessage_deflate, fn(contexts) {
                  compression.close(contexts.deflate)
                  compression.close(contexts.inflate)
                })
              on_close(state.user)
              actor.stop_abnormal("Crash in user websocket handler")
            })
          }
          Valid(SocketClosedMessage) -> {
            let _ =
              option.map(state.permessage_deflate, fn(contexts) {
                compression.close(contexts.deflate)
                compression.close(contexts.inflate)
              })
            on_close(state.user)
            actor.stop()
          }
          // TODO:  do we need to send something back for this?
          Invalid -> {
            logging.log(logging.Error, "Received a malformed WebSocket frame")
            let _ =
              option.map(state.permessage_deflate, fn(contexts) {
                compression.close(contexts.deflate)
                compression.close(contexts.inflate)
              })
            on_close(state.user)
            actor.stop_abnormal("WebSocket received a malformed message")
          }
        }
      }
    }
  })
  |> actor.start
  |> result.map(fn(started) { actor.Started(started.pid, started.pid) })
}

pub fn handoff_socket(
  socket: Socket,
  transport: Transport,
  ws_pid: Pid,
  handoff_reply: Subject(Subject(Handoff)),
) -> Result(Nil, Nil) {
  let ws_monitor = process.monitor(ws_pid)
  let handoff_selector =
    process.new_selector()
    |> process.select_map(handoff_reply, Ok)
    |> process.select_specific_monitor(ws_monitor, fn(_) { Error(Nil) })

  case process.selector_receive(handoff_selector, 5000) {
    Ok(Ok(handoff_subject)) ->
      case transport.controlling_process(transport, socket, ws_pid) {
        Ok(Nil) -> {
          let init_reply = process.new_subject()
          process.send(handoff_subject, HandoffReady(init_reply))
          await_init(socket, transport, ws_monitor, init_reply)
        }
        Error(reason) -> {
          process.demonitor_process(ws_monitor)
          logging.log(
            logging.Error,
            "Failed to transfer WebSocket socket ownership: "
              <> string.inspect(reason),
          )
          process.send(handoff_subject, HandoffAbort)
          let _ = transport.close(transport, socket)
          Error(Nil)
        }
      }
    Ok(Error(Nil)) -> {
      process.demonitor_process(ws_monitor)
      logging.log(
        logging.Error,
        "WebSocket process exited before socket handoff completed",
      )
      let _ = transport.close(transport, socket)
      Error(Nil)
    }
    Error(Nil) -> {
      process.demonitor_process(ws_monitor)
      logging.log(
        logging.Error,
        "Timed out waiting for WebSocket process handoff",
      )
      let _ = transport.close(transport, socket)
      Error(Nil)
    }
  }
}

pub fn send_unexpected_close(
  socket: Socket,
  transport: Transport,
  msg: String,
) -> Nil {
  logging.log(logging.Error, "Failed to start WebSocket process: " <> msg)
  let _ =
    transport.send(
      transport,
      socket,
      websocket.encode_close_frame(websocket.UnexpectedCondition(<<>>), None),
    )
  let _ = transport.close(transport, socket)
  Nil
}

fn await_init(
  socket: Socket,
  transport: Transport,
  ws_monitor: Monitor,
  init_reply: Subject(Result(Nil, Nil)),
) -> Result(Nil, Nil) {
  let init_selector =
    process.new_selector()
    |> process.select_map(init_reply, Ok)
    |> process.select_specific_monitor(ws_monitor, fn(down) {
      Error(down.reason)
    })

  let init_result = process.selector_receive_forever(init_selector)
  process.demonitor_process(ws_monitor)

  case init_result {
    Ok(Ok(Nil)) -> Ok(Nil)
    Ok(Error(Nil)) -> Error(Nil)
    Error(reason) -> {
      logging.log(
        logging.Error,
        "Failed to start WebSocket process: " <> string.inspect(reason),
      )
      let _ = transport.close(transport, socket)
      Error(Nil)
    }
  }
}

fn start_init_watchdog(
  ws_pid: Pid,
  socket: Socket,
  transport: Transport,
  init_reply: Subject(Result(Nil, Nil)),
) -> #(Pid, Subject(Subject(Nil))) {
  let ready = process.new_subject()
  let watchdog_pid =
    process.spawn_unlinked(fn() {
      let done = process.new_subject()
      let ws_monitor = process.monitor(ws_pid)
      process.send(ready, done)

      let selector =
        process.new_selector()
        |> process.select_map(done, Ok)
        |> process.select_specific_monitor(ws_monitor, fn(_) { Error(Nil) })

      let result = process.selector_receive(selector, 500)
      process.demonitor_process(ws_monitor)

      case result {
        Ok(Ok(ack)) -> process.send(ack, Nil)
        Ok(Error(Nil)) -> Nil
        Error(Nil) -> {
          send_unexpected_close(socket, transport, "init timed out")
          process.send(init_reply, Error(Nil))
          process.kill(ws_pid)
        }
      }
    })
  #(watchdog_pid, process.receive_forever(ready))
}

fn cancel_init_watchdog(watchdog: #(Pid, Subject(Subject(Nil)))) -> Bool {
  let #(watchdog_pid, done) = watchdog
  let watchdog_monitor = process.monitor(watchdog_pid)
  let ack = process.new_subject()
  process.send(done, ack)
  let selector =
    process.new_selector()
    |> process.select_map(ack, fn(_) { True })
    |> process.select_specific_monitor(watchdog_monitor, fn(_) { False })
  let cancelled = process.selector_receive_forever(selector)
  process.demonitor_process(watchdog_monitor)
  cancelled
}

fn handle_pending_handoff(
  caller_monitor: Monitor,
  msg: WebsocketMessage(user_message),
  on_init: fn(WebsocketConnection) -> #(state, Option(Selector(user_message))),
  on_close: fn(state) -> Nil,
  socket: Socket,
  transport: Transport,
  extensions: List(String),
) -> actor.Next(ActorState(state), WebsocketMessage(user_message)) {
  case msg {
    Handoff(HandoffReady(init_reply)) -> {
      process.demonitor_process(caller_monitor)
      let compression = case websocket.has_deflate(extensions) {
        True ->
          Some(compression.init(websocket.get_context_takeovers(extensions)))
        False -> None
      }
      let connection =
        WebsocketConnection(
          socket:,
          transport:,
          deflate: option.map(compression, fn(compression) {
            compression.deflate
          }),
        )
      let watchdog =
        start_init_watchdog(process.self(), socket, transport, init_reply)
      let init_result = exception.rescue(fn() { on_init(connection) })
      case cancel_init_watchdog(watchdog) {
        False -> {
          close_compression(compression)
          actor.stop()
        }
        True ->
          case init_result {
            Ok(#(initial_state, user_selector)) ->
              case set_active(transport, socket) {
                Ok(Nil) -> {
                  let selector = case user_selector {
                    Some(user_selector) ->
                      user_selector
                      |> process.map_selector(UserMessage)
                      |> process.map_selector(Valid)
                      |> process.merge_selector(message_selector())
                    None -> message_selector()
                  }
                  process.send(init_reply, Ok(Nil))
                  WebsocketState(
                    buffer: <<>>,
                    user: initial_state,
                    permessage_deflate: compression,
                  )
                  |> Active
                  |> actor.continue
                  |> actor.with_selector(selector)
                }
                Error(_) -> {
                  close_compression(compression)
                  let _ = transport.close(transport, socket)
                  on_close(initial_state)
                  process.send(init_reply, Error(Nil))
                  actor.stop()
                }
              }
            Error(err) -> {
              close_compression(compression)
              send_unexpected_close(
                socket,
                transport,
                "init failed: " <> string.inspect(err),
              )
              process.send(init_reply, Error(Nil))
              actor.stop()
            }
          }
      }
    }
    Handoff(HandoffAbort) | HandoffCallerExited -> {
      process.demonitor_process(caller_monitor)
      actor.stop()
    }
    Valid(_) | Invalid -> actor.continue(PendingHandoff(caller_monitor:))
  }
}

fn close_compression(permessage_deflate: Option(Compression)) -> Nil {
  let _ =
    option.map(permessage_deflate, fn(contexts) {
      compression.close(contexts.deflate)
      compression.close(contexts.inflate)
    })
  Nil
}

fn apply_frames(
  frames: List(Frame),
  handler: Handler(state, user_message),
  connection: WebsocketConnection,
  next: Next(state, WebsocketMessage(user_message)),
  on_close: fn(state) -> Nil,
) -> Next(state, WebsocketMessage(user_message)) {
  case frames, next {
    _, AbnormalStop(reason) -> AbnormalStop(reason)
    _, NormalStop -> NormalStop
    [], next ->
      case set_active(connection.transport, connection.socket) {
        Ok(Nil) -> next
        Error(_) -> {
          case next {
            Continue(state, _) -> on_close(state)
            _ -> Nil
          }
          NormalStop
        }
      }
    [Control(CloseFrame(reason)), ..], Continue(state, _selector) -> {
      let _ =
        transport.send(
          connection.transport,
          connection.socket,
          websocket.encode_close_frame(reason, None),
        )
      on_close(state)
      NormalStop
    }
    [Control(PingFrame(payload)), ..rest],
      Continue(state, _selector) as continue
    -> {
      case
        transport.send(
          connection.transport,
          connection.socket,
          websocket.encode_pong_frame(payload, None),
        )
      {
        Ok(Nil) ->
          case set_active(connection.transport, connection.socket) {
            Ok(Nil) ->
              apply_frames(rest, handler, connection, continue, on_close)
            Error(_) -> {
              on_close(state)
              NormalStop
            }
          }
        Error(_) -> {
          on_close(state)
          AbnormalStop("Failed to send pong frame")
        }
      }
    }
    [frame, ..rest], Continue(state, prev_selector) -> {
      case
        exception.rescue(fn() { handler(state, Internal(frame), connection) })
      {
        Ok(Continue(state, selector)) -> {
          let next_selector =
            selector
            |> map_user_selector
            |> option.or(prev_selector)
            |> option.map(fn(with_user) {
              process.merge_selector(message_selector(), with_user)
            })

          apply_frames(
            rest,
            handler,
            connection,
            Continue(state, next_selector),
            on_close,
          )
        }
        Ok(AbnormalStop(reason)) -> {
          let _ =
            transport.send(
              connection.transport,
              connection.socket,
              websocket.encode_close_frame(
                websocket.CustomCloseReason(4000, bit_array.from_string(reason)),
                None,
              ),
            )
          on_close(state)
          AbnormalStop(reason)
        }
        Ok(NormalStop) -> {
          let _ =
            transport.send(
              connection.transport,
              connection.socket,
              websocket.encode_close_frame(websocket.Normal(<<>>), None),
            )
          on_close(state)
          NormalStop
        }
        Error(_reason) -> {
          logging.log(logging.Error, "Caught error in websocket handler")
          on_close(state)
          AbnormalStop("Crash in user websocket handler")
        }
      }
    }
  }
}

pub fn set_active(
  transport: Transport,
  socket: Socket,
) -> Result(Nil, SocketReason) {
  transport.set_opts(transport, socket, [options.ActiveMode(options.Once)])
}

fn map_user_selector(
  selector: Option(Selector(user_message)),
) -> Option(Selector(WebsocketMessage(user_message))) {
  option.map(
    selector,
    process.map_selector(_, fn(msg) { Valid(UserMessage(msg)) }),
  )
}
