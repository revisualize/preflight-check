#!/usr/bin/env bash
#
# ---------------------------------------------------------------------
# Path:         preflight_check.sh
# Filename:     preflight_check.sh
# Project:      preflight_check
# Description:  Verify environment assumptions declared in a manifest.
#               The whole manifest is validated first; then every check
#               runs and every failed check is reported, then one exit.
# Status:       lab-tested
# Revision:     10
# Updated:      2026-12-12
# Requires:     Bash 4.2 or newer, GNU coreutils (df, cat, tr), and one of
#               timedatectl or chronyc when clock_sync is used
# Included by:  standalone command line tool; sourceable for testing
# Provides:     check_command_exists, check_path_readable,
#               check_path_writable, check_directory_exists,
#               check_variable_set, check_disk_space,
#               check_clock_synchronized, run_manifest
# ---------------------------------------------------------------------
#
# Portability
#   Target shells:  bash 4.2+ (uses arrays and indirect expansion).
#   Tested on:      bash 5.3.9 on Ubuntu 26.04.1.
#   df --output is GNU coreutils 8.21+ and is required. On BSD or
#   busybox userlands the disk_space directive will report a hard
#   failure rather than a wrong answer.
#
# Usage:
#   bash preflight_check.sh <manifest_file>
#   bash -p preflight_check.sh <manifest_file>
#   The second form is for an environment that is not trusted (see the
#   paragraph on executed runs below).
#
# Exit codes:
#   0  every check passed (at least one check ran)
#   1  one or more checks failed
#   2  wrong number of arguments, or the manifest is not found,
#      unreadable, not a regular file, holding no checks, or malformed;
#      every malformed line is reported and no check runs
#
# Sourcing:
#   Sourcing the file (for tests) only defines its functions and its
#   preflight_ globals; it never runs a manifest and does not change
#   shell options or any caller function whose name differs from one of
#   this file's own. Running it with bash always
#   runs the manifest, so an inherited PREFLIGHT_LIB_ONLY cannot switch
#   the check off. Variable names beginning with preflight_ are reserved
#   for the checker.
#
# Executed runs: every inherited shell function and alias is dropped,
#   and the inherited options errexit, xtrace, verbose, posix,
#   nocasematch, and expand_aliases are turned off before the manifest is
#   read. Bash applies SHELLOPTS, BASHOPTS, PS4, and any BASH_ENV startup
#   file before this file's first line, so they are outside the checker's
#   control: an inherited noexec or onecmd ends the run before the reset
#   with exit 0 and no report, and an inherited xtrace with a PS4 that
#   expands variables prints their values for the lines before the reset.
#   bash -p ignores SHELLOPTS, BASHOPTS, BASH_ENV, and exported functions,
#   which is why it is the form to use where the environment is not
#   trusted. The bash found on PATH and the coreutils it calls are trusted.
#

# Sourced or executed is decided by whether return works at the top level
# of this file, which it does only when the file is sourced. The test runs
# in a subshell, so the caller's shell is untouched, in POSIX mode, where
# return is a special builtin that no function can replace; the backslash
# keeps an alias from replacing it. A run from standard input counts as
# executed. BASH_SOURCE and $0 are not compared: bash -c 'source "$0"'
# with this file as $0 sets them equal while sourcing.
preflight_run_mode="executed"
if ( POSIXLY_CORRECT=1; \return 0 2>/dev/null ); then
    preflight_run_mode="sourced"
fi
if [[ "${preflight_run_mode}" == "executed" ]]; then
    # Assigning POSIXLY_CORRECT turns on POSIX mode, in which the special
    # builtins unset and set are found before any function of the same
    # name. That removes inherited functions named builtin or unset, so
    # every builtin call after this point reaches the real builtin. Each
    # command word is escaped because Bash reads this whole block, and
    # expands any alias in it, before expand_aliases is turned off. The
    # function list goes through a here-string rather than process
    # substitution, which Bash 4.2 to 5.0 refuse to parse in POSIX mode.
    POSIXLY_CORRECT=1
    \unset -f builtin unset
    \unset POSIXLY_CORRECT
    \builtin set +o posix +o xtrace +o verbose +o errexit
    \builtin shopt -u nocasematch expand_aliases
    \builtin unalias -a
    preflight_inherited_functions="$(\builtin compgen -A function)"
    while IFS= \builtin read -r preflight_inherited_function; do
        [[ -n "${preflight_inherited_function}" ]] \
            && \builtin unset -f -- "${preflight_inherited_function}"
    done <<< "${preflight_inherited_functions}"
    \builtin unset -v preflight_inherited_function preflight_inherited_functions
