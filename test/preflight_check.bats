#!/usr/bin/env bats
#
# ---------------------------------------------------------------------
# Path:         test/preflight_check.bats
# Filename:     preflight_check.bats
# Project:      preflight_check
# Description:  Behavioural tests for the manifest runner and each
#               individual check, including the silent-pass regressions.
# Status:       lab-tested
# Revision:     9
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

# write_fake_tool <name> <output, printf escapes allowed> [exit status]
# Puts a stub program in ${WORK}/bin so a test controls what a tool prints.
write_fake_tool() {
  mkdir -p "${WORK}/bin"
  printf '#!/bin/sh\nprintf '"'"'%s'"'"'\nexit %s\n' "${2}" "${3:-0}" > "${WORK}/bin/${1}"
  chmod +x "${WORK}/bin/${1}"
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

@test "disk_space passes on a real filesystem with a minimum of 0" {
  preflight_failure_messages=()
  check_disk_space "${WORK}" 0
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "disk_space fails when free space is below the minimum and reports MiB" {
  write_fake_tool df 'Avail\n5242880\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 999999999
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"has 5 MiB free, need 999999999 MiB"* ]]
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

@test "a missing manifest file is a manifest error that names the file" {
  run run_manifest "${WORK}/no_such_manifest"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"manifest not found: ${WORK}/no_such_manifest"* ]]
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
  [[ "${preflight_failure_messages[0]}" == *"not a whole number of MiB"* ]]
}

