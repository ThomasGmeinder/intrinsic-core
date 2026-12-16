#!/bin/bash

# Copyright 2026 Intrinsic Innovation LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Tests how setup_k3s.sh (the user part) and setup_k3s_root.sh (the root part)
# divide the k3s setup. It changes nothing on the machine: it must run as a
# normal user, and where the user part would call sudo it finds a stand-in
# that only records the call.
#
# Not covered here, as it needs root and a machine to install k3s on: that the
# root part installs a working cluster, and what the user part does with the
# cluster after the root part has completed.
set -euo pipefail

if [[ -n "${TEST_SRCDIR:-}" ]]; then
    SCRIPT_DIR="${TEST_SRCDIR}/${TEST_WORKSPACE}/intrinsic_runtime"
else
    SCRIPT_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
fi
readonly SCRIPT_DIR
readonly USER_SETUP="${SCRIPT_DIR}/setup_k3s.sh"
readonly ROOT_SETUP="${SCRIPT_DIR}/setup_k3s_root.sh"

FAILURES=0
OUTPUT=""
STATUS=0
WORK_DIR=""

function pass() {
    echo "PASS: $*"
}

function fail() {
    echo "FAIL: $*"
    echo "      exit status: ${STATUS}"
    echo "      output:"
    echo "        ${OUTPUT//$'\n'/$'\n'        }"
    FAILURES=$((FAILURES + 1))
}

# Runs a command and keeps its exit status and its output for the checks.
function run() {
    STATUS=0
    OUTPUT=$("$@" 2>&1) || STATUS=$?
}

# Sets up a folder for one test of the user part: a copy of the user part
# next to a stand-in for the root part, a stand-in for sudo, an empty home
# folder and a file that stands for the cluster's kubeconfig.
#
# The user part finds the root part next to itself, so the copy runs the real
# user part without the real root part. The stand-in for the root part reports
# that the system part is incomplete. The stand-in for sudo records its call
# and then does what SUDO_MODE says: "handover" prints a progress line on
# standard error and the kubeconfig on standard output, as the root part does;
# "empty" prints nothing and succeeds; anything else refuses, as on a machine
# where the user may not use sudo.
function make_case() {
    local case_dir="$1"
    mkdir -p "${case_dir}/scripts" "${case_dir}/bin" "${case_dir}/home"
    : > "${case_dir}/calls"

    cp "${USER_SETUP}" "${case_dir}/scripts/setup_k3s.sh"
    cat << 'EOF' > "${case_dir}/scripts/setup_k3s_root.sh"
#!/bin/bash
echo "root-part $*" >> "${CALLS}"
exit 1
EOF
    cat << 'EOF' > "${case_dir}/bin/sudo"
#!/bin/bash
echo "sudo $*" >> "${CALLS}"
case "${SUDO_MODE:-}" in
    handover)
        echo "progress of the root part" >&2
        cat "${FAKE_KUBECONFIG}"
        ;;
    empty) ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "${case_dir}/scripts/setup_k3s_root.sh" "${case_dir}/bin/sudo"

    cat << 'EOF' > "${case_dir}/fake_k3s.yaml"
apiVersion: v1
kind: Config
clusters:
- cluster:
    server: https://127.0.0.1:6443
  name: default
current-context: default
EOF
}

# Runs a command the way a user without SUDO_USER would, with the stand-ins of
# the given case folder in place of sudo and of the home folder.
function run_in_case() {
    local case_dir="$1"
    local sudo_mode="$2"
    shift 2
    run env -u SUDO_USER CALLS="${case_dir}/calls" SUDO_MODE="${sudo_mode}" \
        FAKE_KUBECONFIG="${case_dir}/fake_k3s.yaml" HOME="${case_dir}/home" \
        PATH="${case_dir}/bin:${PATH}" "$@"
}

# The two calls the user part makes when the system part is incomplete.
function expected_calls() {
    local case_dir="$1"
    local user
    user=$(id -un)
    echo "root-part --check --user ${user}"
    echo "sudo $(readlink -f "${case_dir}/scripts")/setup_k3s_root.sh --user ${user} --print-kubeconfig"
}

