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

# Script to set up a k3s cluster on Ubuntu for the IOC project.
#
# Runs as a normal user. Everything that needs root is in setup_k3s_root.sh,
# which this script runs once through sudo when something is missing there.
set -euo pipefail

# Global variables
WORK_DIR=""

function write_istio_config() {
    local target_file="$1"
    cat << 'EOF' > "${target_file}"
apiVersion: install.istio.io/v1alpha1
kind: IstioOperator
spec:
  # The "default" profile includes the ingress gateway.
  profile: default

  values:
    global:
      logging:
        level: all:warn
      istioNamespace: app-ingress

    gateways:
      istio-ingressgateway:
        autoscaleEnabled: false
    pilot:
      autoscaleEnabled: false
      env:
        # Disable leader election to reduce disk I/O on small clusters without
        # multiple Istio replicas.
        ENABLE_LEADER_ELECTION: "false"

  meshConfig:
    # from default
    defaultConfig:
      proxyMetadata: {}
    enablePrometheusMerge: true

    # Set this to "/dev/stdout" to enable access logging.
    accessLogFile: ""
    # meshConfig.rootNamespace should match values.global.istioNamespace.
    rootNamespace: app-ingress
    accessLogFormat: |
      {"authority": "%REQ(:AUTHORITY)%", "start_time": "%START_TIME%", "bytes_received": "%BYTES_RECEIVED%", "bytes_sent": "%BYTES_SENT%", "downstream_local_address": "%DOWNSTREAM_LOCAL_ADDRESS%", "downstream_remote_address": "%DOWNSTREAM_REMOTE_ADDRESS%", "duration": "%DURATION%", "istio_policy_status": "%DYNAMIC_METADATA(istio.mixer:status)%", "method": "%REQ(:METHOD)%", "path": "%REQ(X-ENVOY-ORIGINAL-PATH?:PATH)%", "protocol": "%PROTOCOL%", "request_id": "%REQ(X-REQUEST-ID)%", "requested_server_name": "%REQUESTED_SERVER_NAME%", "response_code": "%RESPONSE_CODE%", "response_flags": "%RESPONSE_FLAGS%", "route_name": "%ROUTE_NAME%", "start_time": "%START_TIME%", "upstream_cluster": "%UPSTREAM_CLUSTER%", "upstream_host": "%UPSTREAM_HOST%", "upstream_local_address": "%UPSTREAM_LOCAL_ADDRESS%", "upstream_service_time": "%RESP(X-ENVOY-UPSTREAM-SERVICE-TIME)%", "upstream_transport_failure_reason": "%UPSTREAM_TRANSPORT_FAILURE_REASON%", "user_agent": "%REQ(USER-AGENT)%", "x_forwarded_for": "%REQ(X-FORWARDED-FOR)%", "x_icon_instance_name": "%REQ(x-icon-instance-name)%", "x_resource_instance_name": "%REQ(x-resource-instance-name)%"}

  components:
    base:
      enabled: true
    cni:
      enabled: false
    pilot:
      enabled: true

    ingressGateways:
      - name: istio-ingressgateway
        enabled: true
        k8s:
          service:
            type: LoadBalancer
            ports:
            # Expose standard HTTP port 80 for in-cluster services (istio-ingressgateway.app-ingress.svc.cluster.local:80).
            - port: 80
              targetPort: 8080
              name: http2
              protocol: TCP
            # Expose port 17080 for external access outside the cluster (localhost:17080 via ServiceLB).
            # Uses targetPort 17080 so the container has distinct containerPorts (8080 and 17080).
            - port: 17080
              targetPort: 17080
              name: http-external
              protocol: TCP
            # Additional port to allow connecting to the Zenoh router from the LAN.
            - port: 7447
              targetPort: 7447
              name: tcp
              protocol: TCP
EOF
}

function write_gateway_config() {
    local target_file="$1"
    cat << 'EOF' > "${target_file}"
apiVersion: networking.istio.io/v1
kind: Gateway
metadata:
  name: gateway
  namespace: app-ingress
spec:
  selector:
    app: istio-ingressgateway
  servers:
  - port:
      name: zenoh
      number: 7447
      protocol: TCP
    hosts:
    - "*"
  # In-cluster HTTP traffic on port 80
  - port:
      name: http
      number: 80
      protocol: HTTP
    hosts:
    - "*"
  # External HTTP traffic on port 17080
  - port:
      name: http-external
      number: 17080
      protocol: HTTP
    hosts:
    - "*"
EOF
}

