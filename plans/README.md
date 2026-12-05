# Implementation plans

Plans 007 to 012 date from 2026-11-26, against commit `33844b4`, and target
memory. Plans 001 to 006 (search speed) landed or were rejected; version
control history holds them.

Execute in the order below. Each executor must read the plan fully before
starting, honor its STOP conditions, and update its row when done. A plan's
drift check compares the quoted code with the live file.

## Execution order and status

| Plan | Title | Priority | Effort | Depends on | Status |
|------|-------|----------|--------|------------|--------|
| 007 | The full index rescan runs in a helper process | P1 | M | none | TODO |
| 008 | Each full rescan logs its reason | P1 | S | 007 | TODO |
| 009 | Search scratch memory is released when a search ends | P2 | S | 007 | TODO |
| 010 | The image preview decodes at display size | P2 | S | none | TODO |
| 011 | The icon cache stores each distinct bitmap once and holds 8 MB | P2 | S | none | TODO |
| 012 | A report names the owner of each megabyte of idle memory | P3 | M | 007, 009, 011 | TODO |

Status values: TODO | IN PROGRESS | DONE | BLOCKED (with one-line reason) | REJECTED (with one-line rationale)

## Dependency notes

- 008 and 009 come after 007 because all three edit `src/index/engine.zig`. That file has 591 lines and a 600-line limit. Plan 007 removes lines.
- 010 and 011 both edit `src/fs/media.zig` and `src/tests/media.zig`, in different parts. Run them one after the other.
- 012 is a measurement. It comes last so that it measures what the other plans leave.

## Selection

The owner asked for plans on all seven findings of the 2026-11-26 audit.
Two findings did not survive a second check, and one new finding replaced
them. See "Findings considered and not planned".

## Measured baseline (2,400,747 entries, ReleaseFast, 2026-11-26)

| State | Value | Source |
|---|---|---|
| Fresh start, index up to date | 38 to 54 MB | `footprint <pid>` |
| During a full rescan | 867 MB peak | `phys_footprint_peak` |
| After a full rescan | 222 MB, then 149 MB | `footprint <pid>` |
| Live heap after a rescan | about 13 MB | `malloc_history -allBySize` |
| Bench idle | `idle_mb=41.31` | `zig build bench` |
| Bench after searches | `after_search_mb=67.81` | `zig build bench` |
| Slowest app query | `test spec ts` 12.1 ms p50 | `zig build bench` |
| One-word app queries | 0.06 to 0.6 ms p50 | `zig build bench` |

## Targets and what the plans reach

- **Peak under 80 MB.** Plan 007 removes the 867 MB peak and the 150 to 270 MB that stays after it from the app process. Plans 009, 010, and 011 remove the next three sources. The helper process of plan 007 still needs about 800 MB for about 50 seconds.
- **Idle under 20 MB.** Not reachable with the current UI stack. About 9 MB is system framework data, 12.5 MB is Metal drawables while the window draws, 8.7 MB is CoreAnimation and AppKit, and about 14 MB is inside the nanoui dependency. Plan 012 produces the exact figures and the reachable number.

## Findings considered and not planned

Rejected on 2026-11-26:

- **Run inline search off the UI thread.** The slowest measured query is 12.1 ms, and one-word queries are under 1 ms. A worker thread would add a stale-result state to inline search in `src/app/session.zig` for no visible gain. Measure again if the index grows past 10 million entries.

Deferred. Each is real, with a larger design or a less certain gain:

- **Write the live overlay back to the index file** (open hazard H4). Each start replays every file event since the last full build: about 40 seconds at 52% CPU for a 2-hour gap. Plan 008's log decides the order of this work.
- **Replay a gap before a full rescan** (open hazard H3). The Rust reference does it in `ref/rust/founder/crates/fsearch/src/engine.rs:720-800`. Plan 008's maintenance notes hold the decision table.
- **Lower the rescan's own memory.** `walk.RawEnt` is 40 bytes per entry, every listing stays in memory until the build ends, and the build holds a second copy. After plan 007 this memory is in the helper, not the app.
- **Draw icons and previews off the UI thread.** Each new folder path costs one `iconForFile:` call during a frame. No hitch was measured.
- **Per-entry hash lookup for overrides**, **small folder scopes**, **three-letter fuzzy words without a floor**, **cold first query**: carried over from 2026-11-24, not measured again.

Rejected on 2026-11-24:

- **Send `ext:` multi-word queries through the folder memo.** A prototype made `src main ext:zig` slower, 128 µs to 5.6 ms.
- **Fix `SearchCache` in place.** The uncached search was faster at every measured keystroke.

## Not audited on 2026-11-26

- Memory while the user drives the gallery, the preview, and Quick Look. The app was measured at start, at rest, and during a rescan only.
- Correctness, security, tests, dependencies, and documentation. The audit covered memory and speed.
