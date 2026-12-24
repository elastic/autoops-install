#!/bin/bash
#
# Copyright Elasticsearch B.V. and/or licensed to Elasticsearch B.V. under one
# or more contributor license agreements. Licensed under the Elastic License
# 2.0; you may not use this file except in compliance with the Elastic License
# 2.0.
#

# Usage example:
# ./install_autoops.sh \
#   --version 9.1.5 \
#   --ccm-api-key xyz789 \
#   --otel-endpoint https://otel-url.co:4318 \
#   --es-endpoint https://es-url.co:9200 \
#   --es-username myuser \
#   --es-password mypass
#
# Optional memory settings:
#   --memory-limit 512Mi   Limit the service's memory (systemd MemoryMax) and set
#                          GOMEMLIMIT to 80% of it.
#   --gomemlimit 400MiB    Set GOMEMLIMIT yourself. It wins over the derived value.
# Without --memory-limit no limit is set and no GOMEMLIMIT is derived.
#
# When an Elastic Agent is already installed, the script stops without changing
# anything. Add --reinstall to replace it with the given version.

# ---------------------------
# Configurable defaults
# ---------------------------
DOWNLOAD_URL="https://artifacts.elastic.co/downloads/beats/elastic-agent"
VERSION="9.4.9"
DO_NOT_DELETE=false
REINSTALL=false
INSTALL_DIR="${AUTOOPS_INSTALL_DIR:-/opt/Elastic/Agent}"
CACHE_DIR="${AUTOOPS_CACHE_DIR:-$HOME/.cache/elastic-agent-installer}"
ELASTIC_CLOUD_CONNECTED_MODE_API_URL=""

# Memory (both optional)
MEMORY_LIMIT="${AUTOOPS_MEMORY_LIMIT:-}"  # for example 512Mi or 1Gi; empty means no limit
USER_GOMEMLIMIT="${GOMEMLIMIT:-}"         # a GOMEMLIMIT you set yourself, for example 400MiB
GOMEMLIMIT_PERCENT=80                     # GOMEMLIMIT as a share of the memory limit

# Required (populated by flags)
AUTOOPS_ES_URL=""
AUTOOPS_OTEL_URL=""
ELASTIC_CLOUD_CONNECTED_MODE_API_KEY=""

# Optional creds (user/pass OR api key)
AUTOOPS_ES_USERNAME=""
AUTOOPS_ES_PASSWORD=""
AUTOOPS_ES_API_KEY=""

# ---------------------------
# Parse args
# ---------------------------
while [[ "$#" -gt 0 ]]; do
  case $1 in
    --es-endpoint) AUTOOPS_ES_URL="$2"; shift 2;;
    --otel-endpoint) AUTOOPS_OTEL_URL="$2"; shift 2;;
    --ccm-api-key) ELASTIC_CLOUD_CONNECTED_MODE_API_KEY="$2"; shift 2;;
    --ccm-api-url) ELASTIC_CLOUD_CONNECTED_MODE_API_URL="$2"; shift 2;;
    --es-username) AUTOOPS_ES_USERNAME="$2"; shift 2;;
    --es-password) AUTOOPS_ES_PASSWORD="$2"; shift 2;;
    --es-api-key) AUTOOPS_ES_API_KEY="$2"; shift 2;;
    --version) VERSION="$2"; shift 2;;
    --download-url) DOWNLOAD_URL="$2"; shift 2;;
    --cache-dir) CACHE_DIR="$2"; shift 2;;
    --do-not-delete) DO_NOT_DELETE=true; shift;;
    --reinstall) REINSTALL=true; shift;;
    --memory-limit) MEMORY_LIMIT="$2"; shift 2;;
    --gomemlimit) USER_GOMEMLIMIT="$2"; shift 2;;
    *) echo "Unknown parameter: $1"; exit 1;;
  esac
done

# ---------------------------
# Validate inputs
# ---------------------------
if [[ -z "$VERSION" ]]; then
  echo "Error: --version required"; exit 1
