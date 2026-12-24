# autoops-install

Install scripts to simplify the installation of AutoOps with your Self-Managed clusters.

# Kubernetes Installation

Instructions for the Kubernetes installation are provided by the AutoOps Installation Wizard. However, examples are shown below for posterity.

Use the `k8s/autoops_agent_deployment.yaml` deployment configuration to install a new agent in your Kubernetes cluster.

| Parameter | Optional | Description |
|-----------|----------|----------|
| `autoops-otel-endpoint` | No  | The URL where OTel data is delivered for AutoOps. |
| `ccm-api-key` | No  | The Elastic Cloud API Key that allows the cluster to be registered. |
| `ccm-api-url` | Yes | The Elastic Cloud endpoint that allows the cluster to be registered. |
| `autoops-es-url` | No | The Elasticsearch endpoint to fetch data from Elasticsearch. |
| `es-username` | Yes | The Elasticsearch username used to fetch data from Elasticsearch. Requires password. |
| `es-password` | Yes | The Elasticsearch password used to fetch data from Elasticsearch. Requires username. |
| `es-api-key` | Yes | The Elasticsearch API Key used to fetch data from Elasticsearch. Cannot be suppled with username or password. |

### Installation with Elasticsearch Basic Auth (Username / Password)

```sh
kubectl create secret generic autoops-secret \
  --from-literal=autoops-otel-url="<Provided by AutoOps installation wizard>" \
  --from-literal=cloud-connected-mode-api-key="<Provided by AutoOps installation wizard>" \
  --from-literal=cloud-connected-mode-api-url="<Provided by AutoOps installation wizard if needed>" \
  --from-literal=autoops-es-url="<your-es-url>" \
  --from-literal=es-username="<your-es-username>" \
  --from-literal=es-password="<your-es-password>" && \
kubectl apply -f https://raw.githubusercontent.com/elastic/autoops-install/main/k8s/autoops_agent_deployment.yaml
```

### Installation with Elasticsearch API Key

```sh
kubectl create secret generic autoops-secret \
  --from-literal=autoops-otel-url="<Provided by AutoOps installation wizard>" \
  --from-literal=cloud-connected-mode-api-key="<Provided by AutoOps installation wizard>" \
  --from-literal=cloud-connected-mode-api-url="<Provided by AutoOps installation wizard if needed>" \
  --from-literal=autoops-es-url="<your-es-url>" \
  --from-literal=es-api-key="<your-es-api-key>" && \
kubectl apply -f https://raw.githubusercontent.com/elastic/autoops-install/main/k8s/autoops_agent_deployment.yaml
```

### Upgrading or re-installing on Kubernetes

The commands above are for a first install. On a cluster that already has the agent, `kubectl create secret` fails because `autoops-secret` exists, and the manifest is then not applied. The running agent is not changed.

