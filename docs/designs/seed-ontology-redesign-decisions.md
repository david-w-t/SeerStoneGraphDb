<!--
Copyright (c) 2026 David W. Thomas
SPDX-License-Identifier: GPL-2.0-or-later
-->

# Seed Ontology Redesign — Decisions

**Status:** implemented (2026-12-23), in three pieces: seed cache, attribute
placement, relationship label pairs. This records what was decided and why,
for anyone deciding whether to change it. The original design is
`seed-cache-attribute-placement-label-pairs-design.md`; the current shape is
described in `../Architecture.md`.

## What the kernel now guarantees

**Seeds are fixed while the system runs.** A seed is any environment node
created before `graphdb:start/2` switches to the runtime phase. All seeds are
held in memory, and no public write changes a seed's record afterwards. New
nodes and arcs can still attach to one.

**Runtime attributes go where they belong.** Names go under 11 or 12, literals
under `Instance Literals`, relationships under 14, 15 or 16. Every other seed
group is closed.

**A connection's labels make sense together.** The two labels are a recorded
pair, neither is a structural label (21–31), and both end nodes are of a kind
the labels allow. The same holds for a connection rule, both when it is created
and when it fires.

**Data from another version does not boot quietly.** If stored seeds disagree
with the code, startup stops and says why.

## Decisions

### 1. Seeds are everything below `?NREF_START`

The nref boundary decides, not a list. Everything the bootstrap file and the
worker `init/1`s create falls below it, so a new seed is cached without being
registered anywhere.

- **Rejected:** a hand-kept list of seeds. It would go stale without notice.
- **Storage:** one `persistent_term` map. Reads take no lock and make no
  gen_server call, so they are safe inside an Mnesia transaction. A gen_server
  or an ordinary Mnesia read would have been slower, and a gen_server call
  inside a transaction can deadlock.
- **Where:** `graphdb_seeds:load/0`, called from `graphdb:start/2`.

### 2. Seeds are frozen at runtime

The cache is only right if nobody writes a seed behind it.

| Write                                                              | On a seed                          |
| ------------------------------------------------------------------ | ---------------------------------- |
| `update_node_avps`, `retire_node`, `unretire_node`                 | `permanent_node_immutable`         |
| `add_superclass`, `add_qualifying_characteristic`, `bind_qc_value` | `permanent_node_immutable`         |
| `graphdb_attr:retro_stamp_attribute_types/0`                       | `{permanent_node_immutable, Nref}` |
| `graphdb_mgr:rebuild_caches/0`                                     | skips the row                      |

- **Consequence:** no qualifying characteristic, superclass or bound value can
  be added to a seed class while the system runs.
- **Rejected:** refusing the retro-stamp outright. Workers call it whenever
  they start, so a restart by the supervisor would never succeed. It refuses
  only a call that would really write a seed.

### 3. Rules live in code; AVPs describe

Placement and allowed kinds are decided by code and by a node's position under
a seed. The same facts are stamped on the nodes, so the graph describes itself,
but changing a stamp does not change a rule.

- **Rejected:** reading the rules from AVPs. An ordinary data edit could then
  change what the kernel allows.
- **One exception:** a runtime label's partner is read from its
  `reciprocal_attribute`. Nothing else records it. Decision 9 protects it.
- **Where:** `graphdb_seeds:placement/1`, `seed_pairs/0`, `source_kinds/1`,
  `reciprocal/1`.

### 4. Placement is a whitelist, decided by the nearest seed

The nearest seed at or above the proposed parent decides, so a runtime grouping
follows the group it sits in, at any depth. A seed group the table does not
name is closed. A refusal is `{parent_not_allowed, AttrType, ParentNref}`.

Defaults moved to match: names to 12, literals to the new `Instance Literals`
group, relationships to 16. They used to be 6, 7 and 8, which are now closed.

- **Rejected:** a list of forbidden parents. A new seed group would be open
  until someone remembered to forbid it.
- **Runtime only:** workers create seeds through the same functions, before the
  switch.
- **Where:** `graphdb_seeds:anchor/1` and `placement/1`; enforced in
  `graphdb_attr`.

### 5. Families 14 and 15 warn; 13 is closed

Nothing yet needs runtime labels between attributes (14) or classes (15), but
nothing rules them out, so creating one logs a warning and goes ahead. The
warnings are evidence for a later decision. Categories exist only at bootstrap,
so 13 is closed.

### 6. Each label states its source; its reciprocal states the target

An edge is stored as two rows, and the reverse row starts where the forward row
ends. So a label's allowed targets are its reciprocal's allowed sources, and
one fact per label is enough.

