%% Copyright (c) Meta Platforms, Inc. and affiliates.
%%
%% Licensed under the Apache License, Version 2.0 (the "License");
%% you may not use this file except in compliance with the License.
%% You may obtain a copy of the License at
%%
%%     http://www.apache.org/licenses/LICENSE-2.0
%%
%% Unless required by applicable law or agreed to in writing, software
%% distributed under the License is distributed on an "AS IS" BASIS,
%% WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
%% See the License for the specific language governing permissions and
%% limitations under the License.
%%% % @format

-module(edb_test_support).

-oncall("whatsapp_server_devx").
-compile(warn_missing_spec_all).

%% Compiling test modules
-export([compile_modules/3, compile_module/3]).

%% Peer nodes
-export([new_peer_scope/1, peer_scope/1, start_peer_node/2, start_peer_no_dist/2, stop_peer/1, stop_all_peers/1]).
-export([random_node/1, random_node/2]).
-export([random_srcdir/1]).

%% Internal hooks exported for VM startup and remote cleanup.
-export(['__initialize_peer__'/0, '__stop_peer__'/1]).

%% Event collection
-export([start_event_collector/0, collected_events/0, stop_event_collector/0, event_collector_send_sync/0]).

%% Conversions
-export([file_name_all_to_string/1, file_name_all_to_binary/1, safe_string_to_binary/1]).

%% Debugger node utils
-export([start_debugger_node/1, on_debugger_node/2]).

-export_type([module_spec/0, compile_opts/0]).
-export_type([peer/0, start_peer_node_opts/0, start_peer_result/0]).
-export_type([start_peer_no_dist_opts/0, start_peer_no_dist_result/0]).

%% --------------------------------------------------------------------
%% Compiling test modules
%% --------------------------------------------------------------------
-type module_spec() :: {filename, file:name_all()} | {filepath, file:filename_all()} | {source, iodata()}.
-type compile_opts() :: #{
    work_dir => file:filename_all(),
    load_it => boolean(),
    flags => [compile:option()]
}.
-type compile_opts_full() :: #{
    work_dir := file:filename_all(),
    load_it := boolean(),
    flags := [compile:option()]
}.

-spec compile_modules(CtConfig, ModuleSpecs, Opts) -> {ok, #{Module => FilePath}} when
    CtConfig :: ct_suite:ct_config(),
    ModuleSpecs :: [module_spec()],
    Opts :: compile_opts(),
    Module :: module(),
    FilePath :: binary().
compile_modules(CtConfig, ModuleSpecs, Opts0) ->
    {ok,
        #{
            Module => FilePath
         || ModuleSpec <- ModuleSpecs,
            {ok, Module, FilePath} <- [compile_module(CtConfig, ModuleSpec, Opts0)]
        }}.

-spec compile_module(CtConfig, ModuleSpec, Opts) -> {ok, Module, FilePath} when
    CtConfig :: ct_suite:ct_config(),
    ModuleSpec :: module_spec(),
    Opts :: compile_opts(),
    Module :: module(),
    FilePath :: binary().
compile_module(CtConfig, ModuleSpec, Opts0) ->
    Opts1 =
        case Opts0 of
            #{work_dir := _} ->
                Opts0;
            _ ->
                WorkDir = proplists:get_value(priv_dir, CtConfig),
                Opts0#{work_dir => WorkDir}
        end,
    Opts2 =
        case Opts1 of
            #{load_it := _} -> Opts1;
            _ -> Opts1#{load_it => false}
        end,
    Opts3 =
        case Opts2 of
            #{flags := _} ->
                Opts2;
            _ ->
                DefaultFlags = [beam_debug_info],
                Opts2#{flags => DefaultFlags}
        end,
    compile_module_1(CtConfig, ModuleSpec, Opts3).

-spec compile_module_1(CtConfig, ModuleSpec, Opts) -> {ok, Module, FilePath} when
    CtConfig :: ct_suite:ct_config(),
    ModuleSpec :: module_spec(),
    Opts :: compile_opts_full(),
    Module :: module(),
    FilePath :: binary().
compile_module_1(_CtConfig, {filepath, FilePath}, Opts) ->
    compile_module_2(FilePath, Opts);
