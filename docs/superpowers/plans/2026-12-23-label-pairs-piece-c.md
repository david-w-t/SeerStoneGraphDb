# Relationship Label Pairs (Piece C) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use
> superpowers:subagent-driven-development (recommended) or
> superpowers:executing-plans to implement this plan task-by-task. Steps use
> checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make every relationship label state what it may start from and which
label is its reverse, check both on every connection, and remove `target_kind`.

**Architecture:** `graphdb_seeds` gains the label facts: a code table for the
seed labels, and the family (13–16) for runtime labels. `graphdb_attr` records
each pair on its nodes and offers one plain check,
`check_connection_labels/4`, which `graphdb_instance` runs inside its
transaction and `graphdb_rules` runs when a connection rule is created.
`target_kind` stays in place, unused, until both callers have moved, and is
then deleted.

**Tech Stack:** Erlang/OTP 28.5, Mnesia, `persistent_term`, Common Test,
rebar3 3.27 (`./rebar3`).

**Spec:** `docs/designs/seed-cache-attribute-placement-label-pairs-design.md`,
sections "Piece C", "When it loads", "Test harness" and "Documentation".

## Global Constraints

- Work on `develop` only; no topic branch.
- Source files use **hard tabs** (`graphdb_query_SUITE.erl` uses spaces; match
  it). Explicit `-export` only. Every modified source module gets a new
  revision-history entry.
- **No gen_server call inside an Mnesia transaction.** The new `graphdb_seeds`
  functions and `check_connection_labels/4` read only `persistent_term` and
  `mnesia:dirty_read/2`.
- Allowed kinds come from code and position, never from the stamped
  `source_kind` AVP.
- Error terms, exactly: `{structural_arc_label, N}`,
  `{characterization_not_paired, C}`, `{reciprocal_mismatch, C, R}`,
  `{source_kind_mismatch, Expected, Actual}`,
  `{target_kind_mismatch, Expected, Actual}`. `Expected` is a list of kinds.
- Seeds are in flux: no migrations, no compatibility shims.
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

Each is open to veto in review.

1. **A runtime label's partner is read from its `reciprocal_attribute` AVP.**
   The spec says no gate reads the stamped AVPs. That works for kinds, which
   follow from the family, but nothing else records which runtime label is
   paired with which. For seed labels the code table still decides.
2. **`source_kind` and `reciprocal_attribute` cannot be edited.** Because of
   decision 1, `update_node_avps` (and `mutate`) could otherwise forge or break
   a pair. Any update or delete naming either attribute returns
   `{error, {reserved_attribute, Nref}}`.
3. **`create_attribute/3` refuses unknown keys for relationships.** Without
   this, a leftover `target_kind => class` would be ignored and an instance
   label created. A relationship accepts `reciprocal_name` or nothing; other
   keys return `{error, {unknown_avps, Keys}}`.
4. **Labels under 14 and 15 can be created but cannot yet connect anything.**
   They pass the new check between two classes or two attributes, but a
   connection also needs both ends to have a class, which only instances do
   (`source_has_no_class`). This is existing behaviour. The plan documents it
   and leaves it, since the fate of 14/15 is tabled.
5. **Data created before Piece C will not boot.** `applies_to`/`applied_by`
   already exist there without the new facts, so the load check stops the boot
   with `{seed_label_mismatch, Nref, Attribute, Expected, Actual}` and logs
   that `data/` must be moved aside. This follows the no-migration rule.

## Review Focus

1. A caller passes a label as its own reciprocal (`Knows`, `Knows`): refused as
   `reciprocal_mismatch`, not written. Task 3.
2. A caller still passes a kind as the third argument of pair creation
   (`"A", "B", instance`), which is now the parent: a clear
   `{parent_not_found, instance}`, not a crash. Task 5.
3. A label several runtime types below 16 must get the same kinds as one
   directly under 16. Tasks 1 and 2.
4. One bad connection inside a `mutate` batch must roll back the whole batch.
   Task 3.
5. `graphdb_attr` or `graphdb_rules` restarting after the flip must start
   cleanly, find its stamped labels and write no seed. Task 2.

## File Structure

