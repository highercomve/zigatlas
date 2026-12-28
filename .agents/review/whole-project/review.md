# zigatlas whole-project review (HEAD af5135c)

Verdict: **rework**. The release build maps itself cleanly and all tests pass, but several findings are wrong in ordinary Zig code, a valid source file can crash the Debug CLI, and two output contracts (`atlas.json` strings and enum declarations) are corrupted.

Scope: the whole repository at `af5135c` (`src/*.zig`, `build.zig`, `README.md`, `testdata/`); every claim below was checked against the current code and, where marked fixture, reproduced with `zig-out/bin/zigatlas` in `/tmp/opencode/za`. The reference project `../nomadfs` named in the review skill is not present in this workspace, so no before/after counts are available.

## Findings

### [critical] Debug build stack-overflows on valid Zig without bracket nesting (Lens A, Lens C)
- Where: `src/scan.zig:855` (`tooDeep`), `src/scan.zig:84` (`Ast.parse`).
- What goes wrong: `tooDeep` only counts `{`, `(`, `[`. A valid 5,000-arm `return if (v == 0) 0 else if (v == 1) 1 else ...;` file has bracket depth 2 and crashes the Debug CLI with `Segmentation fault` (exit -6, stack overflow in `parseIfExpr`/`expectExpr`; fixture `elseif`). Long prefix runs (`?` / `*` / `!`) recurse the same way, and `zig build atlas` / `zig build run` use Debug.
- Fix: parse on a thread with an explicit large stack (or also count `else if` chains and prefix runs in `tooDeep`), and add a regression fixture.

### [high] Enums and untyped unions are emitted as tuple fields (Lens A)
- Where: `src/scan.zig:327` (`if (field.ast.tuple_like)` in `addContainer`).
- What goes wrong: `pub const E = enum { alpha, beta, gamma };` is written as `"tuple": true, "fields": [{"name":"0","type":"alpha"}, ...]`, and `api.md` shows `tuple enum E { 0: alpha, ... }`. Every enum and every bare union tag loses its real name in `atlas.json` and `api.md` (fixture `enum`).
- Fix: use positional field naming only when `tree.tokenTag(container.ast.main_token) == .keyword_struct`; keep tag names for enums/unions.

### [high] Non-UTF-8 source text turns strings into integer arrays and makes `api.md` invalid UTF-8 (Lens A)
- Where: `src/scan.zig:304-307`, `:332-336`, `:441-449`, `:461-480`, `:504-521`, `:583-599`; `src/main.zig:154-155`; `annotationIn`/`noteIdent`.
- What goes wrong: `cleanText` covers only doc lines, signatures and field types. A file with `// @atlas allow: na\xefve`, `@import("caf\xe9.zig")` and `pub fn @"g\xe9"() void {}` parses cleanly, but `atlas.json` contains integer arrays for `id`, `name`, `allowed`, `imports[].target`, `calls[]` and paths instead of strings, and `api.md` is not valid UTF-8 (fixture `utf`).
- Fix: pass every source-derived string through one sanitiser before it enters the model (identifier names, ids, import targets, annotation reasons, call targets, file paths), or sanitise centrally in the JSON/Markdown writers.

### [high] An unreadable directory anywhere under the cwd aborts the whole run (Lens A)
- Where: `src/main.zig:146-148` (`while (try walker.next(io))`), `src/main.zig:67` (default `--usage-root .`).
- What goes wrong: with a mode-000 directory anywhere under `.` (common for Docker volumes or root-owned data), `walker.next` returns `error.AccessDenied`; `main` exits 1 with a stack trace and writes no output, the same exit code as a failed `--check` (fixture `perm`; a usage root is not fatal).
- Fix: catch walker errors in `walkRoot`: for a scan root report and exit 2; for a usage root warn and `leave()`/skip the directory.

