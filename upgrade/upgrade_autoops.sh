#!/bin/bash
#
# Copyright Elasticsearch B.V. and/or licensed to Elasticsearch B.V. under one
# or more contributor license agreements. Licensed under the Elastic License
# 2.0; you may not use this file except in compliance with the Elastic License
# 2.0.
#

# Upgrades an installed AutoOps agent in place, keeping its credentials and
# settings. Supported install types:
#
#   - Kubernetes Deployment created from k8s/autoops_agent_deployment.yaml
#   - Docker / Podman container
#
# Helm, ECK and Linux service installs are detected, and the script prints what
# to do for them without changing anything.
#
# Usage examples:
#   ./upgrade_autoops.sh --dry-run
#   ./upgrade_autoops.sh --version 9.4.9
#   ./upgrade_autoops.sh --target k8s --namespace monitoring --yes
#   ./upgrade_autoops.sh --target docker --container autoops-agent --rollback
#
# The script never prints secret values. Environment variables are shown by
# name only.
#
# Besides the version, an upgrade brings in the recommended memory settings when
# they are missing (see "Recommended defaults" below). --no-defaults turns that off.

set -uo pipefail

# ---------------------------
# Configurable defaults
# ---------------------------
DEFAULT_VERSION="9.4.9"
DEFAULT_K8S_DEPLOYMENT="autoops-elastic-agent"
BACKUP_SUFFIX=".autoops-backup"

VERSION="$DEFAULT_VERSION"
TARGET="auto"          # auto | k8s | docker | podman
DRY_RUN=false
ROLLBACK=false
ASSUME_YES=false
ALLOW_DOWNGRADE=false
PULL=true
APPLY_DEFAULTS=true    # bring in the recommended settings that are missing
KEEP_UNUSED_ENV=false  # keep variables the new version no longer reads
RESET_CONFIG=false     # switch from your own configuration file to the image's
MEMORY_LIMIT=""        # set by --memory-limit, for example 512Mi
GOMEMLIMIT_PERCENT=80  # GOMEMLIMIT as a share of the memory limit
TIMEOUT_SECONDS=300    # k8s rollout timeout
SETTLE_SECONDS=20      # how long a new container must stay up

K8S_NAMESPACE=""
K8S_ALL_NAMESPACES=false
K8S_CONTEXT=""
K8S_DEPLOYMENT=""
K8S_CONTAINER=""

CONTAINER=""

# Exit codes
EXIT_OK=0
EXIT_FAILED=1
EXIT_USAGE=2
EXIT_MANUAL=3          # an install was found, but this script does not upgrade it as it is
EXIT_NOT_FOUND=4
EXIT_NOTHING_TO_DO=5   # already on the requested version, with no settings to add

# ---------------------------
# Helpers
# ---------------------------
log()  { echo "$*"; }
warn() { echo "Warning: $*" >&2; }
err()  { echo "Error: $*" >&2; }

usage() {
  cat <<EOF
Usage: $0 [options]

Upgrades an installed AutoOps agent in place, keeping credentials and settings.

General:
  --version <x.y.z>       Version to upgrade to (default: ${DEFAULT_VERSION})
  --target <type>         auto | k8s | docker | podman (default: auto)
  --dry-run               Show what would change and exit. Changes nothing.
  --rollback              Go back to the version that ran before the last upgrade
  --yes                   Do not ask for confirmation
  --allow-downgrade       Allow --version to be older than the installed version
  --no-defaults           Change the version only; do not add recommended settings
  --memory-limit <size>   Set this memory limit on the agent, for example 512Mi or 1Gi.
                          GOMEMLIMIT is then set to ${GOMEMLIMIT_PERCENT}% of it, unless you set one yourself.
  --keep-unused-env       Keep AUTOOPS_TOKEN and AUTOOPS_TEMP_RESOURCE_ID on the agent even
                          when the new version no longer reads them
  --reset-config          The agent runs a configuration file of your own: switch it to the
                          one inside the new image (otel_samples/autoops_es.yml)
  -h, --help              Show this help

Kubernetes:
  --namespace <ns>        Namespace of the agent Deployment (default: current namespace)
  --all-namespaces        Look for the agent Deployment in every namespace
  --context <name>        kubectl context to use
  --deployment <name>     Deployment name (default: ${DEFAULT_K8S_DEPLOYMENT}, or detected)
  --k8s-container <name>  Container name inside the Deployment (default: detected)
  --timeout <seconds>     How long to wait for the rollout (default: ${TIMEOUT_SECONDS})

Docker / Podman:
  --container <name>      Container name or ID (default: detected)
  --no-pull               Do not pull the new image (it is already on this host)
  --settle-seconds <n>    How long the new container must stay up (default: ${SETTLE_SECONDS})

Exit codes:
  0  upgraded or rolled back (also: dry run, or cancelled at the prompt)
  1  the upgrade failed (the previous version was restored when possible)
  2  wrong usage
  3  an install was found that this script does not upgrade (Helm, ECK, Linux service),
     or that needs a change by hand first (the script says which)
  4  no AutoOps agent install was found
  5  nothing to do: the agent is already on the requested version and no
     recommended setting is missing
EOF
}

need_value() {
  if [[ $# -lt 2 || -z "${2:-}" ]]; then
    err "$1 requires a value"
    exit "$EXIT_USAGE"
  fi
}

# split_image <image ref>: sets IMG_REPO and IMG_TAG (empty when there is no tag).
split_image() {
  local ref="$1" last
  ref="${ref%%@*}" # drop a digest, if any
  last="${ref##*/}"
  if [[ "$last" == *:* ]]; then
    IMG_REPO="${ref%:*}"
    IMG_TAG="${last##*:}"
  else
    IMG_REPO="$ref"
    IMG_TAG=""
  fi
}

# version_lt <a> <b>: true when a is older than b.
version_lt() {
  [[ "$1" != "$2" ]] && [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" == "$1" ]]
}

# version_ge <a> <b>: true when a is b or newer.
version_ge() {
  ! version_lt "$1" "$2"
}

# The agent's own configuration (otel_samples/autoops_es*.yml) changed between
# versions in two ways that break an install whose settings are kept as they are.

# exporter_name <version>: the name of the exporter that sends to AutoOps.
# It was renamed from otlphttp to otlp_http in 9.3.2 (elastic/elastic-agent#13094).
exporter_name() {
  if version_ge "${1%-SNAPSHOT}" "9.3.2"; then
    echo "otlp_http"
  else
    echo "otlphttp"
  fi
}

# needs_api_key <version>: true when that version authenticates to AutoOps with
# ELASTIC_CLOUD_CONNECTED_MODE_API_KEY: 9.4.9 and later 9.4 versions, and 9.5.6
# and later (elastic/elastic-agent#17100).
needs_api_key() {
  local v="${1%-SNAPSHOT}"
  if version_ge "$v" "9.5.6"; then
    return 0
  fi
  version_ge "$v" "9.4.9" && version_lt "$v" "9.5.0"
}

API_KEY_VAR="ELASTIC_CLOUD_CONNECTED_MODE_API_KEY"
TOKEN_VAR="AUTOOPS_TOKEN"
STOCK_CONFIG="otel_samples/autoops_es"
STOCK_CONFIG_FILE="otel_samples/autoops_es.yml"

# Variables that only the token-based configuration reads. A version that
# authenticates with the API key ignores them, so an upgrade to one removes them.
UNUSED_VARS=("$TOKEN_VAR" "AUTOOPS_TEMP_RESOURCE_ID")

# config_arg <argument>...: prints the file given with the first --config.
config_arg() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --config) [[ $# -ge 2 ]] && echo "$2"; return 0;;
      --config=*) echo "${1#--config=}"; return 0;;
    esac
    shift
  done
}

# json_string <text>: prints the text as a JSON string.
json_string() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '"%s"' "$s"
}

# print_config_plan <state> <file> [old file]: the plan line about the configuration.
#   state: image (the image's own), reset (switched to it), own (your file), default (no --config)
print_config_plan() {
  case "$1" in
    image)
      log "  Configuration: the one inside the image (${2}). Version ${VERSION} brings its own copy." ;;
    reset)
      log "  Configuration: switched from your file (${3}) to the one inside the image (${2})."
      log "    Settings you made in your file are not carried over." ;;
    own)
      log "  Configuration: your own file (${2}), kept as it is. The upgrade does not update it."
      if needs_api_key "$VERSION"; then
        log "    A copy of an older version still sends 'AutoOpsToken' and the ${TOKEN_VAR} fields,"
        log "    so ${UNUSED_VARS[*]} are kept for it."
        log "    Use --reset-config to switch to the configuration inside the image."
      fi ;;
    *)
      log "  Configuration: the image's default command." ;;
  esac
}

