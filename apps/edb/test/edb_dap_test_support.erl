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

-module(edb_dap_test_support).

-oncall("whatsapp_server_devx").
-compile(warn_missing_spec_all).

%% Public API
-export([start_test_client/1, start_test_client/2]).
-export([start_session_via_attach/4, start_session_via_launch/2, start_session_via_launch/3, start_session_via_launch/4]).
-export([start_session_via_launch_run/2]).
-export([set_breakpoints/3]).
-export([spawn_and_wait_for_bp/3, wait_for_bp/1]).
-export([configure/2]).
-export([get_stack_trace/2, get_scopes/2, get_variables/2]).
-export([get_top_frame/2]).

-export_type([client/0, peer/0]).

-include_lib("assert/include/assert.hrl").
-include_lib("common_test/include/ct.hrl").

%%--------------------------------------------------------------------
%% Public API
%%--------------------------------------------------------------------

-type client() :: pid().
-type peer() :: edb_test_support:peer().

-spec start_test_client(Config :: ct_suite:ct_config()) -> {ok, client()}.
start_test_client(Config) ->
    start_test_client(Config, []).

-spec start_test_client(Config :: ct_suite:ct_config(), Env :: [{string(), string()}]) -> {ok, client()}.
start_test_client(Config, Env) ->
    DataDir = proplists:get_value(data_dir, Config),
    Script = filename:join([DataDir, "edb"]),
    {Executable, Args} =
        case os:type() of
            {win32, _} ->
                % Escripts are not directly executable on Windows; run
                % them through the escript launcher instead.
                Escript =
                    case os:find_executable("escript") of
                        false -> error(escript_not_found);
                        Path -> Path
                    end,
                {Escript, [Script, "dap"]};
            _ ->
                {Script, ["dap"]}
        end,
    edb_dap_test_client:start_link(Executable, Args, Env).

-spec start_session_via_attach(Config, Node, Cookie, Cwd) -> {ok, client()} when
    Config :: ct_suite:ct_config(),
    Node :: node(),
    Cookie :: atom() | no_cookie,
    Cwd :: binary().