To move an existing agent to a newer version, either use [`upgrade/upgrade_autoops.sh`](#upgrading-an-installed-agent), which keeps your own changes to the Deployment, or apply the manifest alone:

```sh
kubectl apply -f https://raw.githubusercontent.com/elastic/autoops-install/main/k8s/autoops_agent_deployment.yaml
```

The existing Secret is kept and still works. Keys the new version does not read, such as `autoops-token` and `temp-resource-id`, are ignored.

### Memory on Kubernetes

The agent container sets `GOMEMLIMIT` itself when it starts: 80% of its memory limit. `GOMEMLIMIT` makes the agent free memory before it reaches the limit, so it is less likely to be `OOMKilled`. The start of the container log shows the value, for example `GOMEMLIMIT=409MiB (80% of the memory limit)`.

| Case | `GOMEMLIMIT` |
|------|--------------|
| The container has a memory limit (`resources.limits.memory`) | 80% of that limit. Change the limit and the next start follows it; there is no second value to edit. |
| The container has no memory limit (the default in the manifest) | 80% of the memory the node can allocate, because that is what Kubernetes reports as the limit. This keeps the agent from using all the memory of the node, but it does not keep it small. |
| You add a `GOMEMLIMIT` entry to the container's `env` | Your value is used as it is. |

The manifest sets no memory limit, because the right size depends on the number of indices and shards in the monitored cluster. To set one, edit `resources` in the manifest, or use [`upgrade/upgrade_autoops.sh --memory-limit`](#recommended-settings) on an installed agent. 512Mi is a starting point.

To do this, the manifest starts the container with its own `command`, which computes the value and then starts the agent the way the image does. If you replace the `command`, set `GOMEMLIMIT` under `env` yourself.

# Linux Installation

Copy or otherwise use the script located in `linux/install_autoops.sh`. This script uses the Elastic Agent's installer and to install it as a service and sets the CLI parameters as configuration for it.

Use the `install_autoops.sh` script in order to install a new agent on your Linux machine.

| Parameter | Optional | Description |
|-----------|----------|----------|
| `otel-endpoint` | No  | The URL where OTel data is delivered for AutoOps. |
| `ccm-api-key` | No  | The Elastic Cloud API Key that allows the cluster to be registered. |
| `ccm-api-url` | Yes | The Elastic Cloud endpoint that allows the cluster to be registered. |
| `es-endpoint` | No | The Elasticsearch endpoint to fetch data from Elasticsearch. |
| `es-username` | Yes | The Elasticsearch username used to fetch data from Elasticsearch. Requires password. |
| `es-password` | Yes | The Elasticsearch password used to fetch data from Elasticsearch. Requires username. |
| `es-api-key` | Yes | The Elasticsearch API Key used to fetch data from Elasticsearch. Cannot be suppled with username or password. |
| `version` | Yes | Allows the version of the Elastic Agent to be overridden. Has to be 9.1.4 or later. **Note**: does **not** need to match the Elastic Stack version and this should not be used unless requested. |
| `reinstall` | Yes | Replaces an Elastic Agent that is already installed. Takes no value. See [Upgrading or re-installing on Linux](#upgrading-or-re-installing-on-linux). |
| `memory-limit` | Yes | A memory limit for the agent service, for example `512Mi` or `1Gi`. Also sets `GOMEMLIMIT` to 80% of it. See [Memory on Linux](#memory-on-linux). |
| `gomemlimit` | Yes | A `GOMEMLIMIT` of your own, for example `400MiB`. It is used instead of the 80% value. |

### Installation with Elasticsearch Basic Auth (Username / Password)

```sh
./install_autoops.sh \
  --otel-endpoint "<Provided by AutoOps installation wizard>" \
  --ccm-api-key "<Provided by AutoOps installation wizard>" \
  --ccm-api-url "<Provided by AutoOps installation wizard if needed>" \
  --es-endpoint "<your-es-url>" \
  --es-username "<your-es-user>" \
  --es-password "<your-es-pass>"
```

### Installation with Elasticsearch API Key

```sh
./install_autoops.sh \
  --otel-endpoint "<Provided by AutoOps installation wizard>" \
  --ccm-api-key "<Provided by AutoOps installation wizard>" \
  --ccm-api-url "<Provided by AutoOps installation wizard if needed>" \
  --es-endpoint "<your-es-url>" \
  --es-api-key "<your-es-api-key>"
```

### Memory on Linux

By default the script sets no memory limit and no `GOMEMLIMIT`, because the right size depends on the number of indices and shards in the monitored cluster. Without a limit the agent can use the memory of the machine.

```sh
./install_autoops.sh \
  --memory-limit 512Mi \
  --otel-endpoint "<Provided by AutoOps installation wizard>" \
  --ccm-api-key "<Provided by AutoOps installation wizard>" \
  --es-endpoint "<your-es-url>" \
  --es-api-key "<your-es-api-key>"
```

| You pass | Memory limit (systemd `MemoryMax`) | `GOMEMLIMIT` |
|----------|------------------------------------|--------------|
| Nothing | Not set | Not set |
| `--memory-limit 512Mi` | 512Mi | `409MiB`, which is 80% of the limit |
| `--memory-limit 1Gi --gomemlimit 700MiB` | 1Gi | `700MiB`, as you set it |
| `--gomemlimit 400MiB` | Not set | `400MiB`, as you set it |

The environment variables `AUTOOPS_MEMORY_LIMIT` and `GOMEMLIMIT` do the same as the two options; an option wins over its variable. The limit is written to `/etc/systemd/system/elastic-agent.service.d/autoops-memory.conf` and `GOMEMLIMIT` to `autoops-env.conf` in the same directory. When the service uses more than the limit, systemd stops it and starts it again, which shows as a short gap in the data.

Do not set `GOMEMLIMIT` much lower than the agent needs: the agent then spends its CPU on freeing memory. `GOMEMLIMIT` also does not repair an agent whose memory grows without end; upgrade the agent for that.

### Upgrading or re-installing on Linux

When an Elastic Agent is already installed, `install_autoops.sh` stops and changes nothing. To move to a newer version, run the same command again with the new `--version` and add `--reinstall`:

```sh
./install_autoops.sh \
  --version "<new version>" \
  --reinstall \
  --otel-endpoint "<Provided by AutoOps installation wizard>" \
  --ccm-api-key "<Provided by AutoOps installation wizard>" \
  --es-endpoint "<your-es-url>" \
  --es-api-key "<your-es-api-key>"
```

`--reinstall` removes the installed agent and installs a fresh one. This includes the memory limit: without `--memory-limit` the new install has none. The new agent gets the configuration file of the new version, and the environment file is written again from the parameters you pass, so an old `AUTOOPS_TOKEN` is gone afterwards. Pass all your parameters again; nothing is carried over from the old install.

> **Warning**: `--reinstall` removes whatever Elastic Agent is installed on the machine, also one that is managed by Fleet or used for something other than AutoOps. There is no automatic way back to the previous version.

# Docker and Podman Installation

The `docker run` / `podman run` command comes from the AutoOps Installation Wizard and is not kept in this repository. The container sets no `GOMEMLIMIT` on its own. When you give it a memory limit, add `GOMEMLIMIT` at 80% of that limit to the same command, and change both together:

```sh
  --memory 512m \
  --env GOMEMLIMIT=409MiB \
```

For a container that is already running, `upgrade/upgrade_autoops.sh --memory-limit 512Mi` sets both, see [Recommended settings](#recommended-settings).

# Upgrading an installed agent

Use `upgrade/upgrade_autoops.sh` to move an installed agent to a newer version without reinstalling it. Your credentials and settings stay as they are. The agent version changes, and the [recommended memory settings](#recommended-settings) are added when they are missing.

| Install type | What the script does |
|--------------|----------------------|
| Kubernetes (`k8s/autoops_agent_deployment.yaml`) | Changes the image of the agent container and waits for the rollout. The manifest is not re-applied, so the Secret, your environment variables, your resources and volumes are untouched. |
| Docker / Podman | Recreates the container on the new image with the same environment, command, restart policy, memory and CPU limits, network, user, volumes, `--add-host` entries and published ports. The old container is kept as `<name>.autoops-backup`. |
| ECK (`AutoOpsAgentPolicy`) | Changes nothing. Prints the `kubectl patch` command that sets `spec.version`. |
| Helm | Changes nothing. Prints the `helm upgrade` command to use. |
| Linux service | Not supported yet. Re-run `linux/install_autoops.sh` with the new `--version` and `--reinstall`, see [Upgrading or re-installing on Linux](#upgrading-or-re-installing-on-linux). |

The script never prints secret values: environment variables are listed by name only.

### Usage

Start with a dry run. It finds the install and shows what would change, without changing anything:

```sh
./upgrade/upgrade_autoops.sh --dry-run
```

Then upgrade. The script asks for confirmation unless you pass `--yes`:

```sh
./upgrade/upgrade_autoops.sh --version 9.4.9
```

If the new version does not become ready (Kubernetes) or does not stay up (Docker / Podman), the previous version is restored automatically. To go back yourself after a successful upgrade:

```sh
./upgrade/upgrade_autoops.sh --rollback
```

### Recommended settings

An upgrade also brings in the recommended memory settings when they are missing. The dry run lists exactly what would be added.

| Setting | What the script does |
|---------|----------------------|
| `GOMEMLIMIT` | Added at 80% of the agent's memory limit when the agent has a memory limit and no `GOMEMLIMIT`. A `GOMEMLIMIT` you set yourself is never changed, with one exception: when you pass `--memory-limit` and the current `GOMEMLIMIT` is exactly 80% of the old limit, it is moved to 80% of the new limit, so a value from an earlier run does not stay far below or above the new limit. |
| Memory limit | Not set on its own, because the right size depends on the monitored cluster. Pass `--memory-limit <size>` (for example `512Mi`) to set it; `GOMEMLIMIT` then follows it. On Kubernetes the memory request is set to the same value. |
| Scrape periods, send queue | Not changed by the script. They are part of the configuration inside the agent image, so the new version brings its own. A configuration you mounted yourself is left as it is. |

These settings are also applied when the agent is already on the requested version, so you can run the script only to add them. Use `--no-defaults` to change the version and nothing else.

```sh
# Set a 512Mi memory limit and the matching GOMEMLIMIT while upgrading
./upgrade/upgrade_autoops.sh --version 9.4.9 --memory-limit 512Mi
```

A memory limit makes the container runtime restart the agent when it uses more than the limit, which shows as a short gap in the data. `GOMEMLIMIT` makes that less likely, because the agent frees memory before reaching the limit.

### Parameters

| Parameter | Applies to | Description |
|-----------|------------|-------------|
| `--version` | All | The version to upgrade to. Defaults to the version this repository installs. |
| `--target` | All | `auto` (default), `k8s`, `docker` or `podman`. Use it when more than one install is found. |
| `--dry-run` | All | Show the plan and exit. |
| `--rollback` | All | Go back to the version that ran before the last upgrade. |
| `--yes` | All | Do not ask for confirmation. Required when there is no terminal. |
| `--allow-downgrade` | All | Allow `--version` to be older than the installed version. |
| `--no-defaults` | All | Change the version only; do not add recommended settings. |
| `--memory-limit` | Kubernetes, Docker / Podman | Set this memory limit on the agent, for example `512Mi` or `1Gi`. |
| `--keep-unused-env` | Kubernetes, Docker / Podman | Keep `AUTOOPS_TOKEN` and `AUTOOPS_TEMP_RESOURCE_ID` on the agent even when the new version no longer reads them. |
| `--reset-config` | Kubernetes, Docker / Podman | The agent runs a configuration file of your own: switch it to the one inside the new image (`otel_samples/autoops_es.yml`). |
| `--namespace`, `--all-namespaces` | Kubernetes | Where to look for the Deployment. Defaults to the current namespace. |
| `--context` | Kubernetes | The `kubectl` context to use. |
| `--deployment` | Kubernetes | The Deployment name, if it is not `autoops-elastic-agent`. |
| `--k8s-container` | Kubernetes | The container name, if it cannot be detected. |
| `--timeout` | Kubernetes | Seconds to wait for the rollout. Defaults to `300`. |
| `--container` | Docker / Podman | The container name, if it cannot be detected. |
| `--no-pull` | Docker / Podman | Do not pull the new image, for hosts where it was loaded by hand. |
| `--settle-seconds` | Docker / Podman | Seconds the new container must stay up. Defaults to `20`. |

### Checks before the upgrade

Some versions changed the agent's own configuration (`otel_samples/autoops_es*.yml`). An install that keeps its old settings would break on them, so the script checks two things before it changes anything. `--dry-run` runs the same checks. An install that uses its own configuration file is not checked.

| What changed | Since | What the script does |
|--------------|-------|----------------------|
| The exporter `otlphttp` was renamed to `otlp_http`. An agent started with `--set exporters::otlphttp::...` does not start on the new version. | `9.3.2` | Docker / Podman: renames the option in the command of the new container, and says so in the plan. Kubernetes: stops with exit code `3` and tells you what to edit, because the image and the arguments must change together. |
| The agent authenticates with `ELASTIC_CLOUD_CONNECTED_MODE_API_KEY` instead of `AUTOOPS_TOKEN`. Without the variable the agent starts, but cannot send data. | `9.4.9` (9.4), `9.5.6` | Stops with exit code `3` when the variable is not set. The script does not add variables. On Kubernetes, variables that come from `envFrom` are not checked. |

### The AutoOps token and the configuration file

AutoOps no longer uses the AutoOps token. From `9.4.9` (9.4) and `9.5.6` the agent authenticates with `ELASTIC_CLOUD_CONNECTED_MODE_API_KEY`, and its configuration does not read `AUTOOPS_TOKEN` or `AUTOOPS_TEMP_RESOURCE_ID` any more. New tokens are no longer issued.

| Case | What the script does |
|------|----------------------|
| The agent runs the configuration inside the image (`--config otel_samples/autoops_es.yml`) | The new image brings the new configuration, so nothing has to be copied. When the new version uses the API key, `AUTOOPS_TOKEN` and `AUTOOPS_TEMP_RESOURCE_ID` are removed from the agent. The plan lists them by name. Use `--keep-unused-env` to keep them. |
| The agent runs a configuration file of your own | The file is kept as it is and is **not** updated; the plan says so. A copy of an older version still sends the token, so the two variables are kept. Use `--reset-config` to switch to the configuration inside the image; settings you made in your file are then not carried over. |
| The agent is already on the requested version and still has the two variables | They are removed, so you can run the script only to clean up. |
| A downgrade from an API key version to a token version, on an agent that has no `AUTOOPS_TOKEN` | Stops with exit code `3`: that version could not send data, and a new token cannot be issued. |

A rollback brings the removed variables back: the backup container, or the previous Deployment revision, still has them. On Kubernetes the script removes the variables from the container only. Their values stay in the Secret they came from; remove those keys yourself once you no longer need to roll back.

### Exit Codes

| Code | Description |
|------|-------------|
| `0` | Upgraded or rolled back. Also a dry run, or an upgrade you cancelled at the prompt |
| `1` | The upgrade failed; the previous version was restored when possible |
| `2` | Wrong usage, or a choice is needed (for example, more than one install was found) |
| `3` | An install was found that the script does not upgrade (ECK, Helm, Linux service), or that needs a change by hand first. Nothing was changed |
| `4` | No AutoOps agent install was found |
| `5` | Nothing to do: the agent is already on the requested version and no recommended setting is missing. Nothing was changed |

### Limits

- Docker / Podman options other than the ones listed above (for example `--cap-add`, `--log-driver` or labels) are not carried over. A container started with a custom `--entrypoint` is not upgraded. Check the command shown by `--dry-run` against your original one.
- Environment variable values that span several lines are not supported.
- Only one backup container is kept; a new upgrade replaces it.

# Agent skill

`skills/autoops-agent` is a skill for AI assistants. It tells an assistant how to install, upgrade, re-install, roll back and troubleshoot the AutoOps agent with the scripts in this repository, without handling secret values. Point your assistant at `skills/autoops-agent/SKILL.md`; it reads the files under `references/` as needed.

The skill covers the agent only. Connecting the cluster in Elastic Cloud (terms, Cloud Connect key) is the `cloud-connect-cluster` skill.

# Diagnostic Tools

## Connectivity Check

The `tools/check_connectivity.sh` script verifies network connectivity and configuration before or after installation. It checks:

1. **Proxy Configuration** - Detects if HTTP_PROXY, HTTPS_PROXY, NO_PROXY, or other proxy variables are set
2. **Elasticsearch** - Tests connectivity to your Elasticsearch cluster with authentication
3. **Cloud API Connectivity** - Tests connectivity to the Elastic Cloud Connected Mode API
4. **OTel Endpoint** - Tests connectivity to the OpenTelemetry endpoint

### Usage

```sh
./tools/check_connectivity.sh
```

### Environment Variables

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `AUTOOPS_ES_URL` | No | (skipped if unset) | Elasticsearch URL |
| `AUTOOPS_ES_USERNAME` | No | - | Elasticsearch username (for Basic auth) |
| `AUTOOPS_ES_PASSWORD` | No | - | Elasticsearch password (for Basic auth) |
| `AUTOOPS_ES_API_KEY` | No | - | Elasticsearch API key (for ApiKey auth) |
| `AUTOOPS_ES_CA` | No | - | Path to CA certificate file |
| `AUTOOPS_OTEL_URL` | No | `https://otel-auto-ops.ap-northeast-1.aws.svc.elastic.cloud` | OTel endpoint URL |
| `ELASTIC_CLOUD_CONNECTED_MODE_API_URL` | No | `https://api.elastic-cloud.com` | Cloud API URL |
| `ELASTIC_CLOUD_CONNECTED_MODE_API_KEY` | No | - | Cloud API key; sent as `Authorization: ApiKey` to the OTel endpoint and, when set alongside `AUTOOPS_ES_URL`, used to register the cluster with Elastic Cloud |

### Example with Elasticsearch

```sh
AUTOOPS_ES_URL="https://localhost:9200" \
AUTOOPS_ES_API_KEY="your-api-key" \
./tools/check_connectivity.sh
```

### Exit Codes

| Code | Description |
|------|-------------|
| `0` | All checks passed |
| `1` | One or more checks failed |
| `2` | One or more checks were skipped (e.g. `AUTOOPS_ES_URL` not set) |