| File                                               | Responsibility                                                    |
| -------------------------------------------------- | ----------------------------------------------------------------- |
| `apps/graphdb/src/graphdb_seeds.erl`               | Label facts: table, `family/1`, `source_kinds/1`, `reciprocal/1`  |
| `apps/graphdb/src/graphdb_attr.erl`                | Two new seeds, stamping, pair creation, `check_connection_labels` |
| `apps/graphdb/src/graphdb_instance.erl`            | Runs the check in the connection transaction                      |
| `apps/graphdb/src/graphdb_rules.erl`               | Runs the check when a connection rule is created                  |
| `apps/graphdb/src/graphdb_mgr.erl`                 | `create_attribute/3` keys, `mutate` threading, reserved AVPs      |
| `docs/designs/seed-ontology-redesign-decisions.md` | New: the design-decision document for Pieces A–C                  |

---

### Task 1: Label facts in `graphdb_seeds` and the two new seeds

**Files:**

- Modify: `apps/graphdb/src/graphdb_attr.erl` (`#state{}`, `init/1`,
  `seeded_nrefs`), `apps/graphdb/src/graphdb_seeds.erl`
- Test: `apps/graphdb/test/graphdb_attr_SUITE.erl`,
  `apps/graphdb/test/graphdb_seeds_SUITE.erl`

**Interfaces:**

- Produces, in `graphdb_attr:seeded_nrefs/0`: keys `source_kind` and
  `reciprocal_attribute`. The load indexes them as seed labels.
- Produces, in `graphdb_seeds`:
  - `seed_pairs() -> [{Label, Kinds, RecipLabel, RecipKinds}]`, labels as atoms
  - `family(Nref) -> 13 | 14 | 15 | 16 | none`
  - `source_kinds(Nref) -> [Kind]`, `[]` when the node is not a label or type
  - `reciprocal(Nref) -> {ok, PartnerNref} | unpaired`

- [ ] **Step 1: Write the failing tests**

`graphdb_seeds_SUITE`, each after `graphdb_seeds:load()`:

| Case                     | Assertions                                                                                                                                                                                                                                                             |
| ------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `label_source_kinds`     | 21 `[category, instance]`, 22 `[category]`, 23 `[attribute]`, 24 `[attribute, category]`, 25 `[class, template]`, 26 `[class, category]`, 27 `[instance]`, 28 `[instance, category]`, 29 `[instance]`, 30 `[class]`, `applies_to` `[class]`, `applied_by` `[instance]` |
| `label_reciprocals`      | 21↔22, 23↔24, 25↔26, 27↔28, 29↔30, `applies_to`↔`applied_by`, both directions; 31, 16, 12 and `foo` are `unpaired`                                                                                                                                                     |
| `family_of_nested_types` | a type under 16, and one under that, are family 16 with kinds `[instance]`; under 15 `[class]`; under 14 `[attribute]`; 12, 8, 31's parent chain gives 16 but `source_kinds(31)` is `[]`                                                                               |
| `family_without_cache`   | after `erase/0`, `family(16)` is 16 and `family` of a runtime type under 16 is still 16                                                                                                                                                                                |

`graphdb_attr_SUITE:seeds_label_fact_attributes`: both keys exist, lie between
`?NREF_ENGLISH` and `?NREF_START`, and have the Attribute Literals group as
parent. Raise the expected count in
`list_attributes_includes_bootstrap_and_runtime` by 2.

- [ ] **Step 2: Run both suites and see them fail**

Expected: `undef` for the `graphdb_seeds` functions, `badmatch` on the new
keys, the count short by 2.

- [ ] **Step 3: Implement**

Seed both attributes with `ensure_seed(..., AttrLitNref)` before the
retro-stamp. In `graphdb_seeds`:

- `seed_pairs/0` holds the spec's seed-label table once, using the
  `graphdb_nrefs:scaffold_spec/0` atoms for 21–30 and
  `applies_to`/`applied_by`. The other functions derive from it.
- `family/1` walks parents to the first of 13–16. It uses `node/1`, falling
  back to `mnesia:dirty_read/2`, with a visited list. It needs no cache, so
  creation in the permanent phase can use it.