### [medium] An unreadable scanned file is silently dropped and the run exits 0, even with `--check` (Lens A/D)
- Where: `src/main.zig:58-64`, `src/main.zig:69`.
- What goes wrong: with `src/a.zig` mode 000 and `src/b.zig` readable, `--root src --check` prints a stderr line, writes an atlas with only `b.zig`, emits no finding, and exits 0 (fixture `unreadable`). A hidden file can hide layer violations from CI while looking clean.
- Fix: record a `parse_error`-style finding or make an unreadable scanned file fatal (exit 2); at least count it in the summary and fail `--check`.

### [high] Two-layer projects can never trigger `thick_frontend` (Lens D)
- Where: `src/checks.zig:262-266` (`if (to_i == li or to_i == cfg.layers.len - 1) continue`).
- What goes wrong: in a normal `cli -> core` project, `core` is the lowest layer, so every call from a thin front end is skipped. With `--layer cli=src/cli --thin cli --layer core=src/core` the same branchy function reports 0 `thick_frontend`; adding a third `base` layer reports 1 (fixtures `thick2`, `thick3`; threshold lowered to 3 for the fixture).
- Fix: skip the lowest layer only when it is explicitly a helper layer (or only with at least three layers), and add a must-report two-layer test.

### [high] `thick_frontend` counts field methods on typed parameters as core calls, and misses optional/typed locals (Lens D)
- Where: `src/scan.zig:572-601` (`calls` records every `param.a.b(` chain as a call), `src/scan.zig:605-664` (`localAliases` only recognizes direct parameter aliases and import aliases), `src/checks.zig:253-270`.
- What goes wrong: `fn parse(cfg: *core.Config, a: u32)` calling `cfg.names.append(a)` where `names: std.ArrayList(u32)` is reported as "drives the core (`src/core/svc.zig:Config.names.append`)" although it only fills a field/std container (fixture `thickfield`). Conversely `handleOpt(svc: ?*core.Service)` with `const s = svc orelse return; s.charge()` records no calls and is missed. That is a false positive for parsing and a false negative for real logic.
- Fix: through typed parameters record only one segment `param.method(` and only when `Type.method` exists in the atlas (drop dangling call ids in `resolveCalls`); track at least one level of optional/typed local values.

### [high] `duplicate_function` still erases container helper names and merges same-named helpers that do different things (Lens D)
- Where: `src/scan.zig:281`, `:307` (`file_names` filled only when `owner.len == 0`), `src/scan.zig:696-701` (`identHash` keeps a bare name hash).
- What goes wrong: `Service.logged` calls `stepA`/`writeLog` and `Service.sent` calls `stepB`/`sendPacket`, with all helper bodies distinct; both methods are reported as the same body because container-scope helpers are hashed as unknown identifiers (`src/scan.zig:281`), and `src/a.zig` + `src/b.zig` helpers with the same name but different bodies make callers hash equal (fixture `clone_methods`, plus the prior `samename` case). Keeping one changes behaviour.
- Fix: record and retain container-scope declaration names per owner, and hash private file-local callees by a normalised body/identity instead of only their name; add must-report/must-not tests.

### [high] `duplicate_fragment` still hides real in-function copies (Lens D)
- Where: `src/clones.zig:190-195` (`len >= period or sameBodyCount(bucket, pa.body) >= 3`).
- What goes wrong: two adjacent copies of a block (`period == len`) and three copies separated by a statement (`sameBodyCount >= 3`) return `null`. Only the repeating rows of an if/else or switch chain should be skipped, but these are direct copies (fixtures `frag_adj`, `frag_triple`; both 0 findings at `--min-clone-tokens 20`).
- Fix: decide chain rows syntactically (record if/switch token ranges in scan) or use a period threshold around one statement; add must-report tests for adjacent and triple copies.

