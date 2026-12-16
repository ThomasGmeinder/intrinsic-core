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

# The part of the k3s setup for the IOC project that needs root. setup_k3s.sh
# does everything else as a normal user and runs this script once through
# sudo when `setup_k3s_root.sh --check` reports that something is missing.
#
# On a machine where the user may not use sudo for this, an administrator runs
#     sudo setup_k3s_root.sh --user <name>
# once. After that, setup_k3s.sh needs no root for that user.
set -euo pipefail

readonly K3S_VERSION="v1.36.2+k3s1"
readonly K3S_INSTALL_SHA256="46177d4c99440b4c0311b67233823a8e8a2fc09693f6c89af1a7161e152fbfad"
readonly HELM_VERSION="v4.2.3"
readonly HELM_INSTALL_SHA256="b68c5f694cff19f14ee8a5784ffd3de27fa7034ec8f973d703fc6fb85496ced7"
readonly K9S_VERSION="v0.51.0"
readonly K9S_SHA256="c3752ad51a5a4015a113819c4eeb6e55a4d0e4b8e652494797532f6fc8161dd7"
readonly ISTIO_VERSION="1.29.6"
readonly ISTIO_SHA256="d260852df36a987d278a0c530a9438e9c410b436e20204c13fcb0042dbc253a9"

readonly BIN_DIR="/usr/local/bin"
readonly K3S_YAML="/etc/rancher/k3s/k3s.yaml"
readonly INOTIFY_DIR="/proc/sys/fs/inotify"
readonly MIN_INOTIFY_WATCHES=524288
readonly MIN_INOTIFY_INSTANCES=1024

# Global variables
WORK_DIR=""
# The user who gets access to the cluster.
TARGET_USER=""

function show_help() {
    cat << 'EOF'
Usage: sudo setup_k3s_root.sh [--user <name>] [--print-kubeconfig]
       setup_k3s_root.sh --check [--user <name>]

Does the part of the k3s setup for Intrinsic Open Core that needs root: raises
the inotify limits, creates the containerd group, installs k3s, and installs
helm, k9s and istioctl in /usr/local/bin. Run setup_k3s.sh afterwards as the
user; it needs no root once this script has completed.

Options:
  --user <name>       User who gets access to the cluster (default: the user
                      who called sudo; with --check, the calling user)
  --print-kubeconfig  Print the cluster's kubeconfig on standard output when
                      done. Everything else then goes to standard error.
                      setup_k3s.sh uses this to get a copy in a shell that
                      does not have the containerd group yet.
  --check             Report what is still missing, without changing anything.
                      Needs no root. Exits 0 when nothing is missing.
  -h, --help          Show this help message
EOF
}

function run_silent() {
    local log_file
    log_file=$(mktemp "${WORK_DIR}/cmd_XXXXXX.log")

    trap 'echo ""; echo "Command interrupted: $*"; echo "Logs:"; cat "${log_file}"; exit 130' INT TERM

    if ! "$@" < /dev/null > "${log_file}" 2>&1; then
        trap - INT TERM
        echo "Command failed: $*"
        echo "Logs:"
        cat "${log_file}"
        exit 1
    fi
    trap - INT TERM
}

# Sends everything this script prints from here on to standard error, and
# keeps standard output, as file descriptor 3, for hand_over_kubeconfig.
function begin_handover() {
    exec 3>&1 1>&2
}

# Prints the kubeconfig on the standard output that begin_handover kept.
function hand_over_kubeconfig() {
    local k3s_yaml="$1"
    cat "${k3s_yaml}" >&3
}

function inotify_ok() {
    (( $(< "${INOTIFY_DIR}/max_user_watches") >= MIN_INOTIFY_WATCHES &&
        $(< "${INOTIFY_DIR}/max_user_instances") >= MIN_INOTIFY_INSTANCES ))
}

function configure_sysctl() {
    if inotify_ok; then
        return
    fi

    # Keep a limit that is already above the minimum, so that a higher value
    # set elsewhere is not lowered.
    local watches instances
    watches=$(< "${INOTIFY_DIR}/max_user_watches")
    instances=$(< "${INOTIFY_DIR}/max_user_instances")
    if (( watches < MIN_INOTIFY_WATCHES )); then
        watches="${MIN_INOTIFY_WATCHES}"
    fi
    if (( instances < MIN_INOTIFY_INSTANCES )); then
        instances="${MIN_INOTIFY_INSTANCES}"
    fi

    local sysctl_config="/etc/sysctl.d/90-inotify.conf"

    mkdir -p /etc/sysctl.d
    cat << EOF > "${sysctl_config}"
fs.inotify.max_user_watches = ${watches}
fs.inotify.max_user_instances = ${instances}
EOF

    run_silent sysctl -p "${sysctl_config}"
}

