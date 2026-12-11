#!/usr/bin/env bash
#
# tasks.sh - POSIX (Linux/macOS) task executors for the Couchbase Python SDK.
#
# The vendor pipeline invokes:  ./tasks.sh <stage> [args...]
# Stages are the portable unit; orchestration/parallelism/archiving belong to the
# vendor. engine.py owns config -> plan; tasks.sh owns "do the work for one unit".

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
ENGINE="${SCRIPT_DIR}/engine.py"
PYTHON="${CBCI_PYTHON:-python3}"

# Project root = where the SDK checkout lives (consumer cwd by default).
PROJECT_ROOT="${CBCI_PROJECT_ROOT:-$(pwd -P)}"

log() { echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')] [tasks] $*"; }
die() { echo "[tasks] ERROR: $*" >&2; exit 1; }

# --- shared helpers ----------------------------------------------------------

# Make sure uv is callable when uv is the active toolchain.
#
# use_uv is a ci-config decision (per project), and a vendor pipeline only ever asks for a
# stage, so it has no way to know whether the node it picked needs uv. Provisioning it here
# keeps that knowledge in one place and covers every vendor, every container and every
# hosted runner at once. Pin with CBCI_UV_VERSION when a node needs a specific uv, the same
# way CBCI_PRE_COMMIT_VERSION pins pre-commit.
#
# No-op when use_uv is false (PYCBC) or uv is already on PATH (a provisioned agent).
ensure_uv() {
    [[ "${CBCI_USE_UV:-false}" == "true" ]] || return 0
    if command -v uv >/dev/null 2>&1; then
        return 0
    fi

    log "uv not on PATH; installing it"
    "${PYTHON}" -m pip install --upgrade --quiet "uv${CBCI_UV_VERSION:+==${CBCI_UV_VERSION}}" \
        || die "failed to install uv"

    # pip drops the console script in the interpreter's scripts dir, or under the user base
    # when the environment is externally managed. Neither is guaranteed to be on PATH, so
    # add both before deciding the install did not take.
    local d
    for d in "$("${PYTHON}" -c 'import sysconfig; print(sysconfig.get_path("scripts"))' 2>/dev/null || true)" \
             "$("${PYTHON}" -m site --user-base 2>/dev/null || true)/bin"; do
        if [[ -n "${d}" && -d "${d}" ]]; then
            PATH="${d}:${PATH}"
        fi
    done
    export PATH

    command -v uv >/dev/null 2>&1 || die "installed uv but it is not on PATH"
    log "using $(uv --version)"
}

# Resolve CBCI_* project facts from engine.py and export them into this shell:
#   CBCI_PROJECT_PREFIX, CBCI_VERSION_SCRIPT, CBCI_IS_PURE_PYTHON, CBCI_USE_UV
load_project_env() {
    local out
    out="$("${PYTHON}" "${ENGINE}" project-env)" || die "failed to resolve project env"
    # shellcheck disable=SC2086,SC2163  # intentional word-split of KEY=VALUE pairs
    export ${out}
    # Every stage funnels through here, and CBCI_USE_UV is only known once the export above
    # has run, which makes this the one place the check cannot be forgotten.
    ensure_uv
}

# Run python, routing through `uv run` when uv is the active toolchain.
run_python() {
    if [[ "${CBCI_USE_UV:-false}" == "true" ]]; then
        uv run python "$@"
    else
        "${PYTHON}" "$@"
    fi
}

# Tag the release version (if CBCI_VERSION is set) and stamp the client version.
# Requires load_project_env first, and PROJECT_ROOT as cwd (the version script reads
# git tags).
set_client_version() {
    [[ -n "${CBCI_VERSION_SCRIPT:-}" ]] || die "CBCI_VERSION_SCRIPT unset (call load_project_env)"
    [[ -f "${CBCI_VERSION_SCRIPT}" ]] || die "missing ${CBCI_VERSION_SCRIPT}; confirm checkout completed"

    local version="${CBCI_VERSION:-}"
    if [[ -n "${version}" ]]; then
        # Idempotent: sdist and wheel both call this in the same checkout, so the second
        # call finds the tag the first one made. A tag on a DIFFERENT commit is still fatal,
        # since stamping that version onto this commit would mislabel the artifacts.
        local tagged
        if tagged="$(git rev-parse -q --verify "refs/tags/${version}^{commit}")"; then
            [[ "${tagged}" == "$(git rev-parse HEAD)" ]] \
                || die "tag ${version} already exists on ${tagged}, not HEAD"
            log "client version tag ${version} already on HEAD"
        else
            log "tagging client version ${version}"
            git config user.name "Couchbase SDK Team"
            git config user.email "sdk_dev@couchbase.com"
            git tag -a "${version}" -m "Release of client version ${version}"
        fi
        git tag --sort=-version:refname | head -n 10
    fi

    if [[ "${CBCI_IS_PURE_PYTHON:-false}" == "true" ]]; then
        # pure-python (analytics) updates pyproject.toml via tomli/tomli-w.
        run_python "${CBCI_VERSION_SCRIPT}" --mode make --update-pyproject
    else
        run_python "${CBCI_VERSION_SCRIPT}" --mode make
    fi
}

# Optionally re-point the bundled C++ core (couchbase-cxx-client) at a PR/branch/sha/
# tag, or cherry-pick a commit, BEFORE the CPM cache is baked into the sdist. One typed
# env var so it maps to a SINGLE vendor input. The vendor decides WHEN to expose it (GHA
# only on manual dispatch, say); the core just acts when it is set:
#   CBCI_CXX_CHANGE=PR_<n>                            fetch + checkout a core PR
#                  =BR_<name> | SHA_<sha> | TAG_<t> | REF_<r>   fetch + checkout (one path:
#                                                    branch/tag/sha are all a committish)
#                  =CP_<sha>                          cherry-pick a commit ONTO the pinned ref
# Core dir defaults to deps/couchbase-cxx-client (override: CBCI_CXX_DIR).
# NOTE: assumes the build uses the LOCAL core checkout (the submodule). If PYCBC's CMake
# instead CPM-fetches the core by a pinned tag, this needs revisiting; verify against a
# real PYCBC build.
handle_cxx_change() {
    local change="${CBCI_CXX_CHANGE:-}"
    [[ -n "${change}" ]] || return 0

    local type="${change%%_*}" value="${change#*_}"
    [[ "${change}" == *_* && -n "${value}" ]] \
        || die "CBCI_CXX_CHANGE='${change}' must be <TYPE>_<value> (PR_/BR_/SHA_/TAG_/REF_/CP_)"

    local dir="${CBCI_CXX_DIR:-deps/couchbase-cxx-client}"
    if [[ ! -e "${dir}/.git" ]]; then
        log "cxx-change: initializing core submodule ${dir}"
        git submodule update --init --recursive "${dir}" \
            || die "cxx-change: cannot init core submodule at ${dir}"
    fi
    [[ -d "${dir}" ]] || die "cxx-change: core dir not found: ${dir}"

    log "cxx-change: ${type} -> ${value} (in ${dir})"
    (
        cd "${dir}"
        case "${type}" in
            PR)
                git fetch origin "pull/${value}/head:cbci_cxx_pr"
                git checkout cbci_cxx_pr ;;
            BR|SHA|TAG|REF)
                # branch/tag/sha are all a committish -> fetch the exact ref into
                # FETCH_HEAD and detach onto it (GitHub allows reachable-SHA fetch).
                git fetch origin "${value}"
                git checkout --detach FETCH_HEAD ;;
            CP)
                # cherry-pick a commit on TOP of the pinned ref (no checkout switch).
                git fetch origin "${value}" 2>/dev/null || git fetch origin
                git cherry-pick "${value}" ;;
            *)
                die "cxx-change: unknown type '${type}' (PR|BR|SHA|TAG|REF|CP)" ;;
        esac
        git --no-pager log --oneline -n 5
    ) || die "cxx-change: failed to apply ${change}"
}

# Install the base build toolchain (pip path) or sync the uv env.
install_build_toolchain() {
    if [[ "${CBCI_USE_UV:-false}" == "true" ]]; then
        uv sync --locked --no-group sphinx
    else
        "${PYTHON}" -m pip install --upgrade pip setuptools wheel
    fi
}

# --- stages ------------------------------------------------------------------

task_display_info() {
    log "project=${CBCI_PROJECT_TYPE:-} sha=${CBCI_SHA:-} version=${CBCI_VERSION:-}"
    log "use_uv=${CBCI_USE_UV:-} config_override=${CBCI_CONFIG_OVERRIDE:-}"
    "${PYTHON}" "${ENGINE}" validate-config
}

task_lint() {
    load_project_env
    cd "${PROJECT_ROOT}"

    if [[ "${CBCI_USE_UV}" == "true" ]]; then
        uv sync --locked --no-group sphinx
    else
        "${PYTHON}" -m pip install --upgrade pip setuptools wheel
        # analytics (pure-python) carries its dev deps separately.
        if [[ "${CBCI_IS_PURE_PYTHON}" == "true" && -f requirements-dev.txt ]]; then
            "${PYTHON}" -m pip install -r requirements-dev.txt
        fi
        [[ -f requirements.txt ]] && "${PYTHON}" -m pip install -r requirements.txt
        # Unpinned by default: latest is right wherever the toolchain is current. A vendor
        # whose agents lag (pre-commit's git floor moves) sets CBCI_PRE_COMMIT_VERSION.
        "${PYTHON}" -m pip install "pre-commit${CBCI_PRE_COMMIT_VERSION:+==${CBCI_PRE_COMMIT_VERSION}}"
    fi

    # Install deps first, THEN stamp the version: the EA/analytics client mutates
    # pyproject.toml during versioning, so the toolchain must already be present.
    set_client_version

    log "running pre-commit"
    if [[ "${CBCI_USE_UV}" == "true" ]]; then
        uv run pre-commit run --all-files
    else
        pre-commit run --all-files
    fi
}

# --- CA bundle -----------------------------------------------------------------
#
# The C++ core embeds the Mozilla CA bundle the sdist bakes, so what a release trusts is
# whatever curl.se served the day the sdist was built. ca_bundle_check.py holds the logic;
# these wrappers decide where it runs. Every check is fatal: a failure stops the unit before
# anything is stashed or archived, which keeps a bad bundle out of the release pipeline.

# Where the sdist bake leaves the bundle (the SDK points the core's
# COUCHBASE_CXX_CLIENT_EMBED_MOZILLA_CA_BUNDLE_ROOT here).
_ca_bundle_file() { echo "${PROJECT_ROOT}/deps/couchbase-cxx-cache/mozilla-ca-bundle.crt"; }

# Export the CA bundle policy (CBCI_CA_*) for stage $1.
_ca_bundle_env() {
    local ca_env
    ca_env="$("${PYTHON}" "${ENGINE}" ca-bundle-env "$1")" || die "failed to resolve ca-bundle-env $1"
    # shellcheck disable=SC2086,SC2163  # intentional word-split of KEY=VALUE pairs
    export ${ca_env}
}

# sdist: apply the interim CMake fix (non-release only), strip what the old core parser
# rejects (when the gate says so), then check the bundle that is about to be packed.
_ca_bundle_sdist() {
    _ca_bundle_env sdist
    if [[ "${CBCI_CA_INTERIM_PATCH:-OFF}" == "ON" ]]; then
        "${PYTHON}" "${SCRIPT_DIR}/ca_bundle_check.py" interim-patch "${PROJECT_ROOT}" >/dev/null \
            || die "ca-bundle: the interim patch failed"
    fi
    local bundle; bundle="$(_ca_bundle_file)"
    if [[ ! -f "${bundle}" ]]; then
        # Without the CPM cache the core downloads its own bundle at wheel build time, so
        # only the wheel check can see it.
        local cpm_var="${CBCI_PROJECT_PREFIX}_SET_CPM_CACHE"
        if [[ "${!cpm_var:-ON}" == "OFF" ]]; then
            log "ca-bundle: no baked bundle (CPM cache off), the wheel check covers it"
            return 0
        fi
        die "ca-bundle: the CPM cache bake left no bundle at ${bundle}"
    fi
    if [[ "${CBCI_CA_BUNDLE_NORMALIZE:-OFF}" == "ON" ]]; then
        "${PYTHON}" "${SCRIPT_DIR}/ca_bundle_check.py" normalize "${bundle}" >/dev/null \
            || die "ca-bundle: normalize failed"
    else
        log "ca-bundle: normalize off (build.ca_bundle_normalize is gated off for this checkout)"
    fi
    "${PYTHON}" "${SCRIPT_DIR}/ca_bundle_check.py" bundle "${bundle}" >/dev/null \
        || die "ca-bundle: the sdist's bundle failed the policy"
}