start_session_via_attach(Config, Node, Cookie, Cwd) ->
    {ok, Client} = start_test_client(Config),

    AdapterID = atom_to_binary(?MODULE),
    Response1 = edb_dap_test_client:initialize(Client, #{
        adapterID => AdapterID
    }),
    ?assertMatch(#{request_seq := 1, type := response, success := true}, Response1),

    Response2 = edb_dap_test_client:attach(Client, #{
        config => #{
            node => Node,
            cookie => Cookie,
            cwd => Cwd
        }
    }),
    ?assertMatch(#{request_seq := 2, type := response, success := true}, Response2),

    {ok, [#{event := ~"initialized"}]} = edb_dap_test_client:wait_for_event(~"initialized", Client),

    {ok, Client}.

-spec start_session_via_launch(Config, StartPeerOpts) -> {ok, Client, PeerInfo} when
    Config :: ct_suite:ct_config(),
    StartPeerOpts :: edb_test_support:start_peer_node_opts(),
    Client :: client(),
    PeerInfo :: edb_test_support:start_peer_result().
start_session_via_launch(Config, StartPeerOpts) ->
    InitArguments = #{},
    start_session_via_launch(Config, InitArguments, StartPeerOpts).

-spec start_session_via_launch(Config, InitArguments, StartPeerOpts) -> {ok, Client, PeerInfo} when
    Config :: ct_suite:ct_config(),
    InitArguments :: #{
        supportsRunInTerminalRequest => boolean(),
        supportsVariablePaging => boolean()
    },
    StartPeerOpts :: edb_test_support:start_peer_node_opts(),
    Client :: client(),
    PeerInfo :: edb_test_support:start_peer_result().
start_session_via_launch(Config, InitArguments, StartPeerOpts) ->
    start_session_via_launch(Config, InitArguments, StartPeerOpts, []).

-spec start_session_via_launch(Config, InitArguments, StartPeerOpts, AdapterEnv) -> {ok, Client, PeerInfo} when
    Config :: ct_suite:ct_config(),
    InitArguments :: #{
        supportsRunInTerminalRequest => boolean(),
        supportsVariablePaging => boolean()
    },
    StartPeerOpts :: edb_test_support:start_peer_node_opts(),
    AdapterEnv :: [{string(), string()}],
    Client :: client(),
    PeerInfo :: edb_test_support:start_peer_result().
start_session_via_launch(Config, InitArguments, StartPeerOpts, AdapterEnv) ->
    {ok, Client} = start_test_client(Config, AdapterEnv),

    AdapterID = atom_to_binary(?MODULE),
    DefaulInitArguments = #{
        adapterID => AdapterID,
        supportsRunInTerminalRequest => true
    },
    InitArguments1 = maps:merge(InitArguments, DefaulInitArguments),

    #{success := true} = edb_dap_test_client:initialize(Client, InitArguments1),

    RunInTerminal0 = #{
        cwd => edb_test_support:random_srcdir(Config),
        args => [~"erl"]
    },
    RunInTerminal1 =
        case StartPeerOpts of
            #{env := PeerEnv} -> RunInTerminal0#{env => PeerEnv};
            _ -> RunInTerminal0
        end,

    #{success := true} = edb_dap_test_client:launch(Client, #{
        runInTerminal => RunInTerminal1,
        config => #{
            nameDomain => shortnames
        }
    }),
    {ok, [#{arguments := #{env := Env}}]} = edb_dap_test_client:wait_for_reverse_request(~"runInTerminal", Client),
    {ok, PeerInfo} = edb_test_support:start_peer_node(Config, StartPeerOpts#{
        env => #{atom_to_binary(K) => V || K := V <- Env}
    }),

    {ok, [#{event := ~"initialized"}]} = edb_dap_test_client:wait_for_event(~"initialized", Client),

    {ok, Client, PeerInfo}.

-spec start_session_via_launch_run(Config, StartPeerOpts) -> {ok, Client, Node} when
    Config :: ct_suite:ct_config(),
    StartPeerOpts :: #{env => #{binary() => binary()}},
    Client :: client(),
    Node :: node().
start_session_via_launch_run(Config, StartPeerOpts) ->
    {ok, Client} = start_test_client(Config),

    AdapterID = atom_to_binary(?MODULE),
    #{success := true} = edb_dap_test_client:initialize(Client, #{
        adapterID => AdapterID
    }),

    Node = edb_test_support:random_node(~"debuggee"),
    [NodeName, _NodeHost] = string:split(atom_to_list(Node), "@"),

    Cookie =
        case erlang:get_cookie() of
            nocookie -> nocookie;
            C -> C
        end,

    Erl =
        case os:find_executable("erl") of
            false -> error(erl_not_found);
            Path -> list_to_binary(Path)
        end,

    Cwd = edb_test_support:random_srcdir(Config),

    CookieArgs =
        case Cookie of
            nocookie -> [];
            _ -> [~"-setcookie", atom_to_binary(Cookie)]
        end,
    RunArgs =
        [Erl, ~"-sname", list_to_binary(NodeName)] ++
            CookieArgs ++
            [~"-connect_all", ~"false", ~"+S2", ~"+Q65535"],

    UserEnv = maps:get(env, StartPeerOpts, #{}),
    Run0 = #{cwd => Cwd, args => RunArgs},
    Run1 =
        case map_size(UserEnv) of
            0 -> Run0;
            _ -> Run0#{env => UserEnv}
        end,

    #{success := true} = edb_dap_test_client:launch(Client, #{
        run => Run1,
        config => #{nameDomain => shortnames, timeout => 20}
    }),

    {ok, [#{event := ~"initialized"}]} = edb_dap_test_client:wait_for_event(~"initialized", Client),

    {ok, Client, Node}.

-spec configure(Client, [BreakpointSpec]) -> ok when
    Client :: client(),
    BreakpointSpec :: {ModulePath, Lines},
    ModulePath :: binary(),
    Lines :: [{line, pos_integer()}].
configure(Client, BreakpointSpecs) ->
    [
        ok = set_breakpoints(Client, ModPath, [Line || {line, Line} <- Lines])
     || {ModPath, Lines} <- BreakpointSpecs
    ],
    #{success := true} = edb_dap_test_client:configuration_done(Client),
    ok.

-spec set_breakpoints(Client, FilePath, Lines) -> ok when
    Client :: client(),
    FilePath :: binary(),
    Lines :: [pos_integer()].
set_breakpoints(Client, FilePath, Lines) ->
    SetBpsResponse = edb_dap_test_client:set_breakpoints(Client, #{
        source => #{path => FilePath},
        breakpoints => [#{line => Line} || Line <- Lines]
    }),
    ExpectedBpsSet = [#{line => Line, verified => true} || Line <- Lines],
    ?assertMatch(
        #{
            type := response,
            success := true,
            body := #{breakpoints := ExpectedBpsSet}
        },
        SetBpsResponse
    ),
    ok.

-spec spawn_and_wait_for_bp(Client, Peer, {M, F, Args}) -> {ok, ThreadId, StackFrames} when
    Client :: client(),
    Peer :: peer(),
    M :: module(),
    F :: atom(),
    Args :: [term()],
    ThreadId :: integer(),
    StackFrames :: [edb_dap_request_stack_trace:stack_frame()].
spawn_and_wait_for_bp(Client, Peer, {M, F, Args}) ->
    erlang:spawn(fun() -> peer:call(Peer, M, F, Args) end),
    wait_for_bp(Client).

-spec wait_for_bp(Client) -> {ok, ThreadId, StackFrames} when
    Client :: client(),
    ThreadId :: integer(),
    StackFrames :: [edb_dap_request_stack_trace:stack_frame()].
wait_for_bp(Client) ->
    {ok, [StoppedEvent]} = edb_dap_test_client:wait_for_event(~"stopped", Client),
    ThreadId =
        case StoppedEvent of
            #{
                event := ~"stopped",
                body := #{
                    reason := ~"breakpoint",
                    preserveFocusHint := false,
                    threadId := ThreadId_,
                    allThreadsStopped := true
                }
            } when is_integer(ThreadId_) ->
                ThreadId_;
            UnexpectedStopped ->
                error({unexpected_stopped_event, UnexpectedStopped})
        end,
    case edb_dap_test_client:stack_trace(Client, #{threadId => ThreadId}) of
        #{
            type := response,
            success := true,
            body := #{stackFrames := StackFrames = _}
        } ->
            {ok, ThreadId, StackFrames};
        UnexpectedStackTrace ->
            error({unexpected_stack_trace, UnexpectedStackTrace})
    end.