@test "a 15-digit disk_space minimum is accepted and fails as too large" {
  write_fake_tool df 'Avail\n1073741824\n'
  local manifest; manifest="$(write_manifest "disk_space ${WORK} 999999999999999")"
  PATH="${WORK}/bin:${PATH}" run run_manifest "${manifest}"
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
  printf '#!/bin/sh\necho "Reference ID    : C0A80001 (time.example.test)"\necho "Leap status     : Normal"\n' > "${WORK}/bin/chronyc"
  chmod +x "${WORK}/bin/timedatectl" "${WORK}/bin/chronyc"
  ln -s "$(type -P tr)" "${WORK}/bin/tr"
  ln -s "$(type -P grep)" "${WORK}/bin/grep"
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "REGRESSION clock_sync fails when timedatectl prints yes but exits non-zero" {
  mkdir "${WORK}/bin"
  printf '#!/bin/sh\necho yes\nexit 1\n' > "${WORK}/bin/timedatectl"
  chmod +x "${WORK}/bin/timedatectl"
  ln -s "$(type -P tr)" "${WORK}/bin/tr"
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
  ln -s "$(type -P tr)" "${WORK}/bin/tr"
  ln -s "$(type -P grep)" "${WORK}/bin/grep"
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "clock_sync fails when timedatectl reports no and chronyc is absent" {
  mkdir "${WORK}/bin"
  printf '#!/bin/sh\necho no\n' > "${WORK}/bin/timedatectl"
  chmod +x "${WORK}/bin/timedatectl"
  ln -s "$(type -P tr)" "${WORK}/bin/tr"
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
  write_fake_tool df 'Avail\n8388608\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 08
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

@test "REGRESSION an exported empty variable named like a former checker global fails" {
  local manifest; manifest="$(write_manifest 'variable manifest_file_argument')"
  run env -u PREFLIGHT_LIB_ONLY manifest_file_argument= bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
}

@test "REGRESSION an exported empty variable named like a former runner local fails" {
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
  [[ "${preflight_failure_messages[0]}" == *"not an executable regular file"* ]]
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

# ---------------------------------------------------------------------
# Regression: df output was trimmed until it looked like a number
# ---------------------------------------------------------------------

@test "REGRESSION disk_space refuses a figure with a space inside it" {
  write_fake_tool df 'Avail\n1 048576\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"could not be read"* ]]
}

@test "REGRESSION disk_space refuses df output with no header" {
  write_fake_tool df '1048576\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"could not be read"* ]]
}

@test "disk_space refuses df output with an extra row" {
  write_fake_tool df 'Avail\n1048576\n2097152\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "disk_space refuses a 19-digit reading as could not be read" {
  write_fake_tool df 'Avail\n9999999999999999999\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"could not be read"* ]]
}

@test "disk_space passes when free space equals the minimum exactly" {
  write_fake_tool df 'Avail\n1048576\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "disk_space compares the largest 18-digit reading without overflow" {
  write_fake_tool df 'Avail\n999999999999999999\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 953674316406
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 953674316407
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

# ---------------------------------------------------------------------
# Regression: chronyc output was matched as a substring
# ---------------------------------------------------------------------

# The stub PATH holds the fake tools, tr, which the checker pipes every
# tool's output through, and grep, which earlier revisions used to read
# chronyc output, so running these tests against an earlier revision tests
# its matching rather than a missing grep.
chronyc_case() {
  write_fake_tool chronyc "${1}" "${2:-0}"
  ln -sf "$(type -P tr)" "${WORK}/bin/tr"
  ln -sf "$(type -P grep)" "${WORK}/bin/grep"
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
}

@test "chronyc with Normal and an external reference passes" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Normal\n'
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "REGRESSION chronyc leap status Not Normal fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Not Normal\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION chronyc leap status Normalized fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Normalized\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION chronyc leap status Insert second passes" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Insert second\n'
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "REGRESSION chronyc leap status Delete second passes" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Delete second\n'
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "chronyc leap status Not synchronised fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Not synchronised\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION chronyc with two contradicting leap status lines fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Normal\nLeap status     : Not synchronised\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "chronyc with no leap status line fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION chronyc in local reference mode fails" {
  chronyc_case 'Reference ID    : 7F7F0101 ()\nLeap status     : Normal\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION chronyc with no reference source fails" {
  chronyc_case 'Reference ID    : 00000000 ()\nLeap status     : Normal\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "chronyc that confirms but exits non-zero fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Normal\n' 1
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "clock_sync names both verifiers when neither can confirm" {
  write_fake_tool timedatectl 'no\n'
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Not synchronised\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"timedatectl and chronyc could not confirm"* ]]
}

# ---------------------------------------------------------------------
# Regression: the manifest was checked by one read and run from another
# ---------------------------------------------------------------------

@test "REGRESSION the checks come from the one read of the manifest" {
  local real_cat; real_cat="$(type -P cat)"
  printf 'command definitely_not_real_tool\n' > "${WORK}/swap_manifest"
  printf 'command bash\n' > "${WORK}/swap_replacement"
  mkdir -p "${WORK}/bin"
  printf '#!/bin/sh\n"%s" "$@"\nstatus=$?\ncp "%s" "%s"\nexit "${status}"\n' "${real_cat}" "${WORK}/swap_replacement" "${WORK}/swap_manifest" > "${WORK}/bin/cat"
  chmod +x "${WORK}/bin/cat"
  run env -u PREFLIGHT_LIB_ONLY PATH="${WORK}/bin:${PATH}" bash "${SCRIPT}" "${WORK}/swap_manifest"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"definitely_not_real_tool"* ]]
}

@test "REGRESSION a manifest replaced by a FIFO after it was read does not hang" {
  local real_cat; real_cat="$(type -P cat)"
  printf 'command bash\n' > "${WORK}/fifo_manifest"
  mkdir -p "${WORK}/bin"
  printf '#!/bin/sh\n"%s" "$@"\nstatus=$?\nrm -f "%s"\nmkfifo "%s"\nexit "${status}"\n' "${real_cat}" "${WORK}/fifo_manifest" "${WORK}/fifo_manifest" > "${WORK}/bin/cat"
  chmod +x "${WORK}/bin/cat"
  run timeout 10 env -u PREFLIGHT_LIB_ONLY PATH="${WORK}/bin:${PATH}" bash "${SCRIPT}" "${WORK}/fifo_manifest"
  [ "${status}" -eq 0 ]
}

@test "REGRESSION an unreadable manifest is named, not reported as a usage error" {
  [ "$(id -u)" -ne 0 ] || skip "root reads a mode 000 file"
  printf 'command bash\n' > "${WORK}/unreadable_manifest"
  chmod 000 "${WORK}/unreadable_manifest"
  run run_manifest "${WORK}/unreadable_manifest"
  chmod 600 "${WORK}/unreadable_manifest"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"could not be read (permission denied): ${WORK}/unreadable_manifest"* ]]
}