compile_module_1(CtConfig, {filename, FileName}, Opts) ->
    DataDir = proplists:get_value(data_dir, CtConfig),
    FilePath = filename:join(DataDir, FileName),
    {ok, Contents} = file:read_file(FilePath),
    compile_module_1(CtConfig, {source, Contents}, Opts);
compile_module_1(CtConfig, {source, Source}, Opts) ->
    #{work_dir := WorkDir} = Opts,
    MatchModuleRegex = ~"-module\\(([^)]+)\\)\\.",
    case re:run(Source, MatchModuleRegex, [{capture, all_but_first, list}]) of
        {match, [ModuleName]} ->
            FilePath = filename:join([WorkDir, "src", ModuleName ++ ".erl"]),
            ok = filelib:ensure_dir(FilePath),
            ok = file:write_file(FilePath, Source),
            compile_module_1(CtConfig, {filepath, FilePath}, Opts);
        nomatch ->
            error(couldnt_parse_module_name)
    end.

-spec compile_module_2(SourceFile, Opts) -> {ok, Module, FilePath} when
    SourceFile :: file:filename_all(),
    Opts :: compile_opts_full(),
    Module :: module(),
    FilePath :: binary().
compile_module_2(SourceFile, Opts) ->
    CompileOpts = maps:get(flags, Opts),
    WorkDir = maps:get(work_dir, Opts),
    FilePathStr = file_name_all_to_string(SourceFile),
    Ebindir = filename:join(WorkDir, "ebin"),
    ok = filelib:ensure_path(Ebindir),
    ModuleName = filename:basename(FilePathStr, ".erl"),
    case compile:file(FilePathStr, [{outdir, Ebindir}, return_errors | CompileOpts]) of
        {ok, Module} ->
            case Opts of
                #{load_it := true} ->
                    BeamFilePath = filename:join(Ebindir, ModuleName),
                    {module, Module} = code:load_abs(BeamFilePath);
                _ ->
                    ok
            end,
            {ok, Module, safe_string_to_binary(FilePathStr)};
        {error, [{_, Errors} | _], _Warns} ->
            error({compile_error, ModuleName, Errors})
    end.

%% --------------------------------------------------------------------
%% Peer nodes
%% --------------------------------------------------------------------

% Generous timeouts to avoid flakiness.
-define(PEER_BOOT_TIMEOUT_MS, 50_000).
-define(PEER_PID_EVAL, "-eval \"edb_test_support:'__initialize_peer__'()\" ").

-type peer() :: peer:server_ref().

-spec new_peer_scope(Config0) -> ct_suite:ct_config() when
    Config0 :: ct_suite:ct_config().
new_peer_scope(Config0) ->
    PrivDir = proplists:get_value(priv_dir, Config0),
    Scope = filename:join(PrivDir, new_peer_token()),
    ok = file:make_dir(Scope),
    [{peer_scope, Scope} | Config0].

-spec peer_scope(Config) -> file:filename_all() when
    Config :: ct_suite:ct_config().
peer_scope(Config) ->
    case proplists:get_value(peer_scope, Config) of
        undefined -> error(missing_peer_scope);
        Scope when is_binary(Scope) -> Scope
    end.

-spec new_peer_token() -> binary().
new_peer_token() ->
    binary:encode_hex(crypto:strong_rand_bytes(12), lowercase).

-spec random_node(Prefix) -> node() when
    Prefix :: string() | binary().
random_node(Prefix) ->
    random_node(Prefix, shortnames).

-spec random_node(Prefix, NameDomain) -> node() when
    Prefix :: string() | binary(),
    NameDomain :: shortnames | longnames.
random_node(Prefix, NameDomain) ->
    Name = random_node_name(Prefix),
    Host =
        case NameDomain of
            shortnames ->
                edb_node_monitor:safe_sname_hostname();
            longnames ->
                {ok, FQDN} = net:gethostname(),
                FQDN
        end,
    list_to_atom(lists:flatten(io_lib:format("~s@~s", [Name, Host]))).

-spec random_node_name(Prefix :: string() | binary()) -> atom().
random_node_name(Prefix) when is_binary(Prefix) ->
    random_node_name(binary_to_list(Prefix));
random_node_name(Prefix) ->
    list_to_atom(peer:random_name(Prefix)).

-spec random_srcdir(CtConfig) -> Dir when
    CtConfig :: ct_suite:ct_config(),
    Dir :: binary().
