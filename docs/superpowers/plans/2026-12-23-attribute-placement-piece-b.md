# Attribute Placement (Piece B) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use
> superpowers:subagent-driven-development (recommended) or
> superpowers:executing-plans to implement this plan task-by-task. Steps use
> checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let runtime attributes be created only under a fixed whitelist of
seed groups, with a sensible default parent for each attribute type.

**Architecture:** `graphdb_seeds` gains the placement facts: the nearest seed
above any node (`anchor/1`) and the whitelist (`placement/1`), both free of
gen_server calls. `graphdb_attr` applies them as a gate in its two creator
handlers, in the runtime phase only, and seeds the new **Instance Literals**
group. `graphdb_mgr:create_attribute/3` passes its parent through instead of
dropping it, so the same gate covers that entry point.

**Tech Stack:** Erlang/OTP 28.5, Mnesia, `persistent_term`, `logger`, Common
Test, rebar3 3.27 (`./rebar3`).

**Spec:** `docs/designs/seed-cache-attribute-placement-label-pairs-design.md`,
sections "Piece B", "Test harness" and "Documentation". Piece C gets its own
plan after this PR merges.

## Global Constraints

- Work on `develop` only; no topic branch.
- Source files use **hard tabs** (`graphdb_query_SUITE.erl` uses spaces; match
  it). Explicit `-export` only. Every modified source module gets a new
  revision-history entry.
- **No gen_server call inside an Mnesia transaction**, and none at all in the
  new `graphdb_seeds` functions. They read `persistent_term` and, for runtime
  nodes, `mnesia:dirty_read/2`.
- Gates decide from code and the seed cache. They never read the
  `attribute_type` AVP.
- The gate applies only when `graphdb_nref:phase() =:= runtime`.
- Blocked: `{error, {parent_not_allowed, AttrType, ParentNref}}`, with
  `AttrType :: name | literal | relationship` and `ParentNref` the parent the
  caller gave, not its anchor.
- Seeds are in flux: no migrations, no compatibility shims.
- `target_kind` stays exactly as it is. Piece C removes it.
- Gates before each commit: `./rebar3 compile` with zero warnings,
  `./rebar3 xref` clean with no new ignores, `./rebar3 eunit`,
  `make test-ct-parallel`.
- New CT cases must be added to both `all/0`/`groups/0` and `-export`.
- Never stage `REPORT-bootstrap-connection-attr-project-flag-tradeoffs.md`:
  add files by name, never `git add -A`.
- Do not read or search `docs/archive/`.
- Markdown: aligned tables (`python3 ~/.claude/scripts/align_md_tables.py
  FILE`), consecutive numbering, tagged fences, prose near 80 columns.
- Commit messages end with
  `Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>`.

## Decisions this plan adds to the spec

The spec does not settle these. Each is open to veto in review.

1. **`graphdb_mgr:create_attribute/3` honours its parent.** Today it uses
   `ParentNref` only to choose the attribute type, then creates the node under
   the default parent: asking for 11 gives 6. It will pass the parent through.
   As a result 6, 7 and 8 now return `parent_not_allowed`, and Instance
   Literals and runtime parents start working.
2. **`list_relationship_types/0` changes its rule.** It returns the direct
   children of nref 8, where nothing can be created any more, so runtime types
   would vanish from it. It will return 13–16 plus every runtime relationship
   attribute that is not an arc label. Until Piece C, "not a label" means "has
   no `target_kind` AVP"; Piece C switches that test to
   `reciprocal_attribute`.
3. **Order of checks:** request shape (`bad_type_args`,
   `bad_attribute_type`), then parent exists and is an attribute
   (`parent_not_found`, `parent_not_attribute`), then placement. Category
   parents such as 2 therefore keep answering `parent_not_attribute`.
4. **Fail closed.** In the runtime phase with no seed cache loaded, no anchor
   exists, so every creation is refused.

## Review Focus

1. **A caller names a parent through `graphdb_mgr`** and expects the node to
   land there. Pinned by `create_attribute_honours_parent` (Task 5).
