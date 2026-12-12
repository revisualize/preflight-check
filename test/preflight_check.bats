#!/usr/bin/env bats
#
# ---------------------------------------------------------------------
# Path:         test/preflight_check.bats
# Filename:     preflight_check.bats
# Project:      preflight_check
# Description:  Behavioural tests for the manifest runner and each
#               individual check, including the silent-pass regressions.
# Status:       lab-tested
# Revision:     6
# Updated:      2026-12-12
# Requires:     bats, bash 4.2 or newer
# Included by:  .github/workflows/ci.yml
# Provides:     test coverage for preflight_check.sh
# ---------------------------------------------------------------------
#
# Run with:  bash test/run_all_tests.sh   (or: bats test/)
#

setup() {
  # Several tests narrow PATH to a folder of stubs. teardown restores it
  # first, so its own cleanup can always find rm.
  ORIGINAL_PATH="${PATH}"
  export PREFLIGHT_LIB_ONLY=1
  WORK="$(mktemp -d)"
  export WORK
  SCRIPT="${BATS_TEST_DIRNAME}/../preflight_check.sh"
  export SCRIPT
  source "${SCRIPT}"
}

teardown() {
  PATH="${ORIGINAL_PATH}"
  rm -rf "${WORK}"
}

write_manifest() {
  printf '%s\n' "$@" > "${WORK}/manifest"
  printf '%s' "${WORK}/manifest"
}

# ---------------------------------------------------------------------
# Individual checks
# ---------------------------------------------------------------------