# Makes sure that the part of the setup that needs root is in place, and puts
# a copy of the cluster's kubeconfig into the given file.
function ensure_system_setup() {
    local kubeconfig_copy="$1"
    local k3s_yaml="/etc/rancher/k3s/k3s.yaml"
    local root_setup
    root_setup="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/setup_k3s_root.sh"
    # The user who gets access to the cluster, also when this script itself
    # was started through sudo.
    local user="${SUDO_USER:-$(id -un)}"

    if bash "${root_setup}" --check --user "${user}"; then
        # Nothing needs root. k3s.yaml is readable for the containerd group,
        # which a shell only has after the login that follows the user's
        # addition to the group.
        if [[ ! -r "${k3s_yaml}" ]]; then
            echo "Error: This shell cannot read ${k3s_yaml}, as it does not have the containerd group yet." >&2
            echo "       Log out and back in (or run 'newgrp containerd'), then rerun this script." >&2
            exit 1
        fi
        cp "${k3s_yaml}" "${kubeconfig_copy}"
        chmod 600 "${kubeconfig_copy}"
        return
    fi

    # The root part prints k3s.yaml on its standard output when it is done, so
    # the current shell (which does not have the containerd group active yet
    # if it was just added) gets its copy from the same sudo call.
    echo "Running the system part of the setup as root..."
    # The copy is meant to be written by this user, not by root.
    # shellcheck disable=SC2024
    if ! sudo "${root_setup}" --user "${user}" --print-kubeconfig > "${kubeconfig_copy}"; then
        echo "" >&2
        echo "Error: The system part of the setup did not complete. It needs root once." >&2
        echo "       If you may not use sudo for it, ask an administrator to run" >&2
        echo "           sudo ${root_setup} --user ${user}" >&2
        echo "       then log out and back in, and rerun this script, which needs no root after that." >&2
        exit 1
    fi
    if [[ ! -s "${kubeconfig_copy}" ]]; then
        echo "Error: The system part of the setup did not hand over ${k3s_yaml}." >&2
        exit 1
    fi
    chmod 600 "${kubeconfig_copy}"
}

function configure_kubeconfig() {
    local tmp_k3s_yaml="$1"
    local kube_dir="${HOME}/.kube"
    local kube_config="${kube_dir}/config"

    # Rename in the copy: the file in /etc belongs to root and stays as k3s
    # wrote it.
    sed -i \
        -e 's/name: default/name: k3s/g' \
        -e 's/cluster: default/cluster: k3s/g' \
        -e 's/user: default/user: k3s/g' \
        -e 's/current-context: default/current-context: k3s/g' \
        "${tmp_k3s_yaml}"

    mkdir -p "${kube_dir}"

    if [ ! -f "${kube_config}" ]; then
        cp "${tmp_k3s_yaml}" "${kube_config}"
        chmod 600 "${kube_config}"
    else
        local backup_config="${kube_config}.bak.$(date +%s)"
        cp "${kube_config}" "${backup_config}"

        KUBECONFIG="${tmp_k3s_yaml}:${kube_config}" kubectl config view --flatten > "${kube_dir}/config.tmp"
        mv "${kube_dir}/config.tmp" "${kube_config}"
        chmod 600 "${kube_config}"
        KUBECONFIG="${kube_config}" kubectl config use-context k3s >/dev/null 2>&1 || true
    fi

    # k3s's kubectl ignores ~/.kube/config when /etc/rancher/k3s/k3s.yaml exists
    # and KUBECONFIG is unset, so export it for the rest of this run.
    export KUBECONFIG="${kube_config}"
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

function check_nvidia_support() {
    # setup_nvidia.sh stores its K3s configuration (a containerd drop-in and
    # the device plugin) in cluster state that k3s-uninstall.sh removes, so
    # recreating the cluster silently loses GPU support. The container toolkit
    # survives, so use it to detect that setup_nvidia.sh had been run.
    if ! command -v nvidia-container-runtime >/dev/null 2>&1; then
        return
    fi

    if ! helm status nvidia-device-plugin -n kube-system >/dev/null 2>&1; then
        echo ""
        echo "WARNING: The NVIDIA container toolkit is installed but K3s GPU support is not configured."
        echo "         Rerun setup_nvidia.sh to restore GPU support in the cluster."
    fi
}

function main() {
    local CHART_ASSIGNMENT_CONTROLLER_VERSION="0.1.0-cf378be"
    local PROMETHEUS_OPERATOR_CRDS_VERSION="30.0.1"

    WORK_DIR=$(mktemp -d)
    trap 'rm -rf "${WORK_DIR}"' EXIT

    local ISTIO_CONFIG_FILE="${WORK_DIR}/istio_config.yaml"
    local GATEWAY_CONFIG_FILE="${WORK_DIR}/gateway_config.yaml"
    local K3S_YAML_COPY="${WORK_DIR}/k3s.yaml"

    ensure_system_setup "${K3S_YAML_COPY}"

    configure_kubeconfig "${K3S_YAML_COPY}"

    echo "Installing Istio..."
    write_istio_config "${ISTIO_CONFIG_FILE}"
    run_silent /usr/local/bin/istioctl install -f "${ISTIO_CONFIG_FILE}" --skip-confirmation

    write_gateway_config "${GATEWAY_CONFIG_FILE}"
    run_silent kubectl apply -f "${GATEWAY_CONFIG_FILE}"

    echo "Installing prometheus-operator-crds version ${PROMETHEUS_OPERATOR_CRDS_VERSION}..."
    run_silent helm upgrade --install prometheus-operator-crds \
      oci://ghcr.io/prometheus-community/charts/prometheus-operator-crds \
      --version "${PROMETHEUS_OPERATOR_CRDS_VERSION}"

    echo "Installing chart-assignment-controller version ${CHART_ASSIGNMENT_CONTROLLER_VERSION}..."
    run_silent helm upgrade --install chart-assignment-controller \
      oci://us-docker.pkg.dev/cloud-robotics-releases/charts/chart-assignment-controller \
      --version "${CHART_ASSIGNMENT_CONTROLLER_VERSION}" --set webhook.enabled=false

    echo "Setup complete!"

    if [[ "${EUID}" -ne 0 ]] && ! id -nG | tr ' ' '\n' | grep -qx containerd; then
        echo ""
        echo "NOTE: Log out and back in (or run 'newgrp containerd') to use kubectl and containerd without sudo."
    fi

    check_nvidia_support
}

# Not run when a test sources this file to call single functions.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