@test "an inline comment after a directive is ignored" {
  local manifest; manifest="$(write_manifest 'command bash # the job runs under bash')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 0 ]
}

# ---------------------------------------------------------------------
# Regression: inherited shell state changed the verdict or the report
# ---------------------------------------------------------------------

@test "REGRESSION an inherited errexit still prints the report" {
  local manifest; manifest="$(write_manifest 'command definitely_not_real_tool')"
  run env -u PREFLIGHT_LIB_ONLY SHELLOPTS=errexit bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"PREFLIGHT FAILED"* ]]
}

@test "REGRESSION an inherited nocasematch cannot make an upper-case directive valid" {
  local manifest; manifest="$(write_manifest 'COMMAND bash')"
  run env -u PREFLIGHT_LIB_ONLY BASHOPTS=nocasematch bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 2 ]
}

@test "REGRESSION an inherited xtrace does not print a checked variable's value" {
  local manifest; manifest="$(write_manifest 'variable JOB_TRACE_PROBE')"
  run env -u PREFLIGHT_LIB_ONLY SHELLOPTS=xtrace JOB_TRACE_PROBE=marker_value_for_trace bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"marker_value_for_trace"* ]]
}

@test "REGRESSION an exported function named return cannot make the run look sourced" {
  local manifest; manifest="$(write_manifest 'command definitely_not_real_tool')"
  run env -u PREFLIGHT_LIB_ONLY "BASH_FUNC_return%%=() { :; }" bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"PREFLIGHT FAILED"* ]]
}

@test "REGRESSION an exported function named type cannot answer for command" {
  local manifest; manifest="$(write_manifest 'command definitely_not_real_tool')"
  run env -u PREFLIGHT_LIB_ONLY "BASH_FUNC_type%%=() { printf '/bin/ls\n'; }" bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
}

@test "REGRESSION an exported function named df cannot answer for disk_space" {
  local manifest; manifest="$(write_manifest 'disk_space /no/such/path 1')"
  run env -u PREFLIGHT_LIB_ONLY "BASH_FUNC_df%%=() { printf 'Avail\n999999999999\n'; }" bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
}

@test "REGRESSION exported functions named builtin and unset cannot stop the reset" {
  local manifest; manifest="$(write_manifest 'disk_space /no/such/path 1')"
  run timeout 10 env -u PREFLIGHT_LIB_ONLY "BASH_FUNC_builtin%%=() { :; }" "BASH_FUNC_unset%%=() { :; }" "BASH_FUNC_df%%=() { printf 'Avail\n999999999999\n'; }" bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
}

@test "REGRESSION a BASH_ENV file that defines df cannot answer for disk_space" {
  printf 'df() { printf "Avail\\n999999999999\\n"; }\n' > "${WORK}/bash_env_file"
  local manifest; manifest="$(write_manifest 'disk_space /no/such/path 1')"
  run env -u PREFLIGHT_LIB_ONLY BASH_ENV="${WORK}/bash_env_file" bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
}

@test "sourcing leaves the caller's own functions in place" {
  run bash -c 'caller_function() { :; }; source "$1"; declare -F caller_function' _ "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "caller_function" ]
}

@test "a run read from standard input still runs the manifest" {
  local manifest; manifest="$(write_manifest 'command definitely_not_real_tool')"
  run bash -c 'bash -s "$1" < "$2"' _ "${manifest}" "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"PREFLIGHT FAILED"* ]]
}

# ---------------------------------------------------------------------
# Regression: an exported array passed variable; names are ASCII only
# ---------------------------------------------------------------------