@test "command directive passes for a command on PATH" {
  preflight_failure_messages=()
  check_command_exists bash
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "command directive fails for a command not on PATH" {
  preflight_failure_messages=()
  check_command_exists definitely_not_a_real_command
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "readable directive fails for a missing path" {
  preflight_failure_messages=()
  check_path_readable "${WORK}/absent"
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "writable directive passes for a writable directory" {
  preflight_failure_messages=()
  check_path_writable "${WORK}"
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "variable directive fails when the variable is empty" {
  preflight_failure_messages=()
  export PREFLIGHT_TEST_EMPTY=""
  check_variable_set PREFLIGHT_TEST_EMPTY
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "variable directive passes when the variable is set" {
  preflight_failure_messages=()
  export PREFLIGHT_TEST_SET="value"
  check_variable_set PREFLIGHT_TEST_SET
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

# ---------------------------------------------------------------------
# Regression: an unverifiable check must be a failed check
# ---------------------------------------------------------------------

@test "REGRESSION disk_space on a nonexistent path fails instead of passing" {
  preflight_failure_messages=()
  check_disk_space "/no/such/path/at/all" 500
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"free space could not be read"* ]]
}

@test "disk_space passes when free space exceeds the minimum" {
  preflight_failure_messages=()
  check_disk_space "${WORK}" 0
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "disk_space fails when free space is below an impossible minimum" {
  preflight_failure_messages=()
  check_disk_space "${WORK}" 999999999
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"need 999999999MB"* ]]
}

# ---------------------------------------------------------------------
# Regression: a malformed manifest is a loud error, not a skipped line
# ---------------------------------------------------------------------

@test "REGRESSION disk_space without a minimum is a manifest error, not a pass" {
  local manifest; manifest="$(write_manifest 'disk_space /tmp')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "disk_space with a non-numeric minimum is a manifest error" {
  local manifest; manifest="$(write_manifest 'disk_space /tmp lots')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "a directive missing its required argument is a manifest error" {
  local manifest; manifest="$(write_manifest 'command')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "clock_sync with a stray argument is a manifest error" {
  local manifest; manifest="$(write_manifest 'clock_sync yes')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "an unknown directive is a manifest error" {
  local manifest; manifest="$(write_manifest 'teleport /tmp')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "a missing manifest file is a manifest error" {
  run run_manifest "${WORK}/no_such_manifest"
  [ "${status}" -eq 2 ]
}

# ---------------------------------------------------------------------
# Manifest runner behaviour
# ---------------------------------------------------------------------

@test "a fully satisfied manifest returns success" {
  local manifest; manifest="$(write_manifest 'command bash' "directory ${WORK}")"
  run run_manifest "${manifest}"
  [ "${status}" -eq 0 ]
}

@test "comments and blank lines are ignored and not counted as checks" {
  local manifest; manifest="$(write_manifest '# a comment' '' 'command bash')"
  run_manifest "${manifest}"
  [ "${preflight_checks_run}" -eq 1 ]
}

@test "every failure is reported, not just the first" {
  local manifest
  manifest="$(write_manifest 'command definitely_not_real_one' \
                             'command definitely_not_real_two' \
                             "readable ${WORK}/absent")"
  run_manifest "${manifest}" || true
  [ "${#preflight_failure_messages[@]}" -eq 3 ]
}

@test "a manifest with failures returns 1" {
  local manifest; manifest="$(write_manifest 'command definitely_not_real')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 1 ]
}

@test "sourcing with PREFLIGHT_LIB_ONLY does not execute a manifest" {
  run bash -c "PREFLIGHT_LIB_ONLY=1 source '${SCRIPT}' && echo sourced_clean"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"sourced_clean"* ]]
}

# ---------------------------------------------------------------------
# Regression: every directive takes an exact number of tokens. A stray
# extra token used to ride along unchecked and the line still passed.
# ---------------------------------------------------------------------

@test "REGRESSION command with an extra token is a manifest error" {
  local manifest; manifest="$(write_manifest 'command bash unexpected')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"takes exactly one argument, found 2"* ]]
}

@test "REGRESSION readable with an extra token is a manifest error" {
  local manifest; manifest="$(write_manifest "readable ${WORK} ${WORK}/absent")"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "REGRESSION writable with an extra token is a manifest error" {
  local manifest; manifest="$(write_manifest "writable ${WORK} extra")"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "REGRESSION directory with an extra token is a manifest error" {
  local manifest; manifest="$(write_manifest "directory ${WORK} extra")"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "REGRESSION variable with an extra token is a manifest error" {
  local manifest; manifest="$(write_manifest 'variable HOME extra')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "REGRESSION disk_space with an extra token names the argument count" {
  local manifest; manifest="$(write_manifest "disk_space ${WORK} 1 extra")"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"found 3 arguments"* ]]
}

@test "tab-separated tokens are still accepted" {
  local manifest; manifest="$(write_manifest $'command\tbash' $'disk_space\t'"${WORK}"$'\t0')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 0 ]
}

@test "an IFS set by the caller does not change how manifest lines split" {
  local manifest; manifest="$(write_manifest 'command bash')"
  IFS=':' run run_manifest "${manifest}"
  [ "${status}" -eq 0 ]
}

# ---------------------------------------------------------------------
# Regression: a disk_space minimum too large to compare passed silently
# ---------------------------------------------------------------------

@test "REGRESSION a disk_space minimum that overflows Bash integers is a manifest error" {
  local manifest; manifest="$(write_manifest "disk_space ${WORK} 99999999999999999999")"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "REGRESSION check_disk_space refuses an overflowing minimum when called directly" {
  preflight_failure_messages=()
  check_disk_space "${WORK}" 99999999999999999999
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"not a whole number of megabytes"* ]]
}

@test "a 15-digit disk_space minimum is accepted and fails as too large" {
  local manifest; manifest="$(write_manifest "disk_space ${WORK} 999999999999999")"
  run run_manifest "${manifest}"
  [ "${status}" -eq 1 ]
}

# ---------------------------------------------------------------------
# Regression: a variable token reached indirect expansion unchecked
# ---------------------------------------------------------------------

@test "REGRESSION an invalid variable name is a manifest error, not a crash" {
  local manifest; manifest="$(write_manifest 'variable foo-bar')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a valid shell variable name"* ]]
}

@test "REGRESSION a variable token with a subscript runs nothing" {
  local manifest
  manifest="$(write_manifest 'variable x[$(touch${IFS}'"${WORK}"'/marker_from_manifest)]')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
  [ ! -e "${WORK}/marker_from_manifest" ]
}

