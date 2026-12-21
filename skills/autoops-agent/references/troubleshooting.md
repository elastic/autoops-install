# Troubleshooting

Work on the one problem the user reports. Start from the agent's last log lines.

## Connectivity check

`tools/check_connectivity.sh` tests the proxy settings, Elasticsearch, the Cloud Connect API and the OTel endpoint
from the machine it runs on. Run it on the agent's host. The user sets the variables in their own shell:

```sh
export AUTOOPS_ES_URL="<es-url>"
export AUTOOPS_ES_API_KEY="<es-api-key>"
export AUTOOPS_OTEL_URL="<otel-url>"
export ELASTIC_CLOUD_CONNECTED_MODE_API_KEY="<ccm-api-key>"
./tools/check_connectivity.sh
```

Other variables: `AUTOOPS_ES_USERNAME` and `AUTOOPS_ES_PASSWORD`, `AUTOOPS_ES_CA` (path to a CA file),
`ELASTIC_CLOUD_CONNECTED_MODE_API_URL`. Exit code 0 means all checks passed, 1 that one failed, 2 that one was skipped
(for example no `AUTOOPS_ES_URL`).

Setting `ELASTIC_CLOUD_CONNECTED_MODE_API_KEY` together with `AUTOOPS_ES_URL` registers the cluster with Elastic Cloud.
Say so before the user runs it against a cluster that should not be connected yet.

## Common problems

| What the user sees                                         | Likely cause and next step                                                                 |
| ---------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| 401 from the OTel endpoint after an upgrade                | The Cloud Connect key is missing or lacks permission. It needs an organization owner or the Cloud Connect admin role on the cluster |
| 401 on an old agent (before 9.4.9) after a change by hand  | `AUTOOPS_TOKEN` was removed while the old configuration still needs it. Upgrade the agent, or roll back |
| 401 or 403 from Elasticsearch                              | The Elasticsearch credentials are wrong or lack `monitor`, `read_ilm`, `read_slm`, and `monitor` plus `view_index_metadata` on the indices |
| `x509` or certificate errors                               | Elasticsearch uses a private CA. See the custom certificate page of the AutoOps docs       |
| Timeouts, no route                                         | Outbound 443 to Elastic Cloud is blocked, or a proxy is in the way. Run the connectivity check |
| The Linux installer says an agent is already installed     | Expected. See [upgrade.md](upgrade.md#linux-service)                                       |
| `kubectl create secret` says the Secret already exists     | The agent is already installed. See [upgrade.md](upgrade.md)                               |
| `docker run` says the container name is in use             | The agent is already installed. Use the upgrade script                                     |
| The upgrade script says "no install found" (exit code 4)   | Wrong kubectl context or namespace, or a Linux, Helm or ECK install. Try `--all-namespaces` or `--target` |
| ECK: "missing required key autoops-token"                  | Operator 3.5.0 or older. Upgrade the operator to 3.6.0 or later                            |

## Memory and restarts

- **OOMKilled, or a restart count that grows.** The agent reached its memory limit. Raise it with
  `./upgrade/upgrade_autoops.sh --memory-limit <size>`; `GOMEMLIMIT` follows at 80%.
- **Memory grows for days with no limit set.** Upgrade first: 9.5.8 fixes a leak in the Elasticsearch module's
  version check. For other release lines, check the release notes for that fix. Then set a memory limit.
- **Short gaps in the data.** Each restart loses the metrics of that moment. Check the restart count.

## What to collect before escalating

- The agent version and install method
- The last 100 log lines, with secret values removed
- The output of `./upgrade/upgrade_autoops.sh --dry-run` (it prints variable names only)
- The output of the connectivity check