@test "REGRESSION variable fails for an exported array" {
  export JOB_ARRAY_PROBE=(value)
  preflight_failure_messages=()
  check_variable_set JOB_ARRAY_PROBE
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "variable fails for a name that is not set at all" {
  unset JOB_NEVER_SET_PROBE
  preflight_failure_messages=()
  check_variable_set JOB_NEVER_SET_PROBE
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "a variable name with a non-ASCII letter is a manifest error" {
  local manifest; manifest="$(write_manifest $'variable JOB_\xc3\x84')"
  run run_manifest "${manifest}"
  [ "${status}" -eq 2 ]
}

# ---------------------------------------------------------------------
# command and permission rows that had no test
# ---------------------------------------------------------------------

@test "command fails when an earlier PATH entry is an executable FIFO" {
  mkdir -p "${WORK}/first" "${WORK}/second"
  mkfifo "${WORK}/first/fifo_named_tool"
  chmod 0755 "${WORK}/first/fifo_named_tool"
  printf '#!/bin/sh\nexit 0\n' > "${WORK}/second/fifo_named_tool"
  chmod 0755 "${WORK}/second/fifo_named_tool"
  preflight_failure_messages=()
  PATH="${WORK}/first:${WORK}/second:${PATH}" check_command_exists fifo_named_tool
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"not an executable regular file"* ]]
}

@test "command fails for a shell builtin with no program of that name on PATH" {
  mkdir -p "${WORK}/empty"
  preflight_failure_messages=()
  PATH="${WORK}/empty" check_command_exists cd
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "writable passes for a writable regular file" {
  : > "${WORK}/writable_file"
  preflight_failure_messages=()
  check_path_writable "${WORK}/writable_file"
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}

@test "writable fails for a regular file without write permission" {
  [ "$(id -u)" -ne 0 ] || skip "root bypasses file permissions"
  : > "${WORK}/read_only_file"
  chmod 0444 "${WORK}/read_only_file"
  preflight_failure_messages=()
  check_path_writable "${WORK}/read_only_file"
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "readable fails for an existing file without read permission" {
  [ "$(id -u)" -ne 0 ] || skip "root bypasses file permissions"
  : > "${WORK}/unreadable_file"
  chmod 000 "${WORK}/unreadable_file"
  preflight_failure_messages=()
  check_path_readable "${WORK}/unreadable_file"
  chmod 600 "${WORK}/unreadable_file"
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

# ---------------------------------------------------------------------
# Regression: tool output and the manifest were cleaned up before parsing
# ---------------------------------------------------------------------

@test "REGRESSION disk_space refuses df output with a trailing blank line" {
  write_fake_tool df 'Avail\n1048576\n\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"could not be read"* ]]
}

@test "REGRESSION disk_space refuses a NUL byte inside the df figure" {
  write_fake_tool df 'Avail\n1\000048576\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION timedatectl output with a NUL byte after yes does not confirm" {
  write_fake_tool timedatectl 'yes\000\n'
  ln -sf "$(type -P tr)" "${WORK}/bin/tr"
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "a NUL byte inside a manifest token is a manifest error" {
  printf 'command ba\000sh\n' > "${WORK}/nul_manifest"
  run run_manifest "${WORK}/nul_manifest"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"a NUL byte or byte 0x01"* ]]
}

@test "REGRESSION a manifest file named - is read, not standard input" {
  mkdir -p "${WORK}/dash"
  printf 'command definitely_not_real_tool\n' > "${WORK}/dash/-"
  run bash -c 'cd "$1" && printf "command bash\n" | bash "$2" -' _ "${WORK}/dash" "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"definitely_not_real_tool"* ]]
}

# ---------------------------------------------------------------------
# Regression: a clock verifier that is not a regular file was run
# ---------------------------------------------------------------------

@test "REGRESSION an executable FIFO named timedatectl is passed over for chronyc" {
  mkdir -p "${WORK}/bin"
  mkfifo "${WORK}/bin/timedatectl"
  chmod 0755 "${WORK}/bin/timedatectl"
  write_fake_tool chronyc 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Normal\n'
  ln -sf "$(type -P tr)" "${WORK}/bin/tr"
  run timeout 10 bash -c 'source "$1"; PATH="$2"; check_clock_synchronized; printf "failures=%s\n" "${#preflight_failure_messages[@]}"' _ "${SCRIPT}" "${WORK}/bin"
  [ "${status}" -eq 0 ]
  [ "${output}" = "failures=0" ]
}

@test "an executable FIFO named chronyc fails clock_sync without hanging" {
  mkdir -p "${WORK}/bin"
  mkfifo "${WORK}/bin/chronyc"
  chmod 0755 "${WORK}/bin/chronyc"
  run timeout 10 bash -c 'source "$1"; PATH="$2"; check_clock_synchronized; printf "failures=%s\n" "${#preflight_failure_messages[@]}"' _ "${SCRIPT}" "${WORK}/bin"
  [ "${status}" -eq 0 ]
  [ "${output}" = "failures=1" ]
}

# ---------------------------------------------------------------------
# Regression: chronyc fields that looked wrong were skipped, not refused
# ---------------------------------------------------------------------

@test "REGRESSION chronyc with a malformed second Leap status line fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Normal\nLeap status     :\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION chronyc with a malformed second Reference ID line fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nReference ID    : BAD\nLeap status     : Normal\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "chronyc with two well-formed Reference ID lines fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nReference ID    : C0A80002 (time.example.test)\nLeap status     : Normal\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "chronyc with an indented Leap status line fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\n  Leap status     : Normal\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

# ---------------------------------------------------------------------
# Regression: sourcing and the reset were fooled by how Bash was started
# ---------------------------------------------------------------------

@test "REGRESSION sourcing with the script as \$0 runs nothing and returns" {
  local manifest; manifest="$(write_manifest 'command definitely_not_real_tool')"
  run bash -c 'source "$0"; printf "still_here\n"' "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "still_here" ]
}

@test "REGRESSION a BASH_ENV alias for builtin cannot stop the reset" {
  printf 'alias builtin=":"\nalias unset=":"\n' > "${WORK}/alias_env"
  local manifest; manifest="$(write_manifest 'command definitely_not_real_tool')"
  run timeout 10 env -u PREFLIGHT_LIB_ONLY BASHOPTS=expand_aliases BASH_ENV="${WORK}/alias_env" bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"PREFLIGHT FAILED"* ]]
}