@test "REGRESSION check_variable_set refuses a subscript when called directly" {
  preflight_failure_messages=()
  check_variable_set 'x[$(touch '"${WORK}"'/marker_from_call)]'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [ ! -e "${WORK}/marker_from_call" ]
}

@test "a valid variable name with underscores and digits is checked normally" {
  export PREFLIGHT_TEST_NAME_2="value"
  local manifest; manifest="$(write_manifest 'variable PREFLIGHT_TEST_NAME_2')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 0 ]
}

# ---------------------------------------------------------------------
# Regression: a directory given as the manifest crashed with exit 1
# ---------------------------------------------------------------------

@test "REGRESSION a directory given as the manifest is a manifest error" {
  mkdir "${WORK}/manifest_directory"
  run run_manifest "${WORK}/manifest_directory"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"is a directory"* ]]
}

# ---------------------------------------------------------------------
# Regression: command accepted things that are not programs on PATH
# ---------------------------------------------------------------------

@test "REGRESSION command fails for one of this file's own functions" {
  preflight_failure_messages=()
  check_command_exists check_disk_space
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION command fails for a shell keyword" {
  preflight_failure_messages=()
  check_command_exists if
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

# ---------------------------------------------------------------------
# The script as a user runs it
# ---------------------------------------------------------------------

@test "bash preflight_check.sh exits 2 and prints usage with no argument" {
  run env -u PREFLIGHT_LIB_ONLY bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"usage: bash preflight_check.sh"* ]]
}

@test "bash preflight_check.sh prints PREFLIGHT OK and exits 0 for a satisfied manifest" {
  local manifest; manifest="$(write_manifest 'command bash' "directory ${WORK}")"
  run env -u PREFLIGHT_LIB_ONLY bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "PREFLIGHT OK: 2 checks passed"* ]]
}

# ---------------------------------------------------------------------
# Regression: a manifest with no checks reported PREFLIGHT OK
# ---------------------------------------------------------------------

@test "REGRESSION an empty manifest is a manifest error" {
  : > "${WORK}/manifest"
  run run_manifest "${WORK}/manifest"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"manifest contains no checks"* ]]
}

@test "REGRESSION a comment-only manifest is a manifest error" {
  local manifest; manifest="$(write_manifest '# no checks configured' '' $'\t')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "REGRESSION bash preflight_check.sh on an empty manifest exits 2, not PREFLIGHT OK" {
  : > "${WORK}/manifest"
  run env -u PREFLIGHT_LIB_ONLY bash "${SCRIPT}" "${WORK}/manifest"
  [ "${status}" -eq 2 ]
  [[ "${output}" != *"PREFLIGHT OK"* ]]
}

# ---------------------------------------------------------------------
# Regression: a manifest that is not a regular file hung the run
# ---------------------------------------------------------------------

@test "REGRESSION a FIFO manifest is refused instead of blocking" {
  mkfifo "${WORK}/manifest_fifo"
  run timeout 5 env -u PREFLIGHT_LIB_ONLY bash "${SCRIPT}" "${WORK}/manifest_fifo"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a regular file"* ]]
}

@test "REGRESSION a symlink to /dev/zero is refused instead of read forever" {
  ln -s /dev/zero "${WORK}/manifest_zero"
  run timeout 5 env -u PREFLIGHT_LIB_ONLY bash "${SCRIPT}" "${WORK}/manifest_zero"
  [ "${status}" -eq 2 ]
}

@test "a symlink to a regular manifest file is still read" {
  local manifest; manifest="$(write_manifest 'command bash')"
  ln -s "${manifest}" "${WORK}/manifest_link"
  run run_manifest "${WORK}/manifest_link"
  [ "${status}" -eq 0 ]
}

# ---------------------------------------------------------------------
# Regression: clock_sync trusted the first tool it found
# ---------------------------------------------------------------------

