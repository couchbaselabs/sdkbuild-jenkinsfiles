#!/usr/bin/env python3
"""engine.py - CI-core brain for the Couchbase Python SDK.

Responsibilities (single file by design; growth = new subcommands, not new files):
  * load + merge + validate config (ci-config.yaml < CBCI_CONFIG_OVERRIDE < promoted vars)
  * emit a vendor-NEUTRAL build plan (ABSTRACT platforms only, no runner labels/images)
  * test-setup generation (conftest / pytest.ini / dev-requirements)

Vendor-NEUTRAL: this module knows only abstract platforms (linux/alpine/macos/windows).
Runner labels, container images, and the distro/agent vocabulary live in the per-CI
adapter modules that `import engine` (jenkins.py, gha.py). The core must NEVER import an
adapter.
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Sequence, Set, Union

CONFIG_FILENAME = "ci-config.yaml"

# Per-project config file, tried before CONFIG_FILENAME when CBCI_PROJECT_TYPE names a
# project other than PYCBC. `ci-config.yaml` stays PYCBC's, since it is the reference project
# and every existing pipeline names that file, so an added project cannot change what PYCBC
# loads. A project with no file of its own falls through to ci-config.yaml, which is what
# makes this additive rather than a migration.
CONFIG_FILENAME_BY_PROJECT = {
    "PYCBAC": "ci-config-pycbac.yaml",
    "PYCBCC": "ci-config-pycbcc.yaml",
}

# Promoted override vars (empty = use file). Map 1:1 to Jenkins params / GHA inputs.
PROMOTED_VARS = ("PLATFORMS", "ARCHES", "PYTHON_VERSIONS", "USE_OPENSSL", "OPENSSL_VERSION", "ABI3", "INSTALL_TYPES")


# ---------------------------------------------------------------------------
# Config loading + merge
# ---------------------------------------------------------------------------


@dataclass
class Config:
    """Resolved, merged configuration. The single in-memory source of truth."""

    raw: Dict[str, Any] = field(default_factory=dict)

    @property
    def project(self) -> str:
        return self.raw.get("project", "PYCBC")


def _load_yaml(path: str) -> Dict[str, Any]:
    """Load ci-config.yaml. PyYAML is this core's only non-stdlib dependency."""
    try:
        import yaml  # type: ignore[import-untyped]
    except ImportError:
        print("ERROR: PyYAML is required to load ci-config.yaml", file=sys.stderr)
        sys.exit(1)
    with open(path, "r") as f:
        return yaml.safe_load(f) or {}


def _deep_merge(base: Dict[str, Any], over: Dict[str, Any]) -> Dict[str, Any]:
    """Recursively merge `over` onto `base`. Dicts merge key-wise; everything else
    (scalars AND lists) overwrites: a list override replaces, never concatenates."""
    out = dict(base)
    for k, v in over.items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _deep_merge(out[k], v)
        else:
            out[k] = v
    return out


def _parse_list(value: str) -> List[str]:
    """Split a promoted-var list: comma- or space-separated."""
    return [tok.strip() for tok in value.replace(",", " ").split() if tok.strip()]


def _apply_config_override(cfg: Dict[str, Any]) -> Dict[str, Any]:
    """Deep-merge CBCI_CONFIG_OVERRIDE (one JSON object string) over the file config.

    Tolerates a stray wrapping quote, which a JSON string can pick up passing through a
    container/CLI layer. Invalid JSON warns and is ignored rather than failing the run.
    """
    raw = os.environ.get("CBCI_CONFIG_OVERRIDE")
    if not raw or not raw.strip():
        return cfg
    raw = raw.strip()
    if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in ("'", '"'):
        raw = raw[1:-1].strip()
    try:
        override = json.loads(raw)
    except json.JSONDecodeError as e:
        print(f"WARNING: CBCI_CONFIG_OVERRIDE is not valid JSON ({e}); ignoring", file=sys.stderr)
        return cfg
    if not isinstance(override, dict):
        print("WARNING: CBCI_CONFIG_OVERRIDE must be a JSON object; ignoring", file=sys.stderr)
        return cfg
    return _deep_merge(cfg, override)


def _reject_unsupported(kind: str, bad: List[str], supported: Sequence[str],
                        hint: str = "") -> None:
    """A promoted var naming something outside the support matrix is FATAL.

    These vars NARROW only: the matrix, after commit gates, is what this checkout can build,
    so an unrecognized entry is a typo, a saved job config gone stale, or a version this
    branch never carried. Dropping it with a warning builds a matrix nobody asked for and
    says so only in a log line. The case that looks most like success is the worst: with
    every entry dropped there is nothing left to narrow with, so the run would fall back to
    the FULL matrix. Adding a value is a different channel on purpose: edit ci-config.yaml,
    or pass CBCI_CONFIG_OVERRIDE for a one-off trial of a version not yet supported.
    """
    if not bad:
        return
    msg = (f"ERROR: {kind}: {sorted(set(bad))} not in this checkout's support matrix "
           f"(has: {list(supported)}). This var narrows only; it cannot add a value.")
    print(msg if not hint else f"{msg} {hint}", file=sys.stderr)
    sys.exit(1)


def _apply_promoted_vars(cfg: Dict[str, Any]) -> Dict[str, Any]:
    """Apply promoted override vars (HIGHEST precedence). Empty = leave as-is.

    Values are comma/space lists validated against the support matrix; an unsupported
    entry is fatal (see _reject_unsupported).
    """
    support = cfg.setdefault("support", {})
    build = cfg.setdefault("build", {})

    # PYTHON_VERSIONS: narrow to the listed versions; anything unsupported is fatal.
    pv = (os.environ.get("PYTHON_VERSIONS") or "").strip()
    if pv:
        supported = support.get("python_versions", [])
        chosen: List[str] = []
        bad: List[str] = []
        for v in _parse_list(pv):
            if v not in supported:
                bad.append(v)
            elif v not in chosen:
                chosen.append(v)
        _reject_unsupported("PYTHON_VERSIONS", bad, supported,
                            "To trial a version the SDK does not yet declare, add it through "
                            "CBCI_CONFIG_OVERRIDE.")
        support["python_versions"] = chosen

    # ARCHES: normalize aarch64->arm64, filter to supported.
    ar = (os.environ.get("ARCHES") or "").strip()
    if ar:
        supported = support.get("architectures", [])
        chosen = []
        bad = []
        for a in _parse_list(ar):
            a = "arm64" if a == "aarch64" else a
            a = "x86_64" if a == "x64" else a
            if a not in supported:
                bad.append(a)
            elif a not in chosen:
                chosen.append(a)
        _reject_unsupported("ARCHES", bad, supported)
        support["architectures"] = chosen

    # PLATFORMS: narrow each selected arch's platform list to the request. The engine speaks
    # ONLY abstract platforms (linux/alpine/macos/windows). Mapping vendor/distro tokens
    # (amzn2, m1, ubuntu-22.04) to abstract is the ADAPTER's job: it pops PLATFORMS and calls
    # narrow_to_platforms() itself, so a distro token never reaches here through a CI run.
    # One that does is a direct engine.py invocation using adapter vocabulary, which would
    # otherwise narrow to nothing and build the full matrix.
    pf = (os.environ.get("PLATFORMS") or "").strip()
    if pf:
        requested = _parse_list(pf)
        plats = support.get("platforms", {})
        arches = support.get("architectures", [])
        valid_anywhere = {p for a in arches for p in plats.get(a, [])}
        _reject_unsupported("PLATFORMS", [p for p in requested if p not in valid_anywhere],
                            sorted(valid_anywhere),
                            "engine.py speaks abstract platforms only; distro and agent-label "
                            "tokens belong to the CI adapter.")
        _narrow_platforms(support, set(requested))

    # USE_OPENSSL / OPENSSL_VERSION: flip the SSL backend + pin.
    use_ssl = (os.environ.get("USE_OPENSSL") or "").strip()
    if use_ssl:
        build["ssl"] = "openssl" if use_ssl.lower() in ("1", "true", "y", "yes", "on") else "boringssl"
    ossl_ver = (os.environ.get("OPENSSL_VERSION") or "").strip()
    if ossl_ver:
        build["openssl_version"] = ossl_ver

    # ABI3: tri-state override. Anything absent/empty (and the literal "auto") leaves the
    # commit gate's verdict standing; only an explicit true/false overrides it. A CI adapter
    # MUST NOT emit a bare boolean unconditionally: that silently outranks the gate on every
    # run, and `build.abi3.min_commit` can then never take effect.
    abi3 = (os.environ.get("ABI3") or "").strip().lower()
    if abi3 and abi3 != "auto":
        requested = abi3 in ("1", "true", "y", "yes", "on")
        build["abi3"] = requested
        cfg.setdefault(_GATE_KEY, {})["abi3_override"] = requested

    # INSTALL_TYPES: list override.
    itypes = (os.environ.get("INSTALL_TYPES") or "").strip()
    if itypes:
        test = cfg.setdefault("test", {})
        test["install_types"] = _parse_list(itypes)

    return cfg


def _narrow_platforms(support: Dict[str, Any], platforms: set) -> None:
    """Filter `support.platforms` per arch to exactly `platforms` (a set of ABSTRACT
    platform names). Mutates in place. An empty set narrows to NO platforms; callers that
    mean "no narrowing" must simply not call this."""
    plats = support.get("platforms", {})
    for a in support.get("architectures", []):
        plats[a] = [p for p in plats.get(a, []) if p in platforms]


def narrow_to_platforms(cfg: Config, platforms: Any) -> None:
    """Narrow the support matrix to a set of ABSTRACT platforms. The public hook for
    per-CI adapters: after translating their vendor/distro tokens to abstract platforms,
    an adapter calls this to scope `build_plan` before emitting jobs. Empty/falsey =
    no-op (the adapter keeps the full matrix)."""
    platset = {str(p).lower() for p in (platforms or [])}
    if platset:
        _narrow_platforms(cfg.raw.setdefault("support", {}), platset)


# Reserved top-level config key recording how each commit gate resolved. validate_config
# reads it; no other consumer (build_env / wheel_env / build_plan) looks at the config root,
# so this never leaks into emitted env or the plan.
_GATE_KEY = "_gates"

# Which gated domains each CLI command actually reads. Only report a gate decision where
# the value it produces is consumed: `validate-env`/`test-cmds` run on a node whose python
# the plan already fixed, so matrix chatter there describes a matrix nobody reads. Commands
# absent from this map report nothing. Resolution and its `indeterminate` bookkeeping stay
# unconditional, so scoping the narration never loosens validate-config.
GATE_REPORT_DOMAINS: Dict[str, tuple] = {
    "plan": ("python_versions", "abi3"),
    "validate-config": ("python_versions", "abi3"),
    "wheel-env": ("python_versions", "abi3"),
    "build-env": ("abi3",),
}

# Gates only the sdist stage consumes. An indeterminate verdict leaves the flag on, which is
# always safe (a release branch's clone never has the master sha), so it is never fatal.
_SDIST_ONLY_GATES = ("ca_bundle_normalize",)


def _gate_pinned(domain: str) -> bool:
    """True when an EXPLICIT env override supersedes `domain`'s commit gate, making an
    indeterminate verdict moot. Read from the environment, not from cfg[_GATE_KEY]: gate
    resolution runs BEFORE _apply_promoted_vars records the override, and the narration at
    resolution time needs the same answer enforce_gates will reach later."""
    if domain == "abi3":
        v = (os.environ.get("ABI3") or "").strip().lower()
        return bool(v) and v != "auto"
    if domain == "python_versions":
        return bool((os.environ.get("PYTHON_VERSIONS") or "").strip())
    return False


def _narrate_indeterminate(msg: str, domain: str) -> None:
    """A gate that cannot be evaluated is only a WARNING when its verdict still decides
    something. With the verdict passed down from the planning node it is expected on every
    node that builds from an sdist, and shouting there makes a green build look broken."""
    if _gate_pinned(domain):
        print(f"[engine] {msg} (superseded by an explicit override)", file=sys.stderr)
    elif domain in _SDIST_ONLY_GATES:
        print(f"[engine] {msg}; leaving {domain} on", file=sys.stderr)
    else:
        print(f"[engine] WARNING: {msg}", file=sys.stderr)


def _gate_findings(cfg: Config) -> List[tuple]:
    """Every indeterminate commit gate as (domain, message, pinned). `pinned` means an
    EXPLICIT override supersedes that gate and makes the indeterminacy moot, which is what
    keeps a pipeline with no SDK checkout legitimate without a bypass flag a source-building
    pipeline could inherit by accident."""
    gates = cfg.raw.get(_GATE_KEY, {})
    out: List[tuple] = []
    for rec in gates.get("indeterminate", []):
        domain, msg = rec["domain"], rec["msg"]
        pinned = _gate_pinned(domain)
        suffix = " (superseded by an explicit override)" if pinned else ""
        out.append((domain, f"commit gate could not be evaluated: {msg}{suffix}", pinned))
    return out


def enforce_gates(cfg: Config, cmd: str, domains: Optional[Sequence[str]] = None) -> None:
    """Fail `cmd` when a gate whose verdict it CONSUMES could not be evaluated.

    validate-config has always treated an unevaluatable gate as fatal, but the value-emitting
    commands only warned and then used the ungated config. Those are exactly the commands that
    run on a node building from an extracted sdist, which ships no .git for a gate to read. A
    `build.abi3` gate that comes back indeterminate there flips abi3 back ON for a branch the
    planning node had gated it OFF for, and wheel_env then emits the abi3 floor's CIBW_BUILD
    for a unit whose wheel is stashed, validated and shipped as some other python's.

    An explicit override (ABI3, PYTHON_VERSIONS) supersedes the gate and clears this, so the
    fix on the adapter side is to pass the planning node's verdicts down to every node after
    it rather than to re-resolve gates without a repo to resolve them against.
    """
    if domains is None:
        domains = GATE_REPORT_DOMAINS.get(cmd, ())
    stale = [msg for domain, msg, pinned in _gate_findings(cfg)
             if not pinned and domain in domains]
    if stale:
        for msg in stale:
            print(f"[engine] ERROR: {cmd}: {msg}", file=sys.stderr)
        raise SystemExit(
            f"[engine] {cmd} consumes a commit gate that could not be evaluated. Point "
            f"CBCI_PROJECT_ROOT at the SDK git tree, or pass the planning node's already "
            f"resolved verdict down (ABI3=true|false, PYTHON_VERSIONS=...).")


