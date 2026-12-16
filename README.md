# zigroot

Whole-project dead-code finder for Zig.

[ZLint](https://github.com/DonIsaac/zlint)'s semantic layer analyzes one file at a time. zigroot adds the
project layer above it: it discovers files, follows `@import`s, and walks reachability **across files**. Code
that is only referenced from inside a cycle of dead files or declarations is found, not just code with zero
references.

It reports:

- **Orphan files**: `.zig` files no root reaches.
- **Dead declarations**: `fn`/`const`/`var` declared in a container that nothing reachable uses. A dead cycle
  is reported as one finding.
- **Possibly dead declarations**: reached only through an edge that can't be pinned down (e.g. a runtime-named
  `@field`). Informational; doesn't fail the run.

## Quick start

Requires Zig 0.15.x. No dependencies to fetch; the semantic layer is vendored in `src/semantic/` (see
[Credits](#credits)).

```sh
zig build test
zig build
cd path/to/project   # a directory containing build.zig
zigroot
```

zigroot takes no arguments and analyzes the project rooted in the current directory.

### What it reads

- `build.zig` (scanned syntactically, never executed): `addExecutable` / `addLibrary` / `addModule` roots, and
  `b.createModule(...)` + `.addImport(...)` wiring so `@import("storage")` resolves to a file.
  `addTest` roots are used only to classify test-only files.
- `build.zig.zon`: dependency names are external modules; `.path` dependencies are excluded from orphan
  discovery.
- `.zigroot.zon` (optional): the surface consumed from outside the project (see
  [Export contract](#export-contract)).

### Output

In order: parse errors, external modules, unresolved imports, stale `.zigroot.zon` entries, test-only file
count, orphan files, dead declarations (`path:line:col: kind name`, sorted by file and line), `ZIGROOT:D1` tag
problems, test-only declaration count, possibly-dead declarations. Paths are relative to the `build.zig`
directory.

### Exit codes

| Code | Meaning |
| ---- | ------- |
| 0 | clean |
| 1 | an orphan file, dead declaration, stale contract entry, or tag problem was found |
| 2 | the project couldn't be loaded, or a file has parse errors (its symbol table is partial, so findings can't be trusted) |

## Semantics

- **Roots.** Each root file's `main`; every `export`ed symbol; everything a container-level `comptime { ... }`
  block references; and in library mode every `pub` symbol.
- **Library mode** is decided per root: what an `addLibrary`/`addModule` root reaches has its `pub`
  declarations treated as API, while executables' files are analyzed normally. A file outside the analyzed
  `build.zig`'s own directory (a shared `sdks/` copy, say) gets the same treatment for its `pub`
  declarations; its non-`pub` ones are still checked.
- **Test code isn't use.** A declaration only a `test` block reaches is *test-only*. A file only a test
  reaches is a test-only file. Both are counted, never judged, and never orphans. Imports written inside test
  blocks aren't followed for production reachability.
- **Only declarations are findings.** Parameters, locals, captures and fields fold into a dead parent's
  `(+N nested)` count.
- **`extern` declarations** are never dead: their implementation lives elsewhere.
- **Over-approximate rather than risk a false positive.** A per-target file set picked by `target.os.tag`
  keeps every candidate reachable. An argument handed to code that can't be read (`anytype` with no
  resolvable body, an external generic) edges its members as *possible*.
- **No real type inference, by design.** Only what is written in the source is used. See
  [Limits](#limits).

## What it resolves

Cross-file resolution lives in two places: `SymbolGraph` (same file) and `Resolver` (across an `@import`).

**Imports and build wiring**
- `@import("x.zig")`, named modules from `build.zig`, inline `@import("m").member.chain`.
- Modules bound through helper functions, struct-of-modules returns, option tables, `for` loops over path
  tables, and helpers that take the path as an argument.
- Same module name bound to different files in different `build.zig`s: the hopped field picks the candidate.
- Custom test runners (`.test_runner = .{ .path = ... }`) as test roots.
- `addOptions` names, `b.dependency(...)` modules, `std`, `builtin`, `root`: external, never "unresolved".

**Member chains**
- Static chains: `Foo.bar()`, `Outer.Inner.run()`, through `Symbol.exports`, same-file and cross-file.
- `@field(Foo, "bar")` and mixed `.field` / `@field` hops in one chain.
- Aliases and re-exports (`const P = zigroot.Project;`, `const T = util.Bitflags(Flags);`) followed through
  any number of files.
- Members of inline anonymous structs and unions, including anonymous return types.

**Instance methods (declared types only)**
- Explicit annotations, typed struct-literal initializers, `self`-style parameters.
- Decl literals: `var p: Project = .init(gpa);`, `return .empty;`.
- Call return types, `.?` unwraps, `if`/`for`/`while` captures, `&x.arr[i]`, indexed reads, `for` sources
  that are sliced, addressed, dereferenced or parenthesized (`for (&self.slots) |*s|`,
  `for (self.ptr.*) |x|`), `if` expressions whose branches agree.
- Function-pointer fields, called through their annotated return type.
- std containers by accessor name (`items`, `fetchRemove`, `valueIterator`, ...): the payload type is the
  instantiation's last resolvable type argument.
- Project generics: `anytype` and comptime `type` parameters re-walk the callee's own chains against the
  concrete argument; return types substitute the instantiation's arguments; a re-exported generic is followed
  through its alias; a type kept in a field is reached through the `.name` members the body writes.

**Test code**
- A `test`/`comptime` block has no owning declaration, so what it reaches is seeded directly as a root, chains
  resolved across files.

## Export contract

Surfaces consumed only from outside the project (a codec sibling demos import by path, a symbol a generated
SDK resolves by name) can't be inferred. State them in `.zigroot.zon` beside `build.zig`:

```zig
.{ .exports = .{ "src/catalog/catalog.zig:typeByName", "http.zig:Upload.open", "src/proto_root.zig" } }
```

- `path`: publishes every `pub` declaration in the file.
- `path:symbol`: publishes one. A bare name matches anywhere in the file; a dotted name (`Upload.open`) walks
  container members from the file root.
- An entry naming a file or declaration that no longer exists **fails the run**, reported as stale, with the
  first segment that names nothing.

`.modules` names `@import("name")` specifiers that resolve outside what `build.zig` shows (an `addOptions`
module wired in a helper the scan can't follow). They are reported as external instead of unresolved:

```zig
.{ .modules = .{ "clock", "server_verbs_options" } }
```

A module entry nothing imports, or one the build scripts already resolve, **fails the run**, reported as stale.

## Reviewed dead declarations

A standalone line directly above a dead or possibly dead declaration (`///` doc lines may sit between)
suppresses that finding. Use it on a possibly dead one when you know the edge the scan can't pin down is real:

```zig
// ZIGROOT:D1 ignore kept for the C ABI shim
fn legacyEntry() void {}
```

Only dead and possibly dead findings take a tag. A tag on a live or test-only declaration, or one that doesn't parse, is
reported as a tag problem and fails the run. Orphan files and parse errors can't be tagged.

## Limits

- No inference for instance-method calls whose receiver type comes from usage
  (`inflight.cont.call()` where `inflight` comes from `map.fetchRemove(...)`) beyond the std-container model.
- Generic instantiation tracking goes only as far as a `type`-returning function's own `return struct { ... }`,
  comptime `type` parameters, and return-type substitution.
- `@embedFile` and `@cImport`.
- `build.zig` shapes that need the script evaluated (a custom module-registry helper struct, say) rather than
  scanned. Control flow isn't evaluated: every branch's candidates count.
- A member chain through a multi-bound module name lands on the first candidate that exports the member; if
  several do, only that one is edged.

Gaps are tracked as `issues/NN-*.md`.

## Layout

```
src/
  root.zig            library entry point; test registry
  main.zig            CLI
  Project.zig         file graph, orphan and test-only detection
  File.zig            one parsed+analyzed file (semantic + OwnerMap + SymbolGraph)
  FileId.zig, SymbolId.zig
  ImportGraph.zig     file-level @import edges
  OwnerMap.zig        node -> containing declaration
  SymbolGraph.zig     same-file reference edges
  Resolver.zig        cross-file edges via @import
  FieldChain.zig      Foo.bar() / Outer.Inner.run() / @field chains
  DynamicField.zig    @field(Foo, name) resolution
  InstanceType.zig    declared type of a variable, parameter, capture
  DeclLiteral.zig     .init(...) / return .empty against the expected type
  Roots.zig           automatic roots (main, export, comptime, pub policy, test blocks)
  Reachability.zig    BFS from roots over same-file + cross-file edges
  Scc.zig             Tarjan SCC: a dead cycle is one finding
  Report.zig          findings grouped as path:line:col, classified dead/test-only/possible
  IgnoreTags.zig      // ZIGROOT:D1 ignore tags
  BuildGraph.zig      build.zig module graph and roots
  ZonFile.zig         build.zig.zon dependencies and paths
  ExportContract.zig  .zigroot.zon
  self_test.zig       integration test: analyzes this repo, pins expected findings
  semantic/           per-file semantic analysis (vendored ZLint)
```

## Development

- `zig build test` runs pure unit tests: each `Foo_test.zig` covers its subject with inline synthetic
  fixtures. Register new test files in the `test { ... }` block at the bottom of `src/root.zig`.
- `src/self_test.zig` is the only integration test. It runs zigroot on this repo; a declaration newly dead or
  newly reached fails it. Update its list deliberately.
- Edits under `src/semantic/` must be recorded in `src/semantic/UPSTREAM.md`.
- See `CLAUDE.md` for the contributor conventions.

## Credits

The per-file semantic analysis under `src/semantic/` is copied from [ZLint](https://github.com/DonIsaac/zlint)
by Don Isaac (MIT), commit
[`8cbbb1c`](https://github.com/DonIsaac/zlint/commit/8cbbb1c9c48ebc091d9b230bb98355d53cc251ad), and
modified. `src/semantic/UPSTREAM.md` lists the changes.
