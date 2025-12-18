#!/usr/bin/env bash

SCRIPTNAME=$(basename "${0}")
SCRIPTDIR=$(dirname $(readlink "${0}"))
PRODUCT=${SCRIPTNAME/-test*/}
SYSTEMD_NODE_TAG="v0.0.7-rc1"

TYPE="server"
if [[ "${1}" =~ agent|server|etcd-snapshot|version|certificate ]]; then
  TYPE="${1}"
  shift
fi
ARGS=()

ORG=${ORG:-rancher}
REPO=${PRODUCT}
if [[ "${PRODUCT}" == "rke2" ]]; then
  REPO="${PRODUCT}-test"
elif [[ "${PRODUCT}" == "systemd" ]]; then
  ORG="brandond"
  TYPE="node"
  REPO="${PRODUCT}-${TYPE}"
fi

ORDINAL=$(docker ps --format={{.Names}} --filter=name="${PRODUCT}-${TYPE}" | sort | tail -1 | awk -F- '{print $3}')
ORDINAL=$(expr ${ORDINAL} + 1)
NAME=$(printf "%s-%s-%03d" ${PRODUCT} ${TYPE} ${ORDINAL})

case "${ROLE}" in
  "etcd")
    TYPE="server"
    ARGS+=("--disable-apiserver" "--disable-controller-manager" "--disable-scheduler")
    if [[ "${PRODUCT}" == "k3s" ]] && [[ "${ORDINAL}" == "1" ]]; then
      ARGS+=("--cluster-init")
    fi
    ;;
  "control-plane")
    TYPE="server"
    ARGS+=("--disable-etcd")
    ;;
  "worker")
    TYPE="agent"
    ;;
esac

