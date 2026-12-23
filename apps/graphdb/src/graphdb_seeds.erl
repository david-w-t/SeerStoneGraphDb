%%---------------------------------------------------------------------
%% Copyright (c) 2008 SeerStone, Inc.
%% Copyright (c) 2026 David W. Thomas
%% SPDX-License-Identifier: GPL-2.0-or-later
%%---------------------------------------------------------------------
%% Author: David W. Thomas
%% Created: 2026-11-13
%% Description: In-memory cache of every environment seed node.  A seed
%%				is a node in the permanent tier (nref < ?NREF_START):
%%				bootstrap scaffold, loader-assigned bootstrap nodes and
%%				worker init/1 seeds.  The cache lives in persistent_term
%%				and is filled once by load/0 after all graphdb workers
%%				have started; every read function touches only
%%				persistent_term, so it is safe inside an Mnesia
%%				transaction.  load/0 makes gen_server calls and must
%%				never be called inside a transaction.  anchor/1 and
%%				attribute_type/1 also walk runtime nodes, with
%%				mnesia:dirty_read/2, and make no gen_server call.
%%---------------------------------------------------------------------
%% Revision History
%%---------------------------------------------------------------------
%% Rev PA1 Date: 2026-11-13 Author: David W. Thomas
%% Initial implementation.
%%---------------------------------------------------------------------
%% Rev PA2 Date: 2026-11-13 Author: David W. Thomas
%% node/1, nref/1 and is_seed/1 answer not_seed / false for any other
%% term instead of raising function_clause in the caller (graphdb_class
%% calls node/1 on an unvalidated class argument inside handle_call).
%%---------------------------------------------------------------------
%% Rev PA3 Date: 2026-12-23 Author: David W. Thomas
%% Attribute placement: anchor/1, placement/1 and attribute_type/1.
%%---------------------------------------------------------------------

-module(graphdb_seeds).
-include_lib("graphdb/include/graphdb_nrefs.hrl").

-revision('Rev PA3').
-created('2026-11-13').
-created_by('David W. Thomas').

-compile({no_auto_import, [node/1]}).
-export([load/0, node/1, nref/1, is_seed/1, all/0, erase/0]).
-export([anchor/1, placement/1, attribute_type/1]).

%%---------------------------------------------------------------------
%% NYI / UEM Macros
%%---------------------------------------------------------------------
-define(NYI(X), (begin
	io:format("*** NYI ~p ~p ~p~n",[?MODULE, ?LINE, X]),
	exit(nyi)
end)).
-define(UEM(F, X), (begin
	io:format("*** UEM ~p:~p ~p ~p~n",[?MODULE, F, ?LINE, X]),
	exit(uem)
end)).

-record(node, {
	nref,
	kind,
	parents              = [],
	classes              = [],
	attribute_value_pairs
}).

-define(KEY, {graphdb_seeds, cache}).