### [high] Same-layer directory import loops disappear when layers are configured (Lens D)
- Where: `src/checks.zig:194` (`suspect = c.upward(f, target) or !c.layered(f) or !c.layered(target)`).
- What goes wrong: `src/net/a/x.zig` importing `../b/y.zig` and `y.zig` importing `../a/w.zig` reports one directory `import_cycle` with no layers, and zero with `--layer app=src/app --layer net=src/net` (fixture `dirloop` vs `dirloop_nolayer`). Same-layer tangles are exactly what `dirCycles` should catch; only strictly downward edges (`to_i > from_i`) are benign.
- Fix: treat an edge as suspect unless it goes strictly down a layer; keep the parent re-export exception; give the no-layer case its own message and add a same-layer must-report test.

### [high] Two modules whose roots share a directory resolve an `@import` to the first module's file (Lens D)
- Where: `build.zig:164` (`scope = dirname(root)`), `src/config.zig:76-90` (`moduleFor` keeps the first entry on equal scope length).
- What goes wrong: `--module backend=src/impl_a/root.zig@src --module backend=src/impl_b/root.zig@src` makes both `src/server.zig` and `src/tool.zig` resolve `@import("backend")` to `impl_a/root.zig` (fixture `modscope`). Two executables with test roots side by side in `src/` is a normal layout; layer/forbidden findings then point at the wrong file and the real edge to `impl_b` is missing.
- Fix: scope module arguments by the importing module's root file and map relative imports through it; at minimum warn and leave ambiguous imports unresolved instead of picking the first.

### [medium] Reflection heuristic treats type positions and field declarations as "bare values" (Lens A/D, new in cdc7a11)
- Where: `src/scan.zig:119-124` (`noteIdent`), `src/checks.zig:282-293` (`unusedPub`).
- What goes wrong: `bare` is set for every identifier not preceded by `const`/`var`/`fn` and not followed by `.`/`(`, which includes type annotations (`fn f(c: Commands)`), field declarations (`Config: u8`), field designators (`.Config = 1`), parameter names and enum tags. A zero-field namespace whose name appears in any of those places is treated as reflected, suppressing all `unused_pub` findings in it: `pub const Commands = struct { pub fn never() void {} }; fn f(c: Commands) void { _ = c; }` reports 0 findings (fixture `reflect_type2`), and a struct field named `Config` hides `Config.never` (fixture `reflect_field3`).
- Fix: derive "handed around as a value" from expression positions (or from the AST) and exclude declarations/types/field names; add a must-not test for a type annotation and a field designator.

### [medium] Fragment merging bridges differing tokens and overstates the repeated size (Lens D, new in cdc7a11)
- Where: `src/clones.zig:219-248` (`mergeMatches`/`near`, `merge_gap = 4`).
- What goes wrong: matches on the same diagonal within `merge_gap` of each other are merged into one span, including tokens that do not match. Fixture `merge_inflate2` has two identical 50-token runs in each of `ca`/`cb` separated by `foo()` vs `bar()` (one differing identifier): the output reports "109 tokens (~1 lines) repeated in 2 places" pointing at both whole functions, although no run longer than 50 tokens is identical, and the same-body copies are reported separately as two more 50-token findings. The README says a long run of identical tokens and the message claims all tokens were repeated.
- Fix: merge only overlapping/adjacent matches (gap 0), or keep the differing gap out of the reported length/location; group the resulting copy set once.

### [medium] `--exclude` also removes files from the usage search, causing false `unused_pub` (Lens A)
- Where: `src/main.zig:153-157` (`walkRoot` calls `isExcluded` for both scan and usage roots).
- What goes wrong: with `--exclude src/gen`, a call in `src/gen/g.zig` to `src/core/h.zig:helper` is no longer counted, so `helper` is reported `unused_pub` (fixture `excl`). Excluded/vendored/generated files should not be scanned, but their references still show the API is used.
- Fix: apply `isExcluded` only when collecting the scan roots (pass a flag or split the walks); keep usage counting independent, as documented.

