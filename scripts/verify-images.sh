#!/usr/bin/env bash
# =============================================================================
# OM-Cryfio: verify the pinned images and charts
# =============================================================================
# Checks that every image and chart pinned under `versions:` really exists at its
# official source, that every image digest still matches what the registry
# serves for that tag, and that every chart's SHA-256 (`chart_sha256:`) matches
# both the official index and the archive in build/charts/ that Terraform
# installs. Run it before a deployment and as part of the update routine
# (docs/runbooks/upgrade.md).
#
# Needs python3 with PyYAML and internet access (it is quick, a few small
# requests):
#   scripts/verify-images.sh build/local/config.yaml
# (the merged config written by `make plan PROFILE=local`)
#
# With --local-only it needs no internet and only checks the chart archives
# against the pinned SHA-256; `make cluster` runs it that way before deploying.
# CHARTS_DIR overrides the folder holding the archives.
#
# Exit status 0 when everything checks out, 1 when something is missing or
# changed.
# =============================================================================
set -euo pipefail

CONFIG="${1:?usage: verify-images.sh <merged config.yaml> [--local-only]}"
MODE="${2:-}"
CHARTS_DIR="${CHARTS_DIR:-$(cd "$(dirname "$0")/.." && pwd)/build/charts}"

if [ -n "$MODE" ] && [ "$MODE" != "--local-only" ]; then
  echo "unknown option: $MODE" >&2
  exit 2
fi

python3 - "$CONFIG" "$CHARTS_DIR" "$MODE" <<'PY'
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

import yaml


# -----------------------------------------------------------------------------
# Settings
# -----------------------------------------------------------------------------
UA = {"User-Agent": "curl/8.5.0"}   # some chart sites refuse Python's default agent

config = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
versions = config["versions"]
chart_pins = config.get("chart_sha256") or {}
charts_dir = sys.argv[2]
local_only = sys.argv[3] == "--local-only"

# Chart repositories: key in versions -> (index url, chart name)
CHARTS = {
    "cert_manager_chart": ("https://charts.jetstack.io/index.yaml", "cert-manager"),
    "cloudnative_pg_chart": ("https://cloudnative-pg.github.io/charts/index.yaml", "cloudnative-pg"),
    "plugin_barman_cloud_chart": ("https://cloudnative-pg.github.io/charts/index.yaml", "plugin-barman-cloud"),
    "kube_prometheus_stack_chart": ("https://prometheus-community.github.io/helm-charts/index.yaml", "kube-prometheus-stack"),
    "garage_chart": ("https://garagehq.deuxfleurs.fr/_helm/index.yaml", "garage"),
    "loki_chart": ("https://grafana-community.github.io/helm-charts/index.yaml", "loki"),
    "alloy_chart": ("https://grafana.github.io/helm-charts/index.yaml", "alloy"),
}

indexes = {}   # chart index files already downloaded


# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
def get(url, headers=None, method="GET"):
    req = urllib.request.Request(url, headers={**UA, **(headers or {})}, method=method)
    return urllib.request.urlopen(req, timeout=60)


# -----------------------------------------------------------------------------
# Checks: each returns (ok, detail)
# -----------------------------------------------------------------------------
def check_archive(key, version):
    """The archive Terraform installs must be exactly the pinned one."""
    name = CHARTS[key][1]
    pinned = chart_pins.get(key)
    if not pinned:
        return False, "no SHA-256 pinned under chart_sha256"
    path = os.path.join(charts_dir, f"{name}-{version}.tgz")
    if not os.path.exists(path):
        if local_only:
            return False, f"archive {name}-{version}.tgz is not in {charts_dir}"
        return True, "archive not downloaded"
    with open(path, "rb") as archive:
        actual = hashlib.sha256(archive.read()).hexdigest()
    if actual != pinned:
        return False, f"ARCHIVE DIFFERS: pinned {pinned[:12]}, file {actual[:12]}"
    return True, "archive matches " + pinned[:12]


