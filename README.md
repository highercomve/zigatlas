# zigatlas

A `zig build atlas` step for any Zig project. It parses the sources with
`std.zig.Ast` and writes a map of the code (files, imports, types, functions,
calls), plus a list of places that look duplicated or break the architecture.
The output is written for LLM agents and reviewers to read quickly.

Comments steer it the way swag's comments steer Swagger output: annotations
in comments set layers and mute findings you have accepted.

## Output (`zig-out/atlas/`)

| file | what |
|---|---|
| `ATLAS.md` | Overview: stats, layer table, directory dependencies, findings (most severe first), hotspots |
| `api.md` | Every file with its doc line, public types (with fields) and public function signatures, by directory. Search it before writing a new helper |
| `atlas.json` | Everything: files, imports, functions (metrics, cross-file calls), types, findings |
| `deps.mmd` | Directory dependency graph (Mermaid), grouped by layer |
| `files.dot` | File import graph (Graphviz) |

## Findings

| kind | meaning |
|---|---|
| `duplicate_function` | Function bodies that are the same apart from local names, type names and literal values. The functions they call must match; private helpers in different files or containers keep distinct identities |
| `duplicate_fragment` | A long run of identical tokens (default 60), in different functions, adjacent copies, three or more copies, or far apart in one. Local names are ignored; field, method and called function names are kept. Runs with no control flow (tables, initializers) and the repeating rows of one if/else or switch chain are skipped. Copies are grouped so one copied region is reported once with all its locations; non-matching tokens between runs are not bridged |
| `duplicate_shape` | Structs with the same (or ≥80% the same) field names. Tuple structs are skipped |
| `parallel_implementation` | The same top-level function name in several files with similar bodies (≥50% of token pairs), where neither calls the other. Copies already reported as `duplicate_function` are not repeated |
| `layer_violation` | An import from a lower layer up into a higher one |
| `forbidden_import` | An import an explicit rule forbids (e.g. skipping a layer) |
| `import_cycle` | Files that import each other in a loop, or directories whose imports loop. Directory loops are reported unless every edge goes strictly down a layer: same-layer tangles count, and loops that leave or climb the layers get their own message |
| `thick_frontend` | A function in a `thin` layer that branches a lot (complexity above 10) and calls into another layer. Calls through import aliases, local imports, typed parameters (`svc: *core.Service`) and optional/typed locals (`const s = svc orelse return; s.charge()`) count; field methods (`cfg.names.append`) and std container calls do not. With three or more layers, calls to the lowest layer are treated as helpers and skipped; a two-layer project counts calls to the layer below. Pure parsing is not reported |
| `long_function`, `complex_function`, `many_params`, `large_file` | Hotspots over the thresholds. Generic types (`fn List(T) type { return struct {...} }`) are measured as types: their methods one by one, with calls charged to the methods, not the generic function |
| `unused_pub` | A public function whose name appears nowhere else in the project. Uses are counted from expressions only: declarations, type positions, field names, designators, parameter names and enum tags are not uses, so reflected types must be handed around as values or marked with `@atlas allow`. Every `.zig` file under the usage roots counts (tests, tools), not only the scan roots; under the default root `.`, `testdata/`, `vendor/`, `third_party/` and `deps/` are skipped. `export`/`extern` functions, module roots and std hook names (`format`, `jsonStringify`, `hash`, `eql`, …) are skipped |
| `unresolved_import` | A non-std `@import("name")` that resolves to no project file, usually a missing `--module` mapping or a dependency not declared external. Mute with `@atlas allow` or declare it with `--module`/`--external-module` |
| `missing_errdefer` | `const x = try gpa.alloc(...)` (also `create`, `dupe`, `allocPrint`, ...), and a later `try` or `return error.X` can leave before `x` is freed, returned, stored or handed to another function |
| `returns_freed` | `return x` where a `defer` of the same or an enclosing block frees `x` (`free`, `destroy`, `deinit`), or `list.items` of an `ArrayList` it frees |
| `returns_stack_memory` | A returned pointer or slice into a local `var`, directly, through a `const` slice or through `bufPrint` |
| `parse_error` | A file that doesn't parse, at the first error's line. An unreadable scanned file is also an error finding (the note names the filesystem error) |
| `unknown_layer` | An `@atlas layer` annotation naming a layer the configuration doesn't have |