### [medium] `--forbid` typo validation accepts every selector when a root is `.` (Lens A)
- Where: `src/config.zig:264-269` (`checkSelector` calls `pathHasPrefix(s, root)`; `pathHasPrefix(s, ".")` is always true).
- What goes wrong: `--root . --layer ui=src/ui --layer core=src/core --forbid uii:core` exits 0 and silently disables the rule (fixture `forbid_dot`), contrary to the "typo can't switch the rule off" intent.
- Fix: reject selector spellings that are interpreted as a layer name when no layer has that name (a path side should contain a separator), or validate after collecting files.

### [medium] Relative paths with `..` are not canonicalised against the cwd and diverge from absolute spellings (Lens A)
- Where: `src/config.zig:105-112` (`normalizePath` only calls `relativePosix` for absolute inputs; relative inputs go through `resolvePosix(&.{slashed})` without `cwd`).
- What goes wrong: from cwd `sub`, `--root /abs/sub/src/core --root ../sub/src/ui --layer ui=/abs/sub/src/ui --layer core=../sub/src/core` gives files with no `layer` and unresolved imports (fixture `rel2`: `KeyError: 'layer'`), while consistent spellings report the layer violation. `../sub/src/core` is never reduced to `src/core`.
- Fix: always resolve through `std.fs.path.relativePosix(arena, cwd, cwd, slashed)` (or `resolvePosix` against `cwd` first).

### [medium] `--module` splits paths containing `@` (Lens A)
- Where: `src/config.zig:224-232` (`lastIndexOfScalar(rest, '@')`), `build.zig:199-202`.
- What goes wrong: `--module lib=v@2/root.zig` becomes path `v`, scope `2/root.zig`; `@import("lib")` stays unresolved and `lib.f()` records no call (fixture `modat`). The same happens when `addModuleArgs` emits an unscoped public module whose path contains `@`.
- Fix: use a separate `--module-scope` argument (or a separator that cannot occur in a path), and always emit an explicit scope/separator for unscoped modules.

### [medium] `addAtlasStep` before modules are registered silently drops module imports and `--check` passes (Lens D)
- Where: `build.zig:104-125`, `:150-170` (module graph is walked at configure time, during `addAtlasStep`).
- What goes wrong: moving `addAtlasStep` to the top of `build()` (or modules added conditionally/later) yields no `--module` arguments; both `@import("app")` and `@import("core")` are unresolved, an upward import produces 0 errors, and `--check` exits 0. README says to call it last, but the failure is silent and looks like a clean architecture.
- Fix: collect module arguments at make time in a custom step, or have the tool report unresolved non-std `@import` names.

### [medium] `unused_pub` counts declarations in usage roots/vendor/testdata as uses (Lens D)
- Where: `src/scan.zig:99-124` (`countUsage`/`noteIdent` increments `counts` for every identifier, including `fn`/`const`/`var` declaration names; `bare` excludes declarations only), `src/main.zig:19` + `:67-71` (default usage walk of `.` skips only a small hard-coded list).
- What goes wrong: a declaration `pub fn checksum() void {}` in `testdata/fx/input.zig` makes `src/a.zig:checksum` count as used, so only `neverUsed` is reported (fixture `usage_decl`). `vendor/`, `third_party/`, `deps/`, `testdata/` and sibling projects under the build root silently hide real unused functions; README only says every `.zig` file under the build root counts.
- Fix: skip declaration names when counting uses (use token context/AST, not just `counts += 1`), and consider defaulting to skip `testdata`/`vendor`/`third_party` or documenting `--exclude` for these.

### [medium] Generic type methods' calls are still charged to the generic function (Lens A)
- Where: `src/scan.zig:520` (`.calls = try s.calls(proto, p.owner, body_first, body_last)` ignores `p.exclude`), `src/scan.zig:576-640` (`localAliases` also scans the whole body and misses function-scope aliases declared before the returned struct).
- What goes wrong: in `Queue(T)` with `push` calling `net.send()`, `Queue.push` and `Queue` both get `calls: ["src/net.zig:send"]` (fixture `gen`); calls feed `thick_frontend` and `parallel_implementation` for the generic function too. Conversely an alias declared inside `Stack()` before `return struct { ... }` is charged to `Stack` and not to its methods.
- Fix: pass `exclude` to `calls`/`localAliases` and give the methods of a returned container the function-scope aliases collected before the container.