- `source_kinds/1`: the table for a listed label; `[]` for 31; otherwise
  `[instance]`, `[class]`, `[attribute]` for family 16, 15, 14, else `[]`.
- `reciprocal/1`: the table for a listed label; for a runtime node, the
  `reciprocal_attribute` AVP read with `mnesia:dirty_read/2`, its key taken
  from `nref(reciprocal_attribute)`. No cache means `unpaired`.

- [ ] **Step 4: Run all gates.** Expected: all pass.

- [ ] **Step 5: Commit** `Label facts: source kinds, families and reciprocals`

---

### Task 2: Stamp the pairs, and check them at load

**Files:**

- Modify: `apps/graphdb/src/graphdb_attr.erl`,
  `apps/graphdb/src/graphdb_seeds.erl` (`load/0`)
- Test: `apps/graphdb/test/graphdb_attr_SUITE.erl`,
  `apps/graphdb/test/graphdb_seeds_SUITE.erl`

**Interfaces:**

- Consumes: `seed_pairs/0`, `family/1`, `source_kinds/1` from Task 1.
- Produces: every label carries `source_kind` and `reciprocal_attribute` AVPs;
  `load/0` may also return
  `{error, {seed_label_mismatch, Nref, Attribute, Expected, Actual}}`, with
  `Attribute :: source_kind | reciprocal_attribute` and `Actual` the stored
  value or `missing`.
- `TargetKind` stays in the pair API for now (removed in Task 5).

- [ ] **Step 1: Write the failing tests**

| Case (suite)                            | Assertions                                                                                                                                                                    |
| --------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `pair_is_stamped` (attr)                | a default pair: both carry `source_kind => [instance]` and each names the other in `reciprocal_attribute`; under 15 `[class]`; under a type nested below 16 `[instance]`      |
| `type_is_not_stamped` (attr)            | a `create_relationship_type` node carries neither AVP                                                                                                                         |
| `bootstrap_labels_stamped` (attr)       | nodes 21–30 carry the table's values; 31 carries neither                                                                                                                      |
| `attr_restart_after_flip` (attr)        | after `flip()`, stop and start `graphdb_attr`: `{ok, _}`, and no seed row changes                                                                                             |
| `applies_to_pair_stamped` (seeds)       | `applies_to` carries `[class]`, `applied_by` carries `[instance]`, each names the other                                                                                       |
| `load_rejects_unstamped_label` (seeds)  | remove `source_kind` from node 28 with a dirty write, `load/0` returns `{error, {seed_label_mismatch, 28, source_kind, [instance, category], missing}}` and nothing is cached |
| `load_rejects_wrong_reciprocal` (seeds) | set 28's `reciprocal_attribute` to 26: `{seed_label_mismatch, 28, reciprocal_attribute, 27, 26}`                                                                              |

- [ ] **Step 2: Run both suites and see them fail** on the missing AVPs, and on
  `load/0` returning `ok`.

- [ ] **Step 3: Implement**

- **Pair creation** allocates both nrefs first, as today, then gives each node
  its own AVPs. Kinds: in the permanent phase, the `seed_pairs/0` entry whose
  labels match both names, if any; otherwise the family of the parent. A parent
  with no family returns `{error, {no_label_family, ParentNref}}` and writes
  nothing.
- **21–30:** `stamp_seed_labels/1` in `init/1`, after the attribute-type stamp:
  one transaction, add only missing AVPs, call `seed_guard/1` before a write.
- **`load/0`:** after the label index is built, compare each `seed_pairs/0`
  entry whose labels are indexed; skip labels whose worker is not running. On a
  mismatch, store nothing and `logger:error` that the data directory predates
  the label facts and must be moved aside.

- [ ] **Step 4: Run all gates.** Expected: all pass.

- [ ] **Step 5: Commit** `Stamp relationship label pairs and check them at load`

---

### Task 3: The connection gate

**Files:**

- Modify: `apps/graphdb/src/graphdb_attr.erl`,
  `apps/graphdb/src/graphdb_instance.erl`, `apps/graphdb/src/graphdb_mgr.erl`