2. **A parent several runtime levels below its seed group** must follow that
   group's rule. Pinned by `anchor_walks_runtime_parents` (Task 2) and
   `placement_follows_runtime_parent` (Task 4).
3. **A refused creation leaves something behind** (a node, an arc, half a
   pair). Pinned by `blocked_parents_write_nothing` (Task 4).
4. **`graphdb_attr` restarts after the flip**: the default literal parent must
   be the same group, not a new one. Pinned by
   `instance_literals_survives_restart` (Task 3).
5. **The seed cache is missing while the phase is runtime.** Creation must be
   refused, not let through. Pinned by `gate_fails_closed_without_cache`
   (Task 4).

---

## File Structure

| File                                        | Change | Responsibility                                           |
| ------------------------------------------- | ------ | -------------------------------------------------------- |
| `apps/graphdb/src/graphdb_seeds.erl`        | Modify | `anchor/1`, `placement/1`, `attribute_type/1`            |
| `apps/graphdb/src/graphdb_attr.erl`         | Modify | Instance Literals seed, defaults, gate, type listing     |
| `apps/graphdb/src/graphdb_mgr.erl`          | Modify | `create_attribute/3` routes by subtree, passes parent    |
| `apps/graphdb/test/graphdb_seeds_SUITE.erl` | Modify | Lookup tests                                             |
| `apps/graphdb/test/graphdb_attr_SUITE.erl`  | Modify | Seed, default and gate tests                             |
| `apps/graphdb/test/graphdb_mgr_SUITE.erl`   | Modify | Delegation tests with allowed parents                    |
| `apps/graphdb/test/graphdb_query_SUITE.erl` | Modify | T1, T2, M3 and the label test move off nrefs 6 and 8     |
| Docs (Task 6)                               | Modify | Architecture, CLAUDE files, ontology tree, TASKS, README |

---

### Task 1: Seed the Instance Literals group

**Files:**
- Modify: `apps/graphdb/src/graphdb_attr.erl` (`#state{}`, `init/1`,
  `seeded_nrefs` handler)
- Test: `apps/graphdb/test/graphdb_attr_SUITE.erl`

**Interfaces:**
- Produces: `graphdb_attr:seeded_nrefs/0` map key `instance_literals_group =>
  integer()`. `graphdb_seeds:load/0` indexes it without change, so
  `graphdb_seeds:nref(instance_literals_group)` returns `{ok, Nref}` after the
  flip. State field `instance_literals_group_nref`.

- [ ] **Step 1: Write the failing test and update the count**

```erlang
seeds_instance_literals_group(_Config) ->
	{ok, _} = graphdb_attr:start_link(),
	ok = graphdb_test_boot:flip(),
	{ok, #{instance_literals_group := IL,
	       attribute_literals_group := AL}} = graphdb_attr:seeded_nrefs(),
	?assert(IL > ?NREF_ENGLISH andalso IL < ?NREF_START),
	?assertNotEqual(AL, IL),
	{ok, Node} = graphdb_attr:get_attribute(IL),
	?assertEqual([?NREF_LITERALS], Node#node.parents),
	?assert(lists:member(#{attribute => ?NAME_ATTR_ATTRIBUTE,
		value => "Instance Literals"}, Node#node.attribute_value_pairs)),
	?assertEqual({ok, literal}, graphdb_attr:attribute_type_of(IL)),
	?assertEqual({ok, IL}, graphdb_seeds:nref(instance_literals_group)).
```

In `list_attributes_includes_bootstrap_and_runtime`, change `27 + 9` to
`27 + 10` and its comment to name the new group.

- [ ] **Step 2: Run it and see it fail**

Run: `./rebar3 ct --suite=apps/graphdb/test/graphdb_attr_SUITE`
Expected: the new case fails with `badmatch` on `instance_literals_group`;
the count case fails with 36 instead of 37.

- [ ] **Step 3: Seed the group in `init/1`**