# quantity_to_bytes <size>: prints a memory size such as 400Mi, 1Gi, 512M or
# 1073741824 in bytes. Fails for forms it does not know (for example 1.5Gi).
quantity_to_bytes() {
  local number unit
  if [[ ! "$1" =~ ^([0-9]+)(Ki|Mi|Gi|Ti|k|M|G|T)?$ ]]; then
    return 1
  fi
  number="${BASH_REMATCH[1]}"
  unit="${BASH_REMATCH[2]}"
  case "$unit" in
    "") echo "$number" ;;
    Ki) echo $((number * 1024)) ;;
    Mi) echo $((number * 1024 * 1024)) ;;
    Gi) echo $((number * 1024 * 1024 * 1024)) ;;
    Ti) echo $((number * 1024 * 1024 * 1024 * 1024)) ;;
    k)  echo $((number * 1000)) ;;
    M)  echo $((number * 1000 * 1000)) ;;
    G)  echo $((number * 1000 * 1000 * 1000)) ;;
    T)  echo $((number * 1000 * 1000 * 1000 * 1000)) ;;
  esac
}

# gomemlimit_for <bytes>: prints the GOMEMLIMIT value for a memory limit.
gomemlimit_for() {
  echo "$(($1 * GOMEMLIMIT_PERCENT / 100 / 1024 / 1024))MiB"
}

SAME_VERSION=false

# check_version_change <current tag>: sets SAME_VERSION, and exits when the
# change is a downgrade that was not asked for.
check_version_change() {
  local current="$1"
  SAME_VERSION=false
  if [[ -z "$current" ]]; then
    warn "The installed image has no version tag, so the installed version is unknown."
    return 0
  fi
  if [[ "$current" == "$VERSION" ]]; then
    SAME_VERSION=true
    return 0
  fi
  if version_lt "$VERSION" "$current" && [[ "$ALLOW_DOWNGRADE" == false ]]; then
    err "Version ${VERSION} is older than the installed version ${current}. Use --allow-downgrade to do this anyway."
    exit "$EXIT_USAGE"
  fi
}

confirm() {
  local answer
  if [[ "$ASSUME_YES" == true ]]; then
    return 0
  fi
  if [[ ! -t 0 ]]; then
    err "Confirmation is needed, but there is no terminal to ask on. Re-run with --yes to proceed."
    exit "$EXIT_USAGE"
  fi
  read -r -p "$1 [y/N] " answer
  case "$answer" in
    y|Y|yes|YES) return 0 ;;
    *) log "Cancelled. Nothing was changed."; exit "$EXIT_OK" ;;
  esac
}

# ---------------------------
# Parse args
# ---------------------------
while [[ "$#" -gt 0 ]]; do
  case $1 in
    --version) need_value "$@"; VERSION="$2"; shift 2;;
    --target) need_value "$@"; TARGET="$2"; shift 2;;
    --dry-run) DRY_RUN=true; shift;;
    --rollback) ROLLBACK=true; shift;;
    --yes|-y) ASSUME_YES=true; shift;;
    --allow-downgrade) ALLOW_DOWNGRADE=true; shift;;
    --namespace|-n) need_value "$@"; K8S_NAMESPACE="$2"; shift 2;;
    --all-namespaces) K8S_ALL_NAMESPACES=true; shift;;
    --context) need_value "$@"; K8S_CONTEXT="$2"; shift 2;;
    --deployment) need_value "$@"; K8S_DEPLOYMENT="$2"; shift 2;;
    --k8s-container) need_value "$@"; K8S_CONTAINER="$2"; shift 2;;
    --timeout) need_value "$@"; TIMEOUT_SECONDS="$2"; shift 2;;
    --container) need_value "$@"; CONTAINER="$2"; shift 2;;
    --no-pull) PULL=false; shift;;
    --no-defaults) APPLY_DEFAULTS=false; shift;;
    --keep-unused-env) KEEP_UNUSED_ENV=true; shift;;
    --reset-config) RESET_CONFIG=true; shift;;
    --memory-limit) need_value "$@"; MEMORY_LIMIT="$2"; shift 2;;
    --settle-seconds) need_value "$@"; SETTLE_SECONDS="$2"; shift 2;;
    -h|--help) usage; exit "$EXIT_OK";;
    *) err "Unknown parameter: $1"; usage >&2; exit "$EXIT_USAGE";;
  esac
done

# ---------------------------
# Validate inputs
# ---------------------------
case "$TARGET" in
  auto|k8s|docker|podman) ;;
  *) err "--target must be one of: auto, k8s, docker, podman"; exit "$EXIT_USAGE";;
esac

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-SNAPSHOT)?$ ]]; then
  err "--version must look like 9.4.9 (got '${VERSION}')"
  exit "$EXIT_USAGE"
fi

if [[ ! "$TIMEOUT_SECONDS" =~ ^[0-9]+$ || ! "$SETTLE_SECONDS" =~ ^[0-9]+$ ]]; then
  err "--timeout and --settle-seconds must be whole numbers of seconds"
  exit "$EXIT_USAGE"
fi

if [[ -n "$MEMORY_LIMIT" && ! "$MEMORY_LIMIT" =~ ^[1-9][0-9]*(Mi|Gi)$ ]]; then
  err "--memory-limit must look like 512Mi or 1Gi (got '${MEMORY_LIMIT}')"
  exit "$EXIT_USAGE"
fi

if [[ -n "$MEMORY_LIMIT" && "$APPLY_DEFAULTS" == false ]]; then
  err "--memory-limit cannot be combined with --no-defaults"
  exit "$EXIT_USAGE"
fi

if [[ -n "$MEMORY_LIMIT" && "$ROLLBACK" == true ]]; then
  err "--memory-limit cannot be combined with --rollback"
  exit "$EXIT_USAGE"
fi

if [[ "$RESET_CONFIG" == true && "$ROLLBACK" == true ]]; then
  err "--reset-config cannot be combined with --rollback"
  exit "$EXIT_USAGE"
fi

if [[ -n "$K8S_NAMESPACE" && "$K8S_ALL_NAMESPACES" == true ]]; then
  err "--namespace cannot be combined with --all-namespaces"
  exit "$EXIT_USAGE"
fi

# ---------------------------
# Recommended defaults
# ---------------------------
# What an upgrade adds when it is missing:
#
#   GOMEMLIMIT   80% of the agent's memory limit, so the Go runtime collects
#                garbage before the limit is reached. Never changed when you
#                set one yourself.
#
# What it does not add on its own:
#
#   Memory limit   The right size depends on the monitored cluster, so the script
#                  only sets one when you pass --memory-limit.
#   Scrape periods, send queue
#                  These are part of the configuration inside the agent image
#                  (otel_samples/autoops_es.yml), so the new version brings its
#                  own. A configuration you mounted yourself is left as it is.

DEFAULTS_NEW_LIMIT=""       # memory limit to set (from --memory-limit), or empty
DEFAULTS_NEW_GOMEMLIMIT=""  # GOMEMLIMIT to add, or empty
DEFAULTS_NOTES=()           # lines for the plan