fi

# ASCII letters and digits are spelled out, so a locale whose ranges
# include other characters cannot widen what the patterns accept.
preflight_ascii_letters="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
preflight_ascii_digits="0123456789"
preflight_variable_name_pattern="^[${preflight_ascii_letters}_][${preflight_ascii_letters}${preflight_ascii_digits}_]*\$"
preflight_megabyte_figure_pattern="^[${preflight_ascii_digits}]{1,15}\$"
# df --output=avail --block-size=1 prints one header line and one figure.
# Only that exact shape is a reading: spaces around either are allowed,
# nothing else, and read_command_output keeps any extra blank line.
preflight_disk_reading_pattern="^[ ]*Avail[ ]*"$'\n'"[ ]*([${preflight_ascii_digits}]{1,18})[ ]*\$"

preflight_failure_messages=()
preflight_checks_run=0

add_failure() {
    preflight_failure_messages+=("${1}")
}

# find_helper_program <name>
# Sets preflight_helper_path to the file Bash's PATH search finds for a
# program the checker itself runs (cat, tr, df), and fails unless that file
# is an executable regular file. An executable FIFO of the same name would
# block the run, so it is refused before anything reads from it.
find_helper_program() {
    preflight_helper_path="$(type -P -- "${1}" 2>/dev/null)" || preflight_helper_path=""
    [ -n "${preflight_helper_path}" ] && [ -f "${preflight_helper_path}" ] && [ -x "${preflight_helper_path}" ]
}

# read_command_output <command> [arguments]
# Runs the command with LC_ALL=C and leaves its standard output in
# preflight_command_output. Returns the command's own exit status, or 125
# when the command succeeded but tr failed (output may be missing), or 126
# when tr is not an executable regular file on PATH.
# Command substitution alone would drop NUL bytes and every final newline,
# so malformed output could be cleaned up into a valid-looking reading.
# Here each NUL byte becomes byte 0x01, and every reader refuses output
# that holds 0x01. Exactly one final newline is removed, and
# preflight_command_output_newline records whether there was one (1) or
# not (0); a second blank line stays and fails the parser that reads it.
# Both statuses are read from PIPESTATUS inside the substitution, after any
# DEBUG trap the caller set is cleared there: on Bash 4.3 a DEBUG trap
# resets PIPESTATUS before the next command can read it. Clearing it inside
# the substitution leaves the caller's trap in place.
read_command_output() {
    local preflight_capture_status
    local preflight_translate_program
    preflight_command_output=""
    preflight_command_output_newline=0
    find_helper_program tr || return 126
    preflight_translate_program="${preflight_helper_path}"
    preflight_command_output="$(
        trap - DEBUG
        LC_ALL=C "$@" 2>/dev/null | LC_ALL=C "${preflight_translate_program}" '\000' '\001'
        preflight_pipeline_statuses=("${PIPESTATUS[@]}")
        printf '.'
        [ "${preflight_pipeline_statuses[0]}" -eq 0 ] || exit "${preflight_pipeline_statuses[0]}"
        [ "${preflight_pipeline_statuses[1]}" -eq 0 ] || exit 125
        exit 0
    )"
    preflight_capture_status="${?}"
    preflight_command_output="${preflight_command_output%.}"
    if [[ "${preflight_command_output}" == *$'\n' ]]; then
        preflight_command_output_newline=1
        preflight_command_output="${preflight_command_output%$'\n'}"
    fi
    return "${preflight_capture_status}"
}

is_valid_variable_name() {
    [[ "${1}" =~ ${preflight_variable_name_pattern} ]]
}

# A minimum of up to 15 digits stays far below the largest integer Bash can
# compare (2^63 - 1, 19 digits). The limit is deliberately conservative: an
# unbounded figure could overflow, make the test command return 2 instead
# of 0 or 1, and read as "enough space".
is_valid_megabyte_figure() {
    [[ "${1}" =~ ${preflight_megabyte_figure_pattern} ]]
}