- Test: `apps/graphdb/test/graphdb_instance_SUITE.erl`,
  `apps/graphdb/test/graphdb_mgr_SUITE.erl`

**Interfaces:**

- Consumes: `source_kinds/1`, `reciprocal/1`.
- Produces:
  - `graphdb_attr:check_connection_labels(Char, Recip, SourceKind, TargetKind)
    -> ok | {error, Reason}`, a plain function, safe in a transaction
  - `graphdb_instance:add_relationship_in_txn/9` (the `TkAttr` argument goes)

- [ ] **Step 1: Write the failing tests**

`graphdb_instance_SUITE`, with instances `A`, `B` and default pairs `{K, KR}`
and `{L, LR}`. After every refusal, assert that the project's relationship
table did not grow.

| Case                                  | Call                                                        | Result                                        |
| ------------------------------------- | ----------------------------------------------------------- | --------------------------------------------- |
| `connection_refuses_structural_label` | each N in 21–31 as characterization, `KR`                   | `{structural_arc_label, N}`                   |
| same                                  | `K` with 27 as reciprocal                                   | `{structural_arc_label, 27}`                  |
| `connection_refuses_unpaired_label`   | a relationship type `T` with `KR`                           | `{characterization_not_paired, T}`            |
| `connection_refuses_wrong_reciprocal` | `K`, `LR`; and `K`, `K`                                     | `{reciprocal_mismatch, K, LR}`; `{..., K, K}` |
| `connection_refuses_source_kind`      | a pair under 15, `A` to `B`                                 | `{source_kind_mismatch, [class], instance}`   |
| `connection_refuses_target_kind`      | `K`, `KR` to a raw `kind = class` node in the project table | `{target_kind_mismatch, [instance], class}`   |
| `connection_accepts_reversed_pair`    | `B`, `KR`, `A`, `K`                                         | `ok`                                          |

`graphdb_mgr_SUITE:mutate_label_mismatch_rolls_back`: a batch of one good
connection then `{add_relationship, A, K, B, LR}` returns
`{error, {reciprocal_mismatch, K, LR}}` and writes no row.

Replace `add_relationship_rejects_target_kind_mismatch` with
`connection_refuses_target_kind`. In
`add_relationship_rejects_target_has_no_class`, use a default pair and a raw
`kind = instance` node, which passes the gate and still has no class.

- [ ] **Step 2: Run both suites and see the new cases fail.** Expected: most
  return `ok`, because today only `target_kind` is checked.

- [ ] **Step 3: Implement**

`check_connection_labels/4` runs the spec's four checks in order: structural
(characterization, then reciprocal), pairing, source, target. In
`validate_arc_endpoints_in_txn` it replaces `check_target_kind/3`, after the
existence, retired and attribute checks, aborting with the reason. Delete
`check_target_kind/3` and drop `TkAttr` from the state, the threading and
`graphdb_mgr`'s `dispatch`.

- [ ] **Step 4: Run all gates.** A fixture that now fails because it joins
  labels from different pairs is a fixture to correct, not a reason to loosen
  the check.

- [ ] **Step 5: Commit** `Check relationship labels as pairs on every connection`

---

### Task 4: The same check for connection rules

**Files:**

- Modify: `apps/graphdb/src/graphdb_rules.erl` (`validate_connection/7`)
- Test: `apps/graphdb/test/graphdb_rules_SUITE.erl`

**Interfaces:**

- Consumes: `check_connection_labels/4`, with `instance` for both kinds.

- [ ] **Step 1: Write the failing test** `connection_rule_checks_label_pair`

Each call is refused and leaves the `nodes` table size unchanged:

| Labels                        | Result                                               |
| ----------------------------- | ---------------------------------------------------- |
| 28 with 27                    | `{error, {structural_arc_label, 28}}`                |
| `K` with another pair's `LR`  | `{error, {reciprocal_mismatch, K, LR}}`              |
| a relationship type with `KR` | `{error, {characterization_not_paired, T}}`          |
| `applies_to`, `applied_by`    | `{error, {source_kind_mismatch, [class], instance}}` |