Runtime pairs share a parent, so both ends have the same kind: instance under
16, class under 15, attribute under 14. A relation that joins different kinds
needs a seed pair, which is how `applies_to` (class to instance) works.

- **Rejected:** storing both source and target on each label. The two copies
  could disagree.
- **Where:** `graphdb_seeds:seed_pairs/0` for seed labels, `family/1` for
  runtime labels, and `graphdb_attr:check_connection_labels/4` for the check.

### 7. `target_kind` was removed, not back-filled

The work began as a plan to add `target_kind` to labels 21–30. The data did not
fit: `target_kind` held one kind, and most of those labels join several. For
example, 26 leads from a class to a subclass or to a template.

`create_relationship_attribute_pair` lost the argument; its optional third
argument is now the parent. `graphdb_mgr:create_attribute/3` refuses unknown
keys for a relationship with `{unknown_avps, Keys}`, so a leftover
`target_kind` is reported, not ignored.

### 8. Labels 21–31 never label a connection

The kernel writes these itself, for hierarchy and class membership. A
connection using them would look like structure to anything that reads by label.
The kind checks alone would not stop it: 28 and 27 are a valid pair between two
instances. The error is `{structural_arc_label, N}`.

### 9. A label's pair facts cannot be edited

`source_kind` and `reciprocal_attribute` are set when the pair is created.
`update_node_avps` and `mutate` refuse both with `{reserved_attribute, Nref}`.
Otherwise an edit could forge a pair or break one already in use.

- **Consequence:** a pair created wrongly cannot be corrected. Create another.

### 10. Old data stops the boot

Seeds and storage are still changing, so there are no migrations. Three checks
catch old data at startup:

| Error                                                      | Found by               |
| ---------------------------------------------------------- | ---------------------- |
| `{stale_data_directory, Dir, Differences}`                 | `graphdb_bootstrap`    |
| `{label_not_seed, Label, Nref}`                            | `graphdb_seeds:load/0` |
| `{seed_label_mismatch, Nref, Attribute, Expected, Actual}` | `graphdb_seeds:load/0` |

- **Rejected:** repairing the data at startup. Each repair is a migration in
  disguise, to be kept and tested for every earlier version.
- **Consequence:** the workers start before the last two checks run, and may
  add new seeds and stamps to the old directory first. To go back to the older
  version, use a copy made before the upgrade.

## What may change later

### Which database holds each label family

- **Now:** nothing ties a label family to a database. Labels under 16 are used
  in projects, but also in the environment: English and other languages, rule
  instances, and `applies_to` / `applied_by`.
- **What would prompt it:** distributing projects (SP3), or wanting the
  environment free of instances.
- **What it touches:** those four writers and the seed pair table.

### Languages

- **Now:** languages are instances in the environment. `lang_code` sits
  directly under 7, which is closed to runtime attributes, and not in the
  `Language Literals` group.
- **What would prompt it:** the next work on the language layer.
- **What it touches:** `bootstrap.terms`, `graphdb_language:init/1` and the
  ontology diagram.

### Whether Instance Literals are limited to classes and instances

- **Now:** intended for them, but not enforced. A literal from this group can
  be set on a runtime attribute.
- **What would prompt it:** finding such values where they cause trouble.
- **What it touches:** `graphdb_mgr:update_node_avps_in_txn`, and every
  function that accepts AVPs when it creates a node.

### Families 14 and 15

- **Now:** labels can be created, with a warning, but cannot label a
  connection. Both ends of a connection must belong to a class, and only
  instances do. Through a project the attempt ends in `source_not_found`, because
  classes are not stored there; in the environment, in `source_has_no_class`.
- **What would prompt it:** a real need to connect classes or attributes, or
  warnings that turn out to be nothing but mistakes.
- **What it touches:** to open them, how a connection finds its template, and
  where its rows are stored. To close them, two entries in
  `graphdb_seeds:placement/1`.

### Remaining direct seed reads

- **Now:** the new checks read seeds from the cache. Some older code still
  reads them from Mnesia, or asks a worker through `seeded_nrefs/0`. The
  answers are the same.
- **What would prompt it:** a slow path, or needing one of those lookups inside
  a transaction, where a gen_server call is not allowed.
- **What it touches:** each caller in turn, replaced by `graphdb_seeds:nref/1`
  or `node/1`.

### Governed seed upgrades

- **Now:** changing a seed can mean moving `data/` aside and starting again.
- **What would prompt it:** the first data worth keeping. That is also when the
  "In Flux" section of `CLAUDE.md` goes.
- **What it touches:** decision 10 becomes a versioned upgrade that runs before
  the runtime switch, while seeds are still writable, so that the cache loads
  the new values.
