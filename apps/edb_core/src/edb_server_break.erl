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
%% % @format

-module(edb_server_break).

-oncall("whatsapp_server_devx").

-moduledoc false.
-compile(warn_missing_spec_all).

% Creation
-export([create/0]).

% User-breakpoints manipulation
-export([add_user_breakpoint/2, add_user_breakpoints/2]).
-export([get_user_breakpoints/1, get_user_breakpoints/2]).
-export([clear_user_breakpoint/2, clear_user_breakpoints/2, clear_user_breakpoints/3]).
-export([clear_all_breakpoints/1]).
-export([get_user_breakpoints_hit/1, get_user_breakpoint_hit/2]).
-export([reapply_breakpoints/2]).

% Stepping
-export([prepare_for_stepping/3]).
-export([prepare_for_stepping_in/2]).

% Execution control
-export([is_process_trapped/2]).
-export([register_breakpoint_event/5]).
-export([resume_processes/2]).

% Module substitutes
-export([add_module_substitute/4, remove_module_substitute/2]).
-export([from_vm_module/2]).
-export([get_vm_module_source/2]).

%% --------------------------------------------------------------------
%% Types
%% --------------------------------------------------------------------

-export_type([breakpoints/0, vm_module/0]).

-type line() :: edb:line().

-type user_line_breakpoint() :: {module(), line()}.
-type user_function_breakpoint() :: mfa().
-type user_breakpoint() :: user_line_breakpoint() | user_function_breakpoint().

-type vm_module() :: {vm_module, module()}.
-type substitute_info() :: #{
    substitute => vm_module(),
    added_frames => [mfa()],
    original_sources => file:filename() | undefined
}.
-type further_substitute_info() :: #{
    substitute => vm_module(),
    added_frames => [mfa()]
}.

-type add_vm_breakpoint_error() ::
    unsupported
    | {unsupported, vm_module()}
    | {unsupported, Line :: line()}
    | {badkey, vm_module()}
    | {badkey, Line :: line()}
    | timeout_loading_module.

-record(breakpoints, {
    %% TODO(T198738599): we should somehow keep track of the identity
    %% of the module instance on which the breakpoint
    %% was set? The general problem is that right now when
    %% a module is reloaded, breakpoints remain on the old
    %% version of the code (until purged) and will not exist
    %% on the new version (lines could have changed, so seems
    %% right). We need some way to be aware/handle this.

    %% User-breakpoints that have been hit
    user_bps_hit :: #{pid() => edb:breakpoint_info()},

    %% Callbacks to resume processes that hit a VM breakpoint
    resume_actions :: #{pid() => fun(() -> ok)},

    %% Sets of reasons why VM breakpoints were set on each locations
    vm_breakpoints :: vm_breakpoints(),

    substituted_modules :: #{module() => substitute_info()},

    further_substituted_modules :: #{vm_module() => further_substitute_info()},

    % The inverse of `substituted_modules` and `further_substituted_modules`
    substituted_modules_reverse :: #{vm_module() => module() | vm_module()}
}).

-opaque breakpoints() :: #breakpoints{}.

%% --------------------------------------------------------------------
%% Creation
%% --------------------------------------------------------------------

-spec create() -> breakpoints().
create() ->
    #breakpoints{
        user_bps_hit = #{},
        resume_actions = #{},
        vm_breakpoints = #{},
        substituted_modules = #{},
        further_substituted_modules = #{},
        substituted_modules_reverse = #{}
    }.

%% --------------------------------------------------------------------
%% User breakpoints manipulation
%% --------------------------------------------------------------------
-spec add_user_breakpoint
    (user_line_breakpoint(), breakpoints()) ->
        {ok, breakpoints()} | {error, edb:add_breakpoint_error()};
    (user_function_breakpoint(), breakpoints()) ->
        {ok, breakpoints()} | {error, edb:add_function_breakpoint_error()}.
add_user_breakpoint({Module, Line}, Breakpoints0) ->
    VmModule = to_vm_module(Module, Breakpoints0),
    case try_ensure_module_loaded(VmModule) of
        ok ->
            case add_vm_breakpoint(VmModule, Line, {line_breakpoint, []}, Breakpoints0) of
                {ok, _} = OkResult -> OkResult;
                {error, Reason} -> {error, from_add_vm_breakpoint_error(Reason, Breakpoints0)}
            end;
        {error, timeout} ->
            {error, timeout_loading_module};
        {error, _} ->
            {error, {badkey, Module}}
    end;
add_user_breakpoint(MFA = {Module, Fun, Arity}, Breakpoints0) ->
    VmModule = to_vm_module(Module, Breakpoints0),
    case try_ensure_module_loaded(VmModule) of
        ok ->
            case edb_server_code:first_line_of_fun_clauses(Module, Fun, Arity) of
                {error, module_not_loaded} ->
                    {error, {badkey, MFA}};
                {error, no_abstract_code} ->
                    {error, no_abstract_code};
                {error, function_not_found} ->
                    {error, {badkey, MFA}};
                {ok, Lines} ->
                    ReasonItem = {fun_breakpoint, MFA},
                    case add_vm_breakpoints_or_rollback(VmModule, Lines, ReasonItem, Breakpoints0) of
                        {ok, _} = OkResult -> OkResult;
                        failed -> {error, {unsupported, Module}}
                    end
            end;
        {error, timeout} ->
            {error, timeout_loading_module};
        {error, _} ->
            {error, {badkey, MFA}}
    end.

-spec add_user_breakpoints(DesiredBreakpoints, breakpoints()) -> {BreakpointResults, breakpoints()} when
    DesiredBreakpoints :: [user_breakpoint()],
    BreakpointResults :: [
        {user_line_breakpoint(), ok | {error, edb:add_breakpoint_error()}}
        | {user_function_breakpoint(), ok | {error, edb:add_function_breakpoint_error()}}
    ].
add_user_breakpoints(DesiredBreakpoints, Breakpoints0) ->
    lists:mapfoldl(
        fun(BreakpointDescription, AccBreakpointsIn) ->
            case add_user_breakpoint(BreakpointDescription, AccBreakpointsIn) of
                {ok, AccBreakpointsOut} -> {{BreakpointDescription, ok}, AccBreakpointsOut};
                {error, Error} -> {{BreakpointDescription, {error, Error}}, AccBreakpointsIn}
            end
        end,
        Breakpoints0,
        DesiredBreakpoints
    ).

-spec get_user_breakpoints(breakpoints()) -> #{module() => [edb:breakpoint_info()]}.
get_user_breakpoints(Breakpoints) ->
    VmBreakpoints = Breakpoints#breakpoints.vm_breakpoints,
    #{
        Mod => BpInfoList
     || VmMod := ReasonsPerLine <- VmBreakpoints,
        Mod <- [from_vm_module(VmMod, Breakpoints)],
        BpInfoList <- [breakpoint_info_list(Mod, ReasonsPerLine)],
        BpInfoList /= []
    }.