The three memory findings are warnings, so `--check` alone doesn't fail on
them; `--check warn` does. Memory from an arena is never reported: an allocator
counts as one when its name or type contains `arena` (or is a
`FixedBufferAllocator`), when it was made from one in the same function, when it
is `b.allocator` or `step.owner.allocator` (a `std.Build`, going by the names),
or when `Options.arenas` (`--arena NAME`) lists its name.

## Use it in a project

Add the dependency (this writes the URL and hash into `build.zig.zon`):

```sh
zig fetch --save git+https://github.com/highercomve/zigatlas
```

Or, while working on zigatlas next to your project:

```zig
.dependencies = .{
    .zigatlas = .{ .path = "../zigatlas" },
},
```

`build.zig`:

```zig
const zigatlas = @import("zigatlas");

pub fn build(b: *std.Build) void {
    // ...
    _ = zigatlas.addAtlasStep(b, .{
        .roots = &.{ "src" },
        // Top (front ends) to bottom (foundations). A layer may import
        // itself and the layers below it.
        .layers = &.{
            .{ .name = "cli", .paths = &.{"src/main.zig"}, .thin = true },
            .{ .name = "fs", .paths = &.{"src/fs"} },
            .{ .name = "cluster", .paths = &.{"src/cluster"} },
            .{ .name = "net", .paths = &.{"src/net"} },
        },
        .forbid = &.{
            .{ .from = "fs", .to = "net", .reason = "fs reaches the network through cluster" },
        },
    });
}
```

Call `addAtlasStep` at the end of `build()`: it reads the `@import` names
from the modules and compile steps defined so far. If it is called earlier, or
a name is missing, the tool reports `unresolved_import` instead of letting
`--check` pass silently. Then:

```sh
zig build atlas               # write zig-out/atlas
zig build atlas -- --check    # also fail when error findings exist (CI gate)
zig build atlas -- --check warn
```

A package can offer the step to its own users, whose build doesn't know
zigatlas: resolve it there and call `zigatlas.addAtlasStepFrom(b, dependency,
options)`. Ask for the dependency with `.optimize = .ReleaseSafe`; the default is
a slow Debug build.

`@import` names are taken from the build graph: public modules
(`b.addModule`) everywhere, each module's imports (`addImport`, on
`createModule` modules and compile steps too) inside that module's root file
and directory, and the modules exported by dependency packages. Two modules
with the same name are scoped to their root file, so neighbouring test roots
in one directory do not shadow each other; identical names with the same
scope pointing at different files stay unresolved instead of picking the
first.