- [ ] **Step 2: Run the suite and see it fail** with `{ok, _}` for each row.

- [ ] **Step 3: Implement** as one more step in the `chain/1` list, after
  `validate_reciprocal/1` so the existing not-found errors keep priority.

- [ ] **Step 4: Run all gates.** Expected: all pass.

- [ ] **Step 5: Commit** `Check label pairs when a connection rule is created`

---

### Task 5: Remove `target_kind`

**Files:**

- Modify: `apps/graphdb/src/graphdb_attr.erl`, `graphdb_mgr.erl`,
  `graphdb_rules.erl` (`ensure_rel_attr_pair`), comments in `graphdb_ns.erl`
  and `graphdb_query.erl`
- Test: `graphdb_attr`, `graphdb_mgr`, `graphdb_instance`, `graphdb_query`,
  `graphdb_rules` and `graphdb_class` suites

**Interfaces:**

- Produces: `create_relationship_attribute_pair(Name, ReciprocalName)` and
  `create_relationship_attribute_pair(Name, ReciprocalName, ParentNref)`.
  `/4` is gone. The `target_kind` seed and `seeded_nrefs` key are gone.
- `graphdb_mgr:create_attribute/3` for a relationship parent:
  `#{reciprocal_name => R}` makes a pair, `#{}` makes a type.

- [ ] **Step 1: Write the failing tests**

- `pair_third_argument_is_the_parent` (attr): `("A", "B", 16)` succeeds under
  16; `("A", "B", instance)` returns `{error, {parent_not_found, instance}}`.
- `target_kind_is_gone` (attr): the key is absent from `seeded_nrefs/0`, and no
  attribute is named `"target_kind"`.
- `create_attribute_pair_needs_only_reciprocal_name` (mgr):
  `#{reciprocal_name => "BelongsTo"}` under 16 creates a paired label.
- `create_attribute_refuses_unknown_relationship_keys` (mgr):
  `#{target_kind => class}`, alone and with `reciprocal_name`, returns
  `{error, {unknown_avps, [target_kind]}}`. This replaces the `missing_avps`
  case.
- `list_relationship_types_includes_buckets` keeps its assertions unchanged:
  it proves the switch to `reciprocal_attribute` changes nothing.

- [ ] **Step 2: Run the attr and mgr suites and see them fail.**

- [ ] **Step 3: Implement.** Remove the argument, `valid_target_kind/1`, the
  seed, its state field and every reader. `is_relationship_type/3` tests for
  `reciprocal_attribute` instead. Drop the argument from every test call (about
  60) and delete the `invalid_target_kind` case. Lower the count in
  `list_attributes_includes_bootstrap_and_runtime` by 1.

- [ ] **Step 4: Check nothing is left**

Run: `grep -rnE "target_kind|TkAttr" apps --include=*.erl --include=*.hrl`
Expected: only `target_kind_mismatch`, the two tests that assert the key is
gone or refused, and revision-history lines.

- [ ] **Step 5: Run all gates.** Expected: all pass.

- [ ] **Step 6: Commit** `Remove target_kind`

---

### Task 6: Protect the pair facts from edits

**Files:**

- Modify: `apps/graphdb/src/graphdb_mgr.erl` (`update_node_avps_in_txn/4`)
- Test: `apps/graphdb/test/graphdb_mgr_SUITE.erl`

**Interfaces:**

- Produces: `{error, {reserved_attribute, Nref}}`, `Nref` being the first
  reserved attribute named in the update.

- [ ] **Step 1: Write the failing test** `update_node_avps_refuses_label_facts`

On a runtime label: setting `reciprocal_attribute`, deleting it, and setting
`source_kind` are each refused and leave the node unchanged, both through
`update_node_avps/2` and through `mutate/1`. Another AVP on the same label can
still be set.

- [ ] **Step 2: Run the suite and see it fail** with `ok`.

- [ ] **Step 3: Implement** beside `guard_retired_marker/2`, with the two nrefs
  from `graphdb_seeds:nref/1`, which is safe in the transaction.

- [ ] **Step 4: Run all gates.** Expected: all pass.

- [ ] **Step 5: Commit** `Refuse edits to a label's recorded facts`