### [medium] Any `//!` line anywhere in the file sets the file's layer or `allow` (Lens D)
- Where: `src/scan.zig:763-771` (`headerAnnotation` scans every raw line that starts with `//!`, including nested container docs and lines inside multiline strings).
- What goes wrong: a nested `//! @atlas layer: top` inside a struct in `src/b/low.zig` moves the whole file to layer `top`, so its upward import to `top` is not reported (fixture `hdr`: `low.zig` becomes layer `top`, 0 findings). A `//! @atlas allow:` inside a nested container similarly mutes `large_file`; a multiline string line beginning `//!` does the same.
- Fix: read only the leading `container_doc_comment` tokens at the top of the file (the way `fileDoc` does), never raw line text.

### [medium] Containers nested more than 64 levels disappear with no finding (Lens C)
- Where: `src/scan.zig:259-260` (`if (depth > max_container_depth) return;`).
- What goes wrong: 65 nested `const S = struct { ... }` with a `pub fn deep()` at the bottom yields `0 functions`, `parse_errors: 0`, `parse_note: ""` (fixture `deep65`), while 64 levels works and >200 brackets reports a parse error. The cap is unnecessary because `tooDeep` already bounds nesting; the output silently under-reports.
- Fix: drop `max_container_depth` (rely on `max_nesting = 200`) or record a file-level `parse_note`/info finding when it is hit.

### [medium] Alias resolution stops after 8 rounds and silently loses calls (Lens C)
- Where: `src/scan.zig:20` (`max_alias_rounds = 8`), `src/scan.zig:362-378`.
- What goes wrong: a chain of nine backward declarations `const a0 = a1; ... const a8 = @import("b.zig");` followed by `a0.g()` leaves `f.calls = []` (fixture `alias9`); with seven links it resolves. The round loop already terminates when a round makes no change, so the fixed cap only trades a worst-case quadratic pass for a silent false negative in call-based checks.
- Fix: resolve aliases on demand per lookup with an in-progress mark and a `vars.len` bound, or emit an info finding when the cap is hit.

### [medium] `deps.mmd` drops a third layer from mixed directories and draws empty layer groups (Lens D)
- Where: `src/render.zig:311-337` (`dir_layer` is set to `""` when mixed, then `gop.value_ptr.len > 0` prevents any further layer from being appended; substring matching in `indexOf(label, layer)` also confuses prefixes).
- What goes wrong: `src/` holding files in `top`, `mid` and `base` is drawn as `n_src["src (top, mid)"]` and the `base` subgraph is still emitted empty (fixture `deps3`); a layer named `net` is also hidden after `network`. The graph misleads readers about where files live.
- Fix: keep a set/list of distinct layers per directory and join at the end; skip subgraphs with no nodes; match layer names exactly.

### [low] `lookup` and `typeAlias` turn allocation/overflow failures into "no alias" (Lens C)
- Where: `src/scan.zig:412-421` (`key_buf: [512]u8 ... catch return null`), `src/scan.zig:655-660` (`member.append... catch return null`).
- What goes wrong: with an owner path longer than 512 bytes, a file-scope alias is no longer found from nested containers and calls disappear; OOM in `typeAlias` silently becomes "untyped parameter" instead of an error. Both are silent wrong results and bare-number limits.
- Fix: key aliases by `(owner, name)` or allocate the key in `s.tmp` with `try`; make `typeAlias` return `Allocator.Error!?Alias`.

### [low] Re-export chains beyond 8 hops leave dangling call targets with no note (Lens C)
- Where: `src/scan.zig:142-162`.
- What goes wrong: a 9-hop re-export chain keeps `src/f0.zig:x.go` (a function id that exists nowhere) instead of dropping or marking it; this still feeds `thick_frontend` classification and `parallel_implementation`'s "neither calls the other" test. A self-alias can grow a long dotted target.
- Fix: when the hop cap is hit, drop the call or mark it unresolved/skip it in checks; optionally count capped resolutions in stats.