# True only for a scalar variable carrying the export attribute, which is
# what a job started from this environment would receive. A plain shell
# variable, including this file's own globals, does not count, and neither
# does an array: an array can carry the export attribute, but Bash never
# places it in a child's environment. A nameref fails too: the checker
# would read the variable it points to, while the child receives the
# name it points to as its value.
is_exported_variable() {
    local preflight_variable_declaration
    local preflight_variable_attributes
    preflight_variable_declaration="$(declare -p "${1}" 2>/dev/null)" || return 1
    [[ "${preflight_variable_declaration}" =~ ^declare\ -([A-Za-z]*) ]] || return 1
    preflight_variable_attributes="${BASH_REMATCH[1]}"
    [[ "${preflight_variable_attributes}" == *x* && "${preflight_variable_attributes}" != *[aAn]* ]]
}

# ---------------------------------------------------------------------
# Individual checks. Each records failures; none exit on its own.
# ---------------------------------------------------------------------

# type -P searches PATH only. command -v would also accept a shell builtin,
# a keyword, an alias, or one of this file's own functions, none of which
# is a program the job can run from PATH. A name with a slash is a path,
# which type -P would accept without searching PATH at all, and -- keeps a
# name such as -a from being read as an option to type. When PATH holds no
# executable file of that name, type -P still returns a file without execute
# permission, so the path it returns must be a regular file that passes -x:
# that is the file the job would run. An executable FIFO or device earlier on
# PATH also fails the check, even when a regular file of the same name comes
# later: Bash picks the earlier one and hangs or fails on it, so the later
# file is not what a Bash job would run.
check_command_exists() {
    local preflight_command_path
    if [[ "${1}" == */* ]]; then
        add_failure "command: expects a program name, not a path: ${1}"
        return
    fi
    if ! preflight_command_path="$(type -P -- "${1}" 2>/dev/null)" \
        || [ -z "${preflight_command_path}" ]; then
        add_failure "command not found in PATH: ${1}"
        return
    fi
    if [ ! -f "${preflight_command_path}" ] || [ ! -x "${preflight_command_path}" ]; then
        add_failure "command on PATH is not an executable regular file: ${1} (${preflight_command_path})"
    fi
}

check_path_readable() {
    [ -r "${1}" ] || add_failure "not readable (missing or permissions): ${1}"
}

# -w is a permission test. It is false on a read-only mount, even as root,
# but it cannot promise that a later write succeeds (a full disk or a quota
# can still refuse it). The checker does not write a probe file. Creating a
# file in a directory needs search permission as well as write permission,
# so a directory must pass -x too.
check_path_writable() {
    if [ -d "${1}" ]; then
        { [ -w "${1}" ] && [ -x "${1}" ]; } \
            || add_failure "not writable: ${1} (a directory needs write and search permission)"
        return
    fi
    [ -w "${1}" ] || add_failure "not writable: ${1}"
}

check_directory_exists() {
    [ -d "${1}" ] || add_failure "not a directory: ${1}"
}

# The name is checked before indirect expansion. ${!name} treats a token
# such as x[$(command)] as an array subscript and runs the command, and an
# invalid name aborts the whole run. Bash scopes locals dynamically, so a
# name used by this file could be read instead of the job's variable; every
# name on this call path begins with preflight_, and that prefix is refused.
check_variable_set() {
    local preflight_variable_value
    if ! is_valid_variable_name "${1}"; then
        add_failure "variable: not a valid shell variable name: ${1}"
        return
    fi
    if [[ "${1}" == preflight_* ]]; then
        add_failure "variable: names beginning with preflight_ are reserved by the checker: ${1}"
        return
    fi
    if ! is_exported_variable "${1}"; then
        add_failure "variable not set in the environment (unset or not exported): ${1}"
        return
    fi
    preflight_variable_value="${!1:-}"
    [ -n "${preflight_variable_value}" ] || add_failure "variable unset or empty: ${1}"
}

# check_disk_space <path> <minimum_megabytes>
#
# An unverifiable check is a failed check. df must exit 0 and print exactly
# its header and one figure in bytes, ending in a newline; any other shape could not be read, so
# the check fails rather than salvage a number from it. df runs with
# LC_ALL=C (read_command_output) so the header is not translated, by the
# full path of an executable regular file so a shell function cannot answer
# and a FIFO cannot block the run, and with -- so a path such as
# -a is a path, not "list every filesystem". Bytes are rounded down to whole MiB: with
# --block-size=1M, df rounds up, so 1 byte short of the minimum would pass.
# The figure is bounded to 18 digits (under one exbibyte, 2^60 bytes) and
# the minimum to 15, both far below the largest integer Bash compares
# (2^63 - 1, 19 digits). The comparison passes only when it succeeds, so a
# comparison that errors is a failed check, not "enough space".
check_disk_space() {
    local target_path="${1}"
    local minimum_megabytes="${2}"
    local available_bytes
    local available_megabytes

    if ! is_valid_megabyte_figure "${minimum_megabytes}"; then
        add_failure "disk_space: minimum \"${minimum_megabytes}\" is not a whole number of MiB (1 to 15 digits)"
        return
    fi

    if ! find_helper_program df; then
        add_failure "disk_space: free space could not be read for ${target_path} (df is not an executable regular file on PATH)"
        return
    fi
    if ! read_command_output "${preflight_helper_path}" --output=avail --block-size=1 -- "${target_path}"; then
        add_failure "disk_space: free space could not be read for ${target_path} (path missing or df unsupported)"
        return
    fi

    if [ "${preflight_command_output_newline}" -ne 1 ] \
        || ! [[ "${preflight_command_output}" =~ ${preflight_disk_reading_pattern} ]]; then
        add_failure "disk_space: free space could not be read for ${target_path} (df did not print one reading in bytes)"
        return
    fi
    available_bytes="${BASH_REMATCH[1]}"
    available_megabytes=$(( 10#${available_bytes} / 1048576 ))

    if ! [ "${available_megabytes}" -ge "${minimum_megabytes}" ]; then
        add_failure "disk_space: ${target_path} has ${available_megabytes} MiB free, need ${minimum_megabytes} MiB"
    fi
}

# is_chronyc_tracking_synchronized <chronyc tracking output>
#
# chronyc tracking prints one "Leap status" line and one "Reference ID"
# line. Output holding byte 0x01 (a NUL byte in the original) fails. Every
# line whose text, with spaces, tabs, carriage returns, vertical tabs, and
# form feeds removed and letters lowered, starts with "leapstatus" or
# "referenceid" is counted, and each must have the documented form, so a
# malformed or differently indented copy of a field fails rather than
# being skipped. The leap status confirms synchronization when it is
# exactly Normal, Insert second, or Delete second (a scheduled leap second
# is announced while the clock stays synchronized); Not synchronised, any
# other value, a missing line, or more than one line does not. The reference must be an
# external source: 00000000 means no source, and 7F7F0101 is chronyd's
# local reference mode, which serves time without being synchronized to
# anything. chronyc output is read as it is documented, not run against a
# daemon here.
is_chronyc_tracking_synchronized() {
    local preflight_tracking_line
    local preflight_leap_count=0
    local preflight_leap_value=""
    local preflight_reference_count=0
    local preflight_reference_value=""
    local preflight_tracking_label

    [[ "${1}" == *$'\001'* ]] && return 1
    while IFS= read -r preflight_tracking_line; do
        preflight_tracking_label="${preflight_tracking_line//[$' \t\r\v\f']/}"
        preflight_tracking_label="${preflight_tracking_label,,}"
        if [[ "${preflight_tracking_label}" == leapstatus* ]]; then
            preflight_leap_count=$((preflight_leap_count + 1))
            [[ "${preflight_tracking_line}" =~ ^Leap\ status[\ ]*:[\ ]*(.*[^\ ])[\ ]*$ ]] || return 1
            preflight_leap_value="${BASH_REMATCH[1]}"
        elif [[ "${preflight_tracking_label}" == referenceid* ]]; then
            preflight_reference_count=$((preflight_reference_count + 1))
            [[ "${preflight_tracking_line}" =~ ^Reference\ ID[\ ]*:[\ ]*([0123456789ABCDEF]{8})([\ ].*)?$ ]] || return 1
            preflight_reference_value="${BASH_REMATCH[1]}"
        fi
    done <<< "${1}"

    [ "${preflight_leap_count}" -eq 1 ] && [ "${preflight_reference_count}" -eq 1 ] || return 1
    case "${preflight_reference_value}" in
        00000000|7F7F0101) return 1 ;;
    esac
    case "${preflight_leap_value}" in
        "Normal"|"Insert second"|"Delete second") return 0 ;;
    esac
    return 1
}

# Each verifier is a program found on PATH (type -P) and run by its full
# path, so a shell function of the same name is never what answers. It runs
# only if that path is an executable regular file: an executable FIFO of
# the same name would block the run, so it counts as tried and unable to
# confirm. The tool's own exit status must be 0, its output must end in a
# newline, and it must confirm synchronization. If the first verifier cannot confirm it (no
# systemd bus in a container, for example), the second is still tried.
check_clock_synchronized() {
    local timedatectl_path
    local chronyc_path
    local verifiers_tried=""

    timedatectl_path="$(type -P timedatectl 2>/dev/null)" || timedatectl_path=""
    if [ -n "${timedatectl_path}" ]; then
        verifiers_tried="timedatectl"
        if [ -f "${timedatectl_path}" ] && [ -x "${timedatectl_path}" ] \
            && read_command_output "${timedatectl_path}" show --property=NTPSynchronized --value \
            && [ "${preflight_command_output_newline}" -eq 1 ] \
            && [ "${preflight_command_output}" = "yes" ]; then
            return
        fi
    fi

    chronyc_path="$(type -P chronyc 2>/dev/null)" || chronyc_path=""
    if [ -n "${chronyc_path}" ]; then
        verifiers_tried="${verifiers_tried:+${verifiers_tried} and }chronyc"
        if [ -f "${chronyc_path}" ] && [ -x "${chronyc_path}" ] \
            && read_command_output "${chronyc_path}" tracking \
            && [ "${preflight_command_output_newline}" -eq 1 ] \
            && is_chronyc_tracking_synchronized "${preflight_command_output}"; then
            return
        fi
    fi

    if [ -z "${verifiers_tried}" ]; then
        add_failure "clock_sync: no verification tool available (timedatectl, chronyc); unverifiable counts as failed"
        return
    fi
    add_failure "clock_sync: ${verifiers_tried} could not confirm NTP synchronization (not synchronized, local reference only, or the tool failed)"
}

# ---------------------------------------------------------------------
# Manifest handling
# ---------------------------------------------------------------------

# The manifest path is held here rather than passed into the loop body.
# ShellCheck pairs a `done < "${file}"` read against the same variable used
# beside a redirect inside the loop and reports SC2094; holding it once
# removes the pairing without weakening anything.
preflight_manifest_path=""

# manifest_error <line_number> <message>
# A malformed manifest is a loud error, never a skipped line. A directive
# that silently does nothing is a check you believe exists and does not.
manifest_error() {
    printf 'preflight_check: %s at %s line %d\n' \
        "${2}" "${preflight_manifest_path}" "${1}" >&2
    return 2
}

# validate_manifest_line <line_number> <token_count> <directive> <first> <second>
# Returns 0 for a well-formed line, 2 after printing why it is not.
validate_manifest_line() {
    local line_number="${1}"
    local token_count="${2}"
    local directive_name="${3}"
    local first_argument="${4}"
    local second_argument="${5}"

    case "${directive_name}" in
        command|readable|writable|directory|variable)
            if [ "${token_count}" -ne 2 ]; then
                manifest_error "${line_number}" \
                    "directive \"${directive_name}\" takes exactly one argument, found $((token_count - 1))"
                return 2
            fi
            if [ "${directive_name}" = "variable" ] && ! is_valid_variable_name "${first_argument}"; then
                manifest_error "${line_number}" \
                    "variable name \"${first_argument}\" is not a valid shell variable name"
                return 2
            fi
            if [ "${directive_name}" = "variable" ] && [[ "${first_argument}" == preflight_* ]]; then
                manifest_error "${line_number}" \
                    "variable names beginning with preflight_ are reserved by the checker: \"${first_argument}\""
                return 2
            fi
            if [ "${directive_name}" = "command" ] && [[ "${first_argument}" == */* ]]; then
                manifest_error "${line_number}" \
                    "directive \"command\" takes a program name, not a path: \"${first_argument}\""
                return 2
            fi
            ;;
        disk_space)
            if [ "${token_count}" -ne 3 ]; then
                manifest_error "${line_number}" \
                    "directive \"disk_space\" takes a path and a minimum in MiB, found $((token_count - 1)) arguments"
                return 2
            fi
            if ! is_valid_megabyte_figure "${second_argument}"; then
                manifest_error "${line_number}" \
                    "disk_space minimum \"${second_argument}\" is not a whole number of MiB (1 to 15 digits)"
                return 2
            fi
            ;;
        clock_sync)
            if [ "${token_count}" -ne 1 ]; then
                manifest_error "${line_number}" \
                    "directive \"clock_sync\" takes no arguments"
                return 2
            fi
            ;;
        *)
            manifest_error "${line_number}" \
                "unknown directive \"${directive_name}\""
            return 2
            ;;
    esac
    return 0
}