`ensure_seed("Instance Literals", ?NREF_LITERALS)`, before the retro-stamp so
it receives `attribute_type`. Add it to the state, the `seeded_nrefs` map and
doc comment, and the startup log line.

- [ ] **Step 4: Run all gates**

Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add apps/graphdb/src/graphdb_attr.erl apps/graphdb/test/graphdb_attr_SUITE.erl
git commit -m "Seed the Instance Literals group"
```

---

### Task 2: Placement lookups in `graphdb_seeds`

**Files:**
- Modify: `apps/graphdb/src/graphdb_seeds.erl`
- Test: `apps/graphdb/test/graphdb_seeds_SUITE.erl`

**Interfaces:**
- Consumes: label `instance_literals_group` (Task 1).
- Produces:

```erlang
-spec anchor(term()) -> {ok, SeedNref :: integer()} | none.
-spec placement(SeedNref :: integer()) ->
	{name | literal | relationship, allow | warn} | closed.
-spec attribute_type(term()) -> name | literal | relationship | none.
```

`anchor/1` returns the nref itself for a seed. Otherwise it walks the first
entry of `parents` upward until it meets a seed. It returns `none` for an
unknown nref, a non-integer, a parentless runtime node, a parent cycle, or an
unloaded cache.

`placement/1` is the spec's table:

| Anchor                          | Result                  |
| ------------------------------- | ----------------------- |
| `?NREF_CLS_NAME_ATTRS` (11)     | `{name, allow}`         |
| `?NREF_INST_NAME_ATTRS` (12)    | `{name, allow}`         |
| `nref(instance_literals_group)` | `{literal, allow}`      |
| `?NREF_INST_REL_ATTRS` (16)     | `{relationship, allow}` |
| `?NREF_CLS_REL_ATTRS` (15)      | `{relationship, warn}`  |
| `?NREF_ATTR_REL_ATTRS` (14)     | `{relationship, warn}`  |
| anything else                   | `closed`                |

`attribute_type/1` answers which subtree a node belongs to: from its anchor,
walk cached parents to 6 (`name`), 7 (`literal`) or 8 (`relationship`);
otherwise `none`.

- [ ] **Step 1: Write the failing tests**

The suite's setup starts the workers and flips the phase but does not load the
cache, so **every case below starts with `ok = graphdb_seeds:load()`** (left
out of the listings). Add the `-record(node, …)` copy the suite lacks. The
runtime parents are created under 16, which is legal both before and after
Task 4.

```erlang
anchor_of_a_seed_is_itself(_Config) ->
	?assertEqual({ok, 16}, graphdb_seeds:anchor(16)),
	?assertEqual({ok, 28}, graphdb_seeds:anchor(28)).

anchor_walks_runtime_parents(_Config) ->
	{ok, A} = graphdb_attr:create_relationship_type("AnchorA", 16),
	{ok, B} = graphdb_attr:create_relationship_type("AnchorB", A),
	{ok, C} = graphdb_attr:create_relationship_type("AnchorC", B),
	?assertEqual({ok, 16}, graphdb_seeds:anchor(C)),
	?assertEqual({atomic, {ok, 16}},
		mnesia:transaction(fun() -> graphdb_seeds:anchor(C) end)).

anchor_none(_Config) ->
	?assertEqual(none, graphdb_seeds:anchor(99999999)),
	?assertEqual(none, graphdb_seeds:anchor("x")),
	ok = graphdb_seeds:erase(),
	?assertEqual(none, graphdb_seeds:anchor(16)).

