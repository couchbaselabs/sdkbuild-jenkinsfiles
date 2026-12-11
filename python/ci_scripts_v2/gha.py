#!/usr/bin/env python3
"""gha.py - the GitHub Actions ADAPTER for the Couchbase Python SDK CI-core.

The GHA counterpart of jenkins.py. Translates the vendor-NEUTRAL facts from `engine.py`
into the shapes a workflow can consume, attaching the ONE deployment-specific thing the
core deliberately does not know: runner images and container tags (CONVENTIONS.md). The
neutral core (engine.py / tasks.sh) never carries a runner label; this file is the sole
place they live for GitHub Actions.

Why an adapter at all, when tasks.sh is already vendor-neutral and runs fine on a GHA
runner: `runs-on` and `strategy.matrix` are evaluated by GitHub BEFORE any step runs, so
the fan-out has to arrive as data. A workflow cannot call into Python from an expression.
So the `setup` job runs this once, publishes one JSON blob as a job output, and every
later job reads its own slice out of it:

    stage_matrices=$(python3 gha.py matrices)     # -> $GITHUB_OUTPUT
    ...
    matrix: ${{ fromJson(needs.setup.outputs.stage_matrices).test_unit.linux }}

Everything that is WORK rather than plan goes to `./tasks.sh <stage>` exactly as it does
from the Jenkins groovy. This file shapes jobs; it never runs a build or a test.

SCOPE: pure-Python projects (PYCBAC) get `test_unit` / `test_integration`; compiled
clients (PYCBC) get `build_wheel` / `validate_wheel` / `test_wheel`, and `integration-matrix`
for real-cluster runs. For release builds, run `tasks.sh sdist` in a git checkout
and set CBCI_IS_RELEASE=true on every release job.

CLI:
    python3 gha.py matrices                 # emit the stage_matrices JSON the workflows consume
    python3 gha.py publish-config           # emit the publish plan (JSON) the publish workflow gates on
    python3 gha.py validate-input <name>    # gate the workflow_dispatch inputs for one workflow
    python3 gha.py cbdino-config <dir>      # write <dir>/cluster_def.yaml for cbdinocluster
    python3 gha.py test-matrix <plan> --api X  # a build run's wheel test cells, each with its test_api
    python3 gha.py integration-matrix <plan> --products products.yml  # wheel x server x test_api
"""

from __future__ import annotations

import argparse
import json
import os
import random
import re
import sys
from typing import Any, Dict, List, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import engine  # noqa: E402  (the neutral core; this adapter builds on it)

# ---------------------------------------------------------------------------
# Runner images: the ONE deployment-specific thing (CONVENTIONS.md)
# ---------------------------------------------------------------------------

# Abstract (platform, arch) -> GitHub-hosted runner image. The abstract keys come from the
# neutral config's `support.platforms`; the values are GitHub's own labels and exist ONLY
# here, the way _JENKINS_LABELS exists only in jenkins.py.
_GHA_RUNNERS = {
    ("linux",   "x86_64"): "ubuntu-24.04",
    ("linux",   "arm64"):  "ubuntu-24.04-arm",
    ("macos",   "x86_64"): "macos-15-intel",
    ("macos",   "arm64"):  "macos-15",
    ("windows", "x86_64"): "windows-2022",
}

# Consumer overrides. A GHA workflow needs at least ONE runner label statically in its own
# `env:` block, because the job that runs THIS script needs a runner before it can be told
# which runner to use, and `${{ env.* }}` is the only thing available that early. Rather
# than let that copy silently diverge from the table above, the env var WINS wherever it is
# set: the value in the consumer's workflow is the one that runs, and the table is the
# default for a consumer that sets nothing.
_RUNNER_ENV = {
    ("linux",   "x86_64"): "CBCI_DEFAULT_LINUX_X86_64_PLATFORM",
    ("linux",   "arm64"):  "CBCI_DEFAULT_LINUX_ARM64_PLATFORM",
    ("macos",   "x86_64"): "CBCI_DEFAULT_MACOS_X86_64_PLATFORM",
    ("macos",   "arm64"):  "CBCI_DEFAULT_MACOS_ARM64_PLATFORM",
    ("windows", "x86_64"): "CBCI_DEFAULT_WINDOWS_PLATFORM",
}

# alpine has no runner of its own: the job runs on the default linux runner and the tests
# execute inside a `python:<version>-<container>` image (docker-run-action). So the alpine
# matrix carries no `os` key, and the workflow supplies the container tag from its own env.
_GHA_CONTAINER_ENV = {"linux": "CBCI_DEFAULT_LINUX_CONTAINER", "alpine": "CBCI_DEFAULT_ALPINE_CONTAINER"}
_GHA_CONTAINERS = {"linux": "slim-bookworm", "alpine": "alpine"}

# cbdinocluster provisions containers on the runner's own docker, so the integration job is
# pinned to one linux/x86_64 cell rather than fanning out: coverage there comes from the
# server-version matrix, not from build-platform breadth (same reasoning as
# _JENKINS_INTEGRATION_LABEL). `ubuntu-latest` rather than the pinned default linux runner
# is carried over verbatim from pygha.py, so the cluster comes up on the image it always has.
_GHA_CBDINO_RUNNER = "ubuntu-latest"
_GHA_CBDINO_ARCH = "x86_64"

# Windows reports its arch the way the Python tooling on that runner does. Carried over
# from pygha.py, where `matrix.arch` is 'AMD64' and not 'x86_64', so a workflow expression
# comparing against it keeps working.
_GHA_WINDOWS_ARCH = "AMD64"

# ---------------------------------------------------------------------------
# Runner / container resolution
# ---------------------------------------------------------------------------


def _runner(platform: str, arch: str) -> str:
    """The runner image for one abstract cell: consumer env override, else the table.

    An unmapped (platform, arch) is FATAL rather than skipped. The config's support matrix
    is the statement of what this SDK claims to support, so a cell with no runner means the
    fan-out would silently omit a platform the SDK says it supports, which is the exact
    failure the neutral core's promoted-var handling also refuses to make quiet.
    """
    key = (platform, arch)
    override = os.environ.get(_RUNNER_ENV.get(key, ""))
    if override:
        return override
    label = _GHA_RUNNERS.get(key)
    if not label:
        print(f"ERROR: no GitHub runner mapped for platform={platform} arch={arch}. Either "
              f"drop it from the ci-config support matrix or add it to _GHA_RUNNERS in "
              f"gha.py (and set {_RUNNER_ENV.get(key, 'the matching CBCI_DEFAULT_* var')} "
              f"if the workflow also needs it in an expression).", file=sys.stderr)
        sys.exit(1)
    return label


