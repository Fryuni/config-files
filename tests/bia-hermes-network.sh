#!/usr/bin/env bash
# Run as root with iproute2, awk, util-linux, nftables and ping in PATH.
set -euo pipefail
if [[ ${1:-} != isolated ]]; then
  exec unshare --net bash "$0" isolated
fi

echo 1 >/proc/sys/net/ipv4/ip_forward
for pair in bia-hermes:1 enp0s31f6:2 tailscale0:3 docker0:4; do
  dev=${pair%:*}
  n=${pair#*:}
  unshare --net sleep 60 &
  pid=$!
  pids[$n]=$pid
  trap 'kill "${pids[@]}"' EXIT
  while [[ /proc/$pid/ns/net -ef /proc/self/ns/net ]]; do sleep 0.01; done
  ip link add "$dev" type veth peer name eth0 netns "$pid"
  ip addr add "10.0.$n.1/24" dev "$dev"
  ip link set "$dev" up
  nsenter -t "$pid" -n ip addr add "10.0.$n.2/24" dev eth0
  nsenter -t "$pid" -n ip link set eth0 up
  nsenter -t "$pid" -n ip route add default via "10.0.$n.1"
done

for pair in 2:1.1.1.1 2:100.100.100.100 3:8.8.8.8; do
  n=${pair%:*}
  addr=${pair#*:}
  nsenter -t "${pids[$n]}" -n ip addr add "$addr/32" dev eth0
  ip route add "$addr/32" via "10.0.$n.2"
done

probe() {
  nsenter -t "${pids[$1]}" -n ping -q -c 1 -W 1 "$2" >/dev/null
}

# A blocked reply can hide a delivered request. Count requests at the receiver.
echo_requests() {
  nsenter -t "${pids[$1]}" -n nstat -az IcmpInEchos | awk '$1 == "IcmpInEchos" {print $2}'
}

# Check reachability before filtering so a broken test route cannot pass.
blocked=(10.0.1.1 10.0.4.2 100.100.100.100 8.8.8.8)
for addr in "${blocked[@]}"; do
  probe 1 "$addr"
done
probe 4 10.0.1.2
[[ $(echo_requests 1) == 1 && $(echo_requests 4) == 1 ]]

nft -f "$(dirname "$0")/../servers/loem/bia-hermes.nft"
probe 1 1.1.1.1
for addr in "${blocked[@]}"; do
  if probe 1 "$addr"; then echo "Unexpected access to $addr" >&2; exit 1; fi
done
probe 4 10.0.1.2 || [[ $? == 1 ]]
[[ $(echo_requests 1) == 1 ]] || { echo "Unexpected inbound request" >&2; exit 1; }
[[ $(echo_requests 4) == 1 ]] || { echo "Unexpected request to Docker peer" >&2; exit 1; }
ping -q -c 1 -W 1 10.0.1.2 >/dev/null