random_srcdir(CtConfig) ->
    PrivDir = proplists:get_value(priv_dir, CtConfig),
    UniqName = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12), lowercase)),
    WorkDir = filename:join(PrivDir, UniqName),
    SrcDir = filename:join(WorkDir, "src"),
    ok = file:make_dir(WorkDir),
    ok = file:make_dir(SrcDir),
    file_name_all_to_binary(SrcDir).

-type start_peer_node_opts() ::
    #{
        node => undefined | node() | {prefix, binary() | string()},
        cookie => atom(),
        copy_code_path => boolean(),
        enable_debugging_mode => boolean(),
        env => #{binary() => binary()},
        extra_args => [binary() | string()],
        srcdir => binary(),
        modules => [module_spec()],
        compile_flags => [compile:option()]
    }.

-type start_peer_result() :: #{
    peer := peer(),
    node := node(),
    cookie := atom(),
    srcdir => binary(),
    modules := #{module() => FilePath :: binary()}
}.

-type start_peer_no_dist_opts() ::
    #{
        copy_code_path => boolean(),
        enable_debugging_mode => boolean(),
        env => #{binary() => binary()},
        extra_args => [binary() | string()],
        srcdir => binary(),
        modules => [module_spec()],
        compile_flags => [compile:option()]
    }.

-type start_peer_no_dist_result() :: #{
    peer := peer(),
    srcdir := binary(),
    modules := #{module() => FilePath :: binary()}
}.

-spec start_peer_node(CtConfig, Opts) -> {ok, Result} when
    CtConfig :: ct_suite:ct_config(),
    Opts :: start_peer_node_opts(),
    Result :: start_peer_result().