-spec get_stack_trace(Client, ThreadId) -> Frames when
    Client :: client(),
    ThreadId :: integer(),
    Frames :: [edb_dap_request_stack_trace:stack_frame()].
get_stack_trace(Client, ThreadId) ->
    case edb_dap_test_client:stack_trace(Client, #{threadId => ThreadId}) of
        #{type := response, success := true, body := #{stackFrames := StackFrames}} ->
            StackFrames
    end.

-spec get_scopes(Client, FrameId) -> #{ScopeName => Scope} when
    Client :: client(),
    FrameId :: integer(),
    ScopeName :: binary(),
    Scope :: edb_dap_request_scopes:scope().
get_scopes(Client, FrameId) ->
    case edb_dap_test_client:scopes(Client, #{frameId => FrameId}) of
        #{
            command := ~"scopes",
            type := response,
            success := true,
            body := #{scopes := Scopes}
        } ->
            #{ScopeName => Scope || Scope = #{name := ScopeName} <- Scopes}
    end.

-spec get_variables(Client, VarRef) -> #{VarName => VarInfo} when
    Client :: client(),
    VarRef :: integer(),
    VarName :: binary(),
    VarInfo :: edb_dap_request_variables:variable().
get_variables(Client, VarRef) ->
    case edb_dap_test_client:variables(Client, #{variablesReference => VarRef}) of
        #{
            command := ~"variables",
            type := response,
            success := true,
            body := #{variables := Vars}
        } ->
            #{VarName => Var || Var = #{name := VarName} <- Vars}
    end.

-spec get_top_frame(Client, ThreadId) -> TopFrame when
    Client :: client(),
    ThreadId :: integer(),
    TopFrame :: #{name := binary(), line := pos_integer(), vars := #{binary() => binary()}}.
get_top_frame(Client, ThreadId) ->
    [TopFrame | _] = get_stack_trace(Client, ThreadId),
    #{id := FrameId, name := Name, line := Line} = TopFrame,
    #{~"Locals" := #{variablesReference := VarRef}} = get_scopes(Client, FrameId),
    Locals = get_variables(Client, VarRef),
    #{
        name => Name,
        line => Line,
        vars => #{Var => Val || Var := #{value := Val} <- Locals}
    }.