elif [[ -z "$AUTOOPS_ES_URL" ]]; then
  echo "Error: --es-endpoint required"; exit 1
elif [[ -z "$AUTOOPS_OTEL_URL" ]]; then
  echo "Error: --otel-endpoint required"; exit 1
elif [[ -z "$ELASTIC_CLOUD_CONNECTED_MODE_API_KEY" ]]; then
  echo "Error: --ccm-api-key required"; exit 1
elif [[ -n "$AUTOOPS_ES_API_KEY" && ( -n "$AUTOOPS_ES_USERNAME" || -n "$AUTOOPS_ES_PASSWORD" ) ]]; then
  echo "Error: --es-api-key cannot be combined with --es-username/--es-password"; exit 1
elif [[ ( -n "$AUTOOPS_ES_USERNAME" && -z "$AUTOOPS_ES_PASSWORD" ) || ( -z "$AUTOOPS_ES_USERNAME" && -n "$AUTOOPS_ES_PASSWORD" ) ]]; then
  echo "Error: --es-username and --es-password must be provided together"; exit 1
fi

# ---------------------------
# Memory settings
# ---------------------------
# GOMEMLIMIT makes the Go runtime free memory before the limit is reached. It is
# derived from the memory limit, because a value that is too low for the
# monitored cluster makes the agent spend its CPU on garbage collection. Without
# a memory limit there is nothing to derive it from, so none is set.
MEMORY_LIMIT_BYTES=""
AGENT_GOMEMLIMIT=""

if [[ -n "$MEMORY_LIMIT" ]]; then
  if [[ ! "$MEMORY_LIMIT" =~ ^([1-9][0-9]*)(Mi|Gi)$ ]]; then
    echo "Error: --memory-limit must look like 512Mi or 1Gi (got '${MEMORY_LIMIT}')"; exit 1
  fi
  case "${BASH_REMATCH[2]}" in
    Mi) MEMORY_LIMIT_BYTES=$((BASH_REMATCH[1] * 1024 * 1024)) ;;
    Gi) MEMORY_LIMIT_BYTES=$((BASH_REMATCH[1] * 1024 * 1024 * 1024)) ;;
  esac
  DERIVED_MIB=$((MEMORY_LIMIT_BYTES * GOMEMLIMIT_PERCENT / 100 / 1024 / 1024))
  if [[ "$DERIVED_MIB" -lt 1 ]]; then
    echo "Error: --memory-limit ${MEMORY_LIMIT} is too small"; exit 1
  fi
  AGENT_GOMEMLIMIT="${DERIVED_MIB}MiB"
fi

if [[ -n "$USER_GOMEMLIMIT" ]]; then
  # The forms the Go runtime reads: a number of bytes, or a number with a unit.
  if [[ ! "$USER_GOMEMLIMIT" =~ ^[1-9][0-9]*(B|KiB|MiB|GiB|TiB)?$ ]]; then
    echo "Error: GOMEMLIMIT must look like 400MiB or 1GiB (got '${USER_GOMEMLIMIT}')"; exit 1
  fi
  AGENT_GOMEMLIMIT="$USER_GOMEMLIMIT"
fi

# ---------------------------
# Existing install
# ---------------------------
# "elastic-agent install" refuses to run over an existing install. Stop here,
# before anything is downloaded or changed, unless --reinstall was given.
ALREADY_INSTALLED=false
if [[ -d "$INSTALL_DIR" ]] || command -v elastic-agent >/dev/null 2>&1; then
  ALREADY_INSTALLED=true
fi

if [[ "$ALREADY_INSTALLED" == true && "$REINSTALL" == false ]]; then
  echo "Error: an Elastic Agent is already installed (${INSTALL_DIR}). Nothing was changed."
  echo "To replace it with version ${VERSION}, run the same command again with --reinstall."
  echo "--reinstall removes the installed agent first, also one that is managed by Fleet"
  echo "or used for something other than AutoOps, and installs a fresh one with the"
  echo "configuration of version ${VERSION}."
  exit 1