# run_manifest <manifest_file>
# Returns 0 all passed, 1 failures recorded, 2 manifest problem.
#
# Two passes. The first reads and validates every line and reports every
# malformed one; if any is malformed, no check runs, so a broken contract
# is never partly executed and no check result is discarded. The second
# runs the checks and records every failure.
run_manifest() {
    local preflight_manifest_file="${1:-}"
    local preflight_line_number=0
    local preflight_manifest_line=""
    local -a preflight_manifest_tokens=()
    local preflight_token_count
    local preflight_malformed_line_count=0
    local -a preflight_parsed_directives=()
    local -a preflight_parsed_first_arguments=()
    local -a preflight_parsed_second_arguments=()
    local preflight_check_index

    preflight_failure_messages=()
    preflight_checks_run=0
    preflight_manifest_path="${preflight_manifest_file}"

    if [ -z "${preflight_manifest_file}" ]; then
        printf 'usage: bash preflight_check.sh <manifest_file>\n' >&2
        return 2
    fi
    if [ ! -e "${preflight_manifest_file}" ]; then
        printf 'preflight_check: manifest not found: %s\n' "${preflight_manifest_file}" >&2
        return 2
    fi
    if [ ! -r "${preflight_manifest_file}" ]; then
        printf 'preflight_check: manifest could not be read (permission denied): %s\n' "${preflight_manifest_file}" >&2
        return 2
    fi
    # A directory passes the -r test above, then every read fails. Refused
    # here so it is reported as a manifest problem (2), not a crash.
    if [ -d "${preflight_manifest_file}" ]; then
        printf 'preflight_check: manifest is a directory, not a file: %s\n' "${preflight_manifest_file}" >&2
        return 2
    fi
    # A FIFO blocks until a writer appears and /dev/zero never ends, so a
    # preflight given either would hang instead of answering. Only a
    # regular file (or a symlink to one) is read.
    if [ ! -f "${preflight_manifest_file}" ]; then
        printf 'preflight_check: manifest is not a regular file: %s\n' "${preflight_manifest_file}" >&2
        return 2
    fi
    # The manifest is read once, in full, and only that captured text is
    # validated and run, so the checks never come from a second read of a
    # file that may have changed. Bash's read reports an I/O error the same
    # way as end of file; cat's exit status turns a read that fails partway
    # into a manifest problem instead of a shorter manifest. The file is
    # opened by redirection, not named to cat, because cat reads standard
    # input for a file named -. cat and tr must be executable regular files,
    # so a FIFO of either name cannot block the read. A NUL byte reaches the
    # parser as byte 0x01, and a line holding 0x01 is a manifest error,
    # because a path holding it could match a real file. The test above and this read are separate
    # steps: the path must be stable while the checker runs.
    if ! find_helper_program tr || ! find_helper_program cat; then
        printf 'preflight_check: manifest could not be read: cat and tr must be executable regular files on PATH\n' >&2
        return 2
    fi
    if ! read_command_output "${preflight_helper_path}" 2>/dev/null < "${preflight_manifest_file}"; then
        printf 'preflight_check: manifest could not be read in full: %s\n' "${preflight_manifest_file}" >&2
        return 2
    fi

    while IFS= read -r preflight_manifest_line || [ -n "${preflight_manifest_line}" ]; do
        preflight_line_number=$((preflight_line_number + 1))
        if [[ "${preflight_manifest_line}" == *$'\001'* ]]; then
            manifest_error "${preflight_line_number}" "a NUL byte or byte 0x01" || true
            preflight_malformed_line_count=$((preflight_malformed_line_count + 1))
            continue
        fi
        # A file saved with CRLF endings carries a carriage return at the
        # end of each line; it is removed so "bash\r" is read as "bash".
        preflight_manifest_line="${preflight_manifest_line%$'\r'}"
        preflight_manifest_line="${preflight_manifest_line%%#*}"
        # Split on spaces and tabs only, whatever IFS the caller exported.
        # Every token is kept, so a stray extra token can be counted and
        # refused instead of riding along unchecked.
        IFS=$' \t' read -r -a preflight_manifest_tokens <<< "${preflight_manifest_line}" || true
        preflight_token_count="${#preflight_manifest_tokens[@]}"
        [ "${preflight_token_count}" -eq 0 ] && continue
        if ! validate_manifest_line "${preflight_line_number}" "${preflight_token_count}" \
            "${preflight_manifest_tokens[0]}" "${preflight_manifest_tokens[1]:-}" "${preflight_manifest_tokens[2]:-}"; then
            preflight_malformed_line_count=$((preflight_malformed_line_count + 1))
            continue
        fi
        preflight_parsed_directives+=("${preflight_manifest_tokens[0]}")
        preflight_parsed_first_arguments+=("${preflight_manifest_tokens[1]:-}")
        preflight_parsed_second_arguments+=("${preflight_manifest_tokens[2]:-}")
    done <<< "${preflight_command_output}"

    if [ "${preflight_malformed_line_count}" -gt 0 ]; then
        printf 'preflight_check: %d malformed line(s) in %s; no checks were run\n' \
            "${preflight_malformed_line_count}" "${preflight_manifest_file}" >&2
        return 2
    fi
    # A manifest with no checks proves nothing. A file truncated to zero
    # bytes by a failed deploy must stop the job, not wave it through.
    if [ "${#preflight_parsed_directives[@]}" -eq 0 ]; then
        printf 'preflight_check: manifest contains no checks: %s\n' "${preflight_manifest_file}" >&2
        return 2
    fi

    for preflight_check_index in "${!preflight_parsed_directives[@]}"; do
        preflight_checks_run=$((preflight_checks_run + 1))
        case "${preflight_parsed_directives[${preflight_check_index}]}" in
            command)    check_command_exists     "${preflight_parsed_first_arguments[${preflight_check_index}]}" ;;
            readable)   check_path_readable      "${preflight_parsed_first_arguments[${preflight_check_index}]}" ;;
            writable)   check_path_writable      "${preflight_parsed_first_arguments[${preflight_check_index}]}" ;;
            directory)  check_directory_exists   "${preflight_parsed_first_arguments[${preflight_check_index}]}" ;;
            variable)   check_variable_set       "${preflight_parsed_first_arguments[${preflight_check_index}]}" ;;
            disk_space) check_disk_space         "${preflight_parsed_first_arguments[${preflight_check_index}]}" "${preflight_parsed_second_arguments[${preflight_check_index}]}" ;;
            clock_sync) check_clock_synchronized ;;
        esac
    done

    [ "${#preflight_failure_messages[@]}" -gt 0 ] && return 1
    return 0
}