---

### Task 7: Documentation

**Files:**

- Modify: `docs/Architecture.md`, `apps/graphdb/CLAUDE.md`, `CLAUDE.md`,
  `docs/diagrams/ontology-tree.md`, `TASKS.md`, `README.md`, and the
  git-ignored `.wolf/anatomy.md` and `.wolf/cerebrum.md`

- [ ] **Step 1: Update each file**

| File                             | Content                                                                                                                                                                                                                      |
| -------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `docs/Architecture.md`           | New *Relationship label pairs* section: the two attributes, the kinds table, the four checks and errors, the load check, the 14/15 limit. Rewrite the `target_kind` row and paragraph under *Cross-database nref resolution* |
| `apps/graphdb/CLAUDE.md`         | Pair API, seeds, `graphdb_seeds` functions, rule validation, `create_attribute/3` keys, reserved attributes                                                                                                                  |
| `CLAUDE.md`                      | Replace the `target_kind` example of a seeded nref with `retired`                                                                                                                                                            |
| `docs/diagrams/ontology-tree.md` | Remove `target_kind`; add `source_kind` and `reciprocal_attribute` (nodes, arcs, the "8 literals" text, now 9); status date                                                                                                  |
| `TASKS.md`                       | "Piece C — relationship label pairs — IMPLEMENTED"; list the tabled items as open follow-ups                                                                                                                                 |
| `README.md`                      | Test totals and suite rows from the final run                                                                                                                                                                                |
| `.wolf/cerebrum.md`              | Correct the learning that pairs are not cross-linked                                                                                                                                                                         |

- [ ] **Step 2: Check for stale statements**

Run: `grep -rn "target_kind" docs/Architecture.md CLAUDE.md apps/graphdb/CLAUDE.md docs/diagrams README.md`
Expected: only `target_kind_mismatch`.

- [ ] **Step 3: Run all gates, then commit** `Document relationship label pairs`

---

### Task 8: The design-decision document

**Files:**

- Create: `docs/designs/seed-ontology-redesign-decisions.md`
- Modify: the spec's status line, to point to it

It explains the outcome of Pieces A–C to someone deciding whether to change it
later. It does not retell the process. Write it from the code as built.

- [ ] **Step 1: Write the document** with these sections:

1. **What the kernel now guarantees**, in one page: seeds cached and frozen,
   where attributes may be created, what a connection's labels must satisfy.
2. **Decisions.** One entry each, giving the decision, the reason, the
   alternative rejected and why, and where it lives in the code:
   - seeds are everything below `?NREF_START`, held in `persistent_term`
   - seeds are frozen at runtime, and which writes that refuses
   - rules live in code; AVPs describe but do not decide, with the runtime
     partner as the one exception
   - placement is a whitelist decided by the nearest seed, with its defaults
   - 14 and 15 warn; 13 is closed
   - each label states its source; the target follows from its reciprocal
   - `target_kind` removed rather than back-filled onto 21–30
   - labels 21–31 can never label a connection
   - pair facts cannot be edited
   - old data stops the boot rather than being migrated
3. **What may change later.** For each item, its present behaviour, what would
   prompt a change, and what the change would touch:
   - which database holds each label family (nref-16 labels in projects only)
   - languages, including `lang_code` directly under 7
   - whether Instance Literals are limited to classes and instances
   - the fate of 14/15, including that their labels cannot connect yet
   - the sweep of remaining direct seed reads
   - governed seed upgrades, once seeds stop being in flux

- [ ] **Step 2: Check every claim against the code.** Each function, error term
  and nref the document names must exist: grep for it.

- [ ] **Step 3: Commit** `Add the seed redesign design-decision document`

---

## Self-review

- **Spec coverage:** seed attributes, tables and lookups (Task 1); stamping,
  permanent-phase rule and load check (Task 2); the four connection checks
  (Task 3); rules (Task 4); retiring `target_kind` (Task 5); documentation
  (Task 7). Task 6 follows from decision 2. Task 8 is the document requested
  for the end of this piece.
- **Order:** `target_kind` is removed only after both callers use the new
  check, so every commit passes the gates on its own.