# Uses the group database rather than the groups of the current session, as a
# new membership only reaches a session at the next login (or `newgrp`).
function in_containerd_group() {
    local user="$1"
    [[ " $(id -nG "${user}" 2>/dev/null) " == *" containerd "* ]]
}

function configure_containerd() {
    local containerd_dropin_dir="/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d"
    local containerd_config="${containerd_dropin_dir}/00-containerd-sock.toml"

    if ! getent group containerd >/dev/null; then
        groupadd containerd
    fi

    if [[ -n "${TARGET_USER}" ]]; then
        usermod -aG containerd "${TARGET_USER}"
    fi

    local containerd_gid
    containerd_gid=$(getent group containerd | cut -d: -f3)

    mkdir -p "${containerd_dropin_dir}"
    cat << EOF > "${containerd_config}"
[grpc]
  address = "/run/k3s/containerd/containerd.sock"
  uid = 0
  gid = ${containerd_gid}
EOF

    # If we're re-running, change the group as k3s won't do it until reboot.
    if [[ -S /run/k3s/containerd/containerd.sock ]]; then
        chgrp containerd /run/k3s/containerd/containerd.sock
    fi
}

# Prints a node name to use instead of the hostname, if the hostname can't be
# used as is.
function get_node_name_override() {
    # k3s uses the hostname as the node name, and the kubelet copies it into
    # the kubernetes.io/hostname label, which is limited to 63 characters. If
    # the hostname is longer (eg <instance>.<zone>.c.<project>.internal on
    # GCE), the node can't register and k3s crash-loops.
    local host_name
    host_name=$(hostname)
    if (( ${#host_name} <= 63 )); then
        # Avoid overriding the node name unless necessary, as renaming the node
        # of an existing cluster would orphan the old node and its local
        # volumes.
        return
    fi

    # Linux limits hostnames to 64 characters, so the first label is short
    # enough unless the hostname has no dots.
    local short_name="${host_name%%.*}"
    if (( ${#short_name} > 63 )); then
        echo "Error: Hostname '${host_name}' is longer than the 63 characters supported by Kubernetes." >&2
        echo "       Set a shorter hostname with 'sudo hostnamectl set-hostname <name>' and rerun this script." >&2
        return 1
    fi
    echo "${short_name}"
}

function k3s_ok() {
    [[ "$("${BIN_DIR}/k3s" --version 2>/dev/null)" == "k3s version ${K3S_VERSION} "* ]] &&
        systemctl is-active --quiet k3s 2>/dev/null
}

# Whether members of the containerd group can read the kubeconfig. Looks at
# the file's group and mode rather than at what the current session can read,
# as a new group membership only reaches a session at the next login.
function kubeconfig_ok() {
    [[ "$(stat -c '%G %a' "${K3S_YAML}" 2>/dev/null)" == "containerd 640" ]]
}

function install_k3s() {
    local k3s_args=("--disable=traefik" "--write-kubeconfig-mode=0640" "--write-kubeconfig-group=containerd")
    local node_name
    node_name=$(get_node_name_override)
    if [[ -n "${node_name}" ]]; then
        k3s_args+=("--node-name=${node_name}")
    fi

    echo "Installing K3s version ${K3S_VERSION}..."
    local k3s_install="${WORK_DIR}/install_k3s.sh"
    curl -fsSL "https://raw.githubusercontent.com/k3s-io/k3s/${K3S_VERSION}/install.sh" -o "${k3s_install}"
    echo "${K3S_INSTALL_SHA256}  ${k3s_install}" | sha256sum -c --quiet
    # Run through the interpreter, as the temporary directory may be mounted
    # noexec.
    run_silent env INSTALL_K3S_VERSION="${K3S_VERSION}" sh "${k3s_install}" "${k3s_args[@]}"

    # Also for a kubeconfig that an earlier install wrote for another group.
    chgrp containerd "${K3S_YAML}"
    chmod 640 "${K3S_YAML}"
}

function tools_ok() {
    [[ "$("${BIN_DIR}/helm" version --template='{{.Version}}' 2>/dev/null)" == "${HELM_VERSION}" ]] &&
        [[ "$("${BIN_DIR}/k9s" version -s 2>/dev/null)" == *" ${K9S_VERSION}"$'\n'* ]] &&
        [[ "$("${BIN_DIR}/istioctl" version --remote=false 2>/dev/null)" == "client version: ${ISTIO_VERSION}" ]]
}

function install_tools() {
    echo "Installing Helm version ${HELM_VERSION}..."
    local helm_install="${WORK_DIR}/get_helm.sh"
    curl -fsSL "https://raw.githubusercontent.com/helm/helm/${HELM_VERSION}/scripts/get-helm-4" -o "${helm_install}"
    echo "${HELM_INSTALL_SHA256}  ${helm_install}" | sha256sum -c --quiet
    run_silent bash "${helm_install}" -v "${HELM_VERSION}"

    echo "Installing k9s version ${K9S_VERSION}..."
    local k9s_tarball="${WORK_DIR}/k9s_Linux_amd64.tar.gz"
    curl -fsSL "https://github.com/derailed/k9s/releases/download/${K9S_VERSION}/k9s_Linux_amd64.tar.gz" -o "${k9s_tarball}"
    echo "${K9S_SHA256}  ${k9s_tarball}" | sha256sum -c --quiet
    run_silent tar -C "${BIN_DIR}" -zxf "${k9s_tarball}" k9s

    echo "Installing Istio CLI version ${ISTIO_VERSION}..."
    local istio_tarball="${WORK_DIR}/istioctl-${ISTIO_VERSION}-linux-amd64.tar.gz"
    curl -fsSL "https://storage.googleapis.com/istio-release/releases/${ISTIO_VERSION}/istioctl-${ISTIO_VERSION}-linux-amd64.tar.gz" -o "${istio_tarball}"
    echo "${ISTIO_SHA256}  ${istio_tarball}" | sha256sum -c --quiet
    run_silent tar -C "${BIN_DIR}" -zxf "${istio_tarball}" istioctl
}

# Reports what this script would still have to set up for the user.
function check() {
    local user="${TARGET_USER:-$(id -un)}"
    local missing=()

    if ! inotify_ok; then
        missing+=("the inotify limits are below ${MIN_INOTIFY_WATCHES} watches and ${MIN_INOTIFY_INSTANCES} instances per user")
    fi
    if ! in_containerd_group "${user}"; then
        missing+=("user ${user} is not in the group containerd")
    fi
    if ! k3s_ok; then
        missing+=("k3s ${K3S_VERSION} is not installed and running")
    fi
    if ! kubeconfig_ok; then
        missing+=("${K3S_YAML} is missing or not readable by the group containerd")
    fi
    if ! tools_ok; then
        missing+=("helm ${HELM_VERSION}, k9s ${K9S_VERSION} and istioctl ${ISTIO_VERSION} are not all in ${BIN_DIR}")
    fi

    if (( ${#missing[@]} == 0 )); then
        return 0
    fi

    echo "The system part of the k3s setup is incomplete:"
    printf '  - %s\n' "${missing[@]}"
    return 1
}

function main() {
    local check_only=0
    local print_kubeconfig=0
    while (( $# > 0 )); do
        case "$1" in
            -h | --help)
                show_help
                exit 0
                ;;
            --check)
                check_only=1
                ;;
            --print-kubeconfig)
                print_kubeconfig=1
                ;;
            --user)
                if (( $# < 2 )); then
                    echo "Error: --user needs a user name." >&2
                    exit 1
                fi
                TARGET_USER="$2"
                shift
                ;;
            *)
                echo "Error: Unexpected argument: $1" >&2
                show_help >&2
                exit 1
                ;;
        esac
        shift
    done

    if (( check_only )); then
        if (( print_kubeconfig )); then
            echo "Error: --print-kubeconfig cannot be combined with --check." >&2
            exit 1
        fi
        if check; then
            exit 0
        fi
        exit 1
    fi

    if [[ "${EUID}" -ne 0 ]]; then
        echo "Error: This script requires root privileges. Run:" >&2
        echo "       sudo $(readlink -f "${BASH_SOURCE[0]}") --user $(id -un)" >&2
        exit 1
    fi

    if (( print_kubeconfig )); then
        begin_handover
    fi

    TARGET_USER="${TARGET_USER:-${SUDO_USER:-}}"
    if [[ "${TARGET_USER}" == "root" ]]; then
        TARGET_USER=""
    fi
    if [[ -n "${TARGET_USER}" ]] && ! id "${TARGET_USER}" >/dev/null 2>&1; then
        echo "Error: User '${TARGET_USER}' does not exist." >&2
        exit 1
    fi

    WORK_DIR=$(mktemp -d)
    trap 'rm -rf "${WORK_DIR}"' EXIT

    configure_sysctl
    configure_containerd
    install_k3s
    install_tools

    echo "System part of the k3s setup complete!"
    if (( print_kubeconfig )); then
        hand_over_kubeconfig "${K3S_YAML}"
    elif [[ -n "${TARGET_USER}" ]]; then
        echo "Now run setup_k3s.sh as user ${TARGET_USER}, in a shell that has the containerd group"
        echo "(after a new login, or after 'newgrp containerd')."
    fi
}

# Not run when a test sources this file to call single functions.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