report_and_exit() {
    local manifest_file="${1}"
    local manifest_status="${2}"

    case "${manifest_status}" in
        0)
            printf 'PREFLIGHT OK: %d checks passed (%s)\n' \
                "${preflight_checks_run}" "${manifest_file}"
            exit 0
            ;;
        1)
            printf 'PREFLIGHT FAILED: %d of %d checks (%s)\n' \
                "${#preflight_failure_messages[@]}" "${preflight_checks_run}" "${manifest_file}"
            printf '  - %s\n' "${preflight_failure_messages[@]}"
            exit 1
            ;;
        2)
            exit 2
            ;;
        *)
            # Only 0, 1, and 2 are defined. Anything else is not a pass.
            printf 'preflight_check: unexpected internal status %s for %s\n' \
                "${manifest_status}" "${manifest_file}" >&2
            exit 2
            ;;
    esac
}

# The manifest runs only when the file is executed (preflight_run_mode is
# set at the top of the file, before any function exists). set -u applies
# to the executed run only, so sourcing never changes the caller's shell
# options. The report always runs: run_manifest's status is taken inside
# an if, so an inherited errexit cannot end the run before it is reported.
if [[ "${preflight_run_mode}" == "executed" ]]; then
    set -u
    if [ "${#}" -ne 1 ]; then
        printf 'usage: bash preflight_check.sh <manifest_file> (exactly one argument)\n' >&2
        exit 2
    fi
    preflight_manifest_argument="${1}"
    if run_manifest "${preflight_manifest_argument}"; then
        report_and_exit "${preflight_manifest_argument}" 0
    else
        report_and_exit "${preflight_manifest_argument}" "${?}"
    fi
fi