# Check every wheel in $1 against the sdist in dist/, when there is one, under stage $3's
# policy. $2, when given, receives the facts for build-info. It holds the last wheel's,
# which in CI is THE wheel (one per unit).
_ca_bundle_check_wheels() {
    local dir="$1" facts_out="${2:-}" stage="${3:-wheel}"
    _ca_bundle_env "${stage}"
    local sdist; sdist="$(ls "${PROJECT_ROOT}"/dist/*.tar.gz 2>/dev/null | head -1 || true)"
    # Only the sdist shows whether the wheels came from CI-patched source.
    if [[ -z "${sdist}" && "${stage}" == "publish" ]]; then
        die "ca-bundle: publish needs the sdist in dist/ to check the wheels' source"
    fi
    [[ -z "${sdist}" ]] && log "ca-bundle: no sdist in dist/, wheels are checked without it"
    if [[ -n "${facts_out}" ]]; then rm -f "${facts_out}"; fi
    local whl facts found=0
    for whl in "${dir}"/*.whl; do
        [[ -e "${whl}" ]] || continue
        found=1
        facts="$("${PYTHON}" "${SCRIPT_DIR}/ca_bundle_check.py" wheel "${whl}" ${sdist:+--sdist "${sdist}"})" \
            || die "ca-bundle: $(basename "${whl}") failed the policy"
        if [[ -n "${facts_out}" ]]; then printf '%s\n' "${facts}" > "${facts_out}"; fi
    done
    (( found )) || die "ca-bundle: no wheels to check in ${dir}"
}

task_sdist() {
    load_project_env
    cd "${PROJECT_ROOT}"

    log "installing build toolchain"
    install_build_toolchain

    # Export {PREFIX}_* build knobs that setup.py reads (e.g. PYCBC_SET_CPM_CACHE).
    local build_env
    build_env="$("${PYTHON}" "${ENGINE}" build-env sdist)" || die "failed to resolve sdist build-env"
    log "sdist build-env: ${build_env}"
    # shellcheck disable=SC2086,SC2163  # intentional word-split of KEY=VALUE pairs
    export ${build_env}

    if [[ "${CBCI_IS_PURE_PYTHON}" != "true" ]]; then
        # Re-point the C++ core (PR/branch/sha/cherry-pick) BEFORE baking the CPM cache.
        handle_cxx_change
        log "configuring C++ core CPM cache (baked into the sdist)"
        run_python setup.py configure_ext
        rm -rf ./build
        # After the bake, before the pack: the sdist ships the bundle as it is left here.
        _ca_bundle_sdist
    fi

    set_client_version

    log "building source distribution"
    if [[ "${CBCI_USE_UV:-false}" == "true" ]]; then
        # The uv project env carries the project's dependencies, not its build backend, so
        # `setup.py sdist` inside it dies on `import setuptools`. uv build runs the backend
        # pyproject.toml declares, in its own isolated env, which is how the pure-python
        # wheel is already built.
        uv build --sdist --out-dir dist || die "sdist: uv build failed"
    else
        run_python setup.py sdist
    fi
    log "dist contents:"
    ls -alh dist
}

# --- image: build the thin manylinux/musllinux image on demand ----------------
#
# The thin image is built per-run rather than hosted in a registry. Its DEFINITION lives
# HERE, in the emit_dockerfile heredocs rather than a fetched file, so the bootstrap
# manifest stays fixed: growth lives inside existing manifest files, not new ones. Per
# CONVENTIONS.md, the vendor ADAPTER owns WHICH image/tag (CBCI_IMAGE) and the core owns
# HOW to build it.

# Emit the Dockerfile for a libc family on stdout. Arch is parameterized via
# `ARG BASE_IMAGE` (Docker allows ARG before FROM) so one template serves both x86_64 and
# aarch64. The heredocs are quoted so the body stays literal: the Dockerfile-level
# `${PATH}` reference must reach Docker verbatim, NOT be expanded by this shell.
emit_dockerfile() {
    local family="$1"
    case "${family}" in
        manylinux2014)
            cat <<'DOCKERFILE'
# Thin manylinux2014 image: stock pypa base + Couchbase toolchain layer.
# Generated by `tasks.sh image` (single source of truth).
# manylinux2014 == glibc 2.17 (CentOS 7 base), so the wheel stays installable on
# CentOS 7 / Amazon Linux 2, which manylinux_2_28 (glibc 2.28) drops.
# BASE_IMAGE is always supplied via --build-arg (arch-specific); the default just
# documents the shape and silences BuildKit's empty-FROM lint.
ARG BASE_IMAGE=quay.io/pypa/manylinux2014_x86_64:latest
FROM ${BASE_IMAGE}

# Toolchain layer. The CentOS 7 base (manylinux2014) uses yum + SCL devtoolset. The
# stock manylinux2014 image already ships devtoolset-10 (GCC 10) as the default
# compiler on PATH, so no gcc-toolset downgrade is needed here: the GCC-12/13
# -Werror=stringop-overflow BoringSSL issue that forced gcc-toolset-10 on the
# manylinux_2_28 (AlmaLinux 8) image does not arise on GCC 10.
#   * perl-IPC-Cmd: OpenSSL's Configure dep (CIBW_BEFORE_ALL builds OpenSSL from
#     source), installed via yum for the openssl-backend path.
RUN yum install -y perl-IPC-Cmd \
    && yum clean all

# Pin CMake < 4.0 (same rationale as before): 4.0 dropped cmake_minimum_required
# (<3.5) compat that the C++ core's CPM deps still need. setup.py only pip-installs
# cmake<4 when NONE is on PATH, so re-pin the pipx cmake.
#
# pipx's own venv dir is REMOVED first, not overwritten. The pypa images hardlink-dedupe
# identical files, so the cmake venv's bin/Activate.ps1 is the same inode as the template
# under the interpreter pipx runs on. Recreating the venv in place then makes venv's
# shutil.copyfile see src and dst as one file and raise SameFileError ("... are the same
# file"), which --force cannot get past: pipx declines to remove a venv "not created in
# this session". It only started biting when the base image moved pipx from CPython 3.12
# to 3.14 and the 3.14 template became byte-identical to the copy already in the venv.
ARG CMAKE_VERSION=3.31.*
RUN pipx uninstall cmake || true \
    && pipx install --force "cmake==${CMAKE_VERSION}" \
    && cmake --version
DOCKERFILE
            ;;
        musllinux_1_2)
            cat <<'DOCKERFILE'
# Thin musllinux_1_2 image: stock pypa Alpine base + Couchbase toolchain layer.
# Generated by `tasks.sh image` (single source of truth).
# BASE_IMAGE is always supplied via --build-arg; the default documents the shape
# (musllinux is x86_64-only today) and silences BuildKit's empty-FROM lint.
ARG BASE_IMAGE=quay.io/pypa/musllinux_1_2_x86_64:latest
FROM ${BASE_IMAGE}

# build-base = gcc, g++, make, musl-dev, binutils (the Alpine base lacks g++). No
# gcc-toolset dance (no -Werror=stringop-overflow toolset needed); Alpine's perl
# already ships IPC::Cmd, so no perl fix is required.
RUN apk add --no-cache build-base

# Pin CMake < 4.0 (same rationale as manylinux), and remove pipx's existing cmake venv
# first for the same hardlink/SameFileError reason spelled out there.
ARG CMAKE_VERSION=3.31.*
RUN pipx uninstall cmake || true \
    && pipx install --force "cmake==${CMAKE_VERSION}" \
    && cmake --version
DOCKERFILE
            ;;
        *) die "emit_dockerfile: unsupported family: ${family}" ;;
    esac
}

# --- build-info ---------------------------------------------------------------
#
# The permanent record of what compiled a release. Every wheel unit writes ONE file, and
# the release adapter packs the set into a single object that outlives the build archive.
#
# It cannot be derived from the SDK sha, which is the whole reason it exists: the container
# base image moves whenever pypa publishes `latest`, musllinux's compiler resolves live
# against Alpine's repos (`apk add build-base`), and on the host platforms the AGENT
# supplies the toolchain: two agents behind one label have already been observed carrying
# different macOS SDKs, worth 172 KB of wheel between two builds of the same sha. So these
# files do not make a build reproducible; they make it IDENTIFIABLE, which is what an
# investigation needs before it can decide whether reproducing an old release is plausible
# at all.
#
# Two write points, because the two halves are known in different places:
#   * `image` knows the container facts and leaves a side-car. It is a DOTFILE, so it stays
#     out of the archived `build-info/*` glob and never reaches the published record.
#   * the wheel step knows the unit's identity (python, abi3, the wheel produced) and
#     merges the side-car in.
# macOS/Windows never run `image`, so there is no side-car and the host toolchain is probed
# directly. Recording is diagnostics: every call site consumes failure with `||`.

_build_info_dir() { echo "${PROJECT_ROOT}/wheelhouse/build-info"; }

# Fixed name, not keyed on family/arch: the wheel step would have to re-derive the libc ->
# family mapping to name the file, and it cannot go stale because every build unit opens
# with a workspace wipe and builds exactly one image.
_build_info_sidecar() { echo "$(_build_info_dir)/.image.env"; }

# The CA bundle facts the wheel check leaves for the record. A dotfile for the same reason.
_build_info_ca_sidecar() { echo "$(_build_info_dir)/.ca-bundle.env"; }

# Mirrors bootstrap.sh's get_sha256 tool order (sha256sum / shasum / openssl), and yields
# "unknown" instead of failing: a missing hash must not fail a green build.
_sha256_of() {
    local out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out="$(sha256sum "$1" 2>/dev/null | awk '{print $1}')" || out=""
    elif command -v shasum >/dev/null 2>&1; then
        out="$(shasum -a 256 "$1" 2>/dev/null | awk '{print $1}')" || out=""
    elif command -v openssl >/dev/null 2>&1; then
        out="$(openssl dgst -sha256 "$1" 2>/dev/null | awk '{print $NF}')" || out=""
    fi
    echo "${out:-unknown}"
}

# "cmake version 3.31.6" -> "3.31.6"
_cmake_version_of() {
    local v=""
    v="$(cmake --version 2>/dev/null | head -1)" || v=""
    v="${v##* }"
    echo "${v:-unknown}"
}

# Rejects anything that is not a real content digest, so a docker CLI whose output shape we
# did not anticipate records "unknown" rather than a plausible-looking wrong value. Not
# paranoia: on the CI agents `imagetools inspect --format` was accepted and then IGNORED, and
# `head -1` captured the human-readable "Name: <repo>" line as if it were the digest.
_is_sha256_digest() {
    [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]
}

# The build unit this invocation is building: <platform>_<arch>_<cpXY|abi3>.
#
# The suffix is not decoration. Under the non-abi3 matrix one platform/arch builds five
# pythons as five separate units, so a name without it is written five times and only the
# last survives. It also has to survive REASSEMBLY: the adapters union these files from
# every unit into one directory (Jenkins copies each unstashed cell's, GHA's
# download-artifact does it with merge-multiple), and a collision there overwrites silently
# rather than reporting anything.
_build_info_unit() {
    local abi3="$1"
    local platform="${CBCI_BUILD_PLATFORM:-linux}"
    # The arch spelling is the ADAPTER's (aarch64 on linux, arm64 on macOS) so the name
    # matches the unit vocabulary the pipelines and stash names already use. Do not
    # normalize it here.
    local arch="${CBCI_BUILD_ARCH:-}"
    [[ -n "${arch}" ]] || arch="$(uname -m)"
    local suffix
    if [[ "${abi3}" == "true" ]]; then
        suffix="abi3"
    elif [[ -n "${CBCI_PYTHON_VERSION:-}" ]]; then
        suffix="cp${CBCI_PYTHON_VERSION//./}"
    else
        # No per-unit python and not abi3 means one invocation is building every supported
        # version (local dev; the CI adapters always fan out one python per unit).
        suffix="all"
    fi
    echo "${platform}_${arch}_${suffix}"
}

# Container facts for the image just built, as the side-car the wheel step merges in.
# base_digest is the actionable line: it is recorded in the exact form CBCI_BASE_IMAGE_TAG
# accepts, so it is paste-able into a reproduction attempt.
_record_image_info() {
    local libc="$1" family="$2" arch="$3" docker_platform="$4" base_image="$5" image="$6"
    local sidecar; sidecar="$(_build_info_sidecar)"
    mkdir -p "$(_build_info_dir)"

    # Every capture is `|| var=""`-guarded because of `set -o pipefail` at the top of this
    # file: an assignment from a pipeline takes the FIRST failing command's status, so an
    # unguarded `v="$(docker ... | head -1)"` ABORTS THE BUILD instead of yielding "".
    # `head -1` is still needed on top of the guard: docker writes an empty line to stdout
    # AND exits non-zero for a missing image, so a raw capture can be multi-line.
    local base_digest="" image_layers="" probe="" compiler="" container_cmake=""

    # `{{if .RepoDigests}}` rather than a bare `{{index .RepoDigests 0}}`, which is a
    # template ERROR (not an empty string) on an image carrying no digest.
    base_digest="$(docker image inspect \
        --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}' \
        "${base_image}" 2>/dev/null | head -1)" || base_digest=""
    # RepoDigests entries are `repo@sha256:...`; keep only the digest, so the recorded value
    # is paste-able into CBCI_BASE_IMAGE_TAG as-is. The repo is on the base_image line.
    base_digest="${base_digest##*@}"
    if ! _is_sha256_digest "${base_digest}"; then
        # buildkit resolves the base inside ITS OWN cache, so after a fully cached build the
        # base is usually absent from the image store `docker image inspect` reads. Ask the
        # registry, which also covers a base that was never pulled locally at all.
        #
        # The `Digest:` line of the DEFAULT output is parsed instead of passing --format,
        # because older buildx accepts --format and ignores it. Both shapes carry this line.
        base_digest="$(docker buildx imagetools inspect "${base_image}" 2>/dev/null \
            | awk '/^Digest:/ { print $2; exit }')" || base_digest=""
        base_digest="${base_digest##*@}"
    fi
    _is_sha256_digest "${base_digest}" || base_digest=""

    # RootFS.Layers, NOT .Id. An image ID digests the image CONFIG, which docker regenerates
    # on every build, so two fully cached builds of one Dockerfile get different IDs while
    # their layers are byte-identical. Layers are content-addressed, so this is the field
    # that can actually answer "did these two builds compile in the same image?".
    image_layers="$(docker image inspect \
        --format '{{join .RootFS.Layers ","}}' "${image}" 2>/dev/null | head -1)" \
        || image_layers=""

    # ONE container spin-up for both tools, with each answer KEYED on the way out: taking
    # line 1 and line 2 positionally would silently attribute cmake's banner to the compiler
    # on an image where gcc is missing.
    probe="$(docker run --rm --platform "${docker_platform}" "${image}" sh -c \
        'echo "gcc=$(gcc --version 2>/dev/null | head -1)"; echo "cmake=$(cmake --version 2>/dev/null | head -1)"' \
        2>/dev/null)" || probe=""
    compiler="$(printf '%s\n' "${probe}" | sed -n 's/^gcc=//p' | head -1)" || compiler=""
    container_cmake="$(printf '%s\n' "${probe}" | sed -n 's/^cmake=//p' | head -1)" \
        || container_cmake=""
    container_cmake="${container_cmake##* }"

    {
        echo "libc=${libc}"
        echo "family=${family}"
        echo "docker_platform=${docker_platform}"
        echo "base_image=${base_image}"
        echo "base_digest=${base_digest:-unknown}"
        echo "image=${image}"
        echo "image_layers=${image_layers:-unknown}"
        echo "cmake_version_arg=${CBCI_CMAKE_VERSION:-3.31.*}"
        echo "cmake=${container_cmake:-unknown}"
        echo "compiler=${compiler:-unknown}"
    } > "${sidecar}"
    while IFS= read -r info_line; do log "  image-info: ${info_line}"; done < "${sidecar}"
}

# Replays the side-car `image` left in this workspace. Absent when the wheel step runs with
# no preceding `image` (a wheel-only rerun against an already-built image), so the record
# degrades to its identity half and says so rather than failing.
_emit_image_info() {
    local sidecar; sidecar="$(_build_info_sidecar)"
    if [[ -r "${sidecar}" ]]; then
        cat "${sidecar}"
    else
        echo "image_info=unavailable"
    fi
}

# Xcode version WITHOUT `xcodebuild -version`, which is the obvious probe and the wrong one:
# it fails outright when the active developer dir is a CommandLineTools instance, and two units
# sharing a mac agent race it, which showed up as `xcode=unknown` on a shifting half of the
# fleet's units while their siblings on the same agent reported a version. Reading the
# developer dir's own version.plist is a file read: no daemon, no lock, no shared prefs, and
# nothing to lose a race to.
_macos_xcode_version() {
    local dev bundle ver
    dev="$(xcode-select -p 2>/dev/null | head -1)" || dev=""
    [[ -n "${dev}" ]] || { echo "unknown"; return; }
    # /Applications/Xcode.app/Contents/Developer -> /Applications/Xcode.app/Contents/version.plist.
    bundle="${dev%/Developer}"
    if [[ -r "${bundle}/version.plist" ]]; then
        ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
            "${bundle}/version.plist" 2>/dev/null)" || ver=""
        [[ -z "${ver}" ]] || { echo "Xcode ${ver}"; return; }
    fi
    # A CommandLineTools dir has no such plist and is not an Xcode at all. Report the dir
    # rather than "unknown": which toolchain is active is the thing worth knowing, and a
    # CLT-only agent building release wheels is itself the finding.
    echo "${dev}"
}

# Host toolchain on macOS, none of which the SDK sha pins. This is the field set that would
# have caught the mismatched agent SDKs at build time instead of by wheel-size archaeology.
_emit_macos_toolchain() {
    local sdk="" sdk_path="" clang="" xcode="" os=""
    sdk="$(xcrun --show-sdk-version 2>/dev/null | head -1)" || sdk=""
    sdk_path="$(xcrun --show-sdk-path 2>/dev/null | head -1)" || sdk_path=""
    clang="$(cc --version 2>/dev/null | head -1)" || clang=""
    xcode="$(_macos_xcode_version)"
    os="$(sw_vers -productVersion 2>/dev/null | head -1)" || os=""
    echo "macos_sdk=${sdk:-unknown}"
    echo "macos_sdk_path=${sdk_path:-unknown}"
    echo "macos_deployment_target=${MACOSX_DEPLOYMENT_TARGET:-unset}"
    echo "clang=${clang:-unknown}"
    echo "xcode=${xcode:-unknown}"
    echo "runner_os=${os:-unknown}"
    # The MACHINE's arch, not the unit's: an x86_64 unit on an arm64 host is a Rosetta
    # build, a different compiler invocation from the same unit on Intel hardware.
    echo "host_arch=$(uname -m)"
    echo "cmake=$(_cmake_version_of)"
}

# The wheels this unit produced, with hashes, so a wheel someone downloaded from PyPI can be
# matched back to the record of what built it. Indexed rather than repeated keys: normally
# there is exactly one (the adapters fan out one python per unit), but a local non-abi3 run
# builds every version in a single invocation.
_emit_wheel_identity() {
    local -a wheels=()
    while IFS= read -r -d '' f; do wheels+=("${f}"); done \
        < <(find "${PROJECT_ROOT}/wheelhouse/dist" -maxdepth 1 -name '*.whl' -print0 \
            2>/dev/null | sort -z)
    echo "wheel_count=${#wheels[@]}"
    local i=0 w
    for w in "${wheels[@]}"; do
        i=$((i + 1))
        echo "wheel_${i}=$(basename "${w}")"
        echo "wheel_${i}_sha256=$(_sha256_of "${w}")"
    done
}

# Records ONE wheel unit, as wheelhouse/build-info/<unit>.txt.
#
# $1 is the build-env string the wheel step is about to hand the build, so abi3 is read from
# the value the BUILD CONSUMES rather than re-derived here. That matters: the Jenkins ABI3
# parameter is three-way (auto|true|false) resolved by a commit gate, so without this
# nothing records which way `auto` fell.
_record_build_info() {
    local build_env="${1:-}"
    local pfx="${CBCI_PROJECT_PREFIX}"
    local abi3="false" abi3_floor=""
    if [[ " ${build_env} " == *" ${pfx}_PY_LIMITED_API=ON "* ]]; then
        abi3="true"
        abi3_floor="$(printf '%s\n' "${build_env}" | tr ' ' '\n' \
            | sed -n "s/^${pfx}_PY_LIMITED_API_VERSION=//p" | head -1)" || abi3_floor=""
    fi

    local unit; unit="$(_build_info_unit "${abi3}")"
    local info_dir; info_dir="$(_build_info_dir)"
    local info="${info_dir}/${unit}.txt"
    mkdir -p "${info_dir}"

    local platform="${CBCI_BUILD_PLATFORM:-linux}"
    local arch="${CBCI_BUILD_ARCH:-}"
    [[ -n "${arch}" ]] || arch="$(uname -m)"

    # CI identity arrives through NEUTRAL vars the adapter sets (Jenkins NODE_NAME and
    # JOB_NAME #BUILD_NUMBER; GHA runner.name, workflow #run_number, ImageVersion), so this
    # file speaks no CI's vocabulary. The agent falls back to the hostname, which keeps the
    # single most investigation-critical field correct even from a bare local run.
    local agent="${CBCI_BUILD_AGENT:-}"
    [[ -n "${agent}" ]] || agent="$(uname -n 2>/dev/null || true)"

    # Both shas, because a release is the product of two repos and the release version names
    # only one of them. The adapter's value wins: under CI the wheel is built from an
    # extracted sdist, which ships the C++ core's SOURCE but no `.git` at all, so the git
    # probes below find nothing and every record reads "unknown". The CI that checked the
    # source out is the one place that knows, so it passes them on the same neutral channel as
    # the rest of the identity. The git fallback still covers a local run, where PROJECT_ROOT
    # IS a real repo.
    # `submodule status --recursive` + a name match rather than a hardcoded deps/ path, so
    # moving the submodule does not silently record "unknown".
    local sdk_sha="${CBCI_BUILD_SDK_SHA:-}" cxx_sha="${CBCI_BUILD_CXX_SHA:-}"
    if [[ -z "${sdk_sha}" ]]; then
        sdk_sha="$(git -C "${PROJECT_ROOT}" rev-parse HEAD 2>/dev/null | head -1)" || sdk_sha=""
    fi
    if [[ -z "${cxx_sha}" ]]; then
        cxx_sha="$(git -C "${PROJECT_ROOT}" submodule status --recursive 2>/dev/null \
            | awk '$2 ~ /cxx-client/ { gsub(/^[-+U]/, "", $1); print $1; exit }')" || cxx_sha=""
    fi

    {
        echo "unit=${unit}"
        echo "platform=${platform}"
        echo "arch=${arch}"
        echo "python=${CBCI_PYTHON_VERSION:-${abi3_floor:-all}}"
        echo "abi3=${abi3}"
        if [[ "${abi3}" == "true" ]]; then echo "abi3_floor=${abi3_floor:-unknown}"; fi
        echo "agent=${agent:-unknown}"
        echo "build=${CBCI_BUILD_REF:-unknown}"
        echo "runner_image=${CBCI_BUILD_IMAGE:-unknown}"
        echo "sdk_sha=${sdk_sha:-unknown}"
        echo "cxx_client_sha=${cxx_sha:-unknown}"
    } > "${info}"

    # Toolchain. Mutually exclusive by construction: only linux/alpine run `image`, and only
    # macOS has a host toolchain worth probing (Windows records its own in tasks.ps1).
    case "${platform}" in
        linux|alpine) _emit_image_info >> "${info}" ;;
        macos)        _emit_macos_toolchain >> "${info}" ;;
    esac
    _emit_wheel_identity >> "${info}"
    local ca_facts; ca_facts="$(_build_info_ca_sidecar)"
    if [[ -f "${ca_facts}" ]]; then cat "${ca_facts}" >> "${info}"; fi

    while IFS= read -r info_line; do log "  build-info: ${info_line}"; done < "${info}"
}

# First value for a key in a unit record. `head -1` so a duplicated key cannot yield a
# two-line field that shifts every column after it in the summary table.
_bi_kv() {
    local v; v="$(sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1)" || v=""
    echo "${v:-unknown}"
}

# Keeps a summary row on ONE line. The untruncated value is always in the unit's own file,
# so the summary can afford to be lossy and the table cannot afford to wrap.
_bi_clip() {
    local v="$1" n="$2"
    if (( ${#v} > n )); then echo "${v:0:n-3}..."; else echo "${v}"; fi
}

# The one string that identifies the compiler, whichever platform wrote the record.
_bi_toolchain() {
    local platform v; platform="$(_bi_kv "$1" platform)"
    case "${platform}" in
        macos)   v="$(_bi_kv "$1" clang)" ;;
        windows) v="MSVC $(_bi_kv "$1" msvc_toolset)" ;;
        *)       v="$(_bi_kv "$1" compiler)" ;;
    esac
    _bi_clip "${v}" 40
}

# The identifying INPUT: the base image for a container build, the platform SDK for a host
# build. This is the column that moves when one agent behind a shared label drifts.
_bi_base() {
    local platform dg; platform="$(_bi_kv "$1" platform)"
    case "${platform}" in
        macos)   echo "macOS SDK $(_bi_kv "$1" macos_sdk)" ;;
        windows) echo "Windows SDK $(_bi_kv "$1" windows_sdk)" ;;
        *)
            dg="$(_bi_kv "$1" base_digest)"
            # Short digest: enough to compare two releases at a glance, and the full value
            # is one grep away in the unit file.
            [[ "${dg}" == "unknown" ]] || dg="${dg:0:19}..."
            echo "$(_bi_kv "$1" base_image) ${dg}" ;;
    esac
}

# One line for the CA bundle every unit embedded. Like abi3, never assumed uniform: units
# that disagree are what a rebuilt cell from another day looks like, so they read "mixed".
_bi_ca_summary() {
    local u d c k date="" certs="" check="pass"
    for u in "$@"; do
        d="$(_bi_kv "${u}" ca_bundle_date)"
        c="$(_bi_kv "${u}" ca_certs_embedded)"
        k="$(_bi_kv "${u}" ca_check)"
        if [[ -z "${date}" ]]; then date="${d}"; elif [[ "${date}" != "${d}" ]]; then date="mixed"; fi
        if [[ -z "${certs}" ]]; then certs="${c}"; elif [[ "${certs}" != "${c}" ]]; then certs="mixed"; fi
        [[ "${k}" == "pass" ]] || check="${k}"
    done
    echo "ca_bundle=${date} certs=${certs} check=${check}"
}

# Header facts plus one aligned row per unit. The columns are chosen so that drift is
# visible by scanning: two agents building one release with different SDKs differ in the
# last column and nowhere else.
_build_info_summary() {
    local version="$1"; shift
    local -a units=("$@")
    local first="${units[0]}"

    # Header facts are per-unit but identical across units, so read them off the first file.
    echo "release=${version}"
    echo "build=$(_bi_kv "${first}" build)"
    echo "sdk_sha=$(_bi_kv "${first}" sdk_sha)"
    echo "cxx_client_sha=$(_bi_kv "${first}" cxx_client_sha)"

    # abi3 is NOT assumed uniform. A partially rerun matrix can mix, and reporting the first
    # unit's value would hide exactly that.
    local u a floor="" abi3_seen=""
    for u in "${units[@]}"; do
        a="$(_bi_kv "${u}" abi3)"
        if [[ -z "${abi3_seen}" ]]; then
            abi3_seen="${a}"
        elif [[ "${abi3_seen}" != "${a}" ]]; then
            abi3_seen="mixed"
        fi
        if [[ -z "${floor}" && "${a}" == "true" ]]; then floor="$(_bi_kv "${u}" abi3_floor)"; fi
    done
    if [[ "${abi3_seen}" == "true" && -n "${floor}" ]]; then
        echo "abi3=true (floor ${floor})"
    else
        echo "abi3=${abi3_seen}"
    fi
    echo "units=${#units[@]}"
    _bi_ca_summary "${units[@]}"
    echo ""

    printf '%-24s %-7s %-40s %s\n' 'unit' 'python' 'toolchain' 'base/sdk'
    for u in "${units[@]}"; do
        printf '%-24s %-7s %-40s %s\n' \
            "$(_bi_kv "${u}" unit)" "$(_bi_kv "${u}" python)" \
            "$(_bi_toolchain "${u}")" "$(_bi_base "${u}")"
    done
}

# Packs the per-unit records the build archived into ONE object for permanent storage:
# SUMMARY.txt (the whole release on one screen) plus the unit files themselves.
#
# Neutral on purpose. The zip and its summary are what is worth keeping identical across CI
# vendors and worth testing on a laptop; only PUTTING the object is adapter work (Jenkins
# s3Upload through the plugin, GHA aws-cli under an OIDC role), because credential
# acquisition and the available tooling differ.
#
#   tasks.sh build-info-pack [dir] [out.zip]
#
# dir defaults to ./build-info, where both adapters' artifact download lands it, and out.zip
# to ./build-info-${CBCI_VERSION}.zip. Deliberately does NOT call load_project_env: this
# operates on text files alone, so it must not need engine.py, PyYAML or an SDK checkout on
# a release agent that has none of them.
task_build_info_pack() {
    local dir="${1:-build-info}"
    local version="${CBCI_VERSION:-unknown}"
    local out="${2:-build-info-${version}.zip}"

    [[ -d "${dir}" ]] || die "build-info-pack: no such directory: ${dir}"
    local -a units=()
    while IFS= read -r -d '' f; do units+=("${f}"); done \
        < <(find "${dir}" -maxdepth 1 -name '*.txt' ! -name 'SUMMARY.txt' -print0 \
            2>/dev/null | sort -z)
    # Refuse to pack an empty record rather than publishing a zip that LOOKS like the
    # release was documented. What an absent record means is the caller's call.
    [[ ${#units[@]} -gt 0 ]] || die "build-info-pack: no unit records in ${dir}"

    _build_info_summary "${version}" "${units[@]}" > "${dir}/SUMMARY.txt"
    while IFS= read -r line; do log "  ${line}"; done < "${dir}/SUMMARY.txt"

    # Absolute, because the zip is written from INSIDE dir so its members are bare
    # filenames rather than build-info/<name>: one less directory for a reader to descend,
    # and it keeps every member name equal to its unit name.
    local abs_out
    case "${out}" in /*) abs_out="${out}" ;; *) abs_out="${PWD}/${out}" ;; esac
    rm -f "${abs_out}"

    local -a members=(SUMMARY.txt)
    local u
    for u in "${units[@]}"; do members+=("$(basename "${u}")"); done

    # zip(1) is not guaranteed on a release agent; python is, because tasks.sh already needs
    # it. -X drops the uid/gid/extra-attribute fields, which nothing here reads.
    if command -v zip >/dev/null 2>&1; then
        ( cd "${dir}" && zip -q -X "${abs_out}" "${members[@]}" )
    else
        log "build-info-pack: no zip(1) on PATH, using python zipfile"
        ( cd "${dir}" && "${PYTHON}" -m zipfile -c "${abs_out}" "${members[@]}" )
    fi

    log "build-info-pack: ${#members[@]} member(s) -> ${abs_out}"
    log "build-info-pack: sha256=$(_sha256_of "${abs_out}")"
}

task_image() {
    # Build-unit dimensions come from the env the adapter sets per unit (the same
    # CBCI_BUILD_* vars task_wheel reads). macOS/Windows build on the host, so no image.
    local platform="${CBCI_BUILD_PLATFORM:-linux}"
    case "${platform}" in
        macos|windows)
            log "image: ${platform} builds on the host, no container image needed"
            return 0 ;;
    esac

    # libc family. CBCI_BUILD_LIBC wins; else derive from platform (alpine is musllinux).
    local libc="${CBCI_BUILD_LIBC:-}"
    if [[ -z "${libc}" ]]; then
        [[ "${platform}" == "alpine" ]] && libc="musllinux" || libc="manylinux"
    fi
    local family
    case "${libc}" in
        manylinux) family="manylinux2014" ;;
        musllinux) family="musllinux_1_2" ;;
        *) die "image: unsupported libc: ${libc} (manylinux|musllinux)" ;;
    esac

    # arch: normalized name + docker --platform.
    local arch="${CBCI_BUILD_ARCH:-}"
    if [[ -z "${arch}" ]]; then
        case "$(uname -m)" in arm64|aarch64) arch="aarch64" ;; *) arch="x86_64" ;; esac
    fi
    local docker_platform
    case "${arch}" in
        x86_64)        docker_platform="linux/amd64" ;;
        arm64|aarch64) arch="aarch64"; docker_platform="linux/arm64" ;;
        *) die "image: unsupported arch: ${arch} (x86_64|aarch64)" ;;
    esac

    # musllinux is x86_64-only in the support matrix today (no musl-arm).
    [[ "${family}" == "musllinux_1_2" && "${arch}" != "x86_64" ]] \
        && die "image: musllinux is x86_64-only in the support matrix (got ${arch})"

    # Tag: adapter-provided CBCI_IMAGE wins. It is the SAME ref the adapter later feeds to
    # CBCI_{MANYLINUX,MUSLLINUX}_*_IMAGE for the wheel step, so one ref covers build and
    # consume. Otherwise a deterministic local default.
    local image="${CBCI_IMAGE:-couchbase/pycbc-ci-${family}_${arch}:local}"

    # A tag is mutable (`latest` moves whenever pypa publishes); a digest is not. Accept
    # either through the SAME var, since the caller that wants to reproduce an old build has
    # a digest and the caller that just wants to build has a tag: a value starting with
    # sha256: is joined with '@' (digest form), anything else with ':' (tag form).
    local base_ref="${CBCI_BASE_IMAGE_TAG:-latest}" base_image
    case "${base_ref}" in
        sha256:*) base_image="quay.io/pypa/${family}_${arch}@${base_ref}" ;;
        *)        base_image="quay.io/pypa/${family}_${arch}:${base_ref}" ;;
    esac

    # Empty build context: the Dockerfile COPYs nothing, so don't ship cwd (the SDK
    # checkout) to the daemon. Feed the Dockerfile via stdin (`-f -`).
    local ctx; ctx="$(mktemp -d)"
    log "building ${image} (${docker_platform}) from ${base_image}"
    emit_dockerfile "${family}" | docker build \
        --platform "${docker_platform}" \
        --build-arg "BASE_IMAGE=${base_image}" \
        ${CBCI_CMAKE_VERSION:+--build-arg "CMAKE_VERSION=${CBCI_CMAKE_VERSION}"} \
        -t "${image}" -f - "${ctx}"
    rmdir "${ctx}"
    log "image ready: ${image}"

    # Diagnostics must NEVER fail a green build, so the recording step is consumed by
    # `||`: `set -e` does not fire on a command in an `||` list, which makes that a
    # structural property of the call rather than a discipline inside the helper.
    _record_image_info "${libc}" "${family}" "${arch}" "${docker_platform}" "${base_image}" \
        "${image}" || log "image-info: not recorded (non-fatal)"

    # Surface the ref + the matching var name task_wheel reads, so a LOCAL caller can
    # wire build to wheel by hand (in CI the adapter sets CBCI_IMAGE for both steps).
    local libc_uc arch_uc
    libc_uc="$(printf '%s' "${libc}" | tr '[:lower:]' '[:upper:]')"
    arch_uc="$(printf '%s' "${arch}" | tr '[:lower:]' '[:upper:]')"
    log "for the wheel step: export CBCI_${libc_uc}_${arch_uc}_IMAGE=${image}"
}

# --- wheel: cibuildwheel hooks (run inside the build env / manylinux container) ---
#
# Four constraints these hooks are built around:
#   1. The sdist-first build mounts the extracted sdist as {project}, which by design
#      carries NO CI tooling, so the hooks must NOT rely on {project}/tasks.sh. The
#      CI-core dir is bind-mounted read-only to /cbci and the hooks run from that
#      absolute path (see task_wheel).
#   2. CIBW_ENVIRONMENT does reach BEFORE_ALL, so the OpenSSL prebuild and whitelist see
#      PYCBC_USE_OPENSSL/_VERSION. The host-side gate must read USE_OPENSSL from the
#      build-env STRING, not an unexported shell var (see task_wheel).
#   3. A project-relative debug dir does NOT surface: {project} is a COPY on linux, and
#      only release wheels are copied back. The debug dir is bind-mounted WRITABLE to
#      /cbci-debug instead, with CBCI_DEBUG_WHEELHOUSE pointing there.
#   4. A usable python IS on PATH during the repair hook (the image's cp3x python);
#      _hook_python() resolves it.

OPENSSL_DIR="${CBCI_OPENSSL_DIR:-/usr/local/openssl}"

# Resolve a python usable in the current (possibly in-container) context.
_hook_python() {
    local py="${CBCI_PYTHON:-python3}"
    command -v "${py}" >/dev/null 2>&1 || py="python"
    echo "${py}"
}

# Byte size of a file (Linux container vs macOS host).
_so_size() {
    if [[ "$(uname -s)" == "Darwin" ]]; then stat -f%z "$1"; else stat -c%s "$1"; fi
}

# Debug-info state of an ELF: 0 = present, 1 = definitively absent, 2 = readelf could not
# read the file (state UNKNOWN, error text echoed on stderr).
#
# The three are distinct on purpose. Collapsing them the obvious way,
#     readelf -S "${so}" 2>/dev/null | grep -q '\.debug_info'
# misreports two of them as the third: readelf's own error is discarded by 2>/dev/null, and
# under `set -o pipefail` a `grep -q` that exits on match can SIGPIPE readelf into rc 141,
# so a SUCCESSFUL match fails the pipeline. Both surface as "no debug info", which points
# the investigation at the compiler flags instead of the tool or the ELF.
#
# Matches .zdebug_info too: --compress-debug-sections=zlib-gnu renames the section, and a
# zlib-gnu build has debug info by any useful definition.
_so_debug_info_state() {
    local so="$1" sections
    sections="$(readelf -S "${so}" 2>&1)" || {
        printf '%s\n' "${sections}" >&2
        return 2
    }
    grep -q '\.z\?debug_info' <<<"${sections}"
}

# Dump everything needed to diagnose a failed debug-symbol split, then keep going: the
# caller dies immediately after, and this is the only chance to preserve evidence.
#
# Lands in the debug wheelhouse because on linux that is the WRITABLE bind mount to the
# host (/cbci-debug); a container-local path dies with the container, and the wheel stage
# stashes nothing when it fails, so anything written elsewhere is unrecoverable without a
# full rebuild.
#
# Records the extension BEFORE repair as well as after. That comparison is the one that
# splits the two live hypotheses apart: sections present pre-repair but missing post-repair
# means auditwheel/patchelf dropped them, missing in both means the build never emitted
# them. Unpacking a second ~100MB+ wheel is why this runs only on the failure path.
_repair_diag() {
    local debug_wh="$1" stem="$2" built_wheel="$3" repaired_so="$4" py="$5"
    # A SUBDIR of the debug wheelhouse, not the wheelhouse itself. The wheel stage stashes
    # `wheelhouse/dist_debug/*`, which is FLAT: diagnostics one level down stay out of the
    # published symbol set, while a kept pre-repair wheel sitting beside the debug wheels
    # would be archived and uploaded as a release artifact by the next attempt that
    # succeeds. Pre-repair means unstripped, and on linux it also still carries the build's
    # raw linux_<arch> tag instead of the manylinux/musllinux one auditwheel assigns.
    local diag_dir="${debug_wh}/repair-diag"
    mkdir -p "${diag_dir}" || true
    local out="${diag_dir}/${stem}.repair-diag.txt"
    log "writing repair diagnostics to ${out}"

    {
        echo "=== _wheel_repair diagnostics: ${stem}"
        echo "--- host"
        uname -a || true
        readelf --version 2>&1 | head -2 || true
        echo "--- build env"
        env | grep -E "^(CBCI_|PYCBC_|AUDITWHEEL_)" | sort || true
        echo "--- post-repair extension: ${repaired_so}"
        ls -l "${repaired_so}" || true
        command -v file >/dev/null 2>&1 && file "${repaired_so}"
        echo "-- readelf -h"
        readelf -h "${repaired_so}" 2>&1 || true
        echo "-- readelf -S"
        readelf -S "${repaired_so}" 2>&1 || true
        # Build ID is the FIRST key gdb resolves separate symbols by, ahead of the
        # debuglink, so its absence changes how symbols have to be delivered.
        echo "-- readelf -n"
        readelf -n "${repaired_so}" 2>&1 || true
    } >"${out}" 2>&1 || true

    # Pre-repair comparison, best-effort: a failure to unpack the built wheel must not
    # replace the caller's real error with this one.
    {
        echo "--- pre-repair extension (from ${built_wheel})"
        local pre_dir pre_root pre_dir_so pre_file
        if pre_dir="$(mktemp -d)" \
            && "${py}" -m wheel unpack "${built_wheel}" -d "${pre_dir}" >/dev/null 2>&1 \
            && pre_root="$(find "${pre_dir}" -mindepth 1 -maxdepth 1 -type d | head -1)" \
            && read -r pre_dir_so pre_file <<<"$(locate_core_so "${pre_root}")" \
            && [[ -n "${pre_file}" && -f "${pre_dir_so}/${pre_file}" ]]; then
            ls -l "${pre_dir_so}/${pre_file}"
            echo "-- readelf -S"
            readelf -S "${pre_dir_so}/${pre_file}" 2>&1
        else
            echo "(could not unpack/locate the pre-repair extension)"
        fi
        [[ -n "${pre_dir:-}" ]] && rm -rf "${pre_dir}"
    } >>"${out}" 2>&1 || true

    # The wheel itself, so the next investigation is a readelf away rather than a 15-minute
    # rebuild away. Opt out where the agent is tight on disk.
    if [[ "${CBCI_REPAIR_DIAG_KEEP_WHEEL:-true}" == "true" ]]; then
        if cp -f "${built_wheel}" "${diag_dir}/" 2>/dev/null; then
            log "kept the pre-repair wheel in ${diag_dir}"
        else
            log "WARNING: could not keep the pre-repair wheel in ${diag_dir}"
        fi
    fi
}

# Build OpenSSL from source into $2.
build_openssl() {
    local version="$1" dir="$2"
    local base="https://www.openssl.org/source/old" libcrypto libssl
    if [[ "${version}" == *"1.1.1"* ]]; then
        base="${base}/1.1.1"; libcrypto="${dir}/lib/libcrypto.so.1.1"; libssl="${dir}/lib/libssl.so.1.1"
    elif [[ "${version}" == *"3.0"* ]]; then
        base="${base}/3.0"; libcrypto="${dir}/lib/libcrypto.so.3"; libssl="${dir}/lib/libssl.so.3"
    # 3.1 installs libssl.so.3 like every other 3.x (OpenSSL bumps the soname on the MAJOR
    # version only), so these two paths never exist and the prebuilt check below always
    # misses, so every call rebuilds from source. auditwheel_patch.py mirrors the same wrong
    # mapping, with a worse consequence there; see its _openssl_libs_for. Fix both together.
    elif [[ "${version}" == *"3.1"* ]]; then
        base="${base}/3.1"; libcrypto="${dir}/lib/libcrypto.so.3.1"; libssl="${dir}/lib/libssl.so.3.1"
    else
        die "cannot install OpenSSL=${version}"
    fi
    if [[ -f "${libcrypto}" && -f "${libssl}" ]]; then
        log "found prebuilt OpenSSL=${version}"
        return 0
    fi
    log "building OpenSSL=${version} -> ${dir}"
    mkdir -p /usr/src
    cd /usr/src
    curl -L -o "openssl-${version}.tar.gz" "${base}/openssl-${version}.tar.gz"
    tar -xf "openssl-${version}.tar.gz"
    mv "openssl-${version}" openssl
    cd openssl
    ./config --prefix="${dir}" --openssldir="${dir}" shared zlib
    make -j4
    make install_sw
}

# Echo "<so_dir> <so_file>" for the current project's built core extension.
# PYCBC has moved the extension twice, so probe newest-first to serve any checkout:
#   PYCBC-1990          -> couchbase/protocol/classic/_pycbc_core/_core*.so
#   v4.6.0 (PYCBC-1745) -> couchbase/logic/pycbc_core/_core*.so
#   older               -> couchbase/pycbc_core*.so
#
# The extension's SUFFIX is build-mode dependent, so only the stem is known up front:
#   abi3 (PYCBC-1854)  -> <stem>.abi3.so
#   version-specific   -> <stem>.cpython-3XY-<plat>.so
#   pre-PYCBC-1854     -> <stem>.so
# Glob the stem and let the single match name itself rather than pinning one spelling.
# Callers MUST check the returned path is a real file: a `die` in here lands in a
# command substitution's subshell, which yields empty fields instead of exiting.
locate_core_so() {
    local root="$1" so_dir so_stem
    case "${CBCI_PROJECT_PREFIX:-PYCBC}" in
        PYCBC)
            if [[ -d "${root}/couchbase/protocol/classic/_pycbc_core" ]]; then
                so_dir="${root}/couchbase/protocol/classic/_pycbc_core"; so_stem="_core"
            elif [[ -d "${root}/couchbase/logic/pycbc_core" ]]; then
                so_dir="${root}/couchbase/logic/pycbc_core"; so_stem="_core"
            else
                so_dir="${root}/couchbase"; so_stem="pycbc_core"
            fi
            ;;
        PYCBCC)
            so_dir="${root}/couchbase_columnar/protocol"; so_stem="pycbcc_core"
            ;;
        *) die "locate_core_so: unsupported project ${CBCI_PROJECT_PREFIX:-}" ;;
    esac

    local -a found=()
    while IFS= read -r -d '' f; do found+=("$(basename "${f}")"); done \
        < <(find "${so_dir}" -maxdepth 1 \( -name "${so_stem}.so" -o -name "${so_stem}.*.so" \) -print0 2>/dev/null | sort -z)

    if [[ ${#found[@]} -eq 0 ]]; then
        echo "[tasks] ERROR: locate_core_so: no ${so_stem}*.so under ${so_dir}" >&2
        return 1
    fi
    if [[ ${#found[@]} -gt 1 ]]; then
        echo "[tasks] ERROR: locate_core_so: expected one ${so_stem}*.so under ${so_dir}, found: ${found[*]}" >&2
        return 1
    fi
    echo "${so_dir} ${found[0]}"
}

# CIBW_BEFORE_ALL hook: prebuild OpenSSL when the unit uses it (else no-op).
task__wheel_before_all() {
    local pfx="${CBCI_PROJECT_PREFIX:-PYCBC}"
    local use_var="${pfx}_USE_OPENSSL" ver_var="${pfx}_OPENSSL_VERSION"
    if [[ "${!use_var:-OFF}" == "ON" && -n "${!ver_var:-}" ]]; then
        build_openssl "${!ver_var}" "${OPENSSL_DIR}"
    else
        log "_wheel_before_all: boringssl build, nothing to prebuild"
    fi
}

# CIBW_REPAIR_WHEEL_COMMAND hook: patched auditwheel repair (linux) + strip +
# separate-debug-wheel split. Receives {wheel} {dest_dir}. Leaves two things in the debug
# wheelhouse on Linux: the full pre-strip wheel, and a <wheel-stem>.debug companion holding
# only the symbols, which is what the release wheel's debuglink points at.
task__wheel_repair() {
    local wheel="$1" dest_dir="$2"
    local py; py="$(_hook_python)"
    local debug_wh="${CBCI_DEBUG_WHEELHOUSE:-wheelhouse/dist_debug}"
    mkdir -p "${debug_wh}" "${dest_dir}"
    # A retry re-runs this hook in the SAME workspace, so a failed attempt's diagnostics
    # would otherwise be archived next to a green build. Safe to clear: only a FAILING
    # invocation writes here, and that aborts the whole cibuildwheel run.
    rm -rf "${debug_wh}/repair-diag"
    # Absolute: the strip step runs from inside the unpacked tree, where a relative
    # wheelhouse path would resolve somewhere else entirely.
    local debug_wh_abs; debug_wh_abs="$(cd "${debug_wh}" && pwd)"
    "${py}" -m pip install -q wheel >/dev/null 2>&1 || true

    local tmp repaired wheel_stem
    tmp="$(mktemp -d)"
    if [[ "$(uname -s)" == "Linux" ]]; then
        # patched auditwheel: bundles needed libs but WHITELISTS OpenSSL (not bundled).
        "${py}" -m pip install -q auditwheel >/dev/null 2>&1 || true
        local plat="${AUDITWHEEL_PLAT:-}"
        "${py}" "${SCRIPT_DIR}/auditwheel_patch.py" repair "${wheel}" ${plat:+--plat "${plat}"} -w "${tmp}"
        repaired="$(ls "${tmp}"/*.whl | head -1)"
    else
        # macOS: the SDK links dynamically, so skip delocate and strip only.
        cp "${wheel}" "${tmp}/"
        repaired="$(ls "${tmp}"/*.whl | head -1)"
    fi

    wheel_stem="$(basename "${repaired}" .whl)"

    # Unpack the repaired wheel ONCE; BOTH wheels are packed from this same tree, so the
    # debug and release wheels share an IDENTICAL packaging code path. Whatever validates
    # the release wheel's packaging then transitively covers the debug wheel, without a
    # redundant 100MB+ install in validate.
    local unpackdir root so_dir so_file so_path pre_size post_size
    unpackdir="$(mktemp -d)"
    "${py}" -m wheel unpack "${repaired}" -d "${unpackdir}"
    root="$(find "${unpackdir}" -mindepth 1 -maxdepth 1 -type d | head -1)"
    read -r so_dir so_file <<<"$(locate_core_so "${root}")"
    so_path="${so_dir}/${so_file}"
    # Check explicitly: without it a miss falls through to the .debug_info check below and
    # reports a missing-symbols build rather than a missing extension.
    [[ -n "${so_file}" && -f "${so_path}" ]] \
        || die "_wheel_repair: could not locate the compiled extension in ${root}"

    # Pre-strip sanity: the debug .so MUST carry debug symbols, else the debug wheel
    # is pointless (build missing -g / not RelWithDebInfo?). The debug wheel is packed
    # from this pre-strip tree, so this transitively asserts it retains symbols.
    pre_size="$(_so_size "${so_path}")"
    if [[ "$(uname -s)" == "Linux" ]]; then
        local dbg_state=0
        _so_debug_info_state "${so_path}" || dbg_state=$?
        if (( dbg_state != 0 )); then
            _repair_diag "${debug_wh_abs}" "${wheel_stem}" "${wheel}" "${so_path}" "${py}"
            if (( dbg_state == 2 )); then
                die "_wheel_repair: readelf could not read ${so_path}, so the debug-info check is INCONCLUSIVE (not a verdict on the build); see repair-diag/${wheel_stem}.repair-diag.txt in the debug wheelhouse"
            fi
            die "_wheel_repair: no .debug_info in the extension AFTER repair, nothing to split; repair-diag/${wheel_stem}.repair-diag.txt in the debug wheelhouse has the pre- vs post-repair sections (both missing = build missing -g/RelWithDebInfo, post-repair only = auditwheel/patchelf dropped them)"
        fi
    fi

    # DEBUG wheel = the tree packed BEFORE stripping (full symbols). The `0debug` build tag
    # is the only thing that tells the two wheels apart: name, version and platform tags are
    # otherwise identical, so an installed debug wheel would be indistinguishable from the
    # shipped one. `wheel pack` records the tag in the tree's WHEEL and LEAVES IT THERE, so
    # it has to come back out before the release wheel is packed from this same tree.
    "${py}" -m wheel pack "${root}" -d "${debug_wh}" \
        --build-number "${CBCI_DEBUG_WHEEL_BUILD_TAG:-0debug}"
    local -a wheel_metas=( "${root}"/*.dist-info/WHEEL )
    local wheel_meta="${wheel_metas[0]}"
    [[ -f "${wheel_meta}" ]] || die "_wheel_repair: no .dist-info/WHEEL under ${root}"
    grep -v '^Build: ' "${wheel_meta}" >"${wheel_meta}.tmp" && mv "${wheel_meta}.tmp" "${wheel_meta}"
    if grep -q '^Build: ' "${wheel_meta}"; then
        die "_wheel_repair: build tag survived in WHEEL, the release wheel would inherit it"
    fi

    # Strip the .so in place, then RELEASE wheel = the SAME tree repacked.
    if [[ "$(uname -s)" == "Linux" ]]; then
        # The separated symbols are KEPT as a companion file, not discarded. The debuglink
        # records the name gdb goes looking for, so it is set to the same name the companion
        # ships under: drop <wheel-stem>.debug beside the installed .so and symbols resolve
        # with no further steps. Named for the wheel because dist_debug is flat and every
        # platform's extension has the identical filename.
        local dbg_name="${wheel_stem}.debug"
        (
            cd "${so_dir}"
            objcopy --only-keep-debug "${so_file}" "${dbg_name}"
            objcopy --strip-debug --strip-unneeded "${so_file}"
            objcopy --add-gnu-debuglink="${dbg_name}" "${so_file}"
            # Out of the tree BEFORE the release wheel is packed from it.
            mv "${dbg_name}" "${debug_wh_abs}/"
        )
        [[ -s "${debug_wh_abs}/${dbg_name}" ]] \
            || die "_wheel_repair: debug companion ${dbg_name} did not land in ${debug_wh_abs}"
    else
        ( cd "${so_dir}" && xcrun strip -Sx "${so_file}" )
    fi
    "${py}" -m wheel pack "${root}" -d "${dest_dir}"
    # The release wheel must land under the repaired wheel's exact name. Packaging drift
    # here (an inherited build tag, a rewritten local version) changes what ships and what
    # PyPI receives, and would otherwise only surface at upload.
    [[ -f "${dest_dir}/${wheel_stem}.whl" ]] \
        || die "_wheel_repair: release wheel is not ${wheel_stem}.whl (dest_dir has: $(ls "${dest_dir}"))"

    # Post-strip integrity: the RELEASE .so must be smaller, carry NO .debug_info, and
    # (Linux) keep a .gnu_debuglink back to the debug file. Fail the BUILD at the source
    # rather than discovering a broken split downstream.
    post_size="$(_so_size "${so_path}")"
    (( post_size < pre_size )) \
        || die "_wheel_repair: strip did not shrink the .so (pre=${pre_size} post=${post_size})"
    if [[ "$(uname -s)" == "Linux" ]]; then
        # Assert on the DEFINITIVELY-ABSENT state (1), not on "not present": a readelf
        # failure (2) means the strip was never verified, and the negated-pipeline spelling
        # would report that as a pass.
        local rel_state=0
        _so_debug_info_state "${so_path}" || rel_state=$?
        if (( rel_state != 1 )); then
            _repair_diag "${debug_wh_abs}" "${wheel_stem}" "${wheel}" "${so_path}" "${py}"
            if (( rel_state == 2 )); then
                die "_wheel_repair: readelf could not read the stripped ${so_path}, strip is UNVERIFIED; see repair-diag/${wheel_stem}.repair-diag.txt in the debug wheelhouse"
            fi
            die "_wheel_repair: release .so still carries .debug_info, strip failed"
        fi
        readelf -x .gnu_debuglink "${so_path}" >/dev/null 2>&1 \
            || die "_wheel_repair: release .so missing .gnu_debuglink, debuglink not added"
        log "strip integrity OK: release .so stripped + debuglink -> ${wheel_stem}.debug (${pre_size} -> ${post_size} bytes)"
    else
        log "strip integrity OK: release .so stripped (${pre_size} -> ${post_size} bytes)"
    fi
    rm -rf "${tmp}" "${unpackdir}"
}

# Pure-Python wheel build: ONE py3-none-any wheel, no cibuildwheel, no container, no
# repair/strip step (there is no binary to strip, so task__wheel_repair has nothing to do
# and is deliberately not called).
#
# Ported from the legacy gha.sh `build_analytics_wheel`, which is the proven recipe. Two
# things it did that are kept for a reason:
#   * `pip wheel . --no-deps` rather than `python -m build`: `build` provisions an isolated
#     env and would re-resolve the build backend, while the toolchain is already installed
#     here and the version has already been stamped into pyproject.toml by set_client_version.
#   * the build/ and *.egg-info cleanup: setuptools leaves both behind, and a stale
#     egg-info makes a later `pip install -e`-style resolution pick up the OLD version.
# The output lands in wheelhouse/dist, which is where validate's _install_built_artifact
# looks (--find-links), the same contract the compiled path satisfies.
task__wheel_pure_python() {
    local wheel_dir="${PROJECT_ROOT}/wheelhouse/dist"
    mkdir -p "${wheel_dir}"

    set_client_version

    if [[ "${CBCI_USE_UV:-false}" == "true" ]]; then
        log "wheel: pure-python build via uv"
        uv build --wheel --out-dir "${wheel_dir}" || die "wheel: uv build failed"
    else
        log "wheel: pure-python build via pip wheel"
        "${PYTHON}" -m pip install --upgrade pip setuptools wheel
        "${PYTHON}" -m pip wheel . --no-deps -w "${wheel_dir}" || die "wheel: pip wheel failed"
        rm -rf "${PROJECT_ROOT}/build"
        find "${PROJECT_ROOT}" -maxdepth 1 -name '*.egg-info' -type d -exec rm -rf {} +
    fi

    local built
    built="$(ls "${wheel_dir}"/*.whl 2>/dev/null | head -1 || true)"
    [[ -n "${built}" ]] || die "wheel: no wheel produced in ${wheel_dir}"

    # A wheel tagged for one interpreter or platform means the project is not actually pure
    # Python (a stray C extension, or a build backend that read a platform tag), and it
    # would then be installed on cells it was never built for. Catch it here, where the
    # cause is one build log away, rather than as an install failure in a later fan-out.
    case "$(basename "${built}")" in
        *-py3-none-any.whl|*-py2.py3-none-any.whl) ;;
        *) die "wheel: expected a py3-none-any wheel, got $(basename "${built}")" ;;
    esac

    log "wheel: built $(basename "${built}")"
    ls -alh "${wheel_dir}"
}

task_wheel() {
    # cibuildwheel wrapper. Builds ONE build unit; the vendor adapter fans out across
    # units and sets the per-unit CBCI_BUILD_* env.
    load_project_env
    cd "${PROJECT_ROOT}"

    if [[ "${CBCI_IS_PURE_PYTHON}" == "true" ]]; then
        # No C++ core, so cibuildwheel has nothing to do: one py3-none-any wheel serves
        # every platform/arch/interpreter. The neutral plan reflects that with a single
        # build unit (build.pure_python), so this runs ONCE per pipeline, not per cell.
        task__wheel_pure_python
        return
    fi

    # Only task_sdist normalizes the CA bundle, so fail now rather than after a full build.
    if ! ls dist/*.tar.gz >/dev/null 2>&1; then
        local sdist_ca_env
        sdist_ca_env="$("${PYTHON}" "${ENGINE}" ca-bundle-env sdist)" || die "failed to resolve ca-bundle-env sdist"
        if [[ " ${sdist_ca_env} " == *" CBCI_CA_BUNDLE_NORMALIZE=ON "* ]]; then
            die "wheel: this checkout needs a normalized CA bundle and dist/ has no sdist; run 'tasks.sh sdist' first"
        fi
    fi

    log "installing cibuildwheel"
    "${PYTHON}" -m pip install --upgrade pip
    "${PYTHON}" -m pip install "cibuildwheel${CBCI_CIBUILDWHEEL_VERSION:+==${CBCI_CIBUILDWHEEL_VERSION}}"

    # Artifact isolation: build from the sdist (CPM cache baked in) when present.
    local target="." sdist
    sdist="$(ls dist/*.tar.gz 2>/dev/null | head -1 || true)"
    [[ -n "${sdist}" ]] && target="${sdist}"

    # Build knobs the build reads (PYCBC_*). Space-free, so reuse verbatim as
    # CIBW_ENVIRONMENT to carry them INTO the build.
    local cibw_environment
    cibw_environment="$("${PYTHON}" "${ENGINE}" build-env wheel ${sdist:+--from-sdist})" \
        || die "build-env wheel failed"

    # CIBW_* selectors (values may contain spaces -> read line by line).
    local k v
    while IFS='=' read -r k v; do
        [[ -n "${k}" ]] && export "${k}=${v}"
    done < <("${PYTHON}" "${ENGINE}" wheel-env)

    # Optional verbose build (0..3, mirrors cibuildwheel): passes -v to the build
    # frontend so compiler/CMake output surfaces, which is what makes a build debuggable.
    [[ -n "${CBCI_BUILD_VERBOSITY:-}" ]] && export CIBW_BUILD_VERBOSITY="${CBCI_BUILD_VERBOSITY}"

    # Expose the CI-core scripts AND a debug-wheel output dir to the hooks WITHOUT baking
    # anything into the sdist:
    #   * the sdist-first build mounts the extracted sdist as {project}, which carries no
    #     CI tooling, so bind the CI-core dir READ-ONLY at /cbci and call hooks by that
    #     absolute path rather than through {project}.
    #   * on linux the build runs in a container where {project} is a COPY (writes do not
    #     surface) and only release wheels are copied back, so the debug wheel must land
    #     in a host-backed dir: bind it WRITABLE at /cbci-debug.
    # macos/windows run on the host with no container, so hooks use absolute host paths.
    local core_dir host_debug hook_dir
    core_dir="${CBCI_CORE_DIR:-${SCRIPT_DIR}}"
    host_debug="${PROJECT_ROOT}/wheelhouse/dist_debug"
    mkdir -p "${PROJECT_ROOT}/wheelhouse/dist" "${host_debug}"
    case "${CBCI_BUILD_PLATFORM:-}" in
        linux|alpine)
            hook_dir="/cbci"
            export CBCI_DEBUG_WHEELHOUSE="/cbci-debug"   # container-side; surfaces to host_debug
            # cibuildwheel parses "<engine>; create_args: <args>" (oci_container.py) by
            # splitting on ':', so a colon-delimited `--volume=src:dst:mode` spec gets shredded
            # into separate argv tokens (cibuildwheel 3.4.1), yielding "invalid reference
            # format" from docker. Use --mount (comma/equals, NO colons) so it survives intact.
            export CIBW_CONTAINER_ENGINE="docker; create_args: --mount type=bind,source=${core_dir},target=/cbci,readonly --mount type=bind,source=${host_debug},target=/cbci-debug"
            ;;
        *)
            hook_dir="${core_dir}"
            export CBCI_DEBUG_WHEELHOUSE="${host_debug}"
            ;;
    esac

    # OpenSSL: build it in BEFORE_ALL and re-export its location into the build. The
    # engine's USE_OPENSSL decision lives in the build-env STRING computed above and is NOT
    # exported into this shell, so detect it there. An indirect ${!PYCBC_USE_OPENSSL} read
    # would always be empty and the branch would silently never fire.
    local pfx="${CBCI_PROJECT_PREFIX}"
    if [[ " ${cibw_environment} " == *" ${pfx}_USE_OPENSSL=ON "* ]]; then
        export CIBW_BEFORE_ALL="bash ${hook_dir}/tasks.sh _wheel_before_all"
        cibw_environment="${cibw_environment} ${pfx}_OPENSSL_DIR=${OPENSSL_DIR}"
    fi
    export CIBW_ENVIRONMENT="${cibw_environment}"

    # Patched-repair + strip + debug split, invoked from the mounted CI-core dir
    # (auditwheel_patch.py resolves via tasks.sh's own SCRIPT_DIR = ${hook_dir}); the
    # debug wheel lands in CBCI_DEBUG_WHEELHOUSE (host-backed via /cbci-debug above).
    export CIBW_REPAIR_WHEEL_COMMAND="bash ${hook_dir}/tasks.sh _wheel_repair {wheel} {dest_dir}"

    # Pass CI-core facts through to the manylinux CONTAINER (repair hook reads these).
    export CIBW_ENVIRONMENT_PASS_LINUX="CBCI_PROJECT_PREFIX CBCI_DEBUG_WHEELHOUSE CBCI_PYTHON AUDITWHEEL_PLAT"

    # Custom images are resolved + provided by the vendor ADAPTER (not the core).
    [[ -n "${CBCI_MANYLINUX_X86_64_IMAGE:-}" ]]  && export CIBW_MANYLINUX_X86_64_IMAGE="${CBCI_MANYLINUX_X86_64_IMAGE}"
    [[ -n "${CBCI_MANYLINUX_AARCH64_IMAGE:-}" ]] && export CIBW_MANYLINUX_AARCH64_IMAGE="${CBCI_MANYLINUX_AARCH64_IMAGE}"
    [[ -n "${CBCI_MUSLLINUX_X86_64_IMAGE:-}" ]]  && export CIBW_MUSLLINUX_X86_64_IMAGE="${CBCI_MUSLLINUX_X86_64_IMAGE}"

    log "running cibuildwheel (target=${target})"
    log "  CIBW_BUILD=${CIBW_BUILD:-} CIBW_SKIP=${CIBW_SKIP:-} CIBW_ARCHS=${CIBW_ARCHS:-auto}"
    log "  CIBW_ENVIRONMENT=${CIBW_ENVIRONMENT}"
    "${PYTHON}" -m cibuildwheel --output-dir wheelhouse/dist "${target}"

    log "release wheels:"; ls -alh wheelhouse/dist
    log "debug wheels:";   ls -alh "${host_debug}" 2>/dev/null || log "  (none surfaced)"

    # On the host, against the wheel that ships, so the container needs nothing extra.
    mkdir -p "$(_build_info_dir)"
    _ca_bundle_check_wheels "${PROJECT_ROOT}/wheelhouse/dist" "$(_build_info_ca_sidecar)"

    # AFTER the build, because the record hashes the wheels this unit produced. The
    # build-env string is passed in rather than re-read, so the recorded abi3 value is the
    # one the build actually consumed. Diagnostics: failure is consumed by `||`.
    _record_build_info "${cibw_environment}" || log "build-info: not recorded (non-fatal)"
}

task_wheel_native() {
    # NATIVE wheel build (no cibuildwheel). Nothing here is vendor-specific: an adapter
    # picks this verb over `wheel` for the platforms where IT provisions the interpreter:
    # host builds on macOS and Windows, which have no container for cibuildwheel to run one
    # in. Builds ONE wheel for whichever interpreter CBCI_PYTHON/PATH resolves to, so how
    # that python arrived (a vendor package manager, a setup-python step) stays the
    # adapter's business. Repair/strip is task__wheel_repair, IDENTICAL to the cibuildwheel
    # path. The host toolchain env (MACOSX_DEPLOYMENT_TARGET/ARCHFLAGS/_PYTHON_HOST_PLATFORM,
    # cmake/go on PATH) also comes from the adapter.
    load_project_env
    cd "${PROJECT_ROOT}"

    if [[ "${CBCI_IS_PURE_PYTHON}" == "true" ]]; then
        # `wheel` and `wheel-native` differ only in who provisions the interpreter, which is
        # moot with nothing to compile: both produce the same py3-none-any wheel. Delegating
        # (rather than refusing) means an adapter that picks wheel-native per platform does
        # not need a pure-Python special case of its own.
        task__wheel_pure_python
        return
    fi

    log "wheel-native: installing build deps"
    "${PYTHON}" -m pip install --upgrade pip
    "${PYTHON}" -m pip install -q wheel

    # Export the SAME PYCBC_* knobs the cibuildwheel path passes via CIBW_ENVIRONMENT, so
    # the native build is configured identically (PYCBC_USE_OPENSSL, PYCBC_BUILD_TYPE, ...).
    # Build from the sdist (CPM cache baked in) when present, else the cwd checkout.
    local target="." sdist
    sdist="$(ls dist/*.tar.gz 2>/dev/null | head -1 || true)"
    [[ -n "${sdist}" ]] && target="${sdist}"

    local build_env
    build_env="$("${PYTHON}" "${ENGINE}" build-env wheel ${sdist:+--from-sdist})" \
        || die "wheel-native: build-env wheel failed"
    log "wheel-native: build-env: ${build_env}"
    # shellcheck disable=SC2086,SC2163  # intentional word-split of space-free KEY=VALUE pairs
    export ${build_env}

    local bdist; bdist="$(mktemp -d)"
    local -a pipargs=( "${target}" --no-deps -w "${bdist}" )
    [[ -n "${CBCI_BUILD_VERBOSITY:-}" ]] && pipargs+=( -v )
    log "wheel-native: building wheel (target=${target})"
    "${PYTHON}" -m pip wheel "${pipargs[@]}"

    # Strip + debug-split each built wheel via the shared repair hook: release -> dist,
    # full-symbol -> dist_debug. One packaging/strip code path for native + containerized.
    mkdir -p "${PROJECT_ROOT}/wheelhouse/dist"
    export CBCI_DEBUG_WHEELHOUSE="${PROJECT_ROOT}/wheelhouse/dist_debug"
    mkdir -p "${CBCI_DEBUG_WHEELHOUSE}"

    local whl found_whl=0
    for whl in "${bdist}"/*.whl; do
        [[ -e "${whl}" ]] || break
        found_whl=1
        log "wheel-native: repair+strip $(basename "${whl}")"
        task__wheel_repair "${whl}" "${PROJECT_ROOT}/wheelhouse/dist"
    done
    (( found_whl )) || die "wheel-native: pip produced no wheel in ${bdist}"

    log "wheel-native: release wheels:"; ls -alh "${PROJECT_ROOT}/wheelhouse/dist"
    log "wheel-native: debug wheels:";   ls -alh "${CBCI_DEBUG_WHEELHOUSE}" 2>/dev/null || log "  (none)"

    mkdir -p "$(_build_info_dir)"
    _ca_bundle_check_wheels "${PROJECT_ROOT}/wheelhouse/dist" "$(_build_info_ca_sidecar)"

    # Same record as the containerized path. This is the ONLY place macOS build-info comes
    # from: there is no `image` step on a host build, so nothing else probes that toolchain.
    _record_build_info "${build_env}" || log "build-info: not recorded (non-fatal)"
    rm -rf "${bdist}"
}

# Create a fresh, isolated venv at $1 (uv or stdlib) with an up-to-date pip.
_make_clean_venv() {
    local venv="$1"
    if [[ "${CBCI_USE_UV:-false}" == "true" ]]; then
        uv venv "${venv}" >/dev/null
    else
        "${PYTHON}" -m venv "${venv}"
    fi
    "${venv}/bin/python" -m pip install --upgrade pip >/dev/null
}

# Pick the wheel under wheelhouse/dist compatible with interpreter $1. Normally there's
# exactly one (a per-cell unstash only ever brings its own unit's wheel), but the
# copy-artifacts test-only rerun (RUN_STAGES=test + COPY_ARTIFACTS_FROM, no fresh 'build')
# fetches EVERY platform's wheel into every cell's wheelhouse/dist indiscriminately (Jenkins
# copyArtifacts has no per-cell filter), so a naive `ls | head -1` picks whatever sorts
# first alphabetically. Observed picking a macosx wheel on Linux, and even the Intel
# macosx wheel over the arm64 one on M1 ("macosx_10_15_x86_64" < "macosx_11_0_arm64").
# Rather than reimplement PEP 425/600 tag matching (manylinux vs musllinux, arm64 vs
# aarch64 spelling, abi3 floors, ...), let pip's own compatibility check be the oracle:
# try each candidate through `pip install --dry-run --no-deps` and take the first it
# accepts. --no-deps keeps this local/fast (no dependency resolution over the network).
#
# A LONE candidate goes through the same check rather than being taken on trust: one wheel
# for the wrong interpreter is what an upstream build-unit/stash mismatch looks like, and
# passing it straight to pip reports it as pip's bare "not a supported wheel on this
# platform", which names neither the interpreter that rejected it nor the other wheels
# that were (not) on offer. The die below names both.
_select_wheel() {
    local vpy="$1" whl_dir="${PROJECT_ROOT}/wheelhouse/dist"
    local -a candidates=()
    while IFS= read -r -d '' f; do candidates+=("${f}"); done \
        < <(find "${whl_dir}" -maxdepth 1 -name '*.whl' -print0 2>/dev/null | sort -z)
    [[ ${#candidates[@]} -gt 0 ]] || return 0
    local w
    for w in "${candidates[@]}"; do
        if "${vpy}" -m pip install --dry-run --no-deps "${w}" >/dev/null 2>&1; then
            printf '%s\n' "${w}"
            return 0
        fi
    done
    die "install: none of ${#candidates[@]} wheels under ${whl_dir} are compatible with $("${vpy}" --version 2>&1) on this platform: ${candidates[*]}"
}

# Install the BUILT artifact (or, with CBCI_PACKAGING_INDEX, an index package) into
# venv python $1 for install type $2 (wheel|sdist). Shared by validate + test-unit.
# Installs the artifact by FILE PATH so its deps still resolve from the index. Reads
# CBCI_VALIDATE_PACKAGE / CBCI_PACKAGING_INDEX / CBCI_VERSION.
_install_built_artifact() {
    local vpy="$1" itype="$2"
    local pkg="${CBCI_VALIDATE_PACKAGE}"
    local index="${CBCI_PACKAGING_INDEX:-}"
    local -a src
    if [[ -n "${index}" ]]; then
        local index_uc; index_uc="$(printf '%s' "${index}" | tr '[:lower:]' '[:upper:]')"
        case "${index_uc}" in
            # Stated even for PyPI: a stale pip.conf index-url or PIP_INDEX_URL on the agent
            # would otherwise decide where the release under verification comes from.
            PYPI)      src=(-i https://pypi.org/simple "${pkg}${CBCI_VERSION:+==${CBCI_VERSION}}") ;;
            TEST_PYPI) src=(-i https://test.pypi.org/simple/ --extra-index-url https://pypi.org/simple "${pkg}${CBCI_VERSION:+==${CBCI_VERSION}}") ;;
            *) die "install: unknown CBCI_PACKAGING_INDEX: ${index} (PYPI|TEST_PYPI)" ;;
        esac
        # By default wheels only: with no wheel for this platform pip would build the sdist,
        # which is exactly the degraded install a verify exists to catch. install_type sdist
        # is the opt-in reverse, building the published sdist on this host.
        case "${itype}" in
            wheel) src=(--only-binary "${pkg}" "${src[@]}") ;;
            sdist) src=(--no-binary "${pkg}" "${src[@]}") ;;
            *) die "install: unknown install_type: ${itype} (wheel|sdist)" ;;
        esac
        log "  index install (${index_uc}, ${itype} only)"
    else
        local artifact
        case "${itype}" in
            wheel) artifact="$(_select_wheel "${vpy}")" ;;
            sdist) artifact="$(ls "${PROJECT_ROOT}"/dist/*.tar.gz 2>/dev/null | head -1 || true)" ;;
            *) die "install: unknown install_type: ${itype} (wheel|sdist)" ;;
        esac
        [[ -n "${artifact}" ]] || die "install: no ${itype} artifact found (build it first?)"
        log "  artifact: ${artifact}"
        src=("${artifact}")
    fi
    if [[ "${CBCI_USE_UV:-false}" == "true" ]]; then
        uv pip install --python "${vpy}" "${src[@]}"
    elif [[ -n "${index}" && -n "${CBCI_VERSION:-}" ]]; then
        _pip_install_pinned_from_index "${vpy}" "${CBCI_VERSION}" "${src[@]}"
    else
        "${vpy}" -m pip install "${src[@]}"
    fi
}

# pip install of a pinned release from an index, retried while this agent is served a copy
# of the index page that predates the release. PyPI's CDN does not refresh every edge at
# once, so for a few minutes after upload some agents resolve the release and others do not.
# Retries only when pip's "(from versions: ...)" list lacks $2. Under --only-binary that list
# holds only versions with a wheel for this platform (under --no-binary, with an sdist), so a
# release missing one also waits out the bound before failing. CBCI_INDEX_WAIT_SECS bounds the wait (default 480, 0
# disables). Mirrored by Install-PinnedFromIndex in tasks.ps1.
_pip_install_pinned_from_index() {
    local vpy="$1" version="$2"; shift 2
    local wait_secs="${CBCI_INDEX_WAIT_SECS:-480}" interval=30 start="${SECONDS}" out listed
    out="$(mktemp)"
    while true; do
        # --no-cache-dir: a long-lived agent's pip HTTP cache is one more stale copy.
        if "${vpy}" -m pip install --no-cache-dir "$@" 2>&1 | tee "${out}"; then
            rm -f "${out}"
            return 0
        fi
        listed="$(sed -n 's/^ERROR: Could not find a version that satisfies the requirement .*(from versions: \(.*\))$/\1/p' "${out}" | head -1)"
        if [[ -z "${listed}" ]] && ! grep -q '^ERROR: Could not find a version that satisfies the requirement' "${out}"; then
            rm -f "${out}"
            die "install: pip failed for a reason other than a missing version (see above)"
        fi
        if [[ ", ${listed}, " == *", ${version}, "* ]]; then
            rm -f "${out}"
            die "install: ${version} is on the index but no distribution matches this platform"
        fi
        if (( SECONDS - start >= wait_secs )); then
            rm -f "${out}"
            die "install: the index this agent sees still lists no installable ${version} for this platform after ${wait_secs}s (not yet visible here, or not published for it)"
        fi
        log "install: ${version} not on this agent's view of the index yet, retrying in ${interval}s ($(( SECONDS - start ))s elapsed)"
        sleep "${interval}"
    done
}

# The GoCAVES binary for this OS/arch, cached under the CI-core dir by version, so it
# downloads once per agent. Fetched here rather than in the smoke: the clean venv has no
# certifi, and some python builds cannot verify TLS without it. Prints the path.
_validate_caves_bin() {
    local version="${CBCI_VALIDATE_CAVES_VERSION:?validate: CBCI_VALIDATE_CAVES_VERSION unset}" asset
    case "$(uname -s)/$(uname -m)" in
        Linux/x86_64)          asset="gocaves-linux-amd64" ;;
        Linux/aarch64|Linux/arm64) asset="gocaves-linux-arm64" ;;
        Darwin/arm64)          asset="gocaves-macos-arm64" ;;
        Darwin/x86_64)         asset="gocaves-macos" ;;
        *) die "validate: no GoCAVES build for $(uname -s)/$(uname -m)" ;;
    esac
    local dir="${SCRIPT_DIR}/.gocaves/${version}"
    local bin="${dir}/${asset}"
    if [[ ! -s "${bin}" ]]; then
        mkdir -p "${dir}"
        local url="https://github.com/couchbaselabs/gocaves/releases/download/${version}/${asset}"
        local partial="${bin}.$$.partial"
        log "validate: fetching ${url}" >&2
        # A temp name and a rename, so an interrupted fetch never leaves a truncated binary
        # for the next run to trust.
        if command -v curl >/dev/null 2>&1; then
            curl -fsSL --retry 3 -o "${partial}" "${url}" || die "validate: failed to fetch ${url}"
        else
            wget -q -O "${partial}" "${url}" || die "validate: failed to fetch ${url}"
        fi
        chmod +x "${partial}"
        mv -f "${partial}" "${bin}"
    fi
    printf '%s\n' "${bin}"
}

task_validate() {
    # Artifact isolation: install the BUILT artifact into a clean env and smoke THAT, which
    # is what a PyPI user gets, rather than the repo source tree. Granularity is per
    # (platform, arch, python, install_type); the vendor adapter fans out and this validates
    # ONE unit. Linux/macOS here; Windows is tasks.ps1.
    load_project_env
    cd "${PROJECT_ROOT}"

    # Validate facts from the engine (install types, package/import name, ssl).
    local out
    out="$("${PYTHON}" "${ENGINE}" validate-env)" || die "failed to resolve validate-env"
    # shellcheck disable=SC2086,SC2163  # intentional word-split of KEY=VALUE pairs
    export ${out}
    # Per-job fan-out: the adapter sets CBCI_INSTALL_TYPE to run ONE type per Jenkins
    # job; unset (local runs) -> all types from config.
    [[ -n "${CBCI_INSTALL_TYPE:-}" ]] && CBCI_VALIDATE_INSTALL_TYPES="${CBCI_INSTALL_TYPE}"
    # An index install goes by package name, so the config's install types would only repeat
    # one install; sdist from an index is opt-in through CBCI_INSTALL_TYPE alone.
    [[ -n "${CBCI_PACKAGING_INDEX:-}" && -z "${CBCI_INSTALL_TYPE:-}" ]] && CBCI_VALIDATE_INSTALL_TYPES="wheel"
    if [[ "${CBCI_VALIDATE_KV}" == "true" ]]; then
        CBCI_VALIDATE_CAVES_BIN="$(_validate_caves_bin)" || exit 1
        export CBCI_VALIDATE_CAVES_BIN
    fi

    local itype venvroot venv vpy
    IFS=',' read -ra _types <<<"${CBCI_VALIDATE_INSTALL_TYPES}"
    for itype in "${_types[@]}"; do
        log "validate: install_type=${itype} package=${CBCI_VALIDATE_PACKAGE} ssl=${CBCI_VALIDATE_SSL} index=${CBCI_PACKAGING_INDEX:-<local>}"
        venvroot="$(mktemp -d)"; venv="${venvroot}/venv"
        _make_clean_venv "${venv}"; vpy="${venv}/bin/python"
        _install_built_artifact "${vpy}" "${itype}"
        # The smoke sits in venvroot and runs from there, a SOURCE-FREE dir: the script's
        # own dir goes first on sys.path, and PROJECT_ROOT holds the SDK checkout, so
        # `import couchbase` from there would resolve to the (uncompiled) repo source
        # instead of the installed wheel -> ModuleNotFoundError on pycbc_core._core.
        "${PYTHON}" "${ENGINE}" validate-smoke > "${venvroot}/smoke.py" \
            || die "validate: failed to emit the smoke script"
        # -X faulthandler: names the frame when the extension faults instead of raising. The
        # teardown path is the one that needs it (couchbase's atexit hook leaves a console
        # logger sink to static teardown on purpose), where the process can die after the
        # last print.
        ( cd "${venvroot}" && "${vpy}" -X faulthandler smoke.py )
        rm -rf "${venvroot}"
        log "validate: ${itype} OK"
    done
    log "validate: all install types passed (${CBCI_VALIDATE_INSTALL_TYPES})"
}

# Build the artifact-isolation test tree from the repo source (engine.py test-setup:
# renamed API dirs + tests + conftest/pytest.ini/test_config.ini/requirements-test.txt).
# Prints ONLY the resolved tree root on stdout (callers log) so it is capture-safe. Needs
# the SDK checkout present under PROJECT_ROOT.
_build_test_tree() {
    local test_dir="$1" test_root
    # mkdir only. test_dir is the directory the tree is built INSIDE, and a caller is free
    # to point CBCI_TEST_DIR at a shared one (GHA builds into the workspace root so the tree
    # lands where the v1 script put it), so wiping it would take the checkout with it.
    # engine.py test-setup replaces its own tree, which is the only thing that needs
    # clearing.
    mkdir -p "${test_dir}"
    test_root="$(run_python "${ENGINE}" test-setup "${test_dir}" | tail -1)"
    [[ -d "${test_root}" ]] || die "test-setup did not produce a tree"
    printf '%s\n' "${test_root}"
}

# Standalone: build the test tree and leave it under CBCI_TEST_DIR (default .cbci_test).
# CI does not call this. Every fan-out test node gets the SDK checkout and builds its OWN
# tree inline via task_test. This exists for local use, so a dev can build once and reuse
# the tree across repeated `tasks.sh test` invocations.
task_test_setup() {
    load_project_env
    cd "${PROJECT_ROOT}"
    local test_dir test_root
    test_dir="${CBCI_TEST_DIR:-${PROJECT_ROOT}/.cbci_test}"
    test_root="$(_build_test_tree "${test_dir}")"
    log "test-setup: test tree ready at ${test_root}"
}

# Re-render ONLY tests/test_config.ini, into a test tree that already exists.
#
# This is the second half of a split that only a real cluster forces: the tree (and its
# first ini) is built once on one node and shipped to the test nodes as an artifact, but the
# cluster ENDPOINT is not known until the cluster has been allocated, which happens on the
# test node afterwards. So the ini is rendered twice, and the second render is this.
#
# Neutral on purpose, despite cbdinocluster being the thing that provisions the cluster on
# GHA: the renderer reads CBDC_CONNSTR (or the neutral CBCI_TEST_HOST_URL) from the
# environment and knows nothing about who set it, so Jenkins can use the same stage for a
# cbdyncluster endpoint.
task_test_config() {
    load_project_env
    cd "${PROJECT_ROOT}"
    local dir="${1:-}"
    [[ -n "${dir}" ]] || die "test-config: need the directory to write test_config.ini into"
    [[ -d "${dir}" ]] || die "test-config: not a directory: ${dir}"
    local written
    written="$("${PYTHON}" "${ENGINE}" test-config-ini "${dir}")" || die "failed to render test_config.ini"
    log "test-config: wrote ${written}"
}

task_test() {
    # Artifact isolation: run the tests against the INSTALLED artifact, not the repo
    # source. engine.py test-setup builds a test tree with the API dirs RENAMED
    # (couchbase->cb, ...) so `import couchbase` resolves to the installed wheel/sdist,
    # then pytest runs from that tree once per install_type.
    load_project_env
    cd "${PROJECT_ROOT}"

    local out
    out="$("${PYTHON}" "${ENGINE}" validate-env)" || die "failed to resolve validate-env"
    # shellcheck disable=SC2086,SC2163
    export ${out}
    [[ -n "${CBCI_INSTALL_TYPE:-}" ]] && CBCI_VALIDATE_INSTALL_TYPES="${CBCI_INSTALL_TYPE}"

    if [[ -n "${CBCI_JUNIT_DIR:-}" ]]; then
        mkdir -p "${CBCI_JUNIT_DIR}"
    fi

    # Artifact-isolation test tree. Prefer a PRE-BUILT tree staged here (a dev ran
    # task_test_setup by hand, or CBCI_TEST_DIR already points at one); otherwise build it
    # inline from the SDK checkout CI staged under PROJECT_ROOT. The tree does not depend on
    # platform/arch/python/install_type, so building it per node is cheap and cannot drift.
    # Detected by pytest.ini at a tree root under test_dir.
    local test_dir test_root="" _cand
    test_dir="${CBCI_TEST_DIR:-${PROJECT_ROOT}/.cbci_test}"
    for _cand in "${test_dir}"/*/; do
        [[ -f "${_cand}pytest.ini" ]] && { test_root="${_cand%/}"; break; }
    done
    if [[ -n "${test_root}" ]]; then
        log "test tree: reusing pre-built ${test_root}"
    else
        test_root="$(_build_test_tree "${test_dir}")"
        log "test tree: built ${test_root}"
    fi

    # Pytest invocations from ci-config (one per API). Each line is a full
    # `pytest -m '<markers>' <opts>` command (markers contain spaces -> read by line).
    #
    # CBCI_TEST_STAGE (unit|integration) selects the matching test.pytest.<stage> overrides.
    # Unset means the flat keys, which is what every project whose two runs share one pytest
    # invocation wants (PYCBC). A project that splits its suite by MARKER sets it, since the
    # marker is the only thing separating a unit run from an integration one there.
    local -a stage_arg=()
    [[ -n "${CBCI_TEST_STAGE:-}" ]] && stage_arg=(--stage "${CBCI_TEST_STAGE}")
    local -a cmds=()
    local line
    while IFS= read -r line; do
        [[ -n "${line}" ]] && cmds+=("${line}")
    done < <("${PYTHON}" "${ENGINE}" test-cmds "${stage_arg[@]+"${stage_arg[@]}"}")
    [[ ${#cmds[@]} -gt 0 ]] || die "test: no pytest commands configured"

    local itype venvroot venv vpy cmd rc
    IFS=',' read -ra _types <<<"${CBCI_VALIDATE_INSTALL_TYPES}"
    for itype in "${_types[@]}"; do
        log "test: install_type=${itype} package=${CBCI_VALIDATE_PACKAGE}"
        venvroot="$(mktemp -d)"; venv="${venvroot}/venv"
        _make_clean_venv "${venv}"; vpy="${venv}/bin/python"
        _install_built_artifact "${vpy}" "${itype}"
        # The checkout's test deps, as engine.py test-setup resolved them.
        "${vpy}" -m pip install -r "${test_root}/requirements-test.txt"

        # Run each unit/integration command FROM the test tree, with the venv's bin first on PATH so
        # the literal `pytest` is THIS venv's (and `import couchbase` -> the installed
        # artifact, since the tree has cb/ not couchbase/). `eval` honors the embedded
        # `-m '<markers>'` quoting; commands are CI-core config (trusted).
        rc=0
        (
            cd "${test_root}"
            export PATH="${venv}/bin:${PATH}"
            local cmd_rc=0
            local idx=1
            for cmd in "${cmds[@]}"; do
                local full_cmd="${cmd}"
                if [[ -n "${CBCI_JUNIT_DIR:-}" ]]; then
                    if [[ "${cmd}" == *"pytest"* || "${cmd}" == *"py.test"* ]]; then
                        local apiname=""
                        if [[ "${cmd}" == *"acouchbase"* ]]; then
                            apiname="acouchbase"
                        elif [[ "${cmd}" == *"txcouchbase"* ]]; then
                            apiname="txcouchbase"
                        elif [[ "${cmd}" == *"couchbase"* ]]; then
                            apiname="couchbase"
                        else
                            apiname="override-${idx}"
                        fi
                        full_cmd="${cmd} --junitxml=${CBCI_JUNIT_DIR}/junit-${apiname}.xml"
                        idx=$((idx + 1))
                    fi
                fi
                log "  run: ${full_cmd}"
                eval "${full_cmd}" || cmd_rc=$?
                if [[ ${cmd_rc} -ne 0 ]]; then
                    rc=${cmd_rc}
                fi
            done
            exit ${rc}
        ) || rc=$?
        rm -rf "${venvroot}"
        [[ "${rc}" -eq 0 ]] || die "test: ${itype} pytest failed (rc=${rc})"
        log "test: ${itype} OK"
    done
    log "test: all install types passed (${CBCI_VALIDATE_INSTALL_TYPES})"
}

# --- dispatch ----------------------------------------------------------------

task_docs() {
    load_project_env
    cd "${PROJECT_ROOT}"

    local py; py="$(_hook_python)"
    local wheel
    wheel="$(ls "${PROJECT_ROOT}"/wheelhouse/dist/*.whl 2>/dev/null | head -1 || true)"
    [[ -n "${wheel}" ]] || die "docs: no wheel found under wheelhouse/dist/ (build/unstash it first)"

    log "docs: unpacking wheel ${wheel}"
    local unpackdir
    unpackdir="$(mktemp -d)"
    "${py}" -m pip install -q wheel || true
    "${py}" -m wheel unpack "${wheel}" -d "${unpackdir}"

    local root pkg_dir
    root="$(find "${unpackdir}" -mindepth 1 -maxdepth 1 -type d | head -1)"

    if [[ "${CBCI_IS_PURE_PYTHON:-false}" == "true" ]]; then
        # Nothing to copy into the tree: autodoc imports pure-Python modules straight from
        # the checkout. Only _version.py is still needed (see below), so identify the top
        # package as the one that carries it.
        pkg_dir="$(cd "${root}" && find . -mindepth 2 -maxdepth 2 -name '_version.py' \
                    -exec dirname {} \; | head -1)"
        pkg_dir="${pkg_dir#./}"
        [[ -n "${pkg_dir}" ]] \
            || die "docs: no <package>/_version.py in ${wheel}; the wheel was built without a stamped version"
        log "docs: pure-python docs build, top package ${pkg_dir}"
    else
        local so_dir so_file so_path
        read -r so_dir so_file <<<"$(locate_core_so "${root}")"
        so_path="${so_dir}/${so_file}"
        [[ -n "${so_file}" && -f "${so_path}" ]] \
            || die "docs: could not locate the compiled extension in ${root}"

        # Copy extension to the source tree at the correct subdirectory path
        local rel_so_dir="${so_dir#"${root}"/}"
        local target_so_dir="${PROJECT_ROOT}/${rel_so_dir}"
        local target_so_path="${target_so_dir}/${so_file}"

        log "docs: copying extension ${so_path} -> ${target_so_path}"
        mkdir -p "${target_so_dir}"
        cp "${so_path}" "${target_so_path}"

        # The top package is the first segment of the extension's path, which covers every
        # compiled project (couchbase/protocol/classic/_pycbc_core, couchbase/logic/pycbc_core,
        # couchbase, couchbase_columnar/protocol).
        pkg_dir="${rel_so_dir%%/*}"
    fi

    # docs/conf.py calls <project>_version.py's get_version(), which reads
    # <top_package>/_version.py as TEXT (deliberately, so it never imports the package and
    # thus never loads the extension). That file is generated during the sdist build, so the
    # checkout unstashed here does not have it and sphinx dies in its config phase.
    # Take it from the wheel rather than regenerating it: the documented version is then the
    # version of the artifact being documented, by construction rather than by two
    # derivations agreeing, and the docs build needs neither a git tree nor CBCI_VERSION.
    local version_src
    version_src="${root}/${pkg_dir}/_version.py"
    [[ -f "${version_src}" ]] \
        || die "docs: ${pkg_dir}/_version.py is not in ${wheel}; the wheel was built without a stamped version"
    log "docs: version file from the wheel: $(grep -m1 __version__ "${version_src}")"
    mkdir -p "${PROJECT_ROOT}/${pkg_dir}"
    cp "${version_src}" "${PROJECT_ROOT}/${pkg_dir}/_version.py"

    # Autodoc IMPORTS the modules it documents, so a pure-Python client needs its runtime
    # deps present (httpx, anyio, ...) or the sphinx config phase dies on the first import.
    # The compiled projects get theirs via the copied extension plus their sphinx
    # requirements file, so this stays scoped to the pure-Python path.
    if [[ "${CBCI_IS_PURE_PYTHON:-false}" == "true" && -f "${PROJECT_ROOT}/requirements.txt" ]]; then
        log "docs: installing runtime dependencies (autodoc imports the package)"
        if [[ "${CBCI_USE_UV:-false}" == "true" ]]; then
            uv pip install -r requirements.txt
        else
            "${py}" -m pip install -r requirements.txt
        fi
    fi

    # The sphinx requirements FILENAME differs per repo (`sphinx_requirements.txt` in the
    # operational and columnar clients, `requirements-sphinx.txt` in Operational Insights),
    # so take whichever the checkout actually has rather than hardcoding one and failing on
    # the other. CBCI_SPHINX_REQUIREMENTS overrides for a repo that uses a third name.
    local sphinx_reqs="${CBCI_SPHINX_REQUIREMENTS:-}"
    if [[ -z "${sphinx_reqs}" ]]; then
        local candidate
        for candidate in sphinx_requirements.txt requirements-sphinx.txt; do
            if [[ -f "${PROJECT_ROOT}/${candidate}" ]]; then sphinx_reqs="${candidate}"; break; fi
        done
    fi
    [[ -n "${sphinx_reqs}" && -f "${PROJECT_ROOT}/${sphinx_reqs}" ]] \
        || die "docs: no sphinx requirements file (looked for sphinx_requirements.txt, requirements-sphinx.txt; override with CBCI_SPHINX_REQUIREMENTS)"

    local docs_env generator
    docs_env="$("${PYTHON}" "${ENGINE}" docs-env)" || die "failed to resolve docs-env"
    generator="${docs_env#CBCI_DOCS_GENERATOR=}"

    # docgen's requirements file pulls in the sphinx one and covers what the documented
    # modules import; nothing is added here beyond what the checkout declares.
    local reqs=(-r "${sphinx_reqs}")
    if [[ "${generator}" == "docgen" ]]; then
        reqs=(-r tools/docgen/tools_requirements.txt)
    fi
    log "docs: installing dependencies: ${reqs[*]}"
    if [[ "${CBCI_USE_UV:-false}" == "true" ]]; then
        uv pip install "${reqs[@]}"
    else
        "${py}" -m pip install "${reqs[@]}"
    fi

    mkdir -p sphinx
    if [[ "${generator}" == "docgen" ]]; then
        # HTML lands in sphinx/html, where the sphinx-build path puts it too.
        log "docs: building documentation with docgen (strict)"
        if [[ "${CBCI_USE_UV:-false}" == "true" ]]; then
            uv run python -m tools.docgen build --out ./sphinx || die "docs: docgen build failed"
        else
            "${py}" -m tools.docgen build --out ./sphinx || die "docs: docgen build failed"
        fi
    else
        log "docs: building documentation with sphinx"
        if [[ "${CBCI_USE_UV:-false}" == "true" ]]; then
            uv run sphinx-build -M html ./docs ./sphinx
        else
            sphinx-build -M html ./docs ./sphinx
        fi
    fi

    rm -rf "${unpackdir}"
    log "docs: build complete"
}

# Publish the built dist (dist/*.whl, dist/*.tar.gz) to PyPI or Test PyPI via twine.
# Reads CBCI_PACKAGING_INDEX (PYPI|TEST_PYPI, required; the same knob _install_built_artifact
# uses for index-install) and CBCI_VERSION (informational only here; twine reads it from the
# artifact filenames, not env). Credentials are twine's OWN env vars (TWINE_USERNAME/
# TWINE_PASSWORD), sourced by the adapter (Jenkins withCredentials, GHA secrets). This task
# never touches them directly, so it is identically callable from either vendor.
task_publish() {
    _publish_check
    if [[ "${CBCI_PUBLISH_DRY_RUN:-false}" == "true" ]]; then
        log "publish: CBCI_PUBLISH_DRY_RUN=true, check only, skipping upload"
        return 0
    fi

    local repo_url
    case "$(printf '%s' "${CBCI_PACKAGING_INDEX}" | tr '[:lower:]' '[:upper:]')" in
        PYPI)      repo_url="https://upload.pypi.org/legacy/" ;;
        TEST_PYPI) repo_url="https://test.pypi.org/legacy/" ;;
        *) die "publish: unknown CBCI_PACKAGING_INDEX: ${CBCI_PACKAGING_INDEX} (PYPI|TEST_PYPI)" ;;
    esac
    log "publish: uploading ${#PUBLISH_ARTIFACTS[@]} artifact(s) to ${CBCI_PACKAGING_INDEX} package=${CBCI_PUBLISH_PACKAGE}"
    "${PYTHON}" -m twine upload --repository-url "${repo_url}" "${PUBLISH_ARTIFACTS[@]}"
    log "publish: done (${CBCI_PACKAGING_INDEX})"
}

