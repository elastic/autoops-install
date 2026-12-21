# Upgrade, re-install, roll back

## Kubernetes manifest, Docker, Podman

`upgrade/upgrade_autoops.sh` changes the version of an installed agent and keeps its credentials and settings.

```sh
./upgrade/upgrade_autoops.sh --version <version> --dry-run   # show the plan, change nothing
./upgrade/upgrade_autoops.sh --version <version>             # asks before changing
./upgrade/upgrade_autoops.sh --rollback                      # back to the version before the last upgrade
```

Without `--version` the script uses its default version. Useful options:

| Option               | Use it when                                                                              |
| -------------------- | ---------------------------------------------------------------------------------------- |
| `--target k8s`       | Auto-detection finds more than one install, or the wrong one. Also `docker`, `podman`     |
| `--namespace <ns>`   | The Deployment is not in the current namespace. `--all-namespaces` searches all of them   |
| `--container <name>` | More than one agent container runs on the host                                            |
| `--memory-limit 512Mi` | The agent has no memory limit. `GOMEMLIMIT` is set to 80% of it                         |
| `--no-defaults`      | Change the version only, add no recommended settings                                      |
| `--keep-unused-env`  | Keep `AUTOOPS_TOKEN` and `AUTOOPS_TEMP_RESOURCE_ID` on the agent, for a planned downgrade |
| `--reset-config`     | The agent runs its own `--config` file and should use the one inside the new image        |
| `--no-pull`          | Docker or Podman: the image is already on the host (air-gapped)                           |

What the plan tells the user, and what to point out:

- **Image now / next.** The version change.
- **Configuration.** An agent on the stock `otel_samples/autoops_es.yml` gets the new image's copy. An agent with its
  own configuration file keeps it and a warning is printed; it is not migrated. Offer `--reset-config`, or tell the
  user to update their file by hand.
- **Removed environment variables.** `AUTOOPS_TOKEN` and `AUTOOPS_TEMP_RESOURCE_ID`, when the new version does not
  read them. On Kubernetes only the Deployment entries are removed. The Secret keeps its keys, so a rollback works.
- **Recommended settings.** `GOMEMLIMIT`, when the agent has a memory limit and no `GOMEMLIMIT`.

If the new version does not become ready, the script restores the previous one and exits with 1.

| Exit code | Meaning                                                                                     |
| --------- | ------------------------------------------------------------------------------------------- |
| 0         | Upgraded, rolled back, dry run, or cancelled at the prompt                                  |
| 1         | Failed; the previous version was restored when possible                                     |
| 2         | Wrong usage, or a choice is needed (more than one install found)                            |
| 3         | A Helm, ECK or Linux install, or one that needs a change by hand. Nothing was changed       |
| 4         | No AutoOps agent install was found                                                          |
| 5         | Nothing to do: already on that version and no setting is missing                            |

Applying the manifest again (`kubectl apply -f k8s/autoops_agent_deployment.yaml`) also upgrades a manifest install,
but it resets changes the user made to the Deployment. Prefer the script.

## Docker Compose

Change the image tag in the compose file, remove `AUTOOPS_TOKEN` and `AUTOOPS_TEMP_RESOURCE_ID` from `environment`,
then run `docker compose up -d`. Compose recreates the container. To go back, restore the file and run it again. Do not
use the upgrade script on a Compose-managed container: the compose file would no longer match the container, and
Compose can undo the change on the next `up`.

## Linux service

The installer does not upgrade in place. Re-run it with the new version, all the original flags and `--reinstall`:

```sh
./linux/install_autoops.sh \
  --version <version> \
  --reinstall \
  --otel-endpoint "<otel-url>" \
  --ccm-api-key "<ccm-api-key>" \
  --es-endpoint "<es-url>" \
  --es-api-key "<es-api-key>"
```

Tell the user before they run it:

- `--reinstall` removes whatever Elastic Agent is on the machine, also one managed by Fleet or used for something
  other than AutoOps. Check with `sudo elastic-agent status` when unsure.
- Nothing is carried over. Every flag must be passed again. Leave out `--token` and `--temp-resource-id`.
- There is no automatic way back. To return to the old version, run the installer again with that `--version` and
  `--reinstall`; a version older than 9.4.9 needs its token.

Without `--reinstall` the installer stops with exit code 1 and changes nothing.

## Helm chart

```sh
helm upgrade elastic-agent elastic/elastic-agent --namespace autoops-agents --reuse-values --version <version>
```

Charts 9.4.9 and later ignore the old `autoOps.autoops_token` value. Roll back with `helm rollback elastic-agent --namespace autoops-agents`.

## ECK

Change `spec.version` on the `AutoOpsAgentPolicy`. The operator rolls the agents. Operator 3.6.0 or later is needed to
run without `autoops-token` in the configuration Secret.