def _container(platform: str) -> str:
    return os.environ.get(_GHA_CONTAINER_ENV.get(platform, "")) or _GHA_CONTAINERS.get(platform, "")


def _check_default_python(cfg: engine.Config) -> str:
    """The default interpreter, cross-checked against the workflow's own copy.

    `support.default_python` in ci-config is the v2 source of truth, but a GHA workflow also
    needs the value in an expression (`setup-python` on its single-node jobs) and so keeps
    CBCI_DEFAULT_PYTHON in its `env:` block. Two copies of one fact is exactly how the
    legacy CBCI_SUPPORTED_* vars went stale, and a mismatch here is silent: the jobs that
    read config fan out over one set of interpreters while the single-node jobs install
    another. GHA's expression syntax cannot call Python, so the duplication cannot be
    removed; making a mismatch FATAL is what makes it safe.
    """
    default = str((cfg.raw.get("support", {}) or {}).get("default_python") or "")
    declared = os.environ.get("CBCI_DEFAULT_PYTHON")
    if declared and default and declared != default:
        print(f"ERROR: CBCI_DEFAULT_PYTHON={declared} (workflow env) disagrees with "
              f"support.default_python={default} (ci-config). These must match: the "
              f"workflow uses its copy for setup-python on single-node jobs and the core "
              f"uses config everywhere else.", file=sys.stderr)
        sys.exit(1)
    return default or declared or ""


# ---------------------------------------------------------------------------
# Matrix axes
# ---------------------------------------------------------------------------


def _support(cfg: engine.Config) -> tuple:
    support = cfg.raw.get("support", {}) or {}
    return (
        [str(v) for v in support.get("python_versions", [])],
        [str(a) for a in support.get("architectures", [])],
        support.get("platforms", {}) or {},
    )


def _arches_supporting(platform: str, arches: List[str], plats_by_arch: Dict[str, Any]) -> List[str]:
    """The arches whose platform list includes `platform`, in the config's own order."""
    return [a for a in arches if platform in [str(p) for p in (plats_by_arch.get(a) or [])]]


def _os_arch_matrix(platform: str, arches: List[str], pyvers: List[str],
                    arch_label: Optional[str] = None) -> Dict[str, Any]:
    """A GHA matrix for one platform: parallel os[] / arch[] lists plus python-version[].

    GHA takes the CROSS product of every axis, so a 2-arch platform yields runner/arch pairs
    that do not exist (the arm64 runner with arch x86_64). `exclude` removes them, leaving
    exactly one job per (arch, python). This is why the axes are lists rather than an
    `include` list of whole cells: the workflow's own steps read `matrix.os`, `matrix.arch`
    and `matrix.python-version` directly, and that contract predates v2.
    """
    if not arches:
        return {}
    pairs = [(_runner(platform, a), arch_label or a) for a in arches]
    oses = list(dict.fromkeys(p[0] for p in pairs))
    arch_list = [p[1] for p in pairs]
    matrix: Dict[str, Any] = {"os": oses, "arch": arch_list, "python-version": pyvers}
    valid = set(pairs)
    exclude = [{"os": o, "arch": a} for o in oses for a in arch_list if (o, a) not in valid]
    if exclude:
        matrix["exclude"] = exclude
    return matrix


def _alpine_matrix(arches: List[str], pyvers: List[str]) -> Dict[str, Any]:
    """alpine's matrix, which carries NO `os`: the job runs on the default linux runner and
    the tests run inside a musl container, so the axes are just arch and python."""
    if not arches:
        return {}
    return {"linux-type": ["musllinux"], "arch": list(arches), "python-version": pyvers}


# ---------------------------------------------------------------------------
# Stage matrices
# ---------------------------------------------------------------------------


def _platform_group(cfg: engine.Config, platform: str) -> Dict[str, Any]:
    pyvers, arches, plats_by_arch = _support(cfg)
    supported = _arches_supporting(platform, arches, plats_by_arch)
    if platform == "alpine":
        return _alpine_matrix(supported, pyvers)
    if platform == "windows":
        return _os_arch_matrix(platform, supported, pyvers, arch_label=_GHA_WINDOWS_ARCH)
    return _os_arch_matrix(platform, supported, pyvers)


def _base_matrix(cfg: engine.Config) -> Dict[str, Any]:
    """The four platform groups plus their has_* flags.

    The flags exist because a GHA `if:` cannot ask whether a matrix is empty: an empty
    matrix is a workflow-level ERROR, not a skipped job, so each job gates itself on
    `has_<platform>` before its `strategy.matrix` is ever evaluated.
    """
    out: Dict[str, Any] = {}
    for platform in ("linux", "alpine", "macos", "windows"):
        group = _platform_group(cfg, platform)
        if group:
            out[platform] = group
        out[f"has_{platform}"] = bool(group)
    return out


def _apis_and_install_types(cfg: engine.Config) -> Dict[str, Any]:
    """Booleans, not lists: each API and install type is a separate `if:`-gated STEP inside
    one job rather than another matrix axis, which keeps the job count down (the legacy
    pygha.py carries the same note where it decided this)."""
    test = cfg.raw.get("test", {}) or {}
    apis = [str(a) for a in (test.get("apis") or [])]
    install_types = [str(t) for t in (test.get("install_types") or ["sdist", "wheel"])]
    return {
        "test_acouchbase_api": "acouchbase" in apis,
        "test_couchbase_api": "couchbase" in apis,
        "test_txcouchbase_api": "txcouchbase" in apis,
        "test_sdist_install": "sdist" in install_types,
        "test_wheel_install": "wheel" in install_types,
    }


def _pytest_block(cfg: engine.Config, stage: str, flags: Dict[str, Any]) -> Dict[str, str]:
    """The pytest cmd/opts for the APIs this run actually tests, from the neutral core's
    stage-aware resolver (engine.pytest_config), so the marker split between unit and
    integration comes from config and not from string surgery here."""
    resolved = engine.pytest_config(cfg, stage)
    block: Dict[str, str] = {}
    for api in ("acouchbase", "couchbase", "txcouchbase"):
        if not flags.get(f"test_{api}_api"):
            continue
        cmd = resolved.get(f"{api}_cmd")
        if cmd:
            block[f"{api}_cmd"] = cmd
            block[f"{api}_opts"] = resolved.get(f"{api}_opts", "")
    return block


