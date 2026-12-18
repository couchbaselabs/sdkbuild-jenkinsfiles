#!/usr/bin/env node
// gha.mjs - the GitHub Actions ADAPTER for the Couchbase Node.js SDK (couchnode) CI-core.
//
// The GHA counterpart of jenkins.mjs. Translates the vendor-NEUTRAL plan from `engine.mjs`
// into the shapes a workflow can consume, attaching the ONE deployment-specific thing the
// core deliberately does not know: runner images (../CONVENTIONS.md). engine.mjs must NEVER
// import this module.
//
// `runs-on` and `strategy.matrix` are evaluated before any step runs, so the fan-out has to
// arrive as data: a `plan` job runs this once, publishes one JSON blob as a job output, and
// every later job reads its own slice of it:
//
//     stage_matrices=$(node gha.mjs matrices)     # -> $GITHUB_OUTPUT
//     matrix: ${{ fromJson(needs.plan.outputs.stage_matrices).build_prebuild }}
//
// Everything that is WORK rather than plan goes to `./tasks.sh <stage>`. This file shapes
// jobs; it never runs a build or a test.
//
// Unlike Jenkins, there are no distro-labeled agents. Every Linux runner is a new distro, so
// linux and alpine prebuilds compile inside a container (`tasks.sh image` +
// `tasks.sh prebuild-container`), which is what keeps the binary on the glibc floor (2.17 on
// x64, 2.26 on arm64; the core checks it after the build).
// macOS and Windows build on the runner. Validate and test never compile a prebuild, so they
// run on the runner with the cell's Node. The exception is alpine validate: setup-node has
// no musl Node, so those cells run `tasks.sh validate-container` (node:<version>-alpine).
// Alpine test cells have no container path yet.
//
// Electron is not built here yet: its units are dropped with a note on stderr.
//
// CLI:
//     node gha.mjs matrices                   # emit the stage_matrices JSON the workflows consume
//     node gha.mjs validate-input <workflow>  # gate one workflow's dispatch inputs

import { parseArgs } from 'node:util';
import { fileURLToPath } from 'node:url';
import * as engine from './engine.mjs';

// --- Runner images: the ONE deployment-specific thing ------------------------

// Abstract (platform, arch) -> GitHub-hosted runner image. alpine has no runner of its own:
// it runs on the linux runner of its arch, inside a container.
const GHA_RUNNERS = {
  'linux:x64': 'ubuntu-24.04',
  'linux:arm64': 'ubuntu-24.04-arm',
  'macos:x64': 'macos-15-intel',
  'macos:arm64': 'macos-15',
  'windows:x64': 'windows-2022',
};

// Consumer overrides. The job that runs this needs a runner before it can be told which one
// to use, so a workflow carries at least one label in its own `env:`. The env var WINS
// wherever it is set, so that copy is the one that runs instead of silently diverging.
const RUNNER_ENV = {
  'linux:x64': 'CBCI_DEFAULT_LINUX_X64_PLATFORM',
  'linux:arm64': 'CBCI_DEFAULT_LINUX_ARM64_PLATFORM',
  'macos:x64': 'CBCI_DEFAULT_MACOS_X64_PLATFORM',
  'macos:arm64': 'CBCI_DEFAULT_MACOS_ARM64_PLATFORM',
  'windows:x64': 'CBCI_DEFAULT_WINDOWS_PLATFORM',
};

// The newest Node major each container family can run. x64 builds on manylinux2014 (glibc
// 2.17), and official Node 18+ needs glibc 2.28, so the build driver there stops at 16. arm64
// builds on manylinux_2_28, which could run newer, but keeps the same driver so both arches
// build alike. The alpine image is node:<version>-alpine, which exists for every version.
const CONTAINER_NODE_MAX = { manylinux: 16 };

// Hosted macOS runners are scarce. Validate there is a smoke check on the lowest and highest
// Node of each (platform, arch, install_type) group; test cells keep every version and
// builds are never trimmed.
const SMOKE_VALIDATE_PLATFORMS = new Set(['macos']);

// Thrown rather than exiting, so a caller (and the tests) can see the reason; main() turns
// it into exit 1.
function fail(msg) {
  throw new Error(msg);
}