start_peer_node(CtConfig, Opts = #{node := Node}) when is_atom(Node) ->
    Cookie =
        case Opts of
            #{cookie := C} ->
                C;
            _ ->
                case erlang:get_cookie() of
                    nocookie ->
                        list_to_atom(integer_to_list(erlang:unique_integer([positive])));
                    DefaultCookie ->
                        DefaultCookie
                end
        end,
    {ok, Peer, Srcdir, Modules} = gen_start_peer(
        CtConfig, #{node => Node, cookie => Cookie}, maps:without([node, cookie], Opts)
    ),
    {ok, #{peer => Peer, node => Node, cookie => Cookie, srcdir => Srcdir, modules => Modules}};
start_peer_node(CtConfig, Opts0) ->
    {NamePrefix, Opts2} =
        case maps:take(node, Opts0) of
            error -> {~"debuggee", Opts0};
            {{prefix, GivenPrefix}, Opts1} -> {GivenPrefix, Opts1}
        end,
    Node = random_node(NamePrefix),
    start_peer_node(CtConfig, Opts2#{node => Node}).

-spec start_peer_no_dist(CtConfig, Opts) -> {ok, Result} when
    CtConfig :: ct_suite:ct_config(),
    Opts :: start_peer_no_dist_opts(),
    Result :: start_peer_no_dist_result().
start_peer_no_dist(CtConfig, Opts) ->
    {ok, Peer, Workdir, Modules} = gen_start_peer(CtConfig, no_dist, Opts),
    {ok, #{peer => Peer, srcdir => Workdir, modules => Modules}}.

-spec gen_start_peer(CtConfig, NodeInfo, Opts) -> {ok, Peer, SrcDir, Modules} when
    CtConfig :: ct_suite:ct_config(),
    NodeInfo :: no_dist | #{node := node(), cookie := atom()},
    Opts :: start_peer_no_dist_opts(),
    Peer :: peer(),
    SrcDir :: binary(),
    FilePath :: binary(),
    Modules :: #{module() => FilePath}.
gen_start_peer(CtConfig, NodeInfo, Opts) ->
    Scope = peer_scope(CtConfig),
    PidFile = filename:join(Scope, <<(new_peer_token())/binary, ".pid">>),
    [_ | _] = PidPath = unicode:characters_to_list(PidFile),
    CommonArgs = ["-connect_all", "false", "+S2", "+Q65535", "-edb_peer_pid_file", PidPath],
    CookieArgs =
        case NodeInfo of
            no_dist -> ["-setcookie", atom_to_list(erlang:get_cookie())];
            #{cookie := C} -> ["-setcookie", atom_to_list(C)]
        end,
    DebuggingArgs =
        case maps:get(enable_debugging_mode, Opts, true) of
            true -> ["+D"];
            false -> []
        end,
    ExtraArgs = [
        case Arg of
            BinArg when is_binary(BinArg) -> binary_to_list(BinArg);
            StrArg -> StrArg
        end
     || Arg <- maps:get(extra_args, Opts, [])
    ],
    SrcDir =
        case Opts of
            #{srcdir := GivenSrcDir} ->
                GivenSrcDir;
            _ ->
                random_srcdir(CtConfig)
        end,
    WorkDir = file_name_all_to_string(filename:dirname(SrcDir)),
    EbinDir = file_name_all_to_string(filename:join(WorkDir, "ebin")),
    ok = file:make_dir(EbinDir),
    CodePathArgs =
        case Opts of
            #{copy_code_path := true} -> ["-pa" | code:get_path()] ++ ["-pa", EbinDir];
            _ -> ["-pa", EbinDir]
        end,
    Env0 = maps:get(env, Opts, #{}),
    AFlags = maps:get(~"ERL_AFLAGS", Env0, list_to_binary(os:getenv("ERL_AFLAGS", ""))),
    Env = Env0#{~"ERL_AFLAGS" => <<?PEER_PID_EVAL, AFlags/binary>>},
    PeerOpts0 = #{
        % 127.0.0.1, port 0 = automatic. With a bare port, peer listens on IPv4 only but the node dials ::1
        % first, where an unrelated process can hold the same port number; the node then never reports back
        % and peer:start_link/1 times out.
        connection => {{127, 0, 0, 1}, 0},

        % The control process stays up when the connection is lost,
        % so we can query the node state, etc
        peer_down => continue,

        wait_boot => ?PEER_BOOT_TIMEOUT_MS,
        args => [Arg || Args <- [CommonArgs, CookieArgs, DebuggingArgs, CodePathArgs, ExtraArgs], Arg <- Args],
        env => [{binary_to_list(K), binary_to_list(V)} || K := V <- Env]
    },
    PeerOpts1 =
        case NodeInfo of
            no_dist ->
                PeerOpts0;
            #{node := undefined} ->
                PeerOpts0#{name => undefined};
            #{node := Node} ->
                [NodeName, NodeHost] = string:split(atom_to_list(Node), "@"),
                PeerOpts0#{
                    name => NodeName,
                    host => NodeHost
                }
        end,
    CrashName =
        case PeerOpts1 of
            #{name := Name} -> Name;
            _ -> peer:random_name(?MODULE_STRING ++ "-gen_start_peer")
        end,
    CrashDump = filename:join(test_server_sup:crash_dump_dir(), lists:concat(["erl_crash_dump.", CrashName])),
    [_ | _] = BeamPath = code:which(?MODULE),
    Args = ["-pa", filename:dirname(BeamPath), "-env", "ERL_CRASH_DUMP", CrashDump | maps:get(args, PeerOpts1)],
    {ok, Peer, PeerNode} = peer:start_link(PeerOpts1#{args => Args}),
    OsPid = read_peer_pid(PidFile, ?PEER_BOOT_TIMEOUT_MS div 20),
    Entry = io_lib:format("~0p.~n", [{pid_to_list(Peer), OsPid, PeerNode}]),
    ok = file:write_file(filename:join(Scope, os:getpid()), Entry, [append]),
    file:delete(PidFile),

    CompileOpts0 = #{work_dir => WorkDir},
    CompileOpts1 =
        case Opts of
            #{compile_flags := Flags} ->
                CompileOpts0#{flags => Flags};
            _ ->
                CompileOpts0
        end,
    Modules =
        #{
            Module => BeamFilePath
         || ModuleSpec <- maps:get(modules, Opts, []),
            {ok, Module, BeamFilePath} <- [compile_module(CtConfig, ModuleSpec, CompileOpts1)]
        },

    {ok, Peer, SrcDir, Modules}.

-spec '__initialize_peer__'() -> ok.
'__initialize_peer__'() ->
    ?PEER_PID_EVAL ++ AFlags = os:getenv("ERL_AFLAGS", ""),
    true = os:putenv("ERL_AFLAGS", AFlags),
    {ok, [[PidFile]]} = init:get_argument(edb_peer_pid_file),
    TempFile = PidFile ++ ".tmp",
    ok = file:write_file(TempFile, os:getpid()),
    ok = file:rename(TempFile, PidFile).

-spec read_peer_pid(PidFile, Retries) -> binary() when
    PidFile :: binary(),
    Retries :: non_neg_integer().
read_peer_pid(PidFile, Retries) ->
    case file:read_file(PidFile) of
        {ok, Pid} ->
            Pid;
        {error, enoent} when Retries > 0 ->
            receive
            after 20 -> read_peer_pid(PidFile, Retries - 1)
            end;
        Result ->
            error({peer_pid_file, PidFile, Result})
    end.

-spec stop_peer(Peer) -> ok when
    Peer :: peer().
stop_peer(Peer) ->
    try peer:stop(Peer) of
        ok ->
            ok
    catch
        exit:noproc ->
            ok
    end.

-spec stop_all_peers(Scope) -> ok when
    Scope :: file:filename_all().
stop_all_peers(Scope) ->
    stop_peers_started_by(Scope, os:getpid(), owned).

-spec stop_peers_started_by(Scope, OwnerOsPid, Ownership) -> ok when
    Scope :: file:filename_all(),
    OwnerOsPid :: string() | binary(),
    Ownership :: owned | orphaned.
stop_peers_started_by(Scope, OwnerOsPid, Ownership) ->
    File = filename:join(Scope, OwnerOsPid),
    case file:consult(File) of
        {ok, Peers} ->
            lists:foreach(
                fun({Controller, PeerOsPid, PeerNode}) ->
                    CleanedUp =
                        case Ownership of
                            owned ->
                                Peer = list_to_pid(Controller),
                                try
                                    try
                                        ok = peer:call(Peer, ?MODULE, '__stop_peer__', [Scope], 15_000)
                                    after
                                        gen_server:stop(Peer, normal, 6_000)
                                    end,
                                    true
                                catch
                                    _:_ -> false
                                end;
                            orphaned ->
                                false
                        end,
                    case CleanedUp of
                        true ->
                            ok;
                        false ->
                            stop_peers_started_by(Scope, PeerOsPid, orphaned)
                    end,
                    stop_peer_via_distribution(PeerNode)
                end,
                lists:reverse(Peers)
            ),
            file:delete(File),
            ok;
        {error, enoent} ->
            ok
    end.

-spec '__stop_peer__'(Scope) -> ok when
    Scope :: file:filename_all().
'__stop_peer__'(Scope) ->
    % If the node is paused by edb, stopping the peer can close the connection without stopping the VM.
    case edb_server:find() of
        undefined -> ok;
        _ -> edb_server:stop()
    end,
    stop_all_peers(Scope).

-spec stop_peer_via_distribution(PeerNode) -> ok when
    PeerNode :: node().
stop_peer_via_distribution(PeerNode) ->
    case lists:member(PeerNode, nodes(connected)) of
        true ->
            try
                erpc:call(PeerNode, erlang, halt, [], 2_000)
            catch
                _:_ -> ok
            end;
        false ->
            ok
    end.

%% ------------------------------------------------------------------
%% Event collector helpers
%% ------------------------------------------------------------------

-spec start_event_collector() -> ok.
start_event_collector() ->
    Caller = self(),
    Ref = erlang:make_ref(),
    Pid = erlang:spawn(fun() ->
        {ok, Subscription} = edb:subscribe(),
        Caller ! {sync, Ref},
        event_collector_loop(Subscription)
    end),
    erlang:register(edb_test_event_collector, Pid),
    receive
        {sync, Ref} -> ok
    after 10_000 -> error(timeout_staring_event_collector)
    end,
    ok.

-spec event_collector_loop(Subscription) -> ok when
    Subscription :: edb:event_subscription().
event_collector_loop(Subscription) ->
    receive
        {collect, Ref, From} ->
            {SyncRef, ReceiveTimeout} =
                try edb:send_sync_event(Subscription) of
                    {ok, SyncRef1} ->
                        {SyncRef1, 2_000};
                    {error, unknown_subscription} ->
                        % We must have been unsubscribed, similar to the not_attached case below
                        {erlang:make_ref(), 0}
                catch
                    error:not_attached ->
                        % We will not receive a sync ref anyway, so any ref will do.
                        % Use a 0ms timeout, since we know that `sync` event will never
                        % arrive
                        {erlang:make_ref(), 0}
                end,
            Go = fun Loop(Acc) ->
                receive
                    {edb_event, #{subscription := Subscription}, {sync, SyncRef}} ->
                        lists:reverse(Acc);
                    {edb_event, #{subscription := Subscription}, Event = {nodedown, _Node, _Reason}} ->
                        lists:reverse([Event | Acc]);
                    {edb_event, #{subscription := Subscription}, Event} ->
                        Loop([Event | Acc])
                after ReceiveTimeout ->
                    case ReceiveTimeout of
                        0 -> lists:reverse(Acc);
                        _ -> error(timeout_collect_events)
                    end
                end
            end,
            From ! {Ref, Go([])},
            event_collector_loop(Subscription);
        {stop, Ref, From} ->
            From ! {Ref, ok},
            ok;
        {send_sync_event, Ref, From} ->
            {ok, SyncRef} = edb:send_sync_event(Subscription),
            From ! {Ref, SyncRef},
            event_collector_loop(Subscription)
    end.

-spec collected_events() -> [edb:event()].
collected_events() ->
    MonitorRef = erlang:monitor(process, edb_test_event_collector),
    Ref = erlang:make_ref(),
    edb_test_event_collector ! {collect, Ref, self()},
    receive
        {Ref, Events} ->
            Events;
        {'DOWN', MonitorRef, process, _, Reason} ->
            error({event_collector_crashed, Reason})
    after 2_000 ->
        error(timeout_collect_events)
    end.

-spec stop_event_collector() -> ok.
stop_event_collector() ->
    case erlang:whereis(edb_test_event_collector) of
        undefined ->
            ok;
        _ ->
            Ref = erlang:make_ref(),
            edb_test_event_collector ! {stop, Ref, self()},
            receive
                {Ref, ok} -> ok
            after 2_000 ->
                error(timeout_stop_event_collector)
            end
    end.

-spec event_collector_send_sync() -> {ok, SyncRef :: reference()}.
event_collector_send_sync() ->
    Me = self(),
    Ref = erlang:make_ref(),
    edb_test_event_collector ! {send_sync_event, Ref, Me},
    receive
        {Ref, SyncRef} -> {ok, SyncRef}
    after 2_000 -> error(timeout_sync_event_collector)
    end.

%% -------------------------------------------------------------------
%% Conversions
%% -------------------------------------------------------------------
-spec file_name_all_to_string(file:name_all()) -> string().
file_name_all_to_string(FileNameAll) ->
    case filename:flatten(FileNameAll) of
        Bin when is_binary(Bin) -> binary_to_list(Bin);
        Str -> Str
    end.

-spec file_name_all_to_binary(file:name_all()) -> binary().
file_name_all_to_binary(FileNameAll) ->
    case filename:flatten(FileNameAll) of
        Bin when is_binary(Bin) -> Bin;
        Str -> safe_string_to_binary(Str)
    end.

-spec safe_string_to_binary(string()) -> binary().
safe_string_to_binary(String) ->
    case unicode:characters_to_binary(String) of
        Bin when is_binary(Bin) -> Bin
    end.

%% -------------------------------------------------------------------
%% Debugger node utils
%% -------------------------------------------------------------------
-spec start_debugger_node(Config) -> Config when
    Config :: ct_suite:ct_config().
start_debugger_node(Config0) ->
    {ok, #{peer := Peer}} = start_peer_no_dist(Config0, #{
        copy_code_path => true
    }),
    Config1 = [{debugger_peer_key(), Peer} | Config0],
    {ok, _} = on_debugger_node(Config1, fun() ->
        application:ensure_all_started(edb_core)
    end),
    Config1.

-spec on_debugger_node(Config, fun(() -> Result)) -> Result when
    Config :: ct_suite:ct_config().
on_debugger_node(Config, Fun) ->
    Peer = proplists:get_value(debugger_peer_key(), Config),
    peer:call(Peer, erlang, apply, [Fun, []], infinity).

-spec debugger_peer_key() -> debugger_peer.
debugger_peer_key() -> debugger_peer.
