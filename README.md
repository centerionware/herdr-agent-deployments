# Herdr Container Manifests and Diagnostics

Kubernetes deployment manifests and troubleshooting scripts for the Herdr agent containers. This directory is maintained separately from the Clockrove application.

## Container manifests

- `codex/kube-deploy.yaml` deploys the Codex CLI container.
- `claude-code/kube-deploy.yaml` deploys the Claude Code container.
- `freebuff/kube-deploy.yaml` deploys the Freebuff container.

The manifests set `ndots:1` in `/etc/resolv.conf` before starting NetBird. They configure both Herdr and Herdr Core to use `/bin/zsh`, set Herdr's default working directory for new panes to `/workspace`, and mount the workspace claim at `/workspace`. Since Herdr Mobile's new-space folder picker is rooted at the account home and cannot navigate to its parent, bootstrap also creates `/home/agent/workspace` as a symlink to `/workspace`. This exposes the same mounted workspace inside the picker's home directory without mounting the claim a second time.

They expect the `kube-deploy.centerionware.app` CRD and the referenced Kubernetes secrets and storage claims to exist in the cluster.

## Diagnostics and host utilities

- `codex-cli-network-check.sh` gathers read-only DNS, route, firewall, HTTPS, NetBird, and Codex network diagnostics from a container.
- `cilium-ipv6.sh` checks and traces Cilium IPv6 egress from the K3s host. Its `allow-egress`, `remove-egress`, `apply`, and `restart-operator` modes change host or cluster state; inspect the script and run `check` or `trace` first.
- `test-ipv6-egress.sh` checks IPv6 addresses, the default route, and HTTPS egress from a host.

Run the scripts from their directory, for example:

```sh
./codex-cli-network-check.sh
sudo ./cilium-ipv6.sh trace
./test-ipv6-egress.sh
```

The host scripts rely on tools such as `kubectl`/K3s, Cilium CLI, `firewall-cmd`, `ip`, and `curl` depending on the selected mode. The Cilium script defaults to the `check` mode.

## License

These files are released under the MIT License. See [LICENSE](LICENSE).