@test "REGRESSION an inherited POSIXLY_CORRECT still runs the checks" {
  local manifest; manifest="$(write_manifest 'command definitely_not_real_tool')"
  run env -u PREFLIGHT_LIB_ONLY POSIXLY_CORRECT=1 bash "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"PREFLIGHT FAILED"* ]]
}

@test "bash -p runs the checks even with an inherited noexec" {
  local manifest; manifest="$(write_manifest 'command definitely_not_real_tool')"
  run env -u PREFLIGHT_LIB_ONLY SHELLOPTS=noexec bash -p "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"PREFLIGHT FAILED"* ]]
}

@test "bash -p keeps an inherited xtrace and PS4 from printing a checked value" {
  local manifest; manifest="$(write_manifest 'variable JOB_TRACE_PROBE')"
  run env -u PREFLIGHT_LIB_ONLY SHELLOPTS=xtrace 'PS4=+${JOB_TRACE_PROBE} ' JOB_TRACE_PROBE=marker_value_for_ps4 bash -p "${SCRIPT}" "${manifest}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"marker_value_for_ps4"* ]]
}

@test "REGRESSION variable fails for an exported nameref when sourced" {
  declare -n preflight_test_probe_reference=HOME 2>/dev/null || skip "this Bash has no namerefs"
  unset -n preflight_test_probe_reference
  run bash -c 'source "$1"; JOB_NAMEREF_TARGET=value; declare -nx JOB_NAMEREF_LINK=JOB_NAMEREF_TARGET; check_variable_set JOB_NAMEREF_LINK; printf "failures=%s\n" "${#preflight_failure_messages[@]}"' _ "${SCRIPT}"
  [ "${output}" = "failures=1" ]
}


@test "a caller's DEBUG trap neither hides a verifier's exit status nor is removed" {
  mkdir -p "${WORK}/bin"
  printf '#!/bin/sh\necho yes\nexit 1\n' > "${WORK}/bin/timedatectl"
  chmod +x "${WORK}/bin/timedatectl"
  ln -sf "$(type -P tr)" "${WORK}/bin/tr"
  run bash -c 'source "$1"; set -T; trap ":" DEBUG; PATH="$2"; check_clock_synchronized; trap_text="$(trap -p DEBUG)"; printf "failures=%s trap_kept=%s\n" "${#preflight_failure_messages[@]}" "${trap_text:+yes}"' _ "${SCRIPT}" "${WORK}/bin"
  [ "${output}" = "failures=1 trap_kept=yes" ]
}