def _install_cmd() -> Optional[str]:
    """The pip install flags for a verify-release run, which installs the PUBLISHED package
    from an index by name instead of from a local artifact. Absent outside that workflow."""
    index = (os.environ.get("CBCI_PACKAGING_INDEX") or "").upper()
    if index == "TEST_PYPI":
        return "install -i https://test.pypi.org/simple/ --extra-index-url https://pypi.org/simple"
    if index == "PYPI":
        return "install"
    return None


def _cbdino_dict(cfg: engine.Config) -> Dict[str, Any]:
    integration = (cfg.raw.get("test", {}) or {}).get("integration", {}) or {}
    cbdino = integration.get("cbdino", {}) or {}
    out: Dict[str, Any] = {
        "num_nodes": integration.get("num_nodes", 3),
        "version": str(cbdino.get("version") or ""),
    }
    for key in ("image", "use_load_balancer", "use_dns", "use_dino_certs"):
        if cbdino.get(key) is not None:
            out[key] = cbdino[key]
    return out


def _test_config_dict(cfg: engine.Config) -> Dict[str, str]:
    """The {PREFIX}_* env the integration job exports before re-rendering test_config.ini.

    Only the settings a workflow can supply from OUTSIDE the cluster; the endpoint itself
    arrives later as CBDC_CONNSTR, which engine's ini renderer reads directly. Empty when
    the run has no usable credentials, which is what `skip_integration` then reports.
    """
    prefix = engine.resolve_project(cfg)
    integration = (cfg.raw.get("test", {}) or {}).get("integration", {}) or {}
    scheme = os.environ.get(f"{prefix}_SCHEME", "https")
    username = os.environ.get(f"{prefix}_USERNAME", "Administrator")
    password = os.environ.get(f"{prefix}_PASSWORD", "password")
    host = os.environ.get(f"{prefix}_HOST")
    if not (scheme and username and password):
        return {}
    out = {
        f"{prefix}_SCHEME": scheme,
        f"{prefix}_USERNAME": username,
        f"{prefix}_PASSWORD": password,
    }
    if host:
        out[f"{prefix}_HOST"] = host
    port = os.environ.get(f"{prefix}_PORT")
    if port:
        out[f"{prefix}_PORT"] = port
    fqdn = os.environ.get(f"{prefix}_FQDN") or _sample_fqdn(integration)
    if fqdn:
        out[f"{prefix}_FQDN"] = fqdn
    return out


def _sample_fqdn(integration: Dict[str, Any]) -> Optional[str]:
    """The default collection the integration suite queries, derived from the sample bucket
    the cluster spec loads. `travel-sample` ships an `inventory.airline` collection, which is
    what the legacy workflow hard-coded as PYCBAC_FQDN."""
    samples = [str(b) for b in (integration.get("sample_buckets") or [])]
    return "travel-sample.inventory.airline" if "travel-sample" in samples else None


def _test_unit(cfg: engine.Config) -> Dict[str, Any]:
    matrix = _base_matrix(cfg)
    flags = _apis_and_install_types(cfg)
    matrix.update(flags)
    pytest_block = _pytest_block(cfg, "unit", flags)
    if pytest_block:
        matrix["pytest"] = pytest_block
    install_cmd = _install_cmd()
    if install_cmd is not None:
        matrix["install_cmd"] = install_cmd
    return matrix


def _test_integration(cfg: engine.Config) -> Dict[str, Any]:
    test = cfg.raw.get("test", {}) or {}
    matrix = _base_matrix(cfg)
    flags = _apis_and_install_types(cfg)
    matrix.update(flags)

    skip_cbdino = bool(test.get("skip_cbdino", False))
    skip_integration = bool(test.get("skip_integration", False))

    # The cbdino cell is pinned rather than derived: see _GHA_CBDINO_RUNNER. It reuses the
    # linux group's python axis so the cluster is exercised on every supported interpreter.
    linux = matrix.get("linux") or {}
    has_cbdino = bool(linux) and not skip_cbdino
    if has_cbdino:
        matrix["linux_cbdino"] = {
            "os": [_GHA_CBDINO_RUNNER],
            "arch": [_GHA_CBDINO_ARCH],
            "python-version": list(linux.get("python-version") or []),
        }
        matrix["cbdino_config"] = _cbdino_dict(cfg)
    matrix["has_linux_cbdino"] = has_cbdino
    matrix["skip_cbdino"] = skip_cbdino

    test_config = {} if skip_integration else _test_config_dict(cfg)
    if not skip_integration and not test_config:
        # Reported, not inferred later: without credentials the integration jobs would start
        # and then fail at connect time, which reads as a product failure rather than a
        # missing input.
        print("WARNING: skip_integration is false but the run has no usable cluster "
              "credentials; skipping integration.", file=sys.stderr)
        skip_integration = True
    matrix["skip_integration"] = skip_integration
    if test_config:
        matrix["test_config"] = test_config

    pytest_block = _pytest_block(cfg, "integration", flags)
    if pytest_block:
        matrix["pytest"] = pytest_block
    install_cmd = _install_cmd()
    if install_cmd is not None:
        matrix["install_cmd"] = install_cmd
    return matrix


# Must match the families `tasks.sh image` derives, so the tag it builds is the one consumed.
_LIBC_FAMILY = {"manylinux": "manylinux2014", "musllinux": "musllinux_1_2"}


def _norm_arch(arch: str) -> str:
    return "aarch64" if arch in ("arm64", "aarch64") else "x86_64"


def _build_cell(unit: Dict[str, Any], archive_debug: bool) -> Dict[str, Any]:
    """One `build_wheel` cell: the neutral unit plus runner, image, artifact name and
    whether to upload debug symbols.

    `arch` stays neutral (not Windows' AMD64): it becomes CBCI_BUILD_ARCH. alpine builds in
    a musllinux container on the linux runner.
    """
    platform, arch, libc = unit["platform"], unit["arch"], unit.get("libc")
    cell: Dict[str, Any] = {"os": _runner("linux" if platform == "alpine" else platform, arch)}
    cell.update({k: unit[k] for k in ("platform", "arch", "libc", "abi3", "python", "build_python")
                 if k in unit})
    family = _LIBC_FAMILY.get(libc or "")
    if family:
        norm = _norm_arch(arch)
        cell["image"] = f"couchbase/pycbc-ci-{family}_{norm}:local"
        cell["image_var"] = f"CBCI_{(libc or '').upper()}_{norm.upper()}_IMAGE"
    cell["artifact"] = "-".join(p for p in ("wheel", platform, libc, arch, unit.get("python")) if p)
    cell["archive_debug"] = archive_debug
    return cell


