#!/usr/bin/env escript
%% -*- erlang -*-
%%! -noinput
%% A fake tdlib_port speaking the same {packet, 4} protocol, used by the test suite.
%% Requires OTP 27+ (the json module).
%%
%% Behaviour:
%%   * a client goes WaitTdlibParameters -> WaitPhoneNumber -> WaitCode -> WaitPassword -> Ready;
%%     code "12345", password "secret"; a bot token goes straight to Ready;
%%   * a database_directory containing "authorized" goes straight to Ready (existing session);
%%   * test methods: testInt64, testSleep (ms), testUnknownUpdate, testCrash;
%%   * getMessages with chat_id -429 fails with a flood error.

main(_Args) ->
    Port = open_port({fd, 0, 1}, [binary, {packet, 4}, eof]),
    port_command(Port, <<2, 1:32>>),
    loop(Port, #{next => 1, clients => #{}}).

loop(Port, State) ->
    receive
        {Port, {data, Data}} -> loop(Port, handle(Port, Data, State));
        {Port, eof} -> halt(0);
        {delayed, Cid, Obj} -> emit(Port, Cid, Obj), loop(Port, State);
        _ -> loop(Port, State)
    end.

handle(Port, <<1, Ref:32>>, #{next := Id} = State) ->
    port_command(Port, <<1, Ref:32, Id:32>>),
    State#{next := Id + 1};
handle(Port, <<3, Ref:32, Json/binary>>, State) ->
    Result = case json:decode(Json) of
        #{<<"@type">> := <<"getOption">>, <<"name">> := <<"version">>} ->
            json:encode(#{<<"@type">> => <<"optionValueString">>, <<"value">> => <<"1.8.71">>});
        _ ->
            json:encode(#{<<"@type">> => <<"error">>, <<"code">> => 400, <<"message">> => <<"not executable">>})
    end,
    port_command(Port, [<<3, Ref:32>>, Result]),
    State;
handle(Port, <<2, Cid:32, Json/binary>>, State) ->
    Req = json:decode(Json),
    request(Port, Cid, maps:get(<<"@type">>, Req), Req, State);
handle(_Port, _Other, State) ->
    State.

request(Port, Cid, <<"getAuthorizationState">>, Req, State) ->
    Clients = maps:get(clients, State),
    case maps:is_key(Cid, Clients) of
        true ->
            reply(Port, Cid, Req, auth_obj(maps:get(Cid, Clients))),
            State;
        false ->
            reply(Port, Cid, Req, auth_obj(wait_params)),
            set_auth(Port, Cid, wait_params, State)
    end;
request(Port, Cid, <<"setTdlibParameters">>, Req, State) ->
    Key = maps:get(<<"database_encryption_key">>, Req, <<>>),
    Dir = maps:get(<<"database_directory">>, Req, <<>>),
    case Key of
        <<>> ->
            error(Port, Cid, Req, 400, <<"Database encryption key is required">>),
            State;
        _ ->
            ok(Port, Cid, Req),
            case binary:match(Dir, <<"authorized">>) of
                nomatch -> set_auth(Port, Cid, wait_phone, State);
                _ -> set_auth(Port, Cid, ready, State)
            end
    end;
request(Port, Cid, <<"setAuthenticationPhoneNumber">>, Req, State) ->
    ok(Port, Cid, Req),
    set_auth(Port, Cid, wait_code, State);
request(Port, Cid, <<"requestQrCodeAuthentication">>, Req, State) ->
    ok(Port, Cid, Req),
    set_auth(Port, Cid, wait_qr, State);
request(Port, Cid, <<"checkAuthenticationCode">>, Req, State) ->
    case maps:get(<<"code">>, Req) of
        <<"12345">> -> ok(Port, Cid, Req), set_auth(Port, Cid, wait_password, State);
        _ -> error(Port, Cid, Req, 400, <<"PHONE_CODE_INVALID">>), State
    end;
request(Port, Cid, <<"checkAuthenticationPassword">>, Req, State) ->
    case maps:get(<<"password">>, Req) of
        <<"secret">> -> ok(Port, Cid, Req), set_auth(Port, Cid, ready, State);
        _ -> error(Port, Cid, Req, 400, <<"PASSWORD_HASH_INVALID">>), State
    end;
request(Port, Cid, <<"checkAuthenticationBotToken">>, Req, State) ->
    ok(Port, Cid, Req),
    set_auth(Port, Cid, ready, State);
request(Port, Cid, <<"getMe">>, Req, State) ->
    reply(Port, Cid, Req, #{<<"@type">> => <<"user">>, <<"id">> => Cid, <<"first_name">> => <<"Fake">>}),
    State;
request(Port, Cid, <<"testInt64">>, Req, State) ->
    reply(Port, Cid, Req, #{<<"@type">> => <<"chatPosition">>,
                            <<"list">> => #{<<"@type">> => <<"chatListMain">>},
                            <<"order">> => <<"9223372036854775807">>,
                            <<"is_pinned">> => false}),
    State;
request(_Port, Cid, <<"testSleep">>, Req, State) ->
    Obj = with_extra(Req, #{<<"@type">> => <<"ok">>}),
    erlang:send_after(maps:get(<<"ms">>, Req), self(), {delayed, Cid, Obj}),
    State;
request(Port, Cid, <<"testUnknownUpdate">>, Req, State) ->
    emit(Port, Cid, #{<<"@type">> => <<"updateFromTheFuture">>, <<"payload">> => #{<<"x">> => 1}}),
    ok(Port, Cid, Req),
    State;
request(_Port, _Cid, <<"testCrash">>, _Req, _State) ->
    halt(3);
request(Port, Cid, <<"getMessages">>, Req, State) ->
    case maps:get(<<"chat_id">>, Req) of
        -429 ->
            error(Port, Cid, Req, 429, <<"Too Many Requests: retry after 31">>);
        ChatId ->
            Msgs = [case Id of
                        0 -> null;
                        _ -> #{<<"@type">> => <<"message">>, <<"id">> => Id, <<"chat_id">> => ChatId}
                    end || Id <- maps:get(<<"message_ids">>, Req)],
            reply(Port, Cid, Req, #{<<"@type">> => <<"messages">>, <<"total_count">> => length(Msgs),
                                    <<"messages">> => Msgs})
    end,
    State;
request(Port, Cid, <<"close">>, Req, State) ->
    ok(Port, Cid, Req),
    S1 = set_auth(Port, Cid, closing, State),
    S2 = set_auth(Port, Cid, closed, S1),
    S2#{clients := maps:remove(Cid, maps:get(clients, S2))};
request(Port, Cid, <<"logOut">>, Req, State) ->
    ok(Port, Cid, Req),
    S1 = set_auth(Port, Cid, logging_out, State),
    S2 = set_auth(Port, Cid, closing, S1),
    S3 = set_auth(Port, Cid, closed, S2),
    S3#{clients := maps:remove(Cid, maps:get(clients, S3))};
request(Port, Cid, _Other, Req, State) ->
    error(Port, Cid, Req, 400, <<"Unknown method">>),
    State.

set_auth(Port, Cid, Auth, #{clients := Clients} = State) ->
    emit(Port, Cid, #{<<"@type">> => <<"updateAuthorizationState">>, <<"authorization_state">> => auth_obj(Auth)}),
    State#{clients := Clients#{Cid => Auth}}.

auth_obj(wait_params) -> #{<<"@type">> => <<"authorizationStateWaitTdlibParameters">>};
auth_obj(wait_phone) -> #{<<"@type">> => <<"authorizationStateWaitPhoneNumber">>};
auth_obj(wait_code) ->
    #{<<"@type">> => <<"authorizationStateWaitCode">>,
      <<"code_info">> => #{<<"@type">> => <<"authenticationCodeInfo">>, <<"phone_number">> => <<"99966">>,
                           <<"timeout">> => 0}};
auth_obj(wait_qr) ->
    #{<<"@type">> => <<"authorizationStateWaitOtherDeviceConfirmation">>, <<"link">> => <<"tg://login?token=fake">>};
auth_obj(wait_password) ->
    #{<<"@type">> => <<"authorizationStateWaitPassword">>, <<"password_hint">> => <<"hint">>,
      <<"has_recovery_email_address">> => false};
auth_obj(ready) -> #{<<"@type">> => <<"authorizationStateReady">>};
auth_obj(logging_out) -> #{<<"@type">> => <<"authorizationStateLoggingOut">>};
auth_obj(closing) -> #{<<"@type">> => <<"authorizationStateClosing">>};
auth_obj(closed) -> #{<<"@type">> => <<"authorizationStateClosed">>}.

ok(Port, Cid, Req) -> reply(Port, Cid, Req, #{<<"@type">> => <<"ok">>}).

error(Port, Cid, Req, Code, Message) ->
    reply(Port, Cid, Req, #{<<"@type">> => <<"error">>, <<"code">> => Code, <<"message">> => Message}).

reply(Port, Cid, Req, Obj) -> emit(Port, Cid, with_extra(Req, Obj)).

with_extra(Req, Obj) ->
    case maps:find(<<"@extra">>, Req) of
        {ok, Extra} -> Obj#{<<"@extra">> => Extra};
        error -> Obj
    end.

emit(Port, Cid, Obj) ->
    port_command(Port, [<<0, Cid:32>>, json:encode(Obj#{<<"@client_id">> => Cid})]).
