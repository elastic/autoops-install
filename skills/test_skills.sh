#!/usr/bin/env bash
#
# Copyright Elasticsearch B.V. and/or licensed to Elasticsearch B.V. under one
# or more contributor license agreements. Licensed under the Elastic License
# 2.0; you may not use this file except in compliance with the Elastic License
# 2.0.
#
# Checks that the skills in this directory match the repository:
#   - every SKILL.md has the required front matter
#   - every relative link points to a file that exists
#   - every option of this repository's scripts that a skill mentions exists in that script
#   - the removed token parameters are not offered as something to pass
#
# Usage: bash skills/test_skills.sh

set -uo pipefail

SKILLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SKILLS_DIR")"
PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); }
fail() { FAILED=$((FAILED + 1)); echo "FAILED: $1"; }

for skill in "$SKILLS_DIR"/*/SKILL.md; do
  dir="$(dirname "$skill")"
  name="$(basename "$dir")"

  for key in name description compatibility; do
    if grep -q "^${key}:" "$skill"; then pass; else fail "${name}: front matter has no '${key}'"; fi
  done
  if [[ "$(sed -n 1p "$skill")" == "---" ]]; then pass; else fail "${name}: SKILL.md does not start with front matter"; fi
  if grep -q "^name: ${name}\$" "$skill"; then pass; else fail "${name}: 'name' does not match the directory"; fi

  while IFS= read -r file; do
    # Relative links: [text](path) or [text](path#anchor)
    while IFS= read -r link; do
      target="${link%%#*}"
      [[ -z "$target" ]] && continue
      if [[ -e "$(dirname "$file")/$target" ]]; then pass; else fail "${file#"$REPO_DIR"/}: link to missing file ${target}"; fi
    done < <(grep -o '\]([^)]*)' "$file" | sed 's/^](//; s/)$//' | grep -v -E '^(https?:|mailto:)')

    # Paths of repository files in backticks or commands
    while IFS= read -r path; do
      if [[ -e "$REPO_DIR/$path" ]]; then pass; else fail "${file#"$REPO_DIR"/}: mentions ${path}, which does not exist"; fi
    done < <(grep -o -E '(upgrade|linux|tools|k8s)/[A-Za-z0-9_./-]+\.(sh|yaml)' "$file" | sort -u)

    # Options on lines that call one of the scripts, and in option tables of upgrade.md
    for script in upgrade/upgrade_autoops.sh linux/install_autoops.sh; do
      while IFS= read -r opt; do
        if grep -q -- "${opt})\|${opt}|" "$REPO_DIR/$script"; then pass; else fail "${file#"$REPO_DIR"/}: ${opt} is not an option of ${script}"; fi
      done < <(awk -v s="$(basename "$script")" '
        index($0, s) { inblock = 1 }
        inblock { print }
        inblock && $0 !~ /\\$/ { inblock = 0 }' "$file" | grep -o -E -- '--[a-z][a-z0-9-]+' | sort -u)
    done

    # Option tables ("| `--option ...` | ...") describe the upgrade script.
    while IFS= read -r opt; do
      if grep -q -- "${opt})\|${opt}|" "$REPO_DIR/upgrade/upgrade_autoops.sh"; then pass; else fail "${file#"$REPO_DIR"/}: ${opt} is not an option of upgrade/upgrade_autoops.sh"; fi
    done < <(grep -E '^\| `--' "$file" | grep -o -E -- '^\| `--[a-z][a-z0-9-]+' | grep -o -E -- '--[a-z0-9-]+' | sort -u)
  done < <(find "$dir" -name '*.md')

  # The removed parameters may be named, but never inside a command.
  if awk '/^```/ { code = !code; next } code' "$dir"/SKILL.md "$dir"/references/*.md 2>/dev/null |
    grep -q -i -E 'autoops[-_]token|temp[-_]resource[-_]id|--token'; then
    fail "${name}: a command block contains a removed token parameter"
  else
    pass
  fi
done

echo "=============================="
echo "Checks passed: ${PASSED}"
echo "Checks failed: ${FAILED}"
echo "=============================="
[[ "$FAILED" -eq 0 && "$PASSED" -gt 0 ]]