def _check_cell(unit: Dict[str, Any]) -> Dict[str, Any]:
    """One `validate_wheel` cell: the neutral validate unit plus its runner."""
    platform, arch = unit["platform"], unit["arch"]
    cell: Dict[str, Any] = {"os": _runner("linux" if platform == "alpine" else platform, arch)}
    cell.update({k: unit[k] for k in ("platform", "arch", "libc", "python", "install_type")
                 if k in unit})
    return cell


# Hosted macOS runners are scarce: a cell can wait ~20 minutes for one and then be cancelled,
# which fails the whole build_wheels run. Validate there is a smoke check on the lowest and
# highest python of each (platform, arch, libc, install_type) group, here and in
# verify_release; test cells keep every python. Builds are never trimmed.
_SMOKE_VALIDATE_PLATFORMS = ("macos",)


def _smoke_validate(cells: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Drop the middle pythons from validate cells on _SMOKE_VALIDATE_PLATFORMS, keeping order."""
    groups: Dict[tuple, List[str]] = {}
    for c in cells:
        if c["platform"] in _SMOKE_VALIDATE_PLATFORMS:
            key = (c["platform"], c["arch"], c.get("libc"), c.get("install_type"))
            groups.setdefault(key, []).append(str(c["python"]))
    keep = {k: {min(v, key=_version_key), max(v, key=_version_key)} for k, v in groups.items()}
    out = []
    for c in cells:
        key = (c["platform"], c["arch"], c.get("libc"), c.get("install_type"))
        if key not in keep or str(c["python"]) in keep[key]:
            out.append(c)
    return out


def _compiled_stages(cfg: engine.Config) -> Dict[str, Any]:
    """`build_wheel`, `validate_wheel` and `test_wheel` as `include` lists, each with a
    has_* flag (an empty matrix is a workflow error).

    Wheel-install validate and test cells carry `wheel_artifact`, the build cell that made
    their wheel, so they install that wheel and never one of their own. alpine cells need a
    musl container, which the workflow supplies. Test cells run against the mock unless the
    workflow points CBCI_TEST_CLUSTER at a real cluster.
    """
    plan = engine.build_plan(cfg)
    abi3 = bool((cfg.raw.get("build", {}) or {}).get("abi3", False))
    archive_debug = engine.archive_debug_symbols(cfg)
    builds = [_build_cell(u, archive_debug) for u in plan["build"]["units"]]
    by_key = {(c["platform"], c["arch"], c.get("libc"), c.get("python")): c["artifact"] for c in builds}

    def _paired(units: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
        cells = []
        for u in units:
            cell = _check_cell(u)
            key = (u["platform"], u["arch"], u.get("libc"), None if abi3 else u.get("python"))
            artifact = by_key.get(key)
            if artifact is None:
                _fail(f"cell {cell} has no build unit producing its wheel")
            if u.get("install_type") == "wheel":
                cell["wheel_artifact"] = artifact
            cells.append(cell)
        return cells

    checks = _smoke_validate(_paired(plan["validate"]["units"]))
    tests = _paired(plan["test"]["units"])
    return {
        "build_wheel": {"include": builds, "has_build_wheel": bool(builds)},
        "validate_wheel": {"include": checks, "has_validate_wheel": bool(checks)},
        "test_wheel": {"include": tests, "has_test_wheel": bool(tests)},
    }


# `auto` (or blank): default_api everywhere plus each other API the checkout allows on one
# cell. `scheduled`: the day's rotation everywhere. `all`: every API everywhere.
TEST_API_MODES = ("auto", "scheduled", "all") + engine.TEST_APIS


def _api_anchor(cells: List[Dict[str, Any]]) -> Dict[str, Any]:
    """The cell that carries the non-default APIs in `auto` mode: linux x86_64 on its newest
    python, else the first cell."""
    def _ver(cell: Dict[str, Any]) -> tuple:
        return tuple(int(p) for p in re.findall(r"\d+", str(cell.get("python") or "")))
    linux = [c for c in cells if c.get("platform") == "linux" and c.get("arch") == "x86_64"]
    return max(linux, key=_ver) if linux else cells[0]


def api_matrix(cells: List[Dict[str, Any]], api: str = "",
                config_path: Optional[str] = None,
                anchor: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    """The test cells, each with the `test_api` it runs (the cell's CBCI_TEST_API).

    Resolved once here, not per cell, so every cell of a `scheduled` run agrees on the day.
    `auto` gates the extra APIs on engine.auto_apis, so a checkout from before the test
    rewrite gets only default_api. A named API or `all` is honored on any checkout.
    `anchor` is the cell that carries the extra APIs in `auto` mode (default: _api_anchor)."""
    cfg = engine.load_config(config_path)
    mode = (api or "auto").strip().lower()
    if mode not in TEST_API_MODES:
        _fail(f"invalid test api {api!r} (expected one of: {', '.join(TEST_API_MODES)})")
    pytest_cfg = engine.pytest_config(cfg)
    configured = [a for a in engine.TEST_APIS if pytest_cfg.get(f"{a}_cmd")]
    if not configured:
        _fail("test.pytest configures no {api}_cmd")
    default = (pytest_cfg.get("default_api") or "").strip().lower()

    if mode in engine.TEST_APIS:
        if mode not in configured:
            _fail(f"test api {mode!r} has no test.pytest.{mode}_cmd")
        everywhere, anchored = [mode], []
    elif mode == "all" or not default:
        everywhere, anchored = configured, []
    elif mode == "scheduled":
        allowed = engine.auto_apis(cfg)
        day_api = engine.scheduled_api(cfg)
        everywhere, anchored = [day_api if day_api in allowed else allowed[0]], []
    else:
        everywhere = [default]
        anchored = [a for a in engine.auto_apis(cfg) if a != default]

    include = [dict(c, test_api=a) for a in everywhere for c in cells]
    if cells and anchored:
        anchor = anchor or _api_anchor(cells)
        include += [dict(anchor, test_api=a) for a in anchored]
    return {"include": include, "has_test": bool(include)}


def api_matrix_from_plan(plan_path: str, api: str = "",
                          config_path: Optional[str] = None) -> Dict[str, Any]:
    """api_matrix over a build run's matrices.json: its wheel-install test cells (the
    validate cells for runs from before test_wheel existed)."""
    with open(plan_path, encoding="utf-8") as fh:
        plan = json.load(fh)
    stage = plan.get("test_wheel") or plan.get("validate_wheel") or {}
    cells = [c for c in stage.get("include") or [] if c.get("install_type") == "wheel"]
    return api_matrix(cells, api, config_path)


# ---------------------------------------------------------------------------
# Integration: wheel x server version x test_api, each cell on its own cbdinocluster
# ---------------------------------------------------------------------------

# A cb-alias name (`<minor>-<channel>`, e.g. 7.6-release, 8.5-stable), and the exact version
# cbdinocluster takes. A `-release` alias resolves to a GA version from Docker Hub; any other
# channel resolves to a `<version>-<build>` that only ghcr.io/cb-vanilla serves.
_SERVER_ALIAS = re.compile(r"^(\d+\.\d+)-([a-z]+)$")
_SERVER_VERSION = re.compile(r"^\d+\.\d+\.\d+(-\d+)?$")


def _split_list(value: Optional[str]) -> List[str]:
    return [v.strip() for v in (value or "").replace(",", " ").split() if v.strip()]


def _version_key(version: str) -> tuple:
    return tuple(int(p) for p in re.findall(r"\d+", version))


def resolve_server_version(name: str, products: Dict[str, Any]) -> str:
    """An exact version passes through; an alias resolves through cb-alias' products.yml
    (`couchbase-server.<minor>.<channel>`)."""
    if _SERVER_VERSION.match(name):
        return name
    m = _SERVER_ALIAS.match(name)
    if not m:
        _fail(f"server version {name!r} is neither <minor>-<channel> (7.6-release) "
              f"nor an exact version (8.0.4, 8.5.0-1577)")
    minor, channel = m.groups()
    version = ((products.get("couchbase-server") or {}).get(minor) or {}).get(channel)
    if not version:
        _fail(f"cb-alias has no couchbase-server {minor} {channel} version")
    return str(version)


def _integration_server_names(spec: Dict[str, Any], pin: List[str], channels: List[str],
                              rng: random.Random) -> List[str]:
    """The server names a run tests: the pin as given, else test.integration.server_versions
    with each group narrowed to `channels` (aliases only) and then, under version_subset, one
    picked per group. A group the filter empties is dropped."""
    if pin:
        return pin
    names: List[str] = []
    for group in spec.get("server_versions") or []:
        kept = [n for n in group
                if not channels or not _SERVER_ALIAS.match(n) or _SERVER_ALIAS.match(n).group(2) in channels]
        if not kept:
            print(f"[integration-matrix] {group}: no {'/'.join(channels)} version, skipped",
                  file=sys.stderr)
            continue
        names.extend([rng.choice(kept)] if spec.get("version_subset", True) else kept)
    return names


def _integration_pythons(cells: List[Dict[str, Any]], pin: List[str],
                         rng: random.Random) -> List[Dict[str, Any]]:
    """The wheel cells to test: the pinned pythons, else the oldest or newest at random (a
    cluster per python is the expensive part, and the ends are where a regression shows)."""
    if pin:
        chosen = [c for c in cells if c.get("python") in pin]
        missing = sorted(set(pin) - {c.get("python") for c in chosen})
        if missing:
            _fail(f"the plan has no linux x86_64 wheel cell for python {', '.join(missing)}")
        return chosen
    ordered = sorted(cells, key=lambda c: _version_key(str(c.get("python") or "")))
    return [rng.choice([ordered[0], ordered[-1]])] if len(ordered) > 1 else ordered


def integration_matrix(plan_path: str, products_path: str, api: str = "",
                       server_versions: str = "", python_versions: str = "",
                       config_path: Optional[str] = None,
                       rng: Optional[random.Random] = None) -> Dict[str, Any]:
    """The integration cells for a build run: its linux x86_64 manylinux wheel, crossed with
    the server versions, each with the `test_api` it runs (api_matrix; `auto` puts the extra
    APIs on the newest server).

    CBCI_SERVER_CHANNELS (comma list, e.g. `release`) keeps only those cb-alias channels from
    the config, for a repository that cannot pull ghcr.io/cb-vanilla. `server_versions`
    replaces the config list for one run and ignores the channel filter."""
    cfg = engine.load_config(config_path)
    test = cfg.raw.get("test", {}) or {}
    rng = rng or random.Random()
    if test.get("skip_cbdino"):
        print("[integration-matrix] test.skip_cbdino is set: nothing to run", file=sys.stderr)
        return {"include": [], "has_test": False}

    with open(plan_path, encoding="utf-8") as fh:
        plan = json.load(fh)
    stage = plan.get("test_wheel") or plan.get("validate_wheel") or {}
    wheels = [c for c in stage.get("include") or []
              if c.get("install_type") == "wheel" and c.get("platform") == "linux"
              and c.get("arch") == _GHA_CBDINO_ARCH]
    if not wheels:
        _fail(f"{plan_path} has no linux {_GHA_CBDINO_ARCH} wheel cell")
    wheels = _integration_pythons(wheels, _split_list(python_versions), rng)

    spec = test.get("integration", {}) or {}
    names = _integration_server_names(spec, _split_list(server_versions),
                                      _split_list(os.environ.get("CBCI_SERVER_CHANNELS")), rng)
    if not names:
        _fail("no server version to test")
    products = engine._load_yaml(products_path)
    servers: Dict[str, str] = {}
    for name in names:
        servers.setdefault(resolve_server_version(name, products), name)
    ordered = sorted(servers, key=_version_key)
    for version in ordered:
        print(f"[integration-matrix] {servers[version]} -> {version}", file=sys.stderr)

    # Two replicas as Jenkins sets on its bucket, capped by the nodes there are to hold them.
    cluster = {
        "num_replicas": min(2, max(0, int(spec.get("num_nodes", 3)) - 1)),
        "buckets": " ".join(str(b) for b in spec.get("buckets") or ["default"]),
        "sample_buckets": " ".join(str(b) for b in spec.get("sample_buckets") or []),
        "developer_preview": bool(spec.get("developer_preview", False)),
    }
    cells = [dict(w, os=_GHA_CBDINO_RUNNER, server=servers[v], server_version=v, **cluster)
             for w in wheels for v in ordered]
    newest = [c for c in cells if c["server_version"] == ordered[-1]]
    return api_matrix(cells, api, config_path, anchor=_api_anchor(newest))


def matrices(config_path: Optional[str] = None) -> Dict[str, Any]:
    """The `stage_matrices` blob the workflows consume, one key per stage."""
    cfg = engine.load_config(config_path)
    _check_default_python(cfg)
    if engine.resolve_project(cfg) in engine.PURE_PYTHON_PROJECTS:
        return {"test_unit": _test_unit(cfg), "test_integration": _test_integration(cfg)}
    return _compiled_stages(cfg)


def verify_matrix(config_path: Optional[str] = None) -> Dict[str, Any]:
    """`verify_release` cells: one per (platform, arch, libc, python) of the validate plan,
    each installing the PUBLISHED wheel from CBCI_PACKAGING_INDEX through `tasks.sh validate`.

    One install_type per run, CBCI_INSTALL_TYPE: `wheel` (default) installs wheels only,
    `sdist` builds the published sdist instead. An index install goes by package name, so
    the validate plan's per-install_type cells would be duplicates. macOS is trimmed to the
    lowest and highest python, as in build_wheels' validate, so runner scarcity cannot fail
    a verify.
    """
    install_type = (os.environ.get("CBCI_INSTALL_TYPE") or "wheel").strip().lower()
    if install_type not in ("wheel", "sdist"):
        _fail(f"verify-matrix: CBCI_INSTALL_TYPE must be wheel or sdist (got {install_type!r})")
    cfg = engine.load_config(config_path)
    _check_default_python(cfg)
    if engine.resolve_project(cfg) in engine.PURE_PYTHON_PROJECTS:
        _fail("verify-matrix is for compiled projects; a pure-Python project verifies its one wheel")
    seen: set = set()
    cells: List[Dict[str, Any]] = []
    for u in engine.build_plan(cfg)["validate"]["units"]:
        key = (u["platform"], u["arch"], u.get("libc"), u["python"])
        if key in seen:
            continue
        seen.add(key)
        cells.append(dict(_check_cell(u), install_type=install_type))
    cells = _smoke_validate(cells)
    return {"include": cells, "has_verify": bool(cells)}


# ---------------------------------------------------------------------------
# Publish plan
# ---------------------------------------------------------------------------


_PUBLISH_TARGETS = ("both", "pypi", "test_pypi")


def _apply_publish_target(flags: Dict[str, bool]) -> Dict[str, bool]:
    """Narrow the index flags to CBCI_PUBLISH_TARGET (the publish workflow's choice input).

    Empty or `both` leaves the config's flags as they are. `pypi` drops TestPyPI. `test_pypi`
    drops PyPI and the API docs too: the docs are published for a version on PyPI, and a
    TestPyPI-only run (an RC rehearsal, a trusted-publishing check) puts nothing there.

    Like the promoted vars, this narrows only. Naming an index the config already turned off
    is fatal rather than a run that publishes nothing and still reports green.
    """
    target = (os.environ.get("CBCI_PUBLISH_TARGET") or "").strip().lower()
    if target in ("", "both"):
        return flags
    if target not in _PUBLISH_TARGETS:
        _fail(f"CBCI_PUBLISH_TARGET must be one of {list(_PUBLISH_TARGETS)}; got: {target}")
    want = "publish_pypi" if target == "pypi" else "publish_test_pypi"
    if not flags[want]:
        _fail(f"CBCI_PUBLISH_TARGET={target}, but the merged config sets {want}: false, "
              f"so the run would publish nothing")
    out = dict(flags)
    if target == "pypi":
        out["publish_test_pypi"] = False
    else:
        out["publish_pypi"] = False
        out["publish_api_docs"] = False
    return out


def publish_config(config_path: Optional[str] = None) -> Dict[str, Any]:
    """Which publish jobs this run should execute, as the `{"publish_config": {...}}` blob
    the publish workflow reads at `fromJson(...).publish_config.<key>`.

    Adapter work, not `tasks.sh publish`: this decides WHETHER each destination runs, and
    the decision gates GHA jobs by `if:` before any step of theirs starts. `tasks.sh publish`
    is the thing that actually uploads, and it runs later, inside the jobs this enables.

    The four booleans come from the merged ci-config `publish` block (so CBCI_CONFIG_OVERRIDE
    reaches them like anything else); dry-run additionally honours CBCI_PUBLISH_DRY_RUN,
    resolved by the core, and the two index flags are then narrowed by CBCI_PUBLISH_TARGET
    (see _apply_publish_target). The last two are pure GHA plumbing:

      set_git_tag   the version to tag, empty when this is not a release
      tests_run_id  a previous tests run to reuse instead of re-running the suite
    """
    cfg = engine.load_config(config_path)
    pub = cfg.raw.get("publish", {}) or {}
    # Via publish_env rather than the raw key, so dry-run has exactly one resolution path
    # (config, then CBCI_PUBLISH_DRY_RUN) shared with the stage that performs the upload.
    dry_run = engine.publish_env(cfg).get("CBCI_PUBLISH_DRY_RUN") == "true"
    flags = _apply_publish_target({
        "publish_pypi": bool(pub.get("publish_pypi", True)),
        "publish_test_pypi": bool(pub.get("publish_test_pypi", True)),
        "publish_api_docs": bool(pub.get("publish_api_docs", True)),
    })
    return {
        "publish_config": {
            **flags,
            "publish_dry_run": dry_run,
            # Empty string, not null: the workflow compares with `!= ''` in an expression,
            # where a JSON null renders as the literal "null" and reads as set.
            "set_git_tag": os.environ.get("CBCI_VERSION") or "",
            "tests_run_id": os.environ.get("CBCI_TESTS_RUN_ID") or "",
            **_release_facts(),
        }
    }


def _release_facts() -> Dict[str, Any]:
    """`release_version` (the PEP 440 form, also the tag name) and `prerelease` for
    CBCI_VERSION; empty and false when it is unset."""
    raw = os.environ.get("CBCI_VERSION") or ""
    if not raw:
        return {"release_version": "", "prerelease": False}
    try:
        return {"release_version": engine.release_version(raw), "prerelease": engine.is_prerelease(raw)}
    except ValueError as err:
        _fail(str(err))
        raise  # unreachable: _fail exits


# ---------------------------------------------------------------------------
# workflow_dispatch input gating
# ---------------------------------------------------------------------------

_SHA_RE = re.compile(r"^[0-9a-f]{40}$")
_VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+(-(alpha|beta|rc|dev|post)[0-9]+)?$")
# What is on the index and in the tag name, e.g. 4.8.0rc1. verify_release takes either form.
_PEP440_VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+((a|b|rc)[0-9]+|\.(dev|post)[0-9]+)?$")
_PACKAGING_INDEXES = ("PYPI", "TEST_PYPI")

# Which workflows this project's inputs are gated for, per project. Keyed by the workflow's
# `name:`, which is what `${{ github.workflow }}` expands to. Ported from the legacy
# gha.sh validate_<project>_input, and per-project because the names differ (PYCBC's build
# workflow is `build_wheels`, PYCBAC's is `tests`).
_RELEASE_WORKFLOWS = {"PYCBAC": ("tests", "publish"), "PYCBC": ("build_wheels", "publish")}
_VERIFY_WORKFLOW = "verify_release"


def _fail(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def _require_sha() -> None:
    sha = os.environ.get("CBCI_SHA") or ""
    if not sha:
        _fail("must provide a SHA (CBCI_SHA)")
    if not _SHA_RE.match(sha):
        _fail(f"invalid SHA: {sha} (want 40 lowercase hex characters)")


def _require_version(allow_pep440: bool = False) -> None:
    version = os.environ.get("CBCI_VERSION") or ""
    if not version:
        _fail("must provide a version (CBCI_VERSION)")
    if not (_VERSION_RE.match(version) or (allow_pep440 and _PEP440_VERSION_RE.match(version))):
        _fail(f"invalid version: {version}")


def validate_input(workflow: str, config_path: Optional[str] = None) -> None:
    """Gate one workflow's `workflow_dispatch` inputs before anything else runs.

    This is adapter work, not core work: the inputs are GHA's own (`github.workflow`,
    workflow_dispatch fields), and the rules are about the SHAPE of a dispatch rather than
    about the build. `engine.py validate-config` gates the config; this gates the request.
    """
    cfg = engine.load_config(config_path)
    project = engine.resolve_project(cfg)
    release_workflows = _RELEASE_WORKFLOWS.get(project)
    if release_workflows is None:
        _fail(f"no workflow-input rules for project {project}; add them to _RELEASE_WORKFLOWS "
              f"in gha.py")

    if workflow in release_workflows:
        # A non-release run takes whatever HEAD it was triggered on: nothing to check. A
        # release run publishes under an exact version from an exact commit, so both are
        # required and both are format-checked.
        if (os.environ.get("CBCI_IS_RELEASE") or "").lower() == "true":
            _require_sha()
            _require_version()
    elif workflow == _VERIFY_WORKFLOW:
        _require_version(allow_pep440=True)
        _require_sha()
        index = os.environ.get("CBCI_PACKAGING_INDEX") or ""
        if not index:
            _fail("must provide a packaging index (CBCI_PACKAGING_INDEX)")
        if index not in _PACKAGING_INDEXES:
            _fail(f"packaging index must be one of {list(_PACKAGING_INDEXES)}; got: {index}")
    else:
        known = list(release_workflows) + [_VERIFY_WORKFLOW]
        _fail(f"invalid workflow for project {project}: {workflow} (known: {known})")

    print(f"input OK: project={project} workflow={workflow} "
          f"is_release={os.environ.get('CBCI_IS_RELEASE') or 'false'}")


# ---------------------------------------------------------------------------
# cbdinocluster cluster definition
# ---------------------------------------------------------------------------


def cbdino_config_yaml(cfg: engine.Config) -> str:
    """Render the cbdinocluster `--def-file` for this project's integration cluster.

    cbdinocluster is GHA's realization of the neutral `test.integration` spec (Jenkins
    realizes the same spec with cbdyncluster), so its on-disk format belongs here and not
    in the core. `columnar: true` selects the analytics/columnar server topology and is the
    server-side flag name, which the product rename does not touch.
    """
    integration = (cfg.raw.get("test", {}) or {}).get("integration", {}) or {}
    cbdino = integration.get("cbdino", {}) or {}
    is_analytics = engine.resolve_project(cfg) == "PYCBAC"

    lines: List[str] = []
    if is_analytics:
        lines.append("columnar: true")
    lines.append("nodes:")
    lines.append(f"  - count: {integration.get('num_nodes', 3)}")
    lines.append(f"    version: {cbdino.get('version', '')}")
    if cbdino.get("image") is not None:
        lines.append("    docker:")
        lines.append(f"      image: {cbdino['image']}")
    if is_analytics:
        lines.append("docker:")
        for key, name in (("use_load_balancer", "load-balancer"),
                          ("use_dns", "use-dns"),
                          ("use_dino_certs", "use-dino-certs")):
            if cbdino.get(key) is not None:
                lines.append(f"  {name}: {'true' if cbdino[key] else 'false'}")
    lines.append("")
    return "\n".join(lines)


# How long cbdinocluster keeps an integration cluster if the job dies before removing it.
_CBDINO_EXPIRY = "3h"


def _server_services(version: str, num_nodes: int) -> List[List[str]]:
    """Services per node: the same split Jenkins gives cbdyncluster (_cbdyn_topology), so
    both CIs test the same placement. Nodes past the split repeat its first entry; fewer
    nodes fold the rest into the last one."""
    major = _version_key(version)[:2]
    if major >= (7, 0):
        split = [["kv", "index", "n1ql"], ["kv", "index", "n1ql", "eventing"],
                 ["kv", "index", "n1ql", "fts", "cbas"]]
    else:
        split = [["kv", "index", "n1ql"], ["kv", "index", "n1ql"],
                 ["kv", "index", "n1ql", "fts", "cbas"]]
    n = max(1, num_nodes)
    nodes = split[:n] + [split[0]] * (n - len(split))
    for extra in split[n:]:
        nodes[-1] = nodes[-1] + [s for s in extra if s not in nodes[-1]]
    return nodes


def cbdino_server_def(cfg: engine.Config, version: str) -> str:
    """The cbdinocluster definition for one integration cell of a compiled client: the
    test.integration topology on server `version` (exact, see resolve_server_version)."""
    integration = (cfg.raw.get("test", {}) or {}).get("integration", {}) or {}
    lines = ["nodes:"]
    for services in _server_services(version, int(integration.get("num_nodes", 3))):
        lines += ["  - count: 1", f"    version: {version}", "    services:"]
        lines += [f"      - {s}" for s in services]
    lines += ["docker:", f"  kv-memory: {int(integration.get('ram_quota', 2048))}"]
    if integration.get("fts_quota"):
        lines.append(f"  fts-memory: {int(integration['fts_quota'])}")
    lines += [f"expiry: {_CBDINO_EXPIRY}", ""]
    return "\n".join(lines)


def write_cbdino_config(output_dir: str, config_path: Optional[str] = None,
                        server_version: str = "") -> str:
    cfg = engine.load_config(config_path)
    if not os.path.isdir(output_dir):
        _fail(f"not a directory: {output_dir}")
    if server_version and not _SERVER_VERSION.match(server_version):
        _fail(f"cbdinocluster needs an exact server version, got {server_version!r}")
    target = os.path.join(os.path.abspath(output_dir), "cluster_def.yaml")
    with open(target, "w") as f:
        f.write(cbdino_server_def(cfg, server_version) if server_version
                else cbdino_config_yaml(cfg))
    return target


# ---------------------------------------------------------------------------
# CLI dispatch
# ---------------------------------------------------------------------------


# Failed and errored tests listed in one cell's summary; the rest are only counted.
_JUNIT_SUMMARY_MAX_ROWS = 100


def _md_cell(text: str, limit: int = 200) -> str:
    """One line of `text`, short enough and escaped for a markdown table cell."""
    line = " ".join((text or "").split())
    if len(line) > limit:
        line = line[:limit - 3] + "..."
    return line.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("|", "\\|")


def junit_summary(paths: List[str], title: str) -> str:
    """Markdown for $GITHUB_STEP_SUMMARY from pytest junit XML: a counts table, then the
    failed and errored tests in a collapsed list. `paths` are files or directories of
    *.xml; a cell with no results says so instead of failing the step."""
    import xml.etree.ElementTree as ET

    files: List[str] = []
    for path in paths:
        if os.path.isdir(path):
            files += sorted(os.path.join(path, f) for f in os.listdir(path) if f.endswith(".xml"))
        elif os.path.isfile(path):
            files.append(path)
    counts = {"tests": 0, "passed": 0, "failed": 0, "errored": 0, "skipped": 0, "xfailed": 0}
    problems: List[tuple] = []
    seconds = 0.0
    for f in files:
        try:
            root = ET.parse(f).getroot()
        except ET.ParseError as exc:
            problems.append(("unreadable", os.path.basename(f), str(exc)))
            continue
        for suite in root.iter("testsuite"):
            seconds += float(suite.get("time") or 0)
        for case in root.iter("testcase"):
            counts["tests"] += 1
            name = "::".join(p for p in (case.get("classname"), case.get("name")) if p)
            failure, error, skipped = case.find("failure"), case.find("error"), case.find("skipped")
            if failure is not None or error is not None:
                kind, node = ("failed", failure) if failure is not None else ("errored", error)
                counts[kind] += 1
                problems.append((kind, name, node.get("message") or (node.text or "")))
            elif skipped is not None:
                counts["xfailed" if skipped.get("type") == "pytest.xfail" else "skipped"] += 1
            else:
                counts["passed"] += 1

    if not files:
        return f"#### {title}: no results\n\nNo junit XML was written; see the job log.\n"
    bad = counts["failed"] + counts["errored"]
    status = f"FAIL ({bad}/{counts['tests']} failed)" if bad else f"PASS ({counts['tests']} tests)"
    cols = list(counts)
    lines = [f"#### {title}: {status}", "",
             "| " + " | ".join(cols) + " | time |",
             "|" + "---:|" * (len(cols) + 1),
             "| " + " | ".join(str(counts[c]) for c in cols) + f" | {seconds:.0f}s |", ""]
    if problems:
        lines += ["<details><summary>Failed and errored tests</summary>", "",
                  "| result | test | message |", "|---|---|---|"]
        for kind, name, message in problems[:_JUNIT_SUMMARY_MAX_ROWS]:
            lines.append(f"| {kind} | `{_md_cell(name, 300)}` | {_md_cell(message)} |")
        if len(problems) > _JUNIT_SUMMARY_MAX_ROWS:
            lines.append(f"| | {len(problems) - _JUNIT_SUMMARY_MAX_ROWS} more; see the junit artifact | |")
        lines += ["", "</details>", ""]
    return "\n".join(lines)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="gha.py",
                                     description="GitHub Actions adapter for the Couchbase Python SDK CI core")
    parser.add_argument("--config", help="path to ci-config.yaml (default: alongside engine.py)")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("matrices", help="emit the stage_matrices JSON the workflows consume")
    sub.add_parser("publish-config", help="emit the publish plan (JSON) the publish workflow gates on")
    sub.add_parser("verify-matrix", help="emit the verify_release cells (JSON)")
    sub.add_parser("release-version", help="emit CBCI_VERSION's PEP 440 form and prerelease flag (JSON)")

    p_validate = sub.add_parser("validate-input", help="gate one workflow's dispatch inputs")
    p_validate.add_argument("workflow", help="the workflow name (${{ github.workflow }})")

    p_cbdino = sub.add_parser("cbdino-config", help="write cluster_def.yaml for cbdinocluster")
    p_cbdino.add_argument("output_dir", help="directory to write cluster_def.yaml into")
    p_cbdino.add_argument("--server-version", default="",
                          help="an integration cell's exact server version (compiled client)")

    p_tm = sub.add_parser("test-matrix",
                          help="emit a build run's wheel test cells, each with its test_api (JSON)")
    p_tm.add_argument("plan", help="the build run's matrices.json")
    p_tm.add_argument("--api", default="", help=f"one of: {', '.join(TEST_API_MODES)} (blank = auto)")

    p_im = sub.add_parser("integration-matrix",
                          help="emit a build run's integration cells (wheel x server x test_api, JSON)")
    p_im.add_argument("plan", help="the build run's matrices.json")
    p_im.add_argument("--products", required=True, help="cb-alias products.yml")
    p_im.add_argument("--api", default="", help=f"one of: {', '.join(TEST_API_MODES)} (blank = auto)")
    p_im.add_argument("--server-versions", default="",
                      help="aliases or exact versions, replacing test.integration.server_versions")
    p_im.add_argument("--python-versions", default="", help="pythons to test (blank = oldest or newest)")

    p_js = sub.add_parser("junit-summary", help="render junit XML as step-summary markdown")
    p_js.add_argument("paths", nargs="+", help="junit XML files or directories of them")
    p_js.add_argument("--title", required=True, help="the heading, e.g. the cell name")

    args = parser.parse_args(argv)

    if args.cmd == "matrices":
        print(json.dumps(matrices(args.config)))
    elif args.cmd == "publish-config":
        print(json.dumps(publish_config(args.config)))
    elif args.cmd == "verify-matrix":
        print(json.dumps(verify_matrix(args.config)))
    elif args.cmd == "release-version":
        print(json.dumps(_release_facts()))
    elif args.cmd == "validate-input":
        validate_input(args.workflow, args.config)
    elif args.cmd == "cbdino-config":
        print(write_cbdino_config(args.output_dir, args.config, args.server_version))
    elif args.cmd == "test-matrix":
        print(json.dumps(api_matrix_from_plan(args.plan, args.api, args.config)))
    elif args.cmd == "integration-matrix":
        print(json.dumps(integration_matrix(args.plan, args.products, args.api,
                                            args.server_versions, args.python_versions,
                                            args.config)))
    elif args.cmd == "junit-summary":
        print(junit_summary(args.paths, args.title))
    else:  # pragma: no cover - argparse enforces
        parser.error(f"unknown command: {args.cmd}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
