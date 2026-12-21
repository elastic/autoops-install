---
name: autoops-agent
description: >
  Install, upgrade, re-install, roll back and troubleshoot the AutoOps agent for a self-managed Elasticsearch cluster
  (Linux, Docker, Docker Compose, Kubernetes, Helm, ECK) with the scripts in the elastic/autoops-install repository.
  Use when the user wants to install the AutoOps agent, upgrade it to a newer version, move an old agent off
  AUTOOPS_TOKEN, add a memory limit, check why an agent sends no data, or undo an upgrade.
compatibility: >
  Needs a checkout of elastic/autoops-install and a shell on the machine that runs the agent (or kubectl access to its
  cluster). Agent 9.4.9+ or 9.5.6+ for the tokenless flow. Elasticsearch 7.17+. ECK operator 3.6.0+ for a secret
  without autoops-token.
metadata:
  author: opex-product
  version: 0.1.0
  visibility: internal
---

# AutoOps Agent

This skill operates the AutoOps agent on the customer's side: the collector that reads metrics from a self-managed
Elasticsearch cluster and sends them to AutoOps. It covers the agent only. Accepting the Cloud Connect terms and
creating the Cloud Connect key belong to the `cloud-connect-cluster` skill.

All commands are run from a checkout of this repository. Read the reference for the task at hand, not all of them:

| Task                                       | Reference                                                  |
| ------------------------------------------ | ---------------------------------------------------------- |
| First install                              | [references/install.md](references/install.md)             |
| Upgrade, re-install, roll back, token      | [references/upgrade.md](references/upgrade.md)             |
| No data, errors, connectivity              | [references/troubleshooting.md](references/troubleshooting.md) |

## Rules

1. **Never handle secret values.** Do not ask the user to paste the Cloud Connect key, an Elasticsearch API key or a
   password into the chat. Give the command with placeholders and let the user fill them in their own terminal. Refer
   to environment variables by name only.
2. **Find out what is installed before changing anything.** Ask which install method was used, or run
   `./upgrade/upgrade_autoops.sh --dry-run`, which detects Kubernetes, Docker and Podman installs and changes nothing.
3. **Dry run first.** Show the user the plan from `--dry-run` and get a yes before the real run. Do not pass `--yes`
   unless the user asked for an unattended run.
4. **One install method at a time.** Give only the command for the user's environment.
5. **Do not remove a working agent without saying so.** `--reinstall` on Linux and removing a Docker container replace
   the agent and have no automatic way back. Say this before the user runs them.
6. **Report what happened**, including the exit code when a script fails. Do not say an upgrade worked before checking
   the agent runs the new version.

## Which path

Ask once which install method is in use, then:

| Installed with            | Upgrade or change with                                                       |
| ------------------------- | ---------------------------------------------------------------------------- |
| Kubernetes manifest       | `./upgrade/upgrade_autoops.sh` (`--target k8s`)                              |
| Docker or Podman run      | `./upgrade/upgrade_autoops.sh` (`--target docker` or `podman`)               |
| Docker Compose            | Change the image tag in the compose file, then `docker compose up -d`        |
| Linux service             | `./linux/install_autoops.sh --version <version> --reinstall` plus all flags  |
| Helm chart                | `helm upgrade` with the new chart version                                    |
| ECK (`AutoOpsAgentPolicy`) | Change `spec.version` on the policy                                         |

The upgrade script stops with exit code 3 and says what to do when it finds a Helm, ECK or Linux install.

## The AutoOps token

Agent versions 9.4.9+, 9.5.6+ and 9.6+ authenticate with the Cloud Connect key
(`ELASTIC_CLOUD_CONNECTED_MODE_API_KEY`) and no longer read `AUTOOPS_TOKEN` or `AUTOOPS_TEMP_RESOURCE_ID`. New tokens
are not issued.

- Never add `--token`, `--temp-resource-id`, `autoops-token` or `temp-resource-id` to a new command.
- An old agent keeps working with its token until it is upgraded. The upgrade removes the two variables from the
  agent; see [references/upgrade.md](references/upgrade.md).
- Do not downgrade an agent that has no token to a version that needs one. The upgrade script refuses this.

## Verify

After any change, check the agent before reporting success:

- Kubernetes: `kubectl rollout status deployment/autoops-elastic-agent` and `kubectl logs deployment/autoops-elastic-agent --tail 50`
- Docker: `docker ps --filter name=autoops` and `docker logs --tail 50 <container>`
- Linux: `sudo systemctl status elastic-agent` and `journalctl -u elastic-agent -n 50`

Data appears in AutoOps a few minutes after the agent starts. If it does not, go to
[references/troubleshooting.md](references/troubleshooting.md).

## Examples

**"Upgrade my AutoOps agent"**: ask for the install method, run the dry run, show the plan, run the upgrade after a
yes, verify.

**"My agent still uses AUTOOPS_TOKEN"**: upgrade to 9.4.9 or later with the path for the install method. Confirm the
Cloud Connect key is already set on the agent, which the dry run shows by name.

**"The upgrade broke it"**: `./upgrade/upgrade_autoops.sh --rollback` for Kubernetes, Docker and Podman. For Linux
there is no rollback: re-run the installer with the previous `--version` and `--reinstall`.

**"The agent keeps restarting"**: read the last log lines, then the memory section of
[references/troubleshooting.md](references/troubleshooting.md).
