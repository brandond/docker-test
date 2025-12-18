Dumb script for running k3s or rke2 in Docker. Also works for faking a basic standalone systemd-based node.

Run as:
* `k3s-test`
* `rke2-test`
* `systemd-test`

Example:
```bash
TAG=v1.34.3+k3s1 k3s-test server
```

Features:
* Saves kubeconfig to ~/.kube/NODENAME.yaml
* Retrieves token from first server and automatically joins agents or additional servers to the first node if possible

Requires:
* Docker
* A bunch of other stuff I've forggen about and you probably don't have installed