def _gate_repo_dir(project_root: Optional[str] = None) -> str:
    """The directory every commit-gate git call runs in.

    Shared with the indeterminate-gate messages so they name the tree that was actually
    consulted: CBCI_PROJECT_ROOT is the usual way in, and a message reporting the cwd instead
    sends you looking at a directory nobody set.
    """
    return project_root or os.environ.get("CBCI_PROJECT_ROOT") or os.getcwd()


def _is_commit_ancestor(commit_sha: str, project_root: Optional[str] = None) -> Optional[bool]:
    """Returns True if commit_sha is an ancestor of HEAD in the SDK git repo,
    False if not an ancestor, or None if commit_sha does not exist in the local git repository.
    """
    cwd = _gate_repo_dir(project_root)
    try:
        has_commit = subprocess.run(
            ["git", "cat-file", "-e", f"{commit_sha}^{{commit}}"],
            cwd=cwd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        ).returncode == 0
        if not has_commit:
            return None

        res = subprocess.run(
            ["git", "merge-base", "--is-ancestor", commit_sha, "HEAD"],
            cwd=cwd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return res.returncode == 0
    except Exception:
        return None


def _eval_version_entry(entry: Union[str, Dict[str, Any]], key_name: str, project_root: Optional[str] = None,
                        gates: Optional[Dict[str, Any]] = None, report: bool = True) -> Optional[str]:
    """Evaluate a version entry (a string, or a dict with min_commit/drop_commit).
    Returns the version if active, or None if a commit constraint filtered it out.

    A gate that cannot be evaluated (no git repo at project_root, or the sha is absent from
    a shallow clone) is recorded in `gates['indeterminate']`, which validate_config turns
    into a hard error. Quietly keeping a version that should have been dropped would build
    the wrong matrix with no sign anything went wrong.

    `report` silences only the narration; the verdict and the bookkeeping are unchanged.
    """
    if isinstance(entry, str):
        return entry.strip()
    if not isinstance(entry, dict):
        return None
    version = str(entry.get("version", "")).strip()
    if not version:
        return None

    def _record_indeterminate(kind: str, sha: str) -> None:
        msg = (f"{key_name} '{version}': {kind} '{sha[:7]}' could not be evaluated "
               f"(no git repo, or sha absent, at {_gate_repo_dir(project_root)})")
        if report:
            _narrate_indeterminate(msg, key_name)
        if gates is not None:
            gates.setdefault("indeterminate", []).append({"domain": key_name, "msg": msg})

    min_commit = entry.get("min_commit")
    if min_commit:
        min_commit = str(min_commit).strip()
        is_anc = _is_commit_ancestor(min_commit, project_root)
        if is_anc is None:
            _record_indeterminate("min_commit", min_commit)
        elif is_anc is False:
            if report:
                print(f"[engine] {key_name}: omitting '{version}' (min_commit '{min_commit[:7]}' is not in HEAD history)", file=sys.stderr)
            return None

    drop_commit = entry.get("drop_commit")
    if drop_commit:
        drop_commit = str(drop_commit).strip()
        is_anc = _is_commit_ancestor(drop_commit, project_root)
        if is_anc is None:
            _record_indeterminate("drop_commit", drop_commit)
        elif is_anc is True:
            if report:
                print(f"[engine] {key_name}: omitting '{version}' (drop_commit '{drop_commit[:7]}' is in HEAD history)", file=sys.stderr)
            return None

    return version


# Build flags that may be a dict carrying min_commit/drop_commit. Each resolves to a plain
# bool, and its verdict lands in cfg[_GATE_KEY][key] for validate_config to read.
_GATED_BUILD_FLAGS = ("abi3", "ca_bundle_normalize")


def _resolve_gated_flag(build: Dict[str, Any], key: str, project_root: Optional[str],
                        gates: Dict[str, Any], report: bool) -> None:
    """Resolve `build[key]` in place. A plain value is left as-is and recorded as ungated."""
    val = build[key]
    if not isinstance(val, dict):
        gates[key] = "ungated"
        return
    enabled = bool(val.get("enabled", True))

    def _gate(kind: str, sha: str, disable_when: bool) -> bool:
        """True when this gate turns the flag off."""
        is_anc = _is_commit_ancestor(sha, project_root)
        if is_anc is None:
            msg = (f"build.{key}: {kind} '{sha[:7]}' could not be evaluated "
                   f"(no git repo, or sha absent, at {_gate_repo_dir(project_root)})")
            if report:
                _narrate_indeterminate(msg, key)
            gates.setdefault("indeterminate", []).append({"domain": key, "msg": msg})
            return False
        if is_anc is disable_when:
            if report:
                print(f"[engine] build.{key}: disabling {key} ({kind} '{sha[:7]}' "
                      f"{'is' if disable_when else 'is not'} in HEAD history)", file=sys.stderr)
            return True
        return False

    for kind, disable_when in (("min_commit", False), ("drop_commit", True)):
        sha = val.get(kind)
        if sha and _gate(kind, str(sha).strip(), disable_when):
            enabled = False

    build[key] = enabled
    gates[key] = "enabled" if enabled else "disabled"


def _resolve_commit_gated_versions(cfg: Dict[str, Any], project_root: Optional[str] = None,
                                   report_domains: Optional[Sequence[str]] = None) -> Dict[str, Any]:
    """Resolve commit-gated versions and build options (dict with min_commit/drop_commit) to clean values.

    `report_domains` limits which domains narrate their decisions (None = all of them).
    """
    gates: Dict[str, Any] = cfg.setdefault(_GATE_KEY, {})

    def _reports(domain: str) -> bool:
        return report_domains is None or domain in report_domains

    support = cfg.get("support", {})
    if isinstance(support, dict) and isinstance(support.get("python_versions"), list):
        resolved: List[str] = []
        for item in support["python_versions"]:
            v = _eval_version_entry(item, "python_versions", project_root, gates,
                                    report=_reports("python_versions"))
            if v and v not in resolved:
                resolved.append(v)
        support["python_versions"] = resolved

    build = cfg.get("build", {})
    if isinstance(build, dict):
        for key in _GATED_BUILD_FLAGS:
            if key in build:
                _resolve_gated_flag(build, key, project_root, gates, _reports(key))

    return cfg


# The python floor is the one version bound the SDK enforces: pip will not install below
# `requires-python`, and setup.py rejects a Py_LIMITED_API level below it. So it is read from
# the checkout rather than commit-gated, which also covers a change still in review, whose sha
# no gate can name yet. Nothing enforces a ceiling, so newer versions stay commit-gated in
# support.python_versions.
_PYTHON_FLOOR_KEY = "python_floor"


def _floor_from_specifier(spec: str) -> Optional[str]:
    """'>=3.11' (or '>=3.11.2,<4', '~=3.11') -> '3.11'. None when no lower bound is named."""
    for clause in spec.split(","):
        clause = clause.strip()
        for op in (">=", "~="):
            if clause.startswith(op):
                parts = clause[len(op):].strip().split(".")
                if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
                    return f"{int(parts[0])}.{int(parts[1])}"
    return None


def _pyproject_requires_python(path: str) -> Optional[str]:
    try:
        import tomllib  # type: ignore[import-not-found]
    except ImportError:
        try:
            import tomli as tomllib  # type: ignore[import-not-found,no-redef]
        except ImportError:
            return None
    try:
        with open(path, "rb") as f:
            data = tomllib.load(f)
    except (OSError, ValueError):
        return None
    value = (data.get("project") or {}).get("requires-python")
    return value if isinstance(value, str) else None


def _setup_py_requires_python(path: str) -> Optional[str]:
    """The literal `python_requires=` keyword of a call in setup.py. Parsed, not executed."""
    import ast
    try:
        with open(path, encoding="utf-8") as f:
            tree = ast.parse(f.read(), path)
    except (OSError, SyntaxError, ValueError):
        return None
    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            for kw in node.keywords:
                if (kw.arg == "python_requires" and isinstance(kw.value, ast.Constant)
                        and isinstance(kw.value.value, str)):
                    return kw.value.value
    return None


def checkout_python_floor(project_root: Optional[str] = None) -> Optional[tuple]:
    """(floor, source) from the SDK checkout's requires-python, or None when it cannot be read."""
    root = _gate_repo_dir(project_root)
    for name, reader in (("pyproject.toml", _pyproject_requires_python),
                         ("setup.py", _setup_py_requires_python)):
        path = os.path.join(root, name)
        if not os.path.isfile(path):
            continue
        spec = reader(path)
        floor = _floor_from_specifier(spec) if spec else None
        if floor:
            return floor, f"{name} requires-python '{spec}'"
    return None


def _apply_python_floor(cfg: Dict[str, Any], project_root: Optional[str] = None,
                        report: bool = True) -> Dict[str, Any]:
    """Drop support.python_versions below the floor and record it for abi3_floor().

    PYTHON_FLOOR (env) wins over the checkout. Adapters pass the planning node's floor down
    that way to nodes that build from an sdist and have no checkout to read.
    """
    gates: Dict[str, Any] = cfg.setdefault(_GATE_KEY, {})
    pinned = (os.environ.get("PYTHON_FLOOR") or "").strip()
    if pinned:
        if _floor_from_specifier(f">={pinned}") != pinned:
            print(f"ERROR: PYTHON_FLOOR must be MAJOR.MINOR (got '{pinned}')", file=sys.stderr)
            sys.exit(1)
        floor, source = pinned, "PYTHON_FLOOR"
    else:
        found = checkout_python_floor(project_root)
        if not found:
            if report:
                print(f"[engine] python floor: no requires-python readable at "
                      f"{_gate_repo_dir(project_root)}; using build.abi3_floor", file=sys.stderr)
            return cfg
        floor, source = found
    gates[_PYTHON_FLOOR_KEY] = {"floor": floor, "source": source}

    support = cfg.get("support", {})
    if isinstance(support, dict) and isinstance(support.get("python_versions"), list):
        floor_t = _ver_tuple(floor)
        kept: List[str] = []
        for v in support["python_versions"]:
            try:
                below = _ver_tuple(v) < floor_t
            except ValueError:
                below = False
            if below:
                if report:
                    print(f"[engine] python_versions: omitting '{v}' (below the python floor "
                          f"{floor} from {source})", file=sys.stderr)
            else:
                kept.append(v)
        support["python_versions"] = kept
    if report:
        print(f"[engine] python floor: {floor} (from {source})", file=sys.stderr)
    return cfg


def _default_config_path() -> str:
    """The config file next to this module for the project named by CBCI_PROJECT_TYPE.

    Falls back to ci-config.yaml when the project has no file of its own, or when the
    per-project file is absent, so shipping the mapping ahead of the file is harmless.
    Note this reads CBCI_PROJECT_TYPE directly rather than via resolve_project(), which
    needs a loaded Config and would be circular here.
    """
    here = os.path.dirname(os.path.abspath(__file__))
    raw = os.environ.get("CBCI_PROJECT_TYPE")
    if raw:
        prefix = PROJECT_ALIASES.get(str(raw).upper())
        name = CONFIG_FILENAME_BY_PROJECT.get(prefix or "")
        if name and os.path.isfile(os.path.join(here, name)):
            return os.path.join(here, name)
    return os.path.join(here, CONFIG_FILENAME)


def load_config(config_path: Optional[str] = None,
                report_domains: Optional[Sequence[str]] = None) -> Config:
    """Load, merge, and validate ci-config.yaml.

    `report_domains` scopes commit-gate narration to the domains the caller consumes
    (None = narrate everything; the CLI passes GATE_REPORT_DOMAINS[cmd]).
    """
    path = config_path or os.environ.get("CBCI_CONFIG_FILE") or _default_config_path()
    cfg = _load_yaml(path)
    # Order is load-bearing. The override merges FIRST so a gating dict supplied through
    # CBCI_CONFIG_OVERRIDE is actually resolved (an unresolved dict is truthy, which reads as
    # abi3=on). Gating runs SECOND so promoted vars, which validate against the support
    # matrix, see plain version strings. The python floor runs THIRD, so PYTHON_VERSIONS
    # cannot ask for a version the checkout refuses. Promoted vars run LAST: they outrank all.
    cfg = _apply_config_override(cfg)
    cfg = _resolve_commit_gated_versions(cfg, report_domains=report_domains)
    report_floor = report_domains is None or any(d in report_domains for d in ("python_versions", "abi3"))
    cfg = _apply_python_floor(cfg, report=report_floor)
    cfg = _apply_promoted_vars(cfg)
    return Config(raw=cfg)


# ---------------------------------------------------------------------------
# Per-project facts + build-env exports (consumed by tasks.sh / tasks.ps1)
# ---------------------------------------------------------------------------

# Normalize the various project spellings to a canonical prefix.
PROJECT_ALIASES = {
    "PYCBC": "PYCBC", "OPERATIONAL": "PYCBC",
    "PYCBCC": "PYCBCC", "COLUMNAR": "PYCBCC",
    "PYCBAC": "PYCBAC", "ANALYTICS": "PYCBAC",
}

# The per-project version script run as `python <script> --mode make`.
VERSION_SCRIPTS = {
    "PYCBC": "couchbase_version.py",
    "PYCBCC": "couchbase_columnar_version.py",
    "PYCBAC": "couchbase_analytics_version.py",
}

# Pure-Python project(s) that have no C++ core to configure (skip configure_ext).
PURE_PYTHON_PROJECTS = {"PYCBAC"}

# Per-project package facts for validate/test:
#   import   top-level import package the smoke imports
#   dist     pip distribution name (find-links / index install target)
#   metadata exposes `get_metadata(detailed=True)`; PYCBC + columnar do, analytics does not
PROJECT_PACKAGES = {
    "PYCBC":  {"import": "couchbase",            "dist": "couchbase",            "metadata": True},
    "PYCBCC": {"import": "couchbase_columnar",   "dist": "couchbase-columnar",   "metadata": True},
    "PYCBAC": {"import": "couchbase_analytics",  "dist": "couchbase-analytics",  "metadata": False},
}


def resolve_project(cfg: Config) -> str:
    """Canonical project prefix. CBCI_PROJECT_TYPE (env) wins over ci-config `project`."""
    raw = os.environ.get("CBCI_PROJECT_TYPE") or cfg.project
    prefix = PROJECT_ALIASES.get(str(raw).upper())
    if prefix is None:
        print(f"ERROR: unknown project: {raw}", file=sys.stderr)
        sys.exit(1)
    return prefix


# ---------------------------------------------------------------------------
# Package-name resolution: the tables above, or the CHECKOUT when it disagrees
# ---------------------------------------------------------------------------
#
# WHY this exists. Four of the per-project facts are the SDK's package NAMES, not labels:
# the version script, the import package, the pip dist, and the test-tree rename map. A
# product rename therefore invalidates them for a checkout that is otherwise the same
# project, which is what the Analytics -> Operational Insights rename did. Both must build
# for the duration of the overlap, off ONE project type (PYCBAC), so these four are resolved
# from the tree under test rather than pinned to one era's spelling.
#
# WHAT IS NOT AFFECTED. Resolution only engages when the checkout's root `*_version.py` is a
# name the table has never heard of. PYCBC ships `couchbase_version.py` and PYCBCC ships
# `couchbase_columnar_version.py`, both already in VERSION_SCRIPTS, so they take the
# known-name branch and get the table values verbatim, byte-identical to before this
# existed. The Analytics checkout (`couchbase_analytics_version.py`) is likewise known, and
# also unchanged. Only `couchbase_operational_insights_version.py` derives.
#
# NO CHECKOUT. A node resolving facts without an SDK tree (release-verify installs a
# PUBLISHED artifact) falls back to the table, which for the OI era is the wrong dist name.
# CBCI_PACKAGE_DIST / CBCI_PACKAGE_IMPORT override everything and are the intended escape
# hatch for exactly that pipeline: one env value, set by the vendor workflow.

_VERSION_SCRIPT_SUFFIX = "_version.py"


def _project_root() -> str:
    return os.environ.get("CBCI_PROJECT_ROOT") or os.getcwd()


def _discover_version_script(root: str) -> Optional[str]:
    """The checkout's own root `*_version.py`, or None if it is not exactly one.

    Every Python SDK carries exactly one at the repo root and it is the reliable
    discriminator (`couchbase_version.py`, `couchbase_columnar_version.py`,
    `couchbase_operational_insights_version.py`). Zero means no checkout is present;
    more than one means the layout changed and guessing would be worse than the table.
    """
    try:
        names = sorted(
            n for n in os.listdir(root)
            if n.endswith(_VERSION_SCRIPT_SUFFIX)
            and os.path.isfile(os.path.join(root, n))
        )
    except OSError:
        return None
    return names[0] if len(names) == 1 else None


def _derived_names(version_script: str, root: str) -> Dict[str, Any]:
    """Package names implied by a version-script filename.

    `couchbase_operational_insights_version.py` -> import `couchbase_operational_insights`,
    dist `couchbase-operational-insights`, async sibling `acouchbase_operational_insights`.
    The sibling is reported only if it is actually a package dir in the checkout, so a
    single-API SDK does not get a phantom entry in the rename map.
    """
    stem = version_script[: -len(_VERSION_SCRIPT_SUFFIX)]
    rename = {stem: "cb"}
    for prefix_char, short in (("a", "acb"), ("tx", "txcb")):
        sibling = f"{prefix_char}{stem}"
        if os.path.isdir(os.path.join(root, sibling)):
            rename[sibling] = short
    return {"import": stem, "dist": stem.replace("_", "-"), "rename": rename}


def _resolve_names(cfg: Config) -> Dict[str, Any]:
    """Version script + package names + rename map for the checkout under test.

    Returns the table's values unless the checkout names a version script the table does
    not know, in which case the names are derived from it. Env always wins.
    """
    prefix = resolve_project(cfg)
    pkg = PROJECT_PACKAGES[prefix]
    layout = PROJECT_TEST_LAYOUT.get(prefix, {})
    resolved: Dict[str, Any] = {
        "version_script": VERSION_SCRIPTS[prefix],
        "import": pkg["import"],
        "dist": pkg["dist"],
        "metadata": pkg["metadata"],
        "rename": dict(layout.get("rename", {})),
        "derived_from": None,
    }

    root = _project_root()
    found = _discover_version_script(root)
    if found is not None and found not in VERSION_SCRIPTS.values():
        derived = _derived_names(found, root)
        resolved.update({
            "version_script": found,
            "import": derived["import"],
            "dist": derived["dist"],
            "rename": derived["rename"],
            "derived_from": found,
        })

    # Env overrides win over both, for nodes with no checkout to read.
    env_dist = os.environ.get("CBCI_PACKAGE_DIST")
    env_import = os.environ.get("CBCI_PACKAGE_IMPORT")
    if env_dist:
        resolved["dist"] = env_dist.strip()
    if env_import:
        resolved["import"] = env_import.strip()
    return resolved


def _as_bool(value: str) -> bool:
    return value.strip().lower() in ("1", "true", "y", "yes", "on")


def _resolve_use_uv(cfg: Config) -> bool:
    """CBCI_USE_UV (env) wins over ci-config build.use_uv."""
    env = os.environ.get("CBCI_USE_UV")
    if env is not None:
        return _as_bool(env)
    return bool(cfg.raw.get("build", {}).get("use_uv", False))


def _resolve_verbose_makefile(cfg: Config) -> bool:
    """CBCI_VERBOSE_MAKEFILE (env) wins over ci-config build.verbose_makefile, so a single
    debug run can turn on CMake/compiler echo without editing the committed config."""
    env = os.environ.get("CBCI_VERBOSE_MAKEFILE")
    if env is not None:
        return _as_bool(env)
    return bool(cfg.raw.get("build", {}).get("verbose_makefile", False))


_ARCHIVE_DEBUG_VALUES = ("auto", "true", "false")


def _archive_debug_setting(cfg: Config) -> str:
    """CBCI_ARCHIVE_DEBUG_SYMBOLS (env, empty = unset) wins over build.archive_debug_symbols."""
    env = (os.environ.get("CBCI_ARCHIVE_DEBUG_SYMBOLS") or "").strip()
    raw = env or cfg.raw.get("build", {}).get("archive_debug_symbols", "auto")
    return str(raw).strip().lower()


def archive_debug_symbols(cfg: Config) -> bool:
    """Whether a build keeps its debug symbols. `auto` keeps them only for an abi3 release,
    where one set covers every python; per-python sets run to ~10 GB."""
    value = _archive_debug_setting(cfg)
    if value not in _ARCHIVE_DEBUG_VALUES:
        print(f"ERROR: invalid archive_debug_symbols: {value!r} "
              f"(expected one of: {', '.join(_ARCHIVE_DEBUG_VALUES)})", file=sys.stderr)
        sys.exit(1)
    if value == "auto":
        release = (os.environ.get("CBCI_IS_RELEASE") or "").strip().lower() == "true"
        return release and bool(cfg.raw.get("build", {}).get("abi3", False))
    return value == "true"


# SDK log levels (PYCBC_LOG_LEVEL / the couchbase C++ core, which owns 'trace').
_VALID_TEST_LOG_LEVELS = ("trace", "debug", "info", "warning", "error", "critical")


def _resolve_test_log_level(cfg: Config) -> str:
    """SDK log level for the test stage. CBCI_TEST_LOG_LEVEL (env) wins over ci-config
    test.pytest.log_level; empty/unset = off. Validated here so a typo fails the plan fast
    rather than surfacing ~40 min later as a mid-suite crash."""
    env = os.environ.get("CBCI_TEST_LOG_LEVEL")
    raw = env if env is not None else cfg.raw.get("test", {}).get("pytest", {}).get("log_level", "")
    level = (raw or "").strip().lower()
    if level and level not in _VALID_TEST_LOG_LEVELS:
        print(f"ERROR: invalid test log level: {raw!r} "
              f"(expected one of: {', '.join(_VALID_TEST_LOG_LEVELS)})", file=sys.stderr)
        sys.exit(1)
    return level


def project_env(cfg: Config) -> Dict[str, str]:
    """CBCI-level facts tasks.sh needs to drive a stage. Values are space-free."""
    prefix = resolve_project(cfg)
    names = _resolve_names(cfg)
    return {
        "CBCI_PROJECT_PREFIX": prefix,
        "CBCI_VERSION_SCRIPT": names["version_script"],
        "CBCI_IS_PURE_PYTHON": "true" if prefix in PURE_PYTHON_PROJECTS else "false",
        "CBCI_USE_UV": "true" if _resolve_use_uv(cfg) else "false",
    }


def validate_env(cfg: Config) -> Dict[str, str]:
    """Facts tasks.sh needs to drive `validate`. release-verify reuses the stage unchanged,
    pointed at CBCI_PACKAGING_INDEX instead of a local artifact.

    Resolved in the ORCHESTRATOR venv (which has yaml); the smoke itself runs in a CLEAN
    venv holding only the SDK, so tasks.sh passes these through as env to a dependency-free
    Python snippet. Values are space-free.
    """
    names = _resolve_names(cfg)
    test = cfg.raw.get("test", {})
    build = cfg.raw.get("build", {})
    install_types = test.get("install_types", ["sdist", "wheel"])
    ssl = str(build.get("ssl", "boringssl")).lower()
    kv_env = os.environ.get("CBCI_VALIDATE_KV")
    kv = _as_bool(kv_env) if kv_env else bool((test.get("validate") or {}).get("kv_smoke", False))
    # GoCAVES mocks the Couchbase server, so only the couchbase package has anything to
    # round-trip against it. Elsewhere the request is dropped rather than failing the cell.
    if kv and resolve_project(cfg) != "PYCBC":
        print(f"[validate] KV smoke is PYCBC-only; skipped for {resolve_project(cfg)}", file=sys.stderr)
        kv = False
    return {
        "CBCI_VALIDATE_INSTALL_TYPES": ",".join(install_types),
        "CBCI_VALIDATE_PACKAGE": names["dist"],
        "CBCI_VALIDATE_IMPORT": names["import"],
        "CBCI_VALIDATE_HAS_METADATA": "true" if names["metadata"] else "false",
        "CBCI_VALIDATE_SSL": ssl,
        "CBCI_VALIDATE_KV": "true" if kv else "false",
        "CBCI_VALIDATE_CAVES_VERSION": gocaves_version(cfg),
    }


GOCAVES_URL = "https://github.com/couchbaselabs/gocaves/releases/download"
GOCAVES_DEFAULT_VERSION = "v0.0.1-78"


def gocaves_version(cfg: Config) -> str:
    """The one GoCAVES release both the unit tests and the validate KV smoke run against."""
    validate = cfg.raw.get("test", {}).get("validate") or {}
    return str(validate.get("gocaves_version") or GOCAVES_DEFAULT_VERSION)


# The validate smoke check, emitted by `engine.py validate-smoke` for tasks.sh and tasks.ps1
# to run inside the CLEAN venv, so it is stdlib-only and reads every fact from env. Pure
# ASCII, because tasks.ps1 captures it through the console encoding.
#
# 1. Import the package. On failure, name what shipped against what this interpreter accepts.
# 2. In index mode, the installed version must be CBCI_VERSION exactly.
# 3. get_metadata(detailed=True) must work. Its SSL backend is only WARNED on: the metadata
#    schema is the C++ core's, not a contract this package makes.
# 4. With CBCI_VALIDATE_KV=true, a KV round-trip against GoCAVES. The binary is downloaded by
#    the task runner (CBCI_VALIDATE_CAVES_BIN): a clean venv has no certifi, and some python
#    builds cannot verify TLS without it.
VALIDATE_SMOKE = r'''import importlib
import json
import os
import pprint
import re
import socket
import subprocess
import sys
import tempfile
import time

ENV = os.environ


def log(msg):
    print(f"[validate] {msg}", flush=True)


def warn(msg):
    print(f"[validate] WARNING: {msg}", file=sys.stderr, flush=True)


def dump_extension_modules(mod):
    """Name the cause of a failed import: what shipped vs what this interpreter accepts.

    An extension whose FILENAME is not an importable suffix fails identically to one that
    was never built. Windows is the trap: it has no '.abi3.pyd' suffix (only '.pyd'), so a
    stable-ABI module named the POSIX way is invisible to the importer. Validate failing
    also means the run never reaches archiving, so this is the only look inside the
    artifact anyone gets.
    """
    import importlib.machinery as machinery
    import importlib.util as util
    print(f"[validate] import failed; suffixes this interpreter accepts: "
          f"{machinery.EXTENSION_SUFFIXES}", file=sys.stderr)
    try:
        roots = list(util.find_spec(mod).submodule_search_locations or [])
    except Exception as exc:
        print(f"[validate]   could not locate '{mod}' on disk: {exc!r}", file=sys.stderr)
        return
    found = 0
    for root in roots:
        for dirpath, _, names in os.walk(root):
            for name in sorted(names):
                if os.path.splitext(name)[1].lower() in (".so", ".pyd", ".dylib"):
                    found += 1
                    rel = os.path.join(os.path.relpath(dirpath, root), name)
                    print(f"[validate]   shipped: {rel}", file=sys.stderr)
    if not found:
        print(f"[validate]   shipped: NO extension modules under {roots} "
              f"(the build produced none, or they were left out of the artifact)", file=sys.stderr)


def canonical_version(v):
    """Enough of PEP 440 normalization that '4.3.4.rc1' and '4.3.4rc1' compare equal."""
    v = v.strip().lower().lstrip("v").replace("-", ".").replace("_", ".")
    v = re.sub(r"(?<![a-z])(alpha|beta|preview|pre|c)(?=\.?\d)",
               lambda m: {"alpha": "a", "beta": "b"}.get(m.group(1), "rc"), v)
    return re.sub(r"\.?(a|b|rc)\.?(\d)", r"\1\2", v)


def check_version(dist):
    from importlib import metadata
    got = metadata.version(dist)
    log(f"installed {dist}=={got}")
    # Index mode only: a local artifact is whatever was just built, so there is nothing to
    # compare it against.
    want = (ENV.get("CBCI_VERSION") or "").strip() if ENV.get("CBCI_PACKAGING_INDEX") else ""
    if want and canonical_version(got) != canonical_version(want):
        raise SystemExit(f"[validate] installed {dist}=={got}, expected {want}")


def check_ssl(md):
    want = (ENV.get("CBCI_VALIDATE_SSL") or "").strip().lower()
    got = str(md.get("openssl_runtime") or "") if isinstance(md, dict) else ""
    if not want or not got:
        warn(f"cannot check the SSL backend (expected '{want}', openssl_runtime '{got}')")
    elif (want == "boringssl") != ("boringssl" in got.lower()):
        warn(f"expected ssl backend '{want}', metadata openssl_runtime is '{got}'")
    else:
        log(f"ssl backend: {got}")


class CavesControl:
    """GoCAVES control protocol: we listen, GoCAVES connects to --control-port and greets
    with {"type":"hello"}; every message either way is JSON terminated by a NUL byte."""

    def __init__(self, sock):
        self._sock = sock
        self._buf = b""

    def next(self):
        while b"\0" not in self._buf:
            chunk = self._sock.recv(65536)
            if not chunk:
                raise RuntimeError("GoCAVES closed the control connection")
            self._buf += chunk
        msg, self._buf = self._buf.split(b"\0", 1)
        return json.loads(msg.decode("utf-8"))

    def send(self, cmd):
        self._sock.sendall(json.dumps(cmd).encode("utf-8") + b"\0")
        return self.next()


def dump_caves_output(out):
    out.seek(0)
    lines = out.read().decode("utf-8", "replace").rstrip().splitlines()[-40:]
    if not lines:
        print("[validate] GoCAVES wrote no output", file=sys.stderr)
        return
    print("[validate] GoCAVES output (last 40 lines):", file=sys.stderr)
    # GoCAVES logs whole packets; the head of each line is the part that reads.
    for line in lines:
        print(f"[validate]   {line[:240]}", file=sys.stderr)


def expect_error(op, cls):
    # Any other error propagates as itself, so a timeout stays visible to the retry.
    try:
        op()
    except cls:
        return
    raise AssertionError(f"expected {cls.__name__}, but the operation succeeded")


def check(cond, what):
    if not cond:
        raise AssertionError(what)


def kv_ops(cbex, cluster, key):
    """One attempt, on its own key: a timed-out insert may still have landed, so a retry on
    the same key could fail with DocumentExistsException for a reason that is not the SDK's."""
    coll = cluster.bucket("default").default_collection()
    doc = {"a": "aa", "b": 1, "c": ["foo", "bar"], "what": "insert"}
    expect_error(lambda: coll.get(key), cbex.DocumentNotFoundException)
    check(coll.insert(key, doc).cas, "insert returned no cas")
    check(coll.get(key).content_as[dict] == doc, "get after insert returned a different doc")
    expect_error(lambda: coll.insert(key, doc), cbex.DocumentExistsException)
    doc["what"] = "upsert"
    check(coll.upsert(key, doc).cas, "upsert returned no cas")
    check(coll.get(key).content_as[dict] == doc, "get after upsert returned a different doc")
    doc["what"] = "replace"
    check(coll.replace(key, doc).cas, "replace returned no cas")
    check(coll.get(key).content_as[dict] == doc, "get after replace returned a different doc")
    check(coll.remove(key).cas, "remove returned no cas")
    expect_error(lambda: coll.get(key), cbex.DocumentNotFoundException)


def kv_round_trip():
    binary = ENV.get("CBCI_VALIDATE_CAVES_BIN") or ""
    if not os.path.isfile(binary):
        raise SystemExit(f"[validate] CBCI_VALIDATE_CAVES_BIN is not a file: '{binary}'")

    from couchbase import exceptions as cbex
    from couchbase.auth import PasswordAuthenticator
    from couchbase.cluster import Cluster
    from couchbase.options import ClusterOptions
    timeouts = tuple(getattr(cbex, n) for n in
                     ("AmbiguousTimeoutException", "UnAmbiguousTimeoutException", "TimeoutException")
                     if hasattr(cbex, n))
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    listener.settimeout(30)
    out = tempfile.TemporaryFile()
    proc = subprocess.Popen([binary, f"--control-port={listener.getsockname()[1]}"],
                            stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT)
    sock = None
    try:
        try:
            sock, _ = listener.accept()
        except socket.timeout:
            raise RuntimeError("GoCAVES never connected to the control port")
        sock.settimeout(30)
        caves = CavesControl(sock)
        hello = caves.next()
        check(hello.get("type") == "hello", f"GoCAVES did not greet: {hello}")
        created = caves.send({"type": "createcluster", "id": "validate"})
        check(created.get("connstr"), f"createcluster returned no connstr: {created}")

        # Timeouts only, connect included, which a slow agent or a mock still settling can
        # produce. Any other error is a real failure and is not retried.
        attempts = 5
        for i in range(1, attempts + 1):
            try:
                cluster = Cluster.connect(created["connstr"],
                                          ClusterOptions(PasswordAuthenticator("Administrator", "password")))
                try:
                    kv_ops(cbex, cluster, f"cbci-validate-{i}")
                finally:
                    cluster.close()
                break
            except timeouts as exc:
                if i >= attempts:
                    raise
                warn(f"KV attempt {i}/{attempts} timed out ({exc}); retrying")
                time.sleep(i)
    except BaseException:
        dump_caves_output(out)
        raise
    finally:
        if sock is not None:
            sock.close()
        listener.close()
        proc.kill()
        proc.wait()
        out.close()


def main():
    mod = ENV["CBCI_VALIDATE_IMPORT"]
    try:
        m = importlib.import_module(mod)
    except ImportError:
        dump_extension_modules(mod)
        raise
    log(f"imported {mod} from {getattr(m, '__file__', '?')}")
    check_version(ENV["CBCI_VALIDATE_PACKAGE"])

    if ENV.get("CBCI_VALIDATE_HAS_METADATA") == "true":
        md = m.get_metadata(detailed=True)
        log("get_metadata(detailed=True):")
        pprint.pprint(md)
        sys.stdout.flush()
        check_ssl(md)

    if ENV.get("CBCI_VALIDATE_KV") == "true":
        kv_round_trip()
        log("KV round-trip against GoCAVES OK")

    log("smoke OK")


main()
'''


def _resolve_publish_dry_run(cfg: Config) -> bool:
    """CBCI_PUBLISH_DRY_RUN (env) wins over ci-config publish.publish_dry_run, so a single
    run can twine-check without uploading and without editing the committed config."""
    env = os.environ.get("CBCI_PUBLISH_DRY_RUN")
    if env is not None:
        return _as_bool(env)
    return bool(cfg.raw.get("publish", {}).get("publish_dry_run", False))


_DOCS_GENERATORS = ("auto", "docgen", "sphinx")
_DOCGEN_MARKER_DEFAULT = "tools/docgen/__main__.py"


def _docs_generator_setting(cfg: Config) -> str:
    """CBCI_DOCS_GENERATOR (env) wins over ci-config docs.generator. Lowercased, unvalidated."""
    env = (os.environ.get("CBCI_DOCS_GENERATOR") or "").strip()
    return (env or str((cfg.raw.get("docs") or {}).get("generator", "auto"))).strip().lower()


def docs_env(cfg: Config, project_root: Optional[str] = None) -> Dict[str, str]:
    """How the docs stage builds the HTML: `docgen` (the SDK's `python -m tools.docgen build`,
    strict) or `sphinx` (a plain sphinx-build of ./docs).

    `auto` picks docgen when the checkout has `docs.docgen_when_exists`. Keyed on a file rather
    than a commit gate, like test.pytest.layouts, so a patchset that adds docgen uses it before
    its sha exists and maintenance branches keep sphinx. Forcing docgen on a checkout without
    the marker is an error, not a silent fallback.
    """
    setting = _docs_generator_setting(cfg)
    if setting not in _DOCS_GENERATORS:
        raise ValueError(f"docs.generator must be one of {'|'.join(_DOCS_GENERATORS)} (got '{setting}')")
    marker = str((cfg.raw.get("docs") or {}).get("docgen_when_exists") or _DOCGEN_MARKER_DEFAULT)
    root = project_root or _project_root()
    present = os.path.exists(os.path.join(root, marker))
    if setting == "docgen" and not present:
        raise ValueError(f"docs.generator=docgen, but {marker} is not in the checkout at {root}")
    generator = setting if setting != "auto" else ("docgen" if present else "sphinx")
    print(f"[engine] docs generator: {generator} (setting {setting}; {marker} "
          f"{'present' if present else 'absent'})", file=sys.stderr)
    return {"CBCI_DOCS_GENERATOR": generator}


def publish_env(cfg: Config) -> Dict[str, str]:
    """Facts tasks.sh needs to drive `publish` (twine check/upload to PyPI/Test PyPI).

    CBCI_PACKAGING_INDEX (PYPI|TEST_PYPI) and CBCI_VERSION are supplied by the adapter
    per-call, the same way validate_env gets its index, so they are NOT emitted here.
    """
    names = _resolve_names(cfg)
    return {
        "CBCI_PUBLISH_PACKAGE": names["dist"],
        "CBCI_PUBLISH_DRY_RUN": "true" if _resolve_publish_dry_run(cfg) else "false",
    }


_RELEASE_VERSION = re.compile(r"^(\d+\.\d+\.\d+)(?:[-.]?(alpha|beta|a|b|rc|dev|post)\.?(\d+))?$")
_PRE_SHORT = {"alpha": "a", "beta": "b"}


def release_version(raw: str) -> str:
    """The PEP 440 form of a release version, which is also its git tag name.

    `4.8.0-alpha1` -> `4.8.0a1`, `-beta1` -> `b1`, `-rc1` -> `rc1`, `-dev1` -> `.dev1`,
    `-post1` -> `.post1`. A version already in that form comes back unchanged.
    """
    m = _RELEASE_VERSION.match((raw or "").strip())
    if not m:
        raise ValueError(f"not a release version: {raw!r} (want x.y.z[-(alpha|beta|rc|dev|post)N])")
    base, kind, num = m.groups()
    if not kind:
        return base
    kind = _PRE_SHORT.get(kind, kind)
    return f"{base}.{kind}{num}" if kind in ("dev", "post") else f"{base}{kind}{num}"


def is_prerelease(version: str) -> bool:
    """True for an alpha, beta, rc or dev release; false for x.y.z and x.y.z.postN."""
    return re.search(r"(a|b|rc|dev)\d+$", release_version(version)) is not None


# Per-stage list of build knobs to emit. sdist only needs enough to bake the CPM cache;
# wheel needs the full set. use_openssl is in both because the SSL backend decides what
# the bake fetches: setup.py defaults to OpenSSL, which leaves boringssl out of the sdist
# and makes every boringssl wheel clone it at build time (too deep a path on Windows).
_STAGE_BUILD_KEYS = {
    "sdist": ("set_cpm_cache", "use_openssl", "build_type", "verbose_makefile"),
    "wheel": ("use_openssl", "openssl_version", "build_type", "abi3", "verbose_makefile", "set_cpm_cache"),
}


def build_env(cfg: Config, stage: str, from_sdist: bool = False) -> Dict[str, str]:
    """Emit `{PREFIX}_*` env that setup.py / CMake read for the given stage.

    Values are space-free so callers can `export $(engine.py build-env <stage>)`.
    `from_sdist` turns the CPM bake off, so the wheel uses the cache the sdist ships.
    """
    if stage not in _STAGE_BUILD_KEYS:
        print(f"ERROR: build-env: unknown stage: {stage}", file=sys.stderr)
        sys.exit(1)
    prefix = resolve_project(cfg)
    # Every knob here configures the C++ core build (CPM cache, SSL backend, abi3 level,
    # CMake echo). A pure-Python project's setup.py reads none of them, so emitting them
    # would put five misleading vars in the stage log and imply a build that never happens.
    if prefix in PURE_PYTHON_PROJECTS:
        return {}
    build = cfg.raw.get("build", {})
    ssl = str(build.get("ssl", "boringssl")).lower()
    out: Dict[str, str] = {}
    for key in _STAGE_BUILD_KEYS[stage]:
        if key == "set_cpm_cache":
            # ON makes setup.py delete and re-download the cache, discarding the sdist's bundle.
            bake = build.get("set_cpm_cache", True) and not from_sdist
            out[f"{prefix}_SET_CPM_CACHE"] = "ON" if bake else "OFF"
        elif key == "build_type":
            out[f"{prefix}_BUILD_TYPE"] = str(build.get("build_type", "RelWithDebInfo"))
        elif key == "use_openssl":
            out[f"{prefix}_USE_OPENSSL"] = "ON" if ssl == "openssl" else "OFF"
        elif key == "openssl_version":
            ver = build.get("openssl_version")
            if ssl == "openssl" and ver:
                out[f"{prefix}_OPENSSL_VERSION"] = str(ver)
        elif key == "abi3":
            # {PREFIX}_PY_LIMITED_API is what setup.py reads (PYCBC-1854), and the SDK
            # defaults it to TRUE, so the non-abi3 path REQUIRES an explicit OFF. Left
            # unset, every per-python build unit would emit the same cpXY-abi3 filename
            # and clobber the others at aggregate time. SDKs predating PYCBC-1854 ignore
            # the var, so sending OFF is safe at any commit.
            if build.get("abi3", False):
                out[f"{prefix}_PY_LIMITED_API"] = "ON"
                # Send the floor too, so the Py_LIMITED_API level and the wheel tag come from
                # the same value that chose the build interpreter in wheel_env().
                out[f"{prefix}_PY_LIMITED_API_VERSION"] = abi3_floor(cfg)
            else:
                out[f"{prefix}_PY_LIMITED_API"] = "OFF"
        elif key == "verbose_makefile":
            if _resolve_verbose_makefile(cfg):
                out[f"{prefix}_VERBOSE_MAKEFILE"] = "ON"
    return out


# Policy for ca_bundle_check.py, as CBCI_* pairs (tasks.sh consumes them, not setup.py).
# The sdist stage also gets the normalize and interim-patch switches; the wheel and publish
# stages only check. Publish is always a release; the others are when CBCI_IS_RELEASE=true.
_CA_BUNDLE_STAGES = ("sdist", "wheel", "publish")
_SHA256_HEX = re.compile(r"^[0-9a-f]{64}$")


def ca_bundle_env(cfg: Config, stage: str) -> Dict[str, str]:
    """Emit the CA bundle policy for `stage`. Empty for a pure-Python project (no bundle)."""
    if resolve_project(cfg) in PURE_PYTHON_PROJECTS:
        return {}
    build = cfg.raw.get("build", {})
    policy = build.get("ca_bundle") or {}
    out: Dict[str, str] = {
        "CBCI_CA_MIN_CERTS": str(policy.get("min_certs", 100)),
        "CBCI_CA_DENIED_SHA256": ",".join(str(d).strip().lower()
                                          for d in policy.get("denied_sha256") or []),
    }
    if policy.get("min_date"):
        out["CBCI_CA_MIN_DATE"] = str(policy["min_date"])
    release = stage == "publish" or (os.environ.get("CBCI_IS_RELEASE") or "").strip().lower() == "true"
    out["CBCI_CA_RELEASE"] = "ON" if release else "OFF"
    if stage == "sdist":
        out["CBCI_CA_BUNDLE_NORMALIZE"] = "ON" if build.get("ca_bundle_normalize", False) else "OFF"
        out["CBCI_CA_INTERIM_PATCH"] = "ON" if policy.get("interim_patch", False) else "OFF"
    return out


def _ca_bundle_errors(policy: Any) -> List[str]:
    """Shape errors in build.ca_bundle. A typo here would silently weaken a release gate."""
    if policy is None:
        return []
    if not isinstance(policy, dict):
        return ["build.ca_bundle must be a mapping"]
    errors: List[str] = []
    min_date = policy.get("min_date")
    if min_date is not None:
        try:
            datetime.datetime.strptime(str(min_date), "%Y-%m-%d")
        except ValueError:
            errors.append(f"build.ca_bundle.min_date must be YYYY-MM-DD (got '{min_date}')")
    min_certs = policy.get("min_certs")
    if min_certs is not None and (not isinstance(min_certs, int) or isinstance(min_certs, bool)
                                  or min_certs < 0):
        errors.append(f"build.ca_bundle.min_certs must be a non-negative integer (got '{min_certs}')")
    for d in policy.get("denied_sha256") or []:
        if not _SHA256_HEX.match(str(d).strip().lower()):
            errors.append(f"build.ca_bundle.denied_sha256: not a sha256 fingerprint: '{d}'")
    interim = policy.get("interim_patch")
    if interim is not None and not isinstance(interim, bool):
        errors.append(f"build.ca_bundle.interim_patch must be true or false (got '{interim}')")
    return errors


# ---------------------------------------------------------------------------
# cibuildwheel selector (CIBW_*). Build-unit dimensions come from the env the vendor
# adapter sets per unit (CBCI_BUILD_PLATFORM/ARCH/LIBC, CBCI_PYTHON_VERSION).
# ---------------------------------------------------------------------------


def _py_tag(version: str) -> str:
    """'3.11' -> 'cp311-*' (a cibuildwheel build selector)."""
    return "cp" + version.replace(".", "") + "-*"


def _min_python(versions: List[str]) -> str:
    return min(versions, key=lambda v: tuple(int(x) for x in v.split(".")))


# Last resort, behind the checkout's requires-python and `build.abi3_floor`.
DEFAULT_ABI3_FLOOR = "3.10"


def abi3_floor(cfg: Config) -> str:
    """The (major.minor) CPython floor for abi3 builds.

    The python floor (PYTHON_FLOOR, else the checkout's requires-python) when known, else
    `build.abi3_floor`. ONE value drives all three things that would otherwise drift apart:
    the interpreter cibuildwheel builds on (CIBW_BUILD), the Py_LIMITED_API level the C
    extension compiles against, and the wheel's cpXY-abi3 tag. The SDK range-checks what we
    send, so a value it cannot honor fails the build rather than producing a wheel tagged for
    a floor it was never compiled against.
    """
    known = (cfg.raw.get(_GATE_KEY) or {}).get(_PYTHON_FLOOR_KEY)
    if isinstance(known, dict) and known.get("floor"):
        return str(known["floor"])
    return str(cfg.raw.get("build", {}).get("abi3_floor") or DEFAULT_ABI3_FLOOR)


def _ver_tuple(v: str) -> tuple:
    return tuple(int(x) for x in str(v).split("."))


def _cibw_arch(platform: str, arch: str) -> str:
    """Map abstract platform/arch to a cibuildwheel CIBW_ARCHS value."""
    if platform == "macos":
        return "arm64" if arch in ("arm64", "aarch64") else "x86_64"
    if platform == "windows":
        return "ARM64" if arch in ("arm64", "aarch64") else "AMD64"
    # linux / alpine
    return "aarch64" if arch in ("arm64", "aarch64") else "x86_64"


def wheel_env(cfg: Config) -> Dict[str, str]:
    """Emit CIBW_* selector knobs for one build unit.

    Build-unit dimensions are read from the env the adapter sets per unit:
      CBCI_BUILD_PLATFORM (linux|alpine|macos|windows), CBCI_BUILD_ARCH (x86_64|arm64),
      CBCI_BUILD_LIBC (manylinux|musllinux), CBCI_PYTHON_VERSION (non-abi3 fan-out).
    Values may contain spaces (multi-pattern CIBW_BUILD), so callers must read
    these LINE-BY-LINE, not via `export $(...)`.
    """
    support = cfg.raw.get("support", {})
    build = cfg.raw.get("build", {})
    pyvers = list(support.get("python_versions", []))
    abi3 = bool(build.get("abi3", False))
    platform = (os.environ.get("CBCI_BUILD_PLATFORM") or "").lower()
    libc = (os.environ.get("CBCI_BUILD_LIBC") or "").lower()
    arch = (os.environ.get("CBCI_BUILD_ARCH") or "").lower()
    single = os.environ.get("CBCI_PYTHON_VERSION")

    out: Dict[str, str] = {}

    # CIBW_PLATFORM: cibuildwheel defaults to `auto` (the HOST os). Pin it to the
    # build unit's platform so a linux unit builds in the manylinux/musllinux
    # container even when the orchestrator runs on macOS/Windows. linux + alpine
    # are both cibuildwheel's `linux` platform (the libc split is via CIBW_SKIP).
    cibw_platform = {"linux": "linux", "alpine": "linux", "macos": "macos", "windows": "windows"}.get(platform)
    if cibw_platform:
        out["CIBW_PLATFORM"] = cibw_platform

    # CIBW_BUILD: abi3 builds once, ON THE FLOOR, not on min(pyvers). The wheel's tag is the
    # floor, so any other interpreter emits a wheel claiming a floor it was never compiled
    # against, and min(pyvers) can sit below the floor entirely.
    # Non-abi3 builds a single python (per-unit fan-out) or all of them.
    if abi3 and pyvers:
        out["CIBW_BUILD"] = _py_tag(abi3_floor(cfg))
    elif single:
        out["CIBW_BUILD"] = _py_tag(single)
    elif pyvers:
        out["CIBW_BUILD"] = " ".join(_py_tag(v) for v in pyvers)

    # CIBW_SKIP: libc flavor only. No `pp*`: CIBW_BUILD is CPython-only, and cibuildwheel
    # warns on a selector that matches nothing.
    if platform in ("linux", "alpine", ""):
        out["CIBW_SKIP"] = "*-manylinux*" if platform == "alpine" or libc == "musllinux" else "*-musllinux*"

    if arch:
        out["CIBW_ARCHS"] = _cibw_arch(platform, arch)

    # cibuildwheel reads this from the host env and derives the wheel's platform tag from it.
    if platform == "macos" and arch:
        target = build.get("macos_deployment_target", {}).get(_cibw_arch(platform, arch))
        if target:
            out["MACOSX_DEPLOYMENT_TARGET"] = str(target)

    out["CIBW_BUILD_FRONTEND"] = "build[uv]" if _resolve_use_uv(cfg) else "pip"
    return out


# ---------------------------------------------------------------------------
# Neutral build plan (no runner labels; see CONVENTIONS.md)
# ---------------------------------------------------------------------------


def build_plan(cfg: Config) -> Dict[str, Any]:
    """Emit the vendor-NEUTRAL plan: ABSTRACT dimensions only, no runner labels or
    container images (the adapter attaches those). See CONVENTIONS.md.

      * build units: pure python -> exactly ONE unit (no platform/arch/ssl/abi3 axis)
                     abi3=true  -> one unit per (platform, arch, libc, ssl), pythons[]
                     abi3=false -> additionally keyed by python (one per python)
      * validate / test:         per (platform, arch, libc?, python, install_type),
                                 a wide fan-out for parallelism and fast feedback.
    libc (manylinux/musllinux) is present only for linux/alpine units, never macos/windows.
    """
    support = cfg.raw.get("support", {})
    build = cfg.raw.get("build", {})
    pyvers = list(support.get("python_versions", []))
    arches = list(support.get("architectures", []))
    plats_by_arch = support.get("platforms", {})
    libc_map = build.get("libc", {})
    ssl = str(build.get("ssl", "boringssl")).lower()
    abi3 = bool(build.get("abi3", False))
    build_type = str(build.get("build_type", "RelWithDebInfo"))
    install_types = list(cfg.raw.get("test", {}).get("install_types", ["sdist", "wheel"]))
    pure_python = resolve_project(cfg) in PURE_PYTHON_PROJECTS

    def _keyed(platform: str, arch: str, libc: Optional[str]) -> Dict[str, Any]:
        d: Dict[str, Any] = {"platform": platform, "arch": arch}
        if libc:
            d["libc"] = libc
        return d

    build_units: List[Dict[str, Any]] = []
    validate_units: List[Dict[str, Any]] = []
    test_units: List[Dict[str, Any]] = []
    seen: set = set()

    # A pure-Python project compiles nothing, so ONE `py3-none-any` wheel serves every
    # platform, arch and interpreter: the build axis collapses to a single unit built on
    # whatever node the adapter picks. Fanning it out would produce N identical wheels
    # racing for the same filename at aggregate time. validate/test still fan out in full
    # below, since one wheel is exactly the reason to prove it imports and passes everywhere.
    if pure_python:
        build_units.append({
            "pure_python": True,
            "build_python": str(support.get("default_python") or _min_python([str(v) for v in pyvers])),
            "wheel_tag": "py3-none-any",
        })

    for arch in arches:
        for platform in plats_by_arch.get(arch, []):
            seen.add(platform)
            libc = libc_map.get(platform)  # None for macos/windows
            if pure_python:
                pass  # the single unit above already covers every platform
            elif abi3:
                unit = _keyed(platform, arch, libc)
                # `build_python` is the interpreter the unit is COMPILED with. For abi3 that
                # is the floor, not any member of `pythons`: the wheel claims the floor's
                # stable ABI, and on Windows the host interpreter also picks the import
                # library. Non-abi3 units answer the same question with `python`.
                unit.update({"ssl": ssl, "abi3": True, "pythons": pyvers,
                             "build_python": abi3_floor(cfg), "build_type": build_type})
                build_units.append(unit)
            else:
                for py in pyvers:
                    unit = _keyed(platform, arch, libc)
                    unit.update({"ssl": ssl, "abi3": False, "python": py, "build_type": build_type})
                    build_units.append(unit)
            for py in pyvers:
                for itype in install_types:
                    cell = _keyed(platform, arch, libc)
                    cell.update({"python": py, "install_type": itype})
                    validate_units.append(dict(cell))
                    test_units.append(dict(cell))

    build_out: Dict[str, Any] = {
        "has_linux": "linux" in seen,
        "has_macos": "macos" in seen,
        "has_windows": "windows" in seen,
        "has_alpine": "alpine" in seen,
        "units": build_units,
    }
    # Adapters branch on this to skip the whole per-platform build fan-out (and, for
    # Jenkins, the `image` stage) rather than inferring it from a unit's shape.
    if pure_python:
        build_out["pure_python"] = True
    return {
        "build": build_out,
        "validate": {"units": validate_units},
        "test": {"units": test_units},
    }


def validate_config(cfg: Config) -> tuple:
    """Coherence-check the MERGED config. Returns (errors, warnings). Errors are
    fatal (e.g. an override emptied the matrix); warnings are advisory."""
    errors: List[str] = []
    warnings: List[str] = []
    support = cfg.raw.get("support", {})
    build = cfg.raw.get("build", {})

    if not support.get("python_versions"):
        errors.append("support.python_versions is empty (an override may have dropped everything)")
    known_floor = (cfg.raw.get(_GATE_KEY) or {}).get(_PYTHON_FLOOR_KEY)
    default_py = support.get("default_python")
    if isinstance(known_floor, dict) and default_py:
        try:
            if _ver_tuple(default_py) < _ver_tuple(known_floor["floor"]):
                errors.append(
                    f"support.default_python {default_py} is below the python floor "
                    f"{known_floor['floor']} ({known_floor['source']}); sdist and other "
                    f"single-node stages would run on a python the SDK refuses")
        except ValueError:
            pass
    if not support.get("architectures"):
        errors.append("support.architectures is empty")
    for arch in support.get("architectures", []):
        if not support.get("platforms", {}).get(arch):
            warnings.append(f"no platforms selected for arch '{arch}'; it will produce no units")

    # A pure-Python project links no SSL and builds no abi3 wheel, so requiring a coherent
    # build.ssl / build.abi3 block would force its config to carry values nothing reads -
    # and a stale one would then read as reviewed fact. Declaring one is the warning instead.
    # The commit gates below still apply: they gate support.python_versions, which a
    # pure-Python project has exactly like any other.
    pure_python = resolve_project(cfg) in PURE_PYTHON_PROJECTS
    if pure_python:
        for key in ("ssl", "openssl_version", "abi3", "abi3_floor", "set_cpm_cache", "libc",
                    "ca_bundle", "ca_bundle_normalize", "archive_debug_symbols",
                    "macos_deployment_target"):
            if key in build:
                warnings.append(
                    f"build.{key} is set, but this project is pure Python and reads none of "
                    f"the C++ core build knobs; the value is ignored")
    else:
        ssl = str(build.get("ssl", "boringssl")).lower()
        if ssl not in ("boringssl", "openssl"):
            errors.append(f"build.ssl must be boringssl|openssl (got '{ssl}')")
        if ssl == "openssl" and not build.get("openssl_version"):
            warnings.append("build.ssl=openssl but build.openssl_version is unset")
        errors.extend(_ca_bundle_errors(build.get("ca_bundle")))
        archive = str(build.get("archive_debug_symbols", "auto")).strip().lower()
        if archive not in _ARCHIVE_DEBUG_VALUES:
            errors.append(f"build.archive_debug_symbols must be "
                          f"{'|'.join(_ARCHIVE_DEBUG_VALUES)} (got '{archive}')")
        targets = build.get("macos_deployment_target", {})
        if not isinstance(targets, dict) or not set(targets) <= {"x86_64", "arm64"}:
            errors.append("build.macos_deployment_target must map x86_64 / arm64 to a version")
        else:
            for arch_key, value in targets.items():
                if not re.fullmatch(r"\d+\.\d+", str(value)):
                    errors.append(f"build.macos_deployment_target.{arch_key} must be "
                                  f"MAJOR.MINOR (got '{value}')")

    # --- commit gates ---------------------------------------------------------
    # An unevaluatable gate is fatal, not advisory: it fails by leaving the entry in place,
    # so the run gets a plausible-looking plan built from the wrong matrix. It nearly always
    # means the node resolving the plan has no SDK checkout, so point CBCI_PROJECT_ROOT (or
    # cwd) at a real git tree.
    #
    # The one exemption is an EXPLICIT override, which supersedes its gate and makes the
    # indeterminacy moot. That keeps a pipeline with no SDK checkout legitimate (release-verify
    # installs a PUBLISHED artifact and pins its own matrix) without a bypass flag that a
    # source-building pipeline could inherit by accident.
    gates = cfg.raw.get(_GATE_KEY, {})
    for domain, msg, pinned in _gate_findings(cfg):
        if domain not in _SDIST_ONLY_GATES:
            (warnings if pinned else errors).append(msg)

    # ABI3=true against a checkout the gate says predates abi3 support would build the coarse
    # abi3 plan on an SDK that cannot honor it: one wheel per platform, built only on the
    # floor, leaving every other interpreter with nothing.
    if gates.get("abi3_override") is True and gates.get("abi3") == "disabled":
        errors.append(
            "ABI3=true was requested, but build.abi3's commit gate reports this checkout "
            "predates abi3 support in the SDK. Drop the override (or use ABI3=auto) to let "
            "the gate decide.")

    # --- pytest layouts --------------------------------------------------------
    pytest_raw = cfg.raw.get("test", {}).get("pytest", {}) or {}
    for scope, block in [("test.pytest", pytest_raw)] + [
            (f"test.pytest.{k}", v) for k, v in pytest_raw.items() if isinstance(v, dict)]:
        for i, layout in enumerate(block.get("layouts") or []):
            if not (isinstance(layout, dict) and isinstance(layout.get("name"), str)
                    and isinstance(layout.get("when_exists"), str)):
                errors.append(f"{scope}.layouts[{i}] needs string 'name' and 'when_exists' keys")

    # --- docs generator --------------------------------------------------------
    if _docs_generator_setting(cfg) not in _DOCS_GENERATORS:
        errors.append(f"docs.generator must be one of {'|'.join(_DOCS_GENERATORS)} "
                      f"(got '{_docs_generator_setting(cfg)}')")

    # --- abi3 floor coherence -------------------------------------------------
    if build.get("abi3", False) and not pure_python:
        floor = abi3_floor(cfg)
        pyvers = [str(v) for v in support.get("python_versions", [])]
        try:
            floor_t = _ver_tuple(floor)
        except ValueError:
            errors.append(f"build.abi3_floor must be MAJOR.MINOR (got '{floor}')")
        else:
            below = [v for v in pyvers if _ver_tuple(v) < floor_t]
            if below:
                errors.append(
                    f"build.abi3 is on with abi3_floor={floor}, but support.python_versions "
                    f"still carries {below}, which cannot install a cp{floor.replace('.', '')}-abi3 "
                    f"wheel. Raise the floor or drop those versions.")
            elif pyvers and _ver_tuple(_min_python(pyvers)) > floor_t:
                warnings.append(
                    f"build.abi3_floor={floor} is below the lowest supported python "
                    f"({_min_python(pyvers)}), so the wheel advertises a version never tested; "
                    f"consider setting abi3_floor to {_min_python(pyvers)}")
    errors.extend(_test_api_config_errors(cfg))
    return errors, warnings


# ---------------------------------------------------------------------------
# Test-setup generation
# ---------------------------------------------------------------------------


# Per-project artifact-isolation test layout. `rename` maps each repo API package to the
# short test-tree dir (couchbase->cb) so that, running from the test tree, there is NO
# `couchbase/` source dir to shadow the INSTALLED package: `import couchbase` resolves to
# the wheel/sdist under test.
PROJECT_TEST_LAYOUT = {
    "PYCBC": {
        "tree": "pycbc_test",
        "rename": {"acouchbase": "acb", "couchbase": "cb", "txcouchbase": "txcb"},
        # Package-init bodies for the renamed test-tree dirs (default: empty). The txcouchbase
        # package installs the Twisted reactor UNCONDITIONALLY at import time (unguarded
        # asyncioreactor.install in txcouchbase/__init__.py), so it must be imported exactly
        # ONCE, at package-init, before any txcb test module loads. Otherwise the first
        # in-test `import txcouchbase` collides with pytest-asyncio's loop mid-collection and
        # every txcb file fails with ReactorAlreadyInstalledError. Keyed by original API name.
        "package_init": {"txcouchbase": "import txcouchbase\n"},
        # Additional test trees, copied exactly as `tests` is (per-api and top-level) and
        # given their own rendered test_config.ini, but only when the checkout carries them:
        # an absent one is skipped, so one CI-core serves branches on either side of the
        # change. TEMPORARY: master has renamed tests_v2 to `tests`; delete this key once no
        # change based before that rename still needs building.
        "extra_test_dirs": ["tests_v2"],
        # A checkout that has `test_requirements` is installed from it as is. Otherwise CI
        # picks `reqs` out of `dev_requirements`.
        "test_requirements": "test_requirements.txt",
        "dev_requirements": "dev_requirements.txt",
        # pytest-xdist is INSTALLED, not switched on: `-n` comes from the per-api opts, and
        # the suites differ in whether they tolerate it. It is optional because the release
        # branches do not pin it.
        "reqs": ["pytest", "pytest-asyncio", "pytest-rerunfailures", "pytest-xdist", "requests",
                 "Faker", "faker-vehicle", "Twisted"],
        "optional_reqs": ["pytest-xdist"],
        "test_ini": "operational",
    },
    "PYCBCC": {
        "tree": "pycbcc_test",
        "rename": {"acouchbase_columnar": "acb", "couchbase_columnar": "cb"},
        "dev_requirements": "dev_requirements.txt",
        "reqs": ["pytest", "pytest-asyncio", "pytest-rerunfailures", "requests"],
        "test_ini": "columnar",
    },
    "PYCBAC": {
        "tree": "pycbac_test",
        "rename": {"acouchbase_analytics": "acb", "couchbase_analytics": "cb"},
        "dev_requirements": "requirements-dev.in",
        "reqs": ["aiohttp", "pytest"],
        "test_ini": "analytics",
    },
}


def _load_tomllib():
    """Return a TOML loader: stdlib `tomllib` (py3.11+) or the `tomli` backport."""
    try:
        import tomllib  # type: ignore[import-not-found]
        return tomllib
    except ImportError:
        try:
            import tomli  # type: ignore[import-not-found]
            return tomli
        except ImportError:
            print("ERROR: tomllib (py3.11+) or tomli is required to parse pyproject.toml", file=sys.stderr)
            sys.exit(1)


def _transform_conftest(text: str, rename: Dict[str, str]) -> str:
    """Remap API package names to the renamed test-tree dirs.

    Only path refs, EQUALITY-comparison string literals and dict-KEY string literals are
    rewritten, NOT every `'couchbase'`, so this never clobbers e.g.
    `import_module('couchbase')`. Longest API name first so `couchbase` cannot
    partial-match inside `acouchbase`.

    The dict-key form is how the conftest maps a nodeid's first path segment to its API
    marker (`{'couchbase': pytest.mark.pycbc_couchbase}`). Missing it leaves every test
    unmarked, so `-m pycbc_couchbase` deselects the whole suite.
    """
    for api in sorted(rename, key=len, reverse=True):
        short = rename[api]
        q = re.escape(api)
        # path refs:   <api>/tests -> <short>/tests   (boundary before <api>)
        text = re.sub(rf'(?<![\w.]){q}/tests', f'{short}/tests', text)
        # comparison literals on either side of ==/!=, single OR double quoted:
        text = re.sub(rf'(==|!=)(\s*)([\'"]){q}\3', rf'\1\2\3{short}\3', text)
        text = re.sub(rf'([\'"]){q}\1(\s*)(==|!=)', rf'\1{short}\1\2\3', text)
        # dict keys:   'couchbase': -> 'cb':
        text = re.sub(rf'([\'"]){q}\1(\s*):', rf'\1{short}\1\2:', text)
    return text


def _remap_testpath(testpath: str, rename: Dict[str, str]) -> str:
    """Remap a pyproject testpaths entry's leading API package (couchbase/... -> cb/...)."""
    for api in sorted(rename, key=len, reverse=True):
        if testpath == api or testpath.startswith(api + "/"):
            return rename[api] + testpath[len(api):]
    return testpath


def _ini_render_value(key: str, val: Any) -> List[str]:
    """One [tool.pytest.ini_options] entry as pytest.ini lines.

    A list becomes pytest's indented multi-line form, except a one-element list, which stays
    inline. TOML bools are lowercased: `True` parses, but nothing else in a pytest.ini is
    spelled that way.
    """
    if isinstance(val, bool):
        return [f"{key} = {'true' if val else 'false'}"]
    if isinstance(val, (list, tuple)):
        if len(val) == 1:
            return [f"{key} = {val[0]}"]
        return [f"{key} ="] + [f"    {item}" for item in val]
    if isinstance(val, dict):
        raise ValueError(
            f"[tool.pytest.ini_options] key '{key}' is a table, which the ini format cannot hold")
    return [f"{key} = {val}"]


def _build_pytest_ini(pyproject_path: str, rename: Dict[str, str]) -> str:
    """Render pytest.ini from pyproject's [tool.pytest.ini_options], remapping testpaths.

    Every key is carried across, in document order. A pass-through and not a list of known
    keys because an unlisted key is dropped SILENTLY: pytest never warns about a setting it
    was not given, so the tree just behaves differently from the same suite run locally, with
    nothing in the log saying why. `asyncio_default_fixture_loop_scope` was lost that way.

    `testpaths` is the only key naming API directories, so it is the only one remapped
    (couchbase/tests -> cb/tests). Nothing else here has to know what the SDK's test dirs are
    called, which is what lets them be renamed without touching this.
    """
    tomllib = _load_tomllib()
    with open(pyproject_path, "rb") as f:
        data = tomllib.load(f)
    ini = data.get("tool", {}).get("pytest", {}).get("ini_options")
    if not isinstance(ini, dict):
        raise ValueError(f"no [tool.pytest.ini_options] table in {pyproject_path}")

    out: List[str] = ["[pytest]"]
    for key, val in ini.items():
        if key == "testpaths":
            val = [_remap_testpath(tp, rename) for tp in val]
        out.extend(_ini_render_value(key, val))
    out.append("")
    return "\n".join(out)


def _analytics_test_config_ini(cfg: Config) -> str:
    """Render tests/test_config.ini for PYCBAC (Analytics / Operational Insights).

    Ported from the legacy gha.sh `build_test_config_ini`, with two deliberate changes:

      * `disable_server_cert_verification`, not `tls_verify`. The SDK's own reader
        (tests/operational_insights_config.py) looks for the former and nothing reads the
        latter, so the legacy key was inert, which left cert verification pinned to the
        reader's `fallback='ON'` (i.e. verification DISABLED) with no way to turn it on.
      * CBDC_CONNSTR is parsed for scheme/host/port when present, exactly as the legacy
        script did, so the cbdinocluster-provisioned endpoint still wins over the defaults.

    The section key stays `[analytics]`: it is the SDK's on-disk contract, not a name that
    tracks the product rename.
    """
    connstr = os.environ.get("CBDC_CONNSTR") or os.environ.get("CBCI_TEST_HOST_URL")
    scheme = host = port = None
    if connstr:
        from urllib.parse import urlparse
        parsed = urlparse(connstr)
        scheme = parsed.scheme or None
        host = parsed.hostname or None
        port = str(parsed.port) if parsed.port is not None else None

    scheme = scheme or os.environ.get("PYCBAC_SCHEME", "https")
    host = host or os.environ.get("PYCBAC_HOST") or os.environ.get("CBCI_TEST_HOST") or "127.0.0.1"
    port = port or os.environ.get("PYCBAC_PORT", "18095")
    username = os.environ.get("PYCBAC_USERNAME", "Administrator")
    password = os.environ.get("PYCBAC_PASSWORD", "password")
    nonprod = os.environ.get("PYCBAC_NONPROD", "OFF")
    # ON preserves today's EFFECTIVE behavior, and turning it off here would break the run.
    # The chain: cbdino allocates with use_dino_certs, so the cluster serves certificates
    # from a NONPROD CA; the SDK only trusts that CA when `nonprod` is on, and nothing sets
    # PYCBAC_NONPROD, so it is off. Verifying against the Capella CAs would then fail the
    # handshake. The legacy script wrote `tls_verify`, which the SDK's reader does not look
    # at, so verification was in fact governed by that reader's own permissive fallback -
    # inert key, permissive result. Writing the key the reader DOES read makes the state
    # explicit and overridable, which is the prerequisite for fixing it; the fix itself is
    # nonprod=ON plus verification=ON, and belongs with a run that can be watched.
    disable_verify = os.environ.get("PYCBAC_DISABLE_SERVER_CERT_VERIFICATION", "ON")
    fqdn = os.environ.get("PYCBAC_FQDN")

    lines = [
        "[analytics]",
        f"scheme = {scheme}",
        f"host = {host}",
        f"port = {port}",
        f"username = {username}",
        f"password = {password}",
        f"nonprod = {nonprod}",
        f"disable_server_cert_verification = {disable_verify}",
    ]
    if fqdn:
        lines.append(f"fqdn = {fqdn}")
    lines.append("")
    return "\n".join(lines)


def _build_test_config_ini(prefix: str, cfg: Config) -> str:
    """Render tests/test_config.ini. Operational uses realserver/gocaves; values come
    from PYCBC_* / CBCI_* env with sensible defaults.
    """
    if prefix == "PYCBAC":
        return _analytics_test_config_ini(cfg)
    if prefix != "PYCBC":
        raise NotImplementedError(f"test_config.ini for {prefix} is not implemented")

    # Read from CBCI_TEST_CLUSTER (mock | realserver), falling back to config 'test.cluster'
    # and then to 'mock' as the default for unit.
    cluster = os.environ.get("CBCI_TEST_CLUSTER") or cfg.raw.get("test", {}).get("cluster", "mock")

    host = os.environ.get("PYCBC_HOST") or os.environ.get("CBCI_TEST_HOST")
    if not host:
        host = "localhost" if cluster == "mock" else "127.0.0.1"

    port = os.environ.get("PYCBC_PORT", "8091")
    username = os.environ.get("PYCBC_USERNAME", "Administrator")
    password = os.environ.get("PYCBC_PASSWORD", "password")
    bucket = os.environ.get("PYCBC_BUCKET_NAME", "default")

    if cluster == "mock":
        real_enabled = "False"
        mock_enabled = "True"
    else:
        real_enabled = "True"
        mock_enabled = "False"

    return "\n".join([
        "[realserver]",
        f"enabled = {real_enabled}",
        f"host = {host}",
        f"port = {port}",
        f"admin_username = {username}",
        f"admin_password = {password}",
        f"bucket_name = {bucket}",
        f"bucket_password = {password}",
        "",
        "[gocaves]",
        f"enabled = {mock_enabled}",
        f"version = {gocaves_version(cfg)}",
        f"url = {GOCAVES_URL}",
        "",
    ])


def _read_requirements(path: str, seen: Optional[Set[str]] = None) -> List[str]:
    """Requirement lines of `path` with its `-r` includes expanded in place.

    Comments, blank lines and other pip options (`-c`, `--index-url`) are dropped: the
    result is written to a different directory, where a relative path would not resolve.
    """
    path = os.path.abspath(path)
    if not os.path.isfile(path):
        raise FileNotFoundError(f"requirements file not found: {path}")
    seen = set() if seen is None else seen
    if path in seen:
        return []
    seen.add(path)

    include = re.compile(r"^(?:-r|--requirement)(?:\s+|=)(\S+)$")
    lines: List[str] = []
    with open(path, "r") as f:
        for raw in f:
            line = raw.split(" #", 1)[0].strip()
            if not line or line.startswith("#"):
                continue
            m = include.match(line)
            if m:
                lines += _read_requirements(
                    os.path.join(os.path.dirname(path), m.group(1)), seen)
            elif not line.startswith("-"):
                lines.append(line)
    return lines


def _build_requirements_test(root: str, layout: Dict[str, Any]) -> str:
    """The test deps for the checkout at `root`, as a self-contained requirements file.

    When the checkout has the layout's `test_requirements` file, that file (includes
    expanded) is the answer. Otherwise each of `reqs` is picked out of `dev_requirements`
    with its version pin. A req that matches nothing fails the build unless it is listed in
    `optional_reqs`, so a pin that moves somewhere CI does not look surfaces here instead of
    as an ImportError at collection.
    """
    test_req = layout.get("test_requirements")
    if test_req and os.path.isfile(os.path.join(root, test_req)):
        lines = _read_requirements(os.path.join(root, test_req))
        return "\n".join(list(dict.fromkeys(lines)) + [""])

    lines = _read_requirements(os.path.join(root, layout["dev_requirements"]))
    reqs = layout.get("reqs", [])
    if not reqs:
        return "\n".join(list(dict.fromkeys(lines)) + [""])

    sep = re.compile(r"[=~><!;\[ ]")

    def norm(name: str) -> str:
        return re.sub(r"[-_.]+", "-", name).lower()

    matched: List[str] = []
    missing: List[str] = []
    for req in reqs:
        hits = [ln for ln in lines if norm(sep.split(ln)[0]) == norm(req)]
        if not hits and req not in layout.get("optional_reqs", []):
            missing.append(req)
        matched += hits
    if missing:
        raise ValueError(f"{layout['dev_requirements']} (with its -r includes) does not pin: "
                         + ", ".join(missing))
    return "\n".join(list(dict.fromkeys(matched)) + [""])


def _copy_py_tree(src_dir: str, dst_dir: str, only_py: bool) -> None:
    """Copy a test dir into the test tree. only_py: just *.py (api/tests); else everything.

    Recursive in BOTH modes. The api trees carry package SUBDIRS (tests/tracing_tests,
    tests/metrics_tests, tests_v2/_generated), and a flat copy drops them without a word,
    which reads downstream as "that suite has no tests" rather than as an error.

    A missing src_dir returns quietly: that is how an optional tree (`extra_test_dirs`) is
    gated, so a checkout that does not carry one still builds.
    """
    if not os.path.isdir(src_dir):
        return

    def _ignore(dirpath: str, names: List[str]) -> Set[str]:
        # __pycache__ and test_logs are run artifacts, absent from a CI checkout and present
        # in a developer's, so dropping them keeps a local tree identical to CI's.
        skip = {n for n in names if n in ("__pycache__", "test_logs")}
        if only_py:
            skip |= {n for n in names
                     if not n.endswith(".py") and not os.path.isdir(os.path.join(dirpath, n))}
        return skip

    shutil.copytree(src_dir, dst_dir, dirs_exist_ok=True, ignore=_ignore)


def test_setup(cfg: Config, output_path: str) -> None:
    """Build the artifact-isolation test tree + generated config. Prints the resolved
    test-tree path as the LAST stdout line so tasks.sh can cd into it.

    Layout (PYCBC): <output>/pycbc_test/{cb,acb,txcb}/tests + /tests + conftest.py +
    pytest.ini, and tests/test_config.ini + requirements-test.txt.

    Built into a TEMP sibling dir and renamed into place only once every step has
    succeeded. `open(path, "w")` truncates its file BEFORE the content argument is
    evaluated, so a crash mid-build (say _load_tomllib's sys.exit in step 4) would leave
    an EMPTY pytest.ini behind. tasks.sh/tasks.ps1 detect a pre-built tree by pytest.ini's
    mere EXISTENCE, so that empty file would be "reused" as valid on every later retry.
    """
    prefix = resolve_project(cfg)
    if prefix not in PROJECT_TEST_LAYOUT:
        print(f"ERROR: test-setup unsupported for project {prefix}", file=sys.stderr)
        sys.exit(1)
    layout = PROJECT_TEST_LAYOUT[prefix]
    root = os.environ.get("CBCI_PROJECT_ROOT") or os.getcwd()
    output_path_abs = os.path.abspath(output_path)
    final_root = os.path.join(output_path_abs, layout["tree"])
    # Resolved, not read straight off the layout: for a checkout whose API packages were
    # renamed (Analytics -> Operational Insights) the table's map names directories that no
    # longer exist, and step 1 below would fail on the first one.
    rename = _resolve_names(cfg)["rename"]
    package_init = layout.get("package_init", {})
    extra_dirs = layout.get("extra_test_dirs", [])

    test_root = tempfile.mkdtemp(prefix=layout["tree"] + ".tmp-", dir=output_path_abs)
    try:
        # 1. Renamed API test dirs (couchbase/tests -> cb/tests) + package __init__. The init
        # is empty unless the layout specifies a body (see package_init: e.g. txcb must
        # `import txcouchbase` at package-init to install the Twisted reactor exactly once).
        for api, short in rename.items():
            _copy_py_tree(os.path.join(root, api, "tests"),
                          os.path.join(test_root, short, "tests"), only_py=True)
            for extra in extra_dirs:
                _copy_py_tree(os.path.join(root, api, extra),
                              os.path.join(test_root, short, extra), only_py=True)
            # The copies above create `short` only for a tree that exists, and every tree
            # here is optional, so the package dir is made outright rather than assumed.
            os.makedirs(os.path.join(test_root, short), exist_ok=True)
            with open(os.path.join(test_root, short, "__init__.py"), "w") as f:
                f.write(package_init.get(api, ""))

        # 2. Top-level tests/ (shared fixtures/helpers) copied verbatim.
        _copy_py_tree(os.path.join(root, "tests"), os.path.join(test_root, "tests"), only_py=False)
        for extra in extra_dirs:
            _copy_py_tree(os.path.join(root, extra), os.path.join(test_root, extra), only_py=False)

        # 3. conftest.py, with the API package names remapped.
        conftest_src = os.path.join(root, "conftest.py")
        if os.path.isfile(conftest_src):
            with open(conftest_src, "r") as f:
                transformed = _transform_conftest(f.read(), rename)
            with open(os.path.join(test_root, "conftest.py"), "w") as f:
                f.write(transformed)

        # 4. pytest.ini (remapped testpaths) at the tree root.
        pyproject = os.path.join(root, "pyproject.toml")
        if os.path.isfile(pyproject):
            with open(os.path.join(test_root, "pytest.ini"), "w") as f:
                f.write(_build_pytest_ini(pyproject, rename))

        # 5. tests/test_config.ini + requirements-test.txt.
        os.makedirs(os.path.join(test_root, "tests"), exist_ok=True)
        with open(os.path.join(test_root, "tests", "test_config.ini"), "w") as f:
            f.write(_build_test_config_ini(prefix, cfg))
        # Each extra tree reads its OWN ini: they are separate packages with separate config
        # readers, and one left un-rendered points a realserver run at the mock instead,
        # which reports green. Written only into a tree that exists.
        for extra in extra_dirs:
            extra_dir = os.path.join(test_root, extra)
            if os.path.isdir(extra_dir):
                with open(os.path.join(extra_dir, "test_config.ini"), "w") as f:
                    f.write(_build_test_config_ini(prefix, cfg))
        with open(os.path.join(test_root, "requirements-test.txt"), "w") as f:
            f.write(_build_requirements_test(root, layout))

        # A tree from an earlier run has to go before the swap, or os.rename fails on a
        # non-empty destination. Doing it here, after every step above has succeeded, keeps
        # the window where neither tree exists as short as a rmtree plus a rename.
        if os.path.isdir(final_root):
            shutil.rmtree(final_root)
        os.rename(test_root, final_root)
    except BaseException:
        # BaseException, not Exception: _load_tomllib()'s failure path is sys.exit(1), which
        # raises SystemExit; an Exception-only except would miss it and leak the temp dir.
        shutil.rmtree(test_root, ignore_errors=True)
        raise

    print(final_root)


def pytest_config(cfg: Config, stage: Optional[str] = None) -> Dict[str, str]:
    """The resolved `test.pytest` string keys for one test stage: {api}_cmd / {api}_opts.

    Resolution is stage-specific-then-flat: `test.pytest.<stage>.<key>` wins over
    `test.pytest.<key>`. A project whose unit and integration runs use the SAME pytest
    invocation states the flat keys only and never sees the stage blocks; a project that
    selects tests by MARKER needs both, because the marker differs per stage.

    PYCBAC is the marker case. Its suite tags every test `pycbac_unit` or
    `pycbac_integration` (pyproject markers), so a flat `-m pycbac_acouchbase` selects both,
    and a unit job with no cluster would then run the integration tests. PYCBC separates the
    two by CLUSTER (gocaves vs realserver) rather than by marker, so its stage block only
    changes options, through `layouts`.

    Stage blocks are additive: with no `<stage>` block present this returns the flat keys.

    Then the first entry of `layouts` (see pytest_layout) whose file is in the checkout
    overlays its keys. The options a test tree accepts depend on the tree (`--real-server`
    is an unknown argument to an older one), so they are chosen per checkout. No match
    leaves the keys as resolved above.
    """
    pytest_cfg = _stage_pytest(cfg, stage)
    layout = pytest_layout(pytest_cfg)
    if layout:
        for key, value in layout.items():
            if key not in ("name", "when_exists"):
                pytest_cfg[key] = value
    # str-only: drops the nested stage blocks and layouts, plus any non-string knob.
    return {k: v for k, v in pytest_cfg.items() if isinstance(v, str)}


def _stage_pytest(cfg: Config, stage: Optional[str]) -> Dict[str, Any]:
    """`test.pytest` with the `<stage>` block's keys laid over it, before layout selection."""
    pytest_cfg = dict(cfg.raw.get("test", {}).get("pytest", {}) or {})
    if stage:
        pytest_cfg.update(pytest_cfg.get(stage) or {})
    return pytest_cfg


def pytest_layout(pytest_cfg: Dict[str, Any], project_root: Optional[str] = None) -> Optional[Dict[str, Any]]:
    """The first `layouts` entry whose `when_exists` path is in the SDK checkout, or None.

    Keyed on a file rather than a commit gate, so a patchset that changes the test tree
    selects its own options before its sha exists, and maintenance branches keep theirs."""
    root = project_root or os.environ.get("CBCI_PROJECT_ROOT") or os.getcwd()
    for layout in pytest_cfg.get("layouts") or []:
        if os.path.exists(os.path.join(root, layout["when_exists"])):
            return layout
    return None


TEST_APIS = ("acouchbase", "couchbase", "txcouchbase")
_WEEKDAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")


def _utc_today() -> datetime.date:
    return datetime.datetime.now(datetime.timezone.utc).date()


def scheduled_api(cfg: Config, day: Optional[datetime.date] = None) -> str:
    """The API ci-config `test.schedule.api_by_weekday` names for `day` (default: today, UTC).

    Resolved at run time rather than passed by the trigger, so a plain cron (Jenkins or GHA)
    gets the rotation without per-firing parameters."""
    day = day or _utc_today()
    weekday = _WEEKDAYS[day.weekday()]
    table = (cfg.raw.get("test", {}).get("schedule", {}) or {}).get("api_by_weekday") or {}
    api = str(table.get(weekday) or "").strip().lower()
    if api not in TEST_APIS:
        print(f"ERROR: test.schedule.api_by_weekday has no valid API for {weekday} ({api!r})",
              file=sys.stderr)
        sys.exit(1)
    return api


def auto_apis(cfg: Config, project_root: Optional[str] = None) -> List[str]:
    """The APIs a run may select on its own (the rotation, a PR's extra API cells).

    Every configured API when the checkout has `test.schedule.rotate_when_exists` (the
    rewritten test tree), else just default_api: older trees only ever ran the classic API
    unattended. A project with no default_api (PYCBAC) always gets every configured API."""
    pytest_cfg = _stage_pytest(cfg, None)
    configured = [a for a in TEST_APIS if pytest_cfg.get(f"{a}_cmd")]
    default = str(pytest_cfg.get("default_api") or "").strip().lower()
    marker = (cfg.raw.get("test", {}).get("schedule", {}) or {}).get("rotate_when_exists")
    if not default or not marker:
        return configured
    root = project_root or os.environ.get("CBCI_PROJECT_ROOT") or os.getcwd()
    return configured if os.path.exists(os.path.join(root, marker)) else [default]


def resolve_test_api(cfg: Config, stage: Optional[str] = None) -> Optional[str]:
    """The one API this run tests, or None for every API with a `{api}_cmd`.

    CBCI_TEST_API is `couchbase|acouchbase|txcouchbase|scheduled`; blank falls back to
    `test.pytest.default_api`. A project with no default_api (PYCBAC, whose small suites run
    both APIs on every build) gets None and keeps running them all."""
    requested = (os.environ.get("CBCI_TEST_API") or "").strip().lower()
    if not requested:
        default = (pytest_config(cfg, stage).get("default_api") or "").strip().lower()
        if default:
            print(f"[engine] test api: {default} (default_api)", file=sys.stderr)
        return default or None
    if requested == "scheduled":
        day = _utc_today()
        weekday = _WEEKDAYS[day.weekday()]
        api = scheduled_api(cfg, day)
        allowed = auto_apis(cfg)
        if api not in allowed:
            print(f"[engine] test api: {allowed[0]} (scheduled {api} for {weekday}, but this "
                  f"checkout predates the rotation)", file=sys.stderr)
            return allowed[0]
        print(f"[engine] test api: {api} (scheduled, {weekday})", file=sys.stderr)
        return api
    if requested not in TEST_APIS:
        print(f"ERROR: invalid CBCI_TEST_API: {requested!r} "
              f"(expected one of: {', '.join(TEST_APIS + ('scheduled',))})", file=sys.stderr)
        sys.exit(1)
    print(f"[engine] test api: {requested} (CBCI_TEST_API)", file=sys.stderr)
    return requested


def _test_api_config_errors(cfg: Config) -> List[str]:
    """default_api and every api_by_weekday entry must name an API with a `{api}_cmd`, so a
    bad rotation fails `validate-config` rather than the night it comes up."""
    errors: List[str] = []
    test = cfg.raw.get("test", {}) or {}
    pytest_cfg = _stage_pytest(cfg, None)
    default = str(pytest_cfg.get("default_api") or "").strip().lower()
    if default and not pytest_cfg.get(f"{default}_cmd"):
        errors.append(f"test.pytest.default_api {default!r} has no test.pytest.{default}_cmd")
    table = (test.get("schedule", {}) or {}).get("api_by_weekday") or {}
    for weekday, api in table.items():
        api = str(api or "").strip().lower()
        if weekday not in _WEEKDAYS:
            errors.append(f"test.schedule.api_by_weekday: unknown weekday {weekday!r}")
        elif not pytest_cfg.get(f"{api}_cmd"):
            errors.append(f"test.schedule.api_by_weekday.{weekday} {api!r} has no test.pytest.{api}_cmd")
    missing = [d for d in _WEEKDAYS if d not in table]
    if table and missing:
        errors.append(f"test.schedule.api_by_weekday is missing {', '.join(missing)}")
    return errors


def test_cmds(cfg: Config, stage: Optional[str] = None) -> List[str]:
    """Pytest invocations for the test stage, from ci-config test.pytest. One line for the API
    resolve_test_api picks, or one per configured API when it picks none. Each line is
    `<cmd> <opts>` ready to run (cmd carries the `-m '<markers>'`). CBCI_TEST_COMMAND still
    replaces all of it.

    When test logging is on (TEST_LOGGING -> CBCI_TEST_LOG_LEVEL, or ci-config
    test.pytest.log_level), each command is prefixed inline with the SDK's log-level env var
    (the SDK auto-configures a console logger at that level on import) and given `-s`, so
    pytest doesn't swallow the SDK's own console output on a passing run. The inline env prefix
    survives tasks.sh's `eval` + junit-xml append.

    The var NAME comes from ci-config `test.pytest.log_level_var`, defaulting to
    `{PREFIX}_LOG_LEVEL`. It is configurable because it is the SDK's own public knob and so
    tracks the SDK's namespace, not CI's project prefix. The renamed Operational Insights
    client reads PYCBOI_LOG_LEVEL while CI still calls the project PYCBAC. Getting this wrong
    fails SILENTLY (logging simply never turns on), which is why it is stated in config
    rather than derived."""
    level = _resolve_test_log_level(cfg)
    prefix = resolve_project(cfg)
    log_var = (cfg.raw.get("test", {}).get("pytest", {}).get("log_level_var")
               or f"{prefix}_LOG_LEVEL")

    def _decorate(cmd: str) -> str:
        return f"{log_var}={level} {cmd} -s" if level else cmd

    override_cmd = os.environ.get("CBCI_TEST_COMMAND")
    override_args = os.environ.get("CBCI_TEST_ARGS") or ""

    if override_cmd:
        opts = override_args
        return [_decorate(f"{override_cmd} {opts}".strip())]

    pytest_cfg = pytest_config(cfg, stage)
    layout = pytest_layout(_stage_pytest(cfg, stage))
    if layout:
        print(f"[engine] test layout: {layout['name']} ({layout['when_exists']} present)", file=sys.stderr)
    api = resolve_test_api(cfg, stage)
    if api and not pytest_cfg.get(f"{api}_cmd"):
        print(f"ERROR: test api {api!r} has no test.pytest.{api}_cmd", file=sys.stderr)
        sys.exit(1)
    cmds: List[str] = []
    for api_name in ((api,) if api else TEST_APIS):
        cmd = pytest_cfg.get(f"{api_name}_cmd")
        if cmd:
            opts = pytest_cfg.get(f"{api_name}_opts", "")
            if override_args:
                opts = f"{opts} {override_args}"
            cmds.append(_decorate(f"{cmd} {opts}".strip()))
    return cmds


# ---------------------------------------------------------------------------
# CLI dispatch
# ---------------------------------------------------------------------------


def _emit(obj: Any) -> None:
    print(json.dumps(obj))


def _emit_pairs(pairs: Dict[str, str]) -> None:
    """Print KEY=VALUE pairs on one line for `export $(...)` consumption.

    Use only for space-free values.
    """
    print(" ".join(f"{k}={v}" for k, v in pairs.items()))


def _emit_lines(pairs: Dict[str, str]) -> None:
    """Print KEY=VALUE pairs one per line (values may contain spaces)."""
    for k, v in pairs.items():
        print(f"{k}={v}")


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="engine.py", description="Couchbase Python SDK CI core")
    parser.add_argument("--config", help="path to ci-config.yaml (default: alongside engine.py)")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("plan", help="emit the vendor-neutral build plan (JSON)")
    sub.add_parser("validate-config", help="load + merge + validate config, exit non-zero on error")
    sub.add_parser("project-env", help="emit CBCI_* project facts as KEY=VALUE pairs")
    sub.add_parser("validate-env", help="emit CBCI_VALIDATE_* facts for the validate stage")
    sub.add_parser("validate-smoke", help="emit the validate smoke script (stdlib-only Python)")
    sub.add_parser("publish-env", help="emit CBCI_PUBLISH_* facts for the publish stage")
    sub.add_parser("docs-env", help="emit CBCI_DOCS_GENERATOR (docgen|sphinx) for the docs stage")

    p_ca = sub.add_parser("ca-bundle-env", help="emit the CA bundle policy (CBCI_CA_*) as KEY=VALUE pairs")
    p_ca.add_argument("stage", choices=_CA_BUNDLE_STAGES, help="the stage consuming the policy")

    p_build_env = sub.add_parser("build-env", help="emit {PREFIX}_* build knobs as KEY=VALUE pairs")
    p_build_env.add_argument("stage", choices=("sdist", "wheel"), help="build stage")
    p_build_env.add_argument("--from-sdist", action="store_true",
                             help="the wheel builds from an sdist: use its CPM cache, don't re-bake")

    sub.add_parser("wheel-env", help="emit CIBW_* selector knobs (one KEY=VALUE per line)")

    p_setup = sub.add_parser("test-setup", help="generate the artifact-isolation test tree + config")
    p_setup.add_argument("output_path", help="directory to write the test tree into")

    p_cmds = sub.add_parser("test-cmds", help="emit pytest invocations (one per line)")
    p_cmds.add_argument("--stage", choices=("unit", "integration"), default=None,
                        help="test stage, selecting the matching test.pytest.<stage> overrides")

    p_sched = sub.add_parser("schedule",
                             help="emit the scheduled test API for a day and this checkout (JSON)")
    p_sched.add_argument("--date", type=datetime.date.fromisoformat, default=None,
                         help="YYYY-MM-DD (default: today, UTC)")

    p_ini = sub.add_parser("test-config-ini",
                           help="render tests/test_config.ini into an EXISTING directory")
    p_ini.add_argument("output_dir", help="directory to write test_config.ini into")

    args = parser.parse_args(argv)
    report_domains = GATE_REPORT_DOMAINS.get(args.cmd, ())
    if args.cmd == "ca-bundle-env" and args.stage == "sdist":
        report_domains = _SDIST_ONLY_GATES
    cfg = load_config(args.config, report_domains=report_domains)

    if args.cmd == "plan":
        _emit(build_plan(cfg))
    elif args.cmd == "validate-config":
        errors, warnings = validate_config(cfg)
        for w in warnings:
            print(f"WARNING: {w}", file=sys.stderr)
        if errors:
            for e in errors:
                print(f"ERROR: {e}", file=sys.stderr)
            return 1
        print(f"config OK: project={resolve_project(cfg)}")
    elif args.cmd == "project-env":
        _emit_pairs(project_env(cfg))
    elif args.cmd == "validate-env":
        _emit_pairs(validate_env(cfg))
    elif args.cmd == "validate-smoke":
        sys.stdout.write(VALIDATE_SMOKE)
    elif args.cmd == "publish-env":
        _emit_pairs(publish_env(cfg))
    elif args.cmd == "docs-env":
        try:
            _emit_pairs(docs_env(cfg))
        except ValueError as ex:
            print(f"ERROR: docs-env: {ex}", file=sys.stderr)
            return 1
    elif args.cmd == "build-env":
        enforce_gates(cfg, args.cmd)
        _emit_pairs(build_env(cfg, args.stage, from_sdist=args.from_sdist))
    elif args.cmd == "ca-bundle-env":
        _emit_pairs(ca_bundle_env(cfg, args.stage))
    elif args.cmd == "wheel-env":
        enforce_gates(cfg, args.cmd)
        _emit_lines(wheel_env(cfg))
    elif args.cmd == "test-setup":
        test_setup(cfg, args.output_path)
    elif args.cmd == "schedule":
        day = args.date or _utc_today()
        api = scheduled_api(cfg, day)
        allowed = auto_apis(cfg)
        _emit({"date": day.isoformat(), "weekday": _WEEKDAYS[day.weekday()],
               "api": api if api in allowed else allowed[0], "auto_apis": allowed})
    elif args.cmd == "test-cmds":
        for line in test_cmds(cfg, args.stage):
            print(line)
    elif args.cmd == "test-config-ini":
        # Re-render ONLY tests/test_config.ini, in place. `test-setup` cannot be reused for
        # this: it builds the whole tree into a temp sibling and renames it, whereas the
        # cluster endpoint (CBDC_CONNSTR) is not known until the cluster has been allocated,
        # which happens AFTER the tree was built, uploaded as an artifact, and downloaded
        # onto the test node.
        if not os.path.isdir(args.output_dir):
            print(f"ERROR: not a directory: {args.output_dir}", file=sys.stderr)
            return 1
        target = os.path.join(os.path.abspath(args.output_dir), "test_config.ini")
        with open(target, "w") as f:
            f.write(_build_test_config_ini(resolve_project(cfg), cfg))
        print(target)
    else:  # pragma: no cover - argparse enforces
        parser.error(f"unknown command: {args.cmd}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