def check_chart(key, version):
    if local_only:
        return check_archive(key, version)
    url, name = CHARTS[key]
    if url not in indexes:
        indexes[url] = yaml.safe_load(get(url).read())
    found = [e for e in indexes[url]["entries"].get(name, []) if str(e["version"]) == str(version)]
    if not found:
        return False, f"version {version} not in the {name} index"
    published = found[0]["digest"]
    if chart_pins.get(key) != published:
        return False, f"pinned SHA-256 is not the one in the {name} index ({published[:12]})"
    return check_archive(key, version)


def check_image(ref):
    m = re.match(r"^(?:(?P<host>[^/]+\.[^/]+|localhost)/)?(?P<repo>[^:@]+)(?::(?P<tag>[^@]+))?(?:@(?P<digest>.+))?$", ref)
    host = m.group("host") or "docker.io"
    repo = m.group("repo")
    tag = m.group("tag") or "latest"
    digest = m.group("digest")

    # Get a pull token from the registry.
    if host == "docker.io":
        if "/" not in repo:
            repo = "library/" + repo
        token = json.load(get(f"https://auth.docker.io/token?service=registry.docker.io&scope=repository:{repo}:pull"))["token"]
        base = "https://registry-1.docker.io"
    elif host == "ghcr.io":
        token = json.load(get(f"https://ghcr.io/token?scope=repository:{repo}:pull"))["token"]
        base = "https://ghcr.io"
    else:
        return False, f"registry {host} not supported by this script"

    accept = (
        "application/vnd.oci.image.index.v1+json, "
        "application/vnd.docker.distribution.manifest.list.v2+json, "
        "application/vnd.docker.distribution.manifest.v2+json, "
        "application/vnd.oci.image.manifest.v1+json"
    )

    # Does the pinned reference exist, and does the digest match?
    try:
        r = get(f"{base}/v2/{repo}/manifests/{digest or tag}", {"Authorization": "Bearer " + token, "Accept": accept}, "HEAD")
    except urllib.error.HTTPError as e:
        return False, f"registry answered HTTP {e.code}"
    served = r.headers.get("Docker-Content-Digest", "")
    if digest and served and served != digest:
        return False, f"digest differs: pinned {digest[:19]}, served {served[:19]}"
    if not digest:
        return True, f"{tag} exists, NOT pinned by digest (served {served[:19]})"

    # The tag must still point at the pinned digest.
    try:
        r2 = get(f"{base}/v2/{repo}/manifests/{tag}", {"Authorization": "Bearer " + token, "Accept": accept}, "HEAD")
        now = r2.headers.get("Docker-Content-Digest", "")
    except urllib.error.HTTPError:
        now = ""
    return True, "digest ok" + ("" if now == digest else f", but the tag {tag} now points elsewhere ({now[:19]})")


def check_k3s(version):
    try:
        get("https://api.github.com/repos/k3s-io/k3s/releases/tags/" + urllib.parse.quote(version, safe=""))
        return True, "release exists"
    except urllib.error.HTTPError as e:
        return False, f"GitHub answered HTTP {e.code}"


# -----------------------------------------------------------------------------
# Run every check and report
# -----------------------------------------------------------------------------
bad = 0
for key, value in versions.items():
    if local_only and key not in CHARTS:
        continue
    if value in ("", None):
        status = (False, "not pinned (empty)")
    else:
        try:
            if key == "k3s":
                status = check_k3s(value)
            elif key in CHARTS:
                status = check_chart(key, value)
            elif key.endswith("_image"):
                status = check_image(value)
            else:
                status = (True, "unknown kind, not checked")
        except Exception as e:                    # network or parse problems must not look like success
            status = (False, f"could not check: {e}")

    ok, detail = status
    bad += 0 if ok else 1
    print(f"{'OK     ' if ok else 'PROBLEM'} {key:30s} {str(value)[:48]:48s} {detail}")

print(f"\n{bad} problem(s)")
sys.exit(1 if bad else 0)
PY