fi

# ---------------------------
# Arch mapping to Elastic filenames
# ---------------------------
UNAME_ARCH="$(uname -m)"
case "$UNAME_ARCH" in
  x86_64|amd64) AGENT_ARCH="x86_64" ;;
  aarch64|arm64) AGENT_ARCH="arm64" ;;
  *)
    echo "Unsupported architecture: $UNAME_ARCH"
    echo "Supported: x86_64, arm64"
    exit 1
    ;;
esac

TAR_FILE="elastic-agent-${VERSION}-linux-${AGENT_ARCH}.tar.gz"
CACHE_PATH="${CACHE_DIR}/${TAR_FILE}"

# ---------------------------
# Temp dir & cleanup
# ---------------------------
TEMP_DIR="$(mktemp -d)"
echo "Temporary directory: ${TEMP_DIR}"

if [ "$DO_NOT_DELETE" = false ]; then
  trap 'echo "Cleaning up ${TEMP_DIR}"; rm -rf "${TEMP_DIR}"' EXIT
fi

mkdir -p "${CACHE_DIR}"

# ---------------------------
# Download (with cache)
# ---------------------------
download_with_cache() {
  echo "Looking for cached package: ${CACHE_PATH}"
  if [[ -s "${CACHE_PATH}" ]]; then
    # Validate cached tarball
    if tar -tzf "${CACHE_PATH}" >/dev/null 2>&1; then
      echo "✅ Using cached ${TAR_FILE}"
      return 0
    else
      echo "⚠️  Cached file seems corrupted; re-downloading…"
      rm -f "${CACHE_PATH}"
    fi
  fi

  echo "Downloading Elastic Agent: ${TAR_FILE}"
  curl -fL --retry 3 --retry-delay 2 -o "${CACHE_PATH}" "${DOWNLOAD_URL}/${TAR_FILE}" || {
    echo "Error: download failed: ${DOWNLOAD_URL}/${TAR_FILE}"
    rm -f "${CACHE_PATH}"
    exit 1
  }

  # Validate fresh download
  if ! tar -tzf "${CACHE_PATH}" >/dev/null 2>&1; then
    echo "Error: downloaded tarball is invalid (${CACHE_PATH})"
    rm -f "${CACHE_PATH}"
    exit 1
  fi
}

download_with_cache

# Work from temp dir, copy cached tar there
cd "${TEMP_DIR}"
cp "${CACHE_PATH}" "./${TAR_FILE}"

echo "Extracting ${TAR_FILE}…"
tar xzvf "${TAR_FILE}" >/dev/null

AGENT_DIR="elastic-agent-${VERSION}-linux-${AGENT_ARCH}"
if [[ ! -d "${AGENT_DIR}" ]]; then
  echo "Error: expected directory ${AGENT_DIR} after extraction"
  exit 1
fi
cd "${AGENT_DIR}"

# ---------------------------
# Prepare config
# ---------------------------
if [[ ! -s "./otel_samples/autoops_es.yml" ]]; then
  echo "Error: Missing otel_samples/autoops_es.yml for version [${VERSION}]"
  exit 1
fi

cp ./otel_samples/autoops_es.yml elastic-agent.yml

# ---------------------------
# Install agent
# ---------------------------
INSTALL_ARGS=(install --non-interactive)
if [[ "$ALREADY_INSTALLED" == true ]]; then
  echo "Replacing the installed Elastic Agent with version ${VERSION}…"
  INSTALL_ARGS+=(--force)
else
  echo "Installing Elastic Agent…"
fi

if ! sudo ./elastic-agent "${INSTALL_ARGS[@]}"; then
  echo "Error: the Elastic Agent installation failed. The environment file and the service were not changed."
  if [[ "$ALREADY_INSTALLED" == true ]]; then
    echo "The previous agent may already have been removed. Check with: sudo systemctl status elastic-agent"
  fi
  exit 1
fi