function test_root_part_refuses_without_root() {
    local name="root part without root changes nothing and names the sudo command"
    run bash "${ROOT_SETUP}"
    if [[ "${STATUS}" -eq 1 &&
        "${OUTPUT}" == *"requires root privileges"* &&
        "${OUTPUT}" == *"sudo "*"/setup_k3s_root.sh --user $(id -un)"* ]]; then
        pass "${name}"
    else
        fail "${name}"
    fi
}

function test_root_part_rejects_bad_arguments() {
    local name="root part rejects an unknown argument"
    run bash "${ROOT_SETUP}" --no-such-option
    if [[ "${STATUS}" -eq 1 && "${OUTPUT}" == *"Unexpected argument: --no-such-option"* ]]; then
        pass "${name}"
    else
        fail "${name}"
    fi

    name="root part rejects --user without a name"
    run bash "${ROOT_SETUP}" --user
    if [[ "${STATUS}" -eq 1 && "${OUTPUT}" == *"--user needs a user name"* ]]; then
        pass "${name}"
    else
        fail "${name}"
    fi

    name="root part rejects --print-kubeconfig together with --check"
    run bash "${ROOT_SETUP}" --check --print-kubeconfig
    if [[ "${STATUS}" -eq 1 && "${OUTPUT}" == *"--print-kubeconfig cannot be combined with --check"* ]]; then
        pass "${name}"
    else
        fail "${name}"
    fi
}

function test_root_part_help() {
    local name="root part prints its help"
    run bash "${ROOT_SETUP}" --help
    if [[ "${STATUS}" -eq 0 && "${OUTPUT}" == *"--check"* && "${OUTPUT}" == *"--user <name>"* &&
        "${OUTPUT}" == *"--print-kubeconfig"* ]]; then
        pass "${name}"
    else
        fail "${name}"
    fi
}

function test_check_reports_what_is_missing() {
    # What is missing depends on the machine, so this checks that the exit
    # status and the report agree with each other.
    local name="--check exits 0 with no report, or 1 with a list of what is missing"
    run bash "${ROOT_SETUP}" --check
    if [[ "${STATUS}" -eq 0 && -z "${OUTPUT}" ]]; then
        pass "${name} (nothing missing on this machine)"
    elif [[ "${STATUS}" -eq 1 &&
        "${OUTPUT}" == "The system part of the k3s setup is incomplete:"$'\n'"  - "* ]]; then
        pass "${name} (something missing on this machine)"
    else
        fail "${name}"
    fi
}

function test_root_part_hands_over_only_the_kubeconfig() {
    local name="root part prints only the kubeconfig on standard output during a hand-over"
    local case_dir="$1/root_handover"
    make_case "${case_dir}"
    local fake="${case_dir}/fake_k3s.yaml"
    local out="${case_dir}/stdout"
    local err="${case_dir}/stderr"

    # The two functions of the root part that make the hand-over, around a
    # line of progress as the root part prints it in between.
    STATUS=0
    # shellcheck disable=SC2016
    bash -c 'source "$1"; begin_handover; echo "progress"; hand_over_kubeconfig "$2"' \
        _ "${ROOT_SETUP}" "${fake}" > "${out}" 2> "${err}" || STATUS=$?
    OUTPUT="standard output:"$'\n'"$(< "${out}")"$'\n'"standard error:"$'\n'"$(< "${err}")"

    if [[ "${STATUS}" -eq 0 ]] && cmp -s "${out}" "${fake}" && [[ "$(< "${err}")" == "progress" ]]; then
        pass "${name}"
    else
        fail "${name}"
    fi
}

function test_user_part_calls_sudo_once_and_stops_when_refused() {
    local name="user part calls sudo once, for the root part, and stops when sudo refuses"
    local case_dir="$1/refused"
    make_case "${case_dir}"

    run_in_case "${case_dir}" refuse bash "${case_dir}/scripts/setup_k3s.sh"
    local actual_calls
    actual_calls=$(< "${case_dir}/calls")

    if [[ "${STATUS}" -eq 1 &&
        "${actual_calls}" == "$(expected_calls "${case_dir}")" &&
        "${OUTPUT}" == *"ask an administrator to run"* &&
        "${OUTPUT}" == *"sudo $(readlink -f "${case_dir}/scripts")/setup_k3s_root.sh --user $(id -un)"$'\n'* &&
        ! -e "${case_dir}/home/.kube" ]]; then
        pass "${name}"
    else
        OUTPUT="${OUTPUT}"$'\n'"recorded calls:"$'\n'"${actual_calls}"
        fail "${name}"
    fi
}