@test "REGRESSION clock_sync tries chronyc when timedatectl cannot verify" {
  mkdir "${WORK}/bin"
  printf '#!/bin/sh\nexit 1\n' > "${WORK}/bin/timedatectl"
  printf '#!/bin/sh\necho "Leap status     : Normal"\n' > "${WORK}/bin/chronyc"
  chmod +x "${WORK}/bin/timedatectl" "${WORK}/bin/chronyc"
  ln -s "$(type -P grep)" "${WORK}/bin/grep"
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "REGRESSION clock_sync fails when timedatectl prints yes but exits non-zero" {
  mkdir "${WORK}/bin"
  printf '#!/bin/sh\necho yes\nexit 1\n' > "${WORK}/bin/timedatectl"
  chmod +x "${WORK}/bin/timedatectl"
  ln -s "$(type -P grep)" "${WORK}/bin/grep"
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION clock_sync is not satisfied by a shell function named timedatectl" {
  mkdir "${WORK}/bin"
  timedatectl() { echo yes; }
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"no verification tool available"* ]]
}

@test "clock_sync passes when timedatectl exits 0 and reports yes" {
  mkdir "${WORK}/bin"
  printf '#!/bin/sh\necho yes\n' > "${WORK}/bin/timedatectl"
  chmod +x "${WORK}/bin/timedatectl"
  ln -s "$(type -P grep)" "${WORK}/bin/grep"
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "clock_sync fails when timedatectl reports no and chronyc is absent" {
  mkdir "${WORK}/bin"
  printf '#!/bin/sh\necho no\n' > "${WORK}/bin/timedatectl"
  chmod +x "${WORK}/bin/timedatectl"
  ln -s "$(type -P grep)" "${WORK}/bin/grep"
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "clock_sync fails when neither verifier is on PATH" {
  mkdir "${WORK}/bin"
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"no verification tool available"* ]]
}

# ---------------------------------------------------------------------
# Regression: sourcing the file turned on nounset in the caller
# ---------------------------------------------------------------------

@test "REGRESSION sourcing with PREFLIGHT_LIB_ONLY leaves the caller's options unchanged" {
  run bash -c 'set +u; PREFLIGHT_LIB_ONLY=1 source "${1}"; case "${-}" in *u*) echo nounset_on;; *) echo nounset_off;; esac' _ "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "nounset_off" ]
}

# ---------------------------------------------------------------------
# Regression: a path beginning with - reached df as an option
# ---------------------------------------------------------------------

@test "REGRESSION disk_space treats a path beginning with - as a path" {
  preflight_failure_messages=()
  check_disk_space -a 0
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"free space could not be read for -a"* ]]
}

# ---------------------------------------------------------------------
# Regression: command accepted a path, which type -P does not search for
# ---------------------------------------------------------------------

@test "REGRESSION command with a path is a manifest error" {
  local manifest; manifest="$(write_manifest 'command /bin/sh')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"takes a program name, not a path"* ]]
}

@test "REGRESSION check_command_exists refuses a path when called directly" {
  preflight_failure_messages=()
  check_command_exists /bin/sh
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

# ---------------------------------------------------------------------
# Regression: variable accepted shell variables the job would never see
# ---------------------------------------------------------------------

@test "REGRESSION variable fails for a set but unexported variable" {
  PREFLIGHT_TEST_UNEXPORTED="value"
  preflight_failure_messages=()
  check_variable_set PREFLIGHT_TEST_UNEXPORTED
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"not exported"* ]]
}

@test "REGRESSION variable naming the checker's own counter is refused in a standalone run" {
  local manifest; manifest="$(write_manifest 'variable preflight_checks_run')"
  run env -u PREFLIGHT_LIB_ONLY bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"reserved by the checker"* ]]
}

# ---------------------------------------------------------------------
# Regression: CRLF line endings changed the last token
# ---------------------------------------------------------------------

@test "REGRESSION a CRLF manifest is read like an LF manifest" {
  printf 'command bash\r\ndirectory %s\r\n' "${WORK}" > "${WORK}/manifest"
  run run_manifest "${WORK}/manifest"
  [ "${status}" -eq 0 ]
}

# ---------------------------------------------------------------------
# Regression: a malformed line discarded check results already recorded
# ---------------------------------------------------------------------

