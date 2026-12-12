-module(websocket_tls_ffi).

-export([
    create_tls_files/0,
    cleanup_tls_files/1,
    connect/2,
    recv/3,
    send/2,
    close/1
]).

create_tls_files() ->
    {ok, _} = application:ensure_all_started(ssl),
    CertOpts = [{digest, sha256}, {key, {namedCurve, secp256r1}}],
    #{server_config := ServerConf} = public_key:pkix_test_data(#{
        server_chain => #{root => CertOpts, intermediates => [], peer => CertOpts},
        client_chain => #{root => CertOpts, intermediates => [], peer => CertOpts}
    }),
    Cert = proplists:get_value(cert, ServerConf),
    {KeyType, KeyDer} = proplists:get_value(key, ServerConf),
    CertPem = public_key:pem_encode([{'Certificate', Cert, not_encrypted}]),
    KeyPem = public_key:pem_encode([{KeyType, KeyDer, not_encrypted}]),

    Unique = integer_to_list(erlang:unique_integer([positive, monotonic])),
    TmpDir = case os:getenv("TMPDIR") of
        false -> "/tmp";
        "" -> "/tmp";
        Dir -> Dir
    end,
    BaseDir = filename:join(TmpDir, "mist_ws_tls_" ++ Unique),
    ok = filelib:ensure_path(BaseDir),
    CertPath = filename:join(BaseDir, "cert.pem"),
    KeyPath = filename:join(BaseDir, "key.pem"),
    ok = file:write_file(CertPath, CertPem),
    ok = file:write_file(KeyPath, KeyPem),
    {
        unicode:characters_to_binary(CertPath),
        unicode:characters_to_binary(KeyPath),
        unicode:characters_to_binary(BaseDir)
    }.

cleanup_tls_files(Dir) ->
    _ = file:del_dir_r(unicode:characters_to_list(Dir)),
    nil.

connect(Port, Timeout) ->
    ssl:connect(
        {127, 0, 0, 1},
        Port,
        [binary, {active, false}, {verify, verify_none}],
        Timeout
    ).

recv(Socket, Length, Timeout) ->
    ssl:recv(Socket, Length, Timeout).

send(Socket, Bytes) ->
    ssl:send(Socket, Bytes).

close(Socket) ->
    _ = ssl:close(Socket),
    nil.