%%---------------------------------------------------------------------
%% load() -> ok | {error, {label_not_seed, Label, Nref}}
%%
%% Reads every permanent-tier node and every seed label, then stores
%% both in persistent_term.  Stores nothing on error.
%%---------------------------------------------------------------------
load() ->
	Rows = mnesia:dirty_select(nodes,
		[{#node{nref = '$1', _ = '_'}, [{'<', '$1', ?NREF_START}], ['$_']}]),
	Nodes = maps:from_list([{N#node.nref, N} || N <- Rows]),
	Labels = collect_labels(),
	case [{L, N} || {L, N} <- maps:to_list(Labels),
			not maps:is_key(N, Nodes)] of
		[] ->
			persistent_term:put(?KEY, #{nodes => Nodes, labels => Labels}),
			ok;
		[{Label, Nref} | _] ->
			{error, {label_not_seed, Label, Nref}}
	end.

%% Merge order: scaffold, attr, language, rules, remote_reference_class.
collect_labels() ->
	Scaffold = maps:from_list(
		[{A, N} || {A, N, _Kind, _Name} <- graphdb_nrefs:scaffold_spec()]),
	M0 = lists:foldl(fun({Worker, Mod}, Acc) ->
			case whereis(Worker) of
				undefined -> Acc;
				_ ->
					{ok, Map} = Mod:seeded_nrefs(),
					maps:merge(Acc, maps:filter(
						fun(_, V) -> is_integer(V) end, Map))
			end
		end, Scaffold,
		[{graphdb_attr, graphdb_attr},
		 {graphdb_language, graphdb_language},
		 {graphdb_rules, graphdb_rules}]),
	case whereis(graphdb_instance) of
		undefined -> M0;
		_ -> M0#{remote_reference_class =>
				graphdb_instance:remote_reference_class()}
	end.


%%---------------------------------------------------------------------
%% node(NrefOrLabel) -> {ok, #node{}} | not_seed   (not_seed for any other term)
%%---------------------------------------------------------------------
node(Label) when is_atom(Label) ->
	case nref(Label) of
		{ok, Nref} -> node(Nref);
		not_seed   -> not_seed
	end;
node(Nref) when is_integer(Nref) ->
	case persistent_term:get(?KEY, undefined) of
		#{nodes := Nodes} ->
			case Nodes of
				#{Nref := Node} -> {ok, Node};
				_               -> not_seed
			end;
		undefined -> not_seed
	end;
node(_) ->
	not_seed.

%%---------------------------------------------------------------------
%% nref(Label) -> {ok, Nref} | not_seed   (not_seed for a non-atom)
%%---------------------------------------------------------------------
nref(Label) when is_atom(Label) ->
	case persistent_term:get(?KEY, undefined) of
		#{labels := #{Label := Nref}} -> {ok, Nref};
		_                             -> not_seed
	end;
nref(_) ->
	not_seed.

%%---------------------------------------------------------------------
%% is_seed(Nref) -> boolean()   (false for a non-integer)
%%---------------------------------------------------------------------
is_seed(Nref) when is_integer(Nref) ->
	case persistent_term:get(?KEY, undefined) of
		#{nodes := Nodes} -> maps:is_key(Nref, Nodes);
		undefined         -> false
	end;
is_seed(_) ->
	false.

%%---------------------------------------------------------------------
%% all() -> [#node{}]
%%---------------------------------------------------------------------
all() ->
	case persistent_term:get(?KEY, undefined) of
		#{nodes := Nodes} -> maps:values(Nodes);
		undefined         -> []
	end.

%%---------------------------------------------------------------------
%% erase() -> ok   (idempotent)
%%---------------------------------------------------------------------
erase() ->
	_ = persistent_term:erase(?KEY),
	ok.


%%---------------------------------------------------------------------
%% anchor(Nref) -> {ok, SeedNref} | none
%%
%% The nearest seed at or above Nref: Nref itself when it is a seed,
%% otherwise the first seed met walking up its parents.  Attribute nodes
%% have a single parent, so only the head of the parents cache is
%% followed.  none for an unknown nref, a runtime node with no parent, a
%% parent cycle, a term that is not an nref, or an unloaded cache.
%%---------------------------------------------------------------------
-spec anchor(term()) -> {ok, integer()} | none.
anchor(Nref) when is_integer(Nref) ->
	anchor(Nref, []);
anchor(_) ->
	none.

anchor(Nref, Visited) ->
	case is_seed(Nref) of
		true  -> {ok, Nref};
		false ->
			case lists:member(Nref, Visited) of
				true  -> none;
				false ->
					case mnesia:dirty_read(nodes, Nref) of
						[#node{parents = [P | _]}] ->
							anchor(P, [Nref | Visited]);
						_ ->
							none
					end
			end
	end.


%%---------------------------------------------------------------------
%% placement(SeedNref) -> {AttrType, allow | warn} | closed
%%
%% The attribute type that may be created at runtime under an anchor
%% seed.  A whitelist: any seed not named here is closed, so a new seed
%% group accepts nothing until it is added.
%%---------------------------------------------------------------------
-spec placement(integer()) ->
	{name | literal | relationship, allow | warn} | closed.
placement(?NREF_CLS_NAME_ATTRS)  -> {name, allow};
placement(?NREF_INST_NAME_ATTRS) -> {name, allow};
placement(?NREF_INST_REL_ATTRS)  -> {relationship, allow};
placement(?NREF_CLS_REL_ATTRS)   -> {relationship, warn};
placement(?NREF_ATTR_REL_ATTRS)  -> {relationship, warn};
placement(Nref) ->
	case nref(instance_literals_group) of
		{ok, Nref} -> {literal, allow};
		_          -> closed
	end.


%%---------------------------------------------------------------------
%% attribute_type(Nref) -> name | literal | relationship | none
%%
%% Which attribute subtree Nref belongs to: Names (6), Literals (7) or
%% Relationships (8).  Decided by position, not by the attribute_type AVP.
%%---------------------------------------------------------------------
-spec attribute_type(term()) -> name | literal | relationship | none.
attribute_type(Nref) ->
	case anchor(Nref) of
		{ok, Seed} -> seed_attribute_type(Seed);
		none       -> none
	end.

seed_attribute_type(?NREF_NAMES)         -> name;
seed_attribute_type(?NREF_LITERALS)      -> literal;
seed_attribute_type(?NREF_RELATIONSHIPS) -> relationship;
seed_attribute_type(Seed) ->
	case node(Seed) of
		{ok, #node{parents = [P | _]}} -> seed_attribute_type(P);
		_                              -> none
	end.