# ---------------------------------------------------------------------
# Regression: a helper or a stray byte could shorten or bend the input
# ---------------------------------------------------------------------

# Builds a stub PATH with bash, cat, and a tr that prints only the first
# line it reads and then fails, so a later failing check would be lost.
write_failing_tr() {
  mkdir -p "${WORK}/bin"
  ln -sf "$(type -P bash)" "${WORK}/bin/bash"
  ln -sf "$(type -P cat)" "${WORK}/bin/cat"
  ln -sf "$(type -P head)" "${WORK}/bin/head"
  printf '#!/bin/sh\nhead -n 1\nexit 1\n' > "${WORK}/bin/tr"
  chmod +x "${WORK}/bin/tr"
}

@test "REGRESSION a tr that fails after one line cannot shorten the manifest" {
  write_failing_tr
  printf 'command bash\ncommand definitely_not_real_tool\n' > "${WORK}/two_checks"
  run env PATH="${WORK}/bin" bash "${SCRIPT}" "${WORK}/two_checks"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"could not be read in full"* ]]
}

@test "REGRESSION a NUL byte cannot make a manifest path name a real file" {
  mkdir -p "${WORK}/a"$'\001'"b"
  printf 'directory %s/a\000b\n' "${WORK}" > "${WORK}/nul_path"
  run run_manifest "${WORK}/nul_path"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"a NUL byte or byte 0x01"* ]]
}

@test "REGRESSION chronyc with a NUL byte in the reference name fails" {
  chronyc_case 'Reference ID    : C0A80001 (time\000example)\nLeap status     : Normal\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION chronyc with a NUL byte hiding a second Leap status line fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Normal\n\000Leap status     : Not synchronised\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION chronyc with a tab-indented second Leap status line fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Normal\n\tLeap status     : Not synchronised\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION chronyc with a lowercase second Reference ID line fails" {
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Normal\nreference id    : 7F7F0101 ()\n'
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION disk_space refuses df output without a final newline" {
  write_fake_tool df 'Avail\n1048576'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
  [[ "${preflight_failure_messages[0]}" == *"could not be read"* ]]
}

@test "REGRESSION timedatectl output without a final newline does not confirm" {
  write_fake_tool timedatectl 'yes'
  ln -sf "$(type -P tr)" "${WORK}/bin/tr"
  preflight_failure_messages=()
  PATH="${WORK}/bin" check_clock_synchronized
  [ "${#preflight_failure_messages[@]}" -eq 1 ]
}

@test "REGRESSION an executable FIFO named tr stops the run without hanging" {
  mkdir -p "${WORK}/bin"
  mkfifo "${WORK}/bin/tr"
  chmod 0755 "${WORK}/bin/tr"
  ln -sf "$(type -P cat)" "${WORK}/bin/cat"
  printf 'command bash\n' > "${WORK}/one_check"
  run timeout 10 env PATH="${WORK}/bin" "$(type -P bash)" "${SCRIPT}" "${WORK}/one_check"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"cat and tr must be executable regular files"* ]]
}

@test "REGRESSION an executable FIFO named df fails disk_space without hanging" {
  mkdir -p "${WORK}/bin"
  mkfifo "${WORK}/bin/df"
  chmod 0755 "${WORK}/bin/df"
  run timeout 10 bash -c 'source "$1"; PATH="$2:${PATH}"; check_disk_space "$3" 1; printf "failures=%s %s\n" "${#preflight_failure_messages[@]}" "${preflight_failure_messages[0]:-}"' _ "${SCRIPT}" "${WORK}/bin" "${WORK}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "failures=1 "*"df is not an executable regular file"* ]]
}

@test "real tools still pass through the stricter capture" {
  write_fake_tool df 'Avail\n1048576\n'
  preflight_failure_messages=()
  PATH="${WORK}/bin:${PATH}" check_disk_space "${WORK}" 1
  chronyc_case 'Reference ID    : C0A80001 (time.example.test)\nLeap status     : Normal\n'
  [ "${#preflight_failure_messages[@]}" -eq 0 ]
}