# ---------------------------
# Systemd env injection
# ---------------------------
echo "Configuring systemd env vars…"
sudo mkdir -p /etc/systemd/system/elastic-agent.service.d

sudo tee /etc/systemd/system/elastic-agent.service.d/autoops-env.conf >/dev/null <<EOF
[Service]
Environment="AUTOOPS_ES_URL=${AUTOOPS_ES_URL}"
Environment="AUTOOPS_OTEL_URL=${AUTOOPS_OTEL_URL}"
Environment="ELASTIC_CLOUD_CONNECTED_MODE_API_KEY=${ELASTIC_CLOUD_CONNECTED_MODE_API_KEY}"
EOF

if [[ -n "${ELASTIC_CLOUD_CONNECTED_MODE_API_URL}" ]]; then
  sudo tee -a /etc/systemd/system/elastic-agent.service.d/autoops-env.conf >/dev/null <<EOF
Environment="ELASTIC_CLOUD_CONNECTED_MODE_API_URL=${ELASTIC_CLOUD_CONNECTED_MODE_API_URL}"
EOF
fi

if [[ -n "${AUTOOPS_ES_API_KEY}" ]]; then
  sudo tee -a /etc/systemd/system/elastic-agent.service.d/autoops-env.conf >/dev/null <<EOF
Environment="AUTOOPS_ES_API_KEY=${AUTOOPS_ES_API_KEY}"
EOF
elif [[ -n "${AUTOOPS_ES_USERNAME}" && -n "${AUTOOPS_ES_PASSWORD}" ]]; then
  sudo tee -a /etc/systemd/system/elastic-agent.service.d/autoops-env.conf >/dev/null <<EOF
Environment="AUTOOPS_ES_USERNAME=${AUTOOPS_ES_USERNAME}"
Environment="AUTOOPS_ES_PASSWORD=${AUTOOPS_ES_PASSWORD}"
EOF
fi

if [[ -n "${AGENT_GOMEMLIMIT}" ]]; then
  sudo tee -a /etc/systemd/system/elastic-agent.service.d/autoops-env.conf >/dev/null <<EOF
Environment="GOMEMLIMIT=${AGENT_GOMEMLIMIT}"
EOF
fi

# The memory limit has its own file, so it can be changed without touching the
# credentials. Without --memory-limit the file is written empty, so a limit from
# an earlier install does not stay behind.
if [[ -n "${MEMORY_LIMIT_BYTES}" ]]; then
  sudo tee /etc/systemd/system/elastic-agent.service.d/autoops-memory.conf >/dev/null <<EOF
[Service]
MemoryMax=${MEMORY_LIMIT_BYTES}
EOF
  if [[ -n "${USER_GOMEMLIMIT}" ]]; then
    echo "Memory limit: ${MEMORY_LIMIT}. GOMEMLIMIT: ${AGENT_GOMEMLIMIT} (as you set it)."
  else
    echo "Memory limit: ${MEMORY_LIMIT}. GOMEMLIMIT: ${AGENT_GOMEMLIMIT} (${GOMEMLIMIT_PERCENT}% of the memory limit)."
  fi
else
  sudo tee /etc/systemd/system/elastic-agent.service.d/autoops-memory.conf >/dev/null <<EOF
# No memory limit. Set one with: install_autoops.sh --memory-limit <size>
EOF
  if [[ -n "${USER_GOMEMLIMIT}" ]]; then
    echo "Memory limit: not set. GOMEMLIMIT: ${AGENT_GOMEMLIMIT} (as you set it)."
  else
    echo "Memory limit: not set, so GOMEMLIMIT is not set either. To set both, use --memory-limit <size>, for example --memory-limit 512Mi."
  fi
fi

sudo systemctl daemon-reexec
sudo systemctl daemon-reload
sudo systemctl restart elastic-agent

echo "✅ Done."
echo "Status: sudo systemctl status elastic-agent"
echo "Logs:   journalctl -u elastic-agent -f"
echo "Cache:  ${CACHE_PATH} (set AUTOOPS_CACHE_DIR to change)"
