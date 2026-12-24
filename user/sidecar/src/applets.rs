//! The POSIX sidecar's built-in applet registry — BusyBox-style argv
//! dispatch, miniature (Phase 2 design §6.2 step 9).
//!
//! Programs on the rootfs are script files whose first line names an
//! applet (the crate-level exec model); the applets read their arguments
//! from `Ctx::argv`. `register_default_applets` installs the system
//! applets every POSIX sidecar needs:
//!
//! - **`init`** — the boot script runner. Executes `/etc/init.rc` line by
//!   line, forking one child per command and waiting for it; a child that
//!   exits nonzero aborts the script (fail-fast), so a failed step like
//!   `netcheck` halts the boot (the design's
//!   "rc scripts" step). Commands parse through the same word parser as
//!   `sh` — quotes, backslash escapes, `<`/`>` redirects (`$?` expands to
//!   0 and `$VAR` to nothing, since init tracks no status and has no
//!   environment). A line containing `|` fails 127:
//!   init runs one command per line, and a piped line is an error, not a
//!   silently dropped stage. `#` comments and blank lines are skipped.
//!   When the script is consumed, init exits 0 (a real init would park
//!   forever and reap orphans — the `WaitingChild` park + orphan-reparent
//!   machinery is already there, and the entry's event loop owns the
//!   "never exits" half).
//! - **`cat`** — copies its first argument (or stdin) to fd 1, using
//!   `read_blocking` so it parks on an empty stdin instead of spinning.
//! - **`grep`** — prints the lines of stdin (or the named files) matching
//!   a small glob pattern (`*` any run, `.` any one char, `\x` literal
//!   `x`, substring match); exits 0/1 on match/no-match, like grep.
//! - **`wc`** — counts lines / words / bytes of stdin (or named files),
//!   right-aligned like coreutils; the count ends only at EOF, so it
//!   exercises pipe fd closure (`echo hi | wc`).
//! - **`head` / `tail`** — the line-window pair: `head -n N` prints the
//!   first N lines and exits without draining the input (partial-pipe
//!   semantics — a still-writing child's next write fails `EPIPE` once
//!   head's fd table drops), while `tail -n N` buffers a sliding window
//!   to EOF (parking like `wc`) and prints the last N lines.
//! - **`sort`** — buffers the whole input (stdin or named files
//!   concatenated) across reads, then emits the lines in lexicographic
//!   byte order; the emit phase parks on a full pipe like `cat` and
//!   observes `EPIPE` if the reader leaves early (`cat | sort | head`).
//! - **`seq`** — the pure producer: prints integers `FIRST..LAST` (step
//!   `STEP`), one per line, filling the 4 KiB pipe and parking, so the
//!   reader-side applets get a real fast writer (`seq 10000 | head`).
//! - **`tee`** — the two-writer fan-out: copies stdin to stdout and to
//!   each named file per chunk; a full stdout pipe parks without
//!   rewriting the files, and an early-exiting reader (`tee | head`)
//!   wakes the stdout retry to `EPIPE`.
//! - **`tr`** — the streaming character filter: `tr SET1 SET2` maps
//!   each byte (a 256-byte table built once at init; `SET2`'s last byte
//!   repeats for a longer `SET1`) and `tr -d SET1` deletes, with ranges
//!   (`a-z`) and backslash escapes in the sets; a full pipe parks with
//!   the translated chunk pending.
//! - **`cut`** — the column extractor: `cut -d DELIM -f LIST` emits the
//!   selected fields joined with the delimiter, `cut -c LIST` (or `-b`)
//!   the selected byte positions concatenated — lists of 1-based
//!   positions and ranges (`1`, `3-5`, `2-`, `-3`, `-`) parsed once at
//!   init; lines buffer across reads and each complete line is written
//!   with blocking writes.
//! - **`uniq`** — collapses adjacent duplicate lines into runs: default
//!   prints each run's representative once, `-c` prefixes the `{:>7}`
//!   count, `-d` prints only runs longer than one line, `-u` only runs
//!   of exactly one; only ADJACENT lines dedup (`a b a` keeps both `a`
//!   lines), lines may span reads, and run output writes with blocking
//!   writes.
//! - **`echo`** — writes its arguments (space-joined, newline-terminated)
//!   to fd 1.
//! - **`sh`** — the minimal interactive shell: prompts on fd 1, reads
//!   commands from fd 0 with a blocking read (parking on an empty
//!   console), forks one child per pipeline stage, waits, and tracks the
//!   last exit status as `$?` (expandable in the next command). `<` /
//!   `>` redirect stdin/stdout per stage (the redirect overrides the
//!   pipeline connection, like POSIX), single / double quotes group
//!   whitespace into one argument (`'…'` fully literal, `"…"` still
//!   expanding `$?`), backslash escapes the next character outside
//!   quotes (so `\ `, `\$`, `\|`, … are literal), bare command names
//!   resolve through the exported `PATH` (default `/bin`), and the
//!   builtins `export` (set / list), `setenv NAME value`, `unset NAME...`,
//!   `unsetenv NAME` and `help` (list builtins and registered applets) run
//!   in the shell itself, mutating the persistent env region when needed.
//!   Leading `NAME=value` words are scoped assignments: they
//!   persist only for a builtin (POSIX special-builtin rule) or a bare
//!   assignment line, and `PATH=x cmd` scopes the search path to that
//!   command only.
//! - **`true`** / **`false`** — exit 0 / 1.
//!
//! The script runner's data layout is the applet's contract with its fork
//! children: `data[0]` = phase, `data[1..5]` = u32 LE line cursor, then
//! the immutable script text; phase 2 appends the u32 LE child id at the
//! end (it dies with the completed wait). A fork
//! child's snapshot carries `[1, cursor, script, FORK_MARKER]`; the child
//! parses the line at the cursor, sets up stdio, and execs — one command
//! per child, exactly like the `cat | grep` pipeline test's phase machine.
//! `sh`'s pipeline children use the same pattern with their own layout
//! (see `sh_child`).

use alloc::string::{String, ToString};
use alloc::vec::Vec;

use aerosls_procmgr::{is_child, signal_exit_code, BlockReason, Ctx, ProcManager, ReadBlock, TaskState, SIGCONT, SIGINT, SIGTSTP, Step, WaitOutcome, WriteBlock};
use aerosls_proto::kabi::Kernel;
use aerosls_proto::catalops::{CatalogOps, CatRefusal};
use aerosls_proto::{CAT_ERR_UNKNOWN, CAT_LIST_PAGE_MAX, CAT_MAX_KEY, CAT_MAX_NAME, CAT_OBJ_TYPE_PROGRAM, CAT_QUERY_ROWS_MAX, CAT_SQL_MAX};
use aerosls_vfs::{BufferAlloc, Errno, FileType, O_CREAT, O_EXCL, O_RDONLY, O_TRUNC, O_WRONLY, Vfs};

/// The boot script every POSIX sidecar init runs.
pub const INIT_RC: &str = "/etc/init.rc";

/// `init`: the boot script runner (see module docs for the data layout).
pub fn init<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        ctx.data.push(0); // phase
    }
    if is_child(&ctx.data) {
        return init_child(ctx);
    }
    match ctx.data[0] {
        // Load the script: [0, cursor=0, script...].
        0 => {
            ctx.data.extend_from_slice(&0u32.to_le_bytes());
            match ctx.vfs().open(task, INIT_RC, O_RDONLY, 0) {
                Ok(fd) => {
                    let mut buf = [0u8; 64];
                    loop {
                        match ctx.vfs().read(task, fd, &mut buf) {
                            Ok(0) => break,
                            Ok(n) => ctx.data.extend_from_slice(&buf[..n]),
                            Err(_) => return Step::Exit(2),
                        }
                    }
                    ctx.vfs().close(task, fd).ok();
                }
                // POSIX-Environments E6: a missing boot script used to mean
                // "a quiet system" — but a tenant environment's rootfs is
                // blank (E3 formats it on first mount and seeds nothing), and
                // a system with no task has no reader for the console it was
                // given. That is precisely the unreachable environment G7
                // rejects, so a missing script now starts the interactive
                // shell instead: the same program the console-only mode in
                // boot.rs spawns directly. One synthetic script line reaches
                // the SAME fork/exec path every other command takes, so the
                // shell inherits console stdio on fds 0,1,2 and talks over the
                // environment's own console channel exactly as init.rc's
                // commands do — nothing downstream is a special case.
                Err(Errno::ENoent) => ctx.data.extend_from_slice(b"sh\n"),
                Err(_) => return Step::Exit(2),
            }
            ctx.data[0] = 1;
            Step::Yield
        }
        // Run the next command: point the cursor at it (the fork child's
        // snapshot inherits that cursor), fork, then wait. The parent's
        // own cursor advances past the line and the child id is appended
        // after the script — so a wake resumes the loop exactly where the
        // completed command left it.
        1 => {
            let (ls, le) = match next_command(&ctx.data) {
                Some(x) => x,
                None => return Step::Exit(0), // script consumed
            };
            ctx.data[1..5].copy_from_slice(&ls.to_le_bytes());
            let child = match ctx.fork() {
                Ok(c) => c,
                Err(_) => return Step::Exit(2),
            };
            ctx.data[1..5].copy_from_slice(&(le + 1).to_le_bytes());
            ctx.data[0] = 2;
            ctx.data.extend_from_slice(&child.to_le_bytes()); // u32 LE
            match ctx.wait(child) {
                WaitOutcome::Blocked | WaitOutcome::Stopped(_) => Step::Blocked(BlockReason::WaitingChild(child)),
                WaitOutcome::Reaped(code) => {
                    ctx.data.truncate(ctx.data.len() - 4);
                    ctx.data[0] = 1;
                    if code != 0 {
                        return Step::Exit(code);
                    }
                    Step::Yield
                }
                WaitOutcome::NoSuchChild => Step::Exit(2),
            }
        }
        // A child finished (we woke); reap it and resume the loop. The
        // child id sits in the last 4 bytes (u32 LE).
        2 => {
            let n = ctx.data.len();
            let child = u32::from_le_bytes(ctx.data[n - 4..n].try_into().unwrap());
            match ctx.wait(child) {
                WaitOutcome::Reaped(code) => {
                    ctx.data.truncate(n - 4);
                    ctx.data[0] = 1;
                    if code != 0 {
                        return Step::Exit(code);
                    }
                    Step::Yield
                }
                WaitOutcome::Blocked | WaitOutcome::Stopped(_) => Step::Blocked(BlockReason::WaitingChild(child)),
                WaitOutcome::NoSuchChild => Step::Exit(2),
            }
        }
        _ => Step::Exit(2),
    }
}

/// The fork child of a script line: its snapshot is `[1, cursor, script,
/// FORK_MARKER]`. Parse the command at the cursor through the shared word
/// parser (`parse_line` — quotes, backslash escapes, `<`/`>` redirects),
/// apply the stage's redirects at fd 0 / fd 1, and exec it with the
/// parsed argv (argv[0] stays a full path, as rc scripts specify). A line
/// that parses to more than one stage (a `|`) or to nothing fails 127 —
/// init runs one command per line. On any failure the child exits 127 —
/// the parent reaps the status and stops the script on a nonzero exit
/// (fail-fast: a failed `netcheck` aborts the boot).
fn init_child<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let cursor = u32::from_le_bytes([ctx.data[1], ctx.data[2], ctx.data[3], ctx.data[4]]) as usize;
    // The fork marker is the last byte; everything after the cursor slot is
    // the (inherited) script text.
    let script = &ctx.data[5..ctx.data.len() - 1];
    let end = match script[cursor..].iter().position(|&b| b == b'\n') {
        Some(i) => cursor + i,
        None => script.len(),
    };
    let line = match core::str::from_utf8(&script[cursor..end]) {
        Ok(s) => s,
        Err(_) => return Step::Exit(127),
    };
    // `$?` is always 0 (init tracks no status) and `$VAR` expands to
    // nothing (init has no environment).
    let stages = parse_line(line, 0, &[]);
    if stages.len() != 1 {
        return Step::Exit(127);
    }
    let stage = &stages[0];
    if stage.argv.is_empty() {
        return Step::Exit(127);
    }
    if !apply_redirects(ctx, stage) {
        return Step::Exit(127);
    }
    let argv: Vec<&str> = stage.argv.iter().map(|a| a.as_str()).collect();
    match ctx.exec(stage.argv[0].as_str(), &argv) {
        Ok(()) => Step::Yield,
        Err(_) => Step::Exit(127),
    }
}

/// The next real command in the script, scanning from the cursor: skips
/// blank and `#`-comment lines (and non-UTF8 garbage), returns the line's
/// byte range within the script (`data[5..]`), or None at end of script.
fn next_command(data: &[u8]) -> Option<(u32, u32)> {
    let script = &data[5..];
    let mut pos = u32::from_le_bytes([data[1], data[2], data[3], data[4]]) as usize;
    loop {
        if pos >= script.len() {
            return None;
        }
        let start = pos;
        let end = match script[start..].iter().position(|&b| b == b'\n') {
            Some(i) => start + i,
            None => script.len(),
        };
        let t = match core::str::from_utf8(&script[start..end]) {
            Ok(s) => s.trim(),
            Err(_) => "", // treat garbage like a comment
        };
        if !t.is_empty() && !t.starts_with('#') {
            return Some((start as u32, end as u32));
        }
        pos = if end < script.len() { end + 1 } else { end };
    }
}

/// `cat`: copies argv[1] (or stdin) to fd 1. Reads block — a console stdin
/// parks the task until input arrives instead of spinning — and writes
/// park too: a full pipe blocks the task (`BlockReason::Writable`) instead
/// of failing, so a long stream survives a slow reader. When the last
/// reader leaves (e.g. `head` exiting early), the retry observes `EPIPE`
/// and cat exits 2. Data layout: `[fd, phase, pending...]` — `pending` is
/// a chunk read from the source but not yet fully written; it survives
/// the parks, so no bytes are lost.
pub fn cat<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        // Copy the path out: argv is borrowed from the manager, and open
        // needs it mutably.
        let arg = ctx.argv().get(1).map(|s| s.clone());
        let src = match arg {
            Some(p) => match ctx.vfs().open(task, &p, O_RDONLY, 0) {
                Ok(fd) => fd,
                Err(e) => {
                    report_err(ctx, "cat", &p, e);
                    return Step::Exit(2);
                }
            },
            None => 0, // stdin
        };
        ctx.data.push(src as u8);
        ctx.data.push(0); // phase: read a chunk
    }
    loop {
        let src = ctx.data[0] as u32;
        if ctx.data[1] == 0 {
            // Read a chunk into the pending buffer (phase 0).
            let mut buf = [0u8; 16];
            match ctx.read_blocking(src, &mut buf) {
                ReadBlock::Data(0) => {
                    if src != 0 {
                        ctx.vfs().close(task, src).ok();
                    }
                    return Step::Exit(0);
                }
                ReadBlock::Data(n) => {
                    ctx.data.extend_from_slice(&buf[..n]);
                    ctx.data[1] = 1; // phase: write the pending chunk
                }
                ReadBlock::WouldBlock => return Step::Blocked(BlockReason::Readable(src)),
                ReadBlock::Err(_) => return Step::Exit(2),
            }
        } else {
            // Write the pending chunk (phase 1), parking on a full pipe.
            // The copy keeps ctx.data unborrowed across the write.
            let pending = ctx.data[2..].to_vec();
            match ctx.write_blocking(1, &pending) {
                WriteBlock::Data(k) => {
                    if k == pending.len() {
                        ctx.data.truncate(2); // all written: back to reading
                        ctx.data[1] = 0;
                    } else {
                        ctx.data.drain(2..2 + k); // retry the remainder
                    }
                }
                WriteBlock::WouldBlock => return Step::Blocked(BlockReason::Writable(1)),
                WriteBlock::Err(_) => return Step::Exit(2),
            }
        }
    }
}

/// The glob-style core matcher: `*` matches any run of characters (incl.
/// none), `.` matches any single character, `\x` a literal `x` (a
/// trailing `\` is a literal backslash); everything else is literal.
/// `p` must match a *prefix* of `t` (any trailing text is ignored) —
/// `is_match` scans the line for the offset where a prefix match holds.
fn glob_match(p: &[u8], t: &[u8]) -> bool {
    if p.is_empty() {
        return true;
    }
    match p[0] {
        b'*' => {
            for i in 0..=t.len() {
                if glob_match(&p[1..], &t[i..]) {
                    return true;
                }
            }
            false
        }
        b'.' => !t.is_empty() && glob_match(&p[1..], &t[1..]),
        b'\\' => {
            if p.len() >= 2 {
                !t.is_empty() && t[0] == p[1] && glob_match(&p[2..], &t[1..])
            } else {
                !t.is_empty() && t[0] == b'\\' && glob_match(&p[1..], &t[1..])
            }
        }
        c => !t.is_empty() && t[0] == c && glob_match(&p[1..], &t[1..]),
    }
}

/// Does `line` contain a match for `pat`? Substring semantics (the match
/// may start anywhere in the line, like grep); `*` = any run, `.` = any
/// one char, `\x` = literal `x`. An empty pattern matches everything.
fn is_match(pat: &str, line: &[u8]) -> bool {
    if pat.is_empty() {
        return true;
    }
    let p = pat.as_bytes();
    for start in 0..=line.len() {
        if glob_match(p, &line[start..]) {
            return true;
        }
    }
    false
}

/// `grep`: prints the lines of its input — stdin, or the named files in
/// order — that match a pattern (a small glob: `*` any run, `.` any one
/// char, `\x` literal `x`, everything else literal; case-sensitive;
/// substring match anywhere in the line). Exit status: 0 if any line
/// matched, 1 if none did, 2 on error (usage, unreadable file, write
/// failure). Reads via `read_blocking`, so an empty pipe/console stdin
/// parks instead of spinning. Data layout: `[phase, file_idx, fd,
/// matched, partial-line...]` — the trailing partial line survives the
/// parks; a file's final unterminated line is flushed at EOF without a
/// newline.
pub fn grep<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        ctx.data.extend_from_slice(&[0, 0, 0, 0]); // phase, file_idx, fd, matched
    }
    // Copy the pattern out (argv borrows the manager).
    let pattern = match ctx.argv().get(1) {
        Some(p) => p.clone(),
        None => return Step::Exit(2),
    };
    loop {
        match ctx.data[0] {
            // Choose the next source: stdin when no files were given,
            // otherwise the file at file_idx.
            0 => {
                let src = if ctx.data[1] == 0 && ctx.argv().len() <= 2 {
                    0
                } else {
                    let path = match ctx.argv().get(2 + ctx.data[1] as usize) {
                        Some(p) => p.clone(),
                        None => return Step::Exit(if ctx.data[3] == 1 { 0 } else { 1 }),
                    };
                    match ctx.vfs().open(task, &path, O_RDONLY, 0) {
                        Ok(fd) => fd,
                        Err(e) => {
                            report_err(ctx, "grep", &path, e);
                            return Step::Exit(2);
                        }
                    }
                };
                ctx.data[0] = 1;
                ctx.data[2] = src as u8;
            }
            1 => {
                let fd = ctx.data[2] as u32;
                let mut buf = [0u8; 16];
                match ctx.read_blocking(fd, &mut buf) {
                    ReadBlock::Data(0) => {
                        // EOF: flush the trailing partial line (no
                        // newline), then move to the next source.
                        let tail = ctx.data[4..].to_vec();
                        if ctx.data.len() > 4 && is_match(&pattern, &tail) {
                            if ctx.vfs().write(task, 1, &tail).is_err() {
                                return Step::Exit(2);
                            }
                            ctx.data[3] = 1;
                        }
                        if fd != 0 {
                            ctx.vfs().close(task, fd).ok();
                        }
                        ctx.data.truncate(4);
                        ctx.data[0] = 0; // next source
                        ctx.data[1] += 1;
                        ctx.data[2] = 0;
                    }
                    ReadBlock::Data(n) => {
                        ctx.data.extend_from_slice(&buf[..n]);
                        // Extract the complete lines (newline included)
                        // into owned buffers first — the writes below need
                        // no borrow of ctx.data. Each line runs from just
                        // after the previous newline to this one (a chunk
                        // can hold several); the trailing partial line
                        // stays in the data for the next read.
                        let mut lines: Vec<Vec<u8>> = Vec::new();
                        let mut consumed = 0;
                        let mut line_start = 0;
                        for (i, &b) in ctx.data[4..].iter().enumerate() {
                            if b == b'\n' {
                                lines.push(ctx.data[4 + line_start..=4 + i].to_vec());
                                consumed = i + 1;
                                line_start = i + 1;
                            }
                        }
                        if consumed > 0 {
                            ctx.data.drain(4..4 + consumed);
                        }
                        for line in &lines {
                            if is_match(&pattern, &line[..line.len() - 1]) {
                                if ctx.vfs().write(task, 1, line).is_err() {
                                    return Step::Exit(2);
                                }
                                ctx.data[3] = 1;
                            }
                        }
                    }
                    ReadBlock::WouldBlock => {
                        return Step::Blocked(BlockReason::Readable(fd));
                    }
                    ReadBlock::Err(_) => return Step::Exit(2),
                }
            }
            _ => return Step::Exit(2),
        }
    }
}

/// Accumulate `lines` / `words` for one chunk of bytes. `prev_ws` is the
/// whitespace state carried across chunks — input start counts as
/// whitespace, so the first word is counted when its first character
/// arrives (a word is a maximal run of non-whitespace; space, tab and
/// newline are the separators).
fn count_chunk(chunk: &[u8], lines: &mut u32, words: &mut u32, prev_ws: &mut bool) {
    for &b in chunk {
        if b == b'\n' {
            *lines += 1;
            *prev_ws = true;
        } else if b == b' ' || b == b'\t' {
            *prev_ws = true;
        } else if *prev_ws {
            *words += 1;
            *prev_ws = false;
        }
    }
}

/// Read a u32 (LE) at `off` in the applet data.
fn read_u32(data: &[u8], off: usize) -> u32 {
    u32::from_le_bytes([data[off], data[off + 1], data[off + 2], data[off + 3]])
}

/// Read a u64 (LE) at `off` in the applet data.
fn read_u64(data: &[u8], off: usize) -> u64 {
    let mut b = [0u8; 8];
    b.copy_from_slice(&data[off..off + 8]);
    u64::from_le_bytes(b)
}

/// Parse `seq`'s arguments: `[LAST]`, `[FIRST LAST]`, or `[FIRST STEP
/// LAST]` — non-negative integers; the one-arg form starts at 1 and the
/// two-arg form steps by 1. A missing/wrong arity, an unparsable value,
/// or a zero STEP (which would never terminate) → `None` (usage error,
/// exit 2).
fn parse_seq_args(argv: &[String]) -> Option<(u64, u64, u64)> {
    let (first, last, step) = match argv.len() {
        2 => (1u64, argv[1].parse::<u64>().ok()?, 1u64),
        3 => (argv[1].parse::<u64>().ok()?, argv[2].parse::<u64>().ok()?, 1u64),
        // `FIRST STEP LAST`: the middle argument is the step.
        4 => (
            argv[1].parse::<u64>().ok()?,
            argv[3].parse::<u64>().ok()?,
            argv[2].parse::<u64>().ok()?,
        ),
        _ => return None,
    };
    if step == 0 {
        return None;
    }
    Some((first, last, step))
}

/// Parse `head`/`tail`'s line count: no `-n` → `(10, 1)` (default, first
/// file arg at argv[1]); `-n N` → `(N, 3)`; `-nN` → `(N, 2)`. An unknown
/// option or an unparsable `N` → `None` (usage error, exit 2).
fn parse_n(argv: &[String]) -> Option<(u32, usize)> {
    if argv.len() <= 1 {
        return Some((10, 1));
    }
    let a = &argv[1];
    if let Some(rest) = a.strip_prefix("-n") {
        if rest.is_empty() {
            let n = argv.get(2)?.parse().ok()?;
            Some((n, 3))
        } else {
            let n = rest.parse().ok()?;
            Some((n, 2))
        }
    } else if a.starts_with('-') && a.len() > 1 {
        None // an unknown option is a usage error
    } else {
        Some((10, 1)) // the first arg is a file name
    }
}

/// Count the complete (newline-terminated) lines in `buf`.
fn count_lines(buf: &[u8]) -> u32 {
    buf.iter().filter(|&&b| b == b'\n').count() as u32
}

/// Drop the first `k` complete lines (each newline-terminated) from the
/// front of `buf`. If `buf` holds fewer complete lines than `k` — e.g. `k`
/// lines plus a trailing unterminated one — everything is dropped. Used by
/// `tail` to trim its window at EOF, where an unterminated final line
/// counts as a line.
fn drop_lines(buf: &[u8], k: u32) -> &[u8] {
    let mut skip = 0usize;
    let mut dropped = 0u32;
    while dropped < k {
        match buf[skip..].iter().position(|&b| b == b'\n') {
            Some(i) => {
                skip += i + 1;
                dropped += 1;
            }
            None => return &[], // fewer complete lines than k: drop all
        }
    }
    &buf[skip..]
}

/// Split `raw` into lines, each kept with its trailing newline; a final
/// unterminated fragment (input not ending in `\n`) is a line without
/// one. An empty input yields no lines.
fn split_lines(raw: &[u8]) -> Vec<Vec<u8>> {
    let mut lines = Vec::new();
    let mut cur = Vec::new();
    for &b in raw {
        cur.push(b);
        if b == b'\n' {
            lines.push(core::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        lines.push(cur); // unterminated final line
    }
    lines
}

/// The sort key of a line: its bytes minus a single trailing newline (the
/// newline is a line terminator, not part of the key).
fn line_key(line: &[u8]) -> &[u8] {
    if line.ends_with(b"\n") {
        &line[..line.len() - 1]
    } else {
        line
    }
}

/// Parse one character of a `tr` SET: a literal byte, or a backslash
/// escape (`\n` `\t` `\r` `\\`; an unknown escape is the literal
/// character — `\x` is `x`). Returns the byte and the index after it;
/// a trailing backslash is malformed (`None`).
fn parse_set_char(b: &[u8], i: usize) -> Option<(u8, usize)> {
    match *b.get(i)? {
        b'\\' => {
            let e = *b.get(i + 1)?;
            let c = match e {
                b'n' => b'\n',
                b't' => b'\t',
                b'r' => b'\r',
                b'\\' => b'\\',
                other => other,
            };
            Some((c, i + 2))
        }
        c => Some((c, i + 1)),
    }
}

/// Expand a `tr` SET string into its byte sequence: literal characters,
/// ranges `c1-c2` (ascending; a descending range like `z-a` is an
/// error), and backslash escapes. A `-` at the start or end of the set
/// is a literal minus, and a range never extends past an escape — so
/// `a-\\n` is `a`, `-`, newline. A trailing backslash is malformed
/// (`None`).
fn expand_set(set: &str) -> Option<Vec<u8>> {
    let b = set.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i < b.len() {
        let (c1, next) = parse_set_char(b, i)?;
        // A range only when a `-` follows and the char after it is a
        // literal (not an escape and not the end of the set).
        if next < b.len() && b[next] == b'-' && next + 1 < b.len() && b[next + 1] != b'\\' {
            let (c2, after) = parse_set_char(b, next + 1)?;
            if c1 > c2 {
                return None;
            }
            out.extend(c1..=c2);
            i = after;
        } else {
            out.push(c1);
            i = next;
        }
    }
    Some(out)
}

/// Build `tr`'s map table: byte → its translation. Bytes in `s1` map to
/// the corresponding `s2` byte, with `s2`'s last byte repeated for a
/// longer `s1` (GNU semantics); everything else is the identity. `s2`
/// must be non-empty (the caller rejects an empty second set).
fn build_map(s1: &[u8], s2: &[u8]) -> [u8; 256] {
    let mut t = [0u8; 256];
    for (i, slot) in t.iter_mut().enumerate() {
        *slot = i as u8;
    }
    for (i, &b) in s1.iter().enumerate() {
        t[b as usize] = s2[i.min(s2.len() - 1)];
    }
    t
}

/// Build `tr -d`'s membership table: 1 for the bytes in `s1`, else 0.
fn build_delete(s1: &[u8]) -> [u8; 256] {
    let mut t = [0u8; 256];
    for &b in s1 {
        t[b as usize] = 1;
    }
    t
}

/// Apply the table to a chunk: map mode (`delete` false) translates
/// every byte through the table; delete mode drops the bytes the table
/// marks.
fn tr_chunk(chunk: &[u8], table: &[u8], delete: bool) -> Vec<u8> {
    if delete {
        chunk
            .iter()
            .filter(|&&b| table[b as usize] == 0)
            .copied()
            .collect()
    } else {
        chunk.iter().map(|&b| table[b as usize]).collect()
    }
}

/// Parse `cut`'s `-f`/`-c` list: comma-separated positions and ranges,
/// each `N` (a single position), `N-M`, `N-` (open-ended to the end),
/// `-M` (from the start), or `-` (everything). Positions are 1-based;
/// an open end is stored as `end == 0`. Errors (`None`): an empty
/// list, a zero position, a descending range, or an unparsable member.
fn parse_cut_ranges(list: &str) -> Option<Vec<(u32, u32)>> {
    if list.is_empty() {
        return None;
    }
    let mut ranges = Vec::new();
    for spec in list.split(',') {
        if spec.is_empty() {
            return None;
        }
        if spec == "-" {
            ranges.push((1, 0));
            continue;
        }
        if let Some((a, b)) = spec.split_once('-') {
            let start = if a.is_empty() { 1 } else { a.parse().ok()? };
            let end = if b.is_empty() { 0 } else { b.parse().ok()? };
            if start == 0 || (end != 0 && end < start) {
                return None;
            }
            ranges.push((start, end));
        } else {
            let n: u32 = spec.parse().ok()?;
            if n == 0 {
                return None;
            }
            ranges.push((n, n));
        }
    }
    Some(ranges)
}

/// Apply `cut`'s selection to one line (without its newline) and return
/// the output line, newline included. Field mode (`mode` 0) splits the
/// line on `delim` and emits the selected fields joined with `delim`;
/// char mode (`mode` 1) emits the selected byte positions concatenated.
/// An open range (`end == 0`) extends to the last field / last byte.
/// Out-of-range selections contribute nothing — so a fully out-of-range
/// selection yields a bare newline, and a missing field never joins.
fn cut_line(line: &[u8], mode: u8, delim: u8, ranges: &[(u32, u32)]) -> Vec<u8> {
    let mut out = Vec::new();
    if mode == 0 {
        // Split into fields; an empty line is one empty field.
        let fields: Vec<&[u8]> = line.split(|&b| b == delim).collect();
        let mut first = true;
        for &(start, end) in ranges {
            let last = if end == 0 { fields.len() as u32 } else { end };
            for pos in start..=last {
                if let Some(f) = fields.get(pos as usize - 1) {
                    if !first {
                        out.push(delim);
                    }
                    out.extend_from_slice(f);
                    first = false;
                }
            }
        }
    } else {
        for &(start, end) in ranges {
            let last = if end == 0 { line.len() as u32 } else { end };
            for pos in start..=last {
                if let Some(&b) = line.get(pos as usize - 1) {
                    out.push(b);
                }
            }
        }
    }
    out.push(b'\n');
    out
}

/// `wc`: counts lines, words and bytes of its input — stdin, or the
/// named files in order. Output is `{:>7}`-aligned, one line per source
/// with the filename for files (v1: no total line). Exits 0 on success,
/// 2 on error. Reads via `read_blocking`, so an empty pipe stdin parks
/// instead of spinning — and the count terminates only on EOF, which
/// pipe fd closure delivers once every writer (the shell's own copies
/// and the writing child) is gone: `echo hi | wc` proves it. Data
/// layout: `[lines u32, words u32, bytes u32, prev_ws, phase, file_idx,
/// fd]`.
pub fn wc<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        // lines, words, bytes (u32 LE), prev_ws, phase, file_idx, fd
        ctx.data.extend_from_slice(&[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0]);
    }
    loop {
        match ctx.data[13] {
            // Choose the next source: stdin when no files were given,
            // otherwise the file at file_idx.
            0 => {
                let src = if ctx.data[14] == 0 && ctx.argv().len() <= 1 {
                    0
                } else {
                    let path = match ctx.argv().get(1 + ctx.data[14] as usize) {
                        Some(p) => p.clone(),
                        None => return Step::Exit(0),
                    };
                    match ctx.vfs().open(task, &path, O_RDONLY, 0) {
                        Ok(fd) => fd,
                        Err(e) => {
                            report_err(ctx, "wc", &path, e);
                            return Step::Exit(2);
                        }
                    }
                };
                ctx.data[13] = 1;
                ctx.data[15] = src as u8;
            }
            1 => {
                let fd = ctx.data[15] as u32;
                let mut buf = [0u8; 16];
                match ctx.read_blocking(fd, &mut buf) {
                    ReadBlock::Data(0) => {
                        // EOF (all writers gone): print this source's
                        // counts, then move to the next source.
                        let mut text = alloc::format!(
                            "{:>7} {:>7} {:>7}",
                            read_u32(&ctx.data, 0),
                            read_u32(&ctx.data, 4),
                            read_u32(&ctx.data, 8)
                        );
                        if ctx.data[14] > 0 || ctx.argv().len() > 1 {
                            if let Some(p) = ctx.argv().get(1 + ctx.data[14] as usize) {
                                text.push(' ');
                                text.push_str(p);
                            }
                        }
                        text.push('\n');
                        if ctx.vfs().write(task, 1, text.as_bytes()).is_err() {
                            return Step::Exit(2);
                        }
                        if fd != 0 {
                            ctx.vfs().close(task, fd).ok();
                        }
                        // Reset the counters for the next source.
                        ctx.data[0..12].fill(0);
                        ctx.data[12] = 1; // prev_ws
                        ctx.data[13] = 0; // phase: next source
                        ctx.data[14] += 1;
                        ctx.data[15] = 0;
                    }
                    ReadBlock::Data(n) => {
                        let mut lines = read_u32(&ctx.data, 0);
                        let mut words = read_u32(&ctx.data, 4);
                        let bytes = read_u32(&ctx.data, 8) + n as u32;
                        let mut prev_ws = ctx.data[12] == 1;
                        count_chunk(&buf[..n], &mut lines, &mut words, &mut prev_ws);
                        ctx.data[0..4].copy_from_slice(&lines.to_le_bytes());
                        ctx.data[4..8].copy_from_slice(&words.to_le_bytes());
                        ctx.data[8..12].copy_from_slice(&bytes.to_le_bytes());
                        ctx.data[12] = prev_ws as u8;
                    }
                    ReadBlock::WouldBlock => {
                        return Step::Blocked(BlockReason::Readable(fd));
                    }
                    ReadBlock::Err(_) => return Step::Exit(2),
                }
            }
            _ => return Step::Exit(2),
        }
    }
}

/// `head [-n N] [file...]`: prints the first N lines (default 10) of each
/// source (stdin, or the named files in order), then exits immediately —
/// WITHOUT draining the rest of the input. That is the partial-pipe
/// semantics: the reader leaves the pipe while the writer is still
/// producing, so once head's fd table is dropped (the shell already
/// closed its own pipe copies) the writer's next write observes `EPIPE`;
/// the shell reaps both and `$?` is head's status (0). `-n 0` prints
/// nothing and exits at once. Data layout: `[phase, file_idx, fd,
/// remaining u32 LE, files, partial...]` — the trailing partial line
/// survives the parks and is flushed at EOF without a newline.
pub fn head<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        let (remaining, files) = match parse_n(ctx.argv()) {
            Some(x) => x,
            None => return Step::Exit(2),
        };
        ctx.data.extend_from_slice(&[0, 0, 0]); // phase, file_idx, fd
        ctx.data.extend_from_slice(&remaining.to_le_bytes());
        ctx.data.push(files as u8);
    }
    loop {
        if read_u32(&ctx.data, 3) == 0 {
            return Step::Exit(0); // `-n 0` (or exhausted): never read
        }
        match ctx.data[0] {
            // Choose the next source: stdin when no files were given,
            // otherwise the file at file_idx.
            0 => {
                let files = ctx.data[7] as usize;
                let src = if ctx.data[1] == 0 && ctx.argv().len() <= files {
                    0
                } else {
                    let path = match ctx.argv().get(files + ctx.data[1] as usize) {
                        Some(p) => p.clone(),
                        None => return Step::Exit(0),
                    };
                    match ctx.vfs().open(task, &path, O_RDONLY, 0) {
                        Ok(fd) => fd,
                        Err(e) => {
                            report_err(ctx, "head", &path, e);
                            return Step::Exit(2);
                        }
                    }
                };
                ctx.data[0] = 1;
                ctx.data[2] = src as u8;
            }
            1 => {
                let fd = ctx.data[2] as u32;
                let mut buf = [0u8; 16];
                match ctx.read_blocking(fd, &mut buf) {
                    ReadBlock::Data(0) => {
                        // EOF: flush the trailing partial line (no
                        // newline, like head), then the next source.
                        if ctx.data.len() > 8 {
                            let tail = ctx.data[8..].to_vec();
                            if ctx.vfs().write(task, 1, &tail).is_err() {
                                return Step::Exit(2);
                            }
                        }
                        if fd != 0 {
                            ctx.vfs().close(task, fd).ok();
                        }
                        ctx.data.truncate(8);
                        ctx.data[0] = 0; // next source
                        ctx.data[1] += 1;
                        ctx.data[2] = 0;
                    }
                    ReadBlock::Data(n) => {
                        ctx.data.extend_from_slice(&buf[..n]);
                        // Extract the complete lines (newline included)
                        // into owned buffers — the writes below need no
                        // borrow of ctx.data. Each line runs from just
                        // after the previous newline to this one (a
                        // chunk can hold several); the trailing partial
                        // stays in the data.
                        let mut lines: Vec<Vec<u8>> = Vec::new();
                        let mut consumed = 0;
                        let mut line_start = 0;
                        for (i, &b) in ctx.data[8..].iter().enumerate() {
                            if b == b'\n' {
                                lines.push(ctx.data[8 + line_start..=8 + i].to_vec());
                                consumed = i + 1;
                                line_start = i + 1;
                            }
                        }
                        if consumed > 0 {
                            ctx.data.drain(8..8 + consumed);
                        }
                        let mut remaining = read_u32(&ctx.data, 3);
                        for line in &lines {
                            if remaining == 0 {
                                break;
                            }
                            if ctx.vfs().write(task, 1, line).is_err() {
                                return Step::Exit(2);
                            }
                            remaining -= 1;
                        }
                        ctx.data[3..7].copy_from_slice(&remaining.to_le_bytes());
                        if remaining == 0 {
                            // The N lines are out: leave now, without
                            // draining the input (partial-pipe semantics
                            // — the writer's next write fails EPIPE).
                            return Step::Exit(0);
                        }
                    }
                    ReadBlock::WouldBlock => {
                        return Step::Blocked(BlockReason::Readable(fd));
                    }
                    ReadBlock::Err(_) => return Step::Exit(2),
                }
            }
            _ => return Step::Exit(2),
        }
    }
}

/// `tail [-n N] [file...]`: prints the last N lines (default 10) of each
/// source (stdin, or the named files in order). Tail is head's opposite —
/// it must see EOF to know which lines are last, so it reads the whole
/// stream (parking on empty pipes like `wc`) and keeps only a sliding
/// window of the last N complete lines, dropping the oldest as new ones
/// arrive; an unterminated final line counts as a line at EOF. Data
/// layout: `[phase, file_idx, fd, n u32 LE, seen u32 LE, files, lines...]`
/// — `lines` is the raw buffered text; complete lines (newline-terminated)
/// count into `seen`, and the window keeps `seen <= n`.
pub fn tail<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        let (n, files) = match parse_n(ctx.argv()) {
            Some(x) => x,
            None => return Step::Exit(2),
        };
        ctx.data.extend_from_slice(&[0, 0, 0]); // phase, file_idx, fd
        ctx.data.extend_from_slice(&n.to_le_bytes());
        ctx.data.extend_from_slice(&0u32.to_le_bytes()); // seen
        ctx.data.push(files as u8);
    }
    loop {
        match ctx.data[0] {
            // Choose the next source: stdin when no files were given,
            // otherwise the file at file_idx.
            0 => {
                let files = ctx.data[11] as usize;
                let src = if ctx.data[1] == 0 && ctx.argv().len() <= files {
                    0
                } else {
                    let path = match ctx.argv().get(files + ctx.data[1] as usize) {
                        Some(p) => p.clone(),
                        None => return Step::Exit(0),
                    };
                    match ctx.vfs().open(task, &path, O_RDONLY, 0) {
                        Ok(fd) => fd,
                        Err(e) => {
                            report_err(ctx, "tail", &path, e);
                            return Step::Exit(2);
                        }
                    }
                };
                ctx.data[0] = 1;
                ctx.data[2] = src as u8;
            }
            1 => {
                let fd = ctx.data[2] as u32;
                let mut buf = [0u8; 16];
                match ctx.read_blocking(fd, &mut buf) {
                    ReadBlock::Data(0) => {
                        // EOF: an unterminated final line counts as one
                        // more; drop any overflow, then emit the window.
                        let n = read_u32(&ctx.data, 3);
                        let seen = read_u32(&ctx.data, 7);
                        let partial =
                            ctx.data.len() > 12 && ctx.data[ctx.data.len() - 1] != b'\n';
                        let total = seen + partial as u32;
                        let drop = total.saturating_sub(n);
                        let out = if drop > 0 {
                            drop_lines(&ctx.data[12..], drop).to_vec()
                        } else {
                            ctx.data[12..].to_vec()
                        };
                        if ctx.vfs().write(task, 1, &out).is_err() {
                            return Step::Exit(2);
                        }
                        if fd != 0 {
                            ctx.vfs().close(task, fd).ok();
                        }
                        ctx.data.truncate(12);
                        ctx.data[0] = 0; // next source
                        ctx.data[1] += 1;
                        ctx.data[2] = 0;
                    }
                    ReadBlock::Data(n) => {
                        ctx.data.extend_from_slice(&buf[..n]);
                        let n_total = read_u32(&ctx.data, 3);
                        // Re-count the complete lines now in the buffer and
                        // trim the window from the front.
                        let mut seen = count_lines(&ctx.data[12..]);
                        while seen > n_total {
                            let idx = ctx.data[12..]
                                .iter()
                                .position(|&b| b == b'\n')
                                .expect("seen counts newlines");
                            ctx.data.drain(12..=12 + idx);
                            seen -= 1;
                        }
                        ctx.data[7..11].copy_from_slice(&seen.to_le_bytes());
                    }
                    ReadBlock::WouldBlock => {
                        return Step::Blocked(BlockReason::Readable(fd));
                    }
                    ReadBlock::Err(_) => return Step::Exit(2),
                }
            }
            _ => return Step::Exit(2),
        }
    }
}

/// `sort [file...]`: reads its input to EOF — stdin, or the named files
/// concatenated (GNU semantics), buffering every line across reads — then
/// emits the lines in lexicographic byte order (the C-locale order: the
/// newline is a terminator, not part of the key; a final unterminated
/// line is emitted as stored). Reads park on an empty pipe like `wc`;
/// the emit phase writes with `write_blocking`, so a full output pipe
/// parks instead of failing — and if the reader leaves early (e.g. a
/// downstream `head`), the retry observes `EPIPE` and sort exits 2.
/// v1: no options (a leading `-` is treated as a file name) and the
/// whole input is buffered in the applet data (the pipeline tests feed
/// it a few KiB). Data layout: read phases `[phase, file_idx, fd,
/// files, raw...]`; the sort phase rebuilds it to `[3, off u32 LE,
/// count u32 LE, sorted...]` where `off` survives blocked writes.
pub fn sort<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        ctx.data.extend_from_slice(&[0, 0, 0, 1]); // phase, file_idx, fd, files
    }
    loop {
        match ctx.data[0] {
            // Choose the next source: stdin when no files were given,
            // otherwise the file at file_idx.
            0 => {
                let files = ctx.data[3] as usize;
                let src = if ctx.data[1] == 0 && ctx.argv().len() <= files {
                    0
                } else {
                    let path = match ctx.argv().get(files + ctx.data[1] as usize) {
                        Some(p) => p.clone(),
                        None => return Step::Exit(2),
                    };
                    match ctx.vfs().open(task, &path, O_RDONLY, 0) {
                        Ok(fd) => fd,
                        Err(e) => {
                            report_err(ctx, "sort", &path, e);
                            return Step::Exit(2);
                        }
                    }
                };
                ctx.data[0] = 1;
                ctx.data[2] = src as u8;
            }
            // Read chunks into the raw buffer until EOF.
            1 => {
                let fd = ctx.data[2] as u32;
                let mut buf = [0u8; 16];
                match ctx.read_blocking(fd, &mut buf) {
                    ReadBlock::Data(0) => {
                        if fd != 0 {
                            ctx.vfs().close(task, fd).ok();
                        }
                        ctx.data[1] += 1; // next source index
                        ctx.data[2] = 0;
                        let files = ctx.data[3] as usize;
                        if ctx.argv().len() > files
                            && ctx.argv().get(files + ctx.data[1] as usize).is_some()
                        {
                            ctx.data[0] = 0; // choose the next file
                        } else {
                            ctx.data[0] = 2; // all sources read: sort
                        }
                    }
                    ReadBlock::Data(n) => {
                        ctx.data.extend_from_slice(&buf[..n]);
                    }
                    ReadBlock::WouldBlock => {
                        return Step::Blocked(BlockReason::Readable(fd));
                    }
                    ReadBlock::Err(_) => return Step::Exit(2),
                }
            }
            // Sort: split the accumulated raw buffer into lines, sort
            // them, and rebuild the data as the sorted output with an
            // emit cursor (`off`).
            2 => {
                let raw = ctx.data[4..].to_vec();
                let mut lines = split_lines(&raw);
                lines.sort_by(|a, b| line_key(a).cmp(line_key(b)));
                ctx.data.clear();
                ctx.data.push(3); // phase: emit
                ctx.data.extend_from_slice(&0u32.to_le_bytes()); // off
                ctx.data.extend_from_slice(&(lines.len() as u32).to_le_bytes()); // count
                for line in &lines {
                    ctx.data.extend_from_slice(line);
                }
            }
            // Emit the sorted text, parking on a full output pipe.
            3 => {
                let off = read_u32(&ctx.data, 1) as usize;
                let count = read_u32(&ctx.data, 5);
                if count == 0 || off >= ctx.data.len() - 9 {
                    return Step::Exit(0);
                }
                // The copy keeps ctx.data unborrowed across the write.
                let pending = ctx.data[9 + off..].to_vec();
                match ctx.write_blocking(1, &pending) {
                    WriteBlock::Data(k) => {
                        ctx.data[1..5]
                            .copy_from_slice(&((off + k) as u32).to_le_bytes());
                    }
                    WriteBlock::WouldBlock => return Step::Blocked(BlockReason::Writable(1)),
                    WriteBlock::Err(_) => return Step::Exit(2),
                }
            }
            _ => return Step::Exit(2),
        }
    }
}

/// `seq [FIRST [STEP]] LAST`: prints the integers FIRST, FIRST+STEP, ...,
/// up to LAST, one per line (the one-arg form starts at 1, the two-arg
/// form steps by 1). It is a pure producer — it never reads — so a
/// pipeline gets a fast writer that fills the 4 KiB pipe and parks on
/// `Writable`, waking to `EPIPE` if the reader leaves early
/// (`seq 10000 | head -n 3`). `FIRST > LAST` prints nothing and exits 0;
/// an unparsable value or a zero STEP (which would never terminate) exits
/// 2. v1: non-negative integers only. Output is emitted in whole-line
/// BATCHES of up to `SEQ_BATCH` bytes: one `write(2)` per line is a
/// syscall storm on a synchronous store, where every write is a block
/// read-modify-write, an inode write and a flush — and a P1b durable
/// store adds a page of write-through to each. Data layout: `[i u64 LE,
/// last u64 LE, step u64 LE, done, buffered_len u16 LE, buffered whole
/// lines...]` — a batch left by a short pipe write survives the parks,
/// and `done` stops the loop if advancing past `u64::MAX`.
const SEQ_BATCH: usize = 4096;

/// The applet state before the buffered lines: i, last, step (8 bytes
/// each), the done flag, and the buffered byte count (u16 LE) — 27 bytes.
const SEQ_HDR: usize = 27;

/// Fill `out` with whole `seq` lines from `i` while they fit in one
/// `SEQ_BATCH`. Returns the next `i` and whether the range ended (an
/// advance past `u64::MAX` also ends it, instead of wrapping).
fn seq_fill_batch(out: &mut Vec<u8>, mut i: u64, last: u64, step: u64) -> (u64, bool) {
    let mut done = false;
    while i <= last {
        let text = alloc::format!("{}\n", i);
        if out.len() + text.len() > SEQ_BATCH {
            break;
        }
        out.extend_from_slice(text.as_bytes());
        i = match i.checked_add(step) {
            Some(next) => next,
            None => {
                done = true;
                break;
            }
        };
    }
    (i, done)
}

pub fn seq<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    if ctx.data.is_empty() {
        let (first, last, step) = match parse_seq_args(ctx.argv()) {
            Some(x) => x,
            None => return Step::Exit(2),
        };
        ctx.data.extend_from_slice(&first.to_le_bytes());
        ctx.data.extend_from_slice(&last.to_le_bytes());
        ctx.data.extend_from_slice(&step.to_le_bytes());
        ctx.data.push(0); // done
        ctx.data.extend_from_slice(&0u16.to_le_bytes()); // buffered len
    }
    loop {
        let i = read_u64(&ctx.data, 0);
        let last = read_u64(&ctx.data, 8);
        let step = read_u64(&ctx.data, 16);
        let buffered = u16::from_le_bytes([ctx.data[25], ctx.data[26]]) as usize;

        if buffered == 0 {
            if ctx.data[24] == 1 || i > last {
                return Step::Exit(0);
            }
            // A fresh batch of whole lines. Whole lines matter: a short
            // write drops the bytes it sent, and a split line would have
            // to be stitched back together from the middle of the buffer.
            let mut batch: Vec<u8> = Vec::new();
            let (next, done) = seq_fill_batch(&mut batch, i, last, step);
            if batch.is_empty() {
                return Step::Exit(0);
            }
            ctx.data[0..8].copy_from_slice(&next.to_le_bytes());
            if done {
                ctx.data[24] = 1;
            }
            ctx.data.extend_from_slice(&batch);
            ctx.data[25..27].copy_from_slice(&(batch.len() as u16).to_le_bytes());
        }

        // Write the batch whole. A short write retries the remainder and a
        // full pipe parks the task with the bytes still in `ctx.data` —
        // the same park/retry contract as the old line-at-a-time producer,
        // at a few dozen writes instead of one per line.
        let pending = ctx.data[SEQ_HDR..].to_vec();
        match ctx.write_blocking(1, &pending) {
            WriteBlock::Data(k) if k == pending.len() => {
                ctx.data.truncate(SEQ_HDR);
                ctx.data[25..27].copy_from_slice(&0u16.to_le_bytes());
            }
            WriteBlock::Data(k) => {
                ctx.data.drain(SEQ_HDR..SEQ_HDR + k);
                let left = pending.len() - k;
                ctx.data[25..27].copy_from_slice(&(left as u16).to_le_bytes());
            }
            WriteBlock::WouldBlock => return Step::Blocked(BlockReason::Writable(1)),
            WriteBlock::Err(_) => return Step::Exit(2),
        }
    }
}

/// `tee [file...]`: copies stdin to stdout AND to each named file,
/// fanning every chunk out to all destinations (no files = plain
/// stdin→stdout copy). The chunk is written to the files first, then to
/// stdout with `write_blocking` — so a full stdout pipe parks with the
/// chunk still pending, and the files are NOT rewritten when the park
/// ends. If the downstream reader leaves early (`seq 10000 | tee
/// /tmp/out | head -n 3`), the stdout retry wakes to `EPIPE` and tee
/// exits 2, leaving the file with everything written so far. Data
/// layout: `[phase, fd, nfiles, file_fds..., pending...]` — `pending`
/// is the chunk read but not yet fully written to stdout.
pub fn tee<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        // Copy the paths out: argv is borrowed from the manager, and
        // open needs the vfs mutably.
        let paths: Vec<String> = ctx.argv().iter().skip(1).map(|s| s.clone()).collect();
        ctx.data.push(1); // phase: read a chunk
        ctx.data.push(0); // fd: stdin
        ctx.data.push(paths.len() as u8); // nfiles
        for p in &paths {
            match ctx.vfs().open(task, p, O_CREAT | O_WRONLY | O_TRUNC, 0o644) {
                Ok(fd) => ctx.data.push(fd as u8),
                Err(e) => {
                    report_err(ctx, "tee", p, e);
                    return Step::Exit(2);
                }
            }
        }
    }
    loop {
        let nfiles = ctx.data[2] as usize;
        let hdr = 3 + nfiles; // file fds at 3..hdr, pending at hdr..
        match ctx.data[0] {
            // Read a chunk into the pending buffer.
            1 => {
                let mut buf = [0u8; 16];
                match ctx.read_blocking(0, &mut buf) {
                    ReadBlock::Data(0) => {
                        let fds: Vec<u32> =
                            ctx.data[3..hdr].iter().map(|&b| b as u32).collect();
                        for fd in &fds {
                            ctx.vfs().close(task, *fd).ok();
                        }
                        return Step::Exit(0);
                    }
                    ReadBlock::Data(n) => {
                        ctx.data.extend_from_slice(&buf[..n]);
                        ctx.data[0] = 2; // fan out to the files first
                    }
                    ReadBlock::WouldBlock => return Step::Blocked(BlockReason::Readable(0)),
                    ReadBlock::Err(_) => return Step::Exit(2),
                }
            }
            // Write the pending chunk to every file (files never block;
            // this runs once per chunk, before the stdout write).
            2 => {
                let pending = ctx.data[hdr..].to_vec();
                let fds: Vec<u32> =
                    ctx.data[3..hdr].iter().map(|&b| b as u32).collect();
                for fd in &fds {
                    if ctx.vfs().write(task, *fd, &pending).is_err() {
                        return Step::Exit(2);
                    }
                }
                ctx.data[0] = 3; // then stdout, which can park
            }
            // Write the pending chunk to stdout, parking on a full
            // pipe. The chunk stays pending (and the files are not
            // rewritten) until it fully lands.
            3 => {
                let pending = ctx.data[hdr..].to_vec();
                let plen = pending.len();
                match ctx.write_blocking(1, &pending) {
                    WriteBlock::Data(k) => {
                        if k == plen {
                            ctx.data.truncate(hdr);
                            ctx.data[0] = 1; // back to reading
                        } else {
                            ctx.data.drain(hdr..hdr + k);
                        }
                    }
                    WriteBlock::WouldBlock => return Step::Blocked(BlockReason::Writable(1)),
                    WriteBlock::Err(_) => return Step::Exit(2),
                }
            }
            _ => return Step::Exit(2),
        }
    }
}

/// `tr SET1 SET2` / `tr -d SET1`: the streaming character filter. Map
/// mode translates each input byte through a 256-byte table built once
/// at init (`SET1` → corresponding `SET2` byte, `SET2`'s last byte
/// repeated for a longer `SET1`); delete mode drops the `SET1` bytes.
/// Sets support ranges (`a-z`) and backslash escapes (`\n` `\t` `\r`
/// `\\`); a descending range (`z-a`), an empty `SET2`, or a trailing
/// backslash is a usage error (exit 2). Reads via `read_blocking` and
/// writes via `write_blocking` — an empty pipe parks on `Readable`, a
/// full one on `Writable` with the translated chunk still pending, and
/// an early-exiting reader (`tr | head`) wakes the retry to `EPIPE`
/// (exit 2). Data layout: `[phase, mode, table (256 B), pending...]` —
/// `mode` 0 = map, 1 = delete; the pending buffer is the translated
/// chunk not yet fully written.
pub fn tr<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    if ctx.data.is_empty() {
        // Copy the args out: argv borrows the manager, and building the
        // table pushes into ctx.data.
        let (delete, s1, s2) = match ctx.argv().len() {
            3 if ctx.argv()[1] == "-d" => (true, ctx.argv()[2].clone(), String::new()),
            3 => (false, ctx.argv()[1].clone(), ctx.argv()[2].clone()),
            _ => return Step::Exit(2),
        };
        let s1 = match expand_set(&s1) {
            Some(v) => v,
            None => return Step::Exit(2),
        };
        let table: Vec<u8> = if delete {
            build_delete(&s1).to_vec()
        } else {
            if s2.is_empty() {
                return Step::Exit(2); // empty SET2: nothing to map to
            }
            let s2 = match expand_set(&s2) {
                Some(v) => v,
                None => return Step::Exit(2),
            };
            build_map(&s1, &s2).to_vec()
        };
        ctx.data.push(0); // phase: read a chunk
        ctx.data.push(delete as u8); // mode
        ctx.data.extend_from_slice(&table); // table at 2..258
    }
    let delete = ctx.data[1] == 1;
    loop {
        match ctx.data[0] {
            // Read a chunk, translate it, append to pending.
            0 => {
                let mut buf = [0u8; 16];
                match ctx.read_blocking(0, &mut buf) {
                    ReadBlock::Data(0) => return Step::Exit(0),
                    ReadBlock::Data(n) => {
                        let table = ctx.data[2..258].to_vec();
                        let out = tr_chunk(&buf[..n], &table, delete);
                        ctx.data.extend_from_slice(&out);
                        ctx.data[0] = 1;
                    }
                    ReadBlock::WouldBlock => return Step::Blocked(BlockReason::Readable(0)),
                    ReadBlock::Err(_) => return Step::Exit(2),
                }
            }
            // Write the pending chunk, parking on a full pipe. The copy
            // keeps ctx.data unborrowed across the write.
            1 => {
                let pending = ctx.data[258..].to_vec();
                match ctx.write_blocking(1, &pending) {
                    WriteBlock::Data(k) => {
                        if k == pending.len() {
                            ctx.data.truncate(258);
                            ctx.data[0] = 0;
                        } else {
                            ctx.data.drain(258..258 + k);
                        }
                    }
                    WriteBlock::WouldBlock => return Step::Blocked(BlockReason::Writable(1)),
                    WriteBlock::Err(_) => return Step::Exit(2),
                }
            }
            _ => return Step::Exit(2),
        }
    }
}

/// Read `cut`'s ranges back out of the data header (`[start u32 LE, end
/// u32 LE]` each, `end` 0 = open).
fn read_cut_ranges(data: &[u8]) -> Vec<(u32, u32)> {
    let n = data[6] as usize;
    let mut r = Vec::new();
    for i in 0..n {
        let base = 7 + 8 * i; // each range is a (start u32, end u32) pair
        r.push((read_u32(data, base), read_u32(data, base + 4)));
    }
    r
}

/// Write `cut`'s pending-output length into the data header at `h`.
fn write_out_len(data: &mut [u8], h: usize, len: usize) {
    data[h..h + 4].copy_from_slice(&(len as u32).to_le_bytes());
}

/// `cut -d DELIM -f LIST [file...]` / `cut -c LIST [file...]` (and the
/// `-b` alias): the column extractor. Field mode splits each line on the
/// delimiter (default tab) and emits the selected fields joined with it;
/// char mode emits the selected byte positions concatenated. Lists are
/// comma-separated 1-based positions and ranges (`1`, `3-5`, `2-`,
/// `-3`, `-`), parsed once at init; an open range extends to the last
/// field/byte and out-of-range selections contribute nothing. Options
/// may be attached (`-d:`) or separate (`-d :`); exactly one of
/// `-f`/`-c`/`-b` is required (`-d` only with `-f`), a descending range
/// or unknown option is a usage error (exit 2). Lines are buffered
/// across reads (a line may span chunks; the partial line survives
/// parks), each complete line is extracted and written with
/// `write_blocking` — a full pipe parks with the pending output intact
/// and an early-exiting reader (`cut | head`) wakes the retry to
/// `EPIPE`. Data layout: `[phase, file_idx, first_file_arg, fd, mode,
/// delim, nranges, ranges..., out_len u32, in (partial line)..., out
/// (pending output)...]` — `first_file_arg` is the argv index of the
/// first file (255 for stdin only), `in` is everything between the
/// header and the pending output.
pub fn cut<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        // Parse the options: attached or separate forms, in any order;
        // non-option args are files. `mode` is None until one of
        // -f/-c/-b appears; a second one (or -d without -f) is an error.
        let argv = ctx.argv();
        let mut mode: Option<u8> = None;
        let mut delim = b'\t';
        let mut ranges: Vec<(u32, u32)> = Vec::new();
        let mut first_file_arg = 255u8;
        let mut i = 1;
        while i < argv.len() {
            let a = &argv[i];
            if let Some(rest) = a.strip_prefix("-d") {
                let d = if rest.is_empty() {
                    i += 1;
                    match argv.get(i) {
                        Some(s) if s.len() == 1 => s.as_bytes()[0],
                        _ => return Step::Exit(2),
                    }
                } else if rest.len() == 1 {
                    rest.as_bytes()[0]
                } else {
                    return Step::Exit(2); // multi-char delimiter
                };
                delim = d;
            } else if let Some(rest) = a.strip_prefix("-f") {
                if mode.is_some() {
                    return Step::Exit(2); // -b/-c/-f are exclusive
                }
                let list = if rest.is_empty() {
                    i += 1;
                    match argv.get(i) {
                        Some(s) => s.clone(),
                        None => return Step::Exit(2),
                    }
                } else {
                    rest.to_string()
                };
                ranges = match parse_cut_ranges(&list) {
                    Some(r) => r,
                    None => return Step::Exit(2),
                };
                mode = Some(0);
            } else if let Some(rest) = a.strip_prefix("-c") {
                if mode.is_some() {
                    return Step::Exit(2);
                }
                let list = if rest.is_empty() {
                    i += 1;
                    match argv.get(i) {
                        Some(s) => s.clone(),
                        None => return Step::Exit(2),
                    }
                } else {
                    rest.to_string()
                };
                ranges = match parse_cut_ranges(&list) {
                    Some(r) => r,
                    None => return Step::Exit(2),
                };
                mode = Some(1);
            } else if let Some(rest) = a.strip_prefix("-b") {
                // -b is a byte alias of -c in this byte-oriented world.
                if mode.is_some() {
                    return Step::Exit(2);
                }
                let list = if rest.is_empty() {
                    i += 1;
                    match argv.get(i) {
                        Some(s) => s.clone(),
                        None => return Step::Exit(2),
                    }
                } else {
                    rest.to_string()
                };
                ranges = match parse_cut_ranges(&list) {
                    Some(r) => r,
                    None => return Step::Exit(2),
                };
                mode = Some(1);
            } else if a.starts_with('-') && a.len() > 1 {
                return Step::Exit(2); // unknown option
            } else if first_file_arg == 255 {
                first_file_arg = i as u8;
            }
            i += 1;
        }
        let mode = match mode {
            Some(m) => m,
            None => return Step::Exit(2), // one of -f/-c/-b is required
        };
        if delim != b'\t' && mode != 0 {
            return Step::Exit(2); // -d only makes sense with -f
        }
        if ranges.len() > 255 {
            return Step::Exit(2); // header byte budget
        }
        ctx.data.push(0); // phase
        ctx.data.push(0); // file_idx
        ctx.data.push(first_file_arg);
        ctx.data.push(0); // fd
        ctx.data.push(mode);
        ctx.data.push(delim);
        ctx.data.push(ranges.len() as u8); // nranges
        for (s, e) in &ranges {
            ctx.data.extend_from_slice(&s.to_le_bytes());
            ctx.data.extend_from_slice(&e.to_le_bytes());
        }
        ctx.data.extend_from_slice(&0u32.to_le_bytes()); // out_len
    }
    loop {
        let nranges = ctx.data[6] as usize;
        let h = 7 + 8 * nranges; // out_len at h..h + 4
        let in_start = h + 4; // in = data[in_start..len - out_len]
        let out_len = read_u32(&ctx.data, h) as usize;
        match ctx.data[0] {
            // Pick the next source: stdin when no files were given,
            // otherwise the file at argv[first_file_arg + file_idx].
            0 => {
                if ctx.data[2] == 255 {
                    ctx.data[0] = 1; // stdin
                } else {
                    let path = match ctx.argv().get(ctx.data[2] as usize + ctx.data[1] as usize) {
                        Some(p) => p.clone(),
                        None => return Step::Exit(2),
                    };
                    match ctx.vfs().open(task, &path, O_RDONLY, 0) {
                        Ok(fd) => {
                            ctx.data[3] = fd as u8;
                            ctx.data[0] = 1;
                        }
                        Err(e) => {
                            report_err(ctx, "cut", &path, e);
                            return Step::Exit(2);
                        }
                    }
                }
            }
            // Read into the partial-line region; on a complete line,
            // extract it and move to the write phase. The newline is
            // the terminator, not a selected byte.
            1 => {
                let src = ctx.data[3] as u32;
                let mut buf = [0u8; 16];
                match ctx.read_blocking(src, &mut buf) {
                    ReadBlock::Data(0) => {
                        if ctx.data.len() - out_len > in_start {
                            // EOF: flush the final line — the in region
                            // minus a trailing newline, so a terminated
                            // last line is not double-newlined.
                            let mut line = ctx.data[in_start..ctx.data.len() - out_len].to_vec();
                            if line.ends_with(b"\n") {
                                line.pop();
                            }
                            ctx.data.truncate(in_start);
                            let ranges = read_cut_ranges(&ctx.data);
                            let out = cut_line(&line, ctx.data[4], ctx.data[5], &ranges);
                            ctx.data.extend_from_slice(&out);
                            write_out_len(&mut ctx.data, h, out.len());
                            ctx.data[0] = 2;
                        } else {
                            // Advance to the next source.
                            let fd = ctx.data[3];
                            if fd != 0 {
                                ctx.vfs().close(task, fd as u32).ok();
                                ctx.data[3] = 0;
                            }
                            if ctx.data[2] == 255 {
                                return Step::Exit(0);
                            }
                            let nfiles = ctx.argv().len() as u8 - ctx.data[2];
                            ctx.data[1] += 1;
                            if ctx.data[1] >= nfiles {
                                return Step::Exit(0);
                            }
                            ctx.data[0] = 0;
                        }
                    }
                    ReadBlock::Data(n) => {
                        ctx.data.extend_from_slice(&buf[..n]);
                        if let Some(nl) = ctx.data[in_start..ctx.data.len() - out_len]
                            .iter()
                            .position(|&b| b == b'\n')
                        {
                            // Extract the first complete line (newline
                            // excluded), leaving the rest in the region.
                            let line = ctx.data[in_start..in_start + nl].to_vec();
                            ctx.data.drain(in_start..in_start + nl + 1);
                            let ranges = read_cut_ranges(&ctx.data);
                            let out = cut_line(&line, ctx.data[4], ctx.data[5], &ranges);
                            ctx.data.extend_from_slice(&out);
                            write_out_len(&mut ctx.data, h, out.len());
                            ctx.data[0] = 2;
                        }
                    }
                    ReadBlock::WouldBlock => return Step::Blocked(BlockReason::Readable(src)),
                    ReadBlock::Err(_) => return Step::Exit(2),
                }
            }
            // Write the pending output line, parking on a full pipe.
            // The copy keeps ctx.data unborrowed across the write.
            2 => {
                let pending = ctx.data[ctx.data.len() - out_len..].to_vec();
                match ctx.write_blocking(1, &pending) {
                    WriteBlock::Data(k) => {
                        if k == pending.len() {
                            ctx.data.truncate(ctx.data.len() - out_len);
                            write_out_len(&mut ctx.data, h, 0);
                            ctx.data[0] = 1;
                        } else {
                            let out_start = ctx.data.len() - out_len;
                            ctx.data.drain(out_start..out_start + k);
                            write_out_len(&mut ctx.data, h, out_len - k);
                        }
                    }
                    WriteBlock::WouldBlock => return Step::Blocked(BlockReason::Writable(1)),
                    WriteBlock::Err(_) => return Step::Exit(2),
                }
            }
            _ => return Step::Exit(2),
        }
    }
}

/// Build the output for a completed run — the run's representative line
/// plus a newline — honoring the mode: default prints every run, `-c`
/// prefixes a `{:>7}` count (GNU's `%7d `), `-d` prints only runs longer
/// than one line, `-u` only runs of exactly one. An empty output is a
/// valid no-op (`-d`/`-u` on a non-matching run).
fn uniq_run_output(data: &[u8], mode: u8) -> Vec<u8> {
    let rep_len = read_u32(data, 9) as usize;
    let count = read_u32(data, 5);
    let rep = &data[18..18 + rep_len];
    let mut out = Vec::new();
    match mode {
        1 => out.extend_from_slice(alloc::format!("{:>7} ", count).as_bytes()),
        2 if count <= 1 => return out,
        3 if count != 1 => return out,
        _ => {}
    }
    out.extend_from_slice(rep);
    out.push(b'\n');
    out
}

/// Process one complete line (content, newline excluded) against the
/// run state in `data`: an empty representative (no run yet) makes the
/// line the representative, an equal line grows the run's count, and a
/// different line emits the completed run's output and starts a new run
/// with this line. Emission sets phase 2 and the pending out_len; the
/// new representative replaces the old in place (the partial input after
/// it shifts, sizes are tiny). The `have_rep` flag distinguishes an
/// empty representative line from "no run yet".
fn uniq_process_line(data: &mut Vec<u8>, line: Vec<u8>) {
    let mode = data[4];
    if data[17] == 0 {
        // First line of the run: it becomes the representative, inserted
        // at the fixed rep slot (the partial region may hold leftover
        // input after it, which shifts — sizes are tiny).
        data.splice(18..18, line.iter().copied());
        data[9..13].copy_from_slice(&(line.len() as u32).to_le_bytes());
        data[5..9].copy_from_slice(&1u32.to_le_bytes());
        data[17] = 1;
    } else {
        let rep_len = read_u32(data, 9) as usize;
        if data[18..18 + rep_len] == line[..] {
            // Same content: grow the run.
            let count = read_u32(data, 5) + 1;
            data[5..9].copy_from_slice(&count.to_le_bytes());
        } else {
            // Different: emit the completed run, then start a new one.
            let out = uniq_run_output(data, mode);
            data.splice(18..18 + rep_len, line.iter().copied());
            data[9..13].copy_from_slice(&(line.len() as u32).to_le_bytes());
            data[5..9].copy_from_slice(&1u32.to_le_bytes());
            data.extend_from_slice(&out);
            data[13..17].copy_from_slice(&(out.len() as u32).to_le_bytes());
            data[0] = 2;
        }
    }
}

/// `uniq [OPTION]... [FILE]`: filters adjacent duplicate lines — a line
/// equal to the previous one is folded into its run, and only the run's
/// representative is printed. Default prints every run once; `-c`
/// prefixes each line with the `{:>7}` run count; `-d` prints only
/// runs longer than one line; `-u` only runs of exactly one. The
/// options are mutually exclusive (like GNU), an unknown option or more
/// than one file is a usage error (exit 2). Comparison is on the line
/// content without the newline (so a final unterminated line matches a
/// terminated equal line), and only ADJACENT lines dedup — `a b a`
/// keeps both `a` lines. Reads via `read_blocking`, so an empty pipe
/// stdin parks; a line may span reads (the partial line survives
/// parks), and each run's output is written with `write_blocking` — a
/// full pipe parks with the pending output intact and an early-exiting
/// reader (`uniq | head`) wakes the retry to `EPIPE`. Data layout:
/// `[phase, file_idx, first_file_arg, fd, mode, count u32, rep_len u32,
/// out_len u32, have_rep, rep..., in (partial line)..., out (pending)...]`.
pub fn uniq<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        let argv = ctx.argv();
        let mut mode = 0u8;
        let mut first_file_arg = 255u8;
        let mut i = 1;
        while i < argv.len() {
            let a = &argv[i];
            if a == "-c" || a == "-d" || a == "-u" {
                if mode != 0 {
                    return Step::Exit(2); // -c/-d/-u are exclusive
                }
                mode = if a == "-c" { 1 } else if a == "-d" { 2 } else { 3 };
            } else if a.starts_with('-') && a.len() > 1 {
                return Step::Exit(2); // unknown option
            } else if first_file_arg == 255 {
                first_file_arg = i as u8;
            }
            i += 1;
        }
        if first_file_arg != 255 && argv.len() - first_file_arg as usize > 1 {
            return Step::Exit(2); // v1: stdin or one file
        }
        ctx.data.extend_from_slice(&[0, 0, first_file_arg, 0, mode]);
        ctx.data.extend_from_slice(&0u32.to_le_bytes()); // count
        ctx.data.extend_from_slice(&0u32.to_le_bytes()); // rep_len
        ctx.data.extend_from_slice(&0u32.to_le_bytes()); // out_len
        ctx.data.push(0); // have_rep
    }
    loop {
        let rep_len = read_u32(&ctx.data, 9) as usize;
        let in_start = 18 + rep_len; // in = data[in_start..len - out_len]
        let out_len = read_u32(&ctx.data, 13) as usize;
        match ctx.data[0] {
            // Pick the source: stdin when no file, else the file.
            0 => {
                if ctx.data[2] == 255 {
                    ctx.data[0] = 1; // stdin
                } else {
                    let path = match ctx.argv().get(ctx.data[2] as usize) {
                        Some(p) => p.clone(),
                        None => return Step::Exit(2),
                    };
                    match ctx.vfs().open(task, &path, O_RDONLY, 0) {
                        Ok(fd) => {
                            ctx.data[3] = fd as u8;
                            ctx.data[0] = 1;
                        }
                        Err(e) => {
                            report_err(ctx, "uniq", &path, e);
                            return Step::Exit(2);
                        }
                    }
                }
            }
            // Read into the partial-line region; on a complete line,
            // process it. At EOF, process a pending final line (content
            // minus a trailing newline), then flush the final run, then
            // advance to the next source.
            1 => {
                let src = ctx.data[3] as u32;
                let mut buf = [0u8; 16];
                match ctx.read_blocking(src, &mut buf) {
                    ReadBlock::Data(0) => {
                        // Drain the remaining complete lines one per
                        // visit — a chunk can hold several, and
                        // process_line may emit (phase 2), parking the
                        // write while the leftover stays in the region.
                        let rep_len = read_u32(&ctx.data, 9) as usize;
                        let in_start = 18 + rep_len;
                        if let Some(nl) = ctx.data[in_start..ctx.data.len() - out_len]
                            .iter()
                            .position(|&b| b == b'\n')
                        {
                            let line = ctx.data[in_start..in_start + nl].to_vec();
                            ctx.data.drain(in_start..in_start + nl + 1);
                            uniq_process_line(&mut ctx.data, line);
                        } else if ctx.data.len() - out_len > in_start {
                            // A final unterminated fragment is a line.
                            let line = ctx.data[in_start..ctx.data.len() - out_len].to_vec();
                            ctx.data.truncate(in_start);
                            uniq_process_line(&mut ctx.data, line);
                        } else if ctx.data[17] == 1 {
                            // EOF: emit the final run.
                            let out = uniq_run_output(&ctx.data, ctx.data[4]);
                            ctx.data.truncate(18);
                            ctx.data[5..9].copy_from_slice(&0u32.to_le_bytes());
                            ctx.data[9..13].copy_from_slice(&0u32.to_le_bytes());
                            ctx.data[17] = 0;
                            ctx.data.extend_from_slice(&out);
                            ctx.data[13..17].copy_from_slice(&(out.len() as u32).to_le_bytes());
                            ctx.data[0] = 2;
                        } else {
                            // Advance to the next source (at most one
                            // file, so this exits).
                            let fd = ctx.data[3];
                            if fd != 0 {
                                ctx.vfs().close(task, fd as u32).ok();
                            }
                            return Step::Exit(0);
                        }
                    }
                    ReadBlock::Data(n) => {
                        ctx.data.extend_from_slice(&buf[..n]);
                        if let Some(nl) = ctx.data[in_start..ctx.data.len() - out_len]
                            .iter()
                            .position(|&b| b == b'\n')
                        {
                            // Process the first complete line, leaving the
                            // rest of the chunk in the partial region.
                            let line = ctx.data[in_start..in_start + nl].to_vec();
                            ctx.data.drain(in_start..in_start + nl + 1);
                            uniq_process_line(&mut ctx.data, line);
                        }
                    }
                    ReadBlock::WouldBlock => return Step::Blocked(BlockReason::Readable(src)),
                    ReadBlock::Err(_) => return Step::Exit(2),
                }
            }
            // Write the pending run output, parking on a full pipe. The
            // copy keeps ctx.data unborrowed across the write.
            2 => {
                let pending = ctx.data[ctx.data.len() - out_len..].to_vec();
                match ctx.write_blocking(1, &pending) {
                    WriteBlock::Data(k) => {
                        if k == pending.len() {
                            ctx.data.truncate(ctx.data.len() - out_len);
                            ctx.data[13..17].copy_from_slice(&0u32.to_le_bytes());
                            ctx.data[0] = 1;
                        } else {
                            let out_start = ctx.data.len() - out_len;
                            ctx.data.drain(out_start..out_start + k);
                            ctx.data[13..17]
                                .copy_from_slice(&((out_len - k) as u32).to_le_bytes());
                        }
                    }
                    WriteBlock::WouldBlock => return Step::Blocked(BlockReason::Writable(1)),
                    WriteBlock::Err(_) => return Step::Exit(2),
                }
            }
            _ => return Step::Exit(2),
        }
    }
}

/// `echo`: writes its arguments (space-joined, newline-terminated) to fd 1.
pub fn echo<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let mut text = String::new();
    for (i, a) in ctx.argv()[1..].iter().enumerate() {
        if i > 0 {
            text.push(' ');
        }
        text.push_str(a);
    }
    text.push('\n');
    let task = ctx.task;
    if ctx.vfs().write(task, 1, text.as_bytes()).is_err() {
        return Step::Exit(2);
    }
    Step::Exit(0)
}

/// `true`: exits 0.
pub fn do_true<K: Kernel, A: BufferAlloc>(_ctx: &mut Ctx<'_, K, A>) -> Step {
    Step::Exit(0)
}

/// `false`: exits 1 (for `sh`'s `$?` and the like).
pub fn do_false<K: Kernel, A: BufferAlloc>(_ctx: &mut Ctx<'_, K, A>) -> Step {
    Step::Exit(1)
}

// ─── Identity and path applets: uname, hostname, whoami, id, env,
// basename, dirname, which ──────────────────────────────────────────────

/// Host facts the guest reports through `uname` and `hostname`. The
/// sidecar has no utsname syscall of its own, so these are the fixed
/// facts of the Linux-personality environment (x86-64 build).
const GUEST_HOSTNAME: &str = "aerosls";
const GUEST_RELEASE: &str = "4.0.0";
const GUEST_VERSION: &str = "#1 SMP AeroSLS 4.0";
const GUEST_OS: &str = "AeroSLS";

fn guest_machine() -> &'static str {
    #[cfg(target_arch = "x86_64")]
    { "x86_64" }
    #[cfg(target_arch = "aarch64")]
    { "aarch64" }
    #[cfg(target_arch = "riscv64")]
    { "riscv64" }
    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64", target_arch = "riscv64")))]
    { "unknown" }
}

/// The name `id`/`whoami` print for a uid: root for 0, the number otherwise.
fn uid_name(uid: u16) -> String {
    if uid == 0 {
        String::from("root")
    } else {
        alloc::format!("{}", uid)
    }
}

/// `uname [-snrvmoa]`: prints the guest identity. With no option it prints
/// the system name (Linux). Selected fields appear in the canonical order
/// (system, node, release, version, machine, OS), whatever the option order.
/// An unknown option or an extra operand is a usage error (exit 2).
pub fn uname<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    let mut want = [false; 6];
    let mut any_opt = false;
    for arg in &args[1..] {
        if !arg.starts_with('-') || arg == "-" {
            let msg = alloc::format!("uname: extra operand '{}'\n", arg);
            let _ = ctx.vfs().write(task, 2, msg.as_bytes());
            return Step::Exit(2);
        }
        any_opt = true;
        for ch in arg[1..].chars() {
            match ch {
                'a' => want = [true; 6],
                's' => want[0] = true,
                'n' => want[1] = true,
                'r' => want[2] = true,
                'v' => want[3] = true,
                'm' => want[4] = true,
                'o' => want[5] = true,
                _ => {
                    let msg = alloc::format!("uname: invalid option -- '{}'\n", ch);
                    let _ = ctx.vfs().write(task, 2, msg.as_bytes());
                    return Step::Exit(2);
                }
            }
        }
    }
    if !any_opt {
        want[0] = true;
    }
    let fields: [&str; 6] = [
        "Linux", GUEST_HOSTNAME, GUEST_RELEASE, GUEST_VERSION, guest_machine(), GUEST_OS,
    ];
    let mut out = String::new();
    for (i, field) in fields.iter().enumerate() {
        if want[i] {
            if !out.is_empty() {
                out.push(' ');
            }
            out.push_str(field);
        }
    }
    out.push('\n');
    if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
        return Step::Exit(1);
    }
    Step::Exit(0)
}

/// `hostname [-s]`: prints the guest host name. Setting a new name is not
/// supported (the ramfs name is fixed), so an operand fails with exit 1.
pub fn hostname<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    let msg = match args.len() {
        1 => alloc::format!("{}\n", GUEST_HOSTNAME),
        2 if args[1] == "-s" || args[1] == "--short" => alloc::format!("{}\n", GUEST_HOSTNAME),
        2 if args[1].starts_with('-') && args[1] != "-" => {
            let m = alloc::format!("hostname: invalid option -- '{}'\n", args[1]);
            let _ = ctx.vfs().write(task, 2, m.as_bytes());
            return Step::Exit(2);
        }
        2 => {
            let _ = ctx.vfs().write(task, 2, b"hostname: setting the host name is not supported\n");
            return Step::Exit(1);
        }
        _ => {
            let _ = ctx.vfs().write(task, 2, b"hostname: too many arguments\n");
            return Step::Exit(2);
        }
    };
    if ctx.vfs().write(task, 1, msg.as_bytes()).is_err() {
        return Step::Exit(1);
    }
    Step::Exit(0)
}

/// `whoami`: prints the effective user name (v1: always root).
pub fn whoami<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let uid = ctx.getuid();
    let msg = alloc::format!("{}\n", uid_name(uid));
    if ctx.vfs().write(task, 1, msg.as_bytes()).is_err() {
        return Step::Exit(1);
    }
    Step::Exit(0)
}

/// `id [-u|-g|-un|-gn]`: prints the effective uid/gid. With no option it
/// prints the POSIX form `uid=0(root) gid=0(root) groups=0(root)`.
/// `-u`/`-g` print the number, `-un`/`-gn` (or `-nu`/`-ng`) the name.
pub fn id<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    let uid = ctx.getuid();
    let gid = ctx.getgid();
    if args.len() > 2 {
        let _ = ctx.vfs().write(task, 2, b"id: too many arguments\n");
        return Step::Exit(2);
    }
    let out = if args.len() == 1 {
        alloc::format!(
            "uid={}({}) gid={}({}) groups={}({})\n",
            uid, uid_name(uid), gid, uid_name(gid), gid, uid_name(gid)
        )
    } else {
        match args[1].as_str() {
            "-u" => alloc::format!("{}\n", uid),
            "-g" => alloc::format!("{}\n", gid),
            "-un" | "-nu" => alloc::format!("{}\n", uid_name(uid)),
            "-gn" | "-ng" => alloc::format!("{}\n", uid_name(gid)),
            other => {
                let msg = alloc::format!("id: invalid option -- '{}'\n", other);
                let _ = ctx.vfs().write(task, 2, msg.as_bytes());
                return Step::Exit(2);
            }
        }
    };
    if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
        return Step::Exit(1);
    }
    Step::Exit(0)
}

/// `env`: prints the task's environment as NAME=value lines. Running a
/// command with a modified environment is not supported yet (exit 2).
pub fn env<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.argv().len() > 1 {
        let _ = ctx.vfs().write(task, 2, b"env: running a command is not supported\n");
        return Step::Exit(2);
    }
    let env = ctx.get_env().to_vec();
    let mut out = String::new();
    for (k, v) in &env {
        out.push_str(k);
        out.push('=');
        out.push_str(v);
        out.push('\n');
    }
    if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
        return Step::Exit(1);
    }
    Step::Exit(0)
}

/// Last path component, shared by `basename`. Trailing slashes are
/// stripped (except for the root `/`); an optional suffix is removed from
/// the result when the result is longer than the suffix.
fn base_name(p: &str, suffix: Option<&str>) -> String {
    let mut s = p;
    while s.len() > 1 && s.ends_with('/') {
        s = &s[..s.len() - 1];
    }
    let mut b = match s.rfind('/') {
        Some(i) => &s[i + 1..],
        None => s,
    };
    if b.is_empty() {
        b = "/";
    }
    if let Some(suf) = suffix {
        if !suf.is_empty() && b.len() > suf.len() && b.ends_with(suf) {
            b = &b[..b.len() - suf.len()];
        }
    }
    String::from(b)
}

/// Directory part of a path, shared by `dirname`: trailing slashes are
/// stripped, the last component is removed, and a path with no slash is
/// `.` (while `/foo` has `/`).
fn dir_name(p: &str) -> String {
    let mut s = p;
    while s.len() > 1 && s.ends_with('/') {
        s = &s[..s.len() - 1];
    }
    match s.rfind('/') {
        None => String::from("."),
        Some(i) => {
            let mut d = &s[..i];
            while d.len() > 1 && d.ends_with('/') {
                d = &d[..d.len() - 1];
            }
            if d.is_empty() {
                String::from("/")
            } else {
                String::from(d)
            }
        }
    }
}

/// `basename NAME [SUFFIX]`: prints the last component of NAME, with an
/// optional trailing SUFFIX removed.
pub fn basename<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    match args.len() {
        1 => {
            let _ = ctx.vfs().write(task, 2, b"basename: missing operand\n");
            Step::Exit(1)
        }
        2 | 3 => {
            let out = alloc::format!(
                "{}\n",
                base_name(&args[1], args.get(2).map(|s| s.as_str()))
            );
            if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
                return Step::Exit(1);
            }
            Step::Exit(0)
        }
        _ => {
            let _ = ctx.vfs().write(task, 2, b"basename: extra operand\n");
            Step::Exit(1)
        }
    }
}

/// `dirname NAME`: prints every path component of NAME except the last.
pub fn dirname<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    match args.len() {
        1 => {
            let _ = ctx.vfs().write(task, 2, b"dirname: missing operand\n");
            Step::Exit(1)
        }
        2 => {
            let out = alloc::format!("{}\n", dir_name(&args[1]));
            if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
                return Step::Exit(1);
            }
            Step::Exit(0)
        }
        _ => {
            let _ = ctx.vfs().write(task, 2, b"dirname: extra operand\n");
            Step::Exit(1)
        }
    }
}

// ─── date: real wall clock from the kernel's RTC ───────────────────────

const WEEKDAYS_SHORT: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const WEEKDAYS_LONG: [&str; 7] = [
    "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
];
const MONTHS_SHORT: [&str; 12] = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
];
const MONTHS_LONG: [&str; 12] = [
    "January", "February", "March", "April", "May", "June", "July", "August",
    "September", "October", "November", "December",
];

fn is_leap_year(y: i64) -> bool {
    y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
}

/// Days since 1970-01-01 to (year, month, day). Howard Hinnant's
/// civil_from_days — the same arithmetic as kernel/rtc.c's.
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (y + if m <= 2 { 1 } else { 0 }, m as u32, d as u32)
}

/// Day of the year (1..=366) for a civil date.
fn day_of_year(y: i64, m: u32, d: u32) -> u32 {
    const CUM: [u32; 12] = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334];
    let mut n = CUM[(m - 1) as usize] + d;
    if m > 2 && is_leap_year(y) {
        n += 1;
    }
    n
}

/// `date [-u] [+FORMAT]`: prints the wall-clock time in UTC, read from the
/// kernel's RTC through `SYS_SLS_WALL_SECS`. A kernel with no trusted clock
/// reports 0 and `date` refuses (exit 1) rather than print a fake time.
/// With no format the POSIX default `%a %b %e %H:%M:%S UTC %Y` is printed.
/// The FORMAT subset: %Y %y %C %m %d %e %H %I %k %l %M %S %s %a %A %b %B
/// %p %j %u %w %F %T %R %Z %% %n %t.
pub fn date<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    let mut format: Option<String> = None;
    for arg in &args[1..] {
        if arg == "-u" || arg == "--utc" || arg == "--universal" {
            // UTC is the only zone this shell carries, so -u is a no-op.
        } else if let Some(f) = arg.strip_prefix('+') {
            if format.is_some() {
                let _ = ctx.vfs().write(task, 2, b"date: extra operand\n");
                return Step::Exit(2);
            }
            format = Some(String::from(f));
        } else if arg.starts_with('-') && arg != "-" {
            let msg = alloc::format!("date: invalid option -- '{}'\n", arg);
            let _ = ctx.vfs().write(task, 2, msg.as_bytes());
            return Step::Exit(2);
        } else {
            let msg = alloc::format!("date: setting the date is not supported: '{}'\n", arg);
            let _ = ctx.vfs().write(task, 2, msg.as_bytes());
            return Step::Exit(2);
        }
    }
    let now = ctx.pm.wall_secs();
    if now == 0 {
        let _ = ctx.vfs().write(task, 2, b"date: no trusted clock\n");
        return Step::Exit(1);
    }
    let fmt = format.unwrap_or_else(|| String::from("%a %b %e %H:%M:%S UTC %Y"));
    let out = format_date(now, &fmt);
    if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
        return Step::Exit(1);
    }
    Step::Exit(0)
}

/// Expand a strftime-style format for `secs` Unix seconds in UTC. Unknown
/// conversions are emitted literally (the '%' and the character after it).
fn format_date(secs: u64, fmt: &str) -> String {
    let days = (secs / 86400) as i64;
    let rem = secs % 86400;
    let (y, m, d) = civil_from_days(days);
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;
    let wday = ((days + 4).rem_euclid(7)) as usize; // 1970-01-01 was Thursday
    let yday = day_of_year(y, m, d);
    let mut out = String::new();
    let mut chars = fmt.chars();
    while let Some(c) = chars.next() {
        if c != '%' {
            out.push(c);
            continue;
        }
        let Some(k) = chars.next() else {
            out.push('%');
            break;
        };
        match k {
            'Y' => out.push_str(&alloc::format!("{:04}", y)),
            'y' => out.push_str(&alloc::format!("{:02}", y.rem_euclid(100))),
            'C' => out.push_str(&alloc::format!("{:02}", y.div_euclid(100))),
            'm' => out.push_str(&alloc::format!("{:02}", m)),
            'd' => out.push_str(&alloc::format!("{:02}", d)),
            'e' => out.push_str(&alloc::format!("{:2}", d)),
            'H' => out.push_str(&alloc::format!("{:02}", hour)),
            'k' => out.push_str(&alloc::format!("{:2}", hour)),
            'I' => {
                let h12 = match hour % 12 {
                    0 => 12,
                    h => h,
                };
                out.push_str(&alloc::format!("{:02}", h12));
            }
            'l' => {
                let h12 = match hour % 12 {
                    0 => 12,
                    h => h,
                };
                out.push_str(&alloc::format!("{:2}", h12));
            }
            'M' => out.push_str(&alloc::format!("{:02}", min)),
            'S' => out.push_str(&alloc::format!("{:02}", sec)),
            's' => out.push_str(&alloc::format!("{}", secs)),
            'a' => out.push_str(WEEKDAYS_SHORT[wday]),
            'A' => out.push_str(WEEKDAYS_LONG[wday]),
            'b' | 'h' => out.push_str(MONTHS_SHORT[(m - 1) as usize]),
            'B' => out.push_str(MONTHS_LONG[(m - 1) as usize]),
            'p' => out.push_str(if hour < 12 { "AM" } else { "PM" }),
            'j' => out.push_str(&alloc::format!("{:03}", yday)),
            'u' => out.push_str(&alloc::format!("{}", if wday == 0 { 7 } else { wday })),
            'w' => out.push_str(&alloc::format!("{}", wday)),
            'F' => out.push_str(&alloc::format!("{:04}-{:02}-{:02}", y, m, d)),
            'T' => out.push_str(&alloc::format!("{:02}:{:02}:{:02}", hour, min, sec)),
            'R' => out.push_str(&alloc::format!("{:02}:{:02}", hour, min)),
            'Z' => out.push_str("UTC"),
            '%' => out.push('%'),
            'n' => out.push('\n'),
            't' => out.push('\t'),
            other => {
                out.push('%');
                out.push(other);
            }
        }
    }
    out.push('\n');
    out
}

// ─── ps, stat, realpath, mktemp, yes, cmp, clear ───────────────────────

/// `ps`: one row per task: pid, state letter (R runnable, S blocked,
/// Z zombie), and the task name. Order is task id, so the output is stable.
pub fn ps<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let mut out = String::from("  PID STATE COMMAND\n");
    for id in ctx.pm.task_ids() {
        let st = match ctx.pm.state(id) {
            Some(TaskState::Runnable) => "R",
            Some(TaskState::Blocked(_)) => "S",
            Some(TaskState::Exited(_)) => "Z",
            None => "?",
        };
        let name = ctx.pm.task_name(id);
        out.push_str(&alloc::format!("{:>5} {:<5} {}\n", id, st, name));
    }
    if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
        return Step::Exit(1);
    }
    Step::Exit(0)
}

/// `stat FILE...`: prints size, type, mode, owner and mtime for each file.
pub fn stat_applet<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    if args.len() < 2 {
        let _ = ctx.vfs().write(task, 2, b"stat: missing operand\n");
        return Step::Exit(1);
    }
    let mut status = 0;
    for path in &args[1..] {
        match ctx.vfs().stat(task, path) {
            Ok(st) => {
                let kind = match st.ty {
                    FileType::File => "file",
                    FileType::Dir => "dir",
                    FileType::Fifo => "fifo",
                    FileType::Char => "char",
                };
                let line = alloc::format!(
                    "  File: {}\n  Size: {}  Type: {}  Mode: {:04o}  Uid: {}  Gid: {}  Mtime: {}\n",
                    path, st.size, kind, st.mode & 0o7777, st.uid, st.gid, st.mtime
                );
                if ctx.vfs().write(task, 1, line.as_bytes()).is_err() {
                    return Step::Exit(1);
                }
            }
            Err(e) => {
                report_err(ctx, "stat", path, e);
                status = 1;
            }
        }
    }
    Step::Exit(status)
}

/// Lexical path normalisation for `realpath`: join with cwd when relative,
/// drop `.` and empty parts, and let `..` pop the previous part.
fn normalize_path(cwd: &str, p: &str) -> String {
    let full = if p.starts_with('/') {
        String::from(p)
    } else {
        alloc::format!("{}/{}", cwd, p)
    };
    let mut parts: Vec<&str> = Vec::new();
    for seg in full.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            s => parts.push(s),
        }
    }
    let mut out = String::new();
    for s in parts {
        out.push('/');
        out.push_str(s);
    }
    if out.is_empty() {
        out.push('/');
    }
    out
}

/// `realpath PATH...`: prints the absolute, normalised form of each path.
/// This is lexical: it does not check that the path exists.
pub fn realpath<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    if args.len() < 2 {
        let _ = ctx.vfs().write(task, 2, b"realpath: missing operand\n");
        return Step::Exit(1);
    }
    let cwd = ctx.getcwd().unwrap_or("/").to_string();
    let mut out = String::new();
    for p in &args[1..] {
        out.push_str(&normalize_path(&cwd, p));
        out.push('\n');
    }
    if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
        return Step::Exit(1);
    }
    Step::Exit(0)
}

/// `mktemp [TEMPLATE]`: creates a new empty file and prints its name. The
/// TEMPLATE must end in at least three X's (default /tmp/tmp.XXXXXX); the
/// trailing X run is replaced with hex digits from the pid and attempt, and
/// the file is created with O_EXCL so an existing name is never reused.
pub fn mktemp<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    if args.len() > 2 {
        let _ = ctx.vfs().write(task, 2, b"mktemp: too many arguments\n");
        return Step::Exit(1);
    }
    let tmpl = args
        .get(1)
        .cloned()
        .unwrap_or_else(|| String::from("/tmp/tmp.XXXXXX"));
    let xs = tmpl.chars().rev().take_while(|&c| c == 'X').count();
    if xs < 3 {
        let msg = alloc::format!("mktemp: too few X's in template '{}'\n", tmpl);
        let _ = ctx.vfs().write(task, 2, msg.as_bytes());
        return Step::Exit(1);
    }
    let prefix = &tmpl[..tmpl.len() - xs];
    let pid = ctx.getpid() as u64;
    for attempt in 0..100u64 {
        let mut suffix = alloc::format!("{:0width$x}", (pid << 16) | attempt, width = xs);
        if suffix.len() > xs {
            suffix = suffix[suffix.len() - xs..].to_string();
        }
        let candidate = alloc::format!("{}{}", prefix, suffix);
        match ctx.vfs().open(task, &candidate, O_CREAT | O_EXCL | O_WRONLY, 0o600) {
            Ok(fd) => {
                ctx.vfs().close(task, fd).ok();
                let line = alloc::format!("{}\n", candidate);
                if ctx.vfs().write(task, 1, line.as_bytes()).is_err() {
                    return Step::Exit(1);
                }
                return Step::Exit(0);
            }
            Err(Errno::EExist) => continue,
            Err(e) => {
                report_err(ctx, "mktemp", &candidate, e);
                return Step::Exit(1);
            }
        }
    }
    let _ = ctx.vfs().write(task, 2, b"mktemp: failed to create file\n");
    Step::Exit(1)
}

/// `yes [STRING]`: writes STRING (default `y`) in lines forever, parking
/// when the output blocks. In a pipeline the reader closes its end and this
/// exits with status 1 on the write error.
pub fn yes<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    loop {
        if ctx.data.is_empty() {
            let mut line = ctx
                .argv()
                .get(1)
                .cloned()
                .unwrap_or_else(|| String::from("y"));
            line.push('\n');
            ctx.data.extend_from_slice(line.as_bytes());
        }
        let pending = ctx.data.clone();
        match ctx.write_blocking(1, &pending) {
            WriteBlock::Data(k) => {
                if k == 0 {
                    return Step::Exit(1);
                }
                ctx.data.drain(..k);
            }
            // write_blocking registers the writable wait before answering
            // WouldBlock, so parking here is always woken when space frees
            // or the reader closes (the next write then fails EPIPE).
            WriteBlock::WouldBlock => return Step::Blocked(BlockReason::Writable(1)),
            WriteBlock::Err(_) => return Step::Exit(1),
        }
    }
}

/// Read a whole file through the VFS (used by `cmp`).
fn read_whole_file<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    task: u32,
    path: &str,
) -> Result<Vec<u8>, Errno> {
    let fd = ctx.vfs().open(task, path, O_RDONLY, 0)?;
    let mut out = Vec::new();
    let mut buf = [0u8; 256];
    loop {
        match ctx.vfs().read(task, fd, &mut buf) {
            Ok(0) => break,
            Ok(n) => out.extend_from_slice(&buf[..n]),
            Err(e) => {
                ctx.vfs().close(task, fd).ok();
                return Err(e);
            }
        }
    }
    ctx.vfs().close(task, fd).ok();
    Ok(out)
}

/// `cmp FILE1 FILE2`: compares two files byte by byte. Prints nothing and
/// exits 0 when they are equal; on a difference prints the first differing
/// byte and line and exits 1. A missing operand or unreadable file exits 2.
pub fn cmp<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    if args.len() < 3 {
        let _ = ctx.vfs().write(task, 2, b"cmp: missing operand\n");
        return Step::Exit(2);
    }
    if args.len() > 3 {
        let _ = ctx.vfs().write(task, 2, b"cmp: extra operand\n");
        return Step::Exit(2);
    }
    let a = match read_whole_file(ctx, task, &args[1]) {
        Ok(v) => v,
        Err(e) => {
            report_err(ctx, "cmp", &args[1], e);
            return Step::Exit(2);
        }
    };
    let b = match read_whole_file(ctx, task, &args[2]) {
        Ok(v) => v,
        Err(e) => {
            report_err(ctx, "cmp", &args[2], e);
            return Step::Exit(2);
        }
    };
    let n = a.len().min(b.len());
    let mut diff = None;
    for i in 0..n {
        if a[i] != b[i] {
            diff = Some(i);
            break;
        }
    }
    if diff.is_none() && a.len() != b.len() {
        diff = Some(n);
    }
    match diff {
        None => Step::Exit(0),
        Some(i) => {
            let line = a[..i.min(a.len())].iter().filter(|&&c| c == b'\n').count() + 1;
            let msg = alloc::format!(
                "{} {} differ: byte {}, line {}\n",
                args[1], args[2], i + 1, line
            );
            if ctx.vfs().write(task, 1, msg.as_bytes()).is_err() {
                return Step::Exit(2);
            }
            Step::Exit(1)
        }
    }
}

/// `clear`: asks the terminal to clear the screen and home the cursor.
pub fn clear<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.vfs().write(task, 1, b"\x1b[2J\x1b[H").is_err() {
        return Step::Exit(1);
    }
    Step::Exit(0)
}

/// `which NAME...`: prints how each NAME would run. A name with a slash is
/// printed when that file is readable; a bare name is looked up through
/// PATH first and then the registered applet table (applets like `ls` have
/// no script file on the rootfs, so their name is the answer). Exit 0 if
/// every NAME was found, 1 if any was not (nothing is printed for a miss).
pub fn which<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let args = ctx.argv().to_vec();
    if args.len() < 2 {
        let _ = ctx.vfs().write(task, 2, b"which: missing operand\n");
        return Step::Exit(1);
    }
    let path = ctx
        .get_env()
        .iter()
        .find(|(k, _)| k == "PATH")
        .map(|(_, v)| v.clone())
        .unwrap_or_else(|| String::from("/bin"));
    let mut all_found = true;
    let mut lines = String::new();
    for name in &args[1..] {
        if name.contains('/') {
            if let Ok(fd) = ctx.vfs().open(task, name, O_RDONLY, 0) {
                ctx.vfs().close(task, fd).ok();
                lines.push_str(name);
                lines.push('\n');
            } else {
                all_found = false;
            }
            continue;
        }
        let mut hit: Option<String> = None;
        for candidate in path_candidates(name, &path) {
            if let Ok(fd) = ctx.vfs().open(task, &candidate, O_RDONLY, 0) {
                ctx.vfs().close(task, fd).ok();
                hit = Some(candidate);
                break;
            }
        }
        if hit.is_none() && ctx.pm.has_applet(name) {
            hit = Some(name.clone());
        }
        match hit {
            Some(p) => {
                lines.push_str(&p);
                lines.push('\n');
            }
            None => all_found = false,
        }
    }
    if !lines.is_empty() && ctx.vfs().write(task, 1, lines.as_bytes()).is_err() {
        return Step::Exit(1);
    }
    Step::Exit(if all_found { 0 } else { 1 })
}

/// `caps`: kernel cap-table introspection (SYS_SLS_CAP_LIST = 297). The
/// kernel prints the live cap tables straight to serial; we note the
/// invocation on stdout so an interactive shell session shows it ran.
pub fn caps<K: Kernel, A: BufferAlloc>(_ctx: &mut Ctx<'_, K, A>) -> Step {
    unsafe { posix_serial_print(b"[caps] dumping cap tables\n".as_ptr(), 26) }
    // SYS_SLS_CAP_LIST (297): the kernel prints the live cap tables to
    // serial, then we return 0.
    unsafe { k_cap_list() }
    Step::Exit(0)
}

/// `sleep N`: park the calling task for N scheduler ticks.  The
/// scheduler's drain-wake loop decrements the counter each step and
/// requeues the task when it reaches zero.  This is a *cooperative*
/// delay — one tick per scheduler step, not wall-clock time.
///
/// State machine (driven by `ctx.data[0]`):
///   0 = first call → parse N, park for N ticks.
///   1 = woken after sleep → exit 0.
pub fn sleep<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    if ctx.data.is_empty() {
        let ticks: u32 = ctx.argv().get(1)
            .and_then(|s| s.parse().ok())
            .unwrap_or(1);
        ctx.data.push(1); // mark: "about to sleep"
        ctx.sleep(ticks)
    } else {
        Step::Exit(0)
    }
}

/// `timeout` applet: run a command with a deadline. Usage:
///   timeout TICKS CMD [ARGS...]
/// Forks CMD as a child, parks with WaitChildTimeout, and returns 124
/// if the deadline expires before the child exits.  On normal child
/// exit, returns the child's exit code.
///
/// Data layout:
///   Child marker:  [CHILD, cmd_len(1), cmd..., 0, arg..., 0, ...]
///   Parent wait:   [PARENT, child_id(4 LE)]
pub fn timeout<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    const PARENT: u8 = 1;
    const CHILD: u8 = 2;

    // Child: data starts with CHILD marker — exec the command.
    if !ctx.data.is_empty() && ctx.data[0] == CHILD {
        let p = 1;
        let cmd_end = ctx.data[p..].iter().position(|&b| b == 0).unwrap_or(0);
        let cmd = match core::str::from_utf8(&ctx.data[p..p + cmd_end]) {
            Ok(s) => s.to_string(),
            Err(_) => return Step::Exit(127),
        };
        let mut argv: alloc::vec::Vec<String> = alloc::vec::Vec::new();
        argv.push(cmd.clone());
        let mut q = p + cmd_end + 1;
        while q < ctx.data.len() {
            let end = ctx.data[q..].iter().position(|&b| b == 0).unwrap_or(ctx.data.len() - q);
            if let Ok(s) = core::str::from_utf8(&ctx.data[q..q + end]) {
                argv.push(s.to_string());
            }
            q += end + 1;
        }
        // Resolve through PATH.
        let task = ctx.task;
        let path_val = {
            let env = ctx.get_env();
            env.iter().find(|(k, _)| k == "PATH")
                .map(|(_, v)| v.clone())
                .unwrap_or_else(|| "/bin".into())
        };
        let resolved = resolve_path(&mut ctx.vfs(), task, &cmd, &path_val);
        let argv_refs: alloc::vec::Vec<&str> = argv.iter().map(|s| s.as_str()).collect();
        let _ = ctx.exec(&resolved, &argv_refs);
        return Step::Yield;
    }

    // Parent woken from WaitChildTimeout — check outcome.
    if !ctx.data.is_empty() && ctx.data[0] == PARENT {
        let timed_out = ctx.check_wait_timeout();
        let child_id = u32::from_le_bytes([
            ctx.data[1], ctx.data[2], ctx.data[3], ctx.data[4],
        ]);
        if timed_out {
            ctx.kill(child_id, aerosls_procmgr::SIGTERM).ok();
            return Step::Exit(124);
        }
        return match ctx.wait(child_id) {
            aerosls_procmgr::WaitOutcome::Reaped(code) => Step::Exit(code),
            _ => Step::Exit(0),
        };
    }

    // Phase 0: parse args, build child data, fork, park with timeout.
    let ticks: u32 = ctx.argv().get(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let cmd = match ctx.argv().get(2) {
        Some(c) => c.clone(),
        None => return Step::Exit(124),
    };
    let extra: alloc::vec::Vec<String> = ctx.argv()[3..].iter().cloned().collect();

    // Build child snapshot: [CHILD, cmd, \0, arg1, \0, arg2, \0, ...]
    ctx.data.clear();
    ctx.data.push(CHILD);
    ctx.data.extend_from_slice(cmd.as_bytes());
    ctx.data.push(0);
    for a in &extra {
        ctx.data.extend_from_slice(a.as_bytes());
        ctx.data.push(0);
    }

    let child = match ctx.fork() {
        Ok(c) => c,
        Err(_) => return Step::Exit(127),
    };

    // Parent: restore wait data and park.
    ctx.data.clear();
    ctx.data.push(PARENT);
    ctx.data.extend_from_slice(&child.to_le_bytes());
    if ticks == 0 {
        match ctx.wait(child) {
            aerosls_procmgr::WaitOutcome::Reaped(code) => Step::Exit(code),
            aerosls_procmgr::WaitOutcome::Blocked => {
                ctx.block(aerosls_procmgr::BlockReason::WaitingChild(child))
            }
            _ => Step::Exit(127),
        }
    } else {
        ctx.wait_timeout(child, ticks)
    }
}

/// Append a length-prefixed env region to `data`: `[n, (name_len, name,
/// val_len, val)...]` — the shell's variable table (see `sh`). Accepts
/// either `(&str, &str)` or `(String, String)` pairs.
fn env_push<S: AsRef<str>>(data: &mut Vec<u8>, entries: &[(S, S)]) {
    data.push(entries.len() as u8);
    for (k, v) in entries {
        let (k, v) = (k.as_ref(), v.as_ref());
        data.push(k.len() as u8);
        data.extend_from_slice(k.as_bytes());
        data.push(v.len() as u8);
        data.extend_from_slice(v.as_bytes());
    }
}

/// The index just past the env region starting at `start` — where the
/// input queue begins. A malformed or truncated region is treated as
/// consuming the rest of the data (defensive; the shell never builds one).
fn env_end(data: &[u8], start: usize) -> usize {
    let Some(&n) = data.get(start) else {
        return data.len();
    };
    let mut p = start + 1;
    for _ in 0..n {
        let Some(&nl) = data.get(p) else {
            return data.len();
        };
        p += 1 + nl as usize;
        let Some(&vl) = data.get(p) else {
            return data.len();
        };
        p += 1 + vl as usize;
    }
    p
}

/// Decode the env region starting at `start` into name/value pairs (a
/// malformed region yields what was decodable).
fn env_pairs(data: &[u8], start: usize) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let Some(&n) = data.get(start) else {
        return out;
    };
    let mut p = start + 1;
    for _ in 0..n {
        let Some(&nl) = data.get(p) else {
            break;
        };
        let nl = nl as usize;
        let Some(name) = data
            .get(p + 1..p + 1 + nl)
            .and_then(|b| core::str::from_utf8(b).ok())
        else {
            break;
        };
        p += 1 + nl;
        let Some(&vl) = data.get(p) else {
            break;
        };
        let vl = vl as usize;
        let Some(val) = data
            .get(p + 1..p + 1 + vl)
            .and_then(|b| core::str::from_utf8(b).ok())
        else {
            break;
        };
        p += 1 + vl;
        out.push((name.to_string(), val.to_string()));
    }
    out
}

/// Upsert a variable in an env pair list: replace in place (keeping the
/// region order) or append a new entry.
fn set_var(env: &mut Vec<(String, String)>, name: String, value: String) {
    match env.iter_mut().find(|(k, _)| *k == name) {
        Some(slot) => slot.1 = value,
        None => env.push((name, value)),
    }
}

/// A valid shell variable name: letters, digits and `_`, starting with a
/// letter or `_` (the same rule the tokenizer's `$NAME` expansion uses).
fn valid_name(name: &str) -> bool {
    let mut cs = name.chars();
    match cs.next() {
        Some(c) if c.is_ascii_alphabetic() || c == '_' => {}
        _ => return false,
    }
    cs.all(|c| c.is_ascii_alphanumeric() || c == '_')
}

/// The shell's builtin command names, in the order `help` prints them.
/// `exit` is handled before `is_builtin` in `run_line`; `fg` has its own
/// branch there because it blocks on the child.
const BUILTIN_NAMES: &[&str] = &[
    "bg", "cd", "exit", "export", "fg", "help", "jobs", "kill", "pwd", "setenv", "unset", "unsetenv",
];

/// A command the shell runs itself instead of forking: builtins mutate
/// the shell's persistent env region, so they must execute in the shell
/// task. v1: recognized only as the bare name (no `/`), standalone
/// (no pipeline) — see `run_line`.
fn is_builtin(name: &str) -> bool {
    BUILTIN_NAMES.contains(&name)
}

/// Apply a stage's `<` / `>` redirects at fd 0 / fd 1. Returns false on
/// failure — the caller picks the exit status (127 for a program child,
/// 2 for a builtin).
fn apply_redirects<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>, stage: &Stage) -> bool {
    let task = ctx.task;
    if let Some(path) = &stage.out_redir {
        let fd = match ctx.vfs().open(task, path, O_CREAT | O_WRONLY | O_TRUNC, 0o644) {
            Ok(fd) => fd,
            Err(_) => return false,
        };
        if ctx.vfs().dup2(task, fd, 1).is_err() {
            return false;
        }
        ctx.vfs().close(task, fd).ok();
    }
    if let Some(path) = &stage.in_redir {
        let fd = match ctx.vfs().open(task, path, O_RDONLY, 0) {
            Ok(fd) => fd,
            Err(_) => return false,
        };
        if ctx.vfs().dup2(task, fd, 0).is_err() {
            return false;
        }
        ctx.vfs().close(task, fd).ok();
    }
    true
}

/// `sh`: the minimal interactive shell. Data layout: `data[0]` = phase,
/// `data[1]` = last exit status (`$?`), `data[2..]` = the env region
/// (length-prefixed name/value list — `env_end` finds where it ends), and
/// after that the input batch queue (unconsumed console bytes, possibly
/// several lines). Phase 0 prints the prompt (initializing the default
/// environment: `PATH=/bin`, `HOME=/root`), phase 1 consumes a complete
/// buffered line or reads more console input (parking on an empty console
/// via `read_blocking`), phase 2 runs the first buffered line, phase 3
/// reaps the pipeline's children in order — the env region and the queued
/// remainder survive all of it (rebuilt after the wait state), so a
/// multi-line read runs line by line with a single prompt around the
/// batch and `$VAR` expansion keeps working. A pipeline child's fork
/// snapshot carries `[2, status, stage, n_stages, nfd, pipes..., in_len,
/// in..., out_len, out..., prog_len, prog..., n_args, (arg_len,
/// arg...)..., queue, FORK_MARKER]` — argv is already expanded and the
/// program resolved on the parent side, so the child needs no env — see
/// `sh_child`.

// ── job table helpers ────────────────────────────────────────────────────

/// Job states stored in the shell's data buffer.
const _JOB_RUNNING: u8 = 0;

/// The job table lives in the shell's data buffer between the env region
/// and the queue: `[phase, status, env..., n_jobs, job_entries..., queue...]`
/// Each job entry: `[child_id(4 LE), cmd_len(1), cmd_bytes...]`
/// (state is always RUNNING — Done jobs are removed immediately).

/// Offset of the job-count byte (just past the env region).
fn job_count_off(data: &[u8]) -> usize {
    env_end(data, 2)
}

/// Return the byte offset where the queue starts (past env + job table).
fn queue_start(data: &[u8]) -> usize {
    let off = job_count_off(data);
    if off >= data.len() {
        return off;
    }
    let n = data[off] as usize;
    let mut p = off + 1;
    for _ in 0..n {
        if p + 5 > data.len() {
            return data.len();
        }
        p += 4; // child_id
        let cmd_len = data[p] as usize;
        p += 1;
        if p + cmd_len > data.len() {
            return data.len();
        }
        p += cmd_len;
    }
    p
}

/// Parse the job table. Returns `(n_jobs, entries)` where each entry is
/// `(child_id, command_string)`.
fn jobs_decode(data: &[u8]) -> (usize, alloc::vec::Vec<(u32, alloc::string::String)>) {
    let off = job_count_off(data);
    if off >= data.len() {
        return (0, alloc::vec::Vec::new());
    }
    let n = data[off] as usize;
    let mut p = off + 1;
    let mut entries = alloc::vec::Vec::new();
    for _ in 0..n {
        if p + 5 > data.len() {
            break;
        }
        let child_id = u32::from_le_bytes([
            data[p], data[p + 1], data[p + 2], data[p + 3],
        ]);
        p += 4;
        let cmd_len = data[p] as usize;
        p += 1;
        if p + cmd_len > data.len() {
            break;
        }
        let cmd = core::str::from_utf8(&data[p..p + cmd_len])
            .unwrap_or("?")
            .to_string();
        p += cmd_len;
        entries.push((child_id, cmd));
    }
    (n, entries)
}

/// Rebuild the job-table portion of the data buffer. Keeps the env
/// region and queue intact, replacing only count + entries.
fn jobs_encode(data: &mut alloc::vec::Vec<u8>, entries: &[(u32, &str)]) {
    let off = job_count_off(data);
    let qstart = queue_start(data);
    let queue = data[qstart..].to_vec();
    data.truncate(off);
    data.push(entries.len() as u8);
    for (id, cmd) in entries {
        data.extend_from_slice(&id.to_le_bytes());
        data.push(cmd.len() as u8);
        data.extend_from_slice(cmd.as_bytes());
    }
    data.extend_from_slice(&queue);
}

/// Add a background job to the table. Returns the 1-based job number.
fn jobs_add(data: &mut alloc::vec::Vec<u8>, child_id: u32, cmd: &str) -> u8 {
    let (_n, mut entries) = jobs_decode(data);
    entries.push((child_id, cmd.to_string()));
    let num = entries.len() as u8;
    let refs: alloc::vec::Vec<(u32, &str)> = entries
        .iter()
        .map(|(id, c)| (*id, c.as_str()))
        .collect();
    jobs_encode(data, &refs);
    num
}

/// The shell's prompt: `root@aerosls:<cwd># `, with `/root` shown as `~`.
fn sh_prompt<K: Kernel, A: BufferAlloc>(ctx: &Ctx<'_, K, A>) -> String {
    let cwd = ctx.getcwd().unwrap_or("/");
    if cwd == "/root" {
        return String::from("root@aerosls:~# ");
    }
    if let Some(rest) = cwd.strip_prefix("/root/") {
        return alloc::format!("root@aerosls:~/{}# ", rest);
    }
    alloc::format!("root@aerosls:{}# ", cwd)
}

pub fn sh<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    if ctx.data.is_empty() {
        // Default environment: PATH=/bin (the default search path for
        // bare command names) and HOME=/root, encoded as the env region.
        ctx.data.extend_from_slice(&[0, 0]); // phase, last status
        env_push(&mut ctx.data, &[("PATH", "/bin"), ("HOME", "/root")]);
        // Empty job table: n_jobs = 0 (the byte after the env region).
        ctx.data.push(0);
        ctx.set_env(alloc::vec![("PATH".into(), "/bin".into()), ("HOME".into(), "/root".into())]);
        return Step::Yield;
    }
    if is_child(&ctx.data) {
        return sh_child(ctx);
    }
    if let Some(sig) = ctx.check_signal() {
        if sig == SIGINT {
            // SIGINT kills only the foreground pipeline, not background jobs.
            if ctx.data[0] == 3 {
                ctx.kill_group_fg(SIGINT);
            }
            let env_end_off = env_end(&ctx.data, 2);
            let env_reg = ctx.data[2..env_end_off].to_vec();
            let (_nj, job_entries) = jobs_decode(&ctx.data);
            let status = signal_exit_code(SIGINT) as u8;
            ctx.data.clear();
            ctx.data.push(0);
            ctx.data.push(status);
            ctx.data.extend_from_slice(&env_reg);
            let refs: alloc::vec::Vec<(u32, &str)> = job_entries
                .iter()
                .map(|(id, c)| (*id, c.as_str()))
                .collect();
            jobs_encode(&mut ctx.data, &refs);
            return Step::Yield;
        }
        if sig == SIGTSTP {
            // SIGTSTP stops only the foreground pipeline.
            if ctx.data[0] == 3 {
                ctx.kill_group_fg(SIGTSTP);
            }
            // Re-prompt without changing $?.
            let env_end_off = env_end(&ctx.data, 2);
            let env_reg = ctx.data[2..env_end_off].to_vec();
            let (_nj, job_entries) = jobs_decode(&ctx.data);
            let status = ctx.data[1];
            ctx.data.clear();
            ctx.data.push(0);
            ctx.data.push(status);
            ctx.data.extend_from_slice(&env_reg);
            let refs: alloc::vec::Vec<(u32, &str)> = job_entries
                .iter()
                .map(|(id, c)| (*id, c.as_str()))
                .collect();
            jobs_encode(&mut ctx.data, &refs);
            return Step::Yield;
        }
        return Step::Exit(signal_exit_code(sig));
    }
    match ctx.data[0] {
        0 => {
            // Before prompting, check background jobs and print Done messages.
            let done_jobs = {
                let (n, entries) = jobs_decode(&ctx.data);
                let mut done = alloc::vec::Vec::new();
                let mut keep = alloc::vec::Vec::new();
                for (child_id, cmd) in entries {
                    match ctx.waitpid(child_id, aerosls_procmgr::WNOHANG) {
                        aerosls_procmgr::WaitOutcome::Reaped(_code) => {
                            done.push(cmd);
                        }
                        _ => {
                            keep.push((child_id, cmd));
                        }
                    }
                }
                if keep.len() < n {
                    let refs: alloc::vec::Vec<(u32, &str)> = keep
                        .iter()
                        .map(|(id, c)| (*id, c.as_str()))
                        .collect();
                    let status = ctx.data[1];
                    let q = queue_start(&ctx.data);
                    let env_off = env_end(&ctx.data, 2);
                    let env_reg = ctx.data[2..env_off].to_vec();
                    let queue = ctx.data[q..].to_vec();
                    ctx.data.clear();
                    ctx.data.push(0);
                    ctx.data.push(status);
                    ctx.data.extend_from_slice(&env_reg);
                    jobs_encode(&mut ctx.data, &refs);
                    ctx.data.extend_from_slice(&queue);
                }
                done
            };
            for cmd in &done_jobs {
                let msg = alloc::format!("[done] {}\n", cmd);
                ctx.vfs().write(task, 1, msg.as_bytes()).ok();
            }
            let prompt = sh_prompt(ctx);
            if ctx.vfs().write(task, 1, prompt.as_bytes()).is_err() {
                return Step::Exit(2);
            }
            ctx.data[0] = 1;
            Step::Yield
        }
        1 => {
            let qstart = queue_start(&ctx.data);
            // A buffered complete line runs without touching the console.
            if ctx.data[qstart..].contains(&b'\n') {
                ctx.data[0] = 2;
                return Step::Yield;
            }
            let mut buf = [0u8; 16];
            match ctx.read_blocking(0, &mut buf) {
                // EOF: run any partial buffered line, then exit.
                ReadBlock::Data(0) => {
                    if ctx.data.len() > qstart {
                        ctx.data[0] = 2;
                        Step::Yield
                    } else {
                        Step::Exit(0)
                    }
                }
                ReadBlock::Data(n) => {
                    // Scan for Ctrl-C (\x03) in the console input. If
                    // found, discard the partial line, send SIGINT to
                    // the process group, and re-prompt.
                    let chunk = &buf[..n];
                    if chunk.contains(&0x03) {
                        // Ctrl-C: kill only the foreground pipeline.
                        ctx.kill_group_fg(SIGINT);
                        ctx.data.truncate(qstart);
                        ctx.data[0] = 0; // re-prompt
                        return Step::Yield;
                    }
                    if chunk.contains(&0x1a) {
                        // Ctrl-Z: stop only the foreground pipeline.
                        ctx.kill_group_fg(SIGTSTP);
                        ctx.data.truncate(qstart);
                        ctx.data[0] = 0; // re-prompt
                        return Step::Yield;
                    }
                    ctx.data.extend_from_slice(chunk);
                    if ctx.data[qstart..].contains(&b'\n') {
                        ctx.data[0] = 2;
                    }
                    Step::Yield
                }
                ReadBlock::WouldBlock => Step::Blocked(BlockReason::Readable(0)),
                ReadBlock::Err(_) => Step::Exit(2),
            }
        }
        2 => run_line(ctx),
        3 => reap_next(ctx),
        FG_WAIT => {
            // Wakeup from fg wait — check if it was a timeout.
            let timed_out = ctx.check_wait_timeout();
            let child_id = u32::from_le_bytes([
                ctx.data[2], ctx.data[3], ctx.data[4], ctx.data[5],
            ]);
            let env_end_off = env_end(&ctx.data, 6);
            let env_region = ctx.data[6..env_end_off].to_vec();
            // FG_WAIT layout: [FG_WAIT(1), status(1), child_id(4),
            // env..., job_table..., queue...].  queue_start() assumes
            // env at offset 2, but here it starts at 6.  Compute qstart
            // by parsing the job table starting at env_end_off.
            let qstart = {
                let off = env_end_off;
                if off >= ctx.data.len() {
                    ctx.data.len()
                } else {
                    let n_jobs = ctx.data[off] as usize;
                    let mut p = off + 1;
                    for _ in 0..n_jobs {
                        if p + 5 > ctx.data.len() { break; }
                        p += 4; // child_id
                        let cmd_len = ctx.data[p] as usize;
                        p += 1;
                        if p + cmd_len > ctx.data.len() { break; }
                        p += cmd_len;
                    }
                    p
                }
            };
            let queue = ctx.data[qstart..].to_vec();
            let code = if timed_out {
                124 // timeout exit code (like timeout(1))
            } else {
                match ctx.wait(child_id) {
                    WaitOutcome::Reaped(c) => c as u8,
                    _ => 0,
                }
            };
            ctx.data.clear();
            ctx.data.push(if queue.is_empty() { 0 } else { 1 });
            ctx.data.push(code);
            ctx.data.extend_from_slice(&env_region);
            let (_nj, job_entries) = jobs_decode(&ctx.data);
            let refs: alloc::vec::Vec<(u32, &str)> = job_entries
                .iter()
                .map(|(id, c)| (*id, c.as_str()))
                .collect();
            jobs_encode(&mut ctx.data, &refs);
            ctx.data.extend_from_slice(&queue);
            Step::Yield
        }
        _ => Step::Exit(2),
    }
}

/// Phase 2: run the first complete line of the buffered batch. A
/// standalone `export`/`setenv` command is intercepted as a builtin and
/// runs in the shell task (it mutates the env region); anything else
/// forks one child per pipeline stage. The queued remainder is appended
/// after every fork snapshot and the wait state, so multi-line input
/// runs line by line and nothing is dropped. See `sh_child` for the
/// fork-snapshot layout.
fn run_line<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let status = ctx.data[1];
    // The env region sits between phase/status and the job table; the
    // queue (unconsumed lines) starts after the job table.
    let env_end_off = env_end(&ctx.data, 2);
    let env_region = ctx.data[2..env_end_off].to_vec();
    let qstart = queue_start(&ctx.data);
    let nl = ctx.data[qstart..].iter().position(|&b| b == b'\n');
    let (line, remainder) = match nl {
        Some(i) => (ctx.data[qstart..qstart + i].to_vec(), ctx.data[qstart + i + 1..].to_vec()),
        None => (ctx.data[qstart..].to_vec(), Vec::new()),
    };
    let line_raw = match core::str::from_utf8(&line) {
        Ok(s) => s.trim(),
        Err(_) => "", // garbage: drop the line like a comment
    };
    let mut remainder: Vec<u8> = remainder;
    // A continuation line queued after `&&` or `||` carries a guard
    // prefix. Run it only if the previous command's status matches.
    let (guard, body) = if let Some(r) = line_raw.strip_prefix("\u{1}&&") {
        (Some(CtrlOp::And), r.trim_start())
    } else if let Some(r) = line_raw.strip_prefix("\u{1}||") {
        (Some(CtrlOp::Or), r.trim_start())
    } else {
        (None, line_raw)
    };
    let skip = match guard {
        Some(CtrlOp::And) => status != 0,
        Some(CtrlOp::Or) => status == 0,
        _ => false,
    };
    // Split on the first unquoted control operator (`;`, `&&`, `||`, or
    // a single `&`). The rest becomes the next queued line, guarded for
    // `&&` / `||`, or plain for `;` / `&`.
    let (cmd_line, op, cont) = split_ctrl_line(body);
    if let Some(c) = cont {
        let mut new_remainder = Vec::with_capacity(c.len() + 1 + remainder.len());
        new_remainder.extend_from_slice(c.as_bytes());
        new_remainder.push(b'\n');
        new_remainder.extend_from_slice(&remainder);
        remainder = new_remainder;
    }
    let has_amp = op == Some(CtrlOp::Bg) && !skip;
    let env = env_pairs(&ctx.data, 2);
    let mut stages: Vec<Stage> = if skip {
        Vec::new()
    } else {
        parse_line(&cmd_line, status, &env)
    };
    // The control splitter stripped the `&` before parse_line, so the
    // stage wasn't marked as background. Fix that now.
    if has_amp {
        if let Some(last) = stages.last_mut() {
            last.background = true;
        }
    }
    if stages.is_empty() {
        // Blank or comment line: drop it; re-prompt only if the batch is
        // drained, otherwise continue straight to the next buffered line.
        // The env region and job table survive the rebuild.
        let (_nj, job_entries) = jobs_decode(&ctx.data);
        ctx.data.clear();
        ctx.data.push(if remainder.is_empty() { 0 } else { 1 });
        ctx.data.push(status);
        ctx.data.extend_from_slice(&env_region);
        let refs: alloc::vec::Vec<(u32, &str)> = job_entries
            .iter()
            .map(|(id, c)| (*id, c.as_str()))
            .collect();
        jobs_encode(&mut ctx.data, &refs);
        ctx.data.extend_from_slice(&remainder);
        return Step::Yield;
    }
    // A standalone line with no command word: leading assignments persist
    // in the shell (POSIX); a builtin (export/setenv/unset/unsetenv) runs
    // in the shell itself — both mutate the env region, so neither can be
    // a forked child. In a pipeline they resolve as a program and fail
    // 127 like any unknown command.
    if stages.len() == 1 {
        let st = &stages[0];
        if st.argv.is_empty() && !st.assigns.is_empty() {
            return assign_line(ctx, st, &remainder, &env);
        }
        if !st.argv.is_empty() && st.argv[0] == "exit" {
            // `exit [N]`: end the shell with status N, or the last status
            // when N is absent (POSIX). A non-numeric N prints the error
            // and exits 2, like sh.
            let code: i32 = match st.argv.get(1) {
                None => status as i32,
                Some(a) => match a.parse::<i32>() {
                    Ok(n) => n & 0xFF,
                    Err(_) => {
                        let _ = ctx.vfs().write(task, 1, b"exit: numeric argument required\n");
                        2
                    }
                },
            };
            return Step::Exit(code);
        }
        if !st.argv.is_empty() && is_builtin(&st.argv[0]) {
            // `fg` is handled specially because it blocks on the child.
            if st.argv[0] == "fg" {
                return do_fg(ctx, &st.argv[1..], &remainder, &env);
            }
            return run_builtin(ctx, st, &remainder, &env);
        }
    }
    // Inter-stage pipes; the fds land above stdio (0,1,2 = console).
    // Each end is marked cloexec so exec'd programs don't inherit stale
    // pipe fds — only the stage's own stdin/stdout remain open after
    // dup2 + close + exec.
    let mut pipes: Vec<u32> = Vec::new();
    for _ in 0..stages.len() - 1 {
        let (r, w) = match ctx.vfs().pipe(task) {
            Ok(p) => p,
            Err(_) => return Step::Exit(2),
        };
        ctx.set_cloexec(r, true).ok();
        ctx.set_cloexec(w, true).ok();
        pipes.push(r);
        pipes.push(w);
    }
    let nfd = (stages.len() - 1) * 2;
    // The search path for bare command names, from the shell's env
    // (v1 default /bin when unset).
    let path = env
        .iter()
        .find(|(k, _)| *k == "PATH")
        .map(|(_, v)| v.clone())
        .unwrap_or_else(|| "/bin".to_string());
    // Fork one child per stage; each snapshot carries its stage index, the
    // pipe fds, the `<` / `>` redirect targets (length-prefixed), the
    // program file resolved through PATH (length-prefixed — computed
    // here in the parent, which has the env), the argv (one
    // length-prefixed field per argument, so words containing spaces —
    // quoted or backslash-escaped — arrive at the child exactly as
    // parsed; the child stops before the queue), and the queued
    // remainder — see `sh_child`.
    // Extract the job table and its raw bytes before the forking loop
    // clears ctx.data with child snapshots.
    let (_nj, _job_entries) = jobs_decode(&ctx.data);
    let job_table_bytes_pre = {
        let off = job_count_off(&ctx.data);
        if off < ctx.data.len() {
            let n = ctx.data[off] as usize;
            let mut p = off + 1;
            for _ in 0..n {
                if p + 5 > ctx.data.len() { break; }
                p += 4;
                let cmd_len = ctx.data[p] as usize;
                p += 1;
                if p + cmd_len > ctx.data.len() { break; }
                p += cmd_len;
            }
            if p > ctx.data.len() { p = ctx.data.len(); }
            ctx.data[off..p].to_vec()
        } else {
            alloc::vec![0u8]
        }
    };
    let mut children: Vec<u32> = Vec::new();
    for (s, stage) in stages.iter().enumerate() {
        ctx.data.clear();
        ctx.data.push(2); // phase
        ctx.data.push(status);
        ctx.data.push(s as u8);
        ctx.data.push(stages.len() as u8);
        ctx.data.push(nfd as u8);
        for fd in &pipes {
            ctx.data.push(*fd as u8);
        }
        match &stage.in_redir {
            Some(p) => {
                ctx.data.push(p.len() as u8);
                ctx.data.extend_from_slice(p.as_bytes());
            }
            None => ctx.data.push(0),
        }
        match &stage.out_redir {
            Some(p) => {
                ctx.data.push(p.len() as u8);
                ctx.data.extend_from_slice(p.as_bytes());
            }
            None => ctx.data.push(0),
        }
        // A stage's assignments scope its own resolution: a leading
        // `PATH=/usr/bin cmd` searches /usr/bin for this command only
        // (the shell's PATH is untouched).
        let mut stage_path = path.clone();
        for (k, v) in &stage.assigns {
            if k == "PATH" {
                stage_path = v.clone();
            }
        }
        // An empty argv (assigns-only stage inside a pipeline) has no
        // program: resolve to nothing, the child exits 127.
        let prog = if stage.argv.is_empty() {
            String::new()
        } else {
            resolve_path(ctx.vfs(), task, &stage.argv[0], &stage_path)
        };
        ctx.data.push(prog.len() as u8);
        ctx.data.extend_from_slice(prog.as_bytes());
        ctx.data.push(stage.argv.len() as u8); // n_args
        for a in &stage.argv {
            ctx.data.push(a.len() as u8);
            ctx.data.extend_from_slice(a.as_bytes());
        }
        ctx.data.extend_from_slice(&remainder); // the queue survives forks
        match ctx.fork() {
            Ok(c) => children.push(c),
            Err(_) => return Step::Exit(2),
        }
    }
    // The shell's own pipe copies must go, or the readers never see EOF
    // (same rule as the cat | grep test's shell).
    for fd in &pipes {
        ctx.vfs().close(task, *fd).ok();
    }
    // Background: the last stage was `cmd &` — add the pipeline's
    // first child to the job table and return to the prompt without
    // waiting.
    let is_bg = stages.last().map(|s| s.background).unwrap_or(false);
    // Record the foreground pipeline children so Ctrl-C only kills
    // them (not background jobs).
    if !is_bg {
        let fg: alloc::collections::BTreeSet<u32> =
            children.iter().copied().collect();
        ctx.set_foreground(fg);
    }
    if is_bg {
        let cmd_str = stages
            .iter()
            .map(|s| s.argv.first().map(|a| a.as_str()).unwrap_or(""))
            .collect::<alloc::vec::Vec<_>>()
            .join(" | ");
        // Rebuild the data buffer: [phase, status, env..., existing
        // jobs..., new_job, queue...].
        let queue = remainder;
        ctx.data.clear();
        ctx.data.push(0); // phase: back to prompt
        ctx.data.push(status);
        ctx.data.extend_from_slice(&env_region);
        ctx.data.extend_from_slice(&job_table_bytes_pre);
        jobs_add(&mut ctx.data, children[0], &cmd_str);
        ctx.data.extend_from_slice(&queue);
        return Step::Yield;
    }
    // Wait state: [3, status, n, reaped, children (u32 LE each)..., env...,
    // n_jobs, job_entries..., remainder].
    ctx.data.clear();
    ctx.data.push(3);
    ctx.data.push(status);
    ctx.data.push(children.len() as u8);
    ctx.data.push(0); // reaped count
    for c in &children {
        ctx.data.extend_from_slice(&c.to_le_bytes());
    }
    ctx.data.extend_from_slice(&env_region);
    ctx.data.extend_from_slice(&job_table_bytes_pre);
    ctx.data.extend_from_slice(&remainder);
    let c = children[0];
    match ctx.wait(c) {
        WaitOutcome::Reaped(code) => {
            ctx.data[3] = 1;
            if children.len() == 1 {
                ctx.data[1] = code as u8;
            }
            Step::Yield
        }
        WaitOutcome::Blocked | WaitOutcome::Stopped(_) => Step::Blocked(BlockReason::WaitingChild(c)),
        WaitOutcome::NoSuchChild => Step::Exit(2),
    }
}

/// Phase 3: reap the pipeline's children in order; the last stage's status
/// becomes `$?`. When all are reaped, back to the prompt if the batch is
/// drained, else straight on to the next buffered line (no new prompt).
fn reap_next<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let n = ctx.data[2] as usize;
    let reaped = ctx.data[3] as usize;
    if reaped >= n {
        // All pipeline stages reaped — clear the foreground set so
        // Ctrl-C no longer targets these (now dead) children.
        ctx.clear_foreground();
        // Children ids sit at data[4..4+4n] (u32 LE); the env region,
        // job table, and queued remainder survive after them.
        let env_start = 4 + 4 * n;
        let env_end_off = env_end(&ctx.data, env_start);
        let env_region = ctx.data[env_start..env_end_off].to_vec();
        // Skip past the job table that follows the env to find the queue.
        let nj_byte = if env_end_off < ctx.data.len() {
            ctx.data[env_end_off]
        } else {
            0
        };
        let mut p = env_end_off + 1; // skip n_jobs byte
        for _ in 0..nj_byte as usize {
            if p + 5 > ctx.data.len() {
                p = ctx.data.len();
                break;
            }
            p += 4; // child_id
            let cmd_len = ctx.data[p] as usize;
            p += 1;
            if p + cmd_len > ctx.data.len() {
                p = ctx.data.len();
                break;
            }
            p += cmd_len;
        }
        if p > ctx.data.len() {
            p = ctx.data.len();
        }
        // Copy the raw job-table bytes (n_jobs + entries) before clearing.
        let job_table_bytes = if env_end_off <= p && p <= ctx.data.len() {
            ctx.data[env_end_off..p].to_vec()
        } else {
            alloc::vec![0u8] // empty job table
        };
        let queue = if p <= ctx.data.len() {
            ctx.data[p..].to_vec()
        } else {
            alloc::vec::Vec::new()
        };
        // Collect stopped children before clearing — they stay alive
        // in Blocked(Stopped) and need to be added to the job table.
        let stopped_children: alloc::vec::Vec<u32> = (0..n)
            .filter_map(|i| {
                let off = 4 + 4 * i;
                let cid = u32::from_le_bytes(ctx.data[off..off + 4].try_into().unwrap());
                match ctx.pm.state(cid) {
                    Some(aerosls_procmgr::TaskState::Blocked(
                        aerosls_procmgr::BlockReason::Stopped,
                    )) => Some(cid),
                    _ => None,
                }
            })
            .collect();
        let status = ctx.data[1];
        ctx.data.clear();
        ctx.data.push(if queue.is_empty() { 0 } else { 1 });
        ctx.data.push(status);
        ctx.data.extend_from_slice(&env_region);
        ctx.data.extend_from_slice(&job_table_bytes);
        ctx.data.extend_from_slice(&queue);
        // Now the layout is normal — safe to use jobs_add.
        for cid in &stopped_children {
            let cmd_name = ctx.pm.task_name(*cid);
            jobs_add(&mut ctx.data, *cid, cmd_name);
        }
        return Step::Yield;
    }
    let off = 4 + 4 * reaped;
    let c = u32::from_le_bytes(ctx.data[off..off + 4].try_into().unwrap());
    match ctx.wait(c) {
        WaitOutcome::Reaped(code) => {
            ctx.data[3] = (reaped + 1) as u8;
            if reaped + 1 == n {
                ctx.data[1] = code as u8;
            }
            Step::Yield
        }
        WaitOutcome::Blocked => Step::Blocked(BlockReason::WaitingChild(c)),
        WaitOutcome::NoSuchChild => {
            ctx.data[3] = (reaped + 1) as u8;
            Step::Yield
        }
        WaitOutcome::Stopped(_child_id) => {
            // The child was stopped by SIGTSTP (Ctrl-Z).  Skip it in
            // the reaping pass — it stays alive in Blocked(Stopped).
            // Stopped children are added to the job table when all
            // pipeline stages finish (reaped >= n path below).
            ctx.data[3] = (reaped + 1) as u8;
            if reaped + 1 == n {
                ctx.data[1] = 20; // SIGTSTP status
            }
            Step::Yield
        }
    }
}

/// Run a builtin command in the shell task: apply the stage's redirects
/// (so `export > file` writes the listing there), apply the stage's
/// `NAME=value` assignments FIRST (they persist for special builtins,
/// per POSIX — `FOO=bar export` exports FOO=bar), execute the builtin
/// against the env copy, and rebuild the persistent data — the new env
/// region, the exit status (for the next `$?`), and the unconsumed batch
/// — then continue to the next buffered line or the prompt.
fn run_builtin<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    stage: &Stage,
    remainder: &[u8],
    env: &[(String, String)],
) -> Step {
    let task = ctx.task;
    if !apply_redirects(ctx, stage) {
        return builtin_done(ctx, remainder, env, 2);
    }
    let mut new_env = env.to_vec();
    for (k, v) in &stage.assigns {
        set_var(&mut new_env, k.clone(), v.clone());
    }
    let code = match stage.argv[0].as_str() {
        "export" => do_export(&mut new_env, &stage.argv[1..], task, ctx),
        "setenv" => do_setenv(&mut new_env, &stage.argv[1..]),
        "unset" => do_unset(&mut new_env, &stage.argv[1..], false),
        "unsetenv" => do_unset(&mut new_env, &stage.argv[1..], true),
        "kill" => do_kill(ctx, &stage.argv[1..]),
        "cd" => do_cd(ctx, &stage.argv[1..]),
        "pwd" => do_pwd(ctx),
        "jobs" => do_jobs(ctx),
        "bg" => do_bg(ctx, &stage.argv[1..]),
        "help" => do_help(ctx),
        _ => 2, // unreachable: is_builtin guards the call
    };
    builtin_done(ctx, remainder, &new_env, code)
}

/// A bare-assignment line (`FOO=bar` with no command): the assignments
/// affect the shell itself (POSIX — with no command name they persist),
/// silently, with status 0.
fn assign_line<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    stage: &Stage,
    remainder: &[u8],
    env: &[(String, String)],
) -> Step {
    let mut new_env = env.to_vec();
    for (k, v) in &stage.assigns {
        set_var(&mut new_env, k.clone(), v.clone());
    }
    builtin_done(ctx, remainder, &new_env, 0)
}

/// Rebuild the shell's persistent data after a builtin: `[phase, status,
/// env..., n_jobs, job_entries..., remainder...]` — phase 0 (prompt) if
/// the batch drained, else phase 1 (next buffered line).
fn builtin_done<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    remainder: &[u8],
    env: &[(String, String)],
    code: u8,
) -> Step {
    // Preserve the existing job table.
    let (_nj, job_entries) = jobs_decode(&ctx.data);
    ctx.data.clear();
    ctx.data.push(if remainder.is_empty() { 0 } else { 1 });
    ctx.data.push(code);
    env_push(&mut ctx.data, env);
    let refs: alloc::vec::Vec<(u32, &str)> = job_entries
        .iter()
        .map(|(id, c)| (*id, c.as_str()))
        .collect();
    jobs_encode(&mut ctx.data, &refs);
    ctx.data.extend_from_slice(remainder);
    // Sync env to TaskCtl so forked children inherit the changes.
    ctx.set_env(env.to_vec());
    Step::Yield
}

/// `export` builtin: no args lists the environment (NAME=value lines in
/// region order); `export NAME=value` sets a variable (upsert); `export
/// NAME` is a no-op success — v1 exports everything implicitly, so there
/// is nothing to mark. A bad name is a usage error (2).
fn do_export<K: Kernel, A: BufferAlloc>(
    env: &mut Vec<(String, String)>,
    args: &[String],
    task: u32,
    ctx: &mut Ctx<'_, K, A>,
) -> u8 {
    if args.is_empty() {
        let mut text = String::new();
        for (k, v) in env.iter() {
            text.push_str(k);
            text.push('=');
            text.push_str(v);
            text.push('\n');
        }
        return if ctx.vfs().write(task, 1, text.as_bytes()).is_err() {
            2
        } else {
            0
        };
    }
    for a in args {
        match a.find('=') {
            Some(eq) => {
                let (name, value) = a.split_at(eq);
                if !valid_name(name) {
                    return 2;
                }
                set_var(env, name.to_string(), value[1..].to_string());
            }
            None => {
                if !valid_name(a) {
                    return 2;
                }
                // `export NAME` without `=` — mark-export is a no-op.
            }
        }
    }
    0
}

/// `setenv` builtin: `setenv NAME value` sets a variable (upsert). Any
/// other arity, or a bad name, is a usage error (2).
fn do_setenv(env: &mut Vec<(String, String)>, args: &[String]) -> u8 {
    if args.len() != 2 || !valid_name(&args[0]) {
        return 2;
    }
    set_var(env, args[0].clone(), args[1].clone());
    0
}

/// `unset` / `unsetenv` builtin: removes variables from the env region.
/// `unset NAME...` takes one or more names; `unsetenv` (csh-style) takes
/// exactly one. A missing variable is a no-op success; a bad name or
/// wrong arity is a usage error (2).
fn do_unset(env: &mut Vec<(String, String)>, args: &[String], one_only: bool) -> u8 {
    if args.is_empty() || (one_only && args.len() != 1) {
        return 2;
    }
    for a in args {
        if !valid_name(a) {
            return 2;
        }
    }
    env.retain(|(k, _)| !args.iter().any(|a| a == k));
    0
}

/// Parse a signal number from a string: a bare decimal (`9`), or a name
/// with optional `-`/`SIG` prefix (`-9`, `SIGINT`, `-SIGTERM`, `INT`).
fn parse_signal(s: &str) -> Option<i32> {
    let s = s.trim_start_matches('-');
    let s = s.strip_prefix("SIG").unwrap_or(s);
    match s {
        "HUP" => Some(1), "INT" => Some(2), "QUIT" => Some(3),
        "KILL" => Some(9), "PIPE" => Some(13), "TERM" => Some(15),
        _ => s.parse().ok(),
    }
}

/// `kill` builtin: `kill [-SIGNAL] PID...` sends a signal to each PID.
/// Default signal is SIGTERM (15). A PID of 0 sends to the shell's
/// process group (`kill_group`). Returns 0 on success, 1 if any
/// signal could not be delivered.
fn do_kill<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    args: &[String],
) -> u8 {
    if args.is_empty() {
        return 2; // usage error
    }
    let mut sig = 15i32; // default: SIGTERM
    let mut pid_start = 0;
    if args[0].starts_with('-') && args[0].len() > 1 {
        match parse_signal(&args[0]) {
            Some(s) => {
                sig = s;
                pid_start = 1;
            }
            None => return 2,
        }
    }
    if pid_start >= args.len() {
        return 2;
    }
    let mut ok = true;
    for a in &args[pid_start..] {
        if a == "0" {
            ctx.kill_group(sig);
        } else if let Ok(pid) = a.parse::<u32>() {
            if ctx.kill(pid, sig).is_err() {
                ok = false;
            }
        } else {
            ok = false;
        }
    }
    if ok { 0 } else { 1 }
}

/// Write a short error line to stderr (fd 2). Used by the shell builtins
/// and applets so a failed command does not fail silently.
fn report_line<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>, msg: &str) {
    let task = ctx.task;
    let _ = ctx.vfs().write(task, 2, msg.as_bytes());
}

/// Write `<name>: <arg>: <reason>\n` to stderr for a failed operation.
fn report_err<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    name: &str,
    arg: &str,
    e: Errno,
) {
    let reason = match e {
        Errno::ENoent => "No such file or directory",
        Errno::EIo => "Input/output error",
        Errno::EAcces => "Permission denied",
        Errno::EBadf => "Bad file descriptor",
        Errno::EIsdir => "Is a directory",
        Errno::ENotdir => "Not a directory",
        Errno::EExist => "File exists",
        Errno::ENotempty => "Directory not empty",
        Errno::ENospc => "No space left on device",
        Errno::EDquot => "Disk quota exceeded",
        Errno::ERofs => "Read-only file system",
        Errno::EFbig => "File too large",
        Errno::EInval => "Invalid argument",
        Errno::ENametoolong => "File name too long",
        Errno::ENomem => "Out of memory",
        Errno::EAgain => "Resource temporarily unavailable",
        Errno::EBusy => "Device or resource busy",
        Errno::EMfile => "Too many open files",
        Errno::ENoexec => "Exec format error",
        Errno::ENosys => "Function not implemented",
        Errno::ESPipe => "Illegal seek",
        Errno::EPipe => "Broken pipe",
        Errno::ESRCH => "No such process",
        Errno::ENotty => "Inappropriate ioctl for device",
        Errno::EAddrInuse => "Address already in use",
        Errno::EXDev => "Invalid cross-device link",
        Errno::EAfNoSupport => "Address family not supported",
        Errno::ENotsock => "Socket operation on non-socket",
    };
    let msg = alloc::format!("{}: {}: {}\n", name, arg, reason);
    report_line(ctx, &msg);
}

/// `cd` builtin: `cd [DIR]` changes the working directory. With no
/// arguments, changes to `$HOME` (default `/`). Returns 0 on success, 1
/// on failure, and prints the reason to stderr when the change fails.
fn do_cd<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    args: &[String],
) -> u8 {
    let dir = if args.is_empty() {
        "/".to_string()
    } else {
        args[0].clone()
    };
    match ctx.chdir(&dir) {
        Ok(()) => 0,
        Err(e) => {
            report_err(ctx, "cd", &dir, e);
            1
        }
    }
}

/// `pwd` builtin: prints the current working directory to stdout.
/// Returns 0 on success, 1 on failure.
fn do_pwd<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
) -> u8 {
    let task = ctx.task;
    match ctx.getcwd() {
        Ok(cwd) => {
            let mut out = String::from(cwd);
            out.push('\n');
            if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
                1
            } else {
                0
            }
        }
        Err(_) => 1,
    }
}

/// `help` builtin: list the shell's builtins and registered applets.
fn do_help<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
) -> u8 {
    let task = ctx.task;
    let mut out = String::from("builtins:");
    for name in BUILTIN_NAMES {
        out.push(' ');
        out.push_str(name);
    }
    out.push_str("\napplets:");
    let applets = ctx.pm.applet_names();
    if applets.is_empty() {
        out.push_str(" (none)");
    }
    for name in &applets {
        out.push(' ');
        out.push_str(name);
    }
    out.push('\n');
    if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
        1
    } else {
        0
    }
}

/// `jobs` builtin: list background jobs.
fn do_jobs<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
) -> u8 {
    let task = ctx.task;
    let (n, entries) = jobs_decode(&ctx.data);
    if n == 0 {
        return 0;
    }
    let mut out = alloc::string::String::new();
    for (i, (child_id, cmd)) in entries.iter().enumerate() {
        let status = match ctx.pm.state(*child_id) {
            Some(aerosls_procmgr::TaskState::Blocked(
                aerosls_procmgr::BlockReason::Stopped,
            )) => "Stopped",
            _ => "Running",
        };
        out.push_str(&alloc::format!("[{}] {} {}\n", i + 1, status, cmd));
    }
    if ctx.vfs().write(task, 1, out.as_bytes()).is_err() {
        1
    } else {
        0
    }
}

/// `bg` builtin: resume a background job (mark it as running). In our
/// cooperative scheduler there is no real SIGTSTP, so this is a no-op
/// that validates the job exists and prints a diagnostic.  Accepts an
/// optional job ID (`bg` or `bg %1`); defaults to the most recent job.
fn do_bg<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    args: &[String],
) -> u8 {
    let task = ctx.task;
    let (_nj, entries) = jobs_decode(&ctx.data);
    if entries.is_empty() {
        let msg = alloc::format!("bg: no current job\n");
        ctx.vfs().write(task, 1, msg.as_bytes()).ok();
        return 1;
    }
    let idx = if let Some(arg) = args.first() {
        let num_str = arg.trim_start_matches('%');
        match num_str.parse::<usize>() {
            Ok(n) if n >= 1 && n <= entries.len() => n - 1,
            _ => {
                let msg = alloc::format!("bg: invalid job id\n");
                ctx.vfs().write(task, 1, msg.as_bytes()).ok();
                return 1;
            }
        }
    } else {
        entries.len() - 1
    };
    // Send SIGCONT to resume the stopped job.
    let child_id = entries[idx].0;
    ctx.kill(child_id, SIGCONT).ok();
    let msg = alloc::format!("[{}] {}\n", idx + 1, entries[idx].1);
    ctx.vfs().write(task, 1, msg.as_bytes()).ok();
    0
}

/// `fg` builtin: bring a background job to the foreground. Waits for
/// the specified child to exit and reports its exit status. If no
/// argument is given, waits for the most recent (last) job. The child
/// is removed from the job table. Returns a Step because it blocks
/// when the child is still running.
/// Phase for fg wait-wakeup: `sh()` enters this when a fg wait
/// completes.  data layout: `[FG_WAIT, status, child_id(u32 LE),
/// env..., n_jobs, job_entries..., remainder...]`.
const FG_WAIT: u8 = 4;

fn do_fg<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    args: &[String],
    remainder: &[u8],
    env: &[(String, String)],
) -> Step {
    let task = ctx.task;
    let (_nj, mut entries) = jobs_decode(&ctx.data);
    if entries.is_empty() {
        let msg = alloc::format!("fg: no current job\n");
        ctx.vfs().write(task, 1, msg.as_bytes()).ok();
        return builtin_done(ctx, remainder, env, 1);
    }
    let idx = if let Some(arg) = args.first() {
        let num_str = arg.trim_start_matches('%');
        match num_str.parse::<usize>() {
            Ok(n) if n >= 1 && n <= entries.len() => n - 1,
            _ => {
                let msg = alloc::format!("fg: invalid job id\n");
                ctx.vfs().write(task, 1, msg.as_bytes()).ok();
                return builtin_done(ctx, remainder, env, 1);
            }
        }
    } else {
        entries.len() - 1
    };
    let child_id = entries[idx].0;
    entries.remove(idx);
    // Build FG_WAIT data so sh() can resume after the wait.
    let env_end_off = env_end(&ctx.data, 2);
    let env_region = ctx.data[2..env_end_off].to_vec();
    let qstart = queue_start(&ctx.data);
    let queue = ctx.data[qstart..].to_vec();
    ctx.data.clear();
    ctx.data.push(FG_WAIT);
    ctx.data.push(0); // status placeholder
    ctx.data.extend_from_slice(&child_id.to_le_bytes());
    ctx.data.extend_from_slice(&env_region);
    let refs: alloc::vec::Vec<(u32, &str)> = entries
        .iter()
        .map(|(id, c)| (*id, c.as_str()))
        .collect();
    jobs_encode(&mut ctx.data, &refs);
    ctx.data.extend_from_slice(&queue);
    // If the job is stopped, resume it with SIGCONT.
    ctx.kill(child_id, SIGCONT).ok();
    // Park with a 100-tick timeout.
    ctx.wait_timeout(child_id, 100)
}

/// A pipeline stage child: its snapshot is `[2, status, stage, n_stages,
/// nfd, pipes..., in_len, in_path..., out_len, out_path..., prog_len,
/// prog..., n_args, (arg_len, arg...)..., queue, FORK_MARKER]` — one
/// length-prefixed field per argument, so each argv word (even one
/// containing spaces, from quoting or backslash escapes) arrives exactly
/// as parsed and the child stops before the shell's queued input batch;
/// `prog` is the program file the parent already resolved through PATH.
/// Wire stdin/stdout to the pipe ends (or the console for the first/last
/// stage), apply the stage's `<` / `>` redirects (which override the
/// pipeline connection at fd 0 / fd 1, like POSIX), drop every pipe fd,
/// and exec — on any failure the child exits 127, which the shell reaps.
fn sh_child<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    // The fork marker is the last byte; copy the snapshot out so the
    // parse borrows a local, not ctx.data.
    let d = ctx.data[..ctx.data.len() - 1].to_vec();
    let stage = d[2] as usize;
    let n = d[3] as usize;
    let nfd = d[4] as usize;
    if d.len() < 5 + nfd {
        return Step::Exit(127);
    }
    let pipes: Vec<u32> = d[5..5 + nfd].iter().map(|&b| b as u32).collect();
    let mut p = 5 + nfd;
    let in_len = d[p] as usize;
    let in_redir = if in_len > 0 {
        match core::str::from_utf8(&d[p + 1..p + 1 + in_len]) {
            Ok(s) => Some(s.to_string()),
            Err(_) => return Step::Exit(127),
        }
    } else {
        None
    };
    p += 1 + in_len;
    let out_len = d[p] as usize;
    let out_redir = if out_len > 0 {
        match core::str::from_utf8(&d[p + 1..p + 1 + out_len]) {
            Ok(s) => Some(s.to_string()),
            Err(_) => return Step::Exit(127),
        }
    } else {
        None
    };
    p += 1 + out_len;
    let prog_len = d[p] as usize;
    let prog = match core::str::from_utf8(&d[p + 1..p + 1 + prog_len]) {
        Ok(s) => s.to_string(),
        Err(_) => return Step::Exit(127),
    };
    p += 1 + prog_len;
    let n_args = d[p] as usize;
    p += 1;
    let mut tokens: Vec<String> = Vec::new();
    for _ in 0..n_args {
        let alen = d[p] as usize;
        match core::str::from_utf8(&d[p + 1..p + 1 + alen]) {
            Ok(s) => tokens.push(s.to_string()),
            Err(_) => return Step::Exit(127),
        }
        p += 1 + alen;
    }
    if tokens.is_empty() {
        return Step::Exit(127);
    }
    let in_fd = if stage == 0 { 0 } else { pipes[(stage - 1) * 2] };
    let out_fd = if stage == n - 1 { 1 } else { pipes[stage * 2 + 1] };
    if ctx.vfs().dup2(task, in_fd, 0).is_err() || ctx.vfs().dup2(task, out_fd, 1).is_err() {
        return Step::Exit(127);
    }
    // Redirects override the pipeline connection at fd 0 / fd 1.
    if let Some(path) = &in_redir {
        let fd = match ctx.vfs().open(task, path, O_RDONLY, 0) {
            Ok(fd) => fd,
            Err(_) => return Step::Exit(127),
        };
        if ctx.vfs().dup2(task, fd, 0).is_err() {
            return Step::Exit(127);
        }
        ctx.vfs().close(task, fd).ok();
    }
    if let Some(path) = &out_redir {
        let fd = match ctx.vfs().open(task, path, O_CREAT | O_WRONLY | O_TRUNC, 0o644) {
            Ok(fd) => fd,
            Err(_) => return Step::Exit(127),
        };
        if ctx.vfs().dup2(task, fd, 1).is_err() {
            return Step::Exit(127);
        }
        ctx.vfs().close(task, fd).ok();
    }
    for fd in &pipes {
        ctx.vfs().close(task, *fd).ok();
    }
    let argv: Vec<&str> = tokens.iter().map(|t| t.as_str()).collect();
    // argv[0] stays as typed; the program file was resolved through PATH
    // in the parent (run_line), which holds the shell's environment.
    match ctx.exec(&prog, &argv) {
        Ok(()) => Step::Yield,
        Err(_) => {
            // Unknown command or a program that cannot be started: say so on
            // stderr before exiting 127, so a missing command (for example
            // `uname`) is not mistaken for a console that dropped the input.
            report_line(ctx, &alloc::format!("sh: {}: not found\n", tokens[0]));
            Step::Exit(127)
        }
    }
}

/// The candidate paths for `tok` under a `:`-separated search `path`: a
/// token containing `/` is used as-is with no lookup; otherwise each
/// non-empty directory yields `<dir>/<tok>` in order. An empty `path`
/// yields no candidates (the command is unresolvable → 127).
fn path_candidates(tok: &str, path: &str) -> Vec<String> {
    if tok.contains('/') {
        return alloc::vec![tok.to_string()];
    }
    let mut out = Vec::new();
    for dir in path.split(':') {
        if !dir.is_empty() {
            out.push(alloc::format!("{}/{}", dir, tok));
        }
    }
    out
}

/// Resolve a command name through the shell's `PATH` by probing each
/// candidate with an open — the fs is a script store, so a readable file
/// is executable. A token containing `/` is used as-is; a bare name with
/// no hit returns `tok` itself, and the child's exec fails 127, which the
/// shell reaps. Runs in the parent (which holds the env); the resolved
/// path travels in the fork snapshot.
fn resolve_path<K: Kernel, A: BufferAlloc>(
    vfs: &mut Vfs<K, A>,
    task: u32,
    tok: &str,
    path: &str,
) -> String {
    for candidate in path_candidates(tok, path) {
        if let Ok(fd) = vfs.open(task, &candidate, O_RDONLY, 0) {
            vfs.close(task, fd).ok();
            return candidate;
        }
    }
    tok.to_string()
}

/// One pipeline stage: the command's argv plus optional `<` stdin / `>`
/// stdout redirect targets (v1: truncating `>`, no `>>`) and leading
/// `NAME=value` assignment words (scoped to the stage; persisted only for
/// special builtins or a bare-assignment line — see `run_line`).
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Stage {
    pub argv: Vec<String>,
    pub in_redir: Option<String>,
    pub out_redir: Option<String>,
    pub assigns: Vec<(String, String)>,
    pub background: bool,
}

/// One token of a parsed command line: a word (possibly empty — `""` is
/// still an argument, like POSIX), or a pipeline / redirect metacharacter.
#[derive(Debug, PartialEq, Eq)]
enum Tok {
    Word(String),
    Pipe,
    RedirectIn,
    RedirectOut,
    Background,
}

/// Expand a `$...` variable reference starting at `chars[i]` (a `$`) into
/// `word`, returning the index just past the expansion. `$?` / `${?}` is
/// the last exit status; `$NAME` / `${NAME}` resolves through `env` (a
/// name is letters, digits and `_`, starting with a letter or `_`; an
/// unset name expands to nothing — POSIX). A `$` not followed by a name
/// or `{` is literal; an unterminated `${` is literal too (v1 lenient).
fn expand_var(
    chars: &[char],
    i: usize,
    last_status: u8,
    env: &[(String, String)],
    word: &mut String,
) -> usize {
    debug_assert_eq!(chars[i], '$');
    let next = match chars.get(i + 1) {
        Some(&c) => c,
        None => {
            word.push('$');
            return i + 1;
        }
    };
    if next == '{' {
        match chars[i + 2..].iter().position(|&c| c == '}') {
            Some(rel) => {
                let name: String = chars[i + 2..i + 2 + rel].iter().collect();
                let val = if name == "?" {
                    Some(last_status.to_string())
                } else {
                    env.iter().find(|(k, _)| *k == name).map(|(_, v)| v.clone())
                };
                word.push_str(&val.unwrap_or_default());
                i + 3 + rel
            }
            None => {
                // Unterminated `${` — literal (v1 lenient).
                word.push('$');
                word.push('{');
                i + 2
            }
        }
    } else if next == '?' {
        word.push_str(&last_status.to_string());
        i + 2
    } else if next.is_ascii_alphabetic() || next == '_' {
        let mut j = i + 1;
        while j < chars.len() && (chars[j].is_ascii_alphanumeric() || chars[j] == '_') {
            j += 1;
        }
        let name: String = chars[i + 1..j].iter().collect();
        let val = env
            .iter()
            .find(|(k, _)| *k == name)
            .map(|(_, v)| v.as_str())
            .unwrap_or("");
        word.push_str(val);
        j
    } else {
        word.push('$');
        i + 1
    }
}

/// A shell control operator that chains commands on one line.
#[derive(Clone, Copy, PartialEq)]
enum CtrlOp {
    Seq, // ;
    And, // &&
    Or,  // ||
    Bg,  // &
}

/// Find the first unquoted control operator in the line. Returns its byte
/// offset, byte length and kind. Quoted regions (single or double) and
/// backslash escapes are respected; a single `|` is a pipe, not an
/// operator here.
fn find_control_op(line: &str) -> Option<(usize, usize, CtrlOp)> {
    let chars: Vec<char> = line.chars().collect();
    let mut i = 0;
    let mut in_dq = false;
    let mut in_sq = false;
    let mut byte = 0;
    while i < chars.len() {
        let c = chars[i];
        if in_dq {
            if c == '"' {
                in_dq = false;
            } else if c == '\\' && i + 1 < chars.len() {
                byte += c.len_utf8();
                i += 1;
                byte += chars[i].len_utf8();
                i += 1;
                continue;
            }
        } else if in_sq {
            if c == '\'' {
                in_sq = false;
            }
        } else {
            match c {
                '&' => {
                    if chars.get(i + 1) == Some(&'&') {
                        return Some((byte, 2, CtrlOp::And));
                    }
                    return Some((byte, 1, CtrlOp::Bg));
                }
                '|' => {
                    if chars.get(i + 1) == Some(&'|') {
                        return Some((byte, 2, CtrlOp::Or));
                    }
                }
                ';' => return Some((byte, 1, CtrlOp::Seq)),
                '"' => in_dq = true,
                '\'' => in_sq = true,
                '\\' => {
                    byte += c.len_utf8();
                    i += 1;
                    if i < chars.len() {
                        byte += chars[i].len_utf8();
                    }
                    i += 1;
                    continue;
                }
                _ => {}
            }
        }
        byte += c.len_utf8();
        i += 1;
    }
    None
}

/// Split one shell line at its first unquoted control operator. Returns
/// the command text before it, the operator, and the next queued line for
/// the remainder. A `&&` / `||` remainder gets a guard prefix so run_line
/// can decide from the current status whether to run it.
fn split_ctrl_line(line: &str) -> (String, Option<CtrlOp>, Option<String>) {
    match find_control_op(line) {
        Some((pos, len, op)) => {
            let left = line[..pos].trim().to_string();
            let right = line[pos + len..].trim();
            let cont = if right.is_empty() {
                None
            } else {
                match op {
                    CtrlOp::And => Some(alloc::format!("\u{1}&& {}", right)),
                    CtrlOp::Or => Some(alloc::format!("\u{1}|| {}", right)),
                    _ => Some(right.to_string()),
                }
            };
            (left, Some(op), cont)
        }
        None => (line.trim().to_string(), None, None),
    }
}


fn tokenize(line: &str, last_status: u8, env: &[(String, String)]) -> Vec<Tok> {
    let chars: Vec<char> = line.chars().collect();
    let mut toks: Vec<Tok> = Vec::new();
    let mut word = String::new();
    let mut quoted = false; // the current word contains a quoted part
    macro_rules! flush {
        () => {
            if !word.is_empty() || quoted {
                toks.push(Tok::Word(core::mem::take(&mut word)));
                quoted = false;
            }
        };
    }
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        match c {
            ' ' | '\t' => {
                flush!();
                i += 1;
            }
            // Unquoted metacharacters end the current word and stand
            // alone; quoted or escaped versions (handled in the quote and
            // backslash arms) stay literal parts of a word.
            '|' => {
                flush!();
                toks.push(Tok::Pipe);
                i += 1;
            }
            '<' => {
                flush!();
                toks.push(Tok::RedirectIn);
                i += 1;
            }
            '>' => {
                flush!();
                toks.push(Tok::RedirectOut);
                i += 1;
            }
            '&' => {
                flush!();
                toks.push(Tok::Background);
                i += 1;
            }
            // Outside quotes, backslash removes the next character's
            // special meaning (POSIX); a trailing backslash is dropped.
            '\\' => {
                if i + 1 < chars.len() {
                    word.push(chars[i + 1]);
                    i += 2;
                } else {
                    i += 1;
                }
            }
            '\'' => {
                quoted = true;
                i += 1;
                while i < chars.len() && chars[i] != '\'' {
                    word.push(chars[i]);
                    i += 1;
                }
                if i < chars.len() {
                    i += 1; // the closing quote
                }
            }
            '"' => {
                quoted = true;
                i += 1;
                loop {
                    if i >= chars.len() {
                        break;
                    }
                    let d = chars[i];
                    if d == '"' {
                        i += 1;
                        break;
                    }
                    // Inside double quotes, backslash escapes only `$`,
                    // `"` and `\` (POSIX); everything else stays literal.
                    if d == '\\' && matches!(chars.get(i + 1), Some('$') | Some('"') | Some('\\'))
                    {
                        word.push(chars[i + 1]);
                        i += 2;
                    } else if d == '$' {
                        i = expand_var(&chars, i, last_status, env, &mut word);
                    } else {
                        word.push(d);
                        i += 1;
                    }
                }
            }
            '$' => {
                i = expand_var(&chars, i, last_status, env, &mut word);
            }
            _ => {
                word.push(c);
                i += 1;
            }
        }
    }
    if !word.is_empty() || quoted {
        toks.push(Tok::Word(word));
    }
    toks
}

/// Parse one command line into pipeline stages. `tokenize` splits it into
/// words and metacharacters (see `tokenize` for the quote, escape and
/// variable semantics); a lone unquoted `|` token separates stages; `>` /
/// `<` mark the next word as the stdout / stdin redirect target (the
/// target is not part of argv; a trailing or metachar redirect records an
/// empty path, which the stage child fails to open → exit 127). Empty
/// stages are skipped (a stray `|` cannot produce a stage with no
/// command). Returns [] for a blank line. v1: no `>>`, and `|` /
/// redirects need surrounding spaces (a quoted or escaped version is a
/// literal word).
fn parse_line(line: &str, last_status: u8, env: &[(String, String)]) -> Vec<Stage> {
    let toks = tokenize(line, last_status, env);
    let mut stages: Vec<Stage> = Vec::new();
    let mut argv: Vec<String> = Vec::new();
    let mut in_redir: Option<String> = None;
    let mut out_redir: Option<String> = None;
    let mut assigns: Vec<(String, String)> = Vec::new();
    let mut command_seen = false;
    let mut background = false;
    let mut i = 0;
    while i < toks.len() {
        match &toks[i] {
            Tok::Pipe => {
                if !argv.is_empty() || in_redir.is_some() || out_redir.is_some() || !assigns.is_empty()
                {
                    stages.push(Stage {
                        argv: core::mem::take(&mut argv),
                        in_redir: in_redir.take(),
                        out_redir: out_redir.take(),
                        assigns: core::mem::take(&mut assigns),
                        background: false,
                    });
                }
                command_seen = false;
                i += 1;
            }
            Tok::RedirectOut => match toks.get(i + 1) {
                Some(Tok::Word(w)) => {
                    out_redir = Some(w.clone());
                    i += 2;
                }
                _ => {
                    out_redir = Some(String::new());
                    i += 1;
                }
            },
            Tok::RedirectIn => match toks.get(i + 1) {
                Some(Tok::Word(w)) => {
                    in_redir = Some(w.clone());
                    i += 2;
                }
                _ => {
                    in_redir = Some(String::new());
                    i += 1;
                }
            },
            Tok::Background => {
                background = true;
                i += 1;
            }
            Tok::Word(w) => {
                // Leading NAME=value words with a valid name are scoped
                // assignments, not argv (POSIX); the first non-assignment
                // word is the command. Redirects may sit in between.
                if !command_seen {
                    if let Some(eq) = w.find('=') {
                        let name = &w[..eq];
                        if valid_name(name) {
                            assigns.push((name.to_string(), w[eq + 1..].to_string()));
                            i += 1;
                            continue;
                        }
                    }
                    command_seen = true;
                }
                argv.push(w.clone());
                i += 1;
            }
        }
    }
    if !argv.is_empty() || in_redir.is_some() || out_redir.is_some() || !assigns.is_empty() {
        stages.push(Stage {
            argv,
            in_redir,
            out_redir,
            assigns,
            background,
        });
    }
    stages
}

/// `nc` (netcat): minimal TCP client/server. Two modes:
///
/// - **Client**: `nc <host> <port>` — connect, relay stdin↔socket.
/// - **Listen**: `nc -l <port>` — bind, listen, accept one client,
///   relay stdin↔accepted socket.
///
/// Data layout (`ctx.data`):
///
/// ```text
/// [0]    phase:
///        1   = connect (client)
///        2   = relay: read socket → write stdout
///        3   = relay: write pending chunk to stdout
///        0xFF = relay: read stdin → send to socket
///        4   = done (exit)
///        10  = bind + listen
///        11  = poll for incoming + accept
/// [1]    sock_id (driver-side socket ID)
/// [2..6] dest_ip / port  (client: connect target; listen: unused)
/// [6..8] dest_port (u16 LE)
/// [8..]  pending I/O data (read buffer or write remainder)
/// ```
/// `nc` (netcat): minimal TCP/UDP client/server. Three modes:
///
/// - **TCP client**: `nc <host> <port>` — connect, relay stdin↔socket.
/// - **TCP listen**: `nc -l <port>` — bind, listen, accept, relay.
/// - **UDP client**: `nc -u <host> <port>` — create SOCK_DGRAM, connect,
///   relay. No listen/accept (UDP is connectionless).
/// - **UDP listen**: `nc -u -l <port>` — create SOCK_DGRAM, bind, relay
///   (recv gives datagrams, send replies to last sender).
///
/// Data layout (`ctx.data`):
///
/// ```text
/// [0]    phase:
///        1   = TCP connect
///        2   = relay: read socket → write stdout (TCP + UDP)
///        3   = write pending chunk to stdout
///        0xFF = read stdin → send to socket
///        4   = done (exit)
///        10  = TCP bind + listen
///        11  = TCP poll + accept
///        12  = UDP bind (listen mode)
/// [1]    sock_id (driver-side socket ID)
/// [2..6] dest_ip   (client: connect target; listen: unused)
/// [6..8] dest_port (u16 LE)
/// [8]    flags: bit 0 = UDP mode
/// [9..]  pending I/O data (read buffer or write remainder)
/// ```
pub fn nc<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    if ctx.data.is_empty() {
        let argv = ctx.argv().to_vec();
        if ctx.net().is_none() {
            return Step::Exit(1);
        }

        // Scan argv for flags: -l (listen), -u (UDP).
        let mut flags: u8 = 0;
        let mut positional: Vec<&str> = Vec::new();
        for arg in argv.iter().skip(1) {
            match arg.as_str() {
                "-l" => flags |= 0x02,
                "-u" => flags |= 0x01,
                other => positional.push(other),
            }
        }
        let listen = flags & 0x02 != 0;
        let udp = flags & 0x01 != 0;
        let sock_type = if udp {
            aerosls_proto::SOCK_DGRAM
        } else {
            aerosls_proto::SOCK_STREAM
        };

        if listen {
            // Listen mode: nc [-u] -l <port>
            let port_str = match positional.first() {
                Some(p) => p,
                None => return Step::Exit(2),
            };
            let port: u16 = match port_str.parse() {
                Ok(p) => p,
                Err(_) => return Step::Exit(2),
            };
            let sock_id = match ctx.net().unwrap().socket(sock_type) {
                Ok(id) => id,
                Err(_) => return Step::Exit(1),
            };
            ctx.data.resize(9, 0);
            ctx.data[1] = sock_id as u8;
            ctx.data[6..8].copy_from_slice(&port.to_le_bytes());
            ctx.data[8] = flags;
            if udp {
                // UDP: just bind, no listen.
                ctx.data[0] = 12;
            } else {
                ctx.data[0] = 10; // TCP: bind + listen
            }
            return Step::Yield;
        }

        // Client mode: nc [-u] <host> <port>
        let host_str = match positional.first() {
            Some(h) => h,
            None => return Step::Exit(2),
        };
        let port_str = match positional.get(1) {
            Some(p) => p,
            None => return Step::Exit(2),
        };
        let port: u16 = match port_str.parse() {
            Ok(p) => p,
            Err(_) => return Step::Exit(2),
        };
        // The client holds the LOGICAL u32 — first dotted octet in the
        // MSB ("10.0.2.15" -> 0x0A00020F) — the contract user/proto's
        // encode_sockaddr and kernel.net.socket's CONNECT decode share
        // (pinned by tests/net_socket_service_host_test.c): proto LE-encodes
        // that logical value, and the kernel's decode turns those wire
        // bytes back into its network-order IPv4Addr (0x0F02000A for
        // 10.0.2.15). from_le_bytes here double-swapped the address, so a
        // dial to 10.0.2.15 reached tcp_connect as 0x0A00020F — off the
        // kernel's own address — went out the wire instead of the
        // loopback hook, and timed out waiting for a SYN-ACK that could
        // never arrive (caught live: the P2 L5 same-host flood). The
        // parse lives in nc_parse_ip() below so its host test can pin
        // the round trip end to end.
        let ip = match nc_parse_ip(host_str) {
            Some(ip) => ip,
            None => return Step::Exit(2),
        };
        let sock_id = match ctx.net().unwrap().socket(sock_type) {
            Ok(id) => id,
            Err(_) => return Step::Exit(1),
        };
        ctx.data.resize(9, 0);
        ctx.data[1] = sock_id as u8;
        ctx.data[2..6].copy_from_slice(&ip.to_le_bytes());
        ctx.data[6..8].copy_from_slice(&port.to_le_bytes());
        ctx.data[8] = flags;
        if udp {
            // UDP client: connect (sets default destination), then relay.
            ctx.data[0] = 1;
        } else {
            ctx.data[0] = 1; // TCP: connect
        }
    }

    let udp = ctx.data.get(8).copied().unwrap_or(0) & 0x01 != 0;

    match ctx.data[0] {
        // ── TCP/UDP connect ───────────────────────────────────────────
        1 => {
            let sock_id = ctx.data[1] as u32;
            let ip = u32::from_le_bytes([
                ctx.data[2], ctx.data[3], ctx.data[4], ctx.data[5],
            ]);
            let port = u16::from_le_bytes([ctx.data[6], ctx.data[7]]);
            match ctx.net().unwrap().connect(sock_id, ip, port) {
                Ok(()) => {
                    ctx.data[0] = 2; // → relay
                    Step::Yield
                }
                Err(_) => Step::Exit(1),
            }
        }
        // ── TCP listen: bind + listen ─────────────────────────────────
        10 => {
            let sock_id = ctx.data[1] as u32;
            let port = u16::from_le_bytes([ctx.data[6], ctx.data[7]]);
            let net = ctx.net().unwrap();
            if net.bind(sock_id, 0, port).is_err() {
                return Step::Exit(1);
            }
            if net.listen(sock_id).is_err() {
                return Step::Exit(1);
            }
            ctx.data[0] = 11; // → accept
            Step::Yield
        }
        // ── TCP listen: poll + accept ─────────────────────────────────
        11 => {
            let sock_id = ctx.data[1] as u32;
            match ctx.net().unwrap().poll(sock_id) {
                Ok(events) if events & 0x01 != 0 => {
                    let accepted = match ctx.net().unwrap().accept(sock_id) {
                        Ok(id) => id,
                        Err(_) => return Step::Exit(1),
                    };
                    ctx.data[1] = accepted as u8;
                    ctx.data[0] = 2; // → relay
                    Step::Yield
                }
                _ => Step::Yield,
            }
        }
        // ── UDP listen: bind only ─────────────────────────────────────
        12 => {
            let sock_id = ctx.data[1] as u32;
            let port = u16::from_le_bytes([ctx.data[6], ctx.data[7]]);
            match ctx.net().unwrap().bind(sock_id, 0, port) {
                Ok(()) => {
                    ctx.data[0] = 2; // → relay (recv/send datagrams)
                    Step::Yield
                }
                Err(_) => Step::Exit(1),
            }
        }
        // ── relay: read socket → write stdout ─────────────────────────
        2 => {
            let sock_id = ctx.data[1] as u32;
            match ctx.net().unwrap().poll(sock_id) {
                Ok(events) if events & 0x01 != 0 => {
                    let mut buf = [0u8; 16];
                    let n = match ctx.net().unwrap().recv(sock_id, &mut buf) {
                        Ok(n) => n,
                        Err(_) => {
                            ctx.data[0] = 4;
                            return Step::Yield;
                        }
                    };
                    if n == 0 {
                        ctx.data[0] = 4;
                        return Step::Yield;
                    }
                    ctx.data.truncate(9);
                    ctx.data.extend_from_slice(&buf[..n]);
                    ctx.data[0] = 3;
                    Step::Yield
                }
                _ => {
                    let mut buf = [0u8; 16];
                    match ctx.read_blocking(0, &mut buf) {
                        ReadBlock::Data(0) => {
                            if !udp {
                                let sid = ctx.data[1] as u32;
                                let _ = ctx.net().unwrap().shutdown(sid, 1);
                            }
                            ctx.data[0] = 4; // done
                            Step::Yield
                        }
                        ReadBlock::Data(n) => {
                            let send_result = {
                                let sid = ctx.data[1] as u32;
                                ctx.net().unwrap().send(sid, &buf[..n])
                            };
                            match send_result {
                                Ok(_) => {
                                    ctx.data.truncate(9);
                                    ctx.data[0] = 2;
                                }
                                Err(_) => {
                                    ctx.data[0] = 4;
                                }
                            }
                            Step::Yield
                        }
                        ReadBlock::WouldBlock => {
                            Step::Blocked(BlockReason::Readable(0))
                        }
                        ReadBlock::Err(_) => Step::Exit(1),
                    }
                },
            }
        }
        // ── relay: write pending chunk to stdout ──────────────────────
        3 => {
            let pending = ctx.data[9..].to_vec();
            match ctx.write_blocking(1, &pending) {
                WriteBlock::Data(k) => {
                    if k == pending.len() {
                        ctx.data.truncate(9);
                        ctx.data[0] = 2;
                    } else {
                        ctx.data.drain(9..9 + k);
                    }
                    Step::Yield
                }
                WriteBlock::WouldBlock => {
                    Step::Blocked(BlockReason::Writable(1))
                }
                WriteBlock::Err(_) => Step::Exit(1),
            }
        }
        // ── done: close socket and exit ───────────────────────────────
        4 => {
            let sock_id = ctx.data[1] as u32;
            let _ = ctx.net().unwrap().close_socket(sock_id);
            Step::Exit(0)
        }
        _ => Step::Exit(1),
    }
}

/// `unix_echo`: exercises the full Unix domain socket lifecycle.
/// Single task: creates a listening socket, connects a client socket
/// to it (both in the same task), accepts, echoes data back.
pub fn unix_echo<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    // Create server socket.
    let srv = match ctx.vfs().unix_socket(task) {
        Ok(f) => f,
        Err(_) => return Step::Exit(1),
    };
    if ctx.vfs().unix_bind(task, srv, "/tmp/echo.sock").is_err() {
        return Step::Exit(1);
    }
    if ctx.vfs().unix_listen(task, srv).is_err() {
        return Step::Exit(1);
    }
    // Create client socket and connect.
    let cli = match ctx.vfs().unix_socket(task) {
        Ok(f) => f,
        Err(_) => return Step::Exit(1),
    };
    if ctx.vfs().unix_connect(task, cli, "/tmp/echo.sock").is_err() {
        let _ = ctx.vfs().close(task, srv);
        let _ = ctx.vfs().unix_unlink("/tmp/echo.sock");
        return Step::Exit(1);
    }
    // Accept the connection.
    let acc = match ctx.vfs().unix_accept(task, srv) {
        Ok(f) => f,
        Err(_) => {
            let _ = ctx.vfs().close(task, cli);
            let _ = ctx.vfs().close(task, srv);
            let _ = ctx.vfs().unix_unlink("/tmp/echo.sock");
            return Step::Exit(1);
        }
    };
    // Client writes test data.
    let _ = ctx.vfs().write(task, cli, b"hello-ux");
    // Server reads and echoes back.
    let mut buf = [0u8; 16];
    let n = match ctx.vfs().read(task, acc, &mut buf) {
        Ok(n) => n,
        Err(_) => {
            let _ = ctx.vfs().close(task, acc);
            let _ = ctx.vfs().close(task, cli);
            let _ = ctx.vfs().close(task, srv);
            let _ = ctx.vfs().unix_unlink("/tmp/echo.sock");
            return Step::Exit(1);
        }
    };
    let _ = ctx.vfs().write(task, acc, &buf[..n]);
    // Client reads the echo.
    let task = ctx.task;
    let mut rbuf = [0u8; 16];
    if let Ok(n) = ctx.vfs().read(task, cli, &mut rbuf) {
        let _ = ctx.write_blocking(1, &rbuf[..n]);
    }
    // Cleanup.
    let _ = ctx.vfs().close(task, acc);
    let _ = ctx.vfs().close(task, cli);
    let _ = ctx.vfs().close(task, srv);
    let _ = ctx.vfs().unix_unlink("/tmp/echo.sock");
    Step::Done
}

// ── SSH packet helpers ──────────────────────────────────────────────────────

/// Encode an SSH binary packet (RFC 4253 §6).
fn ssh_encode(msg_type: u8, payload: &[u8]) -> Vec<u8> {
    let block_size: usize = 8;
    let content_len = 1 + payload.len();
    let min_total = 1 + content_len + 4;
    let total = if min_total % block_size == 0 {
        min_total
    } else {
        min_total + block_size - (min_total % block_size)
    };
    let padding = total - 1 - content_len;
    let packet_length = total as u32;
    let mut p = Vec::with_capacity(4 + total);
    p.extend_from_slice(&packet_length.to_le_bytes());
    p.push(padding as u8);
    p.push(msg_type);
    p.extend_from_slice(payload);
    for _ in 0..padding {
        p.push(0);
    }
    p
}

/// Try to parse an SSH binary packet from `buf`.
/// Returns `(bytes_consumed, msg_type, payload)` or `None` if incomplete.
fn ssh_decode(buf: &[u8]) -> Option<(usize, u8, Vec<u8>)> {
    if buf.len() < 4 {
        return None;
    }
    let len = u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]) as usize;
    if buf.len() < 4 + len {
        return None;
    }
    let pad_len = buf[4] as usize;
    let payload_len = len.saturating_sub(1 + pad_len);
    if payload_len == 0 {
        return Some((4 + len, buf[5], Vec::new()));
    }
    let msg_type = buf[5];
    let payload = buf[6..6 + payload_len].to_vec();
    Some((4 + len, msg_type, payload))
}

/// Encode an SSH string (uint32 length + bytes).
fn ssh_string(s: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(4 + s.len());
    v.extend_from_slice(&(s.len() as u32).to_le_bytes());
    v.extend_from_slice(s);
    v
}

/// Build a KEXINIT payload with "none" for all algorithms.
fn ssh_kexinit_payload() -> Vec<u8> {
    let mut p = Vec::with_capacity(220);
    // 16-byte cookie (zeros for simplicity).
    p.extend_from_slice(&[0u8; 16]);
    let none = b"none";
    for _ in 0..10 {
        // 10 name-lists: kex, hostkey, enc_c2s, enc_s2c, mac_c2s, mac_s2c,
        // comp_c2s, comp_s2c, lang_c2s, lang_s2c
        p.extend_from_slice(&(none.len() as u32).to_le_bytes());
        p.extend_from_slice(none);
    }
    p.push(0); // first_kex_packet_follows = false
    p.extend_from_slice(&0u32.to_le_bytes()); // reserved
    p
}

/// Build a CHANNEL_OPEN_CONFIRMATION payload.
fn ssh_channel_open_conf_payload(
    recipient: u32, sender: u32, window: u32, max_pkt: u32,
) -> Vec<u8> {
    let mut p = Vec::with_capacity(16);
    p.extend_from_slice(&recipient.to_le_bytes());
    p.extend_from_slice(&sender.to_le_bytes());
    p.extend_from_slice(&window.to_le_bytes());
    p.extend_from_slice(&max_pkt.to_le_bytes());
    p
}

/// Build a CHANNEL_DATA payload.
fn ssh_channel_data_payload(ch: u32, data: &[u8]) -> Vec<u8> {
    let mut p = Vec::with_capacity(4 + 4 + data.len());
    p.extend_from_slice(&ch.to_le_bytes());
    p.extend_from_slice(&ssh_string(data));
    p
}

/// Build a CHANNEL_SUCCESS payload.
fn ssh_channel_success_payload(ch: u32) -> Vec<u8> {
    ch.to_le_bytes().to_vec()
}

/// Minimal SSH server: listens on TCP, accepts one connection, performs
/// SSH handshake (version exchange → KEXINIT → auth → channel open →
/// pty-req → shell), forks a child on a PTY, and relays data between
/// the TCP socket and the PTY master.
///
/// argv: `["sshd", PORT]` (default 22).
///
/// Data layout:
/// `[0]`    phase (0=init 1=accept 2=version 3=kex 4=auth 5=chan 6=fork 7=relay 8=x11-relay)
/// `[1]`    listen socket id
/// `[2]`    accepted socket id
/// `[3..5]` recv buf length (LE u16)
/// `[5]`    child forked flag (1=yes)
/// `[6..8]` master fd (LE u16)
/// `[8]`    relay sub-phase
/// `[9..13]` our channel id (LE u32)
/// `[13..17]` peer channel id (LE u32)
/// `[17]`   x11 state (0=none, 1=requested, 2=connected)
/// `[18..20]` x11 socket fd (LE u16)
/// `[20..36]` x11 cookie (16 bytes, MIT-MAGIC-COOKIE-1)
/// `[36..]` recv buffer
const SSH_RECV_BUF: usize = 36;
const SSH_BUF_CAP: usize = 1024;

pub fn sshd<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    if is_child(&ctx.data) {
        return ctx.exit(0);
    }

    // ── Phase 0: init ────────────────────────────────────────────────
    if ctx.data.is_empty() {
        let port: u16 = ctx.argv().get(1).and_then(|s| s.parse().ok()).unwrap_or(22);
        if ctx.net().is_none() {
            return Step::Exit(1);
        }
        let sock_id = match ctx.net().unwrap().socket(aerosls_proto::SOCK_STREAM) {
            Ok(id) => id,
            Err(_) => return Step::Exit(1),
        };
        let _ = ctx.setsockopt(
            sock_id,
            aerosls_proto::sockops::SOL_SOCKET,
            aerosls_proto::sockops::SO_REUSEADDR,
            &[1, 0, 0, 0],
        );
        if ctx.net().unwrap().bind(sock_id, 0, port).is_err() {
            return Step::Exit(1);
        }
        if ctx.net().unwrap().listen(sock_id).is_err() {
            return Step::Exit(1);
        }
        ctx.data.resize(SSH_RECV_BUF + SSH_BUF_CAP, 0);
        ctx.data[1] = sock_id as u8;
        ctx.data[0] = 1; // → accept
        return Step::Yield;
    }

    match ctx.data[0] {
        // ── Phase 1: accept ──────────────────────────────────────────
        1 => {
            let listen_id = ctx.data[1] as u32;
            match ctx.net().unwrap().poll(listen_id) {
                Ok(ev) if ev & 0x01 != 0 => {
                    let acc = match ctx.net().unwrap().accept(listen_id) {
                        Ok(id) => id,
                        Err(_) => return Step::Exit(1),
                    };
                    ctx.data[2] = acc as u8;
                    // Send server version string.
                    let ver = b"SSH-2.0-aerosls_0.1\r\n";
                    let _ = ctx.net().unwrap().send(acc, ver);
                    ctx.data[0] = 2; // → read client version
                    ctx.data[3] = 0; // recv buf len = 0
                    Step::Yield
                }
                _ => Step::Yield,
            }
        }
        // ── Phase 2: read client version ─────────────────────────────
        2 => {
            let acc = ctx.data[2] as u32;
            if !try_recv(ctx, acc) {
                return Step::Yield;
            }
            // Look for \n in the recv buffer.
            let end = find_byte(ctx, b'\n');
            if end.is_none() {
                return Step::Yield;
            }
            let end = end.unwrap();
            consume(ctx, end + 1);
            // Send KEXINIT.
            let kex = ssh_encode(20, &ssh_kexinit_payload());
            let _ = ctx.net().unwrap().send(acc, &kex);
            ctx.data[0] = 3; // → read client KEXINIT
            Step::Yield
        }
        // ── Phase 3: read client KEXINIT ────────────────────────────
        3 => {
            let acc = ctx.data[2] as u32;
            if !try_recv(ctx, acc) {
                return Step::Yield;
            }
            match ssh_decode(ctx_get_buf(ctx)) {
                Some((consumed, 20, _)) => {
                    consume(ctx, consumed);
                    // Send NEWKEYS (type 21, empty payload).
                    let newkeys = ssh_encode(21, &[]);
                    let _ = ctx.net().unwrap().send(acc, &newkeys);
                    ctx.data[0] = 4; // → read auth messages
                    Step::Yield
                }
                _ => Step::Yield,
            }
        }
        // ── Phase 4: read auth messages ─────────────────────────────
        4 => {
            let acc = ctx.data[2] as u32;
            if !try_recv(ctx, acc) {
                return Step::Yield;
            }
            match ssh_decode(ctx_get_buf(ctx)) {
                Some((consumed, 5, _payload)) => {
                    // SERVICE_REQUEST — respond with SERVICE_ACCEPT.
                    consume(ctx, consumed);
                    // payload: string service_name
                    let accept = ssh_encode(6, &ctx_get_buf_slice(ctx, consumed));
                    let _ = ctx.net().unwrap().send(acc, &accept);
                    Step::Yield
                }
                Some((consumed, 50, _)) => {
                    // USERAUTH_REQUEST — respond with USERAUTH_SUCCESS.
                    consume(ctx, consumed);
                    let success = ssh_encode(52, &[]);
                    let _ = ctx.net().unwrap().send(acc, &success);
                    ctx.data[0] = 5; // → channel setup
                    Step::Yield
                }
                Some((consumed, _, _)) => {
                    consume(ctx, consumed);
                    Step::Yield
                }
                None => Step::Yield,
            }
        }
        // ── Phase 5: channel setup ──────────────────────────────────
        5 => {
            let acc = ctx.data[2] as u32;
            if !try_recv(ctx, acc) {
                return Step::Yield;
            }
            match ssh_decode(ctx_get_buf(ctx)) {
                Some((consumed, 90, payload)) => {
                    // CHANNEL_OPEN (session).
                    consume(ctx, consumed);
                    // payload: uint32 recipient, string type, uint32 window, uint32 max_pkt
                    if payload.len() >= 4 {
                        let peer_ch = u32::from_le_bytes([
                            payload[0], payload[1], payload[2], payload[3],
                        ]);
                        let our_ch = 0u32;
                        ctx.data[9..13].copy_from_slice(&our_ch.to_le_bytes());
                        ctx.data[13..17].copy_from_slice(&peer_ch.to_le_bytes());
                        let conf = ssh_encode(
                            91,
                            &ssh_channel_open_conf_payload(peer_ch, our_ch, 65536, 32768),
                        );
                        let _ = ctx.net().unwrap().send(acc, &conf);
                    }
                    Step::Yield
                }
                Some((consumed, 98, payload)) => {
                    // CHANNEL_REQUEST (pty-req, x11-req, or shell).
                    consume(ctx, consumed);
                    if payload.len() >= 4 {
                        let ch = u32::from_le_bytes([
                            payload[0], payload[1], payload[2], payload[3],
                        ]);
                        let resp = ssh_encode(99, &ssh_channel_success_payload(ch));
                        let _ = ctx.net().unwrap().send(acc, &resp);
                        // Parse the request type string.
                        if payload.len() > 5 {
                            let str_len = u32::from_le_bytes([
                                payload[4], payload[5],
                                if payload.len() > 6 { payload[6] } else { 0 },
                                if payload.len() > 7 { payload[7] } else { 0 },
                            ]) as usize;
                            if payload.len() >= 8 + str_len {
                                let req = &payload[8..8 + str_len];
                                if req == b"x11-req" {
                                    // X11 forwarding requested — parse the cookie.
                                    // Payload after req string: want_reply(1) +
                                    // single_connection(1) + protocol(string) +
                                    // cookie(16 bytes) + screen(u32).
                                    let off = 8 + str_len;
                                    if payload.len() >= off + 2 + 4 + 4 + 16 + 4 {
                                        let proto_len_off = off + 2; // skip want_reply + single_connection
                                        let proto_len = u32::from_le_bytes([
                                            payload[proto_len_off],
                                            payload[proto_len_off + 1],
                                            payload[proto_len_off + 2],
                                            payload[proto_len_off + 3],
                                        ]) as usize;
                                        let cookie_off = proto_len_off + 4 + proto_len;
                                        if payload.len() >= cookie_off + 16 {
                                            ctx.data[20..36]
                                                .copy_from_slice(&payload[cookie_off..cookie_off + 16]);
                                        }
                                    }
                                    ctx.data[17] = 1; // x11 requested
                                } else if req == b"shell" {
                                    ctx.data[0] = 6; // → fork PTY
                                    return Step::Yield;
                                }
                            }
                        }
                    }
                    Step::Yield
                }
                Some((consumed, _, _)) => {
                    consume(ctx, consumed);
                    Step::Yield
                }
                None => Step::Yield,
            }
        }
        // ── Phase 6: fork PTY ───────────────────────────────────────
        6 => {
            // If X11 cookie was received, write it to /tmp/.Xauthority
            // so the child shell (and x11rb) can read it.
            if ctx.data[17] != 0 {
                let task = ctx.task;
                let cookie: [u8; 16] = [
                    ctx.data[20], ctx.data[21], ctx.data[22], ctx.data[23],
                    ctx.data[24], ctx.data[25], ctx.data[26], ctx.data[27],
                    ctx.data[28], ctx.data[29], ctx.data[30], ctx.data[31],
                    ctx.data[32], ctx.data[33], ctx.data[34], ctx.data[35],
                ];
                // Write cookie to /tmp/.Xauthority for the child shell.
                if let Ok(fd) = ctx.vfs().open(
                    task, "/tmp/.Xauthority",
                    aerosls_vfs::O_WRONLY | aerosls_vfs::O_CREAT | aerosls_vfs::O_TRUNC,
                    0o600,
                ) {
                    let _ = ctx.vfs().write(task, fd, &cookie);
                    let _ = ctx.vfs().close(task, fd);
                }
                // Emit xauth cookie to stdout for observability.
                let hex: Vec<u8> = cookie.iter()
                    .flat_map(|b| alloc::vec![
                        b"0123456789abcdef"[(*b >> 4) as usize],
                        b"0123456789abcdef"[(*b & 0xf) as usize],
                    ])
                    .collect();
                let msg = alloc::format!("xauth:{}\n", core::str::from_utf8(&hex).unwrap_or("?"));
                let _ = ctx.write_blocking(1, msg.as_bytes());
            }
            let (child, master_fd) = match ctx.forkpty() {
                Ok(r) => r,
                Err(_) => return Step::Exit(1),
            };
            let _ = child;
            ctx.data[5] = 1; // child forked
            ctx.data[6..8].copy_from_slice(&((master_fd & 0xFFFF) as u16).to_le_bytes());
            ctx.data[0] = 7; // → relay
            ctx.data[8] = 0; // relay sub-phase
            Step::Yield
        }
        // ── Phase 7: relay (socket ↔ PTY master) ───────────────────
        7 => {
            // If x11-req was received, open the X11 Unix socket.
            if ctx.data[17] == 1 {
                let task = ctx.task;
                if let Ok(x11_fd) = ctx.vfs().unix_socket(task) {
                    if ctx.vfs().unix_connect(task, x11_fd, "/tmp/.X11-unix/X0").is_ok() {
                        ctx.data[17] = 2; // x11 connected
                        ctx.data[18..20]
                            .copy_from_slice(&((x11_fd & 0xFFFF) as u16).to_le_bytes());
                        ctx.data[0] = 8; // → x11 relay
                        ctx.data[8] = 0; // sub-phase
                        return Step::Yield;
                    } else {
                        let _ = ctx.vfs().close(task, x11_fd);
                        ctx.data[17] = 0; // x11 failed, continue PTY relay
                    }
                } else {
                    ctx.data[17] = 0; // x11 failed, continue PTY relay
                }
            }
            let acc = ctx.data[2] as u32;
            let master_fd = u16::from_le_bytes([ctx.data[6], ctx.data[7]]) as u32;
            let sub = ctx.data[8];
            let task = ctx.task;

            match sub {
                0 => {
                    // Read from socket → write to PTY master.
                    match ctx.net().unwrap().poll(acc) {
                        Ok(ev) if ev & 0x01 != 0 => {
                            let mut buf = [0u8; 256];
                            match ctx.net().unwrap().recv(acc, &mut buf) {
                                Ok(0) => {
                                    let _ = ctx.vfs().close(task, master_fd);
                                    return Step::Done;
                                }
                                Ok(n) => {
                                    if let Some((_, 94, ch_payload)) =
                                        ssh_decode(&buf[..n])
                                    {
                                        if ch_payload.len() > 4 {
                                            let data = &ch_payload[5..];
                                            let _ = ctx.vfs().write(task, master_fd, data);
                                        }
                                    }
                                    ctx.data[8] = 0;
                                    Step::Yield
                                }
                                Err(_) => {
                                    let _ = ctx.vfs().close(task, master_fd);
                                    Step::Done
                                }
                            }
                        }
                        _ => {
                            ctx.data[8] = 2; // → read PTY master
                            Step::Yield
                        }
                    }
                }
                2 => {
                    // Read from PTY master → send to socket.
                    let mut buf = [0u8; 256];
                    match ctx.vfs().read(task, master_fd, &mut buf) {
                        Ok(0) => {
                            let _ = ctx.net().unwrap().shutdown(acc, 1);
                            Step::Done
                        }
                        Ok(n) => {
                            let our_ch = u32::from_le_bytes([
                                ctx.data[9], ctx.data[10],
                                ctx.data[11], ctx.data[12],
                            ]);
                            let pkt = ssh_encode(
                                94,
                                &ssh_channel_data_payload(our_ch, &buf[..n]),
                            );
                            let _ = ctx.net().unwrap().send(acc, &pkt);
                            ctx.data[8] = 0;
                            Step::Yield
                        }
                        Err(aerosls_vfs::Errno::EAgain) => {
                            ctx.data[8] = 0;
                            Step::Yield
                        }
                        Err(_) => {
                            let _ = ctx.net().unwrap().shutdown(acc, 1);
                            Step::Done
                        }
                    }
                }
                _ => {
                    ctx.data[8] = 0;
                    Step::Yield
                }
            }
        }
        // ── Phase 8: X11 relay (socket ↔ X11 Unix socket) ───────────
        8 => {
            let acc = ctx.data[2] as u32;
            let x11_fd = u16::from_le_bytes([ctx.data[18], ctx.data[19]]) as u32;
            let sub = ctx.data[8];
            let task = ctx.task;

            match sub {
                0 => {
                    // Read from SSH socket → write to X11 Unix socket.
                    match ctx.net().unwrap().poll(acc) {
                        Ok(ev) if ev & 0x01 != 0 => {
                            let mut buf = [0u8; 256];
                            match ctx.net().unwrap().recv(acc, &mut buf) {
                                Ok(0) => {
                                    let _ = ctx.vfs().close(task, x11_fd);
                                    return Step::Done;
                                }
                                Ok(n) => {
                                    if let Some((_, 94, ch_payload)) =
                                        ssh_decode(&buf[..n])
                                    {
                                        if ch_payload.len() > 4 {
                                            let data = &ch_payload[5..];
                                            let _ = ctx.vfs().write(task, x11_fd, data);
                                        }
                                    }
                                    ctx.data[8] = 0;
                                    Step::Yield
                                }
                                Err(_) => {
                                    let _ = ctx.vfs().close(task, x11_fd);
                                    Step::Done
                                }
                            }
                        }
                        _ => {
                            ctx.data[8] = 2; // → read X11 socket
                            Step::Yield
                        }
                    }
                }
                2 => {
                    // Read from X11 Unix socket → send as SSH CHANNEL_DATA.
                    let mut buf = [0u8; 256];
                    match ctx.vfs().read(task, x11_fd, &mut buf) {
                        Ok(0) => {
                            let _ = ctx.net().unwrap().shutdown(acc, 1);
                            Step::Done
                        }
                        Ok(n) => {
                            let our_ch = u32::from_le_bytes([
                                ctx.data[9], ctx.data[10],
                                ctx.data[11], ctx.data[12],
                            ]);
                            let pkt = ssh_encode(
                                94,
                                &ssh_channel_data_payload(our_ch, &buf[..n]),
                            );
                            let _ = ctx.net().unwrap().send(acc, &pkt);
                            ctx.data[8] = 0;
                            Step::Yield
                        }
                        Err(aerosls_vfs::Errno::EAgain) => {
                            ctx.data[8] = 0;
                            Step::Yield
                        }
                        Err(_) => {
                            let _ = ctx.net().unwrap().shutdown(acc, 1);
                            Step::Done
                        }
                    }
                }
                _ => {
                    ctx.data[8] = 0;
                    Step::Yield
                }
            }
        }
        _ => Step::Exit(1),
    }
}

/// Try to recv data into the sshd recv buffer. Returns true if data is available.
fn try_recv<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>, sock: u32) -> bool {
    let cur_len = u16::from_le_bytes([ctx.data[3], ctx.data[4]]) as usize;
    if cur_len >= SSH_BUF_CAP {
        return true; // buffer full, process what we have
    }
    let offset = SSH_RECV_BUF + cur_len;
    let cap = SSH_BUF_CAP - cur_len;
    let mut tmp = alloc::vec![0u8; cap];
    match ctx.net().unwrap().recv(sock, &mut tmp) {
        Ok(0) => false,
        Ok(n) => {
            let end = core::cmp::min(offset + n, SSH_RECV_BUF + SSH_BUF_CAP);
            ctx.data[offset..end].copy_from_slice(&tmp[..n]);
            let new_len = cur_len + n;
            ctx.data[3..5].copy_from_slice(&(new_len as u16).to_le_bytes());
            true
        }
        Err(_) => false,
    }
}

/// Find the first occurrence of `byte` in the recv buffer.
fn find_byte<K: Kernel, A: BufferAlloc>(ctx: &Ctx<'_, K, A>, byte: u8) -> Option<usize> {
    let len = u16::from_le_bytes([ctx.data[3], ctx.data[4]]) as usize;
    let buf = &ctx.data[SSH_RECV_BUF..SSH_RECV_BUF + len];
    buf.iter().position(|&b| b == byte)
}

/// Consume `n` bytes from the front of the recv buffer.
fn consume<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>, n: usize) {
    let cur_len = u16::from_le_bytes([ctx.data[3], ctx.data[4]]) as usize;
    let keep = cur_len.saturating_sub(n);
    if keep > 0 {
        // Shift remaining data to the front.
        let src = SSH_RECV_BUF + n;
        let dst = SSH_RECV_BUF;
        for i in 0..keep {
            ctx.data[dst + i] = ctx.data[src + i];
        }
    }
    ctx.data[3..5].copy_from_slice(&(keep as u16).to_le_bytes());
}

/// Get a slice of the recv buffer.
fn ctx_get_buf<'c, K: Kernel, A: BufferAlloc>(ctx: &'c Ctx<'_, K, A>) -> &'c [u8] {
    let len = u16::from_le_bytes([ctx.data[3], ctx.data[4]]) as usize;
    &ctx.data[SSH_RECV_BUF..SSH_RECV_BUF + len]
}

/// Get the first `n` bytes of the recv buffer (for forwarding service name).
fn ctx_get_buf_slice<K: Kernel, A: BufferAlloc>(ctx: &Ctx<'_, K, A>, n: usize) -> Vec<u8> {
    let len = u16::from_le_bytes([ctx.data[3], ctx.data[4]]) as usize;
    let end = core::cmp::min(n, len);
    ctx.data[SSH_RECV_BUF..SSH_RECV_BUF + end].to_vec()
}

/// `forkpty_test`: exercises `ctx.forkpty()`. Forks a child on a PTY,
/// the child writes "child-ok" to its stdout (the PTY slave), the parent
/// reads from the master. Writes "master=N" where N is the master fd.
pub fn forkpty_test<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    if is_child(&ctx.data) {
        // Child: we are connected to a PTY slave as fd 0/1/2.
        let _ = ctx.write_blocking(1, b"child-ok\n");
        return ctx.exit(0);
    }
    // Parent phases: 0 = fork+wait, 1 = read master + done.
    if ctx.data.is_empty() {
        ctx.data.push(0); // phase byte
    }
    match ctx.data[0] {
        0 => {
            let (child, master_fd) = match ctx.forkpty() {
                Ok(r) => r,
                Err(_) => return Step::Exit(1),
            };
            let msg = alloc::format!("master={}\n", master_fd);
            let _ = ctx.write_blocking(1, msg.as_bytes());
            // Save master_fd (2 bytes LE) after the phase byte.
            ctx.data.push((master_fd & 0xFF) as u8);
            ctx.data.push(((master_fd >> 8) & 0xFF) as u8);
            ctx.data[0] = 1;
            ctx.wait(child);
            match ctx.pm.wait(ctx.task, child) {
                aerosls_procmgr::WaitOutcome::Reaped(_) => {
                    // Child already exited; read immediately.
                }
                _ => return aerosls_procmgr::Step::Blocked(
                    aerosls_procmgr::BlockReason::WaitingChild(child),
                ),
            }
            // Fall through to phase 1.
            1
        }
        1 => 1,
        _ => return Step::Exit(1),
    };
    // Phase 1: read from master.
    let master_fd = ctx.data[1] as u32 | ((ctx.data[2] as u32) << 8);
    let task = ctx.task;
    let mut buf = [0u8; 64];
    if let Ok(n) = ctx.vfs().read(task, master_fd, &mut buf) {
        if n > 0 {
            let _ = ctx.write_blocking(1, &buf[..n]);
        }
    }
    Step::Done
}

/// Install the system applets into a proc manager (called by `boot()`).
// ── coreutils ────────────────────────────────────────────────────────────────

/// `ls [path]`: list directory entries. Prints one name per line.
pub fn ls<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let path = ctx.argv().get(1).cloned().unwrap_or_else(|| ".".to_string());
    let entries = match ctx.vfs().read_dir(task, &path) {
        Ok(e) => e,
        Err(e) => {
            report_err(ctx, "ls", &path, e);
            return Step::Exit(1);
        }
    };
    for ent in &entries {
        let line = alloc::format!("  {}\n", ent.name);
        let _ = ctx.write_blocking(1, line.as_bytes());
    }
    Step::Done
}

/// `mkdir path`: create a directory.
pub fn mkdir_applet<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let path = match ctx.argv().get(1) {
        Some(p) => p.clone(),
        None => {
            report_line(ctx, "mkdir: missing operand\n");
            return Step::Exit(1);
        }
    };
    match ctx.vfs().mkdir(task, &path, 0o755) {
        Ok(()) => Step::Done,
        Err(e) => {
            report_err(ctx, "mkdir", &path, e);
            Step::Exit(1)
        }
    }
}

/// `rm path`: remove a file (unlink). For directories, uses rmdir.
pub fn rm<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let path = match ctx.argv().get(1) {
        Some(p) => p.clone(),
        None => {
            report_line(ctx, "rm: missing operand\n");
            return Step::Exit(1);
        }
    };
    // Try unlink first; if it's a directory, try rmdir.
    if ctx.vfs().unlink(task, &path).is_err() {
        if let Err(e) = ctx.vfs().rmdir(task, &path) {
            report_err(ctx, "rm", &path, e);
            return Step::Exit(1);
        }
    }
    Step::Done
}

/// `mv src dst`: rename (move) a file or directory.
pub fn mv<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let src = match ctx.argv().get(1) {
        Some(p) => p.clone(),
        None => {
            report_line(ctx, "mv: missing operand\n");
            return Step::Exit(1);
        }
    };
    let dst = match ctx.argv().get(2) {
        Some(p) => p.clone(),
        None => {
            report_line(ctx, "mv: missing operand\n");
            return Step::Exit(1);
        }
    };
    match ctx.vfs().rename(task, &src, &dst) {
        Ok(()) => Step::Done,
        Err(e) => {
            report_err(ctx, "mv", &src, e);
            Step::Exit(1)
        }
    }
}

/// `cp src dst`: copy a file.
pub fn cp<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let src_path = ctx.argv().get(1).cloned();
    let dst_path = ctx.argv().get(2).cloned();
    let src_path = match src_path {
        Some(p) => p,
        None => {
            report_line(ctx, "cp: missing operand\n");
            return Step::Exit(1);
        }
    };
    let dst_path = match dst_path {
        Some(p) => p,
        None => {
            report_line(ctx, "cp: missing operand\n");
            return Step::Exit(1);
        }
    };
    let src_fd = match ctx.vfs().open(task, &src_path, O_RDONLY, 0) {
        Ok(f) => f,
        Err(e) => {
            report_err(ctx, "cp", &src_path, e);
            return Step::Exit(1);
        }
    };
    let dst_fd = match ctx.vfs().open(task, &dst_path, O_WRONLY | O_CREAT | O_TRUNC, 0o644) {
        Ok(f) => f,
        Err(e) => {
            let _ = ctx.vfs().close(task, src_fd);
            report_err(ctx, "cp", &dst_path, e);
            return Step::Exit(1);
        }
    };
    let mut buf = [0u8; 4096];
    loop {
        let n = match ctx.vfs().read(task, src_fd, &mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) => {
                let _ = ctx.vfs().close(task, src_fd);
                let _ = ctx.vfs().close(task, dst_fd);
                report_err(ctx, "cp", &src_path, e);
                return Step::Exit(1);
            }
        };
        let mut written = 0;
        while written < n {
            match ctx.vfs().write(task, dst_fd, &buf[written..n]) {
                Ok(k) => written += k,
                Err(e) => {
                    let _ = ctx.vfs().close(task, src_fd);
                    let _ = ctx.vfs().close(task, dst_fd);
                    report_err(ctx, "cp", &dst_path, e);
                    return Step::Exit(1);
                }
            }
        }
    }
    let _ = ctx.vfs().close(task, src_fd);
    let _ = ctx.vfs().close(task, dst_fd);
    Step::Done
}

/// `touch path`: create a file if it doesn't exist, or update its
/// timestamp (v1: just open+close with O_CREAT).
pub fn touch<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let path = match ctx.argv().get(1) {
        Some(p) => p.clone(),
        None => {
            report_line(ctx, "touch: missing operand\n");
            return Step::Exit(1);
        }
    };
    match ctx.vfs().open(task, &path, O_WRONLY | O_CREAT, 0o644) {
        Ok(fd) => {
            let _ = ctx.vfs().close(task, fd);
            Step::Done
        }
        Err(e) => {
            report_err(ctx, "touch", &path, e);
            Step::Exit(1)
        }
    }
}

/// Write all of `bytes` to fd 1; returns false on a write error.
fn write_stdout<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>, bytes: &[u8]) -> bool {
    let task = ctx.task;
    let mut off = 0usize;
    while off < bytes.len() {
        match ctx.vfs().write(task, 1, &bytes[off..]) {
            Ok(0) => return false,
            Ok(n) => off += n,
            Err(_) => return false,
        }
    }
    true
}

/// `printf FORMAT [ARG...]`: format bytes to stdout.
/// Supports %s %d %i %u %o %x %X %c %%, flags - 0 +, width, and the
/// escapes \n \t \r \\ \" \a \b \f \v and \xHH / \0NNN. The format is
/// reused while arguments remain.
pub fn printf<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let args: Vec<String> = ctx.argv().to_vec();
    let fmt = match args.get(1) {
        Some(f) => f.clone(),
        None => {
            report_line(ctx, "printf: missing operand\n");
            return Step::Exit(1);
        }
    };
    let mut out: Vec<u8> = Vec::new();
    let mut argi = 2usize;
    loop {
        let start_argi = argi;
        let fb = fmt.as_bytes();
        let mut i = 0usize;
        while i < fb.len() {
            match fb[i] {
                b'\\' => {
                    i += 1;
                    if i >= fb.len() {
                        out.push(b'\\');
                        break;
                    }
                    match fb[i] {
                        b'n' => { out.push(b'\n'); i += 1; }
                        b't' => { out.push(b'\t'); i += 1; }
                        b'r' => { out.push(b'\r'); i += 1; }
                        b'a' => { out.push(7); i += 1; }
                        b'b' => { out.push(8); i += 1; }
                        b'f' => { out.push(12); i += 1; }
                        b'v' => { out.push(11); i += 1; }
                        b'\\' => { out.push(b'\\'); i += 1; }
                        b'"' => { out.push(b'"'); i += 1; }
                        b'x' => {
                            i += 1;
                            let mut v = 0u8;
                            let mut n = 0;
                            while i < fb.len() && n < 2 {
                                if let Some(d) = (fb[i] as char).to_digit(16) {
                                    v = v * 16 + d as u8;
                                    i += 1;
                                    n += 1;
                                } else {
                                    break;
                                }
                            }
                            out.push(v);
                        }
                        b'0'..=b'7' => {
                            let mut v = 0u8;
                            let mut n = 0;
                            while i < fb.len() && n < 3 && (b'0'..=b'7').contains(&fb[i]) {
                                v = v * 8 + (fb[i] - b'0');
                                i += 1;
                                n += 1;
                            }
                            out.push(v);
                        }
                        other => { out.push(other); i += 1; }
                    }
                }
                b'%' => {
                    i += 1;
                    if i >= fb.len() {
                        out.push(b'%');
                        break;
                    }
                    if fb[i] == b'%' {
                        out.push(b'%');
                        i += 1;
                        continue;
                    }
                    let mut left = false;
                    let mut zero = false;
                    let mut plus = false;
                    while i < fb.len() {
                        match fb[i] {
                            b'-' => { left = true; i += 1; }
                            b'0' => { zero = true; i += 1; }
                            b'+' => { plus = true; i += 1; }
                            b' ' => { i += 1; }
                            _ => break,
                        }
                    }
                    let mut width = 0usize;
                    while i < fb.len() && fb[i].is_ascii_digit() {
                        width = width * 10 + (fb[i] - b'0') as usize;
                        i += 1;
                    }
                    let mut prec: Option<usize> = None;
                    if i < fb.len() && fb[i] == b'.' {
                        i += 1;
                        let mut p = 0usize;
                        while i < fb.len() && fb[i].is_ascii_digit() {
                            p = p * 10 + (fb[i] - b'0') as usize;
                            i += 1;
                        }
                        prec = Some(p);
                    }
                    if i >= fb.len() {
                        out.push(b'%');
                        break;
                    }
                    let conv = fb[i];
                    i += 1;
                    let arg = if argi < args.len() {
                        let a = args[argi].clone();
                        argi += 1;
                        a
                    } else {
                        String::new()
                    };
                    let mut s = match conv {
                        b'c' => {
                            let mut v = Vec::new();
                            v.push(arg.as_bytes().first().copied().unwrap_or(0));
                            v
                        }
                        b's' => {
                            let mut v = arg.as_bytes().to_vec();
                            if let Some(p) = prec {
                                if v.len() > p {
                                    v.truncate(p);
                                }
                            }
                            v
                        }
                        b'd' | b'i' => {
                            let v: i64 = arg.trim().parse().unwrap_or(0);
                            let mut t = alloc::format!("{}", v.unsigned_abs()).into_bytes();
                            if v < 0 {
                                t.insert(0, b'-');
                            } else if plus {
                                t.insert(0, b'+');
                            }
                            t
                        }
                        b'u' => {
                            let v: u64 = arg.trim().parse().unwrap_or(0);
                            alloc::format!("{}", v).into_bytes()
                        }
                        b'o' => {
                            let v: u64 = arg.trim().parse().unwrap_or(0);
                            alloc::format!("{:o}", v).into_bytes()
                        }
                        b'x' => {
                            let v: u64 = arg.trim().parse().unwrap_or(0);
                            alloc::format!("{:x}", v).into_bytes()
                        }
                        b'X' => {
                            let v: u64 = arg.trim().parse().unwrap_or(0);
                            alloc::format!("{:X}", v).into_bytes()
                        }
                        other => {
                            let mut t = Vec::new();
                            t.push(b'%');
                            t.push(other);
                            t
                        }
                    };
                    let is_num = matches!(conv, b'd' | b'i' | b'u' | b'o' | b'x' | b'X');
                    if is_num {
                        if let Some(p) = prec {
                            let digits_start = if s.first() == Some(&b'-') || s.first() == Some(&b'+') { 1 } else { 0 };
                            let cur = s.len() - digits_start;
                            if cur < p {
                                let pad: Vec<u8> = core::iter::repeat(b'0').take(p - cur).collect();
                                s.splice(digits_start..digits_start, pad);
                            }
                        }
                    }
                    if width > s.len() {
                        let padn = width - s.len();
                        if left {
                            s.extend(core::iter::repeat(b' ').take(padn));
                        } else if zero && is_num {
                            let at = if s.first() == Some(&b'-') || s.first() == Some(&b'+') { 1 } else { 0 };
                            let pad: Vec<u8> = core::iter::repeat(b'0').take(padn).collect();
                            s.splice(at..at, pad);
                        } else {
                            let mut padded: Vec<u8> = core::iter::repeat(b' ').take(padn).collect();
                            padded.extend_from_slice(&s);
                            s = padded;
                        }
                    }
                    out.extend_from_slice(&s);
                }
                b => {
                    out.push(b);
                    i += 1;
                }
            }
        }
        // Stop when the format consumed no argument (no conversions or no
        // more arguments), otherwise repeat it for the remaining arguments.
        if argi == start_argi || argi >= args.len() {
            break;
        }
    }
    if !write_stdout(ctx, &out) {
        return Step::Exit(1);
    }
    Step::Exit(0)
}

/// `test EXPR` / `[ EXPR ]`: evaluate a condition and exit 0 (true), 1
/// (false) or 2 (error). Supports !, -a, -o, parentheses, file tests
/// (-e -f -d -s -r -w -x), string ops (= != -z -n) and integer ops.
pub fn test_applet<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let args: Vec<String> = ctx.argv().to_vec();
    let is_bracket = args.first().map(|s| s.as_str()) == Some("[");
    let end = if is_bracket {
        if args.last().map(|s| s.as_str()) != Some("]") {
            report_line(ctx, "[: missing ]\n");
            return Step::Exit(2);
        }
        args.len() - 1
    } else {
        args.len()
    };
    let expr = &args[1..end];
    let mut i = 0usize;
    match test_or(ctx, expr, &mut i) {
        Ok(v) if i == expr.len() => Step::Exit(if v { 0 } else { 1 }),
        _ => {
            report_line(ctx, "test: invalid expression\n");
            Step::Exit(2)
        }
    }
}

fn test_or<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    a: &[String],
    i: &mut usize,
) -> Result<bool, ()> {
    let mut v = test_and(ctx, a, i)?;
    while *i < a.len() && a[*i] == "-o" {
        *i += 1;
        let r = test_and(ctx, a, i)?;
        v = v || r;
    }
    Ok(v)
}

fn test_and<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    a: &[String],
    i: &mut usize,
) -> Result<bool, ()> {
    let mut v = test_not(ctx, a, i)?;
    while *i < a.len() && a[*i] == "-a" {
        *i += 1;
        let r = test_not(ctx, a, i)?;
        v = v && r;
    }
    Ok(v)
}

fn test_not<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    a: &[String],
    i: &mut usize,
) -> Result<bool, ()> {
    if *i < a.len() && a[*i] == "!" {
        *i += 1;
        return Ok(!test_not(ctx, a, i)?);
    }
    test_primary(ctx, a, i)
}

fn test_primary<K: Kernel, A: BufferAlloc>(
    ctx: &mut Ctx<'_, K, A>,
    a: &[String],
    i: &mut usize,
) -> Result<bool, ()> {
    if *i >= a.len() {
        return Err(());
    }
    if a[*i] == "(" {
        *i += 1;
        let v = test_or(ctx, a, i)?;
        if *i >= a.len() || a[*i] != ")" {
            return Err(());
        }
        *i += 1;
        return Ok(v);
    }
    let tok = a[*i].as_str();
    // Unary file and string operators.
    if matches!(tok, "-e" | "-f" | "-d" | "-s" | "-r" | "-w" | "-x" | "-z" | "-n") {
        if *i + 1 >= a.len() {
            return Err(());
        }
        let arg = a[*i + 1].as_str();
        *i += 2;
        return match tok {
            "-z" => Ok(arg.is_empty()),
            "-n" => Ok(!arg.is_empty()),
            _ => {
                let task = ctx.task;
                let st = ctx.vfs().stat(task, arg);
                match tok {
                    "-e" => Ok(st.is_ok()),
                    "-f" => Ok(st.map(|s| s.ty == FileType::File).unwrap_or(false)),
                    "-d" => Ok(st.map(|s| s.ty == FileType::Dir).unwrap_or(false)),
                    "-s" => Ok(st.map(|s| s.size > 0).unwrap_or(false)),
                    _ => Ok(st.is_ok()),
                }
            }
        };
    }
    // Binary operator: lhs op rhs.
    if *i + 2 < a.len() {
        let op = a[*i + 1].as_str();
        if matches!(op, "=" | "==" | "!=" | "-eq" | "-ne" | "-lt" | "-le" | "-gt" | "-ge") {
            let lhs = a[*i].as_str();
            let rhs = a[*i + 2].as_str();
            *i += 3;
            return match op {
                "=" | "==" => Ok(lhs == rhs),
                "!=" => Ok(lhs != rhs),
                _ => {
                    let l: i64 = lhs.trim().parse().map_err(|_| ())?;
                    let r: i64 = rhs.trim().parse().map_err(|_| ())?;
                    Ok(match op {
                        "-eq" => l == r,
                        "-ne" => l != r,
                        "-lt" => l < r,
                        "-le" => l <= r,
                        "-gt" => l > r,
                        _ => l >= r,
                    })
                }
            };
        }
    }
    // One argument: true when non-empty.
    *i += 1;
    Ok(!tok.is_empty())
}

/// `rmdir DIR`: remove an empty directory.
pub fn rmdir<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let task = ctx.task;
    let path = match ctx.argv().get(1) {
        Some(p) => p.clone(),
        None => {
            report_line(ctx, "rmdir: missing operand\n");
            return Step::Exit(1);
        }
    };
    match ctx.vfs().rmdir(task, &path) {
        Ok(()) => Step::Done,
        Err(e) => {
            report_err(ctx, "rmdir", &path, e);
            Step::Exit(1)
        }
    }
}

/// `ln TARGET LINKNAME`: create a hard link to a file.
pub fn ln<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let args: Vec<String> = ctx.argv().to_vec();
    let mut i = 1usize;
    while i < args.len() && args[i].starts_with('-') && args[i] != "-" {
        if args[i] == "-s" {
            report_line(ctx, "ln: -s: Operation not supported\n");
            return Step::Exit(1);
        }
        if args[i] == "--" {
            i += 1;
            break;
        }
        let bad = args[i].clone();
        let msg = alloc::format!("ln: invalid option: {}\n", bad);
        report_line(ctx, &msg);
        return Step::Exit(1);
    }
    if args.len() - i < 2 {
        report_line(ctx, "ln: missing operand\n");
        return Step::Exit(1);
    }
    let target = args[i].clone();
    let link = args[i + 1].clone();
    let task = ctx.task;
    match ctx.vfs().link(task, &target, &link) {
        Ok(()) => Step::Done,
        Err(e) => {
            report_err(ctx, "ln", &target, e);
            Step::Exit(1)
        }
    }
}

/// Parse an octal mode (e.g. 755, 0644); None when the spec is symbolic.
fn parse_octal_mode(spec: &str) -> Option<u16> {
    if spec.is_empty() || !spec.bytes().all(|b| (b'0'..=b'7').contains(&b)) {
        return None;
    }
    u16::from_str_radix(spec, 8).ok().filter(|m| *m <= 0o7777)
}

/// Apply a symbolic mode clause list (u+x, go-w, a=rx) to `cur`.
fn apply_symbolic_mode(cur: u16, spec: &str) -> Option<u16> {
    let mut mode = cur & 0o7777;
    let mut any = false;
    for clause in spec.split(',') {
        let b = clause.as_bytes();
        let mut i = 0usize;
        let mut who = 0u16;
        while i < b.len() {
            match b[i] {
                b'u' => who |= 0o700,
                b'g' => who |= 0o070,
                b'o' => who |= 0o007,
                b'a' => who |= 0o777,
                _ => break,
            }
            i += 1;
        }
        if who == 0 {
            who = 0o777;
        }
        if i >= b.len() || !matches!(b[i], b'+' | b'-' | b'=') {
            return None;
        }
        let op = b[i];
        i += 1;
        let mut perms = 0u16;
        while i < b.len() {
            match b[i] {
                b'r' => perms |= 0o444,
                b'w' => perms |= 0o222,
                b'x' | b'X' => perms |= 0o111,
                b's' | b't' => {}
                _ => return None,
            }
            i += 1;
        }
        let bits = perms & who;
        match op {
            b'+' => mode |= bits,
            b'-' => mode &= !bits,
            _ => {
                mode &= !who;
                mode |= bits;
            }
        }
        any = true;
    }
    if any { Some(mode) } else { None }
}

/// `chmod MODE FILE...`: numeric octal or symbolic mode changes.
pub fn chmod<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    let args: Vec<String> = ctx.argv().to_vec();
    if args.len() < 2 {
        report_line(ctx, "chmod: missing operand\n");
        return Step::Exit(1);
    }
    if args.len() < 3 {
        report_line(ctx, "chmod: missing operand\n");
        return Step::Exit(1);
    }
    let spec = args[1].clone();
    let task = ctx.task;
    let octal = parse_octal_mode(&spec);
    let mut ok = true;
    for path in &args[2..] {
        let mode = if let Some(m) = octal {
            Some(m)
        } else {
            match ctx.vfs().stat(task, path) {
                Ok(st) => match apply_symbolic_mode(st.mode, &spec) {
                    Some(m) => Some(m),
                    None => {
                        report_line(ctx, "chmod: invalid mode\n");
                        return Step::Exit(1);
                    }
                },
                Err(e) => {
                    report_err(ctx, "chmod", path, e);
                    ok = false;
                    continue;
                }
            }
        };
        if let Some(m) = mode {
            if let Err(e) = ctx.vfs().chmod(task, path, m) {
                report_err(ctx, "chmod", path, e);
                ok = false;
            }
        }
    }
    if ok { Step::Done } else { Step::Exit(1) }
}

/// `nettest`: exercises the POSIX→network RPC path by creating a TCP
/// socket, binding, listening, and polling to verify the full NET_*
/// protocol round-trip.  Uses ctx.net() (installed by boot via
/// proc.set_net) so it works from any task including fork children.
///
/// All net ops are collected inside a scope that borrows `net`, then
/// the result is written to stdout after the borrow is released
/// (avoids E0499: cannot borrow ctx as mutable more than once).
/// 1 once the NET_INFO handshake has succeeded, 0 otherwise. Declared here
/// (not in the feature-gated `entry` module) so the host lib build compiles;
/// `entry::posix_net_info_handshake` sets it to 1 on success.
#[used]
pub static mut NETBOOT_OK: u32 = 0;

/// `netcheck`: exits 0 if the NET_INFO handshake succeeded, 1 if it failed
/// or was skipped. init.rc runs it before `nettest`; the script runner
/// stops on a nonzero exit, so a failed network bring-up aborts the boot
/// script instead of just logging.
pub fn netcheck<K: Kernel, A: BufferAlloc>(_ctx: &mut Ctx<'_, K, A>) -> Step {
    Step::Exit(if unsafe { NETBOOT_OK } == 1 { 0 } else { 1 })
}

pub fn nettest<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    extern "C" { fn posix_serial_print(data: *const u8, len: u32); }
    fn swrite(s: &[u8]) {
        unsafe { posix_serial_print(s.as_ptr(), s.len() as u32); }
    }
    let net = match ctx.net() {
        Some(n) => n,
        None => {
            swrite(b"[nettest] FAIL: no network driver\n");
            return Step::Exit(1);
        }
    };

    // Listener socket: socket -> bind -> listen.
    swrite(b"[nettest] listener: socket(TCP)\n");
    let lsn = match net.socket(aerosls_proto::SOCK_STREAM) {
        Ok(id) => id,
        Err(e) => {
            swrite(b"[nettest] FAIL: listener socket()\n");
            return Step::Exit(1);
        }
    };
    swrite(b"[nettest] listener: bind(9999)\n");
    if let Err(e) = net.bind(lsn, 0, 9999) {
        swrite(b"[nettest] FAIL: listener bind()\n");
        net.close_socket(lsn).ok();
        return Step::Exit(1);
    }
    swrite(b"[nettest] listener: listen()\n");
    if let Err(e) = net.listen(lsn) {
        swrite(b"[nettest] FAIL: listener listen()\n");
        net.close_socket(lsn).ok();
        return Step::Exit(1);
    }
    swrite(b"[nettest] PASS: listener ready on :9999\n");

    // Client socket: socket -> connect to the listener.
    swrite(b"[nettest] client: socket(TCP)\n");
    let cln = match net.socket(aerosls_proto::SOCK_STREAM) {
        Ok(id) => id,
        Err(e) => {
            swrite(b"[nettest] FAIL: client socket()\n");
            net.close_socket(lsn).ok();
            return Step::Exit(1);
        }
    };
    swrite(b"[nettest] client: connect(10.0.2.15:9999)\n");
    match net.connect(cln, 0x0A00020F, 9999) {
        Ok(()) => swrite(b"[nettest] PASS: connect(10.0.2.15:9999)\n"),
        Err(e) => {
            swrite(b"[nettest] FAIL: connect()\n");
            net.close_socket(cln).ok();
            net.close_socket(lsn).ok();
            return Step::Exit(1);
        }
    }

    // Accept the pending connection on the listener. The accepted
    // socket owns the listener's local address, so it must be closed
    // too: leaving it live keeps :9999 bound after this test and makes
    // the next bind (the M1 probe's watchdog rerun) fail EADDRINUSE.
    swrite(b"[nettest] listener: accept()\n");
    let mut accepted = None;
    match net.accept(lsn) {
        Ok(peer) => {
            accepted = Some(peer);
            swrite(b"[nettest] PASS: accept()\n");
        }
        Err(e) => {
            swrite(b"[nettest] FAIL: accept()\n");
        }
    }

    if let Some(peer) = accepted {
        net.close_socket(peer).ok();
    }
    net.close_socket(cln).ok();
    net.close_socket(lsn).ok();
    swrite(b"[nettest] PASS: shutdown+close\n");
    swrite(b"[nettest] ALL DONE\n");
    Step::Exit(0)
}

/// `irqtest`: Driver SDK ABI v0.1 s4.3/4.4 acceptance demo. The POSIX
/// manifest declares a CAP_TYPE_IRQ cap ("irq.timer.0", vector 32 — the
/// LAPIC timer edge), minted by cap_create_sidecar at spawn. irqtest finds
/// that slot by trial-bind (k_irq_bind returns the type/rights error for
/// every non-IRQ slot and success on the IRQ cap, stamping it REVOKED),
/// then parks on the notification channel: the kernel's timer_irq_handler
/// calls cap_irq_notify(32) every tick (~10 ms), which enqueues one byte
/// (= 32) on the bound channel, wakes us, and EOIs. 50 delivered edges
/// proves edge-to-channel delivery on the real target. Bounded (the
/// init.rc runner waits for children, so an endless park would stall the
/// boot script); a 1 s per-wait timeout fails fast if the path is broken.
pub fn irqtest<K: Kernel, A: BufferAlloc>(_ctx: &mut Ctx<'_, K, A>) -> Step {
    // Output from this task goes straight to the UART's THR via the IO cap
    // (k_io_out): 165 syscall prints from the irqtest task are dropped
    // under the timer/loopback load (observed: every irqtest 165 line in
    // the phase-1 window vanished while nettest's and the kernel's
    // survived). Direct port I/O is proven from this exact context (Phase
    // 2's MCR/IER probes and THR writes). \n -> \r\n like the kernel's
    // serial print does.
    // All output goes through a pending ring that the main loop's pump
    // drains via serial_write_raw (the 165 path): serial calls made from
    // this task inside the IRQ-delivery windows are dropped on the wire,
    // while the identical calls from the pump (and from nettest's task)
    // always survive. The byte-string literals passed here are 'static,
    // so deferring the pointer+len across a k_yield is safe.
    fn swrite(s: &[u8]) {
        unsafe {
            let tail = (IRQTEST_TX_TAIL + 1) % 256;
            if tail != IRQTEST_TX_HEAD {
                IRQTEST_TX_RING[IRQTEST_TX_TAIL as usize] = (s.as_ptr(), s.len() as u32);
                IRQTEST_TX_TAIL = tail;
            }
        }
        unsafe { k_yield(); }
    }

    fn wait_recv(chan: u16, timeout_ns: u64) -> Option<IrqRecvOut> {
        let mut wout = IrqWaitOut {
            idx: 0,
            kind: 0,
            pad: 0,
        };
        // k_chan_wait can return CAP_ERR_TIMEOUT on a *spurious* wake:
        // any IRQ that interrupts the park hlt re-polls the channel empty
        // and aborts the wait even though the deadline has NOT elapsed (the
        // kernel does not re-park across the wake). The edge we need lands
        // within a tick or two, so retry a few times before giving up.
        let mut attempt = 0u32;
        loop {
            let rc =
                unsafe { k_chan_wait(&(chan as u32), 1, timeout_ns, &mut wout) };
            if rc == 0 {
                break;
            }
            attempt += 1;
            if attempt >= 5 {
                return None;
            }
        }
        let mut buf = [0u8; 8];
        let mut rout = IrqRecvOut {
            kind: 0,
            flags: 0,
            tag: 0,
            len: 0,
            n_caps: 0,
            needed: 0,
        };
        if unsafe {
            k_chan_recv(
                chan as u32,
                buf.as_mut_ptr(),
                buf.len() as u32,
                core::ptr::null_mut(),
                0,
                &mut rout,
            )
        } != 0
        {
            return None;
        }
        Some(rout)
    }

    // Hexify one byte for FAIL-time diagnostics ("uXX"). Defined at
    // function scope so the identify-FAIL branch can use it too.
    fn hexb(v: u32) -> &'static [u8; 3] {
        // The TX ring stores bare pointers drained later, so the
        // buffer must outlive this frame — a stack array is a
        // use-after-return (observed: every hexb chunk vanished).
        #[used]
        static mut HX: [u8; 3] = [0u8; 3];
        let n = (v & 0xff) as u8;
        let h = b"0123456789abcdef";
        unsafe {
            HX = [b'u', h[(n >> 4) as usize], h[(n & 0xf) as usize]];
            &HX
        }
    }

    // Release every bound vector before exiting. Leaving the timer/serial
    // vectors armed keeps cap_irq_notify firing into this task ~100x/s and
    // lets a timer edge race the shell's fork (which clones this cap table
    // and ~2200 address-space frames); on the respawned instance that race
    // showed up as a post-ready wild-jump crash and a hang before the
    // prompt. SYS_IRQ_UNBIND disarms the ISR path and frees the vector.
    fn unbind_all(chans: &[u16; 2], n_bound: usize) {
        for c in chans[..n_bound].iter() {
            if *c != 0xFFFF {
                unsafe {
                    k_irq_unbind(*c);
                }
            }
        }
    }

    // ── Phase 0: bind every manifest IRQ cap (timer 32, serial 36) ─────
    swrite(b"[irqtest] binding manifest IRQ caps...\n");
    let mut chans: [u16; 2] = [0xFFFF; 2];
    let mut n_bound = 0usize;
    for s in 0u32..32u32 {
        if n_bound >= 2 {
            break;
        }
        let mut cr: u16 = 0xFFFF;
        if unsafe { k_irq_bind(s, 0, &mut cr) } == 0 {
            chans[n_bound] = cr;
            n_bound += 1;
        }
    }
    if n_bound == 0 {
        swrite(b"[irqtest] FAIL: no bindable IRQ cap in table\n");
        return Step::Exit(1);
    }

    // Find the UART IO cap by trial-scan: k_io_out returns the type error
    // for every non-IO cap and succeeds on a writable IO cap. Write IER
    // (offset 1) = 0, not THR (offset 0), so no byte goes to the serial
    // line before loopback is enabled. Only needed for the serial phase
    // (a second IRQ cap present).
    let mut uart: Option<u32> = None;
    if n_bound >= 2 {
        for s in 0u32..32u32 {
            if unsafe { k_io_out(s, 1, 1, 0) } == 0 {
                uart = Some(s);
                break;
            }
        }
        if uart.is_none() {
            swrite(b"[irqtest] FAIL: no UART IO cap in table\n");
            return Step::Exit(1);
        }
    }

    // Set the serial line up BEFORE identifying channels: the 16550 runs
    // in LOOPBACK (MCR bit 4) with the received-data interrupt enabled
    // (IER bit 0). k_irq_bind already programmed the IO-APIC RTE for pin
    // 4 (vector 36), so each transmitted byte is received by our own
    // UART and asserts IRQ4 -> cap_irq_notify(36) -> this channel.
    if let Some(u) = uart {
        unsafe {
            k_io_out(u, 4, 1, 0x10); // MCR (offset 4) = loopback on
            k_io_out(u, 1, 1, 0x01); // IER = received-data interrupt
            k_io_out(u, 0, 1, 0x41); // THR = 'A': the first edge
        }
    }

    // Identify each channel by the tag the kernel stamps (payload and tag
    // both equal the vector: 32 = LAPIC timer, 36 = serial IRQ4).
    let mut chan32: u16 = 0xFFFF;
    let mut chan36: u16 = 0xFFFF;
    for &c in chans[..n_bound].iter() {
        // Retry a silent channel with a fresh edge: under
        // -accel tcg,thread=multi the first loopback edge can be lost
        // end-to-end (observed once: pin 4 unmasked and THR written, the
        // identify wait never saw a notification). Drain the FIFO (line
        // low) and re-write THR for a fresh 0->1 edge; the post-identify
        // drain removes any duplicates before phase 2's exact-10 count.
        let mut r = wait_recv(c, 300_000_000);
        let mut edge_retry = 0u32;
        while r.is_none() && edge_retry < 2 {
            if let Some(u) = uart {
                let mut v: u32 = 0;
                let _ = unsafe { k_io_in(u, 0, 1, &mut v) };
                unsafe { k_io_out(u, 0, 1, 0x41) };
            }
            r = wait_recv(c, 300_000_000);
            edge_retry += 1;
        }
        if let Some(r) = r {
            match r.tag {
                32 => chan32 = c,
                36 => {
                    chan36 = c;
                    // Drain RBR so the UART deasserts IRQ4 (edge demotion),
                    // then re-arm the pin (the ISR self-masks on delivery).
                    let mut v: u32 = 0;
                    let _ = unsafe { k_io_in(uart.unwrap(), 0, 1, &mut v) };
                    swrite(b"[irqtest] id-rearm\n");
                    let rc = unsafe { k_irq_mask(c, 0) };
                    swrite(b"[irqtest] id-rearm rc=");
                    swrite(match rc {
                        0 => b"0",
                        _ => b"E",
                    });
                    swrite(b"\n");
                }
                t => {
                    // Loopback is still ON here; reset so the FAIL text is
                    // not swallowed (see the post-identify reset comment).
                    if let Some(u) = uart {
                        unsafe {
                            k_io_out(u, 1, 1, 0);
                            k_io_out(u, 4, 1, 0);
                        }
                    }
                    swrite(b"[irqtest] FAIL: unexpected notification tag\n");
                    return Step::Exit(1);
                }
            }
        }
    }
    // Drain extra queued serial notifications left by the identify
    // edge-retries so phase 2's exact-10 accounting starts clean.
    if chan36 != 0xFFFF {
        let mut buf = [0u8; 8];
        let mut rout = IrqRecvOut {
            kind: 0,
            flags: 0,
            tag: 0,
            len: 0,
            n_caps: 0,
            needed: 0,
        };
        for _ in 0..8 {
            if unsafe {
                k_chan_recv(
                    chan36 as u32,
                    buf.as_mut_ptr(),
                    buf.len() as u32,
                    core::ptr::null_mut(),
                    0,
                    &mut rout,
                )
            } != 0
            {
                break;
            }
        }
    }
    if chan32 == 0xFFFF {
        // Loopback is still ON here (phase 2 reuses it); reset IER/MCR so
        // the ring-drained FAIL text reaches the wire — a loopbacked THR
        // write never leaves the chip, so a FAIL would look like a stall.
        if let Some(u) = uart {
            unsafe {
                k_io_out(u, 1, 1, 0); // IER off
                k_io_out(u, 4, 1, 0); // MCR loopback off
            }
        }
        swrite(b"[irqtest] FAIL: timer vector 32 never delivered\n");
        return Step::Exit(1);
    }
    if chan36 == 0xFFFF && n_bound >= 2 {
        if let Some(u) = uart {
            unsafe {
                // Read MCR/IER/LSR BEFORE resetting loopback: LSR RX-ready
                // (bit 0) set = the byte DID loop back and the notify path
                // dropped it; clear = the edge was never created (TCG loss).
                let mut dmcr: u32 = 0;
                let mut dier: u32 = 0;
                let mut dlsr: u32 = 0;
                let _ = k_io_in(u, 4, 1, &mut dmcr);
                let _ = k_io_in(u, 1, 1, &mut dier);
                let _ = k_io_in(u, 5, 1, &mut dlsr);
                swrite(b"[irqtest] DBG MCR ");
                swrite(hexb(dmcr));
                swrite(b" IER ");
                swrite(hexb(dier));
                swrite(b" LSR ");
                swrite(hexb(dlsr));
                swrite(b"\n");
                k_io_out(u, 1, 1, 0); // IER off
                k_io_out(u, 4, 1, 0); // MCR loopback off
            }
        }
        swrite(b"[irqtest] FAIL: serial vector 36 never delivered\n");
        return Step::Exit(1);
    }

    // ── Phase 1: the LAPIC timer edge (vector 32) ───────────────────────
    let mut received: u32 = 0;
    for _ in 0..50 {
        match wait_recv(chan32, 1_000_000_000) {
            Some(r) if r.tag == 32 => {}
            _ => {
                swrite(b"[irqtest] FAIL: timer tick lost\n");
                return Step::Exit(1);
            }
        }
        received += 1;
        match received {
            10 => swrite(b"[irqtest] tick 10\n"),
            20 => swrite(b"[irqtest] tick 20\n"),
            30 => swrite(b"[irqtest] tick 30\n"),
            40 => swrite(b"[irqtest] tick 40\n"),
            50 => swrite(b"[irqtest] tick 50\n"),
            _ => {}
        }
    }
    swrite(b"[irqtest] PASS: 50/50 timer edges delivered\n");

    // ── Phase 2: the serial port's IRQ4 (vector 36) ─────────────────────
    // The 16550 is driven in LOOPBACK (MCR bit 4) with the received-data
    // interrupt enabled (IER bit 0): each byte we transmit is received by
    // our own UART, which asserts IRQ4. k_irq_bind lazily programmed the
    // IO-APIC RTE (pin 4, vector 36), so the edge reaches the channel.
    if chan36 != 0xFFFF {
        let uart = uart.unwrap();
        /* UART state probe: read back MCR/IER (regs 4/1) and the RBR right
         * after the THR write, before waiting. hex in "uXX" form. */
        let mut ok = 0u32;
        /* Print-free inside the loop: every TX byte loops back into our
         * own RBR (the demo's point), so printing mid-phase re-asserts
         * IRQ4 with a foreign byte. Drain RBR before each THR write so
         * the line is low when the byte arrives. */
        fn drain_rbr(u: u32, _n: u32) {
            // Read RBR until the RX-ready bit (LSR bit 0) clears — the
            // 16550 FIFO is 16 deep, so a fixed-count drain can leave a
            // stale byte behind: the line stays HIGH and the next THR
            // write never produces a rising edge (edge-triggered pin,
            // missed delivery — caught live: s3 w3 ch=recover FAIL).
            // 64 reads is well beyond the FIFO depth.
            let mut v: u32 = 0;
            let mut lsr: u32 = 0;
            for _ in 0..64 {
                if unsafe { k_io_in(u, 5, 1, &mut lsr) } != 0 {
                    break;
                }
                if lsr & 1 == 0 {
                    break;
                }
                let _ = unsafe { k_io_in(u, 0, 1, &mut v) };
            }
        }
        drain_rbr(uart, 4);
        for _ in 0..10 {
            drain_rbr(uart, 4);                    // flush stale looped-back bytes
            unsafe { k_io_out(uart, 0, 1, 0x41); } // THR = 'A' (loops back)
            let mut rcvd: u32 = 0;
            if let Some(r) = wait_recv(chan36, 1_000_000_000) {
                if r.tag == 36 {
                    rcvd = 1;
                }
            }
            if rcvd == 0 {
                break;
            }
            drain_rbr(uart, 4);                    // own byte + any stragglers
            let rc = unsafe { k_irq_mask(chan36, 0) };
            if rc == 0 {
                ok += 1;
            }
        }
        unsafe {
            k_io_out(uart, 1, 1, 0); // IER off
            k_io_out(uart, 4, 1, 0); // loopback off (MCR offset 4)
        }
        {
            let mut mcr: u32 = 0;
            let mut ier: u32 = 0;
            let _ = unsafe { k_io_in(uart, 4, 1, &mut mcr) };
            let _ = unsafe { k_io_in(uart, 1, 1, &mut ier) };
            swrite(b"[irqtest] p2 MCR ");
            swrite(hexb(mcr));
            swrite(b" IER ");
            swrite(hexb(ier));
            swrite(b"\n");
        }
        if ok == 10 {
            swrite(b"[irqtest] PASS: serial IRQ4 loopback: 10/10 edges delivered\n");
            /* ── Phase 3: stuck-driver probe ─────────────────────────────
             * A driver that stops re-arming is the classic storm recipe:
             * the device line stays asserted (RBR unread), and an
             * unmasked edge-triggered pin would re-fire on every EOI and
             * starve user code (observed pre-self-mask: 29,824 vectors in
             * one boot). The contract: while the pin is masked the kernel
             * must DROP re-fires, keep the timer ticking, and resume
             * delivery after drain + SYS_IRQ_MASK re-arm.
             *
             * Discipline: (1) NO serial output between the RBR drain and
             * the THR write of a window — every TX byte loops back into
             * our own RBR, so a stray print re-asserts the line and eats
             * the edge; (2) output is one merged line per window so the
             * event-loop drain cannot tear a multi-chunk print; (3) a
             * k_yield after each merged line and before exiting gives the
             * drain a slice between append bursts. */
            unsafe {
                k_io_out(uart, 4, 1, 0x10); // MCR loopback on
                k_io_out(uart, 1, 1, 0x01); // IER received-data intr
            }
            drain_rbr(uart, 4);
            {
                // flush stale timer notifications (the budget-drop path
                // would otherwise starve the liveliness wait)
                let mut n32 = 0;
                while n32 < 24 {
                    match wait_recv(chan32, 50_000_000) {
                        Some(r) if r.tag == 32 => n32 += 1,
                        _ => break,
                    }
                }
            }
            let mut windows_clean = 0u32;
            let mut recoveries = 0u32;
            let mut this_w = 0u32;
            let mut failed_w = 0u32;
            let mut fail_ch = 0u8; // 1=edge 2=leak 3=timer 4=rearm 5=recover
            while this_w < 3 {
                this_w += 1;
                // (a) one live edge, delivered unmasked. The previous
                //     window's delivery left the pin self-masked, so
                //     re-arm first. The byte stays in RBR afterwards —
                //     the line is held asserted for the stuck window.
                drain_rbr(uart, 4);
                if unsafe { k_irq_mask(chan36, 0) } != 0 {
                    failed_w = this_w;
                    fail_ch = 4;
                    break;
                }
                unsafe { k_io_out(uart, 0, 1, 0x41); }
                match wait_recv(chan36, 1_000_000_000) {
                    Some(r) if r.tag == 36 => {}
                    _ => {
                        failed_w = this_w;
                        fail_ch = 1;
                        break;
                    }
                }
                // (b) stuck window: pin self-masked, line high. Bait the
                //     device with more TX; every wait must time out — a
                //     leaked re-fire shows up as a delivery here.
                unsafe { k_io_out(uart, 0, 1, 0x41); } // bait (RBR full)
                let mut clean = 0u32;
                for _ in 0..5 {
                    match wait_recv(chan36, 300_000_000) {
                        None => clean += 1,
                        Some(_) => break,
                    }
                }
                if clean != 5 {
                    failed_w = this_w;
                    fail_ch = 2;
                    break;
                }
                // liveliness: drain stale ticks, then one fresh tick must
                // arrive — proof the CPU is not starved by an ISR loop.
                let mut n32 = 0;
                while n32 < 24 {
                    match wait_recv(chan32, 50_000_000) {
                        Some(r) if r.tag == 32 => n32 += 1,
                        _ => break,
                    }
                }
                let mut live = false;
                for _ in 0..30 {
                    match wait_recv(chan32, 150_000_000) {
                        Some(r) if r.tag == 32 => {
                            live = true;
                            break;
                        }
                        _ => {}
                    }
                }
                if !live {
                    failed_w = this_w;
                    fail_ch = 3;
                    break;
                }
                // (c) recover: drop the line, re-arm, expect the next edge.
                // Retry the cycle a few times: the 16550 model can swallow
                // the rising edge when the pin has not fully deasserted
                // (observed: w3 ch=recover on ~1/6 boots), and a fresh
                // drain+re-arm+write always re-creates a clean edge.
                let mut recovered = false;
                for _attempt in 0..3 {
                    drain_rbr(uart, 4);
                    if unsafe { k_irq_mask(chan36, 0) } != 0 {
                        failed_w = this_w;
                        fail_ch = 4;
                        break;
                    }
                    unsafe { k_io_out(uart, 0, 1, 0x41); }
                    match wait_recv(chan36, 500_000_000) {
                        Some(r) if r.tag == 36 => {
                            recovered = true;
                            break;
                        }
                        _ => {}
                    }
                }
                if !recovered && failed_w == 0 {
                    failed_w = this_w;
                    fail_ch = 5;
                    break;
                }
                windows_clean += 1;
                recoveries += 1;
                swrite(match this_w {
                    1 => b"[irqtest] s3 w1: edge+masked-clean+tick+recover\n",
                    2 => b"[irqtest] s3 w2: edge+masked-clean+tick+recover\n",
                    _ => b"[irqtest] s3 w3: edge+masked-clean+tick+recover\n",
                });
                unsafe { k_yield(); }
            }
            unsafe {
                k_io_out(uart, 1, 1, 0); // IER off
                k_io_out(uart, 4, 1, 0); // loopback off
            }
            if windows_clean == 3 && recoveries == 3 {
                swrite(
                    b"[irqtest] PASS: stuck-driver: 3/3 windows masked clean, 3/3 recoveries\n",
                );
                unsafe { k_yield(); }
                // ── Phase 4: kill the bound driver mid-storm; the
                //    watchdog (init) respawns this sidecar; the fresh
                //    process re-binds vector 36 (teardown freed it) and
                //    re-passes every phase above. The IRQ cap is
                //    single-use, so a clean re-bind is possible ONLY from
                //    a fresh process: the driver dies by a deliberate
                //    user-mode fault (#UD), the kernel tears the process
                //    down (which frees the vector), and SYS_SLS_BOOT_GEN
                //    (319) tells the respawned boot (1+) from the first
                //    (0) so it finishes instead of dying again. All
                //    output stays on the pending-TX ring so the storm
                //    prints survive intact.
                swrite(b"[irqtest] p4: boot gen =");
                let gen = unsafe { k_boot_gen() };
                swrite(match gen {
                    0 => b"0 (first boot)\n",
                    1 => b"1 (watchdog respawn)\n",
                    _ => b"2+ (watchdog respawn)\n",
                });
                unsafe { k_yield(); }
                if gen == 0 {
                    // Storm the serial line: three loopback edges with
                    // re-arms, printing progress through the ring, then
                    // die mid-storm.
                    let mut storm = 0u32;
                    unsafe {
                        k_io_out(uart, 4, 1, 0x10); // MCR loopback on
                        k_io_out(uart, 1, 1, 0x01); // IER received-data intr
                    }
                    while storm < 3 {
                        drain_rbr(uart, 4);
                        if unsafe { k_irq_mask(chan36, 0) } != 0 {
                            break; // re-arm failed: FAIL path below
                        }
                        unsafe { k_io_out(uart, 0, 1, 0x41); } // 'A' loops back
                        if let Some(r) = wait_recv(chan36, 1_000_000_000) {
                            if r.tag == 36 {
                                drain_rbr(uart, 4);
                                let rc = unsafe { k_irq_mask(chan36, 0) };
                                if rc == 0 {
                                    storm += 1;
                                }
                            }
                        }
                        swrite(match storm {
                            1 => b"[irqtest] p4 storm edge 1\n",
                            2 => b"[irqtest] p4 storm edge 2\n",
                            _ => b"[irqtest] p4 storm edge 3\n",
                        });
                        unsafe { k_yield(); }
                    }
                    unsafe {
                        k_io_out(uart, 1, 1, 0); // IER off
                        k_io_out(uart, 4, 1, 0); // loopback off
                    }
                    if storm == 3 {
                        swrite(b"[irqtest] p4: storming, killing the driver process now\n");
                        // The pump only drains the ring when a step
                        // RETURNS, and we are about to die inside this
                        // one — flush the ring directly through the 165
                        // path so every phase line survives the kill.
                        unsafe {
                            while crate::applets::IRQTEST_TX_HEAD
                                != crate::applets::IRQTEST_TX_TAIL
                            {
                                let (pp, ll) = crate::applets::IRQTEST_TX_RING
                                    [crate::applets::IRQTEST_TX_HEAD as usize];
                                if !pp.is_null() && ll > 0 {
                                    posix_serial_print(pp, ll);
                                }
                                crate::applets::IRQTEST_TX_HEAD =
                                    (crate::applets::IRQTEST_TX_HEAD + 1) % 256;
                            }
                        }
                        // Deliberate #UD: handle_ring3_fault kills this
                        // process; teardown frees vector 36; init's
                        // watchdog respawns the sidecar from the manifest.
                        unsafe { core::arch::asm!("ud2", options(noreturn)) }
                    } else {
                        swrite(b"[irqtest] FAIL: p4 storm incomplete\n");
                        for _ in 0..8 {
                            unsafe { k_yield(); }
                        }
                        return Step::Exit(1);
                    }
                }
                // Respawned boot (gen >= 1): every phase above already
                // re-ran and re-passed on the fresh process, so the clean
                // re-bind of vectors 32 + 36 IS the verification.
                swrite(
                    b"[irqtest] PASS: watchdog respawn: fresh process re-bound and re-passed all phases\n",
                );
                unsafe { k_yield(); }
                swrite(
                    b"[irqtest] ALL PHASES PASS: timer 50/50, serial loopback 10/10, stuck-driver 3/3, driver-death respawn OK\n",
                );
                for _ in 0..8 {
                    unsafe { k_yield(); }
                }
                unbind_all(&chans, n_bound);
                Step::Exit(0)
            } else {
                // FAIL diagnostics: the live UART state tells whether the
                // edge was ever created. LSR RX-ready (bit 0) = a byte is
                // sitting in the FIFO, so the IRQ line was HIGH and the
                // next THR write's edge was invisible to the edge-triggered
                // IO-APIC (no new rising edge while the line stays high);
                // LSR RX-ready clear = the FIFO was drained and the edge
                // was created but lost somewhere in the delivery path.
                let mut dmcr: u32 = 0;
                let mut dier: u32 = 0;
                let mut dlsr: u32 = 0;
                let _ = unsafe { k_io_in(uart, 4, 1, &mut dmcr) };
                let _ = unsafe { k_io_in(uart, 1, 1, &mut dier) };
                let _ = unsafe { k_io_in(uart, 5, 1, &mut dlsr) };
                swrite(b"[irqtest] DBG MCR ");
                swrite(hexb(dmcr));
                swrite(b" IER ");
                swrite(hexb(dier));
                swrite(b" LSR ");
                swrite(hexb(dlsr));
                swrite(b"\n");
                swrite(b"[irqtest] FAIL: stuck-driver w=");
                swrite(match failed_w {
                    1 => b"1",
                    2 => b"2",
                    _ => b"3",
                });
                swrite(b" ch=");
                swrite(match fail_ch {
                    1 => b"edge",
                    2 => b"leak",
                    3 => b"timer",
                    4 => b"rearm",
                    _ => b"recover",
                });
                swrite(b"\n");
                for _ in 0..8 {
                    unsafe { k_yield(); }
                }
                Step::Exit(1)
            }        } else {
            swrite(b"[irqtest] FAIL: serial IRQ4 loopback: ");
            swrite(match ok {
                0 => b"0",
                1 => b"1",
                2 => b"2",
                3 => b"3",
                4 => b"4",
                5 => b"5",
                6 => b"6",
                7 => b"7",
                8 => b"8",
                9 => b"9",
                _ => b"?",
            });
            swrite(b"/10 edges delivered\n");
            Step::Exit(1)
        }
    } else {
        swrite(b"[irqtest] PASS: timer demo only (no serial IRQ cap)\n");
        unbind_all(&chans, n_bound);
        Step::Exit(0)
    }
}

/// `devtest`: Driver SDK ABI v0.1 s4.1 acceptance demo — the on-target
/// proof that CAP_TYPE_DEV + SYS_DEV_MMAP map real device MMIO. irqtest
/// proved the IO and IRQ caps on the target; DEV was host-tested only
/// (tests/dev_mmap_host_test.c). The POSIX manifest declares a
/// CAP_TYPE_DEV cap ("nic0.bar0") for the e1000's MMIO BAR0, minted by
/// cap_create_sidecar from the device registry — init reads bar0_phys
/// from the kernel's PCI scan, so the address is never hardcoded (the
/// SDK doc §5 "DM generates the manifest" direction, in miniature).
///
/// devtest finds the slot by trial-mmap (k_dev_mmap returns the type
/// error for every non-DEV slot and success on the DEV cap), verifies
/// the window lands in the user half and that a second call returns the
/// same address (ABI doc §4.1: "a second call returns the same vaddr"),
/// then reads the e1000's receive-address registers RAL0/RAH0
/// (0x5400/0x5404) — the MAC the device loads from its EEPROM at reset
/// — through the mapping. Reading live device registers is the
/// acceptance criterion: a broken PTE, wrong phys base, or skipped map
/// faults or reads ~0 instead of a real MAC. The MAC must be unicast,
/// nonzero, not broadcast, and carry QEMU's OUI 52:54:00 (every repo
/// boot config — Makefile x86-run, ci.yml, the boot checks — uses a
/// 52:54:00 MAC, so the OUI pin is a genuine "the right device
/// responded" check, not a config guess).
///
/// Bounded: no waits, a handful of MMIO reads, exit 0/1. A boot without
/// `-device e1000` has no DEV cap and SKIPs cleanly (mirrors irqtest's
/// no-serial-cap path) so the boot script still reaches the shell.
pub fn devtest<K: Kernel, A: BufferAlloc>(_ctx: &mut Ctx<'_, K, A>) -> Step {
    extern "C" {
        fn posix_serial_print(data: *const u8, len: u32);
    }
    // Direct 165 path, like nettest: devtest triggers no IRQ storms (it
    // binds nothing), so task-context serial calls survive.
    fn p(s: &[u8]) {
        unsafe { posix_serial_print(s.as_ptr(), s.len() as u32); }
        unsafe { k_yield(); }
    }

    // ── Phase 0: find the DEV cap by trial-mmap ─────────────────────────
    p(b"[devtest] scanning cap table for a DEV cap...\n");
    let mut dev_slot: Option<u32> = None;
    let mut vaddr: u64 = 0;
    for s in 0u32..64u32 {
        let mut v: u64 = 0;
        if unsafe { k_dev_mmap(s, 0, 0, &mut v) } == 0 {
            dev_slot = Some(s);
            vaddr = v;
            break;
        }
    }
    let Some(slot) = dev_slot else {
        p(b"[devtest] no DEV cap in table (no -device e1000 in this config) -- SKIP\n");
        p(b"[devtest] SKIP: CAP_TYPE_DEV not exercised on this target\n");
        return Step::Exit(0);
    };

    // ── Phase 1: the mapping is live and lands in the user half ────────
    p(b"[devtest] PASS: SYS_DEV_MMAP succeeded\n");
    if vaddr == 0 || (vaddr & 0xFFF) != 0 || vaddr >= 0x8000_0000_0000 {
        p(b"[devtest] FAIL: mapped window is not in the user half\n");
        return Step::Exit(1);
    }

    // ── Phase 2: idempotent re-map (ABI doc §4.1) ───────────────────────
    let mut vaddr2: u64 = 0;
    if unsafe { k_dev_mmap(slot, 0, 0, &mut vaddr2) } != 0 || vaddr2 != vaddr {
        p(b"[devtest] FAIL: re-map did not return the same window\n");
        return Step::Exit(1);
    }
    p(b"[devtest] PASS: re-map idempotent (same window)\n");

    // ── Phase 3: read the device through the mapping ────────────────────
    // RAL0/RAH0 (0x5400/0x5404): the e1000 loads its MAC into the
    // receive-address registers at reset. RAL0 = MAC[3:0] little-endian,
    // RAH0 = MAC[5:4] in the low 16 bits.
    let ral = unsafe { core::ptr::read_volatile((vaddr + 0x5400) as *const u32) };
    let rah = unsafe { core::ptr::read_volatile((vaddr + 0x5404) as *const u32) };
    let mac = [
        (ral & 0xff) as u8,
        ((ral >> 8) & 0xff) as u8,
        ((ral >> 16) & 0xff) as u8,
        ((ral >> 24) & 0xff) as u8,
        (rah & 0xff) as u8,
        ((rah >> 8) & 0xff) as u8,
    ];

    let all_zero = mac.iter().all(|&b| b == 0);
    let all_ff = mac.iter().all(|&b| b == 0xff);
    let unicast = mac[0] & 0x01 == 0;
    let qemu_oui = mac[0] == 0x52 && mac[1] == 0x54 && mac[2] == 0x00;
    if all_zero || all_ff || !unicast {
        p(b"[devtest] FAIL: RAL0/RAH0 did not yield a valid MAC\n");
        return Step::Exit(1);
    }
    if !qemu_oui {
        p(b"[devtest] FAIL: MAC OUI is not 52:54:00 (QEMU's OUI)\n");
        return Step::Exit(1);
    }

    // Print the MAC in canonical colon-hex form.
    let hex = b"0123456789abcdef";
    let mut buf = [0u8; 32];
    let mut i = 0;
    for (j, &b) in mac.iter().enumerate() {
        if j > 0 {
            buf[i] = b':';
            i += 1;
        }
        buf[i] = hex[(b >> 4) as usize];
        i += 1;
        buf[i] = hex[(b & 0xf) as usize];
        i += 1;
    }
    buf[i] = b'\n';
    i += 1;
    p(b"[devtest] e1000 MAC: ");
    unsafe { posix_serial_print(buf.as_ptr(), i as u32); }
    unsafe { k_yield(); }
    p(b"[devtest] PASS: CAP_TYPE_DEV + SYS_DEV_MMAP verified on target\n");
    Step::Exit(0)
}

/// Wire layouts for the raw transport shims (aerosls_proto ABI module:
/// k_chan_wait / k_chan_recv).
#[repr(C)]
#[derive(Clone, Copy)]
struct IrqWaitOut {
    idx: u32,
    kind: u16,
    pad: u16,
}

#[repr(C)]
struct IrqRecvOut {
    kind: u16,
    flags: u16,
    tag: u32,
    len: u32,
    n_caps: u32,
    needed: u32,
}

/// Pending irqtest output: the main loop's pump drains this ring via the
/// proven serial_write_raw path (task-context serial calls get dropped
/// inside the IRQ-delivery windows). All payloads are 'static byte-string
/// literals, so storing bare pointers is safe.
pub(crate) static mut IRQTEST_TX_RING: [(*const u8, u32); 256] = [(core::ptr::null(), 0); 256];
pub(crate) static mut IRQTEST_TX_HEAD: u32 = 0;
pub(crate) static mut IRQTEST_TX_TAIL: u32 = 0;

/// Real-kernel shims (provided by aerosls-proto, feature `target`). Host
/// builds get failing stubs below — irqtest only runs on the target.
#[cfg(feature = "target")]
extern "C" {
    fn k_irq_bind(handle: u32, budget: u32, out_chan_r: *mut u16) -> i32;
    fn k_irq_unbind(chan_r: u16) -> i32;
    fn k_irq_mask(chan_r: u16, mask: u8) -> i32;
    fn k_chan_wait(chans: *const u32, n: u32, timeout_ns: u64, out: *mut IrqWaitOut) -> i32;
    fn k_chan_recv(
        chan: u32,
        buf: *mut u8,
        buf_len: u32,
        slots: *mut u8,
        n_slots: u32,
        out: *mut IrqRecvOut,
    ) -> i32;
    fn k_io_out(handle: u32, index: u16, size: u8, val: u32) -> i32;
    fn k_io_in(handle: u32, index: u16, size: u8, out: *mut u32) -> i32;
    fn k_dev_mmap(handle: u32, vaddr_hint: u64, flags: u32, out_vaddr: *mut u64) -> i32;
    fn k_boot_gen() -> u64;
    fn k_cap_list();
    fn k_yield();
    fn posix_serial_print(data: *const u8, len: u32);
}

#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_irq_bind(_h: u32, _b: u32, _o: *mut u16) -> i32 {
    -1
}
#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_chan_wait(
    _c: *const u32,
    _n: u32,
    _t: u64,
    _o: *mut IrqWaitOut,
) -> i32 {
    -1
}
#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_chan_recv(
    _c: u32,
    _b: *mut u8,
    _l: u32,
    _s: *mut u8,
    _n: u32,
    _o: *mut IrqRecvOut,
) -> i32 {
    -1
}

#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_irq_unbind(_c: u16) -> i32 {
    -1
}
#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_irq_mask(_c: u16, _m: u8) -> i32 {
    -1
}
#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_yield() {}
#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_io_out(_h: u32, _i: u16, _s: u8, _v: u32) -> i32 {
    -1
}
#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_io_in(_h: u32, _i: u16, _s: u8, _o: *mut u32) -> i32 {
    -1
}
#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_dev_mmap(_h: u32, _vh: u64, _f: u32, _o: *mut u64) -> i32 {
    -1
}
#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_boot_gen() -> u64 {
    0
}
#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn k_cap_list() {}

/// Host/test-only implementation of the applet serial sink (entry.rs
/// provides the real one on the target).
#[cfg(not(feature = "target"))]
#[no_mangle]
pub unsafe extern "C" fn posix_serial_print(_data: *const u8, _len: u32) {}

/// `catalog`: POSIX-Environments §9.1's mediated, read-only,
/// partition-scoped view of the object catalog — the verbs
/// `kernel.env.catalog` answers, reached through the tenant's `catalog`
/// cap. This is the command that makes the surface reachable: the service,
/// its wire and its boundary all exist before it, and without a caller an
/// environment is still the sealed box §9.1 exists to open.
///
/// ```text
/// catalog info                 the service's ceilings, and the partition
///                              the KERNEL registered this channel under
/// catalog list [page] [size]   one page of this namespace (size 1..=8)
/// catalog stat NAME            type / tier / pages / owner / database
/// catalog read NAME KEY        one (object, key) value
/// catalog sql [--page N] [--limit N] SELECT ...
///                              a page of rows from a row-set table, run by
///                              the kernel's own SQL engine (limit 1..=4)
/// catalog install NAME PAGES   declare a PROGRAM of PAGES pages in THIS
///                              partition (the one write verb — see below)
/// ```
///
/// `install` is `CAT_APP_INSTALL`, the only verb in the table that changes
/// the catalog. It sends a name, a page count and the type `PROGRAM` and
/// nothing else: the kernel stamps the partition and the uid from the
/// descriptor it registered this channel with, and the reply prints that
/// stamp so the tenant can see it. The row has no image and grants no
/// capability, so an installed app is declared, not yet runnable.
///
/// A refusal prints the service's OWN rendered line ("CAT_STAT refused by
/// kernel.env.catalog: SYSTEM_METADATA is not tenant data") rather than a
/// number: §9.1's contract is that a refusal is visible in the caller's
/// transcript, and this is that transcript. Exit: 0 served, 1 refused or
/// no catalog channel, 2 usage.
pub fn catalog<K: Kernel, A: BufferAlloc>(ctx: &mut Ctx<'_, K, A>) -> Step {
    // argv first, while ctx is only borrowed immutably: the client borrow
    // below is exclusive and must not overlap it.
    let argv: Vec<String> = ctx.argv().to_vec();
    let (code, text) = match ctx.catalog() {
        None => (
            1,
            String::from(
                "catalog: no catalog channel — this environment's manifest names no 'catalog' cap\n",
            ),
        ),
        Some(cat) => catalog_run(cat.as_mut(), &argv),
    };
    let task = ctx.task;
    if ctx.vfs().write(task, 1, text.as_bytes()).is_err() {
        return Step::Exit(2);
    }
    Step::Exit(code)
}

/// The subcommand dispatch, split out so the `ctx.catalog()` borrow is
/// scoped to the call and the fd write below it happens with no borrow live.
fn catalog_run(cat: &mut dyn CatalogOps, argv: &[String]) -> (i32, String) {
    let sub = argv.get(1).map(|s| s.as_str()).unwrap_or("help");
    match sub {
        "help" | "-h" | "--help" => (0, catalog_usage().to_string()),

        "info" => match cat.cat_info() {
            Ok(i) => (
                0,
                alloc::format!(
                    "partition {} — the kernel's own answer for this channel\n\
                     objects {}   name {} B   value {} B\n",
                    i.partition, i.max_objects, i.max_name, i.max_value
                ),
            ),
            Err(e) => catalog_refusal(&e),
        },

        "list" => {
            let page = match argv.get(2) {
                None => 0,
                Some(v) => match v.parse::<u16>() {
                    Ok(p) => p,
                    Err(_) => return (2, alloc::format!("catalog: page must be a number\n{}", catalog_usage())),
                },
            };
            let size = match argv.get(3) {
                None => CAT_LIST_PAGE_MAX,
                Some(v) => match v.parse::<u16>() {
                    Ok(s) => s,
                    Err(_) => return (2, alloc::format!("catalog: page size must be a number\n{}", catalog_usage())),
                },
            };
            match cat.cat_list(page, size) {
                Ok((head, entries)) => {
                    let mut text = alloc::format!(
                        "page {}: {} of {} objects (partition {})\n",
                        page, head.count, head.total, head.partition
                    );
                    for e in entries.iter().take(head.count as usize) {
                        text.push_str(&alloc::format!(
                            "  {:<24} type={} tier={}\n",
                            e.name_str(), e.obj_type, e.tier
                        ));
                    }
                    if head.count == 0 {
                        text.push_str("  (empty page)\n");
                    }
                    (0, text)
                }
                Err(e) => catalog_refusal(&e),
            }
        }

        "stat" => {
            let name = match argv.get(2) {
                Some(n) => n.as_bytes(),
                None => return (2, alloc::format!("catalog: stat needs a name\n{}", catalog_usage())),
            };
            match cat.cat_stat(name) {
                Ok(s) => (
                    0,
                    alloc::format!(
                        "type={} tier={} pages={} owner={} database={}\n",
                        s.obj_type, s.tier, s.size_pages, s.owner_uid, s.database_id
                    ),
                ),
                Err(e) => catalog_refusal(&e),
            }
        }

        "read" => {
            let name = match argv.get(2) {
                Some(n) => n.as_bytes(),
                None => return (2, alloc::format!("catalog: read needs a name and a key\n{}", catalog_usage())),
            };
            let key = match argv.get(3) {
                Some(k) => k.as_bytes(),
                None => return (2, alloc::format!("catalog: read needs a key\n{}", catalog_usage())),
            };
            if name.len() >= CAT_MAX_NAME || key.len() >= CAT_MAX_KEY {
                return (
                    2,
                    alloc::format!("catalog: name < {} B and key < {} B\n", CAT_MAX_NAME, CAT_MAX_KEY),
                );
            }
            match cat.cat_read(name, key) {
                Ok(v) => (0, alloc::format!("{}\n", String::from_utf8_lossy(&v.value))),
                Err(e) => catalog_refusal(&e),
            }
        }

        "sql" => {
            // Flags first, then the statement as the REST of the line: the
            // shell splits on whitespace, so the statement arrives in pieces
            // and rejoining them here is what makes
            //   catalog sql SELECT name FROM app.users WHERE role = 'admin'
            // reach the parser as one statement. Quoting is the shell's
            // business (it strips the quotes before this applet sees them).
            let mut page: u16 = 0;
            let mut limit: u8 = CAT_QUERY_ROWS_MAX;
            let mut i = 2usize;
            while i + 1 < argv.len() {
                let flag = argv[i].as_str();
                if flag != "--page" && flag != "--limit" {
                    break;
                }
                let v = argv[i + 1].as_str();
                let n = match v.parse::<u32>() {
                    Ok(n) => n,
                    Err(_) => {
                        return (
                            2,
                            alloc::format!(
                                "catalog: {} takes a number\n{}",
                                flag,
                                catalog_usage()
                            ),
                        )
                    }
                };
                if flag == "--page" {
                    if n > u16::MAX as u32 {
                        return (2, alloc::format!("catalog: --page is too large\n{}", catalog_usage()));
                    }
                    page = n as u16;
                } else {
                    if n == 0 || n > CAT_QUERY_ROWS_MAX as u32 {
                        return (
                            2,
                            alloc::format!(
                                "catalog: --limit must be 1..={}\n{}",
                                CAT_QUERY_ROWS_MAX,
                                catalog_usage()
                            ),
                        );
                    }
                    limit = n as u8;
                }
                i += 2;
            }
            if i >= argv.len() {
                return (
                    2,
                    alloc::format!("catalog: sql needs a statement\n{}", catalog_usage()),
                );
            }
            let mut sql = String::new();
            for (n, w) in argv[i..].iter().enumerate() {
                if n > 0 {
                    sql.push(' ');
                }
                sql.push_str(w);
            }
            if sql.is_empty() || sql.len() > CAT_SQL_MAX {
                return (
                    2,
                    alloc::format!(
                        "catalog: statement must be 1..={} bytes (this one is {})\n{}",
                        CAT_SQL_MAX,
                        sql.len(),
                        catalog_usage()
                    ),
                );
            }
            match cat.cat_query(sql.as_bytes(), page, limit) {
                Ok(r) => {
                    let mut text = alloc::format!(
                        "page {}: {} row(s), {} total{}{}\n",
                        r.page,
                        r.nrows,
                        r.total,
                        if r.more { ", more follow" } else { "" },
                        if r.truncated { ", result truncated by the engine" } else { "" }
                    );
                    for (n, c) in r.columns.iter().enumerate() {
                        if n > 0 {
                            text.push_str("  ");
                        }
                        text.push_str(&String::from_utf8_lossy(c));
                    }
                    if !r.columns.is_empty() {
                        text.push('\n');
                    }
                    for row in &r.rows {
                        for (n, cell) in row.iter().enumerate() {
                            if n > 0 {
                                text.push_str("  ");
                            }
                            // NULL prints as NULL, not as an empty field:
                            // the engine distinguishes them and a reader
                            // must be able to as well.
                            if cell.null {
                                text.push_str("NULL");
                            } else {
                                text.push_str(&String::from_utf8_lossy(&cell.value));
                            }
                        }
                        text.push('\n');
                    }
                    if r.nrows == 0 && !r.more {
                        text.push_str("(no rows)\n");
                    }
                    (0, text)
                }
                Err(e) => catalog_refusal(&e),
            }
        }

        "install" => {
            let name = match argv.get(2) {
                Some(n) => n.as_bytes(),
                None => {
                    return (
                        2,
                        alloc::format!("catalog: install needs a name and a page count\n{}", catalog_usage()),
                    )
                }
            };
            let pages = match argv.get(3).map(|v| v.parse::<u16>()) {
                Some(Ok(p)) => p,
                Some(Err(_)) => {
                    return (
                        2,
                        alloc::format!("catalog: pages must be a number\n{}", catalog_usage()),
                    )
                }
                None => {
                    return (
                        2,
                        alloc::format!("catalog: install needs a page count\n{}", catalog_usage()),
                    )
                }
            };
            // The same shape rules the client refuses locally, checked here
            // so a bad argument is a usage error (exit 2) rather than a
            // refusal the service never made.
            if pages == 0 {
                return (2, alloc::format!("catalog: pages must be at least 1\n{}", catalog_usage()));
            }
            if name.is_empty() || name.len() >= CAT_MAX_NAME {
                return (
                    2,
                    alloc::format!("catalog: name must be 1..{} bytes\n{}", CAT_MAX_NAME, catalog_usage()),
                );
            }
            match cat.cat_app_install(name, CAT_OBJ_TYPE_PROGRAM, pages) {
                Ok(a) => (
                    0,
                    alloc::format!(
                        "installed {}: PROGRAM in partition {} (stamped from this channel), \
                         owner uid {}, {} page(s), tier {}\nobject id {:#018x} — no image, no capability\n",
                        String::from_utf8_lossy(name),
                        a.partition,
                        a.owner_uid,
                        a.size_pages,
                        a.tier,
                        a.object_id
                    ),
                ),
                Err(e) => catalog_refusal(&e),
            }
        }

        other => (
            2,
            alloc::format!("catalog: unknown subcommand '{}'\n{}", other, catalog_usage()),
        ),
    }
}

/// A refusal as the service rendered it. A status inside the service's own
/// range already names the verb and the service ("CAT_STAT refused by
/// kernel.env.catalog: …"), so it is printed verbatim; one of the client's
/// own statuses (0xFFxx — no channel answered) is prefixed so a reader can
/// tell a service answer from a local failure.
fn catalog_refusal(e: &CatRefusal) -> (i32, String) {
    if e.status <= CAT_ERR_UNKNOWN {
        (1, alloc::format!("{}\n", e.as_str()))
    } else {
        (1, alloc::format!("catalog: {}\n", e.as_str()))
    }
}

fn catalog_usage() -> &'static str {
    "usage: catalog info | list [page] [page_size] | stat NAME | read NAME KEY\n  \
     sql [--page N] [--limit N] <SELECT statement>\n  install NAME PAGES\n"
}

pub fn register_default_applets<K: Kernel, A: BufferAlloc>(pm: &mut ProcManager<K, A>) {
    pm.register_applet("init", init);
    pm.register_applet("catalog", catalog);
    pm.register_applet("cat", cat);
    pm.register_applet("grep", grep);
    pm.register_applet("wc", wc);
    pm.register_applet("head", head);
    pm.register_applet("tail", tail);
    pm.register_applet("sort", sort);
    pm.register_applet("seq", seq);
    pm.register_applet("tee", tee);
    pm.register_applet("tr", tr);
    pm.register_applet("cut", cut);
    pm.register_applet("uniq", uniq);
    pm.register_applet("echo", echo);
    pm.register_applet("uname", uname);
    pm.register_applet("hostname", hostname);
    pm.register_applet("whoami", whoami);
    pm.register_applet("id", id);
    pm.register_applet("env", env);
    pm.register_applet("basename", basename);
    pm.register_applet("dirname", dirname);
    pm.register_applet("which", which);
    pm.register_applet("date", date);
    pm.register_applet("ps", ps);
    pm.register_applet("stat", stat_applet);
    pm.register_applet("realpath", realpath);
    pm.register_applet("mktemp", mktemp);
    pm.register_applet("yes", yes);
    pm.register_applet("cmp", cmp);
    pm.register_applet("clear", clear);
    pm.register_applet("nc", nc);
    pm.register_applet("sh", sh);
    pm.register_applet("true", do_true);
    pm.register_applet("false", do_false);
    pm.register_applet("caps", caps);
    pm.register_applet("sleep", sleep);
    pm.register_applet("timeout", timeout);
    pm.register_applet("forkpty_test", forkpty_test);
    pm.register_applet("unix_echo", unix_echo);
    pm.register_applet("nettest", nettest);
    pm.register_applet("irqtest", irqtest);
    pm.register_applet("devtest", devtest);
    pm.register_applet("netcheck", netcheck);
    pm.register_applet("ls", ls);
    pm.register_applet("mkdir", mkdir_applet);
    pm.register_applet("rm", rm);
    pm.register_applet("mv", mv);
    pm.register_applet("cp", cp);
    pm.register_applet("touch", touch);
    pm.register_applet("printf", printf);
    pm.register_applet("test", test_applet);
    pm.register_applet("[", test_applet);
    pm.register_applet("rmdir", rmdir);
    pm.register_applet("ln", ln);
    pm.register_applet("chmod", chmod);
    pm.register_applet("sshd", sshd);
}

/// Parse nc's dotted-quad argument into the LOGICAL u32 — first octet
/// in the MSB ("10.0.2.15" -> 0x0A00020F) — the value user/proto's
/// encode_sockaddr LE-encodes onto the wire and kernel.net.socket's
/// CONNECT decode turns back into its network-order IPv4Addr. The shape
/// is byte-for-byte the inline parse this replaced: a 3-part quad leaves
/// the last octet 0, a 5th octet or any non-number is an error. The
/// host test below pins the whole round trip (parse -> encode -> the
/// kernel's own decode against KERNEL_STATIC_IP), because the
/// from_le_bytes double-swap this contract forbids shipped once and
/// cost every same-host dial its SYN-ACK timeout (caught live: the P2
/// L5 flood).
fn nc_parse_ip(host_str: &str) -> Option<u32> {
    let mut ip_bytes = [0u8; 4];
    for (idx, octet) in host_str.split('.').enumerate() {
        if idx >= 4 {
            return None;
        }
        ip_bytes[idx] = octet.parse().ok()?;
    }
    Some(u32::from_be_bytes(ip_bytes))
}

#[cfg(test)]
mod tests {
    use super::{nc_parse_ip, parse_line as parse_line_raw, Stage};
    use aerosls_proto::encode_sockaddr;

    fn st(argv: &[&str]) -> Stage {
        Stage {
            argv: argv.iter().map(|a| a.to_string()).collect(),
            in_redir: None,
            out_redir: None,
            assigns: Vec::new(),
            background: false,
        }
    }

    /// Parse with an empty environment (all `$VAR` expand to nothing) —
    /// the default for the existing tests, which predate variables.
    fn parse_line(line: &str, status: u8) -> Vec<Stage> {
        parse_line_raw(line, status, &[])
    }

    /// Build an environment from `(name, value)` string pairs.
    fn vars(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
        pairs
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect()
    }

    /// nc's dotted-quad parse survives the whole wire round trip:
    /// parse -> the LOGICAL u32 -> encode_sockaddr's LE bytes -> the
    /// kernel's CONNECT decode (verbatim C:
    /// `(ap[0]<<24)|(ap[1]<<16)|(ap[2]<<8)|ap[3]` from
    /// kernel/net_socket_service.c, the same one
    /// tests/net_socket_service_host_test.c pins from the C side) ->
    /// KERNEL_STATIC_IP (include/config.h: 0x0F02000A for 10.0.2.15,
    /// i.e. memory bytes 0A 00 02 0F = the on-wire octets). The
    /// regression this pins: `from_le_bytes` in the old inline parse
    /// double-swapped, the kernel saw 0x0A00020F instead of its own
    /// address, every same-host dial missed ipv4_send's loopback hook
    /// and died on the SYN-ACK timeout (caught live: the P2 L5 flood).
    #[test]
    fn nc_parse_ip_round_trips_through_the_kernel_decode() {
        let ip = nc_parse_ip("10.0.2.15").expect("10.0.2.15 parses");
        assert_eq!(ip, 0x0A00020F, "logical u32: first octet in the MSB");

        let sa = encode_sockaddr(ip, 8082);
        let kernel_ip = ((sa[0] as u32) << 24) | ((sa[1] as u32) << 16)
                      | ((sa[2] as u32) << 8) | (sa[3] as u32);
        assert_eq!(
            kernel_ip, 0x0F02000A,
            "the kernel's decode must land on KERNEL_STATIC_IP — its own address"
        );
        assert_eq!([sa[4], sa[5]], 8082u16.to_le_bytes(), "port stays LE");
    }

    /// The parse's shape, kept byte-for-byte from the inline original:
    /// more parts than fit, or any non-number octet, is the Exit(2)
    /// None; a short quad leaves the missing octets 0.
    #[test]
    fn nc_parse_ip_shape_and_failures() {
        assert_eq!(nc_parse_ip("127.0.0.1"), Some(0x7F000001));
        assert_eq!(nc_parse_ip("255.255.255.255"), Some(0xFFFF_FFFF));
        assert_eq!(nc_parse_ip("1.2.3"), Some(0x0102_0300));
        assert_eq!(nc_parse_ip("1.2.3.4.5"), None);
        assert_eq!(nc_parse_ip("a.b.c.d"), None);
        assert_eq!(nc_parse_ip("256.1.1.1"), None);
        assert_eq!(nc_parse_ip(""), None);
        assert_eq!(nc_parse_ip("1.2.3."), None);
    }

    #[test]
    fn parse_line_splits_pipeline_stages() {
        assert_eq!(
            parse_line("echo hello | cat", 0),
            vec![st(&["echo", "hello"]), st(&["cat"])]
        );
    }

    #[test]
    fn parse_line_expands_last_status() {
        assert_eq!(
            parse_line("echo $?", 7),
            vec![Stage {
                argv: vec!["echo".to_string(), "7".to_string()],
                in_redir: None,
                out_redir: None,
                assigns: Vec::new(),
                background: false,
            }]
        );
        assert_eq!(parse_line("$? | cat", 3), vec![st(&["3"]), st(&["cat"])]);
    }

    #[test]
    fn parse_line_extracts_redirects() {
        // `>` / `<` targets leave argv; they become the stage's redirects.
        assert_eq!(
            parse_line("echo hi > /tmp/x", 0),
            vec![Stage {
                argv: vec!["echo".to_string(), "hi".to_string()],
                in_redir: None,
                out_redir: Some("/tmp/x".to_string()),
                assigns: Vec::new(),
                background: false,
            }]
        );
        assert_eq!(
            parse_line("cat < /etc/passwd | grep root > /tmp/out", 0),
            vec![
                Stage {
                    argv: vec!["cat".to_string()],
                    in_redir: Some("/etc/passwd".to_string()),
                    out_redir: None,
                    background: false,
                    assigns: Vec::new(),
                },
                Stage {
                    argv: vec!["grep".to_string(), "root".to_string()],
                    in_redir: None,
                    background: false,
                    out_redir: Some("/tmp/out".to_string()),
                    assigns: Vec::new(),
                },
            ]
        );
        // Last redirect of a kind wins; a trailing redirect records an
        // empty path (the stage child fails to open it → exit 127).
        assert_eq!(
            parse_line("echo a > /tmp/x > /tmp/y", 0),
            vec![Stage {
                argv: vec!["echo".to_string(), "a".to_string()],
                background: false,
                in_redir: None,
                out_redir: Some("/tmp/y".to_string()),
                assigns: Vec::new(),
            }]
        );
        assert_eq!(
            parse_line("echo hi >", 0),
            vec![Stage {
                background: false,
                argv: vec!["echo".to_string(), "hi".to_string()],
                in_redir: None,
                out_redir: Some(String::new()),
                assigns: Vec::new(),
            }]
        );
    }

    #[test]
    fn parse_line_blank_and_stray_pipes() {
        assert_eq!(parse_line("", 0), Vec::<Stage>::new());
        assert_eq!(parse_line("   \t ", 3), Vec::<Stage>::new());
        assert_eq!(parse_line("| true |", 0), vec![st(&["true"])]);
    }

    #[test]
    fn parse_line_quotes_group_whitespace() {
        // Double quotes keep a space inside one argument.
        assert_eq!(
            parse_line("echo \"hello world\" | cat", 0),
            vec![st(&["echo", "hello world"]), st(&["cat"])]
        );
        // Single quotes behave the same way.
        assert_eq!(parse_line("echo 'a b' c", 0), vec![st(&["echo", "a b", "c"])]);
        // Quoted sections join with the surrounding unquoted word.
        assert_eq!(parse_line("echo a\"b c\"d", 0), vec![st(&["echo", "ab cd"])]);
        // An empty quoted word is still an argument (POSIX: echo "" passes
        // it through — the applet prints an empty line).
        assert_eq!(parse_line("echo \"\"", 0), vec![st(&["echo", ""])]);
    }

    #[test]
    fn parse_line_quotes_are_literal() {
        // Quoted metacharacters are words, not operators.
        assert_eq!(
            parse_line("echo \"|\" | cat", 0),
            vec![st(&["echo", "|"]), st(&["cat"])]
        );
        assert_eq!(parse_line("echo \"x > y\"", 0), vec![st(&["echo", "x > y"])]);
        // `$?` is literal inside single quotes...
        assert_eq!(parse_line("echo '$?'", 7), vec![st(&["echo", "$?"])]);
        // ...but expands inside double quotes, like POSIX.
        assert_eq!(parse_line("echo \"$?\"", 7), vec![st(&["echo", "7"])]);
        // Redirect targets can be quoted paths (spaces survive).
        assert_eq!(
            parse_line("cat < \"my file\"", 0),
            vec![Stage {
                argv: vec!["cat".to_string()],
                in_redir: Some("my file".to_string()),
                out_redir: None,
                assigns: Vec::new(),
                background: false,
            }]
        );
        // An unterminated quote runs to the end of the line (v1 lenient).
        assert_eq!(parse_line("echo 'oops", 0), vec![st(&["echo", "oops"])]);
    }

    #[test]
    fn parse_line_backslash_escapes() {
        // `\ ` is a literal space inside one word — no token split.
        assert_eq!(
            parse_line("echo hello\\ world", 0),
            vec![st(&["echo", "hello world"])]
        );
        // `\$` suppresses `$?` expansion; `\\` is a literal backslash.
        assert_eq!(parse_line("echo \\$? \\\\", 7), vec![st(&["echo", "$?", "\\"])]);
        // Escaped metacharacters are words, not operators.
        assert_eq!(
            parse_line("echo \\| \\> \\<", 0),
            vec![st(&["echo", "|", ">", "<"])]
        );
        // Inside double quotes, backslash escapes only `$`, `"`, `\\`
        // (POSIX).
        assert_eq!(parse_line("echo \"a\\\"b\"", 0), vec![st(&["echo", "a\"b"])]);
        assert_eq!(parse_line("echo \"\\$\"", 7), vec![st(&["echo", "$"])]); // no expansion
        assert_eq!(parse_line("echo \"\\\\\"", 0), vec![st(&["echo", "\\"])]);
        // Other backslashes inside double quotes stay literal...
        assert_eq!(parse_line("echo \"a\\ b\"", 0), vec![st(&["echo", "a\\ b"])]);
        // ...and so do backslashes inside single quotes.
        assert_eq!(parse_line("echo 'a\\b'", 0), vec![st(&["echo", "a\\b"])]);
        // A trailing backslash is dropped (v1 lenient).
        assert_eq!(parse_line("echo x\\", 0), vec![st(&["echo", "x"])]);
    }

    #[test]
    fn parse_line_expands_variables() {
        let env = vars(&[("PATH", "/bin"), ("HOME", "/root")]);
        // $NAME and ${NAME} both resolve; ${?} is the status.
        assert_eq!(
            parse_line_raw("echo $PATH ${HOME}", 0, &env),
            vec![st(&["echo", "/bin", "/root"])]
        );
        // An unset name expands to nothing — and an unquoted empty
        // expansion produces no field at all (POSIX), while a quoted one
        // is a real empty argument.
        assert_eq!(
            parse_line_raw("echo $UNSET ${?}", 7, &env),
            vec![st(&["echo", "7"])]
        );
        assert_eq!(
            parse_line_raw("echo \"$UNSET\"", 0, &env),
            vec![st(&["echo", ""])]
        );                // An unset name mid-word expands to nothing (POSIX). Name chars
        // are greedy, so `a$UNSETb` is `$UNSETb` (unset → empty); a
        // boundary like `.` keeps the name short.
        assert_eq!(
            parse_line_raw("echo a$UNSETb", 0, &env),
            vec![st(&["echo", "a"])]
        );
        assert_eq!(
            parse_line_raw("echo a$UNSET.b", 0, &env),
            vec![st(&["echo", "a.b"])]
        );
        // A lone `$` or a `$` before a non-name stays literal.
        assert_eq!(
            parse_line_raw("echo $ a$b", 3, &env),
            vec![st(&["echo", "$", "a"])]
        );
        // $PATH expands inside double quotes, not inside single quotes or
        // after a backslash escape.
        assert_eq!(
            parse_line_raw("echo \"$PATH\" '$PATH' \\$PATH", 0, &env),
            vec![st(&["echo", "/bin", "$PATH", "$PATH"])]
        );
    }

    #[test]
    fn parse_line_extracts_assignments() {
        // Leading NAME=value words become scoped assignments, not argv.
        assert_eq!(
            parse_line("FOO=bar echo hi", 0),
            vec![Stage {
                argv: vec!["echo".to_string(), "hi".to_string()],
                in_redir: None,
                out_redir: None,
                assigns: vec![("FOO".to_string(), "bar".to_string())],
                background: false,
            }]
        );
        // Several assignments accumulate; a word after the command is an
        // ordinary argument, even if it looks like an assignment.
        assert_eq!(
            parse_line("A=1 B=2 echo x A=3", 0),
            vec![Stage {
                argv: vec!["echo".to_string(), "x".to_string(), "A=3".to_string()],
                in_redir: None,
                out_redir: None,
                assigns: vec![
                    ("A".to_string(), "1".to_string()),
                    ("B".to_string(), "2".to_string()),
                ],
                background: false,
            }]
        );
        // An invalid name is a command word, not an assignment.
        assert_eq!(parse_line("1BAD=x cmd", 0), vec![st(&["1BAD=x", "cmd"])]);
        // A bare assignment line is a kept stage (it persists in the
        // shell — run_line's assign_line path).
        assert_eq!(
            parse_line("FOO=bar", 0),
            vec![Stage {
                argv: Vec::new(),
                in_redir: None,
                out_redir: None,
                background: false,
                assigns: vec![("FOO".to_string(), "bar".to_string())],
            }]
        );
        // Redirects may sit between assignments and the command.
        assert_eq!(
            parse_line("FOO=bar > /tmp/x echo hi", 0),
            vec![Stage {
                argv: vec!["echo".to_string(), "hi".to_string()],
                in_redir: None,
                background: false,
                out_redir: Some("/tmp/x".to_string()),
                assigns: vec![("FOO".to_string(), "bar".to_string())],
            }]
        );
    }

    #[test]
    fn grep_matches_patterns() {
        use super::is_match;
        // Fixed substring, matching anywhere in the line.
        assert!(is_match("root", b"root:x:0:0"));
        assert!(is_match("root", b"x root y"));
        assert!(!is_match("nope", b"root:x:0:0"));
        // `.` matches exactly one character.
        assert!(is_match("r..t", b"root:x"));
        assert!(!is_match("r..t", b"rt"));
        // `*` matches any run, including none.
        assert!(is_match("r*t", b"root"));
        assert!(is_match("r*t", b"rt"));
        assert!(is_match("a*b", b"xaxxb"));
        assert!(!is_match("a*b", b"xb"));
        // Backslash escapes make `*` / `.` literal.
        assert!(is_match("\\*", b"a*b"));
        assert!(!is_match("\\*", b"abc"));
        assert!(is_match("a\\.b", b"xa.b"));
        assert!(!is_match("a\\.b", b"xaxb"));
        // An empty pattern matches everything (like grep).
        assert!(is_match("", b"anything"));
    }

    #[test]
    fn wc_counts_across_chunk_boundaries() {
        use super::count_chunk;
        // A word split across chunks keeps its count; the whitespace
        // state carries the boundary.
        let mut lines = 0u32;
        let mut words = 0u32;
        let mut prev_ws = true;
        count_chunk(b"hello wor", &mut lines, &mut words, &mut prev_ws);
        assert_eq!((lines, words, prev_ws), (0, 2, false));
        count_chunk(b"ld\nnext", &mut lines, &mut words, &mut prev_ws);
        assert_eq!((lines, words, prev_ws), (1, 3, false));
        // Leading/tab whitespace and trailing newlines.
        let mut lines = 0u32;
        let mut words = 0u32;
        let mut prev_ws = true;
        count_chunk(b"   hi \t yo\n", &mut lines, &mut words, &mut prev_ws);
        assert_eq!((lines, words), (1, 2));
        // An empty chunk is a no-op.
        let mut lines = 0u32;
        let mut words = 0u32;
        let mut prev_ws = false;
        count_chunk(b"", &mut lines, &mut words, &mut prev_ws);
        assert_eq!((lines, words, prev_ws), (0, 0, false));
    }

    #[test]
    fn parse_n_reads_the_line_count() {
        use super::parse_n;
        let av = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        // Default: 10 lines, first file arg at argv[1].
        assert_eq!(parse_n(&av(&["head"])), Some((10, 1)));
        assert_eq!(parse_n(&av(&["head", "file"])), Some((10, 1)));
        // `-n N` (two-arg form) and `-nN` (attached) shift the file args.
        assert_eq!(parse_n(&av(&["head", "-n", "5"])), Some((5, 3)));
        assert_eq!(parse_n(&av(&["tail", "-n5"])), Some((5, 2)));
        assert_eq!(parse_n(&av(&["head", "-n", "0"])), Some((0, 3)));
        assert_eq!(
            parse_n(&av(&["head", "-n", "5", "a", "b"])),
            Some((5, 3))
        );
        // An unparsable count or an unknown option is a usage error.
        assert_eq!(parse_n(&av(&["head", "-n", "abc"])), None);
        assert_eq!(parse_n(&av(&["head", "-x"])), None);
        assert_eq!(parse_n(&av(&["head", "-n"])), None); // missing count
        // A negative count is not supported (usage error).
        assert_eq!(parse_n(&av(&["head", "-n", "-5"])), None);
    }

    #[test]
    fn drop_lines_trims_the_window() {
        use super::drop_lines;
        assert_eq!(drop_lines(b"a\nb\nc\n", 0), b"a\nb\nc\n");
        assert_eq!(drop_lines(b"a\nb\nc\n", 1), b"b\nc\n");
        assert_eq!(drop_lines(b"a\nb\nc\n", 2), b"c\n");
        assert_eq!(drop_lines(b"a\nb\nc\n", 3), b"");
        // Dropping more complete lines than exist drops everything,
        // including a trailing unterminated line.
        assert_eq!(drop_lines(b"a\nb\nc\n", 5), b"");
        // A partial (unterminated) final line survives the drop of the
        // complete lines before it...
        assert_eq!(drop_lines(b"a\npartial", 1), b"partial");
        // ...but is gone when it must be dropped too.
        assert_eq!(drop_lines(b"a\npartial", 2), b"");
        // A buffer with no newline at all is one (unterminated) line.
        assert_eq!(drop_lines(b"partial", 1), b"");
        assert_eq!(drop_lines(b"", 1), b"");
    }

    #[test]
    fn count_lines_counts_newlines() {
        use super::count_lines;
        assert_eq!(count_lines(b""), 0);
        assert_eq!(count_lines(b"ab"), 0);
        assert_eq!(count_lines(b"a\nb\n"), 2);
        assert_eq!(count_lines(b"a\nb"), 1); // trailing partial is not a line
    }

    #[test]
    fn split_lines_keeps_terminators_and_the_final_fragment() {
        use super::split_lines;
        assert_eq!(split_lines(b"a\nb\n"), vec![b"a\n".to_vec(), b"b\n".to_vec()]);
        // An unterminated final fragment is a line without a newline.
        assert_eq!(split_lines(b"a\nb"), vec![b"a\n".to_vec(), b"b".to_vec()]);
        // A lone newline is one empty line; empty input yields none.
        assert_eq!(split_lines(b"\n"), vec![b"\n".to_vec()]);
        assert!(split_lines(b"").is_empty());
    }

    #[test]
    fn parse_seq_args_reads_the_range() {
        use super::parse_seq_args;
        let av = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        // The three forms: LAST, FIRST LAST, FIRST STEP LAST.
        assert_eq!(parse_seq_args(&av(&["seq", "5"])), Some((1, 5, 1)));
        assert_eq!(parse_seq_args(&av(&["seq", "3", "7"])), Some((3, 7, 1)));
        assert_eq!(parse_seq_args(&av(&["seq", "2", "2", "10"])), Some((2, 10, 2)));
        // Zero is a valid start; FIRST > LAST is valid (prints nothing).
        assert_eq!(parse_seq_args(&av(&["seq", "0", "5"])), Some((0, 5, 1)));
        assert_eq!(parse_seq_args(&av(&["seq", "9", "5"])), Some((9, 5, 1)));
        // Errors: wrong arity, unparsable values, zero step.
        assert_eq!(parse_seq_args(&av(&["seq"])), None);
        assert_eq!(parse_seq_args(&av(&["seq", "1", "2", "3", "4"])), None);
        assert_eq!(parse_seq_args(&av(&["seq", "x"])), None);
        assert_eq!(parse_seq_args(&av(&["seq", "1", "0", "5"])), None);
        // Negative values are rejected (v1 is non-negative integers).
        assert_eq!(parse_seq_args(&av(&["seq", "-5"])), None);
    }

    #[test]
    fn seq_batches_whole_lines_and_keeps_every_byte() {
        use super::{seq_fill_batch, SEQ_BATCH};
        let last = 10_000u64;
        let mut all = Vec::new();
        let mut i = 1u64;
        let mut batches = 0usize;
        loop {
            let mut b = Vec::new();
            let (next, done) = seq_fill_batch(&mut b, i, last, 1);
            if b.is_empty() {
                break;
            }
            assert!(b.len() <= SEQ_BATCH, "a batch must fit one write");
            assert_eq!(b.last(), Some(&b'\n'), "a batch ends on a line boundary");
            all.extend_from_slice(&b);
            batches += 1;
            i = next;
            if done || i > last {
                break;
            }
        }
        let mut want = Vec::new();
        for n in 1..=last {
            want.extend_from_slice(alloc::format!("{}\n", n).as_bytes());
        }
        assert_eq!(all, want, "every line, in order, exactly once");
        assert!(
            batches <= want.len() / SEQ_BATCH + 2,
            "batched ({} batches for {} bytes), not one write per line",
            batches,
            want.len()
        );
        assert!(batches > 1, "the range must exercise more than one batch");

        // A range that ends mid-batch, an empty range, and an advance that
        // would wrap: the last line is emitted, then the loop stops.
        let mut b = Vec::new();
        assert_eq!(seq_fill_batch(&mut b, 1, 5, 1), (6, false));
        assert_eq!(b, b"1\n2\n3\n4\n5\n".to_vec());
        let mut b = Vec::new();
        assert_eq!(seq_fill_batch(&mut b, 9, 5, 1), (9, false));
        assert!(b.is_empty());
        let mut b = Vec::new();
        let (_, done) = seq_fill_batch(&mut b, u64::MAX, u64::MAX, 1);
        assert!(done);
        assert_eq!(b, alloc::format!("{}\n", u64::MAX).into_bytes());
    }

    #[test]
    fn expand_set_expands_ranges_and_escapes() {
        use super::expand_set;
        // Literals pass through; ranges expand ascending.
        assert_eq!(expand_set("abc"), Some(b"abc".to_vec()));
        assert_eq!(expand_set("a-cx-z"), Some(b"abcxyz".to_vec()));
        assert_eq!(expand_set("a-z"), Some(b"abcdefghijklmnopqrstuvwxyz".to_vec()));
        // A leading or trailing `-` is a literal minus.
        assert_eq!(expand_set("-a"), Some(b"-a".to_vec()));
        assert_eq!(expand_set("a-"), Some(b"a-".to_vec()));
        assert_eq!(expand_set("a-z-"), Some(b"abcdefghijklmnopqrstuvwxyz-".to_vec()));
        // Escapes: newline, tab, CR, backslash.
        assert_eq!(expand_set("\\n\\t\\r\\\\"), Some(vec![b'\n', b'\t', b'\r', b'\\']));
        // A range never extends past an escape: `a-\n` is a, -, newline.
        assert_eq!(expand_set("a-\\n"), Some(b"a-\n".to_vec()));
        // Malformed sets: descending range, trailing backslash.
        assert_eq!(expand_set("z-a"), None);
        assert_eq!(expand_set("a\\"), None);
    }

    #[test]
    fn build_table_and_tr_chunk_translate_and_delete() {
        use super::{build_delete, build_map, tr_chunk};
        // `tr a-z A-Z`: lower-case maps to upper, everything else passes.
        let t = build_map(b"abcdefghijklmnopqrstuvwxyz", b"ABCDEFGHIJKLMNOPQRSTUVWXYZ");
        assert_eq!(tr_chunk(b"hello world", &t, false), b"HELLO WORLD".to_vec());
        // A longer SET1 repeats SET2's last byte (GNU semantics).
        let t = build_map(b"abc", b"x");
        assert_eq!(tr_chunk(b"abcabc", &t, false), b"xxxxxx".to_vec());
        // Bytes outside SET1 are the identity.
        let t = build_map(b"aeiou", b"AEIOU");
        assert_eq!(tr_chunk(b"hello", &t, false), b"hEllO".to_vec());
        // `tr -d`: set members drop, everything else passes.
        let t = build_delete(b"l");
        assert_eq!(tr_chunk(b"hello", &t, true), b"heo".to_vec());
        let t = build_delete(b"aeiou");
        assert_eq!(tr_chunk(b"hello world", &t, true), b"hll wrld".to_vec());
        // An empty delete set keeps everything.
        let t = build_delete(b"");
        assert_eq!(tr_chunk(b"abc", &t, true), b"abc".to_vec());
    }

    #[test]
    fn parse_cut_ranges_reads_lists() {
        use super::parse_cut_ranges;
        // A lone position, mixed lists, open and from-start ranges.
        assert_eq!(parse_cut_ranges("1"), Some(vec![(1, 1)]));
        assert_eq!(parse_cut_ranges("1,3-5"), Some(vec![(1, 1), (3, 5)]));
        assert_eq!(parse_cut_ranges("-3"), Some(vec![(1, 3)]));
        assert_eq!(parse_cut_ranges("2-"), Some(vec![(2, 0)]));
        assert_eq!(parse_cut_ranges("-"), Some(vec![(1, 0)]));
        assert_eq!(parse_cut_ranges("5-7,1,9-"), Some(vec![(5, 7), (1, 1), (9, 0)]));
        // Errors: empty list, zero, descending, unparsable, empty member.
        assert_eq!(parse_cut_ranges(""), None);
        assert_eq!(parse_cut_ranges("0"), None);
        assert_eq!(parse_cut_ranges("3-2"), None);
        assert_eq!(parse_cut_ranges("abc"), None);
        assert_eq!(parse_cut_ranges("1,"), None);
        assert_eq!(parse_cut_ranges("1-2-"), None);
    }

    #[test]
    fn cut_line_selects_fields_and_chars() {
        use super::cut_line;
        // Field mode: single, multiple, and open ranges; the join uses
        // the delimiter; out-of-range fields are omitted entirely.
        assert_eq!(cut_line(b"a:b:c", 0, b':', &[(2, 2)]), b"b\n");
        assert_eq!(cut_line(b"a:b:c", 0, b':', &[(1, 1), (3, 3)]), b"a:c\n");
        assert_eq!(cut_line(b"a:b:c", 0, b':', &[(2, 0)]), b"b:c\n");
        assert_eq!(cut_line(b"a:b:c", 0, b':', &[(1, 0)]), b"a:b:c\n");
        assert_eq!(cut_line(b"a:b:c", 0, b':', &[(1, 1), (9, 9)]), b"a\n");
        assert_eq!(cut_line(b"a::c", 0, b':', &[(2, 2)]), b"\n"); // empty field
        assert_eq!(cut_line(b"a::c", 0, b':', &[(1, 2)]), b"a:\n");
        assert_eq!(cut_line(b"hello", 0, b'\t', &[(1, 1)]), b"hello\n"); // no delim
        // Char mode: positions concatenated, open range to line end.
        assert_eq!(cut_line(b"hello", 1, b'\t', &[(1, 3)]), b"hel\n");
        assert_eq!(cut_line(b"hello", 1, b'\t', &[(2, 0)]), b"ello\n");
        assert_eq!(cut_line(b"hello", 1, b'\t', &[(1, 2)]), b"he\n");
        assert_eq!(cut_line(b"hello", 1, b'\t', &[(1, 1), (3, 3), (5, 5)]), b"hlo\n");
        assert_eq!(cut_line(b"hello", 1, b'\t', &[(9, 9)]), b"\n"); // all out of range
        // An empty line yields a bare newline in both modes.
        assert_eq!(cut_line(b"", 1, b'\t', &[(1, 1)]), b"\n");
        assert_eq!(cut_line(b"", 0, b':', &[(1, 1)]), b"\n");
    }

    #[test]
    fn uniq_run_output_formats_runs() {
        use super::{read_u32, uniq_run_output};
        // A data vec holding the representative "pear" with a count.
        let build = |count: u32| {
            let mut d = vec![0u8; 18];
            d[5..9].copy_from_slice(&count.to_le_bytes());
            d[9..13].copy_from_slice(&4u32.to_le_bytes());
            d[17] = 1;
            d.extend_from_slice(b"pear");
            d
        };
        // Default: every run prints, count ignored.
        assert_eq!(uniq_run_output(&build(3), 0), b"pear\n");
        assert_eq!(uniq_run_output(&build(1), 0), b"pear\n");
        // -c: the {:>7} count prefix.
        assert_eq!(uniq_run_output(&build(3), 1), b"      3 pear\n");
        assert_eq!(uniq_run_output(&build(12), 1), b"     12 pear\n");
        // -d: only runs longer than one line.
        assert_eq!(uniq_run_output(&build(3), 2), b"pear\n");
        assert_eq!(uniq_run_output(&build(1), 2), b"");
        // -u: only runs of exactly one.
        assert_eq!(uniq_run_output(&build(1), 3), b"pear\n");
        assert_eq!(uniq_run_output(&build(3), 3), b"");
        // The helper reads rep_len/count from the header itself.
        assert_eq!(read_u32(&build(7), 5), 7);
    }

    #[test]
    fn uniq_process_line_tracks_runs() {
        use super::{read_u32, uniq_process_line};
        // Empty header: phase 0, mode 0, no run yet.
        let mut d = vec![0u8; 18];
        // The first line becomes the representative, no emission.
        uniq_process_line(&mut d, b"a".to_vec());
        assert_eq!(&d[18..19], b"a");
        assert_eq!(read_u32(&d, 5), 1); // count
        assert_eq!(read_u32(&d, 9), 1); // rep_len
        assert_eq!(d[17], 1); // have_rep
        assert_eq!(d[0], 0); // phase unchanged
        // An equal line grows the run, still no emission.
        uniq_process_line(&mut d, b"a".to_vec());
        assert_eq!(read_u32(&d, 5), 2);
        assert_eq!(d[0], 0);
        // A different line emits the run (phase 2, pending set) and
        // becomes the new representative.
        uniq_process_line(&mut d, b"b".to_vec());
        assert_eq!(d[0], 2);
        assert_eq!(read_u32(&d, 13), 2); // out_len = "a\n"
        let out_len = read_u32(&d, 13) as usize;
        assert_eq!(&d[d.len() - out_len..], b"a\n");
        assert_eq!(&d[18..19], b"b");
        assert_eq!(read_u32(&d, 5), 1);
        // An empty line is a valid representative: have_rep keeps it
        // distinct from "no run yet", so a second empty line matches.
        let mut d = vec![0u8; 18];
        uniq_process_line(&mut d, Vec::new());
        assert_eq!(d[17], 1);
        assert_eq!(read_u32(&d, 9), 0); // rep_len 0, but have_rep set
        uniq_process_line(&mut d, Vec::new());
        assert_eq!(read_u32(&d, 5), 2);
        assert_eq!(d[0], 0);
    }

    #[test]
    fn sort_orders_lines_lexicographically() {
        use super::{line_key, split_lines};
        let mut lines = split_lines(b"pear\napple\nfig\ndate\n");
        lines.sort_by(|a, b| line_key(a).cmp(line_key(b)));
        let out: Vec<Vec<u8>> = vec![b"apple\n".to_vec(), b"date\n".to_vec(), b"fig\n".to_vec(), b"pear\n".to_vec()];
        assert_eq!(lines, out);
        // Byte (C-locale) order, not numeric: "a10" sorts before "a2".
        let mut lines = split_lines(b"a2\na10\n");
        lines.sort_by(|a, b| line_key(a).cmp(line_key(b)));
        assert_eq!(lines, vec![b"a10\n".to_vec(), b"a2\n".to_vec()]);
        // Empty lines sort first; the unterminated final line sorts by
        // its content (the key strips the terminator).
        let mut lines = split_lines(b"z\n\nb\na");
        lines.sort_by(|a, b| line_key(a).cmp(line_key(b)));
        assert_eq!(
            lines,
            vec![
                b"\n".to_vec(),
                b"a".to_vec(),
                b"b\n".to_vec(),
                b"z\n".to_vec()
            ]
        );
    }

    #[test]
    fn path_candidates_searches_path_dirs() {
        use super::path_candidates;
        // A slash token skips the search path entirely.
        assert_eq!(
            path_candidates("/bin/cat", "/usr/bin:/bin"),
            vec!["/bin/cat"]
        );
        // Bare names try each directory in order.
        assert_eq!(
            path_candidates("cat", "/usr/bin:/bin"),
            vec!["/usr/bin/cat", "/bin/cat"]
        );
        // Empty directories are skipped (double colons, trailing colon);
        // an empty PATH yields no candidates (unresolvable → 127).
        assert_eq!(
            path_candidates("cat", "/bin::/usr"),
            vec!["/bin/cat", "/usr/cat"]
        );
        // PATH dirs are used literally, so a trailing slash doubles up.
        assert_eq!(
            path_candidates("cat", "/usr/bin/"),
            alloc::vec!["/usr/bin//cat"]
        );
        assert_eq!(path_candidates("cat", ""), Vec::<String>::new());
    }

    // ── `catalog sql`: the SQL path, from the caller's side ──────────────────

    use super::catalog_run;
    use aerosls_proto::catalops::{CatPage, CatRefusal, CatResult, CatalogOps};
    use aerosls_proto::{
        CatApp, CatCell, CatInfo, CatRows, CatStat, CatValue, CAT_ERR_EXIST, CAT_ERR_NOENT,
        CAT_MAX_NAME, CAT_OBJ_TYPE_PROGRAM,
    };

    /// A catalog channel that RECORDS what the applet asked for and answers
    /// with a scripted page. This applet's whole job is argv -> request and
    /// reply -> text, so the test pins exactly those two directions and needs
    /// no kernel on either side of them.
    struct FakeCat {
        sql: Vec<u8>,
        page: u16,
        limit: u8,
        rows: CatRows,
        refuse: Option<&'static str>,
        /// What `catalog install` asked the channel for: (name, type, pages).
        install: Option<(Vec<u8>, u8, u16)>,
    }

    fn sql_page() -> CatRows {
        CatRows {
            ncols: 2,
            nrows: 1,
            more: true,
            truncated: false,
            page: 2,
            total: 5,
            columns: alloc::vec![b"name".to_vec(), b"email".to_vec()],
            rows: alloc::vec![alloc::vec![
                CatCell { null: false, value: b"ada".to_vec() },
                CatCell { null: true, value: Vec::new() },
            ]],
        }
    }

    impl CatalogOps for FakeCat {
        fn cat_info(&mut self) -> CatResult<CatInfo> {
            unreachable!("the sql arm never asks for INFO")
        }
        fn cat_list(&mut self, _p: u16, _s: u16) -> CatResult<CatPage> {
            unreachable!("the sql arm never lists")
        }
        fn cat_stat(&mut self, _n: &[u8]) -> CatResult<CatStat> {
            unreachable!("the sql arm never stats")
        }
        fn cat_read(&mut self, _n: &[u8], _k: &[u8]) -> CatResult<CatValue> {
            unreachable!("the sql arm never reads")
        }
        fn cat_query(&mut self, sql: &[u8], page: u16, limit: u8) -> CatResult<CatRows> {
            self.sql = sql.to_vec();
            self.page = page;
            self.limit = limit;
            match self.refuse {
                Some(t) => Err(CatRefusal::new(CAT_ERR_NOENT, t)),
                None => Ok(self.rows.clone()),
            }
        }
        fn cat_app_install(
            &mut self,
            name: &[u8],
            obj_type: u8,
            size_pages: u16,
        ) -> CatResult<CatApp> {
            self.install = Some((name.to_vec(), obj_type, size_pages));
            match self.refuse {
                Some(t) => Err(CatRefusal::new(CAT_ERR_EXIST, t)),
                None => Ok(CatApp {
                    object_id: 0xABCD_0000_0000_0001,
                    partition: 9,
                    owner_uid: 1000,
                    obj_type: CAT_OBJ_TYPE_PROGRAM,
                    tier: 2,
                    size_pages,
                }),
            }
        }
    }

    fn fake() -> FakeCat {
        FakeCat {
            sql: Vec::new(),
            page: 0,
            limit: 0,
            rows: sql_page(),
            refuse: None,
            install: None,
        }
    }

    fn argv_of(parts: &[&str]) -> Vec<String> {
        parts.iter().map(|s| s.to_string()).collect()
    }

    /// The statement arrives SPLIT (the shell tokenised it), so the applet
    /// rejoins it — and the flags are parsed before it, in order. The page it
    /// prints is the head's, and NULL is printed as NULL rather than as an
    /// empty field: the engine distinguishes them and so must the reader.
    #[test]
    fn sql_rejoins_the_split_statement_and_parses_its_flags() {
        let mut c = fake();
        let argv = argv_of(&[
            "catalog", "sql", "--page", "2", "--limit", "3",
            "SELECT", "name", "FROM", "app.users",
        ]);
        let (code, text) = catalog_run(&mut c, &argv);
        assert_eq!(code, 0, "{}", text);
        assert_eq!(c.sql, b"SELECT name FROM app.users", "the statement is rejoined");
        assert_eq!((c.page, c.limit), (2, 3), "flags parse, in order");
        assert!(
            text.contains("page 2: 1 row(s), 5 total, more follow"),
            "the head is reported: {:?}",
            text
        );
        assert!(text.contains("name  email"), "columns first: {:?}", text);
        assert!(text.contains("ada  NULL"), "NULL prints as NULL: {:?}", text);
    }

    /// A refusal is the SERVICE'S line, printed verbatim — §9.1's contract,
    /// and the reason the status is never reduced to a number here.
    #[test]
    fn sql_a_refusal_is_printed_verbatim() {
        let mut c = fake();
        c.refuse = Some("CAT_QUERY refused by kernel.env.catalog: only SELECT is served");
        let (code, text) = catalog_run(&mut c, &argv_of(&["catalog", "sql", "DELETE FROM t"]));
        assert_eq!(code, 1, "a refusal is not success: {:?}", text);
        assert!(
            text.contains("CAT_QUERY refused by kernel.env.catalog: only SELECT is served"),
            "the service's own words: {:?}",
            text
        );
        assert!(
            !text.contains("DELETE"),
            "the refused statement is not echoed back as if it had run"
        );
    }

    // ── `catalog install`: CAT_APP_INSTALL, from the caller's side ─────────

    /// The applet asks for a PROGRAM with the name and page count it was
    /// given, and prints the identity the KERNEL stamped — the partition and
    /// uid — rather than the ones the caller might have expected. That
    /// distinction is the verb's whole argument.
    #[test]
    fn install_asks_for_a_program_and_prints_the_kernels_stamp() {
        let mut c = fake();
        let (code, text) = catalog_run(&mut c, &argv_of(&["catalog", "install", "hello.app", "5"]));
        assert_eq!(code, 0, "{}", text);
        assert_eq!(
            c.install,
            Some((b"hello.app".to_vec(), CAT_OBJ_TYPE_PROGRAM, 5)),
            "the name, the type and the pages, and nothing else"
        );
        assert!(text.contains("installed hello.app"), "{:?}", text);
        assert!(text.contains("partition 9"), "the kernel's stamp: {:?}", text);
        assert!(text.contains("owner uid 1000"), "{:?}", text);
        assert!(text.contains("5 page(s)"), "{:?}", text);
        assert!(text.contains("no image, no capability"), "{:?}", text);
    }

    /// A refused install is a refusal (exit 1) that prints the service's own
    /// line — an EXIST is not a success with a zero id.
    #[test]
    fn install_a_refusal_is_printed_verbatim() {
        let mut c = fake();
        c.refuse = Some("CAT_APP_INSTALL refused by kernel.env.catalog: the name already exists");
        let (code, text) = catalog_run(&mut c, &argv_of(&["catalog", "install", "dup.app", "1"]));
        assert_eq!(code, 1, "a refusal is not success: {:?}", text);
        assert!(
            text.contains("CAT_APP_INSTALL refused by kernel.env.catalog: the name already exists"),
            "the service's own words: {:?}",
            text
        );
    }

    /// Usage failures never reach the wire: no name, no page count, a
    /// non-numeric or zero page count, and a name at the wire's own limit are
    /// all exit 2 with the usage line.
    #[test]
    fn install_usage_errors_never_reach_the_wire() {
        let mut c = fake();
        for argv in [
            argv_of(&["catalog", "install"]),
            argv_of(&["catalog", "install", "app"]),
            argv_of(&["catalog", "install", "app", "x"]),
            argv_of(&["catalog", "install", "app", "0"]),
        ] {
            let (code, text) = catalog_run(&mut c, &argv);
            assert_eq!(code, 2, "{:?}: {}", argv, text);
            assert!(text.contains("usage: catalog"), "{:?}", text);
        }
        let long = "a".repeat(CAT_MAX_NAME);
        let (code, _) = catalog_run(&mut c, &argv_of(&["catalog", "install", &long, "1"]));
        assert_eq!(code, 2, "a name at the wire's limit is refused here");
        assert!(c.install.is_none(), "nothing was sent");
    }

    /// Usage failures are usage failures: no statement, a non-numeric flag,
    /// or a --limit outside the service's own 1..=4 are all exit 2 with the
    /// usage line, and none of them reaches the wire.
    #[test]
    fn sql_usage_errors_never_reach_the_wire() {
        let mut c = fake();
        let (code, _) = catalog_run(&mut c, &argv_of(&["catalog", "sql"]));
        assert_eq!(code, 2, "a statement is required");
        assert!(c.sql.is_empty(), "nothing was sent");

        let (code, _) = catalog_run(&mut c, &argv_of(&["catalog", "sql", "--limit", "x", "SELECT 1"]));
        assert_eq!(code, 2, "a non-numeric flag is a usage error");

        let (code, text) = catalog_run(&mut c, &argv_of(&["catalog", "sql", "--limit", "9", "SELECT 1"]));
        assert_eq!(code, 2, "a limit past the service's cap is a usage error");
        assert!(text.contains("--limit must be 1..=4"), "{:?}", text);
        assert!(c.sql.is_empty(), "nothing was sent");
    }
}