@test "REGRESSION every malformed line is reported and no check runs" {
  local manifest
  manifest="$(write_manifest "variable PREFLIGHT_TOUCHED" 'teleport /tmp' 'command bash extra')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown directive \"teleport\""*"line 2"* ]]
  [[ "${output}" == *"line 3"* ]]
  [[ "${output}" == *"2 malformed line(s)"*"no checks were run"* ]]
}

@test "REGRESSION a failing check before a malformed line is not run" {
  local manifest
  manifest="$(write_manifest 'command definitely_not_real' 'teleport /tmp')"
  run_manifest "${manifest}" 2>/dev/null || true
  [ "${preflight_checks_run}" -eq 0 ]
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

# ---------------------------------------------------------------------
# Regression: report_and_exit treated any unknown status as a pass
# ---------------------------------------------------------------------

@test "REGRESSION report_and_exit refuses an undefined status" {
  run report_and_exit "${WORK}/manifest" 7
  [ "${status}" -eq 2 ]
  [[ "${output}" != *"PREFLIGHT OK"* ]]
}

# ---------------------------------------------------------------------
# Contract rows the suite did not cover
# ---------------------------------------------------------------------

@test "readable passes for a readable file" {
  : > "${WORK}/present"
  local manifest; manifest="$(write_manifest "readable ${WORK}/present")"
  run run_manifest "${manifest}"
  [ "${status}" -eq 0 ]
}

@test "writable fails for a missing path" {
  local manifest; manifest="$(write_manifest "writable ${WORK}/absent")"
  run run_manifest "${manifest}"
  [ "${status}" -eq 1 ]
}

@test "directory fails for a regular file" {
  : > "${WORK}/plain_file"
  local manifest; manifest="$(write_manifest "directory ${WORK}/plain_file")"
  run run_manifest "${manifest}"
  [ "${status}" -eq 1 ]
}

@test "a final line without a trailing newline is still checked" {
  printf 'command definitely_not_real' > "${WORK}/manifest"
  run run_manifest "${WORK}/manifest"
  [ "${status}" -eq 1 ]
}

@test "a disk_space minimum with a leading zero is compared as decimal" {
  preflight_failure_messages=()
  check_disk_space "${WORK}" 08
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "bash preflight_check.sh lists every failed check" {
  local manifest
  manifest="$(write_manifest 'command definitely_not_real_one' "readable ${WORK}/absent")"
  run env -u PREFLIGHT_LIB_ONLY bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "PREFLIGHT FAILED: 2 of 2 checks"* ]]
  [[ "${output}" == *"definitely_not_real_one"* ]]
  [[ "${output}" == *"${WORK}/absent"* ]]
}

# ---------------------------------------------------------------------
# Regression: option names, inherited environment, variable shadowing,
# directory search permission, df rounding, unreadable manifests, extra
# arguments
# ---------------------------------------------------------------------

@test "REGRESSION command check refuses a name that type reads as an option" {
  preflight_failure_messages=()
  check_command_exists -a
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION an inherited PREFLIGHT_LIB_ONLY=1 cannot silence an executed run" {
  local manifest; manifest="$(write_manifest 'command definitely_not_real')"
  run env PREFLIGHT_LIB_ONLY=1 bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "PREFLIGHT FAILED"* ]]
}

@test "REGRESSION an extra command-line argument is a usage error" {
  local manifest; manifest="$(write_manifest 'command bash')"
  run env -u PREFLIGHT_LIB_ONLY bash "${SCRIPT}" "${manifest}" extra_argument
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"usage: bash preflight_check.sh"* ]]
}

@test "REGRESSION a variable name with the reserved preflight_ prefix is a manifest error" {
  local manifest; manifest="$(write_manifest 'variable preflight_anything')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"reserved by the checker"* ]]
}

@test "REGRESSION check_variable_set refuses a reserved name when called directly" {
  preflight_failure_messages=()
  export preflight_example_value=present
  check_variable_set preflight_example_value
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION an exported empty variable named like a checker global fails" {
  local manifest; manifest="$(write_manifest 'variable manifest_file_argument')"
  run env -u PREFLIGHT_LIB_ONLY manifest_file_argument= bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
}