# plan_defaults <current limit in bytes, or empty> <current limit as shown> <has GOMEMLIMIT: true|false>
#               [current GOMEMLIMIT value, when it could be read]
# The current GOMEMLIMIT value is only compared, never printed.
plan_defaults() {
  local current_bytes="$1" current_shown="$2" has_gomemlimit="$3" current_gomemlimit="${4:-}"
  local effective_bytes wanted_bytes
  DEFAULTS_NEW_LIMIT=""
  DEFAULTS_NEW_GOMEMLIMIT=""
  DEFAULTS_NOTES=()

  if [[ "$APPLY_DEFAULTS" == false ]]; then
    return 0
  fi

  effective_bytes="$current_bytes"
  if [[ -n "$MEMORY_LIMIT" ]]; then
    wanted_bytes="$(quantity_to_bytes "$MEMORY_LIMIT")"
    if [[ "$wanted_bytes" != "$current_bytes" ]]; then
      DEFAULTS_NEW_LIMIT="$MEMORY_LIMIT"
      effective_bytes="$wanted_bytes"
      DEFAULTS_NOTES+=("Memory limit: ${MEMORY_LIMIT} (was: ${current_shown:-not set})")
    fi
  fi

  if [[ "$has_gomemlimit" == true ]]; then
    if [[ -z "$DEFAULTS_NEW_LIMIT" ]]; then
      :
    elif [[ -n "$current_bytes" && "$current_gomemlimit" == "$(gomemlimit_for "$current_bytes")" ]]; then
      # It is what this script derives from the old limit, so it follows the new
      # one. Left as it was, it would sit far below (or above) the new limit.
      DEFAULTS_NEW_GOMEMLIMIT="$(gomemlimit_for "$effective_bytes")"
      DEFAULTS_NOTES+=("GOMEMLIMIT: ${DEFAULTS_NEW_GOMEMLIMIT} (${GOMEMLIMIT_PERCENT}% of the new memory limit; it was ${GOMEMLIMIT_PERCENT}% of the old one)")
    else
      DEFAULTS_NOTES+=("GOMEMLIMIT: kept as you set it. Check that it is still below the new memory limit.")
    fi
  elif [[ -n "$effective_bytes" ]]; then
    DEFAULTS_NEW_GOMEMLIMIT="$(gomemlimit_for "$effective_bytes")"
    DEFAULTS_NOTES+=("GOMEMLIMIT: ${DEFAULTS_NEW_GOMEMLIMIT} (${GOMEMLIMIT_PERCENT}% of the memory limit; it was not set)")
  else
    DEFAULTS_NOTES+=("GOMEMLIMIT: not added, because the agent has no memory limit to derive it from.")
    DEFAULTS_NOTES+=("  To set both, re-run with --memory-limit <size>, for example --memory-limit 512Mi.")
  fi
}

defaults_pending() {
  [[ -n "$DEFAULTS_NEW_LIMIT" || -n "$DEFAULTS_NEW_GOMEMLIMIT" ]]
}