# Every check `publish` makes before it uploads, and nothing else: for an adapter whose
# upload is its own step (GHA trusted publishing), so the same bytes pass the same gate.
task_publish_check() {
    _publish_check
    log "publish-check: ${#PUBLISH_ARTIFACTS[@]} artifact(s) ready for ${CBCI_PACKAGING_INDEX}"
}

# Sets PUBLISH_ARTIFACTS and exports the publish-env facts.
_publish_check() {
    load_project_env
    cd "${PROJECT_ROOT}"

    local out
    out="$("${PYTHON}" "${ENGINE}" publish-env)" || die "failed to resolve publish-env"
    # shellcheck disable=SC2086,SC2163  # intentional word-split of KEY=VALUE pairs
    export ${out}

    [[ -n "${CBCI_PACKAGING_INDEX:-}" ]] || die "publish: CBCI_PACKAGING_INDEX must be set (PYPI|TEST_PYPI)"

    PUBLISH_ARTIFACTS=()
    while IFS= read -r -d '' f; do PUBLISH_ARTIFACTS+=("${f}"); done \
        < <(find "${PROJECT_ROOT}/dist" -maxdepth 1 \( -name '*.whl' -o -name '*.tar.gz' \) -print0 2>/dev/null | sort -z)
    [[ ${#PUBLISH_ARTIFACTS[@]} -gt 0 ]] || die "publish: no dist/*.whl or dist/*.tar.gz found under ${PROJECT_ROOT}/dist (copy/build them first)"

    # Re-check the exact bytes about to be uploaded, under the CURRENT policy, so a root
    # distrusted after the build was cut still stops the release.
    if [[ "${CBCI_IS_PURE_PYTHON:-false}" != "true" ]]; then
        _ca_bundle_check_wheels "${PROJECT_ROOT}/dist" "" publish
    fi

    "${PYTHON}" -m pip show twine >/dev/null 2>&1 || "${PYTHON}" -m pip install --upgrade twine
    log "publish: checking ${#PUBLISH_ARTIFACTS[@]} artifact(s): ${PUBLISH_ARTIFACTS[*]}"
    "${PYTHON}" -m twine check "${PUBLISH_ARTIFACTS[@]}"
}

# Block until every file under dist/ is listed on the simple index pip reads.
#
# PyPI can take a minute or more to list a release after twine returns, and until then
# `pip install <pkg>==<version>` reports that the version does not exist. Same inputs as
# `publish`; a no-op under CBCI_PUBLISH_DRY_RUN, since nothing was uploaded. The timeout is
# CBCI_PUBLISH_WAIT_SECS (default 900). Passing proves only that THIS host is served a
# fresh page; each verify cell still retries on its own (_pip_install_pinned_from_index).
task_wait_published() {
    load_project_env
    cd "${PROJECT_ROOT}"

    local out
    out="$("${PYTHON}" "${ENGINE}" publish-env)" || die "failed to resolve publish-env"
    # shellcheck disable=SC2086,SC2163  # intentional word-split of KEY=VALUE pairs
    export ${out}

    if [[ "${CBCI_PUBLISH_DRY_RUN:-false}" == "true" ]]; then
        log "wait-published: CBCI_PUBLISH_DRY_RUN=true, nothing was uploaded, skipping"
        return 0
    fi

    local index="${CBCI_PACKAGING_INDEX:-}" simple_url
    case "$(printf '%s' "${index}" | tr '[:lower:]' '[:upper:]')" in
        PYPI)      simple_url="https://pypi.org/simple" ;;
        TEST_PYPI) simple_url="https://test.pypi.org/simple" ;;
        *) die "wait-published: CBCI_PACKAGING_INDEX must be PYPI or TEST_PYPI (got '${index}')" ;;
    esac

    local -a files=()
    while IFS= read -r -d '' f; do files+=("$(basename "${f}")"); done \
        < <(find "${PROJECT_ROOT}/dist" -maxdepth 1 \( -name '*.whl' -o -name '*.tar.gz' \) -print0 2>/dev/null | sort -z)
    [[ ${#files[@]} -gt 0 ]] || die "wait-published: no dist/*.whl or dist/*.tar.gz under ${PROJECT_ROOT}/dist"

    log "wait-published: waiting for ${#files[@]} file(s) of ${CBCI_PUBLISH_PACKAGE} on ${simple_url}"
    "${PYTHON}" - "${simple_url}" "${CBCI_PUBLISH_PACKAGE}" "${CBCI_PUBLISH_WAIT_SECS:-900}" "${files[@]}" <<'PY'
import json, re, sys, time, urllib.error, urllib.request

simple_url, package, timeout = sys.argv[1], sys.argv[2], int(sys.argv[3])
pending = set(sys.argv[4:])
# PEP 503 name normalization, which is the path the index serves the project at.
url = f"{simple_url}/{re.sub(r'[-_.]+', '-', package).lower()}/"
interval, start = 20, time.monotonic()

def log(msg):
    print(f"[{time.strftime('%Y-%m-%dT%H:%M:%S%z')}] [tasks] wait-published: {msg}", flush=True)

while True:
    # pip's own Accept and revalidation headers: the CDN keys its cache on Accept, so any
    # other value can be served a different copy than the one pip gets.
    req = urllib.request.Request(url, headers={
        "Accept": "application/vnd.pypi.simple.v1+json, "
                  "application/vnd.pypi.simple.v1+html; q=0.1, text/html; q=0.01",
        "Cache-Control": "max-age=0",
    })
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            body = resp.read().decode("utf-8")
            if "json" in resp.headers.get("Content-Type", ""):
                listed = {f["filename"] for f in json.loads(body).get("files", [])}
            else:
                listed = set(re.findall(r'<a [^>]*>([^<]+)</a>', body))
        for name in sorted(pending & listed):
            log(f"{name} is listed")
        pending -= listed
    except (urllib.error.URLError, OSError, ValueError) as err:
        log(f"fetching {url} failed: {err}")
    elapsed = int(time.monotonic() - start)
    if not pending:
        log(f"all files listed on {url} after {elapsed}s")
        sys.exit(0)
    if elapsed >= timeout:
        print(f"[tasks] ERROR: wait-published: not listed after {timeout}s: {' '.join(sorted(pending))}",
              file=sys.stderr)
        sys.exit(1)
    log(f"{len(pending)} file(s) not listed yet, {elapsed}s elapsed")
    time.sleep(interval)
PY
}

# --- dispatch ----------------------------------------------------------------

main() {
    local stage="${1:-}"
    [[ -n "${stage}" ]] || die "usage: tasks.sh <stage> [args...]"

    # Optional artifact log (CBCI_LOG_FILE): tee this stage's whole run to a file the vendor
    # CI uploads as an artifact, so it survives console truncation and can be attached to a
    # bug report or diffed across runs. Verbose-to-console (CBCI_BUILD_VERBOSITY) stays
    # primary; this is the durable copy. Re-exec through tee once, guarded against
    # recursion. Skip the in-container hooks (_wheel_*): they run where CBCI_LOG_FILE is not
    # set and must not tee.
    if [[ -n "${CBCI_LOG_FILE:-}" && -z "${CBCI_LOG_TEEING:-}" && "${stage}" != _* ]]; then
        mkdir -p "$(dirname "${CBCI_LOG_FILE}")"
        CBCI_LOG_TEEING=1 bash "${BASH_SOURCE[0]}" "$@" 2>&1 | tee "${CBCI_LOG_FILE}"
        exit "${PIPESTATUS[0]}"
    fi

    shift || true
    case "${stage}" in
        display-info|display_info) task_display_info "$@" ;;
        lint)                      task_lint "$@" ;;
        sdist)                     task_sdist "$@" ;;
        image)                     task_image "$@" ;;
        wheel)                     task_wheel "$@" ;;
        wheel-native)              task_wheel_native "$@" ;;
        validate)                  task_validate "$@" ;;
        test-setup)                task_test_setup "$@" ;;
        test-config)               task_test_config "$@" ;;
        test)                      task_test "$@" ;;
        docs)                      task_docs "$@" ;;
        publish)                   task_publish "$@" ;;
        publish-check)             task_publish_check "$@" ;;
        wait-published)            task_wait_published "$@" ;;
        build-info-pack)           task_build_info_pack "$@" ;;
        # internal cibuildwheel hooks (invoked by cibuildwheel, not the pipeline)
        _wheel_before_all)         task__wheel_before_all "$@" ;;
        _wheel_repair)             task__wheel_repair "$@" ;;
        *) die "unknown stage: ${stage}" ;;
    esac
}

main "$@"