-spec get_user_breakpoints(module(), breakpoints()) -> [edb:breakpoint_info()].
get_user_breakpoints(Module, Breakpoints) ->
    VmModule = to_vm_module(Module, Breakpoints),
    ReasonsPerLine = maps:get(VmModule, Breakpoints#breakpoints.vm_breakpoints, #{}),
    breakpoint_info_list(Module, ReasonsPerLine).

-spec breakpoint_info_list(Module, ReasonsPerLine) -> [edb:breakpoint_info()] when
    Module :: module(),
    ReasonsPerLine :: #{line() => vm_breakpoint_reasons()}.
breakpoint_info_list(Module, ReasonsPerLine) ->
    LineBreakpoints = [
        #{type => line, module => Module, line => Line}
     || Line := #{line_breakpoint := _} <- maps:iterator(ReasonsPerLine, ordered)
    ],

    FunBreakpointsMFAs = #{MFA => [] || _Line := #{fun_breakpoint := MFA} <- ReasonsPerLine},
    FunBreakpoints = [
        #{type => function, module => Module, function => MFA}
     || MFA := _ <- maps:iterator(FunBreakpointsMFAs, ordered)
    ],

    FunBreakpoints ++ LineBreakpoints.

-spec clear_user_breakpoint(UserBreakpoint, breakpoints()) ->
    {ok, removed | vanished, breakpoints()} | {error, not_found}
when
    UserBreakpoint :: user_breakpoint().
clear_user_breakpoint({Module, Line}, Breakpoints0) ->
    VmModule = to_vm_module(Module, Breakpoints0),
    case remove_vm_breakpoint(VmModule, Line, line_breakpoint, Breakpoints0) of
        {ok, DeletionResult, Breakpoints1} ->
            {ok, DeletionResult, Breakpoints1};
        {error, unknown_vm_breakpoint} ->
            {error, not_found}
    end;
clear_user_breakpoint(MFA = {Module, _, _}, Breakpoints0) ->
    VmModule = to_vm_module(Module, Breakpoints0),
    case Breakpoints0#breakpoints.vm_breakpoints of
        #{VmModule := ReasonsPerLine} ->
            case [Line || Line := #{fun_breakpoint := Fun} <- ReasonsPerLine, Fun =:= MFA] of
                [] ->
                    {error, not_found};
                Lines ->
                    {Result, Breakpoints1} = lists:foldl(
                        fun(Line, {Result, AccBreakpoints0}) ->
                            case remove_vm_breakpoint(VmModule, Line, fun_breakpoint, AccBreakpoints0) of
                                {ok, vanished, AccBreakpoints1} ->
                                    {vanished, AccBreakpoints1};
                                {ok, removed, AccBreakpoints1} ->
                                    {Result, AccBreakpoints1};
                                {error, unknown_vm_breakpoint} ->
                                    edb_server:invariant_violation(unexpected_bp_not_found)
                            end
                        end,
                        {removed, Breakpoints0},
                        Lines
                    ),
                    {ok, Result, Breakpoints1}
            end;
        _ ->
            {error, not_found}
    end.

-spec clear_user_breakpoints(Module, Types, breakpoints()) -> {ok, breakpoints()} when
    Module :: module(),
    Types :: #{line := boolean(), function := boolean()}.
clear_user_breakpoints(Module, Types, Breakpoints0) ->
    ClearLineBps = maps:get(line, Types),
    ClearFunctionBps = maps:get(function, Types),

    Breakpoints1 = lists:foldl(
        fun
            (#{type := line, line := Line}, AccBreakpointsIn) when ClearLineBps ->
                case clear_user_breakpoint({Module, Line}, AccBreakpointsIn) of
                    {ok, _RemovedOrVanished, AccBreakpointsOut} -> AccBreakpointsOut;
                    % A breakpoint line taken from the list cannot be not_found
                    {error, not_found} -> edb_server:invariant_violation(unexpected_bp_not_found)
                end;
            (#{type := function, function := MFA}, AccBreakpointsIn) when ClearFunctionBps ->
                case clear_user_breakpoint(MFA, AccBreakpointsIn) of
                    {ok, _RemovedOrVanished, AccBreakpointsOut} -> AccBreakpointsOut;
                    % A breakpoint line taken from the list cannot be not_found
                    {error, not_found} -> edb_server:invariant_violation(unexpected_bp_not_found)
                end;
            (_, AccBreakpointsIn) ->
                AccBreakpointsIn
        end,
        Breakpoints0,
        get_user_breakpoints(Module, Breakpoints0)
    ),
    {ok, Breakpoints1}.

-spec clear_user_breakpoints(Types, breakpoints()) -> {ok, breakpoints()} when
    Types :: #{line := boolean(), function := boolean()}.
clear_user_breakpoints(Types, Breakpoints0) ->
    ModulesWithBreakpoints = [
        from_vm_module(VmMod, Breakpoints0)
     || VmMod := _ <- Breakpoints0#breakpoints.vm_breakpoints
    ],
    Breakpoints1 = lists:foldl(
        fun(Module, AccBreakpoints0) ->
            {ok, AccBreapoints1} = clear_user_breakpoints(Module, Types, AccBreakpoints0),
            AccBreapoints1
        end,
        Breakpoints0,
        ModulesWithBreakpoints
    ),
    {ok, Breakpoints1}.

-spec clear_all_breakpoints(breakpoints()) -> {ok, breakpoints()}.
clear_all_breakpoints(Breakpoints0) ->
    [
        vm_unset_breakpoint(VmMod, Line)
     || VmMod := Lines <- Breakpoints0#breakpoints.vm_breakpoints, Line <- maps:keys(Lines)
    ],
    Breakpoints1 = Breakpoints0#breakpoints{vm_breakpoints = #{}},
    {ok, Breakpoints1}.

-spec get_user_breakpoints_hit(breakpoints()) -> #{pid() => edb:breakpoint_info()}.
get_user_breakpoints_hit(Breakpoints) ->
    Breakpoints#breakpoints.user_bps_hit.

-spec get_user_breakpoint_hit(pid(), breakpoints()) -> {ok, edb:breakpoint_info()} | no_breakpoint_hit.
get_user_breakpoint_hit(Pid, Breakpoints) ->
    case Breakpoints#breakpoints.user_bps_hit of
        #{Pid := BpInfo} ->
            {ok, BpInfo};
        #{} ->
            no_breakpoint_hit
    end.

%% --------------------------------------------------------------------
%% Stepping
%% --------------------------------------------------------------------

-spec prepare_for_stepping(StepType, Pid, breakpoints()) -> {ok, breakpoints()} | {error, Error} when
    StepType :: step_over | step_out,
    Pid :: pid(),
    Error :: edb:step_error().
prepare_for_stepping(StepType, Pid, Breakpoints0) ->
    case edb_server_stack_frames:raw_user_stack_frames(Pid) of
        not_paused ->
            {error, not_paused};
        StackFrames when is_list(StackFrames) ->
            case StepType of
                step_over ->
                    RelevantFrames = StackFrames,
                    Types = [on_any_required, on_any | [on_exc_handler || _ <- tl(tl(RelevantFrames))]],
                    Addrs = call_stack_addrs(RelevantFrames),
                    add_steps_on_stack_frames(Pid, RelevantFrames, Addrs, Types, Breakpoints0);
                step_out ->
                    RelevantFrames = tl(StackFrames),
                    Types = [on_any_required | [on_exc_handler || _ <- tl(RelevantFrames)]],
                    Addrs = call_stack_addrs(RelevantFrames),
                    add_steps_on_stack_frames(Pid, RelevantFrames, Addrs, Types, Breakpoints0)
            end
    end.

-spec prepare_for_stepping_in(Pid, breakpoints()) -> {ok, breakpoints()} | {error, Error} when
    Pid :: pid(),
    Error :: edb:step_in_error().
prepare_for_stepping_in(Pid, Breakpoints0) ->
    case edb_server_stack_frames:raw_stack_frames(Pid) of
        not_paused ->
            {error, not_paused};
        FullRawFrames ->
            [TopFrame | _] = StackFrames = edb_server_stack_frames:user_frames_only(FullRawFrames),
            {TopFrameId, _, _} = TopFrame,
            Vars = fetch_local_vars(Pid, TopFrameId, FullRawFrames),
            case get_targets_for_step_in(Vars, TopFrame) of
                {error, _} = Error ->
                    Error;
                {ok, TargetMFAs} ->
                    {_, #{function := CurrentMFA}, _} = TopFrame,
                    Addrs = call_stack_addrs(StackFrames),

                    AddStepsOnStepInTargetsResult = lists:foldl(
                        fun
                            (_TargetMFA, {{error, _}, _BreakpointsN} = Error) ->
                                Error;
                            (TargetMFA, {ok, BreakpointsN}) ->
                                case add_steps_on_step_in_target(Pid, CurrentMFA, TargetMFA, Addrs, BreakpointsN) of
                                    {error, {cannot_breakpoint, erlang} = Error} ->
                                        case lists:search(fun({M, _, _}) -> M /= erlang end, TargetMFAs) of
                                            {value, _} ->
                                                % Corner-case: the compiler may inject implicit calls to functions in the erlang
                                                % module, like `erlang:'!'/2` or `erlang:error/1` and it may be that OTP is not
                                                % built with +beam_debug_info. Let's just ignore those failures
                                                {ok, BreakpointsN};
                                            false ->
                                                Error
                                        end;
                                    Error = {error, _} ->
                                        {Error, BreakpointsN};
                                    OkResult ->
                                        OkResult
                                end
                        end,
                        {ok, Breakpoints0},
                        TargetMFAs
                    ),
                    case AddStepsOnStepInTargetsResult of
                        {Error = {error, _}, Breakpoints1} ->
                            _Breakpoints2 = clear_steps(Pid, Breakpoints1),
                            Error;
                        {ok, Breakpoints1} ->
                            RelevantFrames = StackFrames,
                            Types = [on_exc_handler || _ <- RelevantFrames],
                            add_steps_on_stack_frames(Pid, RelevantFrames, Addrs, Types, Breakpoints1)
                    end
            end
    end.

-spec add_steps_on_step_in_target(Pid, CurrentMFA, TargetMFA, Addrs, breakpoints()) ->
    {ok, breakpoints()} | {error, edb:step_in_error()}
when
    Pid :: pid(),
    CurrentMFA :: mfa(),
    TargetMFA :: mfa(),
    Addrs :: call_stack_addrs().
add_steps_on_step_in_target(Pid, CurrentMFA, TargetMFA, Addrs, Breakpoints0) ->
    {Mod, Fun, Arity} = TargetMFA,
    case try_ensure_module_loaded({vm_module, Mod}) of
        {error, timeout} ->
            {error, {call_target, {timeout_loading_module, Mod}}};
        {error, _} ->
            {error, {call_target, {module_not_found, Mod}}};
        ok ->
            case erl_debugger:breakpoints(Mod, Fun, Arity) of
                {error, {badkey, Mod}} ->
                    % Mod deleted concurrently?
                    {error, {cannot_breakpoint, Mod}};
                {error, {badkey, {Fun, Arity}}} ->
                    {error, {call_target, {function_not_found, TargetMFA}}};
                {ok, _} ->
                    ExtraFrames = maybe_substituted_module_extra_frames(Mod, Breakpoints0),
                    BasePatterns = [
                        % Base pattern for non-tail-calls
                        ExtraFrames ++ [CurrentMFA | tl(Addrs)],

                        % Base pattern for tail-calls
                        ExtraFrames ++ tl(Addrs)
                    ],
                    case add_steps_on_function(Pid, TargetMFA, BasePatterns, Breakpoints0) of
                        no_breakpoint_set ->
                            {error, {cannot_breakpoint, Mod}};
                        Result ->
                            Result
                    end
            end
    end.

-spec maybe_substituted_module_extra_frames(module(), breakpoints()) -> [mfa()].
maybe_substituted_module_extra_frames(Mod, Breakpoints) ->
    #breakpoints{substituted_modules = SubstitutedModules} = Breakpoints,
    case SubstitutedModules of
        #{Mod := #{added_frames := Frames, substitute := SubstituteMod}} ->
            get_further_frames_to_add(SubstituteMod, Breakpoints, [Frames]);
        #{} ->
            get_further_frames_to_add({vm_module, Mod}, Breakpoints, [])
    end.

-spec get_further_frames_to_add(vm_module(), breakpoints(), [[mfa()]]) -> [mfa()].
get_further_frames_to_add(SubstituteMod, Breakpoints, Acc) ->
    #breakpoints{further_substituted_modules = FurtherSubstitutes} = Breakpoints,
    case FurtherSubstitutes of
        #{SubstituteMod := #{added_frames := Frames, substitute := FurtherSubstituteMod}} ->
            get_further_frames_to_add(FurtherSubstituteMod, Breakpoints, [Frames | Acc]);
        #{} ->
            lists:flatten(Acc)
    end.

-spec add_steps_on_stack_frames(Pid, Frames, FrameAddrs, Types, breakpoints()) ->
    {ok, breakpoints()} | {error, Error}
when
    Pid :: pid(),
    FrameAddrs :: call_stack_addrs(),
    Frames :: [erl_debugger:stack_frame()],
    Types :: [on_any_required | on_any | on_exc_handler],
    Error :: {cannot_breakpoint, module()}.
add_steps_on_stack_frames(
    Pid, [TopFrame | MoreFrames], FrameAddrs = [_ | MoreFrameAddrs], [Type | MoreTypes], Breakpoints0
) ->
    case add_steps_on_stack_frame(Pid, TopFrame, FrameAddrs, Type, Breakpoints0) of
        {ok, Breakpoints1} ->
            add_steps_on_stack_frames(Pid, MoreFrames, MoreFrameAddrs, MoreTypes, Breakpoints1);
        no_breakpoint_set when Type =:= on_any_required ->
            %% We cannot claim success if no breakpoints were added
            {_, #{function := {Module, _, _}}, _} = TopFrame,
            {error, {cannot_breakpoint, Module}};
        skipped when Type =:= on_any_required ->
            edb_server:invariant_violation(stepping_from_unbreakable_frame);
        Failure when Failure =:= skipped; Failure =:= no_breakpoint_set ->
            add_steps_on_stack_frames(Pid, MoreFrames, MoreFrameAddrs, MoreTypes, Breakpoints0)
    end;
add_steps_on_stack_frames(_Pid, [], [], [], Breakpoints) ->
    {ok, Breakpoints}.

-spec add_steps_on_stack_frame(Pid, TopFrame, FrameAddrs, Type, breakpoints()) ->
    {ok, breakpoints()} | no_breakpoint_set | skipped
when
    Pid :: pid(),
    TopFrame :: erl_debugger:stack_frame(),
    FrameAddrs :: call_stack_addrs(),
    Type :: on_any_required | on_any | on_exc_handler.
add_steps_on_stack_frame(Pid, Frame = {_, #{function := MFA, line := Line}, _}, FrameAddrs, Type, Breakpoints) when
    is_tuple(MFA), is_integer(Line)
->
    ShouldSkip = Type =:= on_exc_handler andalso not edb_server_stack_frames:has_exception_handler(Frame),
    case ShouldSkip of
        true ->
            skipped;
        false ->
            BasePatterns = [tl(FrameAddrs)],
            add_steps_on_function(Pid, MFA, BasePatterns, Breakpoints)
    end;
add_steps_on_stack_frame(_Pid, _Addrs, _TopFrame, _Type, _Breakpoints) ->
    % no line-number information or not a user function
    skipped.

-spec add_steps_on_function(Pid, MFA, BasePatterns, breakpoints()) ->
    {ok, breakpoints()} | no_breakpoint_set
when
    Pid :: pid(),
    MFA :: mfa(),
    BasePatterns :: [call_stack_pattern()].
add_steps_on_function(Pid, MFA, BasePatterns, Breakpoints0) ->
    {Module, Fun, Arity} = MFA,
    {vm_module, VmModule} = to_vm_module(Module, Breakpoints0),
    case erl_debugger:breakpoints(VmModule, Fun, Arity) of
        {error, {badkey, _}} ->
            no_breakpoint_set;
        {ok, BreakableLines} ->
            Patterns = [[{VmModule, Fun, Arity} | BasePattern] || BasePattern <- BasePatterns],

            {Breakpoints1, SomeBreakpointSet} = maps:fold(
                fun(Line1, _, Acc0 = {AccBreakpoints0, _}) ->
                    case add_step(Pid, Patterns, {vm_module, VmModule}, Line1, AccBreakpoints0) of
                        no_breakpoint_set ->
                            Acc0;
                        {ok, AccBreakpoints1} ->
                            {AccBreakpoints1, true}
                    end
                end,
                {Breakpoints0, false},
                BreakableLines
            ),

            case SomeBreakpointSet of
                true -> {ok, Breakpoints1};
                false -> no_breakpoint_set
            end
    end.

-spec add_step(Pid, Patterns, VmModule, Line, breakpoints()) -> {ok, breakpoints()} | no_breakpoint_set when
    Pid :: pid(),
    Patterns :: [call_stack_pattern()],
    VmModule :: vm_module(),
    Line :: line().
add_step(Pid, Patterns, VmModule, Line, Breakpoints0) ->
    %% TODO(T233850146): Corner case - Sometimes we want to add a stepping breakpoint to the old (non-substitute)
    %% version of a module. In this case, the semantics of Erlang will call fun() in the old version of
    %% the module, and the breakpoint should be set in the old version, so we need to add a way to
    %% do this in the VM.
    Patterns1 = maps:from_keys(Patterns, []),
    case add_vm_breakpoint(VmModule, Line, {{step, Pid}, Patterns1}, Breakpoints0) of
        {ok, Breakpoints1} ->
            {ok, Breakpoints1};
        {error, _} ->
            % This is not a line where we can set a breakpoint.
            no_breakpoint_set
    end.

%% erlfmt:ignore % @oss-only
-dialyzer({no_match, [get_targets_for_step_in/2]}). % @oss-only
-spec get_targets_for_step_in(Vars, TopFrame) ->
    {ok, nonempty_list(mfa())} | {error, edb:step_in_error()}
when
    Vars :: #{binary() => edb:value()},
    TopFrame :: erl_debugger:stack_frame().
get_targets_for_step_in(Vars, {_TopFrameId, #{function := {M, _, _}, line := Line}, _}) when
    is_integer(Line)
->
    case edb_server_code:get_debug_info(M, Line) of
        {error, not_found} ->
            {error, {call_target, {module_not_found, M}}};
        {error, line_not_found} ->
            {error, {call_target, not_found}};
        {error, no_debug_info} ->
            {error, {cannot_breakpoint, M}};
        {ok, #{calls := Calls0}} ->
            Calls1 = lists:filtermap(fun(Target) -> try_resolve_mfa(Vars, {vm_module, M}, Target) end, Calls0),
            case Calls1 of
                [] -> {error, {call_target, not_found}};
                _ -> {ok, Calls1}
            end
    end;
get_targets_for_step_in(_Vars, _TopFrame) ->
    edb_server:invariant_violation(stepping_from_unbreakable_frame).

-spec fetch_local_vars(Pid, TopFrameId, FullRawFrames) -> Vars when
    Pid :: pid(),
    TopFrameId :: edb:frame_id(),
    FullRawFrames :: [erl_debugger:stack_frame()],
    Vars :: #{binary() => edb:value()}.
fetch_local_vars(Pid, TopFrameId, FullRawFrames) ->
    MaxTermSize = 16384,
    Opts = #{resolve_local_vars => true},
    Result = edb_server_stack_frames:stack_frame_vars(Pid, TopFrameId, MaxTermSize, FullRawFrames, Opts),
    case Result of
        {ok, #{vars := Vars}} -> Vars;
        {ok, _} -> #{};
        undefined -> #{}
    end.

-spec try_resolve_mfa(Vars, VmMod, Target) -> false | {true, mfa()} when
    Vars :: #{binary() => edb:value()},
    VmMod :: vm_module(),
    Target :: edb_server_code:call_target().
try_resolve_mfa(_Vars, _VmMod, MFA = {M, F, A}) when is_atom(M), is_atom(F), is_integer(A) ->
    {true, MFA};
try_resolve_mfa(_Vars, {vm_module, M}, {F, A}) when is_atom(F), is_integer(A) ->
    {true, {M, F, A}};
try_resolve_mfa(Vars, VmMod, {Mv, F, A}) when is_binary(Mv), is_integer(A) ->
    case lookup_atom_var(Mv, Vars) of
        {ok, M} -> try_resolve_mfa(Vars, VmMod, {M, F, A});
        error -> false
    end;
try_resolve_mfa(Vars, VmMod, {M, Fv, A}) when is_atom(M), is_binary(Fv), is_integer(A) ->
    case lookup_atom_var(Fv, Vars) of
        {ok, F} -> try_resolve_mfa(Vars, VmMod, {M, F, A});
        error -> false
    end;
try_resolve_mfa(Vars, _VmMod, Fv) when is_binary(Fv) ->
    case Vars of
        #{Fv := {value, FunVal}} when is_function(FunVal) ->
            try erlang:fun_info_mfa(FunVal) of
                {M, F, A} -> {true, {M, F, A}}
            catch
                _:_ -> false
            end;
        #{} ->
            false
    end;
try_resolve_mfa(_Vars, _VmMod, _Target) ->
    false.

-spec lookup_atom_var(VarName, Vars) -> {ok, atom()} | error when
    VarName :: binary(),
    Vars :: #{binary() => edb:value()}.
lookup_atom_var(VarName, Vars) ->
    case Vars of
        #{VarName := {value, V}} when is_atom(V) ->
            {ok, V};
        #{} ->
            error
    end.

%% --------------------------------------------------------------------
%% Execution control
%% --------------------------------------------------------------------

-doc """
Returns true if the given process is either on a user-breakpoint or a step-breakpoint.
Equivalently, returns true if the given process is on a VM breakpoint.
""".
-spec is_process_trapped(Pid, Breakpoints) -> boolean() when
    Pid :: pid(),
    Breakpoints :: breakpoints().
is_process_trapped(Pid, Breakpoints) ->
    #breakpoints{resume_actions = ResumeActions} = Breakpoints,
    maps:is_key(Pid, ResumeActions).

-spec register_breakpoint_event(ActualModule, Line, Pid, Resume, Breakpoints) ->
    {suspend, Reason, breakpoints()} | resume
when
    Breakpoints :: breakpoints(),
    ActualModule :: module(),
    Line :: integer(),
    Pid :: pid(),
    Resume :: fun(() -> ok),
    Reason :: {user_line_breakpoint, module()} | {user_fun_breakpoint, mfa()} | step.
register_breakpoint_event(BpModule, Line, Pid, Resume, Breakpoints0) ->
    VmModule = {vm_module, BpModule},
    case should_be_suspended(VmModule, Line, Pid, Breakpoints0) of
        {true, Reason} ->
            %% Relevant breakpoint hit. Register it, clear steps in both cases and suspend.
            Breakpoints1 = register_resume_action(Pid, Resume, Breakpoints0),
            Breakpoints2 =
                case Reason of
                    step ->
                        Breakpoints1;
                    {user_line_breakpoint, Module} ->
                        register_user_breakpoint_hit({Module, Line}, Pid, Breakpoints1);
                    {user_fun_breakpoint, MFA} ->
                        register_user_breakpoint_hit(MFA, Pid, Breakpoints1)
                end,
            {ok, Breakpoints3} = clear_steps(Pid, Breakpoints2),
            {suspend, Reason, Breakpoints3};
        false ->
            resume
    end.

-spec should_be_suspended(vm_module(), line(), pid(), breakpoints()) -> {true, Reason} | false when
    Reason :: {user_line_breakpoint, module()} | {user_fun_breakpoint, mfa()} | step.
should_be_suspended(VmModule, Line, Pid, Breakpoints) ->
    case Breakpoints#breakpoints.vm_breakpoints of
        #{VmModule := #{Line := #{fun_breakpoint := MFA}}} ->
            % Prioritize function-breakpoints over a line-breakpoint on first line of
            % the clause, as conceptually you first enter the function
            {true, {user_fun_breakpoint, MFA}};
        #{VmModule := #{Line := #{line_breakpoint := []}}} ->
            Module = from_vm_module(VmModule, Breakpoints),
            {true, {user_line_breakpoint, Module}};
        #{VmModule := #{Line := #{{step, Pid} := Patterns}}} when is_map(Patterns) ->
            % We need stack-frames, and these require the process to be suspended
            case edb_server_process:try_suspend_process(Pid) of
                true ->
                    case edb_server_stack_frames:raw_user_stack_frames(Pid) of
                        not_paused ->
                            edb_server:invariant_violation(not_paused_right_after_suspending);
                        StackFrames when is_list(StackFrames) ->
                            ShouldSuspend = lists:any(
                                fun(Pattern) -> call_stack_matches(Pattern, StackFrames) end,
                                maps:keys(Patterns)
                            ),
                            case ShouldSuspend of
                                true ->
                                    %% This is a step breakpoint for the current process.
                                    %% Caller expects this process to be suspended, in this case
                                    {true, step};
                                _ ->
                                    edb_server_process:try_resume_process(Pid),
                                    false
                            end
                    end;
                false ->
                    % Process was concurrently killed, etc
                    false
            end;
        _ ->
            false
    end.

-spec register_resume_action(Pid, Resume, Breakpoints) -> Breakpoints when
    Breakpoints :: breakpoints(),
    Pid :: pid(),
    Resume :: fun(() -> ok).
register_resume_action(Pid, Resume, Breakpoints) ->
    #breakpoints{resume_actions = ResumeActions} = Breakpoints,
    ResumeActions1 = ResumeActions#{Pid => Resume},
    Breakpoints#breakpoints{resume_actions = ResumeActions1}.

-spec register_user_breakpoint_hit(UserBreakpoint, Pid, Breakpoints) -> breakpoints() when
    UserBreakpoint :: user_breakpoint(),
    Pid :: pid(),
    Breakpoints :: breakpoints().
register_user_breakpoint_hit({Module, Line}, Pid, Breakpoints) ->
    #breakpoints{user_bps_hit = UserBpsHit} = Breakpoints,
    NewBPHit = #{type => line, module => Module, line => Line},
    UserBpsHit1 = UserBpsHit#{Pid => NewBPHit},
    Breakpoints#breakpoints{user_bps_hit = UserBpsHit1};
register_user_breakpoint_hit(MFA = {Module, _, _}, Pid, Breakpoints) ->
    #breakpoints{user_bps_hit = UserBpsHit} = Breakpoints,
    NewBPHit = #{type => function, module => Module, function => MFA},
    UserBpsHit1 = UserBpsHit#{Pid => NewBPHit},
    Breakpoints#breakpoints{user_bps_hit = UserBpsHit1}.

-spec clear_steps(pid(), breakpoints()) -> {ok, breakpoints()}.
clear_steps(Pid, Breakpoints0) ->
    #breakpoints{vm_breakpoints = VmBreakpoints} = Breakpoints0,

    ModuleLines = [{VmModule, Line} || VmModule := Bps <- VmBreakpoints, Line := #{{step, Pid} := _} <- Bps],

    Breakpoints1 = lists:foldl(
        fun({Module, Line}, Accu) ->
            try_clear_step_in_vm(Pid, Module, Line, Accu)
        end,
        Breakpoints0,
        ModuleLines
    ),

    {ok, Breakpoints1}.

%% Try to clear one step breakpoint in the VM. If error happens, do nothing.
-spec try_clear_step_in_vm(pid(), vm_module(), line(), breakpoints()) -> breakpoints().
try_clear_step_in_vm(Pid, VmModule, Line, Breakpoints0) ->
    case remove_vm_breakpoint(VmModule, Line, {step, Pid}, Breakpoints0) of
        {ok, _, Breakpoints1} -> Breakpoints1;
        {error, unknown_vm_breakpoint} -> Breakpoints0
    end.

-spec resume_processes(all | edb_server_sets:set(pid()), breakpoints()) -> breakpoints().
resume_processes(ToResume, Breakpoints) ->
    #breakpoints{user_bps_hit = UserBpsHit, resume_actions = ResumeActions} = Breakpoints,

    {UserBpsHit1, ResumeActions1} =
        case ToResume of
            all ->
                [
                    ResumeProcThatHitBP()
                 || _ := ResumeProcThatHitBP <- ResumeActions
                ],

                {#{}, #{}};
            _ ->
                [
                    ResumeProcThatHitBP()
                 || ProcThatHitBP := ResumeProcThatHitBP <- ResumeActions,
                    edb_server_sets:is_element(ProcThatHitBP, ToResume)
                ],

                {
                    edb_server_sets:map_subtract_keys(UserBpsHit, ToResume),
                    edb_server_sets:map_subtract_keys(ResumeActions, ToResume)
                }
        end,

    Breakpoints#breakpoints{user_bps_hit = UserBpsHit1, resume_actions = ResumeActions1}.

%% --------------------------------------------------------------------
%% Helpers -- VM breakpoints
%% --------------------------------------------------------------------

% erlfmt:ignore-begin
-define(unbreakpointable_modules,
    % When stepping on processes that have these modules on their call-stack,
    % the overhead of having breakpoints on these is too high as too many processes
    % use them. Once we add native VM support for conditional breakpoints and the overhead
    % becomes low, we can remove these (T220510085)
    #{
        artillery_tracer => true, % fb-only
        gen_factory => true,  % fb-only
        wa_request_context => true, % fb-only

        gen_server => true,
        gen_statem => true
    }
).
% erlfmt:ignore-end

-spec add_vm_breakpoint(VmModule, Line, ReasonItem, Breakpoints0) ->
    {ok, Breakpoints1} | {error, add_vm_breakpoint_error()}
when
    VmModule :: vm_module(),
    Line :: line(),
    ReasonItem :: vm_breakpoint_reason_item(),
    Breakpoints0 :: breakpoints(),
    Breakpoints1 :: breakpoints().
add_vm_breakpoint(VmModule = {vm_module, Module}, _, _, _) when map_get(Module, ?unbreakpointable_modules) ->
    {error, {unsupported, VmModule}};
add_vm_breakpoint(VmModule, Line, ReasonItem, Breakpoints0) ->
    %% Register the new breakpoint reason at this location
    #breakpoints{vm_breakpoints = VmBreakpoints0} = Breakpoints0,
    VmBreakpoints1 = record_vm_breakpoint(VmModule, Line, ReasonItem, VmBreakpoints0),
    Breakpoints1 = Breakpoints0#breakpoints{vm_breakpoints = VmBreakpoints1},

    %% Set the VM breakpoint.
    %% We do this regardless of whether it was already set at this location
    %% because the module could have been reloaded in the meantime.
    case vm_set_breakpoint(VmModule, Line) of
        ok ->
            {ok, Breakpoints1};
        {error, Error} ->
            {error, Error}
    end.

-spec add_vm_breakpoints_or_rollback(VmModule, Lines, ReasonItem, Breakpoints0) -> {ok, Breakpoints1} | failed when
    VmModule :: vm_module(),
    Lines :: [line()],
    ReasonItem :: vm_breakpoint_reason_item(),
    Breakpoints0 :: breakpoints(),
    Breakpoints1 :: breakpoints().
add_vm_breakpoints_or_rollback(_VmModule, [], _ReasonItem, Breakpoints0) ->
    {ok, Breakpoints0};
add_vm_breakpoints_or_rollback(VmModule, [Line | Lines], ReasonItem, Breakpoints0) ->
    case add_vm_breakpoint(VmModule, Line, ReasonItem, Breakpoints0) of
        {ok, Breakpoints1} ->
            case add_vm_breakpoints_or_rollback(VmModule, Lines, ReasonItem, Breakpoints1) of
                {ok, _} = OkResult ->
                    OkResult;
                failed ->
                    vm_unset_breakpoint(VmModule, Line),
                    failed
            end;
        {error, _} ->
            failed
    end.

-spec remove_vm_breakpoint(VmModule, Line, Reason, Breakpoints0) ->
    {ok, removed | vanished, Breakpoints1} | {error, unknown_vm_breakpoint}
when
    VmModule :: vm_module(),
    Line :: line(),
    Reason :: vm_breakpoint_reason(),
    Breakpoints0 :: breakpoints(),
    Breakpoints1 :: breakpoints().
remove_vm_breakpoint(VmModule, Line, Reason, Breakpoints0) ->
    #breakpoints{vm_breakpoints = VmBreakpoints0} = Breakpoints0,
    case unrecord_vm_breakpoint(VmModule, Line, Reason, VmBreakpoints0) of
        not_found ->
            {error, unknown_vm_breakpoint};
        {ok, VmBreakpoints1} ->
            Breakpoints1 = Breakpoints0#breakpoints{vm_breakpoints = VmBreakpoints1},

            case VmBreakpoints1 of
                #{VmModule := #{Line := _}} ->
                    %% We still have reasons to keep the VM breakpoint around
                    {ok, removed, Breakpoints1};
                _ ->
                    %% We have removed the last reason to keep this VM breakpoint around, we unset it now
                    DeletionResult = vm_unset_breakpoint(VmModule, Line),
                    {ok, DeletionResult, Breakpoints1}
            end
    end.

%% Low-level VM breakpoint functions. Do not use directly (but through add/remove).

-spec vm_set_breakpoint(VmModule, Line) -> ok | {error, add_vm_breakpoint_error()} when
    VmModule :: vm_module(),
    Line :: line().
vm_set_breakpoint(VmModule, Line) ->
    {vm_module, Module} = VmModule,
    case erl_debugger:instrumentations() of
        #{line_breakpoint := true} ->
            case erl_debugger:breakpoint(Module, Line, true) of
                ok ->
                    ok;
                {error, Reason} ->
                    {error, to_add_vm_breakpoint_error(Reason)}
            end;
        _ ->
            {error, unsupported}
    end.

-spec vm_unset_breakpoint(VmModule, Line) -> removed | vanished when
    VmModule :: vm_module(),
    Line :: line().
vm_unset_breakpoint(VmModule, Line) ->
    {vm_module, Module} = VmModule,
    case erl_debugger:breakpoint(Module, Line, false) of
        ok ->
            %% Breakpoint has been successfully removed from the VM
            removed;
        {error, _} ->
            % Module with the breakpoint was unloaded or something? We don't
            % have enough info atm to understand what happened, so just acknowled
            % that it isn't set anymore
            vanished
    end.

-spec reapply_breakpoints(module(), breakpoints()) -> ok | {error, edb:add_breakpoint_error()}.
reapply_breakpoints(Module, Breakpoints0) ->
    VmModule = to_vm_module(Module, Breakpoints0),
    #breakpoints{vm_breakpoints = VmBreakpoints} = Breakpoints0,
    AllLines = maps:keys(maps:get(VmModule, VmBreakpoints, #{})),
    case reapply_breakpoints_with_rollback(VmModule, AllLines, []) of
        ok -> ok;
        {error, Reason} -> {error, from_add_vm_breakpoint_error(Reason, Breakpoints0)}
    end.

-spec reapply_breakpoints(SourceVmModule, TargetVmModule, breakpoints()) ->
    {ok, breakpoints()} | {error, add_vm_breakpoint_error()}
when
    SourceVmModule :: vm_module(),
    TargetVmModule :: vm_module().
reapply_breakpoints(SourceVmModule, TargetVmModule, Breakpoints0) ->
    #breakpoints{vm_breakpoints = VmBreakpoints} = Breakpoints0,
    AllLines = maps:keys(maps:get(SourceVmModule, VmBreakpoints, #{})),
    case reapply_breakpoints_with_rollback(TargetVmModule, AllLines, []) of
        ok ->
            Breakpoints1 = transfer_module_references(SourceVmModule, TargetVmModule, Breakpoints0),
            {ok, Breakpoints1};
        Error ->
            Error
    end.

-spec has_breakpoints(vm_module(), breakpoints()) -> boolean().
has_breakpoints(VmModule, Breakpoints0) ->
    #breakpoints{vm_breakpoints = VmBreakpoints} = Breakpoints0,
    maps:is_key(VmModule, VmBreakpoints).

-spec reapply_breakpoints_with_rollback(vm_module(), [line()], [line()]) ->
    ok | {error, add_vm_breakpoint_error()}.
reapply_breakpoints_with_rollback(_VmModule, [], _Applied) ->
    ok;
reapply_breakpoints_with_rollback(VmModule, [Line | Rest], Applied) ->
    case vm_set_breakpoint(VmModule, Line) of
        ok ->
            reapply_breakpoints_with_rollback(VmModule, Rest, [Line | Applied]);
        {error, _} = Error ->
            % Unset all previously applied breakpoints
            lists:foreach(
                fun(AppliedLine) ->
                    vm_unset_breakpoint(VmModule, AppliedLine)
                end,
                Applied
            ),
            Error
    end.

-spec transfer_module_references(SourceVmModule, TargetVmModule, Breakpoints0) -> Breakpoints1 when
    SourceVmModule :: vm_module(),
    TargetVmModule :: vm_module(),
    Breakpoints0 :: breakpoints(),
    Breakpoints1 :: breakpoints().
transfer_module_references(SourceVmModule, TargetVmModule, Breakpoints0) ->
    #breakpoints{
        vm_breakpoints = VmBreakpoints0
    } = Breakpoints0,

    VmBreakpoints1 =
        case VmBreakpoints0 of
            #{SourceVmModule := LineReasons} ->
                VmBreakpoints0#{TargetVmModule => LineReasons};
            #{} ->
                VmBreakpoints0
        end,

    Breakpoints0#breakpoints{
        vm_breakpoints = VmBreakpoints1
    }.

%%--------------------------------------------------------------------
%% Module substitutes
%%--------------------------------------------------------------------

-spec to_vm_module(Module, Breakpoints) -> vm_module() when
    Module :: module(),
    Breakpoints :: breakpoints().
to_vm_module(Module, Breakpoints) ->
    resolve_module_substitute(Module, Breakpoints).

-spec from_vm_module(VmModule, Breakpoints) -> module() when
    VmModule :: vm_module(),
    Breakpoints :: breakpoints().
from_vm_module(VmModule, Breakpoints) ->
    #breakpoints{substituted_modules_reverse = SubstitutedModulesReverse} = Breakpoints,
    case SubstitutedModulesReverse of
        #{VmModule := {vm_module, _} = PrevSubstitute} ->
            from_vm_module(PrevSubstitute, Breakpoints);
        #{VmModule := OrigModule} when is_atom(OrigModule) ->
            OrigModule;
        #{} ->
            {vm_module, Module} = VmModule,
            Module
    end.

-spec to_add_vm_breakpoint_error(edb:add_breakpoint_error()) -> add_vm_breakpoint_error().
to_add_vm_breakpoint_error({unsupported, Module}) when is_atom(Module) -> {unsupported, {vm_module, Module}};
to_add_vm_breakpoint_error({badkey, Module}) when is_atom(Module) -> {badkey, {vm_module, Module}};
to_add_vm_breakpoint_error(Error) -> Error.

-spec from_add_vm_breakpoint_error(add_vm_breakpoint_error(), breakpoints()) -> edb:add_breakpoint_error().
from_add_vm_breakpoint_error({unsupported, VmModule = {vm_module, _}}, Breakpoints) ->
    {unsupported, from_vm_module(VmModule, Breakpoints)};
from_add_vm_breakpoint_error({badkey, VmModule = {vm_module, _}}, Breakpoints) ->
    {badkey, from_vm_module(VmModule, Breakpoints)};
from_add_vm_breakpoint_error(Error, _Breakpoints) ->
    Error.

-spec add_module_substitute(Module, Substitute, AddedFrames, Breakpoints0) ->
    {ok, Breakpoints1} | {error, edb_server:add_substitute_error()}
when
    Module :: module(),
    Substitute :: module(),
    AddedFrames :: [mfa()],
    Breakpoints0 :: breakpoints(),
    Breakpoints1 :: breakpoints().
add_module_substitute(Module, Substitute, AddedFrames, Breakpoints0) ->
    #breakpoints{
        substituted_modules = SubstitutedModules0,
        further_substituted_modules = FurtherSubstitutes0,
        substituted_modules_reverse = SubstitutedModulesReverse0
    } = Breakpoints0,
    case has_breakpoints(to_vm_module(Substitute, Breakpoints0), Breakpoints0) of
        true ->
            {error, already_has_breakpoints};
        false ->
            case maps:is_key(Module, SubstitutedModules0) of
                true ->
                    {error, already_substituted};
                false ->
                    VmSubstitute = {vm_module, Substitute},
                    case maps:is_key(VmSubstitute, SubstitutedModulesReverse0) of
                        true ->
                            {error, is_already_a_substitute};
                        false ->
                            VmModule = {vm_module, Module},
                            case FurtherSubstitutes0 of
                                #{VmModule := _} ->
                                    {error, already_substituted};
                                #{} ->
                                    Breakpoints1 =
                                        case reapply_breakpoints(VmModule, VmSubstitute, Breakpoints0) of
                                            {ok, BreakpointsAfterReapplying} -> BreakpointsAfterReapplying;
                                            {error, _} -> Breakpoints0
                                        end,

                                    case SubstitutedModulesReverse0 of
                                        #{VmModule := _} ->
                                            FurtherSubstitutes1 = FurtherSubstitutes0#{
                                                VmModule => #{
                                                    substitute => VmSubstitute,
                                                    added_frames => AddedFrames
                                                }
                                            },
                                            SubstitutedModulesReverse1 = SubstitutedModulesReverse0#{
                                                VmSubstitute => VmModule
                                            },
                                            Breakpoints2 = Breakpoints1#breakpoints{
                                                further_substituted_modules = FurtherSubstitutes1,
                                                substituted_modules_reverse = SubstitutedModulesReverse1
                                            },
                                            {ok, Breakpoints2};
                                        #{} ->
                                            SubstitutedModules1 = SubstitutedModules0#{
                                                Module => #{
                                                    substitute => VmSubstitute,
                                                    added_frames => AddedFrames,
                                                    original_sources => edb_server_code:module_source(Module)
                                                }
                                            },
                                            SubstitutedModulesReverse1 = SubstitutedModulesReverse0#{
                                                VmSubstitute => Module
                                            },
                                            Breakpoints2 = Breakpoints1#breakpoints{
                                                substituted_modules = SubstitutedModules1,
                                                substituted_modules_reverse = SubstitutedModulesReverse1
                                            },
                                            {ok, Breakpoints2}
                                    end
                            end
                    end
            end
    end.

-spec resolve_module_substitute(ModuleOrVmModule, Breakpoints) -> vm_module() when
    ModuleOrVmModule :: module() | vm_module(),
    Breakpoints :: breakpoints().
resolve_module_substitute(Module, #breakpoints{substituted_modules = SubstitutedModules} = Breakpoints) when
    is_atom(Module)
->
    case SubstitutedModules of
        #{Module := #{substitute := Substitute}} ->
            resolve_module_substitute(Substitute, Breakpoints);
        _ ->
            {vm_module, Module}
    end;
resolve_module_substitute(
    Subst = {vm_module, _}, #breakpoints{further_substituted_modules = FurtherSubstitutedModules} = Breakpoints
) ->
    case FurtherSubstitutedModules of
        #{Subst := #{substitute := FurtherSubstitute}} ->
            resolve_module_substitute(FurtherSubstitute, Breakpoints);
        _ ->
            Subst
    end.

-spec remove_module_substitute(SubstituteModule, Breakpoints0) ->
    {ok, Breakpoints1} | {error, edb_server:remove_substitute_error()}
when
    SubstituteModule :: module(),
    Breakpoints0 :: breakpoints(),
    Breakpoints1 :: breakpoints().
remove_module_substitute(SubstituteModule, Breakpoints0) ->
    #breakpoints{
        further_substituted_modules = FurtherSubstitutes0,
        substituted_modules_reverse = SubstituteModulesReverse0
    } = Breakpoints0,
    VmSubstitute = {vm_module, SubstituteModule},
    case SubstituteModulesReverse0 of
        #{VmSubstitute := OriginalModule} ->
            case FurtherSubstitutes0 of
                #{VmSubstitute := _SubstituteModuleNext} ->
                    {error, has_dependent_substitute};
                #{} ->
                    Breakpoints1 = remove_substitute(
                        OriginalModule,
                        VmSubstitute,
                        Breakpoints0
                    ),
                    OriginalModuleAtom =
                        case OriginalModule of
                            {vm_module, Mod} -> Mod;
                            Mod -> Mod
                        end,
                    {module, OriginalModuleAtom} = code:ensure_loaded(OriginalModuleAtom),
                    VmOriginalModule = {vm_module, OriginalModuleAtom},
                    case reapply_breakpoints(VmSubstitute, VmOriginalModule, Breakpoints1) of
                        {ok, Breakpoints2} -> {ok, Breakpoints2};
                        {error, _} -> {ok, Breakpoints1}
                    end
            end;
        #{} ->
            {error, not_a_substitute}
    end.

-spec remove_substitute(OriginalModule, SubstituteModule, Breakpoints0) -> breakpoints() when
    OriginalModule :: module() | vm_module(),
    SubstituteModule :: vm_module(),
    Breakpoints0 :: breakpoints().
remove_substitute({vm_module, _} = OriginalModule, SubstituteModule, Breakpoints0) ->
    #breakpoints{
        further_substituted_modules = FurtherSubstitutes,
        substituted_modules_reverse = SubstitutedModulesReverse
    } = Breakpoints0,
    Breakpoints0#breakpoints{
        further_substituted_modules = maps:remove(OriginalModule, FurtherSubstitutes),
        substituted_modules_reverse = maps:remove(SubstituteModule, SubstitutedModulesReverse)
    };
remove_substitute(OriginalModule, SubstituteModule, Breakpoints0) ->
    #breakpoints{
        substituted_modules = SubstitutedModules,
        substituted_modules_reverse = SubstitutedModulesReverse
    } = Breakpoints0,
    Breakpoints0#breakpoints{
        substituted_modules = maps:remove(OriginalModule, SubstitutedModules),
        substituted_modules_reverse = maps:remove(SubstituteModule, SubstitutedModulesReverse)
    }.

%% --------------------------------------------------------------------
%% Module info
%% --------------------------------------------------------------------

-spec try_ensure_module_loaded(VmModule) -> ok | {error, embedded | badfile | nofile | timeout} when
    VmModule :: vm_module().
try_ensure_module_loaded(VmModule) ->
    {vm_module, Module} = VmModule,
    ResponseRef = erlang:make_ref(),
    Me = self(),
    {Pid, MonRef} = erlang:spawn_monitor(fun() -> Me ! {ResponseRef, code:ensure_loaded(Module)} end),
    receive
        {ResponseRef, {module, Module}} -> ok;
        {ResponseRef, Err = {error, _}} -> Err;
        {'DOWN', MonRef, process, Pid, Reason} -> error({crashed_ensuring_loaded, Reason})
    after 5_000 ->
        erlang:exit_signal(Pid, kill),
        receive
            {'DOWN', MonRef, process, Pid, _Reason} -> ok
        end,
        receive
            {ResponseRef, {module, Module}} -> ok;
            {ResponseRef, Err = {error, _}} -> Err
        after 0 ->
            {error, timeout}
        end
    end.

-spec get_vm_module_source(VmModule, Breakpoints) -> file:filename() | undefined when
    VmModule :: vm_module(),
    Breakpoints :: breakpoints().
get_vm_module_source(VmModule, Breakpoints) ->
    #breakpoints{substituted_modules = SubstitutedModules} = Breakpoints,
    OriginalModule = from_vm_module(VmModule, Breakpoints),
    case SubstitutedModules of
        #{OriginalModule := #{original_sources := Source}} ->
            Source;
        #{} ->
            edb_server_code:module_source(OriginalModule)
    end.

%% --------------------------------------------------------------------
%% Helpers -- call-stacks and call-stack patterns
%% --------------------------------------------------------------------

-type call_stack_addrs() :: [CodeAddr :: pos_integer()].
-type call_stack_pattern() :: [mfa() | CodeAddr :: pos_integer()].

-spec call_stack_addrs(RawFrames) -> call_stack_addrs() when
    RawFrames :: [erl_debugger:stack_frame()].
call_stack_addrs(RawFrames) ->
    [CodeAddr || {_, _, #{code := CodeAddr}} <- RawFrames].

-spec call_stack_matches(Pattern, RawFrames) -> boolean() when
    Pattern :: call_stack_pattern(),
    RawFrames :: [erl_debugger:stack_frame()].
call_stack_matches([], []) ->
    true;
call_stack_matches([MFA | MorePattern], [{_, #{function := MFA}, _} | MoreFrames]) when is_tuple(MFA) ->
    call_stack_matches(MorePattern, MoreFrames);
call_stack_matches([CodeAddr | MorePattern], [{_, _, #{code := CodeAddr}} | MoreFrames]) when is_integer(CodeAddr) ->
    call_stack_matches(MorePattern, MoreFrames);
call_stack_matches(_, _) ->
    false.

%% --------------------------------------------------------------------
%% vm_breakpoints() data structure
%% --------------------------------------------------------------------

-doc """
Record of every breakpoint set in the VM: why it was set and any relevant metadata
""".
-type vm_breakpoints() :: #{vm_module() => #{line() => vm_breakpoint_reasons()}}.

-doc """
A VM breakpoint can be set for multiple reasons. We only remove them when
no reasons remain to keep it. Each reason may have some associated metadata.
""".
-type vm_breakpoint_reasons() ::
    #{
        % Line-breakpoint set by the user
        line_breakpoint => [],

        % Function-breakpoint set by the user
        fun_breakpoint => mfa(),

        %% Stepping-breakpoint. For each such breakpoint, there are only certain
        %% call-stacks under which we want to suspend the process.
        {step, pid()} => #{call_stack_pattern() => []}
    }.

-doc """
A key in `m:vm_breakpoint_reasons()`
""".
-type vm_breakpoint_reason() ::
    line_breakpoint
    | fun_breakpoint
    | {step, pid()}.

-doc """
An item in `m:vm_breakpoint_reasons()`. That is, a `m:vm_breakpoint_reason()` and
its associated metadata.
""".
-type vm_breakpoint_reason_item() ::
    {line_breakpoint, []}
    | {fun_breakpoint, mfa()}
    | {{step, pid()}, #{call_stack_pattern() => []}}.

-spec record_vm_breakpoint(VmModule, Line, ReasonItem, VmBreakpoints0) -> VmBreakpoints1 when
    VmModule :: vm_module(),
    Line :: line(),
    ReasonItem :: vm_breakpoint_reason_item(),
    VmBreakpoints0 :: vm_breakpoints(),
    VmBreakpoints1 :: vm_breakpoints().
record_vm_breakpoint(VmModule, Line, ReasonItem, VmBreakpoints0) ->
    Bps1 =
        case VmBreakpoints0 of
            #{VmModule := Bps0 = #{Line := Reasons0}} ->
                Reasons1 = record_vm_breakpoint_reason(ReasonItem, Reasons0),
                Bps0#{Line := Reasons1};
            #{VmModule := Bps0} ->
                Reasons = record_vm_breakpoint_reason(ReasonItem, #{}),
                Bps0#{Line => Reasons};
            _ ->
                Reasons = record_vm_breakpoint_reason(ReasonItem, #{}),
                #{Line => Reasons}
        end,
    VmBreakpoints0#{VmModule => Bps1}.

-spec record_vm_breakpoint_reason(vm_breakpoint_reason_item(), vm_breakpoint_reasons()) -> vm_breakpoint_reasons().
record_vm_breakpoint_reason({K = line_breakpoint, V}, Reasons) ->
    Reasons#{K => V};
record_vm_breakpoint_reason({K = fun_breakpoint, V}, Reasons) ->
    Reasons#{K => V};
record_vm_breakpoint_reason({K = {step, _}, V}, Reasons) ->
    case Reasons of
        #{K := V0} when is_map(V0) ->
            V1 = maps:merge(V0, V),
            Reasons#{K := V1};
        _ ->
            Reasons#{K => V}
    end.

-spec unrecord_vm_breakpoint(VmModule, Line, Reason, VmBreakpoints0) -> {ok, VmBreakpoints1} | not_found when
    VmModule :: vm_module(),
    Line :: line(),
    Reason :: vm_breakpoint_reason(),
    VmBreakpoints0 :: vm_breakpoints(),
    VmBreakpoints1 :: vm_breakpoints().
unrecord_vm_breakpoint(VmModule, Line, Reason, VmBreakpoints0) ->
    case VmBreakpoints0 of
        #{VmModule := Bps0 = #{Line := #{Reason := _} = Reasons0}} ->
            Reasons1 = maps:remove(Reason, Reasons0),
            case maps:size(Reasons1) of
                0 ->
                    Bps1 = maps:remove(Line, Bps0),
                    case maps:size(Bps1) of
                        0 ->
                            VmBreakpoints1 = maps:remove(VmModule, VmBreakpoints0),
                            {ok, VmBreakpoints1};
                        _ ->
                            VmBreakpoints1 = VmBreakpoints0#{VmModule := Bps1},
                            {ok, VmBreakpoints1}
                    end;
                _ ->
                    Bps1 = Bps0#{Line := Reasons1},
                    VmBreakpoints1 = VmBreakpoints0#{VmModule := Bps1},
                    {ok, VmBreakpoints1}
            end;
        _ ->
            not_found
    end.
