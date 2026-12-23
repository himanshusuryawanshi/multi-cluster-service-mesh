#!/usr/bin/env python3
"""Validate the config-sync/ GitOps directory (Stage 8 governance).

Checks (per the Stage 8 correction review):
  1. Common configuration (mesh-baseline/) carries NO cluster selector —
     it must apply to every enrolled cluster.
  2. Environment directories select EXACTLY their intended clusters using
     configsync.gke.io/cluster-name-selector (comma-separated for multiple).
  3. Selector values correspond to known Fleet membership names (= cluster
     names): development, staging, production.
  4. Multi-cluster selection parses into the expected set.

Parser limitation (stated honestly): these manifests are flat; the selector
is located via an indentation-aware scan for metadata.annotations — good for
this repository's structure, not a general YAML parser. `nomos vet
--source-format=unstructured` is the authoritative validator when the nomos
CLI is available (not installed on this machine — verified).

Exit code 0 = all checks pass.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent / "config-sync" / "namespaces"
KNOWN_CLUSTERS = {"development", "staging", "production"}

# Directory → the exact set of clusters its objects must select.
EXPECTED = {
    "mesh-baseline": set(),                    # common: no selector
    "env-development": {"development"},
    "env-staging": {"staging"},
    "env-production": {"production"},
    "env-nonprod": {"development", "staging"},  # multi-cluster selection
}

SELECTOR_KEY = "configsync.gke.io/cluster-name-selector"


def extract_selector(text: str) -> str:
    """Return the selector value, or ''.

    Finds the annotation under metadata.annotations: the annotation line must
    be indented deeper than its 'annotations:' parent and must not appear in a
    nested (deeper-indented) scope such as a pod template.
    """
    lines = text.split("\n")
    in_annotations = False
    annotations_indent = None
    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(line) - len(line.lstrip())
        if re.match(r"^annotations:\s*$", stripped):
            in_annotations = True
            annotations_indent = indent
            continue
        if in_annotations:
            if indent <= annotations_indent:  # dedent: annotations block ended
                in_annotations = False
                continue
            if stripped.startswith(f"{SELECTOR_KEY}:"):
                return stripped.split(":", 1)[1].strip().strip('"').strip("'")
    return ""


def main() -> int:
    failures = []
    checked = 0

    for env_dir, expected in EXPECTED.items():
        dir_path = ROOT / env_dir
        if not dir_path.is_dir():
            failures.append(f"{env_dir}: expected directory is missing")
            continue
        for yaml_file in sorted(dir_path.glob("*.yaml")):
            checked += 1
            selector = extract_selector(yaml_file.read_text())
            actual = {c for c in selector.split(",") if c}

            if actual != expected:
                failures.append(
                    f"{yaml_file.relative_to(ROOT.parent.parent)}: selector "
                    f"'{selector or '(none)'}' -> {actual or '(none)'}, expected {expected or '(no selector)'}"
                )
            unknown = actual - KNOWN_CLUSTERS
            if unknown:
                failures.append(
                    f"{yaml_file}: selector names {unknown} are not known Fleet memberships {KNOWN_CLUSTERS}"
                )

    # Every YAML under namespaces/ must be covered by the expectations above.
    for yaml_file in ROOT.rglob("*.yaml"):
        rel = yaml_file.relative_to(ROOT)
        top = rel.parts[0]
        if top not in EXPECTED:
            failures.append(f"{rel}: lives in an unexpected directory ({top}) — update the validator expectations")

    if failures:
        print("FAIL config-sync validation:")
        for f in failures:
            print(f"  - {f}")
        return 1

    print(f"PASS config-sync validation ({checked} manifests):")
    print("  - common config (mesh-baseline) has no selector -> applies to ALL clusters")
    for env, expected in EXPECTED.items():
        if expected:
            print(f"  - {env} -> selects exactly {sorted(expected)}")
    print(f"  - all selector values are known Fleet memberships: {sorted(KNOWN_CLUSTERS)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