print_defaults() {
  local note
  if [[ "$APPLY_DEFAULTS" == false ]]; then
    log "  Recommended settings: skipped (--no-defaults)."
    return 0
  fi
  if [[ ${#DEFAULTS_NOTES[@]} -eq 0 ]]; then
    log "  Recommended settings: nothing to add."
    return 0
  fi
  log "  Recommended settings:"
  for note in "${DEFAULTS_NOTES[@]}"; do
    log "    ${note}"
  done
}

# ---------------------------
# Kubernetes
# ---------------------------
KUBECTL=(kubectl)

# One line per Deployment:
#   namespace|name|managed-by|ECK type|container;container;
# where each container is: name=image=memory limit=env name,env name,
K8S_LIST_TEMPLATE='{range .items[*]}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.metadata.labels.app\.kubernetes\.io/managed-by}{"|"}{.metadata.labels.common\.k8s\.elastic\.co/type}{"|"}{range .spec.template.spec.containers[*]}{.name}{"="}{.image}{"="}{.resources.limits.memory}{"="}{range .env[*]}{.name}{","}{end}{";"}{end}{"\n"}{end}'

K8S_FOUND=()    # candidate lines, same format as the template

k8s_available() {
  command -v kubectl >/dev/null 2>&1
}

# k8s_find: fills K8S_FOUND. Returns 1 when the cluster cannot be queried.
k8s_find() {
  local scope=() listing line ns name managed type containers
  K8S_FOUND=()

  if [[ -n "$K8S_CONTEXT" ]]; then
    KUBECTL=(kubectl --context "$K8S_CONTEXT")
  fi
  if [[ "$K8S_ALL_NAMESPACES" == true ]]; then
    scope=(--all-namespaces)
  elif [[ -n "$K8S_NAMESPACE" ]]; then
    scope=(--namespace "$K8S_NAMESPACE")
  fi

  if ! listing="$("${KUBECTL[@]}" get deployments ${scope[@]+"${scope[@]}"} --request-timeout=15s -o "jsonpath=${K8S_LIST_TEMPLATE}" 2>/dev/null)"; then
    return 1
  fi

  while IFS='|' read -r ns name managed type containers; do
    [[ -z "$name" ]] && continue
    if [[ -n "$K8S_DEPLOYMENT" ]]; then
      [[ "$name" == "$K8S_DEPLOYMENT" ]] || continue
    elif [[ "$name" != "$DEFAULT_K8S_DEPLOYMENT" && "$type" != "autoops-agent" && "$containers" != *elastic-otel-collector* ]]; then
      continue
    fi
    K8S_FOUND+=("${ns}|${name}|${managed}|${type}|${containers}")
  done <<<"$listing"
  return 0
}

# k8s_pick_container <containers field>: sets K8S_PICKED_NAME, K8S_PICKED_IMAGE,
# K8S_PICKED_LIMIT (memory limit, may be empty) and K8S_PICKED_ENVS (",NAME,NAME,").
k8s_pick_container() {
  local containers="$1" entry name rest image limit envs count=0 first=""
  K8S_PICKED_NAME=""
  K8S_PICKED_IMAGE=""
  K8S_PICKED_LIMIT=""
  K8S_PICKED_ENVS=""

  while IFS= read -r -d ';' entry; do
    [[ -z "$entry" ]] && continue
    # name=image=limit=envs ; the last two may be missing
    name="${entry%%=*}"
    rest="${entry#*=}"
    image="${rest%%=*}"
    limit=""
    envs=""
    if [[ "$rest" == *=* ]]; then
      rest="${rest#*=}"
      limit="${rest%%=*}"
      [[ "$rest" == *=* ]] && envs="${rest#*=}"
    fi
    count=$((count + 1))
    [[ $count -eq 1 ]] && first="${name}|${image}|${limit}|${envs}"
    if [[ -n "$K8S_CONTAINER" ]]; then
      if [[ "$name" == "$K8S_CONTAINER" ]]; then
        K8S_PICKED_NAME="$name"; K8S_PICKED_IMAGE="$image"; K8S_PICKED_LIMIT="$limit"; K8S_PICKED_ENVS=",${envs}"
        return 0
      fi
    elif [[ -z "$K8S_PICKED_NAME" && ( "$image" == *elastic-otel-collector* || "$image" == *elastic-agent* ) ]]; then
      K8S_PICKED_NAME="$name"; K8S_PICKED_IMAGE="$image"; K8S_PICKED_LIMIT="$limit"; K8S_PICKED_ENVS=",${envs}"
    fi
  done <<<"$containers"

  if [[ -z "$K8S_PICKED_NAME" && -z "$K8S_CONTAINER" && $count -eq 1 ]]; then
    IFS='|' read -r K8S_PICKED_NAME K8S_PICKED_IMAGE K8S_PICKED_LIMIT envs <<<"$first"
    K8S_PICKED_ENVS=",${envs}"
  fi
  [[ -n "$K8S_PICKED_NAME" ]]
}

# One "key=value" line per argument and per environment variable name of one container.
# Only names are read, never values (GOMEMLIMIT is the one exception, see k8s_gomemlimit).
K8S_CONTAINER_TEMPLATE='{range .spec.template.spec.containers[?(@.name=="%s")]}{range .command[*]}{"arg="}{@}{"\n"}{end}{range .args[*]}{"arg="}{@}{"\n"}{end}{range .env[*]}{"env="}{.name}{"\n"}{end}{range .envFrom[*]}{"envfrom=yes\n"}{end}{end}'

# k8s_gomemlimit <namespace> <deployment> <container>: prints the container's
# GOMEMLIMIT when it is set as a plain value. Prints nothing when it comes from
# a Secret or ConfigMap, or cannot be read.
K8S_GOMEMLIMIT_TEMPLATE='{.spec.template.spec.containers[?(@.name=="%s")].env[?(@.name=="GOMEMLIMIT")].value}'
k8s_gomemlimit() {
  local template
  # Plain substitution, not printf: printf would turn the template's \n into a real
  # line break, which kubectl rejects.
  template="${K8S_GOMEMLIMIT_TEMPLATE/\%s/$3}"
  "${KUBECTL[@]}" --namespace "$1" get deployment "$2" --request-timeout=15s -o "jsonpath=${template}" 2>/dev/null || true
}

# k8s_args <namespace> <deployment> <container>: prints the container's args, one per line.
K8S_ARGS_TEMPLATE='{range .spec.template.spec.containers[?(@.name=="%s")].args[*]}{@}{"\n"}{end}'
k8s_args() {
  local template
  # Plain substitution, not printf: printf would turn the template's \n into a real
  # line break, which kubectl rejects.
  template="${K8S_ARGS_TEMPLATE/\%s/$3}"
  "${KUBECTL[@]}" --namespace "$1" get deployment "$2" --request-timeout=15s -o "jsonpath=${template}" 2>/dev/null
}

K8S_PRE_CONFIG=""       # image | reset | own | unknown
K8S_PRE_CONFIG_FILE=""  # the file given with --config
K8S_PRE_REMOVE=()       # variable names to remove from the container

# k8s_preflight <namespace> <deployment> <container> <new image>: exits when the
# container's kept settings would not work with the new version. Sets K8S_PRE_*.
k8s_preflight() {
  local ns="$1" name="$2" container="$3" new_image="$4" template info args envs wrong right v
  local arg_list=()
  K8S_PRE_CONFIG="unknown"
  K8S_PRE_CONFIG_FILE=""
  K8S_PRE_REMOVE=()
  # Plain substitution, not printf: printf would turn the template's \n into a real
  # line break, which kubectl rejects.
  template="${K8S_CONTAINER_TEMPLATE/\%s/$container}"

  if ! info="$("${KUBECTL[@]}" --namespace "$ns" get deployment "$name" --request-timeout=15s -o "jsonpath=${template}" 2>/dev/null)"; then
    warn "The arguments and environment of container ${container} could not be read, so they were not checked against version ${VERSION}."
    if [[ "$RESET_CONFIG" == true ]]; then
      err "--reset-config needs the container's arguments. Nothing was changed."
      exit "$EXIT_FAILED"
    fi
    return 0
  fi

  args="$(field "$info" arg)"
  envs="$(field "$info" env)"
  while IFS= read -r v; do
    [[ -n "$v" ]] && arg_list+=("$v")
  done <<<"$args"
  K8S_PRE_CONFIG_FILE="$(config_arg ${arg_list[@]+"${arg_list[@]}"})"

  # The checks below are about the agent's own configuration. A custom one is left alone.
  if [[ "$args" == *"$STOCK_CONFIG"* ]]; then
    K8S_PRE_CONFIG="image"
    if [[ "$RESET_CONFIG" == true ]]; then
      warn "--reset-config: container ${container} already runs the configuration inside the image."
    fi
  elif [[ "$RESET_CONFIG" == true ]]; then
    if [[ -z "$K8S_PRE_CONFIG_FILE" ]]; then
      err "--reset-config: container ${container} has no --config argument to switch. Nothing was changed."
      exit "$EXIT_MANUAL"
    fi
    K8S_PRE_CONFIG="reset"
  else
    K8S_PRE_CONFIG="own"
    return 0
  fi

  right="$(exporter_name "$VERSION")"
  if [[ "$right" == "otlp_http" ]]; then wrong="otlphttp"; else wrong="otlp_http"; fi
  if [[ "$args" == *"exporters::${wrong}::"* ]]; then
    err "Container ${container} sets options on the exporter '${wrong}' in its arguments (exporters::${wrong}::...)."
    err "Version ${VERSION} names this exporter '${right}', so the agent would not start with these arguments."
    err "Nothing was changed. Change the image and the arguments together, in one edit:"
    err ""
    err "  kubectl --namespace ${ns} edit deployment ${name}"
    err ""
    err "  - set the image of container ${container} to ${new_image}"
    err "  - rename exporters::${wrong}:: to exporters::${right}:: in its arguments"
    exit "$EXIT_MANUAL"
  fi

  if needs_api_key "$VERSION" && [[ -z "$(field "$info" envfrom)" ]] \
    && ! grep -Fxq -- "$API_KEY_VAR" <<<"$(field "$info" env)"; then
    err "Version ${VERSION} authenticates to AutoOps with ${API_KEY_VAR},"
    err "and container ${container} does not set it. The agent would start, but could not send data."
    err "Nothing was changed. Add ${API_KEY_VAR} to the container's environment"
    err "(see k8s/autoops_agent_deployment.yaml in this repository), then run this script again."
    exit "$EXIT_MANUAL"
  fi

  if ! needs_api_key "$VERSION" && [[ -n "$IMG_TAG" ]] && needs_api_key "$IMG_TAG" \
    && [[ -z "$(field "$info" envfrom)" ]] && ! grep -Fxq -- "$TOKEN_VAR" <<<"$envs"; then
    err "Version ${VERSION} authenticates to AutoOps with ${TOKEN_VAR}, and container ${container} does not set it."
    err "New tokens are no longer issued, so this version cannot send data from this install."
    err "Nothing was changed. Pick a version that uses ${API_KEY_VAR}: 9.4.9 or later in 9.4, or 9.5.6 or later."
    exit "$EXIT_MANUAL"
  fi

  if needs_api_key "$VERSION" && [[ "$KEEP_UNUSED_ENV" == false ]]; then
    for v in "${UNUSED_VARS[@]}"; do
      grep -Fxq -- "$v" <<<"$envs" && K8S_PRE_REMOVE+=("$v")
    done
  fi
  return 0
}

k8s_run() {
  local line="$1" ns name managed type containers new_image
  IFS='|' read -r ns name managed type containers <<<"$line"

  log "Found a Kubernetes Deployment: ${name} (namespace ${ns})"

  if [[ "$type" == "autoops-agent" ]]; then
    log ""
    log "This Deployment is managed by ECK (AutoOpsAgentPolicy). Do not change it directly:"
    log "the operator would revert the change. Set the version on the policy instead:"
    log ""
    log "  kubectl get autoopsagentpolicies --all-namespaces"
    log "  kubectl patch autoopsagentpolicy <policy-name> --namespace <policy-namespace> --type merge -p '{\"spec\":{\"version\":\"${VERSION}\"}}'"
    exit "$EXIT_MANUAL"
  fi

  if [[ "$managed" == "Helm" ]]; then
    log ""
    log "This Deployment is managed by Helm. Upgrade it with Helm, so the release stays in sync:"
    log ""
    log "  helm list --namespace ${ns}"
    log "  helm upgrade <release> <chart> --namespace ${ns} --reuse-values --version <chart version for ${VERSION}>"
    exit "$EXIT_MANUAL"
  fi

  if [[ "$ROLLBACK" == true ]]; then
    log ""
    log "Plan: roll Deployment ${name} back to its previous revision (kubectl rollout undo)."
    if [[ "$DRY_RUN" == true ]]; then
      log "Dry run: nothing was changed."
      exit "$EXIT_OK"
    fi
    confirm "Roll back Deployment ${name} in namespace ${ns}?"
    if ! "${KUBECTL[@]}" --namespace "$ns" rollout undo "deployment/${name}"; then
      err "The rollback could not be started."
      exit "$EXIT_FAILED"
    fi
    if ! "${KUBECTL[@]}" --namespace "$ns" rollout status "deployment/${name}" --timeout "${TIMEOUT_SECONDS}s"; then
      err "The rollback did not finish within ${TIMEOUT_SECONDS}s. Check: kubectl --namespace ${ns} describe deployment ${name}"
      exit "$EXIT_FAILED"
    fi
    log "Rolled back."
    exit "$EXIT_OK"
  fi

  if ! k8s_pick_container "$containers"; then
    err "Could not tell which container in Deployment ${name} runs the agent. Pass --k8s-container <name>."
    exit "$EXIT_USAGE"
  fi

  split_image "$K8S_PICKED_IMAGE"
  check_version_change "$IMG_TAG"
  new_image="${IMG_REPO}:${VERSION}"
  k8s_preflight "$ns" "$name" "$K8S_PICKED_NAME" "$new_image"

  local limit_bytes="" has_gomemlimit=false current_gomemlimit="" patch env_patch="" args_patch="" v sep
  local new_args=()
  if [[ -n "$K8S_PICKED_LIMIT" ]] && ! limit_bytes="$(quantity_to_bytes "$K8S_PICKED_LIMIT")"; then
    warn "The memory limit '${K8S_PICKED_LIMIT}' is in a form this script does not read, so GOMEMLIMIT is not derived from it."
    limit_bytes=""
  fi
  [[ "$K8S_PICKED_ENVS" == *",GOMEMLIMIT,"* ]] && has_gomemlimit=true
  if [[ "$has_gomemlimit" == true && -n "$MEMORY_LIMIT" && "$APPLY_DEFAULTS" == true ]]; then
    current_gomemlimit="$(k8s_gomemlimit "$ns" "$name" "$K8S_PICKED_NAME")"
  fi
  plan_defaults "$limit_bytes" "$K8S_PICKED_LIMIT" "$has_gomemlimit" "$current_gomemlimit"

  if [[ "$K8S_PRE_CONFIG" == "reset" ]]; then
    # The args list is replaced as a whole, so the other arguments are kept in place.
    if ! patch="$(k8s_args "$ns" "$name" "$K8S_PICKED_NAME")"; then
      err "The arguments of container ${K8S_PICKED_NAME} could not be read. Nothing was changed."
      exit "$EXIT_FAILED"
    fi
    sep=""
    while IFS= read -r v; do
      [[ -z "$v" ]] && continue
      if [[ "$v" == "$K8S_PRE_CONFIG_FILE" ]]; then
        v="$STOCK_CONFIG_FILE"
      elif [[ "$v" == "--config=${K8S_PRE_CONFIG_FILE}" ]]; then
        v="--config=${STOCK_CONFIG_FILE}"
      fi
      new_args+=("$v")
      args_patch+="${sep}$(json_string "$v")"
      sep=","
    done <<<"$patch"
    if [[ " ${new_args[*]-} " != *"${STOCK_CONFIG_FILE}"* ]]; then
      err "--reset-config: the --config of container ${K8S_PICKED_NAME} is not in its args (it may be in its command)."
      err "Nothing was changed. Change it by hand: kubectl --namespace ${ns} edit deployment ${name}"
      exit "$EXIT_MANUAL"
    fi
  fi

  if [[ "$SAME_VERSION" == true && ${#K8S_PRE_REMOVE[@]} -eq 0 && "$K8S_PRE_CONFIG" != "reset" ]] && ! defaults_pending; then
    log "The agent is already on version ${VERSION}. Nothing to do."
    exit "$EXIT_NOTHING_TO_DO"
  fi

  log ""
  log "Plan:"
  log "  Container:  ${K8S_PICKED_NAME}"
  log "  Image now:  ${K8S_PICKED_IMAGE}"
  if [[ "$SAME_VERSION" == true ]]; then
    log "  Image next: unchanged (already on ${VERSION})"
  else
    log "  Image next: ${new_image}"
  fi
  print_defaults
  case "$K8S_PRE_CONFIG" in
    image) print_config_plan image "${K8S_PRE_CONFIG_FILE:-$STOCK_CONFIG_FILE}" ;;
    reset) print_config_plan reset "$STOCK_CONFIG_FILE" "$K8S_PRE_CONFIG_FILE" ;;
    own) if [[ -n "$K8S_PRE_CONFIG_FILE" ]]; then print_config_plan own "$K8S_PRE_CONFIG_FILE"; else print_config_plan default; fi ;;
  esac
  if [[ ${#K8S_PRE_REMOVE[@]} -gt 0 ]]; then
    log "  Removed from the container's environment: ${K8S_PRE_REMOVE[*]}"
    log "    Version ${VERSION} does not read them. Keep them with --keep-unused-env."
  fi
  log "  Kept as is: the Secret, the other environment variables, volumes and every other setting."
  log "  Only this one container is changed; the manifest is not re-applied."
  log "  If the new version does not become ready within ${TIMEOUT_SECONDS}s, the previous one is restored."

  if [[ "$DRY_RUN" == true ]]; then
    log ""
    log "Dry run: nothing was changed."
    exit "$EXIT_OK"
  fi

  confirm "Upgrade Deployment ${name} in namespace ${ns} to ${VERSION}?"

  if defaults_pending || [[ ${#K8S_PRE_REMOVE[@]} -gt 0 || -n "$args_patch" ]]; then
    # One patch for the image and the settings, so there is one rollout and one
    # revision to undo. Containers and env entries are merged by name.
    patch="{\"name\":\"${K8S_PICKED_NAME}\",\"image\":\"${new_image}\""
    if [[ -n "$DEFAULTS_NEW_GOMEMLIMIT" ]]; then
      env_patch="{\"name\":\"GOMEMLIMIT\",\"value\":\"${DEFAULTS_NEW_GOMEMLIMIT}\"}"
    fi
    for v in ${K8S_PRE_REMOVE[@]+"${K8S_PRE_REMOVE[@]}"}; do
      env_patch+="${env_patch:+,}{\"name\":\"${v}\",\"\$patch\":\"delete\"}"
    done
    if [[ -n "$env_patch" ]]; then
      patch+=",\"env\":[${env_patch}]"
    fi
    if [[ -n "$args_patch" ]]; then
      patch+=",\"args\":[${args_patch}]"
    fi
    if [[ -n "$DEFAULTS_NEW_LIMIT" ]]; then
      patch+=",\"resources\":{\"limits\":{\"memory\":\"${DEFAULTS_NEW_LIMIT}\"},\"requests\":{\"memory\":\"${DEFAULTS_NEW_LIMIT}\"}}"
    fi
    patch="{\"spec\":{\"template\":{\"spec\":{\"containers\":[${patch}}]}}}}"
    if ! "${KUBECTL[@]}" --namespace "$ns" patch "deployment/${name}" --type strategic --patch "$patch"; then
      err "The Deployment could not be changed. Nothing was upgraded."
      exit "$EXIT_FAILED"
    fi
  elif ! "${KUBECTL[@]}" --namespace "$ns" set image "deployment/${name}" "${K8S_PICKED_NAME}=${new_image}"; then
    err "The image could not be changed. Nothing was upgraded."
    exit "$EXIT_FAILED"
  fi

  if ! "${KUBECTL[@]}" --namespace "$ns" rollout status "deployment/${name}" --timeout "${TIMEOUT_SECONDS}s"; then
    err "The new version did not become ready within ${TIMEOUT_SECONDS}s. Restoring the previous version..."
    if "${KUBECTL[@]}" --namespace "$ns" rollout undo "deployment/${name}" \
      && "${KUBECTL[@]}" --namespace "$ns" rollout status "deployment/${name}" --timeout "${TIMEOUT_SECONDS}s"; then
      err "The previous version (${K8S_PICKED_IMAGE}) is running again."
    else
      err "The previous version could not be restored automatically. Check: kubectl --namespace ${ns} describe deployment ${name}"
    fi
    exit "$EXIT_FAILED"
  fi

  log ""
  if [[ "$SAME_VERSION" == true ]]; then
    log "Updated the settings of Deployment ${name} (version ${VERSION})."
  else
    log "Upgraded Deployment ${name} to ${VERSION}."
  fi
  if [[ ${#K8S_PRE_REMOVE[@]} -gt 0 ]]; then
    log "Removed from the container: ${K8S_PRE_REMOVE[*]}. Their values are still in the Secret they came from;"
    log "remove those keys from the Secret once you no longer need to roll back."
  fi
  log "Logs:     kubectl --namespace ${ns} logs deployment/${name} --container ${K8S_PICKED_NAME} --tail 50"
  log "Rollback: $0 --target k8s --namespace ${ns} --deployment ${name} --rollback"
  exit "$EXIT_OK"
}

# ---------------------------
# Docker / Podman
# ---------------------------
RUNTIME=""

# One "key=value" line per setting. Lists repeat the key.
CONTAINER_TEMPLATE_HEAD='name={{.Name}}{{println}}image={{.Config.Image}}{{println}}imageid={{.Image}}{{println}}running={{.State.Running}}{{println}}user={{.Config.User}}{{println}}restart={{.HostConfig.RestartPolicy.Name}}{{println}}restartmax={{.HostConfig.RestartPolicy.MaximumRetryCount}}{{println}}memory={{.HostConfig.Memory}}{{println}}memswap={{.HostConfig.MemorySwap}}{{println}}nanocpus={{.HostConfig.NanoCpus}}{{println}}network={{.HostConfig.NetworkMode}}{{println}}privileged={{.HostConfig.Privileged}}{{println}}{{range .Config.Entrypoint}}entrypoint={{println .}}{{end}}{{range .Config.Cmd}}cmd={{println .}}{{end}}{{range .Config.Env}}env={{println .}}{{end}}{{range .HostConfig.Binds}}bind={{println .}}{{end}}{{range .HostConfig.ExtraHosts}}addhost={{println .}}{{end}}{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}port={{.HostIp}}|{{.HostPort}}|{{$p}}{{println}}{{end}}{{end}}'
CONTAINER_TEMPLATE_MOUNTS='{{range .HostConfig.Mounts}}mount={{.Type}},{{.Source}},{{.Target}},{{.ReadOnly}}{{println}}{{end}}'
IMAGE_TEMPLATE='user={{.Config.User}}{{println}}{{range .Config.Entrypoint}}entrypoint={{println .}}{{end}}{{range .Config.Cmd}}cmd={{println .}}{{end}}{{range .Config.Env}}env={{println .}}{{end}}'
STATE_TEMPLATE='{{.State.Running}} {{.RestartCount}}'

RUNTIME_FOUND=() # "runtime|container name" for each AutoOps container found

# field <inspect output> <key>: prints every value of that key, one per line.
field() {
  local line key="$2"
  while IFS= read -r line; do
    if [[ "$line" == "${key}="* ]]; then
      printf '%s\n' "${line#"${key}"=}"
    fi
  done <<<"$1"
}

# first_field <inspect output> <key>: prints the first value of that key.
first_field() {
  field "$1" "$2" | head -n 1
}

container_inspect() {
  local runtime="$1" name="$2" out mounts
  if ! out="$("$runtime" inspect --type container --format "$CONTAINER_TEMPLATE_HEAD" "$name" 2>/dev/null)"; then
    return 1
  fi
  # Not every runtime version has HostConfig.Mounts, so read it separately.
  mounts="$("$runtime" inspect --type container --format "$CONTAINER_TEMPLATE_MOUNTS" "$name" 2>/dev/null || true)"
  printf '%s\n%s\n' "$out" "$mounts"
}

# runtime_find <runtime>: adds the AutoOps containers of that runtime to RUNTIME_FOUND.
runtime_find() {
  local runtime="$1" listing name image info
  command -v "$runtime" >/dev/null 2>&1 || return 0
  listing="$("$runtime" ps --all --format '{{.Names}}|{{.Image}}' 2>/dev/null)" || return 0

  while IFS='|' read -r name image; do
    [[ -z "$name" ]] && continue
    [[ "$name" == *"$BACKUP_SUFFIX" ]] && continue
    if [[ -n "$CONTAINER" ]]; then
      [[ "$name" == "$CONTAINER" ]] || continue
    elif [[ "$image" != *elastic-otel-collector* && "$image" != *elastic-agent* ]]; then
      continue
    fi
    # An AutoOps agent always has the AutoOps endpoint in its environment.
    info="$(container_inspect "$runtime" "$name")" || continue
    # (No pipe here: with pipefail, grep -q closing the pipe early would look like a failure.)
    if [[ -z "$CONTAINER" ]] && ! grep -q '^AUTOOPS_OTEL_URL=' <<<"$(field "$info" env)"; then
      continue
    fi
    RUNTIME_FOUND+=("${runtime}|${name}")
  done <<<"$listing"
}

container_exists() {
  "$RUNTIME" inspect --type container --format '{{.Name}}' "$1" >/dev/null 2>&1
}

# container_healthy <name>: waits SETTLE_SECONDS and checks the container stayed up.
container_healthy() {
  local name="$1" waited=0 state
  while :; do
    state="$("$RUNTIME" inspect --type container --format "$STATE_TEMPLATE" "$name" 2>/dev/null)" || return 1
    [[ "$state" == "true 0" ]] || return 1
    [[ $waited -ge $SETTLE_SECONDS ]] && return 0
    sleep 2
    waited=$((waited + 2))
  done
}

# print_command <args...>: prints a command line, hiding the env file path.
print_command() {
  local arg out=""
  for arg in "$@"; do
    if [[ "$arg" == "$ENV_FILE" && -n "$ENV_FILE" ]]; then
      out+=" <file with ${ENV_COUNT} environment variables>"
    else
      out+=" $(printf '%q' "$arg")"
    fi
  done
  log " ${out}"
}

ENV_FILE=""
ENV_COUNT=0
WORK_DIR=""

cleanup() {
  if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
    rm -rf "$WORK_DIR"
  fi
}
trap cleanup EXIT

runtime_rollback() {
  local name="$1" backup="${1}${BACKUP_SUFFIX}"

  if ! container_exists "$backup"; then
    err "There is no backup container (${backup}), so there is nothing to roll back to."
    exit "$EXIT_FAILED"
  fi

  log ""
  log "Plan: remove container ${name} and start the backup ${backup} under the name ${name} again."
  if [[ "$DRY_RUN" == true ]]; then
    log "Dry run: nothing was changed."
    exit "$EXIT_OK"
  fi
  confirm "Roll back container ${name}?"

  "$RUNTIME" stop "$name" >/dev/null 2>&1 || true
  if ! "$RUNTIME" rm "$name" >/dev/null; then
    err "Container ${name} could not be removed. Nothing else was changed."
    exit "$EXIT_FAILED"
  fi
  if ! "$RUNTIME" rename "$backup" "$name" || ! "$RUNTIME" start "$name" >/dev/null; then
    err "The backup could not be started. Check: ${RUNTIME} ps --all"
    exit "$EXIT_FAILED"
  fi
  log "Rolled back. Container ${name} runs the previous version again."
  exit "$EXIT_OK"
}

runtime_run() {
  local name="$1" info image_info old_image new_image backup was_running value
  local run_args=() cmd_args=() host_ip host_port container_port
  local type source target readonly mount memory_bytes has_gomemlimit=false
  local has_api_key=false stock_config=false wrong right renamed=0 i
  local old_tag config_file="" config_state="default" v removed=()

  RUNTIME="$2"
  name="${name#/}"
  backup="${name}${BACKUP_SUFFIX}"

  log "Found a ${RUNTIME} container: ${name}"

  if [[ "$ROLLBACK" == true ]]; then
    runtime_rollback "$name"
  fi

  if ! info="$(container_inspect "$RUNTIME" "$name")"; then
    err "Container ${name} could not be inspected."
    exit "$EXIT_FAILED"
  fi

  old_image="$(first_field "$info" image)"
  was_running="$(first_field "$info" running)"
  split_image "$old_image"
  old_tag="$IMG_TAG"
  check_version_change "$IMG_TAG"
  new_image="${IMG_REPO}:${VERSION}"

  # Settings that came from the old image must not be copied to the new
  # container, or they would override the new image's own defaults.
  image_info="$("$RUNTIME" image inspect --format "$IMAGE_TEMPLATE" "$(first_field "$info" imageid)" 2>/dev/null || true)"
  if [[ -z "$image_info" ]]; then
    warn "The old image is no longer on this host, so its default settings cannot be told apart from yours."
    warn "All environment variables of the container are kept, including the ones the old image set."
  fi

  if [[ "$(field "$info" entrypoint)" != "$(field "$image_info" entrypoint)" && -n "$image_info" ]]; then
    err "Container ${name} was started with a custom --entrypoint, which this script does not carry over."
    err "Upgrade it by hand: run your original command with image ${new_image}."
    exit "$EXIT_MANUAL"
  fi

  # --- Environment (kept in a private file, never printed) ---
  WORK_DIR="$(mktemp -d)"
  chmod 700 "$WORK_DIR"
  ENV_FILE="${WORK_DIR}/env"
  (umask 077 && : >"$ENV_FILE")
  local image_env env_names=""
  image_env="$(field "$image_info" env)"
  while IFS= read -r value; do
    [[ -z "$value" ]] && continue
    if [[ -n "$image_env" ]] && grep -Fxq -- "$value" <<<"$image_env"; then
      continue
    fi
    printf '%s\n' "$value" >>"$ENV_FILE"
    if [[ "$value" == "${API_KEY_VAR}="?* ]]; then
      has_api_key=true
    fi
    env_names+="${value%%=*} "
    ENV_COUNT=$((ENV_COUNT + 1))
  done <<<"$(field "$info" env)"

  # --- Recommended settings ---
  memory_bytes="$(first_field "$info" memory)"
  [[ "$memory_bytes" =~ ^[0-9]+$ && "$memory_bytes" -gt 0 ]] || memory_bytes=""
  value="$(field "$info" env | grep '^GOMEMLIMIT=' | head -n 1 || true)"
  [[ -n "$value" ]] && has_gomemlimit=true
  plan_defaults "$memory_bytes" "${memory_bytes:+$((memory_bytes / 1024 / 1024))Mi}" "$has_gomemlimit" "${value#GOMEMLIMIT=}"
  if [[ -n "$DEFAULTS_NEW_GOMEMLIMIT" ]]; then
    if grep -q '^GOMEMLIMIT=' "$ENV_FILE"; then
      # Replace the kept value instead of adding a second one.
      (umask 077 && grep -v '^GOMEMLIMIT=' "$ENV_FILE" >"${ENV_FILE}.new" || true)
      mv "${ENV_FILE}.new" "$ENV_FILE"
    else
      ENV_COUNT=$((ENV_COUNT + 1))
    fi
    printf 'GOMEMLIMIT=%s\n' "$DEFAULTS_NEW_GOMEMLIMIT" >>"$ENV_FILE"
  fi

  run_args=(run --detach --name "$name" --env-file "$ENV_FILE")

  # --- Restart policy ---
  value="$(first_field "$info" restart)"
  if [[ -n "$value" && "$value" != "no" ]]; then
    if [[ "$value" == "on-failure" && "$(first_field "$info" restartmax)" != "0" ]]; then
      value="${value}:$(first_field "$info" restartmax)"
    fi
    run_args+=(--restart "$value")
  fi

  # --- Memory and CPU ---
  if [[ -n "$DEFAULTS_NEW_LIMIT" ]]; then
    # A new limit replaces the old one. The old swap setting was sized for the
    # old limit, so it is left to the runtime's default.
    run_args+=(--memory "$(quantity_to_bytes "$DEFAULTS_NEW_LIMIT")")
  elif [[ -n "$memory_bytes" ]]; then
    run_args+=(--memory "$memory_bytes")
    value="$(first_field "$info" memswap)"
    if [[ "$value" =~ ^-?[0-9]+$ && "$value" -ne 0 ]]; then
      run_args+=(--memory-swap "$value")
    fi
  fi
  value="$(first_field "$info" nanocpus)"
  if [[ "$value" =~ ^[0-9]+$ && "$value" -gt 0 ]]; then
    run_args+=(--cpus "$(awk -v n="$value" 'BEGIN { printf "%.3f", n / 1000000000 }')")
  fi

  # --- Network, user, privileges ---
  value="$(first_field "$info" network)"
  if [[ -n "$value" && "$value" != "default" && "$value" != "bridge" ]]; then
    run_args+=(--network "$value")
  fi
  value="$(first_field "$info" user)"
  if [[ -n "$value" && "$value" != "$(first_field "$image_info" user)" ]]; then
    run_args+=(--user "$value")
  fi
  if [[ "$(first_field "$info" privileged)" == "true" ]]; then
    run_args+=(--privileged)
  fi

  # --- Volumes, hosts, ports ---
  while IFS= read -r value; do
    [[ -n "$value" ]] && run_args+=(--volume "$value")
  done <<<"$(field "$info" bind)"
  while IFS=',' read -r type source target readonly; do
    [[ -z "$type" ]] && continue
    mount="type=${type},target=${target}"
    [[ -n "$source" ]] && mount+=",source=${source}"
    [[ "$readonly" == "true" ]] && mount+=",readonly"
    run_args+=(--mount "$mount")
  done <<<"$(field "$info" mount)"
  while IFS= read -r value; do
    [[ -n "$value" ]] && run_args+=(--add-host "$value")
  done <<<"$(field "$info" addhost)"
  while IFS='|' read -r host_ip host_port container_port; do
    [[ -z "$container_port" ]] && continue
    if [[ -n "$host_ip" && "$host_ip" != "0.0.0.0" ]]; then
      run_args+=(--publish "${host_ip}:${host_port}:${container_port}")
    else
      run_args+=(--publish "${host_port}:${container_port}")
    fi
  done <<<"$(field "$info" port)"

  # --- Command (only when it is not the old image's default) ---
  if [[ -z "$image_info" || "$(field "$info" cmd)" != "$(field "$image_info" cmd)" ]]; then
    while IFS= read -r value; do
      [[ -n "$value" ]] && cmd_args+=("$value")
    done <<<"$(field "$info" cmd)"
  fi

  # --- Settings that the new version's own configuration no longer accepts ---
  # A custom configuration file is left alone.
  for value in ${cmd_args[@]+"${cmd_args[@]}"}; do
    [[ "$value" == *"$STOCK_CONFIG"* ]] && stock_config=true
  done
  config_file="$(config_arg ${cmd_args[@]+"${cmd_args[@]}"})"
  if [[ "$stock_config" == true ]]; then
    config_state="image"
    if [[ "$RESET_CONFIG" == true ]]; then
      warn "--reset-config: container ${name} already runs the configuration inside the image."
    fi
  elif [[ "$RESET_CONFIG" == true ]]; then
    if [[ -z "$config_file" ]]; then
      err "--reset-config: container ${name} has no --config in its command to switch. Nothing was changed."
      exit "$EXIT_MANUAL"
    fi
    for i in "${!cmd_args[@]}"; do
      if [[ "${cmd_args[$i]}" == "$config_file" ]]; then
        cmd_args[i]="$STOCK_CONFIG_FILE"
      elif [[ "${cmd_args[$i]}" == "--config=${config_file}" ]]; then
        cmd_args[i]="--config=${STOCK_CONFIG_FILE}"
      fi
    done
    stock_config=true
    config_state="reset"
  elif [[ -n "$config_file" ]]; then
    config_state="own"
  fi
  if [[ "$stock_config" == true ]]; then
    right="$(exporter_name "$VERSION")"
    if [[ "$right" == "otlp_http" ]]; then wrong="otlphttp"; else wrong="otlp_http"; fi
    for i in "${!cmd_args[@]}"; do
      if [[ "${cmd_args[$i]}" == *"exporters::${wrong}::"* ]]; then
        cmd_args[i]="${cmd_args[$i]//exporters::${wrong}::/exporters::${right}::}"
        renamed=$((renamed + 1))
      fi
    done

    if needs_api_key "$VERSION" && [[ "$has_api_key" == false ]]; then
      err "Version ${VERSION} authenticates to AutoOps with ${API_KEY_VAR},"
      err "and container ${name} does not set it. The agent would start, but could not send data."
      err "Nothing was changed. This script keeps the environment as it is and does not add variables."
      err "Start the container again from your original command, with ${API_KEY_VAR} added"
      err "and the image ${new_image}."
      if [[ $renamed -gt 0 ]]; then
        err "In that command, also rename exporters::${wrong}:: to exporters::${right}::, the name version ${VERSION} uses."
      fi
      exit "$EXIT_MANUAL"
    fi

    if ! needs_api_key "$VERSION" && [[ -n "$old_tag" ]] && needs_api_key "$old_tag" \
      && ! grep -q "^${TOKEN_VAR}=" "$ENV_FILE"; then
      err "Version ${VERSION} authenticates to AutoOps with ${TOKEN_VAR}, and container ${name} does not set it."
      err "New tokens are no longer issued, so this version cannot send data from this install."
      err "Nothing was changed. Pick a version that uses ${API_KEY_VAR}: 9.4.9 or later in 9.4, or 9.5.6 or later."
      exit "$EXIT_MANUAL"
    fi

    # Variables that only the token-based configuration reads are not carried over.
    if needs_api_key "$VERSION" && [[ "$KEEP_UNUSED_ENV" == false ]]; then
      for v in "${UNUSED_VARS[@]}"; do
        if grep -q "^${v}=" "$ENV_FILE"; then
          (umask 077 && grep -v "^${v}=" "$ENV_FILE" >"${ENV_FILE}.new" || true)
          mv "${ENV_FILE}.new" "$ENV_FILE"
          removed+=("$v")
          env_names="${env_names/"${v} "/}"
          ENV_COUNT=$((ENV_COUNT - 1))
        fi
      done
    fi
  fi

  if [[ "$SAME_VERSION" == true && ${#removed[@]} -eq 0 && "$config_state" != "reset" ]] && ! defaults_pending; then
    log "The agent is already on version ${VERSION}. Nothing to do."
    exit "$EXIT_NOTHING_TO_DO"
  fi

  run_args+=("$new_image")
  run_args+=(${cmd_args[@]+"${cmd_args[@]}"})

  log ""
  log "Plan:"
  log "  Image now:  ${old_image}"
  if [[ "$SAME_VERSION" == true ]]; then
    log "  Image next: unchanged (already on ${VERSION})"
  else
    log "  Image next: ${new_image}"
  fi
  print_defaults
  case "$config_state" in
    image) print_config_plan image "${config_file:-$STOCK_CONFIG_FILE}" ;;
    reset) print_config_plan reset "$STOCK_CONFIG_FILE" "$config_file" ;;
    own) print_config_plan own "$config_file" ;;
    *) print_config_plan default ;;
  esac
  log "  Kept environment variables (values not shown): ${env_names:-none}"
  if [[ ${#removed[@]} -gt 0 ]]; then
    log "  Removed environment variables: ${removed[*]}"
    log "    Version ${VERSION} does not read them. Keep them with --keep-unused-env."
  fi
  log "  The current container is stopped and kept as ${backup}, so it can be restored."
  if container_exists "$backup"; then
    log "  An older backup container named ${backup} exists and will be removed first."
  fi
  if [[ $renamed -gt 0 ]]; then
    log "  Changed in the command: exporters::${wrong}:: becomes exporters::${right}:: (${renamed} option(s))."
    log "  Version ${VERSION} names this exporter '${right}'; with the old name the agent would not start."
  fi
  log "  The new container is started with:"
  print_command "$RUNTIME" "${run_args[@]}"
  log "  Carried over: environment, command, restart policy, memory and CPU limits, network,"
  log "  user, --privileged, volumes, --add-host and published ports. Other options are not."
  log "  If the new container does not stay up for ${SETTLE_SECONDS}s, the previous one is restored."

  if [[ "$DRY_RUN" == true ]]; then
    log ""
    log "Dry run: nothing was changed."
    exit "$EXIT_OK"
  fi

  confirm "Upgrade container ${name} to ${VERSION}?"

  if [[ "$PULL" == true ]]; then
    log "Pulling ${new_image}..."
    if ! "$RUNTIME" pull "$new_image"; then
      err "The image ${new_image} could not be pulled. Nothing was changed."
      exit "$EXIT_FAILED"
    fi
  fi

  if container_exists "$backup"; then
    if ! "$RUNTIME" rm "$backup" >/dev/null; then
      err "The older backup container ${backup} could not be removed. Nothing was changed."
      exit "$EXIT_FAILED"
    fi
  fi

  "$RUNTIME" stop "$name" >/dev/null 2>&1 || true
  if ! "$RUNTIME" rename "$name" "$backup"; then
    err "Container ${name} could not be renamed."
    [[ "$was_running" == "true" ]] && "$RUNTIME" start "$name" >/dev/null 2>&1
    exit "$EXIT_FAILED"
  fi

  if "$RUNTIME" "${run_args[@]}" >/dev/null && container_healthy "$name"; then
    log ""
    if [[ "$SAME_VERSION" == true ]]; then
      log "Updated the settings of container ${name} (version ${VERSION})."
    else
      log "Upgraded container ${name} to ${VERSION}."
    fi
    log "Logs:          ${RUNTIME} logs --tail 50 ${name}"
    log "Rollback:      $0 --target ${RUNTIME} --container ${name} --rollback"
    log "Remove backup: ${RUNTIME} rm ${backup}"
    exit "$EXIT_OK"
  fi

  err "The new container did not stay up. Restoring the previous one..."
  "$RUNTIME" logs --tail 20 "$name" 2>&1 | sed 's/^/  | /' >&2 || true
  "$RUNTIME" rm --force "$name" >/dev/null 2>&1 || true
  if "$RUNTIME" rename "$backup" "$name"; then
    if [[ "$was_running" != "true" ]] || "$RUNTIME" start "$name" >/dev/null; then
      err "The previous version (${old_image}) is back in place."
      exit "$EXIT_FAILED"
    fi
  fi
  err "The previous container could not be restored automatically. It is kept as ${backup}."
  exit "$EXIT_FAILED"
}

# ---------------------------
# Linux service (detected only)
# ---------------------------
linux_service_installed() {
  [[ -f /etc/systemd/system/elastic-agent.service.d/autoops-env.conf ]]
}

# ---------------------------
# Detect and dispatch
# ---------------------------
FOUND_SUMMARY=()

if [[ "$TARGET" == "auto" || "$TARGET" == "k8s" ]]; then
  if k8s_available; then
    if ! k8s_find && [[ "$TARGET" == "k8s" ]]; then
      err "The Kubernetes cluster could not be queried. Check your kubectl context and permissions."
      exit "$EXIT_FAILED"
    fi
    for entry in ${K8S_FOUND[@]+"${K8S_FOUND[@]}"}; do
      IFS='|' read -r found_ns found_name _ <<<"$entry"
      FOUND_SUMMARY+=("k8s: deployment ${found_name} in namespace ${found_ns}  (--target k8s --namespace ${found_ns} --deployment ${found_name})")
    done
  elif [[ "$TARGET" == "k8s" ]]; then
    err "kubectl was not found on this machine."
    exit "$EXIT_FAILED"
  fi
fi

if [[ "$TARGET" == "auto" || "$TARGET" == "docker" ]]; then
  runtime_find docker
fi
if [[ "$TARGET" == "auto" || "$TARGET" == "podman" ]]; then
  runtime_find podman
fi
if [[ "$TARGET" == "docker" || "$TARGET" == "podman" ]] && ! command -v "$TARGET" >/dev/null 2>&1; then
  err "${TARGET} was not found on this machine."
  exit "$EXIT_FAILED"
fi
for entry in ${RUNTIME_FOUND[@]+"${RUNTIME_FOUND[@]}"}; do
  FOUND_SUMMARY+=("${entry%%|*}: container ${entry#*|}  (--target ${entry%%|*} --container ${entry#*|})")
done

if [[ ${#FOUND_SUMMARY[@]} -eq 0 ]]; then
  if [[ "$TARGET" == "auto" ]] && linux_service_installed; then
    log "Found a Linux service install (elastic-agent systemd service)."
    log "This script does not upgrade Linux service installs yet."
    log "For now, re-run linux/install_autoops.sh with the new --version, your parameters and --reinstall."
    log "The --token and --temp-resource-id parameters are no longer used; leave them out."
    exit "$EXIT_MANUAL"
  fi
  err "No AutoOps agent install was found."
  err "Kubernetes: pass --namespace (or --all-namespaces) and, if you renamed it, --deployment."
  err "Docker / Podman: pass --container <name>."
  exit "$EXIT_NOT_FOUND"
fi

if [[ ${#FOUND_SUMMARY[@]} -gt 1 ]]; then
  err "More than one AutoOps agent install was found. Choose one and re-run with its options:"
  for entry in "${FOUND_SUMMARY[@]}"; do
    err "  ${entry}"
  done
  exit "$EXIT_USAGE"
fi

if [[ ${#K8S_FOUND[@]} -eq 1 ]]; then
  k8s_run "${K8S_FOUND[0]}"
else
  runtime_run "${RUNTIME_FOUND[0]#*|}" "${RUNTIME_FOUND[0]%%|*}"
fi