Add project modules the graph cannot see with `Options.modules` (or
`--module NAME=PATH` plus `--module-scope DIR` on the CLI). Imports from
dependencies or generated modules (for example an `about` options module
built by a nested package's own `build.zig`) go in `Options.external_modules`
(or `--external-module NAME`); they are recorded but not reported as
unresolved. See `Options` in `build.zig` for the thresholds. Paths can be
written as `src`, `./src/` or absolute, including relative `..` paths;
`.roots = &.{"."}` scans the whole project.

```zig
_ = zigatlas.addAtlasStep(b, .{
    .roots = &.{ "src", "gui/src" },
    .modules = &.{.{ .name = "core", .path = "src/impl/root.zig", .scope = "src/main.zig" }},
    .external_modules = &.{ "about", "oriel_app" },
    // ...
});
```

`--exclude PATH` skips files when scanning only; uses in excluded, generated
or vendored files still count for `unused_pub`. The default usage search
under `.` skips `testdata/`, `vendor/`, `third_party/` and `deps/`; pass
`--usage-root` to count a directory explicitly. A root passed as a file also
honours `--exclude`.

Output strings are sanitised to valid UTF-8, so source text with non-UTF-8
bytes still yields valid `atlas.json` strings and `api.md`.

`--check` prints each failing finding as `file:line: severity: kind: message`.
Exit codes: 0 done, 1 `--check` failed, 2 bad arguments, a root that can't be
opened or read, or no `.zig` files. An unreadable scanned file becomes an
error finding (so `--check` fails), while an unreadable `--usage-root` warns
and is skipped. `--forbid` selectors must name a configured layer or a path
under a root, so a typo cannot switch a rule off.

`atlas.json` carries `"schema": 1` and the layers it checked; fields are only
added, and the schema number goes up when one changes.

## Annotations

```zig
//! @atlas layer: storage        file header: put this file in a layer (overrides paths)

// @atlas allow: C ABI exports live here
const mobile_api = @import("mobile/api.zig");   // mutes findings on this import

/// @atlas allow: called from the webview by name
pub const Commands = struct { ... };            // mutes the type and everything in it
```

Only leading `//!` file-header tokens set the file's layer or `allow`; a
nested container's `//!` comment or a line inside a string does not. `@atlas
allow` goes on the line of the declaration or import, or in the comment block
directly above it. In the `//!` header it mutes the file's `large_file`
finding. A memory finding is also muted by an `@atlas allow` on or above the
line it points at. Parse errors and unreadable files can't be muted;
`unresolved_import` can be muted with `@atlas allow` on the import line.

## Run it directly

```sh
zig build
zig-out/bin/zigatlas --root src --layer fs=src/fs --layer net=src/net --out /tmp/atlas
zig-out/bin/zigatlas --root src --module core=src/core/root.zig --module-scope src/main.zig
zig-out/bin/zigatlas --root src --external-module oriel
zig-out/bin/zigatlas --help
```

## Limits

It reads syntax, not semantic analysis. Calls are resolved through import
aliases (`alias.fn(`, `alias.Type.fn(`), the re-exports behind them, local
imports, typed parameters (`svc: *core.Service`) and optional/typed locals
(`const s = svc orelse return`, `svc.?`, `svc catch`); method calls on other
values (`self.store.get()`) are not followed. `unused_pub` treats a type as
reflected only when it appears in an expression position (for example handed
to a `run(.{ .commands = Commands })` call), not in a type annotation or field
designator; functions called purely by name through reflection still need an
`@atlas allow`, and a function with a common name (`get`, `init`) is never
reported. Bracket nesting deeper than 200, or an expression nesting (a long
`else if` chain or prefix run) beyond 20,000, is reported, not parsed;
parsing runs with a large dedicated stack so deep yet valid input is accepted.
Works with Zig 0.16.0,
0.17.0 and master; it parses with the compiler's `std.zig.Ast` of the
installed version.

The memory findings look at one function at a time and stay quiet when they
can't tell. They don't know a plain `Allocator` parameter is an arena unless its
name says so, don't follow a value once it has a second name or was passed to a
function they don't know, and don't cover allocations assigned straight to a
field or inside a struct literal, or the bodies of `test` blocks. An
`errdefer if (owned) ...` counts as cleanup, whatever its condition, and a
`@cmpxchg` as handing the memory over, also when it fails. A method of the value
itself (`x.linkInto(&list)`) is only taken for a release by its name (`deinit`,
`release`, ...); mute the line if it is one under another name. No memory
finding is not proof of no memory bug: keep testing with
`std.testing.allocator` and `std.testing.checkAllAllocationFailures`.

## Develop

```sh
zig build test          # unit tests
zig build atlas         # zigatlas maps itself (layers in build.zig)
zig fmt --check src build.zig
```

Reviews follow `.agents/skills/review/SKILL.md` (also linked as a Claude Code
skill in `.claude/skills/review`). It reviews in four lenses: Zig correctness,
memory and resources, Power of 10, and the tool's design. That last lens covers
the scan → analysis → render pipeline, the `build.zig` API other projects call,
and how far each finding kind can be trusted. Reviews are written to
`.agents/review/<scope>/review.md`.

## License

[MIT](LICENSE) © 2026 Sergio Marin