function test_user_part_takes_the_kubeconfig_from_the_sudo_call() {
    local name="user part gets its copy of the kubeconfig from the one sudo call"
    local case_dir="$1/handover"
    make_case "${case_dir}"
    local copy="${case_dir}/copy_k3s.yaml"

    # Only the step of the user part that deals with the root part: the steps
    # after it talk to the cluster.
    # shellcheck disable=SC2016
    run_in_case "${case_dir}" handover \
        bash -c 'source "$1"; ensure_system_setup "$2"' _ "${case_dir}/scripts/setup_k3s.sh" "${copy}"
    local actual_calls
    actual_calls=$(< "${case_dir}/calls")

    if [[ "${STATUS}" -eq 0 &&
        "${actual_calls}" == "$(expected_calls "${case_dir}")" &&
        "${OUTPUT}" == *"progress of the root part"* &&
        "$(stat -c '%a' "${copy}")" == "600" ]] &&
        cmp -s "${copy}" "${case_dir}/fake_k3s.yaml"; then
        pass "${name}"
    else
        OUTPUT="${OUTPUT}"$'\n'"recorded calls:"$'\n'"${actual_calls}"
        fail "${name}"
    fi
}

function test_user_part_stops_when_nothing_is_handed_over() {
    local name="user part stops when the sudo call succeeds but hands over no kubeconfig"
    local case_dir="$1/empty"
    make_case "${case_dir}"

    run_in_case "${case_dir}" empty bash "${case_dir}/scripts/setup_k3s.sh"

    if [[ "${STATUS}" -eq 1 &&
        "${OUTPUT}" == *"did not hand over"* &&
        ! -e "${case_dir}/home/.kube" ]]; then
        pass "${name}"
    else
        fail "${name}"
    fi
}

function test_user_part_has_one_sudo_call() {
    local name="user part contains one sudo call, the one for the root part"
    # Every line that names sudo and is neither a comment nor a message.
    STATUS=0
    OUTPUT=$(grep -nE '\bsudo\b' "${USER_SETUP}" | grep -vE '^[0-9]+:[[:space:]]*(#|echo )') || STATUS=$?
    # The line is compared as it is written in the script, unexpanded.
    # shellcheck disable=SC2016
    if [[ "${OUTPUT}" == *'sudo "${root_setup}" --user "${user}" --print-kubeconfig > "${kubeconfig_copy}"'* &&
        "$(echo "${OUTPUT}" | wc -l)" -eq 1 ]]; then
        pass "${name}"
    else
        fail "${name}"
    fi
}

function main() {
    if [[ "${EUID}" -eq 0 ]]; then
        echo "FAIL: This test must run as a normal user. As root, setup_k3s_root.sh would change the machine."
        exit 1
    fi

    if [[ -n "${TEST_TMPDIR:-}" ]]; then
        WORK_DIR="${TEST_TMPDIR}"
    else
        WORK_DIR=$(mktemp -d)
        trap 'rm -rf "${WORK_DIR}"' EXIT
    fi

    test_root_part_refuses_without_root
    test_root_part_rejects_bad_arguments
    test_root_part_help
    test_check_reports_what_is_missing
    test_root_part_hands_over_only_the_kubeconfig "${WORK_DIR}"
    test_user_part_calls_sudo_once_and_stops_when_refused "${WORK_DIR}"
    test_user_part_takes_the_kubeconfig_from_the_sudo_call "${WORK_DIR}"
    test_user_part_stops_when_nothing_is_handed_over "${WORK_DIR}"
    test_user_part_has_one_sudo_call

    if (( FAILURES > 0 )); then
        echo "${FAILURES} test(s) failed."
        exit 1
    fi
    echo "All tests passed."
}

main "$@"
