#!/usr/bin/env bash
set -x
DRIVER=kvm2
if [ "$(uname)" == "Darwin" ]; then
  DRIVER=hyperkit
elif [ "$(expr substr $(uname -s) 1 10)" == "MINGW64_NT" ]; then
  DRIVER=hyperv
fi
minikube start --driver=${DRIVER} --docker-opt="default-ulimit=nofile=102400:102400"

# minikube re-applies its default Cilium configuration on start, which removes the changes from `rebuild.sh`.
kubectl -n kube-system patch configmap cilium-config \
  --type merge \
  -p '{"data":{"enable-node-port":"true","kube-proxy-replacement":"true","devices":"eth+ br+","node-port-bind-protection":"false"}}'
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium --timeout=120s
sleep 10
helm upgrade monitoring --set hostname=$(minikube ip).nip.io monitoring
helm upgrade keycloak --set hostname=$(minikube ip).nip.io keycloak
./isup.sh