@test "REGRESSION an exported empty variable named like a runner local fails" {
  local manifest; manifest="$(write_manifest 'variable manifest_file')"
  export manifest_file=""
  run run_manifest "${manifest}"
  [ "${status}" -eq 1 ]
}

@test "REGRESSION disk_space rounds free space down, not up" {
  mkdir -p "${WORK}/bin"
  cat > "${WORK}/bin/df" <<'FAKE_DF'
#!/usr/bin/env bash
# 1 byte short of 1 MiB; df itself rounds this up to 1 with --block-size=1M.
case " ${*} " in
  *" --block-size=1M "*) printf 'Avail\n1\n' ;;
  *) printf 'Avail\n1048575\n' ;;
esac
FAKE_DF
  chmod +x "${WORK}/bin/df"
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION a manifest that fails to read is a manifest error" {
  [ -e /proc/self/mem ] || skip "/proc/self/mem not available"
  run run_manifest /proc/self/mem
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"could not be read"* ]]
}

@test "REGRESSION writable fails for a directory without search permission" {
  [ "$(id -u)" -ne 0 ] || skip "root bypasses directory permissions"
  mkdir "${WORK}/no_search"
  chmod 0666 "${WORK}/no_search"
  preflight_failure_messages=()
  check_path_writable "${WORK}/no_search"
  chmod 0755 "${WORK}/no_search"
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "writable passes for a directory with write and search permission" {
  preflight_failure_messages=()
  check_path_writable "${WORK}"
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

# ---------------------------------------------------------------------
# Regression: a file on PATH without execute permission passed command,
# and a free-space reading that was not a number said "unreadable"
# instead of "could not be read"
# ---------------------------------------------------------------------

@test "REGRESSION command fails for a file on PATH without execute permission" {
  mkdir -p "${WORK}/bin"
  printf '#!/bin/sh\nexit 0\n' > "${WORK}/bin/present_but_not_executable"
  chmod 0644 "${WORK}/bin/present_but_not_executable"
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_command_exists present_but_not_executable
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"not an executable file"* ]]
}

@test "REGRESSION bash preflight_check.sh fails a command that is present but not executable" {
  mkdir -p "${WORK}/bin"
  printf '#!/bin/sh\nexit 0\n' > "${WORK}/bin/present_but_not_executable"
  chmod 0644 "${WORK}/bin/present_but_not_executable"
  local manifest; manifest="$(write_manifest 'command present_but_not_executable')"
  run env -u PREFLIGHT_LIB_ONLY PATH="${WORK}/bin:${PATH}" bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "PREFLIGHT FAILED"* ]]
}

@test "command passes when a later PATH entry holds an executable of that name" {
  mkdir -p "${WORK}/first" "${WORK}/second"
  printf '#!/bin/sh\nexit 0\n' > "${WORK}/first/same_name_tool"
  chmod 0644 "${WORK}/first/same_name_tool"
  printf '#!/bin/sh\nexit 0\n' > "${WORK}/second/same_name_tool"
  chmod 0755 "${WORK}/second/same_name_tool"
  preflight_failure_messages=()
  PATH="${WORK}/first:${WORK}/second:${PATH}" check_command_exists same_name_tool
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "command fails for a symlink on PATH whose target is missing" {
  mkdir -p "${WORK}/bin"
  ln -s "${WORK}/no_such_target" "${WORK}/bin/dangling_tool"
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_command_exists dangling_tool
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "command fails for a directory on PATH named like the command" {
  mkdir -p "${WORK}/bin/directory_named_tool"
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_command_exists directory_named_tool
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION disk_space says could not be read when df gives no number" {
  mkdir -p "${WORK}/bin"
  cat > "${WORK}/bin/df" <<'FAKE_DF'
#!/usr/bin/env bash
printf 'Avail\nnot_a_number\n'
FAKE_DF
  chmod +x "${WORK}/bin/df"
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"free space could not be read"* ]]
}