placement_table(_Config) ->
	{ok, IL} = graphdb_seeds:nref(instance_literals_group),
	Open = #{11 => {name, allow}, 12 => {name, allow},
		IL => {literal, allow}, 16 => {relationship, allow},
		15 => {relationship, warn}, 14 => {relationship, warn}},
	%% Every other seed is closed, including ones added later.
	[?assertEqual({N, maps:get(N, Open, closed)},
		{N, graphdb_seeds:placement(N)})
		|| #node{nref = N} <- graphdb_seeds:all()].

attribute_type_by_subtree(_Config) ->
	{ok, A} = graphdb_attr:create_relationship_type("TypeA", 16),
	?assertEqual(relationship, graphdb_seeds:attribute_type(A)),
	?assertEqual(name, graphdb_seeds:attribute_type(6)),
	?assertEqual(name, graphdb_seeds:attribute_type(17)),
	?assertEqual(literal, graphdb_seeds:attribute_type(7)),
	?assertEqual(relationship, graphdb_seeds:attribute_type(28)),
	?assertEqual(none, graphdb_seeds:attribute_type(2)),
	?assertEqual(none, graphdb_seeds:attribute_type(?NREF_ENGLISH)),
	?assertEqual(none, graphdb_seeds:attribute_type(99999999)).

anchor_survives_a_parent_cycle(_Config) ->
	{ok, A} = graphdb_attr:create_relationship_type("CycleA", 16),
	[Row] = mnesia:dirty_read(nodes, A),
	ok = mnesia:dirty_write(nodes, Row#node{parents = [A]}),
	try ?assertEqual(none, graphdb_seeds:anchor(A))
	after ok = mnesia:dirty_write(nodes, Row)
	end.
```

- [ ] **Step 2: Run them and see them fail**

Run: `./rebar3 ct --suite=apps/graphdb/test/graphdb_seeds_SUITE`
Expected: the new cases fail with `undef`.

- [ ] **Step 3: Implement the three functions**

- [ ] **Step 4: Run all gates**

Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add apps/graphdb/src/graphdb_seeds.erl apps/graphdb/test/graphdb_seeds_SUITE.erl
git commit -m "graphdb_seeds: anchor, placement and attribute_type lookups"
```

---

### Task 3: New default parents

**Files:**
- Modify: `apps/graphdb/src/graphdb_attr.erl` (wrappers, both creator
  handlers, `list_relationship_types` handler)
- Test: `apps/graphdb/test/graphdb_attr_SUITE.erl`,
  `apps/graphdb/test/graphdb_query_SUITE.erl`

**Interfaces:**
- Consumes: state field `instance_literals_group_nref` (Task 1).
- Produces: unchanged public signatures. The wrappers without a parent send
  the atom `default`, which the server resolves with
  `resolve_parent(AttrType, Parent, State) -> ParentNref`: name → 12, literal →
  Instance Literals, relationship → 16. An integer passes through. Resolving
  in the server is what lets the literal default work before the cache loads.

- [ ] **Step 1: Update the attribute tests**

Rename `default_wrappers_preserve_parents` to `default_parents`:

```erlang
default_parents(_Config) ->
	{ok, _} = graphdb_attr:start_link(),
	ok = graphdb_test_boot:flip(),
	{ok, IL} = graphdb_seeds:nref(instance_literals_group),
	{ok, N} = graphdb_attr:create_name_attribute("Plain"),
	{ok, L} = graphdb_attr:create_literal_attribute("Mass", kilogram),
	{ok, T} = graphdb_attr:create_relationship_type("Assoc"),
	{ok, {F, R}} = graphdb_attr:create_relationship_attribute_pair(
		"Owns", "OwnedBy", instance),
	[?assertMatch({_, {ok, #node{parents = [P]}}},
		{X, graphdb_attr:get_attribute(X)})
		|| {X, P} <- [{N, ?NREF_INST_NAME_ATTRS}, {L, IL},
			{T, ?NREF_INST_REL_ATTRS}, {F, ?NREF_INST_REL_ATTRS},
			{R, ?NREF_INST_REL_ATTRS}]].
```

`P` is already bound by the generator, so each pattern checks the parent.

```erlang
instance_literals_survives_restart(_Config) ->
	{ok, _} = graphdb_attr:start_link(),
	ok = graphdb_test_boot:flip(),
	{ok, IL} = graphdb_seeds:nref(instance_literals_group),
	ok = gen_server:stop(graphdb_attr),
	{ok, _} = graphdb_attr:start_link(),
	{ok, L} = graphdb_attr:create_literal_attribute("Mass", kilogram),
	{ok, Node} = graphdb_attr:get_attribute(L),
	?assertEqual([IL], Node#node.parents).
```

Then:

- `create_relationship_type_basic`: expected parent 8 becomes
  `?NREF_INST_REL_ATTRS`.
- `new_attribute_writes_taxonomy_arcs`: parent 6 becomes
  `?NREF_INST_NAME_ATTRS` in both arc checks.
- `list_relationship_types_includes_buckets`: also create a pair, and a type
  nested under `NewType`. Expect `[13, 14, 15, 16, NewType, Nested]`; neither
  pair label may appear.

- [ ] **Step 2: Move the query tests off nrefs 6 and 8**

These tests rely on a project instance whose nref equals the attribute's
parent. That parent is now 12 (names) or 16 (relationships).

| Test                                         | Change                                                                                                                |
| -------------------------------------------- | --------------------------------------------------------------------------------------------------------------------- |
| `t1_env_only_path_identical_across_sessions` | `?NREF_NAMES` → `?NREF_INST_NAME_ATTRS`; seed 12 project nodes, not 6                                                 |
| `t2_shadowed_target_is_not_falsely_found`    | Same two changes, including `to`                                                                                      |
| `m3_shadowing_instance_rows_do_not_leak`     | Root plus 10 fillers, so the next instance is 12; assert it equals `?NREF_INST_NAME_ATTRS`                            |
| `q2_label_not_dropped_under_project_session` | 16 fillers, not 8; parent `?NREF_INST_REL_ATTRS`; label `"Instance Relationships"`; assert some filler nref equals 16 |

Update the comments that explain 6 and 8. Leave tests that query the seed
nodes 6, 7 and 8 themselves alone.

- [ ] **Step 3: Run both suites and see them fail**

Run: `./rebar3 ct --suite=apps/graphdb/test/graphdb_attr_SUITE,apps/graphdb/test/graphdb_query_SUITE`
Expected: the changed cases fail on the old parents.

- [ ] **Step 4: Implement the defaults and `list_relationship_types/0`**

`list_relationship_types/0` returns nodes 13–16 plus every attribute node that
is not a seed, has `attribute_type => relationship`, and has no `target_kind`
AVP. This is a listing, not a gate, so reading AVPs is fine. Put a comment on
the `target_kind` test saying that Piece C replaces it with
`reciprocal_attribute`. Update the doc comments that name parents 6, 7 and 8.

- [ ] **Step 5: Run all gates**

Expected: all pass. A failure in another suite should only be an assertion on
an old default parent. Fix the expectation, and note it in the report.

- [ ] **Step 6: Commit**

```bash
git add apps/graphdb/src/graphdb_attr.erl apps/graphdb/test/graphdb_attr_SUITE.erl apps/graphdb/test/graphdb_query_SUITE.erl
git commit -m "Attribute defaults: names 12, literals Instance Literals, relationships 16"
```

---

### Task 4: The placement gate

**Files:**
- Modify: `apps/graphdb/src/graphdb_attr.erl` (both creator handlers,
  `validate_parent/1`)
- Test: `apps/graphdb/test/graphdb_attr_SUITE.erl`

**Interfaces:**
- Consumes: `graphdb_seeds:anchor/1`, `placement/1` (Task 2);
  `resolve_parent/3` (Task 3).
- Produces: every `graphdb_attr` creator may return
  `{error, {parent_not_allowed, AttrType, ParentNref}}`.

- [ ] **Step 1: Write the failing tests**

Each starts `graphdb_attr` and flips, as the other cases do.

```erlang
blocked_parents_write_nothing(_Config) ->
	{ok, _} = graphdb_attr:start_link(),
	ok = graphdb_test_boot:flip(),
	{ok, IL} = graphdb_seeds:nref(instance_literals_group),
	{ok, AL} = graphdb_seeds:nref(attribute_literals_group),
	{ok, Retired} = graphdb_seeds:nref(retired),
	Sizes = fun() -> {mnesia:table_info(nodes, size),
		mnesia:table_info(relationships, size)} end,
	Before = Sizes(),
	Always = [6, 7, 8, 9, 10, 13, 17, 28, ?ARC_TEMPLATE, AL, Retired],
	[?assertEqual({error, {parent_not_allowed, name, P}},
		graphdb_attr:create_name_attribute("X", P))
		|| P <- Always ++ [IL, 14, 15, 16]],
	[?assertEqual({error, {parent_not_allowed, literal, P}},
		graphdb_attr:create_literal_attribute("X", string, P))
		|| P <- Always ++ [11, 12, 14, 15, 16]],
	[begin
		?assertEqual({error, {parent_not_allowed, relationship, P}},
			graphdb_attr:create_relationship_type("X", P)),
		?assertEqual({error, {parent_not_allowed, relationship, P}},
			graphdb_attr:create_relationship_attribute_pair("X", "Y",
				instance, P))
	 end || P <- Always ++ [IL, 11, 12]],
	?assertEqual(Before, Sizes()).

placement_follows_runtime_parent(_Config) ->
	{ok, _} = graphdb_attr:start_link(),
	ok = graphdb_test_boot:flip(),
	{ok, Group} = graphdb_attr:create_literal_attribute("Group", group),
	{ok, Sub} = graphdb_attr:create_literal_attribute("Sub", group, Group),
	?assertMatch({ok, _},
		graphdb_attr:create_literal_attribute("Leaf", string, Sub)),
	?assertEqual({error, {parent_not_allowed, name, Sub}},
		graphdb_attr:create_name_attribute("X", Sub)).

families_14_and_15_warn(_Config) ->
	{ok, _} = graphdb_attr:start_link(),
	ok = graphdb_test_boot:flip(),
	ok = logger:add_handler(?WARN_PROBE, ?MODULE,
		#{level => warning, config => #{pid => self()}}),
	try
		{ok, _} = graphdb_attr:create_relationship_type("Quiet", 16),
		?assertEqual(none, next_placement_warning(100)),
		{ok, T} = graphdb_attr:create_relationship_type("Cls", 15),
		?assertEqual(#{names => ["Cls"], parent => 15, family => 15},
			next_placement_warning(1000)),
		%% Below a runtime parent the family is still the seed's.
		{ok, _} = graphdb_attr:create_relationship_attribute_pair(
			"F", "R", instance, T),
		?assertEqual(#{names => ["F", "R"], parent => T, family => 15},
			next_placement_warning(1000)),
		{ok, _} = graphdb_attr:create_relationship_type("Attr", 14),
		?assertEqual(#{names => ["Attr"], parent => 14, family => 14},
			next_placement_warning(1000)),
		%% One warning per call, not one per label.
		?assertEqual(none, next_placement_warning(100))
	after
		logger:remove_handler(?WARN_PROBE)
	end.

permanent_phase_is_not_gated(_Config) ->
	{ok, _} = graphdb_attr:start_link(),
	?assertMatch({ok, _}, graphdb_attr:create_name_attribute("Seed", 6)).

gate_fails_closed_without_cache(_Config) ->
	{ok, _} = graphdb_attr:start_link(),
	ok = graphdb_nref:set_runtime_phase(),
	?assertEqual({error, {parent_not_allowed, name, 12}},
		graphdb_attr:create_name_attribute("X")).

shape_is_checked_before_parent(_Config) ->
	{ok, _} = graphdb_attr:start_link(),
	ok = graphdb_test_boot:flip(),
	?assertEqual({error, {bad_type_args, literal, []}},
		graphdb_attr:create_value_attribute("X", literal, [], 6)),
	?assertEqual({error, {bad_attribute_type, frob}},
		graphdb_attr:create_value_attribute("X", frob, [], 99999999)),
	?assertEqual({error, {parent_not_attribute, category}},
		graphdb_attr:create_name_attribute("X", 2)).
```

The suite becomes its own logger handler, as `graphdb_startup_SUITE` does:
define `?WARN_PROBE`, export `log/2`, and have it forward the
`attribute_placement` metadata map to the pid. `next_placement_warning(Ms)`
receives that map or returns `none`.

Two existing tests use parents that are now blocked:

- `create_value_attribute_under_parent`: 9 becomes `?NREF_CLS_NAME_ATTRS`.
- `create_literal_attribute_under_custom_parent`: create the sub-group with
  the default parent, not 7.

- [ ] **Step 2: Run the suite and see it fail**

Run: `./rebar3 ct --suite=apps/graphdb/test/graphdb_attr_SUITE`
Expected: every new case except `permanent_phase_is_not_gated` fails, because
the creations succeed or, for the shape case, the parent error comes first.

- [ ] **Step 3: Implement the gate**

`check_placement(AttrType, ParentNref, Names) -> ok | {error, term()}`, called
after `validate_parent/1` and before anything is allocated. For `warn`, log
once per call:

```erlang
logger:warning("graphdb_attr: relationship attribute ~p created under ~p, "
	"in family ~p; runtime relationship labels normally belong under "
	"Instance Relationships (16)",
	[Names, ParentNref, Anchor],
	#{attribute_placement => #{names => Names, parent => ParentNref,
		family => Anchor}})
```

Check the request shape before `validate_parent/1` by splitting it out of
`do_create_value_attribute/5`, which keeps its building clauses.
`validate_parent/1` reads a seed through `graphdb_seeds:node/1` and falls back
to Mnesia for `not_seed`. Rewrite its comment, which says subtree membership
is intentionally not checked.

- [ ] **Step 4: Run all gates**

Expected: all pass, including `attr_restart_after_load_succeeds` and
`rules_restart_after_load_succeeds`.

- [ ] **Step 5: Commit**

```bash
git add apps/graphdb/src/graphdb_attr.erl apps/graphdb/test/graphdb_attr_SUITE.erl
git commit -m "Gate runtime attribute creation by seed group"
```

---

### Task 5: `graphdb_mgr:create_attribute/3` honours its parent

**Files:**
- Modify: `apps/graphdb/src/graphdb_mgr.erl` (`do_create_attribute/3` and the
  `create_attribute/3` doc comment, which still says "not yet implemented")
- Test: `apps/graphdb/test/graphdb_mgr_SUITE.erl`

**Interfaces:**
- Consumes: `graphdb_seeds:attribute_type/1` (Task 2); the gate (Task 4).
- Produces: `create_attribute(Name, ParentNref, AVPs)` picks the creator from
  `attribute_type(ParentNref)` and passes `ParentNref` to it. `none` returns
  `{error, {unknown_attribute_parent, ParentNref}}`. The AVP rules (`type`,
  `reciprocal_name` with `target_kind`, `missing_avps`) do not change.

- [ ] **Step 1: Update the tests**

```erlang
create_attribute_honours_parent(_Config) ->
	{ok, IL} = graphdb_seeds:nref(instance_literals_group),
	Pair = #{reciprocal_name => "BelongsTo", target_kind => instance},
	Parents = fun(N) ->
		{ok, #node{parents = Ps}} = graphdb_mgr:get_node(N), Ps end,
	{ok, N} = graphdb_mgr:create_attribute("ClsName", 11, #{}),
	?assertEqual([11], Parents(N)),
	{ok, L} = graphdb_mgr:create_attribute("Lit", IL, #{type => string}),
	?assertEqual([IL], Parents(L)),
	{ok, T} = graphdb_mgr:create_attribute("Type", 16, #{}),
	?assertEqual([16], Parents(T)),
	{ok, F} = graphdb_mgr:create_attribute("Has", T, Pair),
	?assertEqual([T], Parents(F)).

create_attribute_blocked_parent(_Config) ->
	?assertEqual({error, {parent_not_allowed, name, 6}},
		graphdb_mgr:create_attribute("X", 6, #{})),
	?assertEqual({error, {parent_not_allowed, literal, 7}},
		graphdb_mgr:create_attribute("X", 7, #{})),
	?assertEqual({error, {parent_not_allowed, relationship, 8}},
		graphdb_mgr:create_attribute("X", 8, #{})).
```

In the existing delegation cases, change parent 6 to 12, 7 to Instance
Literals, and 8 to 16. In `create_relationship_attribute_missing_avps`, also
tighten `{error, _}` to
`{error, {missing_avps, [reciprocal_name, target_kind]}}`.

- [ ] **Step 2: Run the suite and see it fail**

Run: `./rebar3 ct --suite=apps/graphdb/test/graphdb_mgr_SUITE`
Expected: `create_attribute_honours_parent` and
`create_attribute_blocked_parent` fail.

- [ ] **Step 3: Implement the routing**

- [ ] **Step 4: Run all gates**

Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add apps/graphdb/src/graphdb_mgr.erl apps/graphdb/test/graphdb_mgr_SUITE.erl
git commit -m "create_attribute passes its parent through"
```

---

### Task 6: Documentation

**Files:**
- Modify: `docs/Architecture.md`, `apps/graphdb/CLAUDE.md`, `CLAUDE.md`,
  `docs/diagrams/ontology-tree.md`, `TASKS.md`, `README.md`,
  `.wolf/anatomy.md`, `.wolf/buglog.json`

- [ ] **Step 1: Update each file**

| File                             | Content                                                                                                                                                                                               |
| -------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `docs/Architecture.md`           | Replace the "Every `graphdb_attr` creator…" paragraph (defaults 6/7/8) with the placement table, new defaults, error term and runtime-only rule; add the three lookups to the `graphdb_seeds` section |
| `apps/graphdb/CLAUDE.md`         | `graphdb_attr` defaults, gate and seed list; `graphdb_seeds` file row; `graphdb_mgr:create_attribute/3`                                                                                               |
| `CLAUDE.md`                      | One sentence on placement beside the seed-cache text under "nref spaces"                                                                                                                              |
| `docs/diagrams/ontology-tree.md` | Instance Literals under 7: node, arc and intro text; status date                                                                                                                                      |
| `TASKS.md`                       | "Piece B — attribute placement — IMPLEMENTED"; Piece C remains, and must switch `list_relationship_types/0` to `reciprocal_attribute`                                                                 |
| `README.md`                      | Test totals and suite rows, taken from the final run                                                                                                                                                  |
| `.wolf/buglog.json`              | `create_attribute/3` dropped its parent: cause and fix                                                                                                                                                |

- [ ] **Step 2: Check for stale statements**

Run:
`grep -rnE "defaults? (parent )?to nref [678]|\(6/7/8\)|default.*NREF_(NAMES|LITERALS|RELATIONSHIPS)" docs/Architecture.md CLAUDE.md apps/graphdb/CLAUDE.md apps/graphdb/src README.md`
Expected: no output.

- [ ] **Step 3: Boot the real application twice on an empty directory**

`graphdb_seeds_SUITE` and `graphdb_startup_SUITE` cover this. Confirm both
pass in the final run, then align the tables in every Markdown file touched.

- [ ] **Step 4: Run all gates and commit**

The `.wolf/` files are git-ignored: update them, but do not stage them.

```bash
git add docs/Architecture.md apps/graphdb/CLAUDE.md CLAUDE.md docs/diagrams/ontology-tree.md TASKS.md README.md
git commit -m "Document attribute placement"
```

---

## Not in this plan

- `source_kind`, `reciprocal_attribute`, the connection gate, and removing
  `target_kind`: Piece C.
- A label's **family** as its own function. The gate already has the anchor;
  Piece C adds the function when it has a caller.
- Enforcing that Instance Literals are used only on classes and instances, and
  the future of families 14 and 15: tabled in the spec.
- Attributes already stored under 6, 7 or 8 in an old `data/`. They stay
  readable, but nothing can be created beneath them. Wipe `data/` if that
  matters.
