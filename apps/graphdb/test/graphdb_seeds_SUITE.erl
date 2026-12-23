%%---------------------------------------------------------------------
%% Copyright (c) 2026 David W. Thomas
%% SPDX-License-Identifier: GPL-2.0-or-later
%%---------------------------------------------------------------------
%% Author: David W. Thomas
%% Created: 2026-11-13
%% Description: Common Test suite for graphdb_seeds, the persistent_term
%%				cache of every environment seed node.  Each test case
%%				gets an isolated temp directory with a fresh Mnesia
%%				database; workers are started manually and flipped to
%%				the runtime phase.  Cases call graphdb_seeds:load/0
%%				themselves.
%%---------------------------------------------------------------------
-module(graphdb_seeds_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("graphdb/include/graphdb_nrefs.hrl").

-record(node, {
	nref,
	kind,
	parents = [],
	classes = [],
	attribute_value_pairs
}).

-export([
	all/0,
	groups/0,
	suite/0,
	init_per_suite/1,
	end_per_suite/1,
	init_per_testcase/2,
	end_per_testcase/2
]).

-export([
	load_caches_every_permanent_tier_node/1,
	runtime_node_is_not_seed/1,
	lookup_by_label/1,
	non_nref_map_values_are_not_labels/1,
	unknown_label_is_not_seed/1,
	non_nref_term_is_not_seed/1,
	label_sources_are_disjoint/1,
	before_load_nothing_is_seed/1,
	load_skips_absent_workers/1,
	lookups_run_inside_a_transaction/1,
	load_rejects_worker_started_after_flip/1,
	rules_started_after_flip_is_refused/1,
	anchor_of_a_seed_is_itself/1,
	anchor_walks_runtime_parents/1,
	anchor_none/1,
	anchor_survives_a_parent_cycle/1,
	placement_table/1,
	attribute_type_by_subtree/1,
	label_source_kinds/1,
	label_reciprocals/1,
	family_of_nested_types/1,
	family_without_cache/1,
	applies_to_pair_stamped/1,
	load_rejects_unstamped_label/1,
	load_rejects_wrong_reciprocal/1,
	app_start_loads_seed_cache/1,
	app_restart_on_fresh_dir_reloads_seed_cache/1
]).

suite() ->
	[{timetrap, {seconds, 60}}].

all() ->
	[{group, cache}, {group, placement}, {group, labels},
		{group, app_boot}].

groups() ->
	[
		{cache, [], [
			load_caches_every_permanent_tier_node,
			runtime_node_is_not_seed,
			lookup_by_label,
			non_nref_map_values_are_not_labels,
			unknown_label_is_not_seed,
			non_nref_term_is_not_seed,
			label_sources_are_disjoint,
			before_load_nothing_is_seed,
			load_skips_absent_workers,
			lookups_run_inside_a_transaction,
			load_rejects_worker_started_after_flip,
			rules_started_after_flip_is_refused
		]},
		{placement, [], [
			anchor_of_a_seed_is_itself,
			anchor_walks_runtime_parents,
			anchor_none,
			anchor_survives_a_parent_cycle,
			placement_table,
			attribute_type_by_subtree
		]},
		{labels, [], [
			label_source_kinds,
			label_reciprocals,
			family_of_nested_types,
			family_without_cache,
			applies_to_pair_stamped,
			load_rejects_unstamped_label,
			load_rejects_wrong_reciprocal
		]},
		{app_boot, [], [
			app_start_loads_seed_cache,
			app_restart_on_fresh_dir_reloads_seed_cache
		]}
	].


%%-----------------------------------------------------------------------------
%% init_per_suite/1
%%-----------------------------------------------------------------------------
init_per_suite(Config) ->
	{ok, OrigCwd} = file:get_cwd(),
	ok = ensure_loaded(graphdb),
	PrivDir = code:priv_dir(graphdb),
	BootstrapFile = filename:join(PrivDir, "bootstrap.terms"),
	true = filelib:is_file(BootstrapFile),
	[{orig_cwd, OrigCwd}, {bootstrap_file, BootstrapFile} | Config].

end_per_suite(_Config) ->
	ok.


%%-----------------------------------------------------------------------------
%% init_per_testcase/2
%%-----------------------------------------------------------------------------
init_per_testcase(TC, Config) when
		TC =:= load_rejects_worker_started_after_flip;
		TC =:= rules_started_after_flip_is_refused ->
	%% graphdb_language and graphdb_rules are left for the case to start.
	Config1 = setup_isolated_env(Config),
	start_workers(Config1, false),
	ok = graphdb_nref:set_runtime_phase(),
	Config1;
init_per_testcase(app_start_loads_seed_cache, Config) ->
	%% No schema is created here: the application boots on an empty
	%% directory, as in production.
	Config1 = setup_isolated_env(Config),
	application:set_env(graphdb, bootstrap_file,
		proplists:get_value(bootstrap_file, Config1)),
	Config1;
init_per_testcase(app_restart_on_fresh_dir_reloads_seed_cache, Config) ->
	%% Two empty directories: the first boot uses tmp_dir, the restart
	%% uses second_dir (inside tmp_dir, so teardown removes both).
	Config1 = setup_isolated_env(Config),
	application:set_env(graphdb, bootstrap_file,
		proplists:get_value(bootstrap_file, Config1)),
	SecondDir = filename:join(proplists:get_value(tmp_dir, Config1),
		"second"),
	ok = filelib:ensure_dir(filename:join([SecondDir, "mnesia", "x"])),
	[{second_dir, SecondDir} | Config1];
init_per_testcase(_TC, Config) ->
	Config1 = setup_isolated_env(Config),
	start_workers(Config1, true),
	ok = graphdb_nref:set_runtime_phase(),
	Config1.

start_workers(Config, WithLateSeeders) ->
	BootstrapFile = proplists:get_value(bootstrap_file, Config),
	application:set_env(graphdb, bootstrap_file, BootstrapFile),
	{ok, _} = rel_id_server:start_link(),
	graphdb_nref:set_permanent_phase(),
	{ok, _} = graphdb_nref:start_link(),
	{ok, _} = graphdb_mgr:start_link(),
	{ok, _} = graphdb_attr:start_link(),
	{ok, _} = graphdb_class:start_link(),
	{ok, _} = graphdb_instance:start_link(),
	case WithLateSeeders of
		true ->
			{ok, _} = graphdb_language:start_link(),
			{ok, _} = graphdb_rules:start_link();
		false -> ok
	end,
	ok.

setup_isolated_env(Config) ->
	OrigCwd = proplists:get_value(orig_cwd, Config),
	Unique = integer_to_list(erlang:unique_integer([positive, monotonic])),
	TmpDir = filename:join([OrigCwd, "_build", "test", "ct_scratch",
		"seeds_" ++ Unique]),
	MnesiaDir = filename:join(TmpDir, "mnesia"),
	ok = filelib:ensure_dir(filename:join(MnesiaDir, "x")),

	ok = file:set_cwd(TmpDir),
	application:set_env(mnesia, dir, MnesiaDir),
	{ok, _} = application:ensure_all_started(nref),

	[{tmp_dir, TmpDir}, {mnesia_dir, MnesiaDir} | Config].


%%-----------------------------------------------------------------------------
%% end_per_testcase/2
%%-----------------------------------------------------------------------------
end_per_testcase(TC, Config) when
		TC =:= app_start_loads_seed_cache;
		TC =:= app_restart_on_fresh_dir_reloads_seed_cache ->
	catch application:stop(graphdb),
	catch graphdb_seeds:erase(),
	end_per_testcase(common, Config);
end_per_testcase(_TC, Config) ->
	catch graphdb_seeds:erase(),
	catch gen_server:stop(graphdb_rules),
	catch gen_server:stop(graphdb_language),
	catch gen_server:stop(graphdb_instance),
	catch gen_server:stop(graphdb_class),
	catch gen_server:stop(graphdb_attr),
	catch gen_server:stop(graphdb_mgr),
	catch gen_server:stop(graphdb_nref),
	catch persistent_term:erase({graphdb_nref, phase}),
	catch gen_server:stop(rel_id_server),
	catch application:stop(nref),
	catch mnesia:stop(),
	catch dets:close(nref_server),
	catch dets:close(nref_allocator),
	catch dets:close(rel_id_server),

	OrigCwd = proplists:get_value(orig_cwd, Config),
	ok = file:set_cwd(OrigCwd),

	TmpDir = proplists:get_value(tmp_dir, Config),
	delete_dir_recursive(TmpDir),

	application:unset_env(graphdb, bootstrap_file),
	application:unset_env(mnesia, dir),
	ok.


%%=============================================================================
%% Test cases
%%=============================================================================

app_start_loads_seed_cache(_Config) ->
	{ok, _} = application:ensure_all_started(graphdb),
	?assertEqual(runtime, graphdb_nref:phase()),
	?assert(graphdb_seeds:is_seed(?NREF_ROOT)),
	?assertMatch({ok, _}, graphdb_seeds:nref(applies_to)),
	?assertMatch({ok, _}, graphdb_seeds:nref(remote_reference_class)).

%% A stopped and restarted application must not keep the previous run's
%% seed cache: on a fresh directory every stale "seed" would be skipped
%% by rebuild_caches/0 and the boot would fail its cache invariant.
app_restart_on_fresh_dir_reloads_seed_cache(Config) ->
	{ok, _} = application:ensure_all_started(graphdb),
	?assert(graphdb_seeds:is_seed(?NREF_ROOT)),
	ok = application:stop(graphdb),
	ok = application:stop(mnesia),
	ok = application:stop(nref),
	SecondDir = proplists:get_value(second_dir, Config),
	%% nref and rel_id_server keep their DETS files in the cwd.
	ok = file:set_cwd(SecondDir),
	application:set_env(mnesia, dir, filename:join(SecondDir, "mnesia")),
	{ok, _} = application:ensure_all_started(graphdb),
	?assertEqual(runtime, graphdb_nref:phase()),
	?assert(graphdb_seeds:is_seed(?NREF_ROOT)),
	?assertEqual(ok, graphdb_mgr:verify_caches()).

load_caches_every_permanent_tier_node(_Config) ->
	ok = graphdb_seeds:load(),
	Keys = [N || N <- mnesia:dirty_all_keys(nodes), N < ?NREF_START],
	?assert(length(Keys) > 36),
	?assertEqual(length(Keys), length(graphdb_seeds:all())),
	lists:foreach(fun(N) ->
		[Row] = mnesia:dirty_read(nodes, N),
		?assert(graphdb_seeds:is_seed(N)),
		?assertEqual({ok, Row}, graphdb_seeds:node(N))
	end, Keys).

runtime_node_is_not_seed(_Config) ->
	ok = graphdb_seeds:load(),
	{ok, C} = graphdb_class:create_class("Runtime", ?NREF_CLASSES),
	?assert(C >= ?NREF_START),
	?assertNot(graphdb_seeds:is_seed(C)),
	?assertEqual(not_seed, graphdb_seeds:node(C)).

lookup_by_label(_Config) ->
	ok = graphdb_seeds:load(),
	{ok, #{retired := Ret}}      = graphdb_attr:seeded_nrefs(),
	{ok, #{applies_to := App}}   = graphdb_rules:seeded_nrefs(),
	{ok, #{lang_human := LH}}    = graphdb_language:seeded_nrefs(),
	RR = graphdb_instance:remote_reference_class(),
	?assertEqual({ok, ?ARC_INST_PARENT}, graphdb_seeds:nref(arc_inst_parent)),
	?assertEqual({ok, ?NREF_ENGLISH},    graphdb_seeds:nref(nref_english)),
	?assertEqual({ok, Ret}, graphdb_seeds:nref(retired)),
	?assertEqual({ok, App}, graphdb_seeds:nref(applies_to)),
	?assertEqual({ok, LH},  graphdb_seeds:nref(lang_human)),
	?assertEqual({ok, RR},  graphdb_seeds:nref(remote_reference_class)),
	?assertEqual(graphdb_seeds:node(Ret), graphdb_seeds:node(retired)).

non_nref_map_values_are_not_labels(_Config) ->
	ok = graphdb_seeds:load(),
	?assertEqual(not_seed, graphdb_seeds:nref(env_language_code)).

unknown_label_is_not_seed(_Config) ->
	ok = graphdb_seeds:load(),
	?assertEqual(not_seed, graphdb_seeds:nref(no_such_seed)),
	?assertEqual(not_seed, graphdb_seeds:node(no_such_seed)).

non_nref_term_is_not_seed(_Config) ->
	ok = graphdb_seeds:load(),
	?assertEqual(not_seed, graphdb_seeds:node("x")),
	?assertNot(graphdb_seeds:is_seed("x")),
	?assertEqual(not_seed, graphdb_seeds:node({1})),
	?assertNot(graphdb_seeds:is_seed(1.0)),
	?assertEqual(not_seed, graphdb_seeds:nref("x")).

label_sources_are_disjoint(_Config) ->
	%% Two sources claiming one label would silently overwrite each other.
	ok = graphdb_seeds:load(),
	Ints = fun(M) -> [K || {K, V} <- maps:to_list(M), is_integer(V)] end,
	{ok, A} = graphdb_attr:seeded_nrefs(),
	{ok, L} = graphdb_language:seeded_nrefs(),
	{ok, R} = graphdb_rules:seeded_nrefs(),
	All = [K || {K, _, _, _} <- graphdb_nrefs:scaffold_spec()]
		++ Ints(A) ++ Ints(L) ++ Ints(R) ++ [remote_reference_class],
	?assertEqual(length(All), length(lists:usort(All))).

before_load_nothing_is_seed(_Config) ->
	ok = graphdb_seeds:load(),
	ok = graphdb_seeds:erase(),
	?assertNot(graphdb_seeds:is_seed(?NREF_ROOT)),
	?assertEqual(not_seed, graphdb_seeds:node(?NREF_ROOT)),
	?assertEqual(not_seed, graphdb_seeds:nref(nref_root)),
	?assertEqual([], graphdb_seeds:all()),
	?assertEqual(ok, graphdb_seeds:erase()).

load_skips_absent_workers(_Config) ->
	{ok, #{applies_to := App}} = graphdb_rules:seeded_nrefs(),
	ok = gen_server:stop(graphdb_rules),
	ok = graphdb_seeds:load(),
	?assertEqual(not_seed, graphdb_seeds:nref(applies_to)),
	?assert(graphdb_seeds:is_seed(App)).

lookups_run_inside_a_transaction(_Config) ->
	ok = graphdb_seeds:load(),
	?assertEqual({atomic, true},
		mnesia:transaction(fun() -> graphdb_seeds:is_seed(?NREF_ROOT) end)).

%%-----------------------------------------------------------------------------
%% Placement lookups (attribute-placement Piece B)
%%-----------------------------------------------------------------------------
anchor_of_a_seed_is_itself(_Config) ->
	ok = graphdb_seeds:load(),
	?assertEqual({ok, 16}, graphdb_seeds:anchor(16)),
	?assertEqual({ok, 28}, graphdb_seeds:anchor(28)).

anchor_walks_runtime_parents(_Config) ->
	ok = graphdb_seeds:load(),
	{ok, A} = graphdb_attr:create_relationship_type("AnchorA", 16),
	{ok, B} = graphdb_attr:create_relationship_type("AnchorB", A),
	{ok, C} = graphdb_attr:create_relationship_type("AnchorC", B),
	?assertEqual({ok, 16}, graphdb_seeds:anchor(C)),
	?assertEqual({atomic, {ok, 16}},
		mnesia:transaction(fun() -> graphdb_seeds:anchor(C) end)).

anchor_none(_Config) ->
	ok = graphdb_seeds:load(),
	?assertEqual(none, graphdb_seeds:anchor(99999999)),
	?assertEqual(none, graphdb_seeds:anchor("x")),
	ok = graphdb_seeds:erase(),
	?assertEqual(none, graphdb_seeds:anchor(16)).

anchor_survives_a_parent_cycle(_Config) ->
	ok = graphdb_seeds:load(),
	{ok, A} = graphdb_attr:create_relationship_type("CycleA", 16),
	[Row] = mnesia:dirty_read(nodes, A),
	ok = mnesia:dirty_write(nodes, Row#node{parents = [A]}),
	try ?assertEqual(none, graphdb_seeds:anchor(A))
	after ok = mnesia:dirty_write(nodes, Row)
	end.

placement_table(_Config) ->
	ok = graphdb_seeds:load(),
	{ok, IL} = graphdb_seeds:nref(instance_literals_group),
	Open = #{11 => {name, allow}, 12 => {name, allow},
		IL => {literal, allow}, 16 => {relationship, allow},
		15 => {relationship, warn}, 14 => {relationship, warn}},
	%% Every other seed is closed, including ones added later.
	lists:foreach(fun(#node{nref = N}) ->
		?assertEqual({N, maps:get(N, Open, closed)},
			{N, graphdb_seeds:placement(N)})
	end, graphdb_seeds:all()).

attribute_type_by_subtree(_Config) ->
	ok = graphdb_seeds:load(),
	{ok, A} = graphdb_attr:create_relationship_type("TypeA", 16),
	?assertEqual(relationship, graphdb_seeds:attribute_type(A)),
	?assertEqual(name, graphdb_seeds:attribute_type(6)),
	?assertEqual(name, graphdb_seeds:attribute_type(17)),
	?assertEqual(literal, graphdb_seeds:attribute_type(7)),
	?assertEqual(relationship, graphdb_seeds:attribute_type(28)),
	?assertEqual(none, graphdb_seeds:attribute_type(2)),
	?assertEqual(none, graphdb_seeds:attribute_type(?NREF_ENGLISH)),
	?assertEqual(none, graphdb_seeds:attribute_type(99999999)).

%%-----------------------------------------------------------------------------
%% Label facts (relationship label pairs, Piece C)
%%-----------------------------------------------------------------------------
label_source_kinds(_Config) ->
	ok = graphdb_seeds:load(),
	{ok, AppliesTo} = graphdb_seeds:nref(applies_to),
	{ok, AppliedBy} = graphdb_seeds:nref(applied_by),
	Expected = [
		{21, [category, instance]},  {22, [category]},
		{23, [attribute]},           {24, [attribute, category]},
		{25, [class, template]},     {26, [class, category]},
		{27, [instance]},            {28, [instance, category]},
		{29, [instance]},            {30, [class]},
		{AppliesTo, [class]},        {AppliedBy, [instance]},
		{31, []}, {8, []}, {12, []}, {99999999, []}],
	?assertEqual(Expected,
		[{N, graphdb_seeds:source_kinds(N)} || {N, _} <- Expected]).

label_reciprocals(_Config) ->
	ok = graphdb_seeds:load(),
	{ok, AppliesTo} = graphdb_seeds:nref(applies_to),
	{ok, AppliedBy} = graphdb_seeds:nref(applied_by),
	lists:foreach(fun({A, B}) ->
		?assertEqual({ok, B}, graphdb_seeds:reciprocal(A)),
		?assertEqual({ok, A}, graphdb_seeds:reciprocal(B))
	end, [{21, 22}, {23, 24}, {25, 26}, {27, 28}, {29, 30},
		{AppliesTo, AppliedBy}]),
	[?assertEqual({N, unpaired}, {N, graphdb_seeds:reciprocal(N)})
		|| N <- [31, 16, 12, 99999999, foo]].

family_of_nested_types(_Config) ->
	ok = graphdb_seeds:load(),
	lists:foreach(fun({Family, Kinds}) ->
		{ok, A} = graphdb_attr:create_relationship_type("FamA", Family),
		{ok, B} = graphdb_attr:create_relationship_type("FamB", A),
		?assertEqual(Family, graphdb_seeds:family(B)),
		?assertEqual(Kinds, graphdb_seeds:source_kinds(B)),
		?assertEqual({atomic, Kinds},
			mnesia:transaction(fun() -> graphdb_seeds:source_kinds(B) end))
	end, [{16, [instance]}, {15, [class]}, {14, [attribute]}]),
	?assertEqual(16, graphdb_seeds:family(31)),
	[?assertEqual({N, none}, {N, graphdb_seeds:family(N)})
		|| N <- [8, 12, 2, 99999999, foo]].

%% Family needs no cache: labels are also created in the permanent phase.
family_without_cache(_Config) ->
	ok = graphdb_seeds:load(),
	{ok, A} = graphdb_attr:create_relationship_type("FamN", 16),
	ok = graphdb_seeds:erase(),
	?assertEqual(16, graphdb_seeds:family(16)),
	?assertEqual(16, graphdb_seeds:family(A)).

applies_to_pair_stamped(_Config) ->
	ok = graphdb_seeds:load(),
	{ok, AppliesTo} = graphdb_seeds:nref(applies_to),
	{ok, AppliedBy} = graphdb_seeds:nref(applied_by),
	?assertEqual([class], stamped(AppliesTo, source_kind)),
	?assertEqual(AppliedBy, stamped(AppliesTo, reciprocal_attribute)),
	?assertEqual([instance], stamped(AppliedBy, source_kind)),
	?assertEqual(AppliesTo, stamped(AppliedBy, reciprocal_attribute)).

%% A label without its facts means data from before they existed: the load
%% must refuse it and cache nothing.
load_rejects_unstamped_label(_Config) ->
	{ok, #{source_kind := Sk}} = graphdb_attr:seeded_nrefs(),
	edit_avps(28, fun(AVPs) ->
		[M || #{attribute := A} = M <- AVPs, A =/= Sk]
	end),
	?assertEqual({error, {seed_label_mismatch, 28, source_kind,
			[instance, category], missing}},
		graphdb_seeds:load()),
	?assertEqual([], graphdb_seeds:all()).

load_rejects_wrong_reciprocal(_Config) ->
	{ok, #{reciprocal_attribute := Ra}} = graphdb_attr:seeded_nrefs(),
	edit_avps(28, fun(AVPs) ->
		[M || #{attribute := A} = M <- AVPs, A =/= Ra]
			++ [#{attribute => Ra, value => 26}]
	end),
	?assertEqual({error, {seed_label_mismatch, 28, reciprocal_attribute,
			27, 26}},
		graphdb_seeds:load()),
	?assertEqual([], graphdb_seeds:all()).

stamped(Nref, Label) ->
	{ok, Attr} = graphdb_seeds:nref(Label),
	[#node{attribute_value_pairs = AVPs}] = mnesia:dirty_read(nodes, Nref),
	[Value] = [V || #{attribute := A, value := V} <- AVPs, A =:= Attr],
	Value.

edit_avps(Nref, Fun) ->
	[Node] = mnesia:dirty_read(nodes, Nref),
	ok = mnesia:dirty_write(nodes, Node#node{
		attribute_value_pairs = Fun(Node#node.attribute_value_pairs)}).

load_rejects_worker_started_after_flip(_Config) ->
	{ok, _} = graphdb_language:start_link(),
	{ok, #{base_language := Base}} = graphdb_language:seeded_nrefs(),
	?assert(Base >= ?NREF_START),
	?assertMatch({error, {label_not_seed, _, N}} when N >= ?NREF_START,
		graphdb_seeds:load()),
	?assertNot(graphdb_seeds:is_seed(?NREF_ROOT)).

%% graphdb_rules seeds its arc-label pair through the public creator, so a
%% first start after the flip is stopped by the placement gate, before
%% load/0 could notice.
rules_started_after_flip_is_refused(_Config) ->
	process_flag(trap_exit, true),
	?assertEqual({error, {init_failed,
			{parent_not_allowed, relationship, ?NREF_INST_REL_ATTRS}}},
		graphdb_rules:start_link()).


%%=============================================================================
%% Helpers
%%=============================================================================

ensure_loaded(App) ->
	case application:load(App) of
		ok                             -> ok;
		{error, {already_loaded, App}} -> ok
	end.

-define(SCRATCH_SENTINEL, "_build/test/ct_scratch/").
-define(DIR_PREFIX, "seeds_").

delete_dir_recursive(Dir) ->
	case is_safe_scratch_dir(Dir) of
		true  -> do_delete_dir(Dir);
		false -> error({unsafe_delete, Dir})
	end.

is_safe_scratch_dir(Dir) ->
	Abs = filename:absname(Dir),
	IsAbsolute = (Abs =:= Dir),
	ContainsSentinel = (string:find(Dir, ?SCRATCH_SENTINEL) =/= nomatch),
	Leaf = filename:basename(Dir),
	HasPrefix = lists:prefix(?DIR_PREFIX, Leaf),
	IsAbsolute andalso ContainsSentinel andalso HasPrefix.

do_delete_dir(Dir) ->
	case filelib:is_dir(Dir) of
		true ->
			{ok, Entries} = file:list_dir(Dir),
			lists:foreach(fun(E) ->
				Path = filename:join(Dir, E),
				case filelib:is_dir(Path) of
					true  -> do_delete_dir(Path);
					false -> file:delete(Path)
				end
			end, Entries),
			file:del_dir(Dir);
		false ->
			ok
	end.
