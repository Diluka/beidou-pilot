#!/bin/bash
set -euo pipefail

fail() { echo "$1" >&2; exit 2; }
[[ ${1:-} == --isolated-dev && ($# == 3 || $# == 7) ]] ||
    fail '用法：bash tools/coop-drill/run.sh --isolated-dev dev/A dev/B [AX AY BX BY]'
shift
[[ $1 != "$2" ]] || fail '请指定两个不同的演练角色。'
for role in "$1" "$2"; do
    [[ $role =~ ^dev/[[:alnum:]][[:alnum:]_.-]*$ ]] || fail '只接受 dev/角色。'
done
: "${BEIDOU_REPOSITORY_ROOT:?请指定本次独立检出的绝对路径}"
: "${BEIDOU_COOP_PREFIX:?请指定本次独立协作网络前缀}"
: "${BEIDOU_COOP_DEV_NET:?请指定本次独立协作子网前三段}"
[[ $BEIDOU_COOP_PREFIX =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ && $BEIDOU_COOP_PREFIX != beidou-coop &&
    $BEIDOU_COOP_DEV_NET =~ ^10\.[0-9]{1,3}\.[0-9]{1,3}$ && $BEIDOU_COOP_DEV_NET != 10.251.24[01] ]] ||
    fail '不能在默认协作网络或默认网段运行。'
root=$BEIDOU_REPOSITORY_ROOT
[[ $root == /* && $(realpath "$root") == "$root" ]] || fail '需要独立检出的真实绝对路径。'
web=$(realpath "$(dirname "$0")/../../web")
network=$BEIDOU_COOP_PREFIX-dev
mounts=()
for path in lib test/drill node_modules package.json; do
    mounts+=(--mount "type=bind,src=$web/$path,dst=/web/$path,readonly")
done
containers=()
for role in "$1" "$2"; do
    binding=private/coop-bindings/$role
    workspace=private/workbenches/$role
    containers+=("$(jq -er '.containerId' "$root/$binding/registration.json")")
    # Mount the parent directories so atomic replacement and revocation remain visible.
    for path in "$binding" "$workspace/runtime/default" "$workspace/bot"; do
        [[ $(realpath "$root/$path") == "$root/$path" ]] || fail '不接受重定向的角色目录。'
        mounts+=(--mount "type=bind,src=$root/$path,dst=/drill/$path,readonly")
    done
    mounts+=(--tmpfs "/drill/$binding/client:ro")
done
docker network inspect "$network" | jq -e --arg net "$BEIDOU_COOP_DEV_NET" --arg a "${containers[0]}" --arg b "${containers[1]}" '
    .[0] | .Internal and .Driver == "bridge" and .Labels["com.docker.compose.network"] == "coop-dev"
    and (.IPAM.Config | length == 1) and .IPAM.Config[0].Subnet == ($net + ".0/24")
    and $a != $b and (.Containers | keys) == ([$a, $b] | sort)' >/dev/null ||
    fail '需要仅连接本次两个角色的独立 dev 内网，请先核对网络与实例。'
exec docker run --rm --read-only --pull never --network "$network" --ip "$BEIDOU_COOP_DEV_NET.2" \
    --user "$(id -u):$(id -g)" --env BEIDOU_COOP_DEV_NET "${mounts[@]}" \
    --workdir /web node:24-alpine \
    node test/drill/serve.ts --isolated-dev "$@"
