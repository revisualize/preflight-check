# preflight-check

[![ci](https://github.com/revisualize/preflight-check/actions/workflows/ci.yml/badge.svg)](https://github.com/revisualize/preflight-check/actions/workflows/ci.yml)
[![test](https://github.com/revisualize/preflight-check/actions/workflows/test.yml/badge.svg)](https://github.com/revisualize/preflight-check/actions/workflows/test.yml)
[![shellcheck](https://github.com/revisualize/preflight-check/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/revisualize/preflight-check/actions/workflows/shellcheck.yml)
[![bash-compat](https://github.com/revisualize/preflight-check/actions/workflows/bash-compat.yml/badge.svg)](https://github.com/revisualize/preflight-check/actions/workflows/bash-compat.yml)
[![markdown-lint](https://github.com/revisualize/preflight-check/actions/workflows/markdown-lint.yml/badge.svg)](https://github.com/revisualize/preflight-check/actions/workflows/markdown-lint.yml)
[![links](https://github.com/revisualize/preflight-check/actions/workflows/links.yml/badge.svg)](https://github.com/revisualize/preflight-check/actions/workflows/links.yml)
[![content-policy](https://github.com/revisualize/preflight-check/actions/workflows/content-policy.yml/badge.svg)](https://github.com/revisualize/preflight-check/actions/workflows/content-policy.yml)
[![license: all rights reserved](https://img.shields.io/badge/license-all%20rights%20reserved-lightgrey)](LICENSE)

**Project page:** [revisualized.com/projects/preflight-check](https://revisualized.com/projects/preflight-check)

A manifest-driven environment checker that runs before real work does: required commands exist, paths are readable or writable, variables are set, disk has room, the clock is synchronized. Every failed check is reported at once, in plain language, so a broken environment is a readable report instead of a mid-run mystery.

The manifest is the point. A file of assumptions sitting next to the script it protects is documentation that executes.

## The manifest

Plain text in a regular file, one assumption per line, tokens separated by spaces or tabs, LF or CRLF line endings. Comments and blank lines are ignored, and the file must hold at least one directive. Each directive takes exactly the arguments in the table below; a line with more or fewer is a manifest error.

```text
# nightly_report.preflight
command    curl
command    jq
readable   /etc/nightly_report/settings.json
writable   /var/lib/nightly_report
directory  /var/lib/nightly_report
variable   REPORT_RECIPIENT
disk_space /var/lib/nightly_report 500
clock_sync
```

| Directive | Arguments | Checks |
|-----------|-----------|--------|
| `command` | name | Bash's own `PATH` search, which passes over files without execute permission, ends at an executable regular file. A shell builtin, keyword, alias, or function does not count, and neither does a file without execute permission, a directory, or a symlink to nothing. If the search ends at a FIFO, socket, or device with execute permission, the check fails rather than looking further along `PATH`, because Bash would try that file too and can hang on it. A name containing `/` is a manifest error, and a name such as `-a` is looked up as a name, not read as an option |
| `readable` | path | The path exists and passes the read-permission test for the user running the checker |
| `writable` | path | The path passes the write-permission test; a directory must also pass the search-permission test, since creating a file in it needs both (see Known limitations) |
| `directory` | path | The path exists and is a directory |
| `variable` | name | The variable is exported into the checker's environment and is non-empty. An exported array or a nameref fails, because what a job would receive differs from what the checker reads. The name must be a valid shell variable name (`[A-Za-z_][A-Za-z0-9_]*`) and must not begin with `preflight_`, which the checker reserves for its own variables |
| `disk_space` | path, MiB | At least that many MiB (1,048,576 bytes each) are free on the filesystem that holds the path. Free space is read in bytes and rounded down, so a path 1 byte short of the minimum fails. The figure is a whole number of 1 to 15 digits. `df` must print its `Avail` header and one figure of up to 18 digits, ending in one newline; any other output, an extra blank line or a NUL byte included, fails the check as unreadable |
| `clock_sync` | none | `timedatectl` or `chronyc`, found on `PATH` as an executable regular file, confirms NTP synchronization. `timedatectl` must print `yes` for `NTPSynchronized`. `chronyc tracking` must print exactly one `Leap status` line reading `Normal`, `Insert second`, or `Delete second`, and exactly one `Reference ID` line whose ID is neither `00000000` (no source) nor `7F7F0101` (local reference mode, where chronyd serves its own clock); a second or malformed line with either label fails, whatever its spacing or letter case. Each tool's output must end in a newline, and output holding a NUL byte does not confirm anything. If the first tool cannot confirm synchronization, the second is tried |

## Usage

```sh
bash preflight_check.sh nightly_report.preflight
```

The checker takes exactly one argument, the manifest. Any other number of arguments is a usage error (exit 2).

In front of a job, so it refuses to start in a broken world. `bash -p` ignores `SHELLOPTS`, `BASHOPTS`, `BASH_ENV`, and exported functions, so an inherited `xtrace` or `noexec` cannot turn on. `PS4` and `PATH` still reach the checker (see Known limitations).

```sh
bash -p preflight_check.sh nightly_report.preflight || exit 1
```

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Every check passed (at least one check ran) |
| 1 | One or more checks failed |
| 2 | Wrong number of arguments, or the manifest is not found, unreadable (including a read error partway through), a directory or other non-regular file, holding no checks, or malformed. Every malformed line is reported, and no check runs |

## Design notes

**Every failed check is reported, then one exit.** Fix-rerun-fix-rerun against a checker that reveals one failure per run is a specific misery everyone has lived. The manifest is validated in full before any check runs, so a malformed manifest also reports every bad line at once.

**An unverifiable check is a failed check.** If `clock_sync` is asked for and neither `timedatectl` nor `chronyc` can confirm synchronization, or neither is installed, the check fails with that explanation rather than skipping. A tool counts only if it is an executable regular file, exits 0, and its output confirms synchronization. If `df` cannot report on the path given to `disk_space`, that is a failure, not a pass. A preflight that silently waives what it cannot verify converts the manifest from a contract into a suggestion.

**What could not be read is reported and never counts as agreement.** A run that checked nothing never reports success. A partial result says what it left out. Here that means a check whose answer could not be read fails (exit 1), a manifest that could not be read or holds no checks exits 2, and `PREFLIGHT OK` appears only when every check in the manifest ran and passed. This tool accepts no partial result.

**A malformed manifest is a loud error.** A directive with the wrong number of arguments (too few or too many), a MiB figure that is not 1 to 15 digits, a `variable` name that is not a valid shell name or that begins with the reserved `preflight_` prefix, a `command` given a path, or an unrecognized keyword exits 2, and nothing is checked. A directive that silently does nothing is a check you believe exists and do not have. A manifest with no checks exits 2 as well: a file truncated to zero bytes by a failed deploy stops the job instead of passing it.

**The checker makes no changes to the host.** No directory creation, no remediation, no probe files. It runs `df`, `cat`, `tr`, and `timedatectl` or `chronyc`, which only read state. Each is found by Bash's `PATH` search and must be an executable regular file, so a FIFO of the same name cannot block the run. A preflight with side effects is a second thing to preflight. The manifest is read once, by redirection, and the checks run from that copy, so a file replaced after it was validated cannot change what runs, and a manifest named `-` is that file, not standard input.

**Inherited functions, aliases, and shell options are reset.** Run with `bash`, the checker first removes any functions and aliases it inherited and turns off `errexit`, `xtrace`, `verbose`, `posix`, `nocasematch`, and `expand_aliases`. An exported function named `df` or `type` cannot answer for a check, and an inherited `errexit` cannot cut the report short. Sourcing the file for tests defines its functions and `preflight_` globals, runs no manifest, and leaves the caller's options alone, along with any function whose name differs from one of the checker's own; it is told apart from a run by whether `return` works at the top of the file, tested in POSIX mode, where no function can replace `return`. Running it with `bash` always runs the manifest, and no environment variable that the checker reads switches the checks off. Bash itself acts on a few variables before the checker's first line; Known limitations lists them, and `bash -p` ignores them.

## Known limitations

- The seven directives cover presence, not correctness. A dependency present at the wrong version, or a path writable but on the wrong filesystem, are outside the contract by design.
- `command` confirms that an executable file of that name is on `PATH`; it does not run it. A program that is present but broken (a missing library, a bad interpreter line) still passes.
- `disk_space` measures the filesystem that holds the path you name. Name the directory the job writes to: free space on any other mount is not checked.
- `disk_space` requires GNU coreutils `df --output`. On BSD or busybox userlands it reports a hard failure rather than a wrong answer.
- Given the device file of a mounted filesystem (a block special file under `/dev`), GNU `df` reports the space on that mounted filesystem, not on the filesystem that holds `/dev`.
- Comment stripping removes everything after `#`, even inside a token: `command curl#x` checks `curl`. Paths containing that character cannot be expressed.
- Tokens are separated by spaces and tabs, so a path or name containing a space or tab cannot be expressed.
- `writable` is a permission test. It is false on a read-only mount, even as root, but a later write can still fail on a full disk or a quota. A read-only mount does not affect `readable`.
- Checks run as the user who runs the checker. Run it as the job's user, in the job's environment, or `readable`, `writable`, and `variable` answer for someone else. Root with the usual capabilities (`CAP_DAC_OVERRIDE`, `CAP_DAC_READ_SEARCH`) passes `readable` and `writable` for a local file whatever its permission bits, a mode 000 file included, and passes `writable` for a directory without search permission. Root without those capabilities is held to the permission bits, and an NFS export with `root_squash` or a security module such as SELinux or AppArmor can refuse root as well.
- `command` follows `PATH` as the checker sees it. A relative entry (`.`, `bin`, or an empty entry) resolves against the directory the checker runs in, so run it from the job's working directory or keep `PATH` absolute.
- `variable` checks the checker's own environment. Bash sets and exports `PWD` and `SHLVL` itself, so those pass even where the job's environment lacks them. `_` is a special parameter that the export test does not see, so `variable _` fails. The checker clears `POSIXLY_CORRECT` while it starts, so `variable POSIXLY_CORRECT` always fails.
- Bash applies `SHELLOPTS`, `BASHOPTS`, `PS4`, and the file named in `BASH_ENV` before the checker's first line, so plain `bash` trusts them. An inherited `noexec` or `onecmd` ends the run before the checker starts, with exit 0 and no report. An inherited `xtrace` with a `PS4` that expands a variable prints its value for the lines that run before tracing is turned off. A `BASH_ENV` file that aliases a keyword such as `if` stops Bash from parsing the checker (exit 2). The checker removes the functions and aliases such a file defines but cannot undo anything else it does. `bash -p` ignores `SHELLOPTS`, `BASHOPTS`, `BASH_ENV`, and exported functions, so use it where the environment is not trusted. The `bash` found on `PATH` and the coreutils it calls are trusted either way.
- Results describe the moment of the check. A command removed, a disk filled, or a variable changed between the check and the job is not caught.
- The `chronyc` reading is tested against the output format in the chronyc documentation; the test suite does not run chronyd.
- Manifests are read as text. A NUL byte, or byte 0x01, anywhere on a manifest line is a manifest error (exit 2), because a path holding it could name a real file; bytes are not checked for valid UTF-8.

## Requirements

Bash 4.2 or newer and GNU coreutils (`df`, `cat`, `tr`). `timedatectl` or `chronyc` when `clock_sync` is used. The tests also need bats-core.

## Tests

```sh
bash test/run_all_tests.sh
```

## Continuous integration

Each badge above is its own GitHub Actions workflow in `.github/workflows/`. Every workflow runs on each push and pull request, can be re-run by hand from the Actions tab, and links to its run history.

| Workflow | A green badge means |
|---|---|
| [`ci`](https://github.com/revisualize/preflight-check/actions/workflows/ci.yml) | `bash test/run_all_tests.sh` passed in both jobs of the shared workflow matrix (Python 3.9 and 3.12; this tool itself uses no Python) and reported a non-zero count of executed tests, and shellcheck found nothing at style severity. |
| [`test`](https://github.com/revisualize/preflight-check/actions/workflows/test.yml) | `bash test/run_all_tests.sh` passed in both jobs of the shared workflow matrix (Python 3.9 and 3.12; this tool itself uses no Python). The run fails if any suite fails or if zero tests executed, and the job summary lists each suite with its test count. |
| [`shellcheck`](https://github.com/revisualize/preflight-check/actions/workflows/shellcheck.yml) | Every shell script outside `test/fixtures/` parses with `bash -n` and has no shellcheck findings at style severity. |
| [`bash-compat`](https://github.com/revisualize/preflight-check/actions/workflows/bash-compat.yml) | The test suite passed under every Bash release from the floor stated in Requirements through 5.3, each built from its release source. |
| [`markdown-lint`](https://github.com/revisualize/preflight-check/actions/workflows/markdown-lint.yml) | Every Markdown file passes markdownlint. |
| [`links`](https://github.com/revisualize/preflight-check/actions/workflows/links.yml) | Every link in every Markdown file resolved on the latest run. It also runs weekly, because a link can break with no commit here. |
| [`content-policy`](https://github.com/revisualize/preflight-check/actions/workflows/content-policy.yml) | Every tracked file meets the publishing rules: UTF-8, LF line endings, no em dashes, scripts documented as `bash name.sh`, and vendor-neutral wording. |

A badge reports the latest run of those checks. What the tool needs on your own host is listed under Requirements.

## Related

The [disposable lab starter](https://revisualized.com/projects/disposable-lab-starter) builds a throwaway host to run checks like these against, and holds its snapshot comparison to the same evidence rule.

## License

See [LICENSE](LICENSE). This code is published for viewing as a sample of the author's work. All rights reserved.
