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
%%				never be called inside a transaction.  The placement and
%%				label lookups also read runtime nodes, with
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
%% Rev PA4 Date: 2026-12-23 Author: David W. Thomas
%% Relationship label facts: seed_pairs/0, family/1, source_kinds/1 and
%% reciprocal/1.  load/0 checks the facts stamped on the seed labels.
%%---------------------------------------------------------------------

-module(graphdb_seeds).
-include_lib("graphdb/include/graphdb_nrefs.hrl").

-revision('Rev PA4').
-created('2026-11-13').
-created_by('David W. Thomas').

-compile({no_auto_import, [node/1]}).
-export([load/0, node/1, nref/1, is_seed/1, all/0, erase/0]).
-export([anchor/1, placement/1, attribute_type/1]).
-export([seed_pairs/0, family/1, source_kinds/1, reciprocal/1]).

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
%%              | {error, {seed_label_mismatch, Nref, Attribute,
%%                         Expected, Actual | missing}}
%%
%% Reads every permanent-tier node and every seed label, checks the facts
%% stamped on the seed relationship labels against seed_pairs/0, then
%% stores nodes and labels in persistent_term.  Stores nothing on error.
%%---------------------------------------------------------------------
load() ->
	Rows = mnesia:dirty_select(nodes,
		[{#node{nref = '$1', _ = '_'}, [{'<', '$1', ?NREF_START}], ['$_']}]),
	Nodes = maps:from_list([{N#node.nref, N} || N <- Rows]),
	Labels = collect_labels(),
	case [{L, N} || {L, N} <- maps:to_list(Labels),
			not maps:is_key(N, Nodes)] of
		[] ->
			case check_label_facts(Nodes, Labels) of
				ok ->
					persistent_term:put(?KEY,
						#{nodes => Nodes, labels => Labels}),
					ok;
				{error, Reason} = Err ->
					logger:error("graphdb_seeds: a seed relationship label does "
						"not carry the facts this version expects: ~p.  The data "
						"directory (~ts) was probably created by an older "
						"version; seeds are not migrated, so move it aside and "
						"start again", [Reason, mnesia:system_info(directory)]),
					Err
			end;
		[{Label, Nref} | _] ->
			{error, {label_not_seed, Label, Nref}}
	end.

%% check_label_facts(Nodes, Labels) -> ok | {error, {seed_label_mismatch, ...}}
%% A pair whose worker is not running has no labels and is skipped, as is
%% everything when graphdb_attr, which owns the two attributes, is not.
check_label_facts(Nodes, #{source_kind := Sk, reciprocal_attribute := Ra}
		= Labels) ->
	Facts = lists:append(
		[[{A, source_kind, Sk, AK}, {A, reciprocal_attribute, Ra, B},
		  {B, source_kind, Sk, BK}, {B, reciprocal_attribute, Ra, A}]
			|| {LA, AK, LB, BK} <- seed_pairs(),
			   {ok, A} <- [maps:find(LA, Labels)],
			   {ok, B} <- [maps:find(LB, Labels)]]),
	first_mismatch(Facts, Nodes);
check_label_facts(_Nodes, _Labels) ->
	ok.

first_mismatch([], _Nodes) ->
	ok;
first_mismatch([{Nref, Name, Attr, Expected} | Rest], Nodes) ->
	#node{attribute_value_pairs = AVPs} = maps:get(Nref, Nodes),
	case [V || #{attribute := A, value := V} <- AVPs, A =:= Attr] of
		[Expected] ->
			first_mismatch(Rest, Nodes);
		[] ->
			{error, {seed_label_mismatch, Nref, Name, Expected, missing}};
		[Actual | _] ->
			{error, {seed_label_mismatch, Nref, Name, Expected, Actual}}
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


%%---------------------------------------------------------------------
%% seed_pairs() -> [{Label, SourceKinds, RecipLabel, RecipSourceKinds}]
%%
%% The authoritative facts about the seed relationship labels: which are
%% each other's reciprocal, and what kinds of node a row carrying each
%% label may start from.  A label's target kinds are its reciprocal's
%% source kinds.  The same facts are stamped on the nodes as AVPs, for
%% readers of the knowledge base; no check reads those.
%%
%% Template (31) is an AVP key, not an arc label, so it is not listed.
%%---------------------------------------------------------------------
-spec seed_pairs() -> [{atom(), [atom()], atom(), [atom()]}].
seed_pairs() ->
	[
		{arc_cat_child,     [category],            arc_cat_parent,    [category, instance]},
		{arc_attr_child,    [attribute, category], arc_attr_parent,   [attribute]},
		{arc_cls_child,     [class, category],     arc_cls_parent,    [class, template]},
		{arc_inst_child,    [instance, category],  arc_inst_parent,   [instance]},
		{arc_class_to_inst, [class],               arc_inst_to_class, [instance]},
		{applies_to,        [class],               applied_by,        [instance]}
	].

%% seed_label(Nref) -> {ok, SourceKinds, RecipLabel} | none
%% The seed_pairs/0 facts for a seed label.  A runtime nref is never listed.
seed_label(Nref) when is_integer(Nref), Nref < ?NREF_START ->
	Both = lists:append([[{A, AK, B}, {B, BK, A}]
		|| {A, AK, B, BK} <- seed_pairs()]),
	case [{Kinds, Recip} || {Label, Kinds, Recip} <- Both,
			nref(Label) =:= {ok, Nref}] of
		[{Kinds, Recip}] -> {ok, Kinds, Recip};
		[]               -> none
	end;
seed_label(_) ->
	none.


%%---------------------------------------------------------------------
%% family(Nref) -> 13 | 14 | 15 | 16 | none
%%
%% The relationship group (Category, Attribute, Class or Instance
%% Relationships) that Nref is, or sits under at any depth.  Needs no
%% cache, so it also answers while seeds are still being created.
%%---------------------------------------------------------------------
-spec family(term()) -> 13..16 | none.
family(Nref) when is_integer(Nref) ->
	family(Nref, []);
family(_) ->
	none.

family(Nref, _Visited)
		when Nref >= ?NREF_CAT_REL_ATTRS, Nref =< ?NREF_INST_REL_ATTRS ->
	Nref;
family(Nref, Visited) ->
	case not lists:member(Nref, Visited) andalso read_node(Nref) of
		{ok, #node{parents = [P | _]}} -> family(P, [Nref | Visited]);
		_                              -> none
	end.

%% A seed from the cache; anything else, or before the load, from Mnesia.
read_node(Nref) ->
	case node(Nref) of
		{ok, _} = Found -> Found;
		not_seed ->
			case mnesia:dirty_read(nodes, Nref) of
				[Node] -> {ok, Node};
				[]     -> not_found
			end
	end.


%%---------------------------------------------------------------------
%% source_kinds(Nref) -> [Kind]
%%
%% The kinds of node a row labelled Nref may start from: seed_pairs/0 for
%% a seed label, otherwise the one kind its family stands for.  [] for
%% anything that is not a relationship attribute, and for Template (31).
%%---------------------------------------------------------------------
-spec source_kinds(term()) -> [category | attribute | class | instance | template].
source_kinds(?ARC_TEMPLATE) ->
	[];
source_kinds(Nref) ->
	case seed_label(Nref) of
		{ok, Kinds, _Recip} -> Kinds;
		none                -> family_kinds(family(Nref))
	end.

family_kinds(?NREF_INST_REL_ATTRS) -> [instance];
family_kinds(?NREF_CLS_REL_ATTRS)  -> [class];
family_kinds(?NREF_ATTR_REL_ATTRS) -> [attribute];
family_kinds(_)                    -> [].


%%---------------------------------------------------------------------
%% reciprocal(Nref) -> {ok, PartnerNref} | unpaired
%%
%% The label that names the reverse direction: seed_pairs/0 for a seed
%% label; for a runtime label its reciprocal_attribute AVP, the only
%% record of which runtime labels were created together.  unpaired for a
%% grouping type, any other node or term, and with no cache loaded.
%%---------------------------------------------------------------------
-spec reciprocal(term()) -> {ok, integer()} | unpaired.
reciprocal(Nref) when is_integer(Nref), Nref >= ?NREF_START ->
	case {nref(reciprocal_attribute), mnesia:dirty_read(nodes, Nref)} of
		{{ok, RaAttr}, [#node{kind = attribute, attribute_value_pairs = AVPs}]} ->
			case [V || #{attribute := A, value := V} <- AVPs, A =:= RaAttr] of
				[Partner] -> {ok, Partner};
				_         -> unpaired
			end;
		_ ->
			unpaired
	end;
reciprocal(Nref) ->
	case seed_label(Nref) of
		{ok, _Kinds, RecipLabel} ->
			case nref(RecipLabel) of
				{ok, _} = Found -> Found;
				not_seed        -> unpaired
			end;
		none ->
			unpaired
	end.