/** The runner for one abstract cell: consumer env override, else the table. An unmapped
 * cell is fatal: the config's support matrix is what this SDK claims, so a cell with no
 * runner would silently drop a platform. */
export function runner(platform, arch) {
  const key = `${platform === 'alpine' ? 'linux' : platform}:${arch}`;
  const override = process.env[RUNNER_ENV[key] || ''];
  if (override) return override;
  const label = GHA_RUNNERS[key];
  if (!label) {
    fail(`no GitHub runner mapped for platform=${platform} arch=${arch}. Drop it from the `
      + 'ci-config support matrix or add it to GHA_RUNNERS in gha.mjs.');
  }
  return label;
}

const nodeMajor = (v) => parseInt(String(v).split('.')[0], 10);

function compareVersions(a, b) {
  const pa = String(a).split('.').map((n) => parseInt(n, 10) || 0);
  const pb = String(b).split('.').map((n) => parseInt(n, 10) || 0);
  for (let i = 0; i < 3; i += 1) {
    if ((pa[i] || 0) !== (pb[i] || 0)) return (pa[i] || 0) - (pb[i] || 0);
  }
  return 0;
}

/** The Node a build runs cmake-js under, which is also the version it builds against.
 * build.node_version is a FLOOR (N-API makes the binary load on every newer Node); with
 * none set, the oldest version validated or tested. */
function buildDriverNode(cfg) {
  const configured = cfg.raw.build?.node_version;
  if (configured) return String(configured);
  const inPlay = [...engine.validateNodeVersions(cfg), ...engine.testNodeVersions(cfg)];
  const oldest = [...new Set(inPlay)].sort(compareVersions)[0];
  if (!oldest) fail('no build.node_version and no validate or test Node version to fall back on');
  return oldest;
}

const prebuildArtifact = (platform, arch) => `prebuild-${platform}-${arch}-node`;

/** One build_prebuild cell. `container` says whether the workflow builds it through
 * `tasks.sh image` + `prebuild-container` or runs `tasks.sh prebuild` on the runner. */
function buildCell(unit, driver) {
  const { platform, arch, libc } = unit;
  const container = platform === 'linux' || platform === 'alpine';
  const max = CONTAINER_NODE_MAX[libc];
  if (container && max !== undefined && nodeMajor(driver) > max) {
    fail(`build driver Node ${driver} cannot run in the ${libc} build container (Node <= ${max}); `
      + 'set build.node_version (BUILD_NODE_VERSION) to one it can run');
  }
  const cell = { os: runner(platform, arch), platform, arch };
  if (libc) cell.libc = libc;
  Object.assign(cell, {
    runtime: 'node',
    node_version: driver,
    container,
    artifact: prebuildArtifact(platform, arch),
  });
  return cell;
}

/** One validate/test cell: the neutral unit plus its runner and, for an install from a
 * prebuild, the build cell's artifact. */
function checkCell(unit, builds) {
  const { platform, arch } = unit;
  const cell = { os: runner(platform, arch) };
  for (const k of ['platform', 'arch', 'libc', 'runtime', 'version', 'install_type']) {
    if (k in unit) cell[k] = unit[k];
  }
  if (unit.install_type === 'prebuild') {
    const artifact = prebuildArtifact(platform, arch);
    if (!builds.has(artifact)) fail(`cell ${JSON.stringify(cell)} has no build cell producing its prebuild`);
    cell.prebuild_artifact = artifact;
  }
  return cell;
}

/** Drop the middle Node versions from validate cells on SMOKE_VALIDATE_PLATFORMS. */
function smokeValidate(cells) {
  const groupKey = (c) => [c.platform, c.arch, c.libc || '', c.install_type].join(':');
  const groups = new Map();
  for (const c of cells) {
    if (!SMOKE_VALIDATE_PLATFORMS.has(c.platform)) continue;
    const k = groupKey(c);
    if (!groups.has(k)) groups.set(k, []);
    groups.get(k).push(c.version);
  }
  const keep = new Map();
  for (const [k, versions] of groups) {
    const sorted = [...versions].sort(compareVersions);
    keep.set(k, new Set([sorted[0], sorted[sorted.length - 1]]));
  }
  return cells.filter((c) => !keep.has(groupKey(c)) || keep.get(groupKey(c)).has(c.version));
}