if [[ -n "${BRANCH}" ]]; then
  if [[ -z "${GITREPO}" ]]; then
    if [[ "${PRODUCT}" == "rke2" ]]; then
      GITREPO="rancher/rke2"
    else
      GITREPO="k3s-io/k3s"
    fi
  fi
  COMMIT=$(curl -qsL https://api.github.com/repos/${GITREPO}/branches/${BRANCH} | jq -r '.commit.sha')
  echo "Using COMMIT=${COMMIT} from ${BRANCH} of ${GITREPO}"
fi

TAG="${TAG/+/-}"
if [[ -z "${TAG}" ]] && [[ -z "${COMMIT}" ]] && [[ -z "${PR}" ]]; then
  IMAGE_FILTER="${ORG}/${REPO}"
  if [[ "${PRODUCT}" == "rke2" ]]; then
    IMAGE_FILTER="${IMAGE_FILTER}:*"
  elif [[ "${PRODUCT}" == "systemd" ]]; then
    docker pull "${IMAGE_FILTER}:${SYSTEMD_NODE_TAG}"
    docker tag "${IMAGE_FILTER}:${SYSTEMD_NODE_TAG}" "${IMAGE_FILTER}:latest"
  fi
  IMAGE=$(docker image ls -q "${IMAGE_FILTER}" | head -n 1)
else
  if [[ -n "${COMMIT}" ]]; then
    IMAGE="${ORG}/${REPO}:${COMMIT}"
  elif [[ -n "${PR}" ]]; then
    IMAGE="${ORG}/${REPO}:${PR}"
  else
    IMAGE="${ORG}/${REPO}:${TAG}"
  fi

  if [[ "${PRODUCT}" == "rke2" ]] || [[ -n "${COMMIT}" ]] || [[ -n "${PR}" ]]; then
    NEEDS_BUILD=true
  fi

  if [[ -n "${NEEDS_BUILD}" ]]; then
    DOCKERFILE="${SCRIPTDIR}/Dockerfiles/${PRODUCT}-ubuntu"
    echo "Using dockerfile at ${DOCKERFILE}"
    docker buildx build --progress=plain --build-arg "TAG=${TAG}" --build-arg "COMMIT=${COMMIT}" --build-arg "PR=${PR}" --build-arg "TOKEN=${GITHUB_TOKEN}" -t ${IMAGE} - < ${DOCKERFILE} || exit 1
  else
    docker pull "${IMAGE}"
  fi
fi

if [[ -z "${IMAGE}" ]]; then
  echo "No image available for ${ORG}/${REPO}"
  exit 1
fi

if [[ "${TYPE}" == "agent" ]] || [[ "${ORDINAL}" -ne "1" ]]; then
  if [[ -z "${SUPERVISOR_PORT}" ]]; then
    SUPERVISOR_PORT="6443"
    if [[ $PRODUCT == "rke2" ]]; then
      SUPERVISOR_PORT="9345"
    fi
  fi
  if [[ "${ARGS[*]}" != *"--server"* ]] && [[ "${ARGS[*]}" != *"--cluster-init"* ]]; then
    SERVERID=$(docker ps --format={{.Names}} --filter=name=${PRODUCT}-server | sort | head -1)
    SERVER=$(docker inspect --format '{{ .NetworkSettings.IPAddress }}' ${SERVERID} 2>/dev/null)
    if [[ -n "${SERVER}" ]]; then
      ARGS+=( "--server=https://${SERVER}:${SUPERVISOR_PORT}" )
    fi
  fi
  if [[ "${ARGS[*]}" != *"--token"* ]] && [[ -n "${SERVER}" ]]; then
    TOKEN=$(docker exec ${SERVERID} cat /var/lib/rancher/${PRODUCT}/server/token 2>/dev/null)
    ARGS+=( "--token=${TOKEN}" )
  fi
fi

if [[ "${TYPE}" == "server" ]]; then
  ARGS+=( "--etcd-arg=unsafe-no-fsync=true" "--supervisor-metrics" "--embedded-registry")
elif [[ "$TYPE" == "node" ]]; then
  TYPE="/usr/lib/systemd/systemd"
  ARGS=("--unit=noop.target" "--show-status=true")
  VOLUME_ARGS="${VOLUME_ARGS} -v ${HOME}/registries.yaml:/etc/rancher/rke2/registries.yaml:ro"
  VOLUME_ARGS="${VOLUME_ARGS} -v ${HOME}/registries.yaml:/etc/rancher/k3s/registries.yaml:ro"
fi

if [[ -n "${VOLUME}" ]]; then
  VOLUME_ARGS="${VOLUME_ARGS} --mount type=volume,src=${NAME}-rancher,dst=/var/lib/rancher/${PRODUCT}"
  VOLUME_ARGS="${VOLUME_ARGS} --mount type=volume,src=${NAME}-etc,dst=/etc/rancher"
fi

if [[ -n "${HARDENED}" ]]; then
  ARGS+=( "--selinux=true"
          "--protect-kernel-defaults=true"
          "--kubelet-arg=streaming-connection-idle-timeout=5m"
          "--kubelet-arg=make-iptables-util-chains=true" )
  if [[ "${TYPE}" == "server" ]]; then
    touch "${HOME}/hardened-${PRODUCT}.yaml"
    VOLUME_ARGS="${VOLUME_ARGS} --mount type=bind,src=${HOME}/hardened-${PRODUCT}.yaml,dst=/var/lib/rancher/${PRODUCT}/server/manifests/hardened-${PRODUCT}.yaml"
    ARGS+=( "--secrets-encryption=true"
            "--kube-apiserver-arg=audit-log-path=/tmp/audit-log"
            "--kube-apiserver-arg=audit-log-maxage=30"
            "--kube-apiserver-arg=audit-log-maxbackup=10"
            "--kube-apiserver-arg=audit-log-maxsize=100"
            "--kube-apiserver-arg=request-timeout=300s"
            "--kube-apiserver-arg=service-account-lookup=true"
            "--kube-controller-manager-arg=terminated-pod-gc-threshold=10"
            "--kube-controller-manager-arg=use-service-account-credentials=true" )
  fi
fi

RESERVED_CPU="$(expr $(nproc) - 2)"
ARGS+=( "--kubelet-arg=system-reserved=cpu=${RESERVED_CPU}"
        "--kubelet-arg=image-gc-high-threshold=100"
        #"--node-name=${NAME}"
      )

if [[ -n "${ENTRYPOINT}" ]]; then
  ENTRYPOINT="--entrypoint=${ENTRYPOINT}"
  ARGS=()
  TYPE="-"
fi

ARGS+=( "$@" )

function get_kubeconfig() {
  count=0
  sleep 5
  mkdir -p ~/.kube &>/dev/null
  docker exec ${NAME} sh -c 'for MOUNT in /run /sys /var/lib/kubelet /run/cilium/cgroupv2; do mount --make-rshared $MOUNT; done' 2>/dev/null || true
  if [[ "${TYPE}" == "server" ]]; then
    while [[ "$count" -le 10 ]]; do
      let count++
      IP=$(docker inspect "${NAME}" --format='{{ .NetworkSettings.IPAddress }}' 2>/dev/null)
      if [[ -n "${IP}" ]]; then
        CONFIG=$(docker exec ${NAME} sed -Ee "s/(\[::1\]|127.0.0.1)/${IP}/" /etc/rancher/${PRODUCT}/${PRODUCT}.yaml 2>/dev/null)
        if [[ -n "${CONFIG}" ]]; then
          echo "${CONFIG}" > ~/.kube/${NAME}.yaml
          return
        fi
      fi
      sleep 0.5
    done
  fi
}

get_kubeconfig &


#  -e "${PRODUCT^^}_DATA_DIR=/var/lib/rancher/${PRODUCT}/custom-data-dir" \
#  -v "${HOME}/${PRODUCT}-config.yaml.d:/etc/rancher/${PRODUCT}/config.yaml.d" \
#  -e "RKE2_INJECT_CLUSTER_CONFIG=false" \
#  -e "CATTLE_NEW_SIGNED_CERT_EXPIRATION_DAYS=3650" \
touch ${HOME}/registries.yaml
mkdir -p ${HOME}/${PRODUCT}-kubelet.conf.d

set -x
exec docker run \
  ${DOCKER_ARGS:---rm -p 6443 -p 9345 --memory=4096m --sysctl=net.ipv6.conf.all.disable_ipv6=0} \
  ${DOCKER_EXTRA_ARGS:--it} \
  ${PRIVILEGED:---privileged} \
  ${ENTRYPOINT} \
  --name "${NAME}" \
  --hostname "${NAME}.example.com" \
  -v "/sys/fs/bpf:/sys/fs/bpf" \
  -v "/lib/modules:/lib/modules" \
  -v "/sys/fs/cgroup:/run/cilium/cgroupv2" \
  -v "/run/systemd:/run/systemd:ro" \
  -v "/var/run/docker.sock:/var/run/docker.sock" \
  -v "/var/lib/docker:/var/lib/docker" \
  -v "/var/lib/lxcfs/proc/cpuinfo:/proc/cpuinfo:rw" \
  -v "/var/lib/lxcfs/proc/diskstats:/proc/diskstats:rw" \
  -v "/var/lib/lxcfs/proc/meminfo:/proc/meminfo:rw" \
  -v "/var/lib/lxcfs/proc/stat:/proc/stat:rw" \
  -v "/var/lib/lxcfs/proc/swaps:/proc/swaps:rw" \
  -v "/var/lib/lxcfs/proc/uptime:/proc/uptime:rw" \
  -v "/var/lib/lxcfs/proc/slabinfo:/proc/slabinfo:rw" \
  -v "/var/lib/lxcfs/sys/devices/system/cpu:/sys/devices/system/cpu:rw" \
  -v "${HOME}/registries.yaml:/etc/rancher/${PRODUCT}/registries.yaml:ro" \
  -v "${HOME}/${PRODUCT}-kubelet.conf.d:/etc/kubelet.conf.d:ro" \
  -v "/etc/machine-id:/etc/machine-id:ro" \
  -e 'PS1=\[\033[01;32m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ ' \
  -e "GITHUB_TOKEN=${GITHUB_TOKEN}" \
  -e "CATTLE_TUNNEL_DATA_DEBUG=true" \
  -e "XCONTAINERD_LOG_LEVEL=trace" \
  -e "K3S_P2P_ENABLE_LATEST=true" \
  -e "K3S_P2P_ENABLE_DEBUG_WEB=true" \
  ${VOLUME_ARGS} \
  "${IMAGE}" \
  "${TYPE}" \
  "${ARGS[@]}"