### [low] `zig build test` logs look like failures although tests pass (Lens A/D)
- Where: `src/config.zig:272-275` (`fail` always prints usage), test `a misspelt rule is rejected` at `src/config.zig:314-320`.
- What goes wrong: the expected-invalid-arguments test writes the full usage text to stderr; `zig build test` prints `failed command: .../test ...` even though exit status is 0 and all tests pass, misleading CI logs.
- Fix: return the message from `parse` and print it in `main`, or suppress printing under `builtin.is_test`.

### [low] `--root` given a file bypasses `--exclude` (Lens A)
- Where: `src/main.zig:122-126` (`error.NotDir => try out.append(arena, root); continue;`).
- What goes wrong: `--root src/a.zig --exclude src/a.zig` still scans `a.zig`, unlike the directory walk which filters excluded paths.
- Fix: check `isExcluded` before appending a file root (and only when collecting scan roots).

## Checked and found sound

- `zig build test` passes in Debug and `-Doptimize=ReleaseSafe` (29 unit tests + 2 CLI fixtures); `zig fmt --check src build.zig` is clean. The only noise in the test log is the expected-failure usage output noted above.
- Self-atlas (`zig build atlas`, Debug): 7 files, 3,576 lines, 147 functions (23 pub), 32 types, 31 tests, 19 project import edges; 0 errors, 0 warnings, 9 notes (`duplicate_fragment` 2, `complex_function` 3, `many_params` 3, `large_file` 1). The self-atlas has no layer violations or import cycles.
- Determinism: all output maps are iterated in sorted/deterministic order or go through total-order sorts (`windowLess`, `longerFirst`, `findingOrder`, `dirEdges`, `files` sorted before scanning); two runs on the same tree produced byte-identical output. Hash-map iteration does not reach `ATLAS.md`/`atlas.json`/`deps.mmd`/`files.dot`.
- Arena discipline: scratch arenas in `scan.Builder.addFile` are deinitialised after each file; directory handles and walkers are closed with `defer`; the output directory is closed on return; no non-arena allocations were found on the normal path.
- AST/slice guards: `isImportCall`/`closingParen` look-ahead is bounded for the normal call sites; `metrics` guards `open < 256` and uses saturating `-|` on depth/prongs; `inTest` binary search assumes sorted non-overlapping test ranges, which `run` guarantees; `tooDeep` handles unmatched closers with `-|=`.
- `cleanText` stops on UTF-8 character boundaries and replaces invalid bytes with `?` for the fields it covers; `lineStarts` handles empty files and files without trailing newline.
- Tarjan is iterative and bounded by vertices/edges; `duplicateShapes` candidates are capped per name; clone window collection and match buckets are bounded by `max_bucket`/`max_fragments`.
- `config.parse`: `--check` default/level parsing, `--thin` unknown-layer rejection, `--forbid` reason splitting and `NumberField`/`Config` field alignment are consistent; `usage` is generated from `Config{}` defaults.
- Build API: `Options`/`Layer`/`Rule`/`Module` field names and defaults match `config.zig`; `build.zig` passes every numeric option to the CLI. JSON schema currently carries `"schema": 1` and the fields documented in `model.zig`, apart from the non-UTF-8 corruption finding.

## Not covered

- A full scan of nomadfs or another real project (`../nomadfs` is absent), so no before/after count comparison.
- Windows path handling (drive letters, backslashes beyond the POSIX normalisation tests).
- Files larger than 64 MiB and symlinked/mount-edge roots beyond the unreadable-file fixture.
- A consumer project exercising `addAtlasStep` directly (the module-scoping CLI fixture reproduces the core resolution bug, but the build-graph collection itself was not re-run).
- Performance/memory at very large scale (100k+ lines with pathological clone buckets); `mergeMatches` remains a candidate for quadratic per-pair work.