const nodeOnly = (units, stage) => units.filter((u) => {
  if (u.runtime === 'node') return true;
  process.stderr.write(`[gha] ${stage}: skipping ${u.runtime} unit ${u.platform}/${u.arch} (not built on GHA yet)\n`);
  return false;
});

/** The stage_matrices blob: build_prebuild, validate and test, each an `include` list with
 * a has_* flag (an empty matrix is a workflow error). */
export function matrices(configPath = null) {
  const cfg = engine.loadConfig(configPath);
  const ssl = String(cfg.raw.build?.ssl || 'boringssl').toLowerCase();
  if (ssl !== 'boringssl') fail(`build.ssl=${ssl}: gha.mjs builds boringssl only`);

  const plan = engine.buildPlan(cfg);
  const driver = buildDriverNode(cfg);
  const builds = nodeOnly(plan.build.units, 'build').map((u) => buildCell(u, driver));
  const artifacts = new Set(builds.map((c) => c.artifact));
  const validate = smokeValidate(nodeOnly(plan.validate.units, 'validate').map((u) => checkCell(u, artifacts)))
    .map((c) => ({ ...c, container: c.platform === 'alpine' }));
  const test = nodeOnly(plan.test_unit.units, 'test').map((u) => checkCell(u, artifacts));

  return {
    build_prebuild: { include: builds, has_build_prebuild: builds.length > 0 },
    validate: { include: validate, has_validate: validate.length > 0 },
    test: { include: test, has_test: test.length > 0 },
  };
}

// --- Dispatch inputs ---------------------------------------------------------

// Workflows that can build a release. A release run publishes an exact version from an exact
// commit, so both are required; any other run takes the HEAD it was given.
const RELEASE_WORKFLOWS = new Set(['build_prebuilds', 'publish']);
const SHA_RE = /^[0-9a-f]{40}$/;
// Same rule as tasks.sh's version stamp, checked here so a bad value fails before the build.
const VERSION_RE = /^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$/;

/** Gate one workflow's dispatch inputs (CBCI_IS_RELEASE, CBCI_SHA, CBCI_VERSION) before
 * anything else runs. `engine.mjs validate-config` gates the config; this gates the request. */
export function validateInput(workflow) {
  if (!RELEASE_WORKFLOWS.has(workflow)) {
    fail(`invalid workflow: ${workflow} (known: ${[...RELEASE_WORKFLOWS].join(', ')})`);
  }
  const isRelease = (process.env.CBCI_IS_RELEASE || '').toLowerCase() === 'true';
  const sha = process.env.CBCI_SHA || '';
  const version = process.env.CBCI_VERSION || '';
  if (isRelease) {
    if (!sha) fail('a release must provide a SHA (CBCI_SHA)');
    if (!version) fail('a release must provide a version (CBCI_VERSION)');
  }
  if (sha && !SHA_RE.test(sha)) fail(`invalid SHA: ${sha} (want 40 lowercase hex characters)`);
  if (version && !VERSION_RE.test(version)) {
    fail(`invalid version: ${version} (want MAJOR.MINOR.PATCH[-prerelease], no leading 'v')`);
  }
  return `input OK: workflow=${workflow} is_release=${isRelease} version=${version || '<package.json>'}`;
}

function usage() {
  return 'usage: node gha.mjs matrices [--config PATH] | validate-input <workflow>';
}

export function main(argv = process.argv.slice(2)) {
  const { values, positionals } = parseArgs({
    args: argv,
    allowPositionals: true,
    options: { config: { type: 'string' } },
  });
  const [cmd] = positionals;
  try {
    switch (cmd) {
      case 'matrices':
        process.stdout.write(`${JSON.stringify(matrices(values.config || null))}\n`);
        return 0;
      case 'validate-input':
        if (!positionals[1]) {
          process.stderr.write(`${usage()}\n`);
          return 2;
        }
        process.stdout.write(`${validateInput(positionals[1])}\n`);
        return 0;
      default:
        process.stderr.write(`${usage()}\n`);
        return 2;
    }
  } catch (e) {
    process.stderr.write(`ERROR: ${e.message}\n`);
    return 1;
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  process.exit(main());
}
