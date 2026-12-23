%%---------------------------------------------------------------------
%% Copyright (c) 2008 SeerStone, Inc.
%% Copyright (c) 2026 David W. Thomas
%% SPDX-License-Identifier: GPL-2.0-or-later
%%---------------------------------------------------------------------
%% Author: Dallas Noyes
%% Created: *** 2008
%% Description: graphdb_attr manages the environment attribute library.
%%				Creates and retrieves name attributes, literal
%%				attributes, relationship attributes (arc labels), and
%%				relationship-type groupings.  Attribute nodes live in
%%				the Mnesia `nodes` table with kind=attribute and a
%%				taxonomic parent in the attribute library tree (parent
%%				arcs in the attribute subtree are kind=taxonomy --
%%				refinement of kind, not part-whole).
%%
%%				On first startup, graphdb_attr seeds five runtime
%%				literal attributes under the `Literals` subtree (nref
%%				7): `literal_type`, `target_kind`, `relationship_avp`,
%%				`attribute_type`, and `instantiable`.  Subsequent
%%				startups detect the existing seeds by name and cache
%%				their nrefs in the gen_server state.
%%
%%				`attribute_type` is stamped as an AVP on every
%%				attribute node (value :: name | literal | relationship)
%%				so the type is read directly from the node rather than
%%				inferred by walking the parent chain.  Bootstrap
%%				attribute nodes are retro-stamped at init/1 time
%%				based on their position under the Names (6) / Literals
%%				(7) / Relationships (8) subtree.
%%---------------------------------------------------------------------
%% Revision History
%%---------------------------------------------------------------------
%% Rev PA1 Date: *** 2008 Author: Dallas Noyes (dallas.noyes@gmail.com)
%% Stub implementation.
%%---------------------------------------------------------------------
%% Rev A Date: April 2026 Author: (completion of Dallas Noyes's design)
%% Initial implementation: attribute library over Mnesia.  Provides
%% create_name_attribute/1, create_literal_attribute/2,
%% create_relationship_attribute_pair/3, create_relationship_type/1,
%% get_attribute/1, list_attributes/0, list_relationship_types/0.
%% Seeds literal_type, target_kind, and relationship_avp at init.
%%---------------------------------------------------------------------
%% Rev B Date: November 2026 Author: (completion of Dallas Noyes's design)
%% Seed freeze: retro-stamp and the Template marker abort with
%% {permanent_node_immutable, Nref} rather than rewrite a cached seed;
%% retro_stamp_attribute_types/0 returns that error without crashing.
%%---------------------------------------------------------------------
%% Rev C Date: December 2026 Author: (completion of Dallas Noyes's design)
%% Attribute placement: seeds the Instance Literals group under
%% Literals (7).  Default parents are now 12 for names, Instance
%% Literals for literals and 16 for relationships.
%% list_relationship_types/0 returns runtime types at any depth.  In the
%% runtime phase every creator is gated by the parent's seed group and
%% answers {parent_not_allowed, AttrType, ParentNref} outside it.
%%---------------------------------------------------------------------
%% Rev D Date: December 2026 Author: (completion of Dallas Noyes's design)
%% Relationship label pairs: seeds source_kind and reciprocal_attribute,
%% and stamps both on every arc label, seed or runtime.
%% check_connection_labels/4 checks the labels of a proposed connection.
%%---------------------------------------------------------------------
-module(graphdb_attr).
-behaviour(gen_server).


%%---------------------------------------------------------------------
%% Module Attributes
%%---------------------------------------------------------------------
-revision('Revision: A ').
-created('Date: *** 2008').
-created_by('dallas.noyes@gmail.com').
%%-modified('Date: April 2026').


%%---------------------------------------------------------------------
%% Include files
%%---------------------------------------------------------------------
-include_lib("graphdb/include/graphdb_nrefs.hrl").

%%---------------------------------------------------------------------
%% Macro Functions
%%---------------------------------------------------------------------
%% NYI - Not Yet Implemented
%%	F = {fun,{Arg1,Arg2,...}}
%%
%% UEM - UnExpected Message
%%	F = {fun,{Arg1,Arg2,...}}
%%	X = Message
%%---------------------------------------------------------------------
-define(NYI(F), (begin
					io:format("*** NYI ~p ~p ~p~n",[?MODULE, ?LINE, F]),
					exit(nyi)
				 end)).
-define(UEM(F, X), (begin
					io:format("*** UEM ~p:~p ~p ~p~n",[?MODULE, F, ?LINE, X]),
					exit(uem)
				 end)).


%%---------------------------------------------------------------------
%% Record Definitions
%%---------------------------------------------------------------------
-record(node, {
	nref,					%% integer() -- primary key
	kind,					%% category | attribute | class | instance | template
	parents = [],			%% [integer()] -- cache of parent arcs (composition/taxonomy)
	classes = [],			%% [integer()] -- cache of instantiation arcs (instances only)
	attribute_value_pairs	%% [#{attribute => Nref, value => term()}]
}).

-record(relationship, {
	id,						%% integer() -- primary key
	kind,					%% taxonomy | composition | connection | instantiation
	source_nref,			%% integer() -- arc origin
	characterization,		%% integer() -- arc label (an attribute nref)
	target_nref,			%% integer() -- arc target
	reciprocal,				%% integer() -- arc label as seen from target back
	avps					%% [#{attribute => Nref, value => term()}]
}).

-record(state, {
	attribute_literals_group_nref,	%% integer() -- Attribute Literals sub-group
	instance_literals_group_nref,	%% integer() -- Instance Literals sub-group
	literal_type_nref,				%% integer() -- seeded literal attribute
	target_kind_nref,				%% integer() -- seeded literal attribute
	relationship_avp_nref,			%% integer() -- seeded literal attribute
	attribute_type_nref,			%% integer() -- seeded literal attribute
	instantiable_nref,				%% integer() -- seeded marker literal attribute
	retired_nref,					%% integer() -- seeded `retired` lifecycle marker
	remote_project_nref,			%% integer() -- seeded `remote_project` proxy literal
	remote_nref_nref,				%% integer() -- seeded `remote_nref` proxy literal
	source_kind_nref,				%% integer() -- seeded label-fact literal
	reciprocal_attribute_nref		%% integer() -- seeded label-fact literal
}).


%%---------------------------------------------------------------------
%% Exported Functions
%%---------------------------------------------------------------------
%%---------------------------------------------------------------------
%% Exports External API
%%---------------------------------------------------------------------
-export([
		start_link/0,
		%% Creators
		create_value_attribute/4,
		create_name_attribute/1,
		create_name_attribute/2,
		create_literal_attribute/2,
		create_literal_attribute/3,
		create_relationship_attribute_pair/3,
		create_relationship_attribute_pair/4,
		create_relationship_type/1,
		create_relationship_type/2,
		%% Lookups
		get_attribute/1,
		list_attributes/0,
		list_relationship_types/0,
		attribute_type_of/1,
		%% Label check (plain function, safe inside a transaction)
		check_connection_labels/4,
		%% Seeded nref accessors
		seeded_nrefs/0,
		%% Cross-worker stamping
		retro_stamp_attribute_types/0,
		%% Cross-worker lookup (graphdb_language, graphdb_rules init/1 seeding)
		find_attribute_by_name/2
		]).

%%---------------------------------------------------------------------
%% Exports Behaviour Callback for -behaviour(gen_server).
%%---------------------------------------------------------------------
-export([
		init/1,
		handle_call/3,
		handle_cast/2,
		handle_info/2,
		terminate/2,
		code_change/3
		]).

%%---------------------------------------------------------------------
%% Test-only exports
%%---------------------------------------------------------------------
-ifdef(TEST).
-export([
		valid_target_kind/1
		]).
-endif.


%%=============================================================================
%% Exported External API Functions
%%=============================================================================

start_link() ->
	gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).


%%-----------------------------------------------------------------------------
%% create_value_attribute(Name, AttrType, TypeArgs, ParentNref) ->
%%     {ok, Nref} | {error, term()}
%%
%% Canonical single-node attribute creator.  AttrType is one of
%% name | literal | relationship.  TypeArgs is interpreted per AttrType:
%% [] for name and relationship; [LiteralType] for literal (the literal
%% value-type atom, stamped under the seeded `literal_type` attribute).
%% ParentNref must name an existing kind=attribute node, or be the atom
%% `default` for the type's default parent: Instance Name Attributes (12)
%% for name, the seeded Instance Literals group for literal, Instance
%% Relationships (16) for relationship.
%%
%% In the runtime phase the parent must also sit in a seed group that
%% accepts AttrType, otherwise {error, {parent_not_allowed, AttrType,
%% ParentNref}}.  This holds for every creator below.
%%-----------------------------------------------------------------------------
create_value_attribute(Name, AttrType, TypeArgs, ParentNref) ->
	gen_server:call(?MODULE,
		{create_value_attribute, Name, AttrType, TypeArgs, ParentNref}).

%%-----------------------------------------------------------------------------
%% create_name_attribute(Name)            -> default parent 12
%% create_name_attribute(Name, ParentNref)
%%-----------------------------------------------------------------------------
create_name_attribute(Name) ->
	create_value_attribute(Name, name, [], default).

create_name_attribute(Name, ParentNref) ->
	create_value_attribute(Name, name, [], ParentNref).

%%-----------------------------------------------------------------------------
%% create_literal_attribute(Name, Type)             -> default Instance Literals
%% create_literal_attribute(Name, Type, ParentNref)
%%-----------------------------------------------------------------------------
create_literal_attribute(Name, Type) ->
	create_value_attribute(Name, literal, [Type], default).

create_literal_attribute(Name, Type, ParentNref) ->
	create_value_attribute(Name, literal, [Type], ParentNref).


%%-----------------------------------------------------------------------------
%% create_relationship_attribute_pair(Name, ReciprocalName, TargetKind) ->
%%     {ok, {Nref, ReciprocalNref}} | {error, term()}
%%
%% Creates a reciprocal pair of arc label attribute nodes under the
%% default parent, Instance Relationships (nref 16).
%%-----------------------------------------------------------------------------
create_relationship_attribute_pair(Name, ReciprocalName, TargetKind) ->
	create_relationship_attribute_pair(Name, ReciprocalName, TargetKind,
		default).

%%-----------------------------------------------------------------------------
%% create_relationship_attribute_pair(Name, ReciprocalName, TargetKind,
%%                                    ParentNref) ->
%%     {ok, {Nref, ReciprocalNref}} | {error, term()}
%%
%% As /3 but files both arc-label nodes under ParentNref.  ParentNref
%% must name an existing kind=attribute node (validated server-side);
%% typically Instance Relationships (16) or a runtime type below it.
%%-----------------------------------------------------------------------------
create_relationship_attribute_pair(Name, ReciprocalName, TargetKind, ParentNref) ->
	case valid_target_kind(TargetKind) of
		true ->
			gen_server:call(?MODULE,
				{create_relationship_attribute_pair, Name, ReciprocalName,
					TargetKind, ParentNref});
		false ->
			{error, {invalid_target_kind, TargetKind}}
	end.


%%-----------------------------------------------------------------------------
%% create_relationship_type(Name)            -> default parent 16
%% create_relationship_type(Name, ParentNref) -- grouping/bucket node
%%-----------------------------------------------------------------------------
create_relationship_type(Name) ->
	create_value_attribute(Name, relationship, [], default).

create_relationship_type(Name, ParentNref) ->
	create_value_attribute(Name, relationship, [], ParentNref).


%%-----------------------------------------------------------------------------
%% get_attribute(Nref) -> {ok, #node{}} | {error, not_found | term()}
%%
%% Returns the attribute node identified by Nref.  Only nodes of
%% kind=attribute are returned; any other kind yields
%% {error, not_an_attribute}.
%%-----------------------------------------------------------------------------
get_attribute(Nref) ->
	gen_server:call(?MODULE, {get_attribute, Nref}).


%%-----------------------------------------------------------------------------
%% list_attributes() -> {ok, [#node{}]} | {error, term()}
%%
%% Returns every node with kind=attribute currently in the Mnesia
%% `nodes` table.  Includes bootstrap attributes and any runtime
%% additions.
%%-----------------------------------------------------------------------------
list_attributes() ->
	gen_server:call(?MODULE, list_attributes).


%%-----------------------------------------------------------------------------
%% list_relationship_types() -> {ok, [#node{}]} | {error, term()}
%%
%% Returns the four bootstrap buckets (nrefs 13-16) plus every runtime
%% grouping node made by create_relationship_type/1,2, at any depth.
%% Arc labels (reciprocal pairs) are not types and are left out.
%%-----------------------------------------------------------------------------
list_relationship_types() ->
	gen_server:call(?MODULE, list_relationship_types).


%%-----------------------------------------------------------------------------
%% attribute_type_of(Nref) ->
%%     {ok, name | literal | relationship}
%%   | {error, not_found | not_an_attribute | no_attribute_type | term()}
%%
%% Reads the `attribute_type` AVP from an attribute node and returns
%% the kind directly -- no parent-chain walk.  Stamped on every
%% attribute by graphdb_attr at creation; bootstrap attribute nodes
%% are retro-stamped at init/1.
%%-----------------------------------------------------------------------------
attribute_type_of(Nref) ->
	gen_server:call(?MODULE, {attribute_type_of, Nref}).


%%-----------------------------------------------------------------------------
%% check_connection_labels(Char, Recip, SourceKind, TargetKind) ->
%%     ok | {error, Reason}
%%
%% Whether Char and Recip may label a connection from a node of SourceKind
%% to one of TargetKind.  First failure wins:
%%
%%   {structural_arc_label, N}               N is one of the scaffold labels
%%                                           21-31, which the kernel writes
%%   {characterization_not_paired, Char}     Char is no label (a type, say)
%%   {reciprocal_mismatch, Char, Recip}      Recip is not Char's partner
%%   {source_kind_mismatch, Allowed, Kind}   Allowed is a list of kinds
%%   {target_kind_mismatch, Allowed, Kind}   as above; what Recip may start
%%                                           from is what Char may end at
%%
%% A plain function: no gen_server call, so it may run inside a transaction.
%% The caller has checked that both nrefs are attributes.
%%-----------------------------------------------------------------------------
check_connection_labels(Char, _Recip, _SourceKind, _TargetKind)
		when Char >= ?ARC_CAT_PARENT, Char =< ?ARC_TEMPLATE ->
	{error, {structural_arc_label, Char}};
check_connection_labels(_Char, Recip, _SourceKind, _TargetKind)
		when Recip >= ?ARC_CAT_PARENT, Recip =< ?ARC_TEMPLATE ->
	{error, {structural_arc_label, Recip}};
check_connection_labels(Char, Recip, SourceKind, TargetKind) ->
	case graphdb_seeds:reciprocal(Char) of
		{ok, Recip} ->
			check_end_kinds(graphdb_seeds:source_kinds(Char), SourceKind,
				graphdb_seeds:source_kinds(Recip), TargetKind);
		{ok, _Other} ->
			{error, {reciprocal_mismatch, Char, Recip}};
		unpaired ->
			{error, {characterization_not_paired, Char}}
	end.

check_end_kinds(SourceKinds, SourceKind, TargetKinds, TargetKind) ->
	case {lists:member(SourceKind, SourceKinds),
			lists:member(TargetKind, TargetKinds)} of
		{true, true} -> ok;
		{false, _}   -> {error, {source_kind_mismatch, SourceKinds, SourceKind}};
		{true, _}    -> {error, {target_kind_mismatch, TargetKinds, TargetKind}}
	end.


%%-----------------------------------------------------------------------------
%% seeded_nrefs() -> {ok, #{attribute_literals_group => integer(),
%%                          instance_literals_group  => integer(),
%%                          literal_type             => integer(),
%%                          target_kind              => integer(),
%%                          relationship_avp         => integer(),
%%                          attribute_type           => integer(),
%%                          instantiable             => integer(),
%%                          retired                  => integer(),
%%                          remote_project           => integer(),
%%                          remote_nref              => integer(),
%%                          source_kind              => integer(),
%%                          reciprocal_attribute     => integer()}}
%%
%% Returns the nrefs of the Attribute Literals and Instance Literals
%% sub-groups and the seeded runtime literal attributes.  Primarily intended for other
%% graphdb workers and integration tests.
%%-----------------------------------------------------------------------------
seeded_nrefs() ->
	gen_server:call(?MODULE, seeded_nrefs).


%%-----------------------------------------------------------------------------
%% retro_stamp_attribute_types() -> ok | {error, term()}
%%
%% Re-runs `retro_stamp_bootstrap_attribute_types/1` against the
%% currently-cached `attribute_type` literal-attribute nref.  Other
%% workers (graphdb_language, future graphdb_rules) call this after
%% their own `init/1` seeds attribute-kind nodes so the new nodes
%% receive the `attribute_type` AVP.
%%-----------------------------------------------------------------------------
retro_stamp_attribute_types() ->
	gen_server:call(?MODULE, retro_stamp_attribute_types).


%%=============================================================================
%% gen_server Behaviour Callbacks
%%=============================================================================

%%-----------------------------------------------------------------------------
%% init/1
%%
%% Ensures the three seeded literal attributes exist in the
%% ontology and caches their nrefs in state.  Idempotent:
%% on restart, detects the existing seeds by name under the Literals
%% subtree and reuses their nrefs.
%%-----------------------------------------------------------------------------
init([]) ->
	try
		AttrLitNref = ensure_seed("Attribute Literals", ?NREF_LITERALS),
		State = #state{
			attribute_literals_group_nref = AttrLitNref,
			instance_literals_group_nref  =
				ensure_seed("Instance Literals", ?NREF_LITERALS),
			literal_type_nref     = ensure_seed("literal_type", AttrLitNref),
			target_kind_nref      = ensure_seed("target_kind", AttrLitNref),
			relationship_avp_nref = ensure_seed("relationship_avp", AttrLitNref),
			attribute_type_nref   = ensure_seed("attribute_type", AttrLitNref),
			instantiable_nref     = ensure_seed("instantiable", AttrLitNref),
			retired_nref          = ensure_seed("retired", AttrLitNref),
			remote_project_nref   = ensure_seed("remote_project", AttrLitNref),
			remote_nref_nref      = ensure_seed("remote_nref", AttrLitNref),
			source_kind_nref      = ensure_seed("source_kind", AttrLitNref),
			reciprocal_attribute_nref =
				ensure_seed("reciprocal_attribute", AttrLitNref)
		},
		ok = ensure_template_avp_marker(State#state.relationship_avp_nref),
		ok = retro_stamp_bootstrap_attribute_types(
			State#state.attribute_type_nref),
		ok = stamp_seed_labels(State),
		logger:info("graphdb_attr: started (attribute_literals_group=~p, "
			"instance_literals_group=~p, literal_type=~p, target_kind=~p, relationship_avp=~p, "
			"attribute_type=~p, instantiable=~p, retired=~p, "
			"remote_project=~p, remote_nref=~p, source_kind=~p, "
			"reciprocal_attribute=~p)",
			[AttrLitNref, State#state.instance_literals_group_nref,
			 State#state.literal_type_nref,
			 State#state.target_kind_nref, State#state.relationship_avp_nref,
			 State#state.attribute_type_nref, State#state.instantiable_nref,
			 State#state.retired_nref, State#state.remote_project_nref,
			 State#state.remote_nref_nref, State#state.source_kind_nref,
			 State#state.reciprocal_attribute_nref]),
		{ok, State}
	catch
		throw:{error, Reason} ->
			logger:error("graphdb_attr: seeding failed: ~p", [Reason]),
			{stop, {seed_failed, Reason}}
	end.


%%-----------------------------------------------------------------------------
%% handle_call/3 -- Creators
%%-----------------------------------------------------------------------------
handle_call({create_value_attribute, Name, AttrType, TypeArgs, Parent},
		_From, State) ->
	ParentNref = resolve_parent(AttrType, Parent, State),
	Reply = case check_value_attribute(Name, AttrType, TypeArgs, ParentNref) of
		ok ->
			do_create_value_attribute(Name, AttrType, TypeArgs, ParentNref,
				State);
		{error, _} = Err ->
			Err
	end,
	{reply, Reply, State};

handle_call({create_relationship_attribute_pair, Name, ReciprocalName,
		TargetKind, Parent},
		_From, #state{target_kind_nref = TkAttr} = State) ->
	ParentNref = resolve_parent(relationship, Parent, State),
	Reply = case check_parent(relationship, ParentNref,
			[Name, ReciprocalName]) of
		ok ->
			case pair_kinds(Name, ReciprocalName, ParentNref) of
				{ok, Kinds} ->
					Extra = [#{attribute => TkAttr, value => TargetKind},
							 attr_type_avp(relationship, State)],
					do_create_relationship_attribute_pair(Name, ReciprocalName,
						Extra, Kinds, ParentNref, State);
				{error, _} = Err ->
					Err
			end;
		{error, _} = Err ->
			Err
	end,
	{reply, Reply, State};

%%-----------------------------------------------------------------------------
%% handle_call/3 -- Lookups
%%-----------------------------------------------------------------------------
handle_call({get_attribute, Nref}, _From, State) ->
	{reply, do_get_attribute(Nref), State};

handle_call(list_attributes, _From, State) ->
	{reply, do_list_attributes(), State};

handle_call(list_relationship_types, _From, State) ->
	{reply, do_list_relationship_types(State), State};

handle_call({attribute_type_of, Nref}, _From,
		#state{attribute_type_nref = AtAttr} = State) ->
	{reply, do_attribute_type_of(Nref, AtAttr), State};

handle_call(seeded_nrefs, _From, State) ->
	Reply = {ok, #{
		attribute_literals_group => State#state.attribute_literals_group_nref,
		instance_literals_group  => State#state.instance_literals_group_nref,
		literal_type     => State#state.literal_type_nref,
		target_kind      => State#state.target_kind_nref,
		relationship_avp => State#state.relationship_avp_nref,
		attribute_type   => State#state.attribute_type_nref,
		instantiable     => State#state.instantiable_nref,
		retired          => State#state.retired_nref,
		remote_project   => State#state.remote_project_nref,
		remote_nref      => State#state.remote_nref_nref,
		source_kind      => State#state.source_kind_nref,
		reciprocal_attribute => State#state.reciprocal_attribute_nref
	}},
	{reply, Reply, State};

handle_call(retro_stamp_attribute_types, _From,
		#state{attribute_type_nref = AtAttr} = State) ->
	Reply = try retro_stamp_bootstrap_attribute_types(AtAttr)
	catch throw:{error, _} = Err -> Err
	end,
	{reply, Reply, State};

handle_call(Request, From, State) ->
	?UEM(handle_call, {Request, From, State}),
	{noreply, State}.

handle_cast(Message, State) ->
	?UEM(handle_cast, {Message, State}),
	{noreply, State}.

handle_info(Info, State) ->
	?UEM(handle_info, {Info, State}),
	{noreply, State}.

terminate(_Reason, _State) ->
	ok.

code_change(_OldVsn, State, _Extra) ->
	?NYI(code_change),
	{ok, State}.


%%=============================================================================
%% Internal Functions
%%=============================================================================

%%-----------------------------------------------------------------------------
%% valid_target_kind(TargetKind) -> boolean()
%%-----------------------------------------------------------------------------
valid_target_kind(category)  -> true;
valid_target_kind(attribute) -> true;
valid_target_kind(class)     -> true;
valid_target_kind(instance)  -> true;
valid_target_kind(_)         -> false.


%%-----------------------------------------------------------------------------
%% ensure_seed(Name, ParentNref) -> Nref
%%
%% Looks up an existing attribute by name under ParentNref; if not
%% found, creates it (node + taxonomy arc pair).  Throws {error, Reason}
%% on failure.  Caller chooses the parent -- typically a sub-group node
%% under Literals (7) or the Literals root itself.
%%-----------------------------------------------------------------------------
ensure_seed(Name, ParentNref) ->
	case find_attribute_by_name(ParentNref, Name) of
		{ok, Nref} ->
			Nref;
		not_found ->
			case do_create_attribute(Name, ParentNref, []) of
				{ok, Nref}       -> Nref;
				{error, Reason}  -> throw({error, Reason})
			end
	end.


%%-----------------------------------------------------------------------------
%% find_attribute_by_name(ParentNref, Name) -> {ok, Nref} | not_found
%%
%% Finds an attribute-kind child of ParentNref whose name AVP matches
%% Name.  Uses the parent index for O(1) lookup.  Returns the first
%% match; duplicate names are not expected in a well-formed library.
%%-----------------------------------------------------------------------------
find_attribute_by_name(ParentNref, Name) ->
	F = fun() ->
		Children = downward_children_by_arc(ParentNref, ?ARC_ATTR_CHILD,
			taxonomy),
		case lists:search(fun(N) -> node_has_name(N, Name) end, Children) of
			{value, #node{nref = Nref}} -> {ok, Nref};
			false                       -> not_found
		end
	end,
	case graphdb_mgr:transaction(F) of
		{ok, Result}    -> Result;
		{error, Reason} -> throw({error, Reason})
	end.


%%-----------------------------------------------------------------------------
%% node_has_name(Node, Name) -> boolean()
%%-----------------------------------------------------------------------------
node_has_name(#node{attribute_value_pairs = AVPs}, Name) ->
	lists:any(fun
		(#{attribute := ?NAME_ATTR_ATTRIBUTE, value := V}) -> V =:= Name;
		(_) -> false
	end, AVPs).


%%-----------------------------------------------------------------------------
%% do_create_attribute(Name, ParentNref, ExtraAVPs) ->
%%     {ok, Nref} | {error, term()}
%%
%% Allocates an nref, builds the attribute node record with the name
%% AVP plus any extras, allocates two relationship ids for the
%% taxonomy parent/child arc pair, and writes all three rows in a
%% single Mnesia transaction.
%%
%% All nref_server:get_nref/0 (node nrefs) and rel_id_server:get_id/0
%% (relationship IDs) calls are issued OUTSIDE the Mnesia transaction
%% to avoid side-effects on transaction retry.
%%-----------------------------------------------------------------------------
do_create_attribute(Name, ParentNref, ExtraAVPs) ->
	Nref = graphdb_nref:get_next(),
	NameAVP = #{attribute => ?NAME_ATTR_ATTRIBUTE, value => Name},
	Node = #node{
		nref = Nref,
		kind = attribute,
		parents = [ParentNref],
		attribute_value_pairs = [NameAVP | ExtraAVPs]
	},
	{Id1, Id2} = rel_id_server:get_id_pair(),
	P2C = #relationship{
		id = Id1,
		kind = taxonomy,
		source_nref = ParentNref,
		characterization = ?ARC_ATTR_CHILD,
		target_nref = Nref,
		reciprocal = ?ARC_ATTR_PARENT,
		avps = []
	},
	C2P = #relationship{
		id = Id2,
		kind = taxonomy,
		source_nref = Nref,
		characterization = ?ARC_ATTR_PARENT,
		target_nref = ParentNref,
		reciprocal = ?ARC_ATTR_CHILD,
		avps = []
	},
	Txn = fun() ->
		ok = mnesia:write(nodes, Node, write),
		ok = mnesia:write(relationships, P2C, write),
		ok = mnesia:write(relationships, C2P, write)
	end,
	case graphdb_mgr:transaction(Txn) of
		{ok, ok}         -> {ok, Nref};
		{error, _} = Err -> Err
	end.


%%-----------------------------------------------------------------------------
%% do_create_value_attribute(Name, AttrType, TypeArgs, ParentNref, State) ->
%%     {ok, Nref} | {error, term()}
%%
%% Builds the attribute_type AVP (and, for literals, the literal_type
%% AVP) from gen_server state, then writes one attribute node + taxonomy
%% arc pair via do_create_attribute/3.  The request has already passed
%% check_value_attribute/4.
%%-----------------------------------------------------------------------------
do_create_value_attribute(Name, name, [], ParentNref, State) ->
	Extra = [attr_type_avp(name, State)],
	do_create_attribute(Name, ParentNref, Extra);
do_create_value_attribute(Name, relationship, [], ParentNref, State) ->
	Extra = [attr_type_avp(relationship, State)],
	do_create_attribute(Name, ParentNref, Extra);
do_create_value_attribute(Name, literal, [LiteralType], ParentNref,
		#state{literal_type_nref = LtAttr} = State) ->
	Extra = [#{attribute => LtAttr, value => LiteralType},
			 attr_type_avp(literal, State)],
	do_create_attribute(Name, ParentNref, Extra).


%%-----------------------------------------------------------------------------
%% check_value_attribute(Name, AttrType, TypeArgs, ParentNref) ->
%%     ok | {error, term()}
%%
%% Everything that can refuse a single-node creation, run before any nref
%% or relationship id is allocated: the request shape first, then the
%% parent.
%%-----------------------------------------------------------------------------
check_value_attribute(Name, AttrType, TypeArgs, ParentNref) ->
	case check_type_args(AttrType, TypeArgs) of
		ok               -> check_parent(AttrType, ParentNref, [Name]);
		{error, _} = Err -> Err
	end.

%% TypeArgs is [] for name | relationship and [LiteralType] for literal.
check_type_args(name, [])         -> ok;
check_type_args(relationship, []) -> ok;
check_type_args(literal, [_])     -> ok;
check_type_args(AttrType, TypeArgs)
		when AttrType =:= name; AttrType =:= literal;
			 AttrType =:= relationship ->
	{error, {bad_type_args, AttrType, TypeArgs}};
check_type_args(AttrType, _TypeArgs) ->
	{error, {bad_attribute_type, AttrType}}.


%%-----------------------------------------------------------------------------
%% do_create_relationship_attribute_pair(FwdName, RevName, ExtraAVPs,
%%         {FwdKinds, RevKinds}, ParentNref, State) ->
%%     {ok, {FwdNref, RevNref}} | {error, term()}
%%
%% Atomically creates a reciprocal pair of arc-label attribute nodes
%% under ParentNref.  Both nodes plus all four taxonomy arc rows
%% (parent->child + child->parent for each direction) are written
%% inside a single Mnesia transaction so a mid-pair abort cannot leave
%% the database with an orphan half-pair.  Each node records its own
%% source kinds and the other node's nref.
%%-----------------------------------------------------------------------------
do_create_relationship_attribute_pair(FwdName, RevName, ExtraAVPs,
		{FwdKinds, RevKinds}, ParentNref, State) ->
	FwdNref = graphdb_nref:get_next(),
	RevNref = graphdb_nref:get_next(),
	{Id1, Id2} = rel_id_server:get_id_pair(),
	{Id3, Id4} = rel_id_server:get_id_pair(),
	FwdAVPs = [#{attribute => ?NAME_ATTR_ATTRIBUTE, value => FwdName}
		| ExtraAVPs] ++ label_avps(FwdKinds, RevNref, State),
	RevAVPs = [#{attribute => ?NAME_ATTR_ATTRIBUTE, value => RevName}
		| ExtraAVPs] ++ label_avps(RevKinds, FwdNref, State),
	FwdNode = #node{
		nref = FwdNref,
		kind = attribute,
		parents = [ParentNref],
		attribute_value_pairs = FwdAVPs
	},
	RevNode = #node{
		nref = RevNref,
		kind = attribute,
		parents = [ParentNref],
		attribute_value_pairs = RevAVPs
	},
	FwdP2C = #relationship{
		id = Id1, kind = taxonomy,
		source_nref = ParentNref, characterization = ?ARC_ATTR_CHILD,
		target_nref = FwdNref, reciprocal = ?ARC_ATTR_PARENT, avps = []
	},
	FwdC2P = #relationship{
		id = Id2, kind = taxonomy,
		source_nref = FwdNref, characterization = ?ARC_ATTR_PARENT,
		target_nref = ParentNref, reciprocal = ?ARC_ATTR_CHILD, avps = []
	},
	RevP2C = #relationship{
		id = Id3, kind = taxonomy,
		source_nref = ParentNref, characterization = ?ARC_ATTR_CHILD,
		target_nref = RevNref, reciprocal = ?ARC_ATTR_PARENT, avps = []
	},
	RevC2P = #relationship{
		id = Id4, kind = taxonomy,
		source_nref = RevNref, characterization = ?ARC_ATTR_PARENT,
		target_nref = ParentNref, reciprocal = ?ARC_ATTR_CHILD, avps = []
	},
	Txn = fun() ->
		ok = mnesia:write(nodes, FwdNode, write),
		ok = mnesia:write(nodes, RevNode, write),
		ok = mnesia:write(relationships, FwdP2C, write),
		ok = mnesia:write(relationships, FwdC2P, write),
		ok = mnesia:write(relationships, RevP2C, write),
		ok = mnesia:write(relationships, RevC2P, write)
	end,
	case graphdb_mgr:transaction(Txn) of
		{ok, ok}         -> {ok, {FwdNref, RevNref}};
		{error, _} = Err -> Err
	end.


%%-----------------------------------------------------------------------------
%% pair_kinds(Name, ReciprocalName, ParentNref) ->
%%     {ok, {SourceKinds, RecipSourceKinds}} | {error, term()}
%%
%% The source_kind values for a new pair.  A pair graphdb_seeds:seed_pairs/0
%% lists takes the listed kinds while seeds are being created (the
%% permanent phase); every other pair takes its family's kind at both ends.
%%-----------------------------------------------------------------------------
pair_kinds(Name, ReciprocalName, ParentNref) ->
	Listed = [{Kinds, RecipKinds}
		|| {Label, Kinds, Recip, RecipKinds} <- graphdb_seeds:seed_pairs(),
		   graphdb_nref:phase() =:= permanent,
		   atom_to_list(Label) =:= Name,
		   atom_to_list(Recip) =:= ReciprocalName],
	case {Listed, graphdb_seeds:source_kinds(ParentNref)} of
		{[Kinds], _} -> {ok, Kinds};
		{[], []}     -> {error, {no_label_family, ParentNref}};
		{[], Kinds}  -> {ok, {Kinds, Kinds}}
	end.

%% label_avps(SourceKinds, ReciprocalNref, State) -> [AVP]
label_avps(SourceKinds, ReciprocalNref, State) ->
	[#{attribute => State#state.source_kind_nref, value => SourceKinds},
	 #{attribute => State#state.reciprocal_attribute_nref,
	   value => ReciprocalNref}].


%%-----------------------------------------------------------------------------
%% resolve_parent(AttrType, Parent, State) -> ParentNref
%%
%% Turns the atom `default` into the default parent for AttrType; any other
%% term passes through for validation.  Resolved from gen_server state, not
%% the seed cache, so it also works in the permanent phase.
%%-----------------------------------------------------------------------------
resolve_parent(name, default, _State) ->
	?NREF_INST_NAME_ATTRS;
resolve_parent(literal, default, State) ->
	State#state.instance_literals_group_nref;
resolve_parent(relationship, default, _State) ->
	?NREF_INST_REL_ATTRS;
resolve_parent(_AttrType, Parent, _State) ->
	Parent.


%%-----------------------------------------------------------------------------
%% check_parent(AttrType, ParentNref, Names) -> ok | {error, term()}
%%
%% ParentNref must be an existing attribute node and, in the runtime
%% phase, sit in a seed group that accepts AttrType.  Names are the
%% attributes about to be created, for the warning.
%%-----------------------------------------------------------------------------
check_parent(AttrType, ParentNref, Names) ->
	case validate_parent(ParentNref) of
		ok               -> check_placement(AttrType, ParentNref, Names);
		{error, _} = Err -> Err
	end.

%% validate_parent(ParentNref) -> ok | {error, term()}
%% Confirms ParentNref names an existing kind=attribute node.  A seed is
%% read from the seed cache, any other node from Mnesia.
validate_parent(ParentNref) ->
	case parent_node(ParentNref) of
		{ok, #node{kind = attribute}} -> ok;
		{ok, #node{kind = K}}         -> {error, {parent_not_attribute, K}};
		not_found -> {error, {parent_not_found, ParentNref}}
	end.

%% The integer guard matters: graphdb_seeds:node/1 also accepts a label.
parent_node(Nref) when is_integer(Nref) ->
	case graphdb_seeds:node(Nref) of
		{ok, _} = Found -> Found;
		not_seed ->
			case mnesia:dirty_read(nodes, Nref) of
				[Node] -> {ok, Node};
				[]     -> not_found
			end
	end;
parent_node(_) ->
	not_found.


%%-----------------------------------------------------------------------------
%% check_placement(AttrType, ParentNref, Names) -> ok | {error, term()}
%%
%% The placement gate: the nearest seed at or above ParentNref decides
%% whether an AttrType attribute may be created there
%% (graphdb_seeds:placement/1).  Families 14 and 15 are allowed with a
%% warning, to show whether anyone needs them.
%%
%% Runtime phase only: worker init/1s seed through these same creators in
%% the permanent phase.  In the runtime phase an unloaded seed cache gives
%% no anchor, so the gate refuses rather than lets through.
%%-----------------------------------------------------------------------------
check_placement(AttrType, ParentNref, Names) ->
	case graphdb_nref:phase() of
		permanent -> ok;
		runtime   -> check_runtime_placement(AttrType, ParentNref, Names)
	end.

check_runtime_placement(AttrType, ParentNref, Names) ->
	case anchor_placement(ParentNref) of
		{_Anchor, {AttrType, allow}} ->
			ok;
		{Anchor, {AttrType, warn}} ->
			logger:warning("graphdb_attr: relationship attribute ~p created "
				"under ~p, in family ~p; runtime relationship labels normally "
				"belong under Instance Relationships (16)",
				[Names, ParentNref, Anchor],
				#{attribute_placement => #{names => Names,
					parent => ParentNref, family => Anchor}}),
			ok;
		_ ->
			{error, {parent_not_allowed, AttrType, ParentNref}}
	end.

anchor_placement(Nref) ->
	case graphdb_seeds:anchor(Nref) of
		{ok, Anchor} -> {Anchor, graphdb_seeds:placement(Anchor)};
		none         -> none
	end.


%%-----------------------------------------------------------------------------
%% do_get_attribute(Nref) ->
%%     {ok, #node{}} | {error, not_found | not_an_attribute | term()}
%%-----------------------------------------------------------------------------
do_get_attribute(Nref) ->
	case graphdb_mgr:transaction(fun() -> mnesia:read(nodes, Nref) end) of
		{ok, [#node{kind = attribute} = Node]} -> {ok, Node};
		{ok, [_Other]}                         -> {error, not_an_attribute};
		{ok, []}                               -> {error, not_found};
		{error, Reason}                        -> {error, Reason}
	end.


%%-----------------------------------------------------------------------------
%% do_list_attributes() -> {ok, [#node{}]} | {error, term()}
%%-----------------------------------------------------------------------------
do_list_attributes() ->
	F = fun() ->
		mnesia:match_object(nodes, #node{_ = '_', kind = attribute}, read)
	end,
	graphdb_mgr:transaction(F).


%%-----------------------------------------------------------------------------
%% do_list_relationship_types(State) -> {ok, [#node{}]} | {error, term()}
%%
%% A runtime relationship attribute is an arc label when it carries a
%% target_kind AVP and a grouping type when it does not.  Piece C (label
%% pairs) removes target_kind; the test then becomes reciprocal_attribute.
%%-----------------------------------------------------------------------------
do_list_relationship_types(#state{attribute_type_nref = AtAttr,
		target_kind_nref = TkAttr}) ->
	case do_list_attributes() of
		{ok, Nodes} ->
			{ok, [N || N <- Nodes, is_relationship_type(N, AtAttr, TkAttr)]};
		{error, _} = Err ->
			Err
	end.

is_relationship_type(#node{nref = Nref}, _AtAttr, _TkAttr)
		when Nref =:= ?NREF_CAT_REL_ATTRS; Nref =:= ?NREF_ATTR_REL_ATTRS;
			 Nref =:= ?NREF_CLS_REL_ATTRS; Nref =:= ?NREF_INST_REL_ATTRS ->
	true;
is_relationship_type(#node{nref = Nref, attribute_value_pairs = AVPs},
		AtAttr, TkAttr) ->
	not graphdb_seeds:is_seed(Nref)
		andalso find_attribute_type_value(AtAttr, AVPs) =:= {ok, relationship}
		andalso find_attribute_type_value(TkAttr, AVPs) =:= not_found.


%%-----------------------------------------------------------------------------
%% downward_children_by_arc(ParentNref, ChildArc, RelKind) -> [#node{}]
%%
%% Replaces the retired #node.parent secondary index.  Reads outgoing
%% arcs from ParentNref of the given Kind/characterization and
%% dereferences each target nref to a node record.  Must run inside an
%% active mnesia transaction.
%%-----------------------------------------------------------------------------
downward_children_by_arc(ParentNref, ChildArc, RelKind) ->
	Arcs = mnesia:index_read(relationships, ParentNref,
		#relationship.source_nref),
	Nrefs = [A#relationship.target_nref || A <- Arcs,
		A#relationship.kind =:= RelKind,
		A#relationship.characterization =:= ChildArc],
	lists:flatmap(fun(N) -> mnesia:read(nodes, N) end, Nrefs).


%%-----------------------------------------------------------------------------
%% attr_type_avp(Kind, State) -> #{attribute := integer(), value := atom()}
%%
%% Builds the `attribute_type` AVP map keyed by the seeded
%% attribute_type literal-attribute nref carried in gen_server state.
%% Kind is one of: name | literal | relationship.
%%-----------------------------------------------------------------------------
attr_type_avp(Kind, #state{attribute_type_nref = AtAttr})
		when Kind =:= name; Kind =:= literal; Kind =:= relationship ->
	#{attribute => AtAttr, value => Kind}.


%%-----------------------------------------------------------------------------
%% do_attribute_type_of(Nref, AtAttrNref) ->
%%     {ok, name | literal | relationship}
%%   | {error, not_found | not_an_attribute | no_attribute_type | term()}
%%-----------------------------------------------------------------------------
do_attribute_type_of(Nref, AtAttrNref) ->
	F = fun() -> mnesia:read(nodes, Nref) end,
	case graphdb_mgr:transaction(F) of
		{ok, [#node{kind = attribute, attribute_value_pairs = AVPs}]} ->
			case find_attribute_type_value(AtAttrNref, AVPs) of
				{ok, Kind}  -> {ok, Kind};
				not_found   -> {error, no_attribute_type}
			end;
		{ok, [_Other]}  -> {error, not_an_attribute};
		{ok, []}        -> {error, not_found};
		{error, Reason} -> {error, Reason}
	end.

find_attribute_type_value(_AtAttrNref, []) ->
	not_found;
find_attribute_type_value(AtAttrNref,
		[#{attribute := AtAttrNref, value := V} | _]) ->
	{ok, V};
find_attribute_type_value(AtAttrNref, [_ | Rest]) ->
	find_attribute_type_value(AtAttrNref, Rest).


%%-----------------------------------------------------------------------------
%% retro_stamp_bootstrap_attribute_types(AtAttrNref) -> ok
%%
%% Idempotently stamps `#{attribute => AtAttrNref, value => Kind}` on
%% every attribute-kind node missing this AVP.  Kind is determined by
%% walking the parents cache up to one of the three top-level subtrees:
%%   nref  6  Names         -> name
%%   nref  7  Literals      -> literal
%%   nref  8  Relationships -> relationship
%% Nodes 6, 7, 8 themselves are special-cased to their own kind.  Nodes
%% that cannot be classified (no path to 6/7/8) are skipped silently.
%%
%% Mirrors `ensure_template_avp_marker/1`: bootstrap.terms cannot include
%% the AVP because the keying attribute itself is seeded at runtime, so
%% the stamp must be applied post-seed.
%%-----------------------------------------------------------------------------
retro_stamp_bootstrap_attribute_types(AtAttrNref) ->
	Txn = fun() ->
		Attrs = mnesia:match_object(nodes,
			#node{_ = '_', kind = attribute}, read),
		lists:foreach(
			fun(N) -> stamp_attribute_type_if_missing(N, AtAttrNref) end,
			Attrs)
	end,
	case graphdb_mgr:transaction(Txn) of
		{ok, _}         -> ok;
		{error, Reason} -> throw({error, Reason})
	end.

stamp_attribute_type_if_missing(#node{nref = Nref,
		attribute_value_pairs = AVPs} = Node, AtAttrNref) ->
	case has_attribute_type_avp(AVPs, AtAttrNref) of
		true ->
			ok;
		false ->
			case classify_attribute_node(Nref, []) of
				undefined ->
					ok;
				Kind ->
					NewAVP = #{attribute => AtAttrNref, value => Kind},
					Updated = Node#node{
						attribute_value_pairs = AVPs ++ [NewAVP]
					},
					seed_guard(Nref),
					ok = mnesia:write(nodes, Updated, write)
			end
	end.

%% seed_guard(Nref) -> ok
%% Aborts the enclosing transaction when Nref is a cached seed.  Reads only
%% persistent_term, so it is safe inside a transaction.
seed_guard(Nref) ->
	case graphdb_seeds:is_seed(Nref) of
		true  -> mnesia:abort({permanent_node_immutable, Nref});
		false -> ok
	end.

has_attribute_type_avp(AVPs, AtAttrNref) ->
	lists:any(fun
		(#{attribute := A}) -> A =:= AtAttrNref;
		(_) -> false
	end, AVPs).

%% classify_attribute_node(Nref, Visited) -> name | literal | relationship | undefined
%%
%% Walks the parents cache to determine which top-level attribute
%% subtree (6/7/8) the node belongs to.  Must run inside a Mnesia
%% transaction.  Visited list guards against cycles in malformed data.
classify_attribute_node(?NREF_NAMES,         _Visited) -> name;
classify_attribute_node(?NREF_LITERALS,      _Visited) -> literal;
classify_attribute_node(?NREF_RELATIONSHIPS, _Visited) -> relationship;
classify_attribute_node(Nref, Visited) ->
	case lists:member(Nref, Visited) of
		true ->
			undefined;
		false ->
			case mnesia:read(nodes, Nref) of
				[#node{parents = []}]      -> undefined;
				[#node{parents = [P | _]}] ->
					classify_attribute_node(P, [Nref | Visited]);
				[]                         -> undefined
			end
	end.


%%-----------------------------------------------------------------------------
%% stamp_seed_labels(State) -> ok
%%
%% Stamps source_kind and reciprocal_attribute on the bootstrap arc labels
%% (21-30) from graphdb_seeds:seed_pairs/0, adding only an AVP that is
%% missing.  applies_to / applied_by are not bootstrap labels; pair creation
%% stamps them.  graphdb_seeds:load/0 checks the values.
%%-----------------------------------------------------------------------------
stamp_seed_labels(State) ->
	Scaffold = maps:from_list(
		[{A, N} || {A, N, _Kind, _Name} <- graphdb_nrefs:scaffold_spec()]),
	Labels = lists:append(
		[[{A, label_avps(AK, B, State)}, {B, label_avps(BK, A, State)}]
			|| {LA, AK, LB, BK} <- graphdb_seeds:seed_pairs(),
			   {ok, A} <- [maps:find(LA, Scaffold)],
			   {ok, B} <- [maps:find(LB, Scaffold)]]),
	Txn = fun() ->
		lists:foreach(fun({Nref, AVPs}) -> add_missing_avps(Nref, AVPs) end,
			Labels)
	end,
	case graphdb_mgr:transaction(Txn) of
		{ok, ok}        -> ok;
		{error, Reason} -> throw({error, Reason})
	end.

%% Runs inside a transaction.
add_missing_avps(Nref, NewAVPs) ->
	case mnesia:read(nodes, Nref) of
		[#node{attribute_value_pairs = AVPs} = Node] ->
			Have = [A || #{attribute := A} <- AVPs],
			case [M || #{attribute := A} = M <- NewAVPs,
					not lists:member(A, Have)] of
				[] ->
					ok;
				Missing ->
					seed_guard(Nref),
					ok = mnesia:write(nodes,
						Node#node{attribute_value_pairs = AVPs ++ Missing}, write)
			end;
		[] ->
			mnesia:abort({seed_label_missing, Nref})
	end.


%%-----------------------------------------------------------------------------
%% ensure_template_avp_marker(RelAvpAttrNref) -> ok
%%
%% Idempotently stamps `#{attribute => RelAvpAttrNref, value => true}` on
%% the bootstrap-seeded `Template` attribute node (nref 31).  This marks
%% the Template AVP as a relationship-AVP, distinguishing it from
%% literal/name attributes.  bootstrap.terms cannot include this AVP
%% because the flag-attribute itself (`relationship_avp`) is seeded at
%% runtime, so the nref is unknown until init/1.
%%-----------------------------------------------------------------------------
ensure_template_avp_marker(RelAvpAttrNref) ->
	Txn = fun() ->
		case mnesia:read(nodes, ?ARC_TEMPLATE) of
			[#node{attribute_value_pairs = AVPs} = Node] ->
				Already = lists:any(fun
					(#{attribute := A, value := true}) -> A =:= RelAvpAttrNref;
					(_) -> false
				end, AVPs),
				case Already of
					true ->
						ok;
					false ->
						NewAVP = #{attribute => RelAvpAttrNref, value => true},
						Updated = Node#node{
							attribute_value_pairs = AVPs ++ [NewAVP]
						},
						seed_guard(?ARC_TEMPLATE),
						ok = mnesia:write(nodes, Updated, write)
				end;
			[] ->
				throw({error, {template_avp_node_missing, ?ARC_TEMPLATE}})
		end
	end,
	case graphdb_mgr:transaction(Txn) of
		{ok, ok}        -> ok;
		{error, Reason} -> throw({error, Reason})
	end.
