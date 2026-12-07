'use strict';

// Release jobs only handle bytes. Never execute the downloaded installer or gems.
const fs = require('node:fs');
const path = require('node:path');
const zlib = require('node:zlib');

const FILES = ['installer-provenance.json', 'Ruby4Lich5.exe', 'gem-build-metadata.json', 'resolution-lock.json'];
const {HEX, SHA, DOCUMENT_LIMIT, BINARY_LIMIT, ARCHIVE_LIMIT, digest, canonical, oneAsset, downloadBytes, boundedBody, withSignal} = require('./release-common.cjs');
const VERSION = /^\d{3}\.\d{3}\.\d{3}$/;
const ARTIFACT_DOCUMENT_LIMIT = 10 * 1024 * 1024;
// A child workflow run started by the coordinator's built-in token. GitHub
// records both its actor and triggering actor as this bot account.
const COORDINATOR_BOT = 'github-actions[bot]';
const COORDINATOR = '.github/workflows/release-installer.yml';
// InstallerRelease#dispatch names each child run r4l5-release-<run>-<attempt>-<phase>.
const RELEASE_REQUEST = /^r4l5-release-([1-9][0-9]{0,18})-1-(factory|inspect|promote|installer)$/;
// The coordinator dispatches each phase to exactly one child workflow.
const CHILD_PHASES = {
  '.github/workflows/ruby4-bundled-gems-suite.yml': inputs => 'factory',
  '.github/workflows/promote-gem-candidate.yml': inputs => inputs.mode,
  '.github/workflows/build-ruby4lich5-installer.yaml': inputs => 'installer'
};
// What the coordinator chose for its factory build, uploaded as the
// factory-request artifact before the factory is dispatched.
const FACTORY_REQUEST = 'factory-request.json';
const CANDIDATE_TAG = /^R4L5-gem-bundle-x64-mingw-ucrt-candidate-[1-9][0-9]*-[1-9][0-9]*$/;
// Every ruby4-bundled-gems-suite.yml input. The coordinator sends only
// lich5-commit, publish and accepted-candidate-tag; the rest must be absent
// or at the value the coordinator's dispatch leaves them. An input not listed
// here (a new one added to the workflow later) is refused until it is.
const FACTORY_INPUTS = {
  'release-request': () => true,
  'lich5-commit': () => true,
  'accepted-candidate-tag': () => true,
  publish: value => value === 'true',
  'ruby-installer-version': value => value === undefined || value === '',
  'ruby-gnome-version': value => value === undefined || value === '',
  'runtime-gems': value => value === undefined || value === '',
  'version-overrides': value => value === undefined || value === '{}',
  'diagnostic-mkmf-logs': value => value === undefined || value === 'false',
  platform: value => value === undefined || value === 'x64-mingw-ucrt',
  genesis: value => value === undefined || value === 'false'
};
function requireValue(condition, message) {
  if (!condition) throw new Error(message);
}
function json(bytes) {
  return JSON.parse(Buffer.from(bytes).toString('utf8').replace(/^\uFEFF/, ''));
}

/**
 * Read one named document from a small ZIP archive in memory, without an
 * external unzip (Windows runners have none) and without writing any entry to
 * disk. Refuses ZIP64, encryption, unknown methods, duplicate names and
 * anything whose declared and actual sizes disagree.
 */
function zipEntry(archive, filename, maxBytes = ARTIFACT_DOCUMENT_LIMIT) {
  const bytes = Buffer.from(archive);
  const bounded = (offset, length) => {
    requireValue(Number.isSafeInteger(offset) && offset >= 0 && offset + length <= bytes.length, 'Invalid ZIP archive structure');
    return offset;
  };
  let end = -1;
  for (let at = bytes.length - 22; at >= Math.max(0, bytes.length - 22 - 0xffff); at--) {
    if (bytes.readUInt32LE(at) === 0x06054b50) { end = at; break; }
  }
  requireValue(end >= 0, 'Artifact archive has no ZIP directory');
  const count = bytes.readUInt16LE(end + 10);
  let at = bytes.readUInt32LE(end + 16);
  requireValue(count !== 0xffff && at !== 0xffffffff, 'ZIP64 artifact archives are not supported');
  const matches = [];
  for (let index = 0; index < count; index++) {
    bounded(at, 46);
    requireValue(bytes.readUInt32LE(at) === 0x02014b50, 'Invalid ZIP archive structure');
    const nameLength = bytes.readUInt16LE(at + 28);
    const length = 46 + nameLength + bytes.readUInt16LE(at + 30) + bytes.readUInt16LE(at + 32);
    bounded(at, length);
    const name = bytes.subarray(at + 46, at + 46 + nameLength).toString('utf8');
    if (name === filename) {
      matches.push({flags: bytes.readUInt16LE(at + 8), method: bytes.readUInt16LE(at + 10),
        compressed: bytes.readUInt32LE(at + 20), size: bytes.readUInt32LE(at + 24), offset: bytes.readUInt32LE(at + 42)});
    }
    at += length;
  }
  requireValue(matches.length === 1, 'Missing or duplicate artifact document');
  const entry = matches[0];
  requireValue((entry.flags & 1) === 0 && [entry.compressed, entry.size, entry.offset].every(value => value !== 0xffffffff),
    'Encrypted or ZIP64 artifact documents are not supported');
  requireValue(entry.size <= maxBytes, 'Artifact document exceeds size limit');
  bounded(entry.offset, 30);
  requireValue(bytes.readUInt32LE(entry.offset) === 0x04034b50, 'Invalid ZIP archive structure');
  const start = entry.offset + 30 + bytes.readUInt16LE(entry.offset + 26) + bytes.readUInt16LE(entry.offset + 28);
  const data = bytes.subarray(bounded(start, entry.compressed), start + entry.compressed);
  let output;
  if (entry.method === 0) output = Buffer.from(data);
  else if (entry.method === 8) output = zlib.inflateRawSync(data, {maxOutputLength: maxBytes});
  else throw new Error('Unsupported ZIP compression method');
  requireValue(output.length === entry.size, 'Artifact document size differs from its ZIP directory');
  return output;
}

class InstallerRelease {
  /** Construct clients; injected transport and clock allow offline state-machine tests. */
  constructor({github, context, core, sleep, download, now = Date.now}) {
    this.github = github;
    this.context = Object.assign(Object.create(context), {
      runAttempt: Number(context.runAttempt || process.env.GITHUB_RUN_ATTEMPT)
    });
    this.core = core;
    this.repo = context.repo;
    this.sleep = sleep || (ms => new Promise(resolve => setTimeout(resolve, ms)));
    this.download = download || downloadBytes;
    this.now = now;
    this.operationDeadline = Infinity;
  }

  /** Require current administrator permission using repository metadata reads. */
  async admin(username) {
    const {data} = await this.read(signal => this.github.rest.repos.getCollaboratorPermissionLevel({...this.repo, username, request: {signal}}));
    requireValue(data.permission === 'admin', `${username} must be a repository administrator`);
  }

  /** Verify explicit administrator reviewer rules without creating or editing settings. */
  async environment(name) {
    const {data} = await this.read(signal => this.github.rest.repos.getEnvironment({...this.repo, environment_name: name, request: {signal}}));
    const rules = (data.protection_rules || []).filter(rule => rule.type === 'required_reviewers');
    requireValue(rules.length === 1 && rules[0].reviewers?.length > 0, `${name} requires configured administrator reviewers`);
    for (const entry of rules[0].reviewers) {
      requireValue(entry.type === 'User' && entry.reviewer?.login, `${name} must name administrator users explicitly`);
      await this.admin(entry.reviewer.login);
    }
    return data;
  }

  /**
   * Require a recorded approval for this exact environment in the initiating
   * run, or in the named coordinator run when a child checks its dispatcher.
   */
  async approval(name, {runId = this.context.runId, runAttempt = this.context.runAttempt} = {}) {
    requireValue(runAttempt === 1, 'Start a fresh release request instead of rerunning an approval job');
    const environment = await this.environment(name);
    const {data} = await this.read(signal => this.github.rest.actions.getReviewsForRun({...this.repo, run_id: runId, request: {signal}}));
    const approvals = data.filter(review => review.state === 'approved' &&
      review.environments?.some(item => item.id === environment.id));
    requireValue(approvals.length > 0, `No explicit approval recorded for ${name}`);
    for (const review of approvals) await this.admin(review.user.login);
  }

  /**
   * The check every release workflow job runs first (require-admin-dispatch).
   *
   * A manual dispatch is accepted as before: a workflow_dispatch whose actor
   * and rerun actor are both repository administrators. The release-request
   * input is then only a label.
   *
   * A dispatch by the built-in token's bot is accepted only from the release
   * coordinator: see coordinatorDispatch. Any mix of bot and person (for
   * example an administrator re-running a coordinator-started child) is
   * refused; start a fresh release request instead.
   */
  async authorizeDispatch({defaultBranchOnly = false, workflowRef = '', triggeringActor = ''} = {}) {
    requireValue(this.context.eventName === 'workflow_dispatch', 'Only an administrator manual dispatch is accepted.');
    const branch = this.context.payload.repository.default_branch;
    if (defaultBranchOnly) requireValue(branch && this.context.ref === `refs/heads/${branch}`, 'Production operations require the default branch.');
    const actors = new Set([this.context.actor, triggeringActor || this.context.actor]);
    if (actors.size === 1 && actors.has(COORDINATOR_BOT)) return this.coordinatorDispatch(workflowRef);
    requireValue(!actors.has(COORDINATOR_BOT), 'A coordinator-started run cannot be re-run by hand; start a fresh release request.');
    for (const username of actors) {
      const {data} = await this.read(signal => this.github.rest.repos.getCollaboratorPermissionLevel({...this.repo, username, request: {signal}}));
      requireValue(data.permission === 'admin', 'Both dispatch and rerun actors must be repository administrators.');
    }
    return {kind: 'manual'};
  }

  /**
   * Accept a bot-token dispatch only when its release-request names the
   * release coordinator run that is dispatching it right now: this
   * repository's release-installer.yml, dispatched by hand from the default
   * branch by an administrator, on its first attempt, still in progress, at
   * this run's exact commit. The request's phase must be the one the
   * coordinator sends to this workflow.
   *
   * Promote and installer phases are also bound to what the coordinator's
   * administrators approved: promote needs the coordinator run's recorded
   * r4l5-recovery-promotion approval, and both must carry exactly the
   * candidate, digests and installer version in the coordinator's own
   * release-request artifact.
   *
   * The factory phase is bound the same way: every input must be the
   * coordinator's (factoryInputs), with lich5-commit and
   * accepted-candidate-tag taken from its factory-request artifact.
   *
   * Known limit: GitHub does not tell a run which run dispatched it. Any
   * workflow in this repository whose token has actions: write, on any
   * branch, could dispatch a child from the default branch naming an
   * in-flight coordinator run. Everything that child runs is the default
   * branch's code, with inputs bound as above. What it can reach: an extra
   * read-only inspection (of a candidate tag it chooses); an extra factory
   * build, and candidate prerelease, from exactly the lich5-commit and reuse
   * tag the coordinator's administrator chose; or a replay of the promotion
   * or installer draft the coordinator's administrators already approved.
   * A replay that runs first makes the coordinator's own child fail instead:
   * the bytes are still the approved ones, so it only stops the release.
   */
  async coordinatorDispatch(workflowRef) {
    const inputs = this.context.payload.inputs || {};
    const request = String(inputs['release-request'] || '');
    const match = RELEASE_REQUEST.exec(request);
    requireValue(match, 'A bot dispatch is accepted only with a release coordinator release-request.');
    const [, id, phase] = match;
    const runId = Number(id);
    requireValue(Number.isSafeInteger(runId), 'A bot dispatch is accepted only with a release coordinator release-request.');
    const prefix = `${this.repo.owner}/${this.repo.repo}/`;
    const ref = String(workflowRef);
    const at = ref.lastIndexOf('@');
    const workflow = ref.startsWith(prefix) && at > prefix.length ? ref.slice(prefix.length, at) : '';
    const branch = this.context.payload.repository.default_branch;
    requireValue(CHILD_PHASES[workflow] && CHILD_PHASES[workflow](inputs) === phase,
      `Release request phase ${phase} is not dispatched to this workflow.`);
    requireValue(branch && this.context.ref === `refs/heads/${branch}` && ref.slice(at + 1) === this.context.ref,
      'A coordinator-started run must run the default branch.');
    requireValue(this.context.runAttempt === 1, 'A coordinator-started run cannot be re-run; start a fresh release request.');
    const {data: run} = await this.read(signal => this.github.rest.actions.getWorkflowRun({...this.repo, run_id: runId, request: {signal}}));
    requireValue(run.id === runId && run.repository?.full_name === `${this.repo.owner}/${this.repo.repo}` &&
      run.head_repository?.full_name === run.repository.full_name && run.path === COORDINATOR &&
      run.head_branch === branch && run.event === 'workflow_dispatch' && run.run_attempt === 1 &&
      run.status === 'in_progress' && run.head_sha === this.context.sha,
    'Release request does not name an in-progress first-attempt coordinator run at this commit.');
    for (const username of new Set([run.actor?.login, run.triggering_actor?.login || run.actor?.login])) {
      requireValue(username && username !== COORDINATOR_BOT, 'The release coordinator must be dispatched by an administrator.');
      await this.admin(username);
    }
    if (phase === 'inspect') {
      requireValue(!inputs.platform || inputs.platform === 'x64-mingw-ucrt', 'The release coordinator releases only x64-mingw-ucrt.');
      requireValue(String(inputs.genesis ?? 'false') === 'false', 'The release coordinator never runs genesis.');
      return {kind: 'coordinator', runId, phase};
    }
    if (phase === 'factory') {
      await this.factoryInputs(inputs, run);
      return {kind: 'coordinator', runId, phase};
    }
    if (phase === 'promote') await this.approval('r4l5-recovery-promotion', {runId, runAttempt: run.run_attempt});
    const approved = json(await this.artifactFile(run, 'release-request', 'release-request.json'));
    requireValue(approved.schema === 1 && approved.source_sha === this.context.sha, 'Coordinator release request differs from this commit.');
    const expected = phase === 'promote' ?
      {mode: 'promote', 'candidate-tag': approved.tag, 'candidate-sha256': approved.plan?.candidate_sha256,
        'live-sha256': approved.plan?.live_sha256, 'change-sha256': approved.plan?.change_sha256, platform: 'x64-mingw-ucrt', genesis: 'false'} :
      {'gem-source': 'accepted-candidate', 'gem-candidate-tag': approved.tag, 'installer-version': approved.installer_version, platform: 'x64-mingw-ucrt'};
    for (const [key, value] of Object.entries(expected)) {
      const actual = inputs[key] === undefined && ['platform', 'genesis'].includes(key) ? value : String(inputs[key]);
      requireValue(typeof value === 'string' && actual === value, `Input ${key} differs from the coordinator's approved release request.`);
    }
    return {kind: 'coordinator', runId, phase};
  }

  /**
   * A factory build publishes a candidate from its inputs, so every input
   * must be what the coordinator sent: lich5-commit and accepted-candidate-tag
   * exactly as in the coordinator run's factory-request artifact, publish
   * true, and every other input absent or at its default.
   */
  async factoryInputs(inputs, run) {
    for (const [key, value] of Object.entries(inputs)) {
      const allowed = FACTORY_INPUTS[key];
      const text = value === undefined || value === null ? undefined : String(value);
      requireValue(allowed && allowed(text), `Input ${key} is not one the release coordinator sends to the factory.`);
    }
    requireValue(String(inputs.publish ?? '') === 'true', 'Input publish is not one the release coordinator sends to the factory.');
    const recorded = json(await this.artifactFile(run, 'factory-request', FACTORY_REQUEST));
    requireValue(recorded && recorded.schema === 1 && recorded.source_sha === this.context.sha, 'Coordinator factory request differs from this commit.');
    const request = this.factoryRequestFor(recorded);
    for (const key of ['lich5-commit', 'accepted-candidate-tag']) {
      requireValue(String(inputs[key] ?? '') === request[key], `Input ${key} differs from the coordinator's factory request.`);
    }
  }

  /**
   * The factory request for coordinator inputs (or a request read back),
   * validated: a full Lich SHA and a blank or x64 accepted candidate tag. The
   * file the coordinator uploads and the dispatch it then sends both come
   * from this, so they cannot differ.
   */
  factoryRequestFor(inputs) {
    requireValue(inputs && typeof inputs === 'object' && SHA.test(inputs['lich5-commit']), 'Supply a full Lich SHA');
    const reuse = inputs['accepted-candidate-tag'] ?? '';
    requireValue(reuse === '' || CANDIDATE_TAG.test(reuse), 'accepted-candidate-tag must be blank or an x64 candidate tag');
    const sourceSha = inputs.source_sha ?? this.context.sha;
    requireValue(inputs.schema === undefined || inputs.schema === 1, 'Unsupported factory request schema');
    return {schema: 1, source_sha: sourceSha, 'lich5-commit': inputs['lich5-commit'], 'accepted-candidate-tag': reuse};
  }

  /**
   * Coordinator step before prepare(): record what the factory build will be
   * dispatched with, so the workflow can upload it as the factory-request
   * artifact that the factory child checks its inputs against.
   */
  writeFactoryRequest(inputs) {
    requireValue(SHA.test(inputs['lich5-commit']) && VERSION.test(inputs['installer-version']), 'Supply a full Lich SHA and installer version NNN.NNN.NNN');
    requireValue(Number(this.context.runAttempt) === 1, 'Start a fresh release request instead of rerunning the coordinator');
    const request = this.factoryRequestFor({'lich5-commit': inputs['lich5-commit'], 'accepted-candidate-tag': inputs['accepted-candidate-tag'] || ''});
    fs.writeFileSync(FACTORY_REQUEST, JSON.stringify(request, null, 2) + '\n');
    return request;
  }

  /** Check the initiating event/ref; pinned draft and publish jobs tolerate a newer main. */
  defaultDispatch() {
    const branch = this.context.payload.repository.default_branch;
    requireValue(this.context.eventName === 'workflow_dispatch' && this.context.ref === `refs/heads/${branch}`, 'Release automation requires a default-branch dispatch');
    return branch;
  }

  /** Retry transient GET failures only, within both attempt and caller time bounds. */
  async read(operation, deadline = this.now() + 180000) {
    deadline = Math.min(deadline, this.operationDeadline);
    for (let attempt = 0; attempt < 3; attempt++) {
      requireValue(this.now() < deadline, 'Read deadline exceeded');
      try {
        const signal = AbortSignal.timeout(Math.max(1, Math.ceil(Math.min(120000, deadline - this.now()))));
        const result = await withSignal(Promise.resolve().then(() => operation(signal)), signal);
        requireValue(this.now() < deadline, 'Read deadline exceeded');
        return result;
      } catch (error) {
        const status = error.status;
        const headers = error.response?.headers || {};
        const limited = status === 429 || (status === 403 &&
          (headers['x-ratelimit-remaining'] === '0' || headers['retry-after'] !== undefined || /secondary rate limit/i.test(error.message)));
        const transient = status >= 500 || limited ||
          ['ECONNRESET', 'ETIMEDOUT', 'EAI_AGAIN', 'ENETUNREACH'].includes(error.code || error.cause?.code) ||
          ['AbortError', 'TimeoutError'].includes(error.name) || error.message === 'fetch failed';
        if (!transient || attempt === 2) throw error;
        const hint = headers['retry-after'];
        const retryAfter = hint === undefined ? NaN : /^\d+$/.test(String(hint)) ? Number(hint) :
          Number.isFinite(Date.parse(hint)) ? Math.max(0, Date.parse(hint) - this.now()) / 1000 : NaN;
        const reset = headers['x-ratelimit-remaining'] === '0' ? Number(headers['x-ratelimit-reset']) * 1000 : NaN;
        let delay = 1000 * 2 ** attempt;
        if (Number.isFinite(retryAfter) && retryAfter >= 0) delay = Math.max(delay, retryAfter * 1000);
        if (Number.isFinite(reset)) delay = Math.max(delay, reset - this.now());
        if (limited && !Number.isFinite(retryAfter) && !Number.isFinite(reset)) delay = Math.max(delay, 60000);
        requireValue(this.now() + delay < deadline, 'Read deadline exceeded');
        await withSignal(this.sleep(delay), AbortSignal.timeout(Math.max(1, Math.ceil(deadline - this.now()))));
      }
    }
  }

  /** Retry only the GET transport, never integrity checks or a surrounding write operation. */
  async downloadRead(url, options) {
    return this.read(signal => this.download(url, {...options, signal}));
  }

  /** Recheck the default tip only before dispatch, which otherwise selects newer tooling. */
  async defaultHead() {
    const branch = this.defaultDispatch();
    const {data} = await this.read(signal => this.github.rest.repos.getBranch({...this.repo, branch, request: {signal}}));
    requireValue(data.commit.sha === this.context.sha, 'Default branch moved; start a fresh release request');
    return branch;
  }

  /** Dispatch once with the pinned API; poll its returned run ID with this run's token. */
  async dispatch(workflow, inputs, phase) {
    const branch = await this.defaultHead();
    const request = `r4l5-release-${this.context.runId}-${this.context.runAttempt}-${phase}`;
    const response = await this.github.rest.actions.createWorkflowDispatch({...this.repo, workflow_id: workflow, ref: branch,
      headers: {'X-GitHub-Api-Version': '2026-03-10'}, inputs: {...inputs, 'release-request': request}});
    const id = response.data?.workflow_run_id;
    requireValue(Number.isSafeInteger(id) && id > 0, 'Dispatch returned no run ID; inspect existing runs before retrying');
    const url = `https://github.com/${this.repo.owner}/${this.repo.repo}/actions/runs/${id}`;
    await this.core.summary.addLink(`${phase} started: ${id}`, url).addEOL().write();
    const deadline = this.now() + 180 * 60 * 1000;
    // The POST is never retried. Read retries cannot extend this deadline.
    for (let count = 0; count < 720 && this.now() < deadline; count++) {
      const {data: run} = await this.read(signal => this.github.rest.actions.getWorkflowRun({...this.repo, run_id: id, request: {signal}}), deadline);
      requireValue(run.id === id && run.head_sha === this.context.sha && run.event === 'workflow_dispatch' &&
        run.path === `.github/workflows/${workflow}` && run.repository.full_name === `${this.repo.owner}/${this.repo.repo}` &&
        run.head_repository.full_name === run.repository.full_name && run.run_attempt === 1,
      'Dispatched workflow identity or attempt changed');
      if (run.status === 'completed') {
        requireValue(run.conclusion === 'success', `${phase} failed: ${url}`);
        await this.core.summary.addLink(`${phase}: ${id}`, url).addEOL().write();
        return run;
      }
      await this.sleep(Math.min(15000, Math.max(0, deadline - this.now())));
    }
    throw new Error(`${phase} timed out: ${url}; inspect before starting another request`);
  }

  /** Read and hash-check the completed child artifact; extract one document without executing it. */
  async artifactFile(run, name, filename) {
    const artifacts = await this.read(signal => this.github.paginate(this.github.rest.actions.listWorkflowRunArtifacts, {
      ...this.repo, run_id: run.id, per_page: 100, request: {signal}
    }));
    const matches = artifacts.filter(item => item.name === name && !item.expired);
    requireValue(matches.length === 1 && /^sha256:[0-9a-f]{64}$/.test(matches[0].digest || ''), 'Expected one checksummed run artifact');
    const artifact = matches[0];
    requireValue(artifact.workflow_run?.head_sha === this.context.sha && artifact.workflow_run.id === run.id, 'Artifact source changed');
    const bytes = await this.apiBytes(this.github.rest.actions.downloadArtifact,
      {artifact_id: artifact.id, archive_format: 'zip'}, ARCHIVE_LIMIT, artifact.size_in_bytes);
    requireValue(`sha256:${digest(bytes)}` === artifact.digest, 'Artifact archive digest mismatch');
    return zipEntry(bytes, filename);
  }

  /**
   * After the draft-visible preflight job, dispatch builds with this run's
   * own built-in token. Each child accepts that dispatch only through
   * coordinatorDispatch; the require-admin-dispatch step before this one
   * already checked that an administrator started this run.
   */
  async prepare(inputs) {
    requireValue(SHA.test(inputs['lich5-commit']) && VERSION.test(inputs['installer-version']), 'Supply a full Lich SHA and installer version NNN.NNN.NNN');
    const reuse = inputs['accepted-candidate-tag'] || '';
    requireValue(reuse === '' || CANDIDATE_TAG.test(reuse), 'accepted-candidate-tag must be blank or an x64 candidate tag');
    requireValue(Number(this.context.runAttempt) === 1, 'Start a fresh release request instead of rerunning the coordinator');
    // Dispatch exactly what the uploaded factory request says, and only when
    // it is what these inputs produce.
    requireValue(fs.existsSync(FACTORY_REQUEST), 'Write and upload the factory request before dispatching the factory');
    const factoryRequest = this.factoryRequestFor(json(fs.readFileSync(FACTORY_REQUEST)));
    requireValue(JSON.stringify(factoryRequest) === JSON.stringify(this.factoryRequestFor({'lich5-commit': inputs['lich5-commit'], 'accepted-candidate-tag': reuse})),
      'The uploaded factory request differs from this run\'s inputs');
    await this.environment('r4l5-recovery-promotion');
    await this.environment('r4l5-installer-latest');
    const factory = await this.dispatch('ruby4-bundled-gems-suite.yml', {
      'lich5-commit': factoryRequest['lich5-commit'], publish: 'true',
      ...(factoryRequest['accepted-candidate-tag'] ? {'accepted-candidate-tag': factoryRequest['accepted-candidate-tag']} : {})
    }, 'factory');
    const tag = `R4L5-gem-bundle-x64-mingw-ucrt-candidate-${factory.id}-${factory.run_attempt}`;
    const inspection = await this.dispatch('promote-gem-candidate.yml', {mode: 'inspect', 'candidate-tag': tag}, 'inspect');
    const bytes = await this.artifactFile(inspection, 'gem-promotion-preparation', 'promotion-plan.json');
    const plan = json(bytes);
    requireValue(plan.candidate_tag === tag && plan.source_sha === this.context.sha &&
      ['candidate_sha256', 'live_sha256', 'change_sha256'].every(key => /^sha256:[0-9a-f]{64}$/.test(plan[key])), 'Invalid inspection identity');
    const request = {schema: 1, tag, plan, factory_run: factory.id, inspection_run: inspection.id,
      installer_version: inputs['installer-version'], source_sha: this.context.sha};
    fs.writeFileSync('release-request.json', JSON.stringify(request, null, 2) + '\n');
    await this.core.summary.addHeading('Recovery promotion approval').addCodeBlock(JSON.stringify(plan, null, 2), 'json')
      .addRaw('Review the complete inspected changes and recovery evidence before approving r4l5-recovery-promotion.').write();
  }

  /** After recovery approval, dispatch normal promotion and installer draft assembly. */
  async promote(request) {
    requireValue(request.source_sha === this.context.sha, 'Request source changed');
    await this.approval('r4l5-recovery-promotion');
    await this.dispatch('promote-gem-candidate.yml', {mode: 'promote', 'candidate-tag': request.tag,
      'candidate-sha256': request.plan.candidate_sha256, 'live-sha256': request.plan.live_sha256,
      'change-sha256': request.plan.change_sha256}, 'promote');
    const installer = await this.dispatch('build-ruby4lich5-installer.yaml', {'gem-source': 'accepted-candidate',
      'gem-candidate-tag': request.tag, 'installer-version': request.installer_version}, 'installer');
    const receipt = json(await this.artifactFile(installer, 'installer-release-receipt', 'installer-release-receipt.json'));
    requireValue(receipt.tag === `R4L5-v${request.installer_version}` && receipt.source_sha === this.context.sha &&
      receipt.installer_run_id === installer.id,
      'Installer draft receipt differs from request');
    fs.writeFileSync('installer-release-receipt.json', JSON.stringify(receipt, null, 2) + '\n');
    await this.core.summary.addHeading('Installer acceptance required').addLink(receipt.tag, receipt.url).addEOL()
      .addRaw('Test installation and restart with the currently published Lich. Approve r4l5-installer-latest only after acceptance; approval publishes these exact bytes as Latest.').write();
  }

  /** Discover both drafts and published releases with write-visible credentials; reject ambiguity. */
  async releaseByTag(tag) {
    const releases = await this.read(signal => this.github.paginate(this.github.rest.repos.listReleases, {...this.repo, per_page: 100, request: {signal}}));
    const matches = releases.filter(release => release.tag_name === tag);
    requireValue(matches.length <= 1, 'Multiple releases have this version; inspect before continuing');
    return matches[0] || null;
  }

  /** Read the exact release ID; never substitute another draft bearing the same tag. */
  async releaseById(id, tag) {
    const {data} = await this.read(signal => this.github.rest.repos.getRelease({...this.repo, release_id: id, request: {signal}}));
    requireValue(data.id === id && data.tag_name === tag, 'Release identity changed after acceptance');
    return data;
  }

  /** Fail version collisions before native work; only the same build run may resume its own draft. */
  async preflightVersion(version, {sameRun = false} = {}) {
    requireValue(VERSION.test(version), 'Supply an explicit installer version NNN.NNN.NNN');
    if (this.context.ref !== `refs/heads/${this.context.payload.repository.default_branch}`) return;
    await this.tagSource(`R4L5-v${version}`, true);
    const release = await this.releaseByTag(`R4L5-v${version}`);
    if (!release) return;
    if (sameRun && release.draft && release.target_commitish === this.context.sha) {
      this.requireDraftOwner(release);
      const names = release.assets.map(asset => asset.name);
      requireValue(new Set(names).size === names.length && names.every(name => FILES.includes(name)), 'Draft has unexpected assets');
      if (names.includes('installer-provenance.json')) {
        const provenance = json(await this.assetBytes(release, 'installer-provenance.json'));
        requireValue(String(provenance.installer_run_id) === String(this.context.runId) &&
          provenance.installer_source_sha === this.context.sha, 'Installer version belongs to another build');
      }
      return;
    }
    throw new Error('Installer version already exists; inspect it and choose a new version');
  }

  /** Record human-readable source/run ownership atomically with draft creation. */
  draftBody() {
    return 'Installer awaiting administrator installation and restart acceptance.\n\nSource: ' + this.context.sha +
      `\nBuild run: https://github.com/${this.repo.owner}/${this.repo.repo}/actions/runs/${this.context.runId}`;
  }

  /** Refuse another run's incomplete draft even when its source commit is identical. */
  requireDraftOwner(release) {
    const lines = (release.body || '').split(/\r?\n/);
    const source = `Source: ${this.context.sha}`;
    const run = `Build run: https://github.com/${this.repo.owner}/${this.repo.repo}/actions/runs/${this.context.runId}`;
    requireValue(release.target_commitish === this.context.sha &&
      lines.filter(line => line.startsWith('Source: ')).length === 1 && lines.includes(source) &&
      lines.filter(line => line.startsWith('Build run: ')).length === 1 && lines.includes(run),
    'Draft ownership is missing or belongs to another build; inspect before continuing');
  }

  /** Verify an existing tag resolves to the pinned source; drafts may not have a tag yet. */
  async tagSource(tag, allowMissing = false) {
    try {
      // Only a missing ref is optional; errors reading an existing tag's commit are not.
      await this.read(signal => this.github.rest.git.getRef({...this.repo, ref: `tags/${tag}`, request: {signal}}));
    } catch (error) {
      if (allowMissing && error.status === 404) return;
      throw error;
    }
    const {data} = await this.read(signal => this.github.rest.repos.getCommit({...this.repo, ref: `refs/tags/${tag}`, request: {signal}}));
    requireValue(data.sha === this.context.sha, 'Release tag points to another source commit');
  }

  /** Download one authenticated release asset, cap its bytes and verify the API digest. */
  async assetBytes(release, name) {
    const asset = oneAsset(release, name);
    const maxBytes = name.endsWith('.json') ? DOCUMENT_LIMIT : BINARY_LIMIT;
    const bytes = await this.apiBytes(this.github.rest.repos.getReleaseAsset,
      {asset_id: asset.id, headers: {accept: 'application/octet-stream'}}, maxBytes, asset.size);
    requireValue(`sha256:${digest(bytes)}` === asset.digest, `Downloaded ${name} digest mismatch`);
    return bytes;
  }

  /** Disable SDK body buffering; cap both direct 200 and redirected binary streams. */
  async apiBytes(endpoint, parameters, maxBytes, declaredSize) {
    requireValue(declaredSize === undefined || (Number.isSafeInteger(declaredSize) && declaredSize >= 0 && declaredSize <= maxBytes), 'Asset exceeds size limit or has invalid metadata');
    return this.read(async signal => {
      const response = await endpoint({...this.repo, ...parameters,
        request: {redirect: 'manual', parseSuccessResponseBody: false, signal}});
      if (response.headers.location) {
        await response.data?.cancel?.();
        return this.download(response.headers.location, {maxBytes, signal});
      }
      return boundedBody(response.data, {maxBytes, signal});
    });
  }

  /** Read the public accepted manifest with a document cap and exact expected digest. */
  async accepted(expected) {
    requireValue(HEX.test(expected), 'Invalid accepted manifest digest');
    const url = `https://github.com/${this.repo.owner}/${this.repo.repo}/releases/download/R4L5-gem-bundle-x64-mingw-ucrt/R4L5-gem-manifest.json`;
    const bytes = await this.downloadRead(url, {maxBytes: DOCUMENT_LIMIT});
    requireValue(bytes.length <= DOCUMENT_LIMIT, 'Accepted manifest exceeds size limit');
    requireValue(digest(bytes) === expected, 'Accepted recovery changed; inspect and rebuild before release');
    return json(bytes);
  }

  /** Check build/run, gem metadata, installer bytes and canonical runtime attestation. */
  validatePayload(files) {
    const provenance = json(files['installer-provenance.json']);
    const lock = json(files['resolution-lock.json']);
    const metadata = json(files['gem-build-metadata.json']);
    requireValue(VERSION.test(provenance.installer_version) && provenance.installer_source_sha === this.context.sha &&
      String(provenance.installer_run_id) === String(this.context.runId), 'Installer provenance source/run/version mismatch');
    requireValue(digest(files['Ruby4Lich5.exe']) === provenance.installer_sha256, 'Installer bytes differ from provenance');
    requireValue(lock.contract?.schema === 2 && lock.contract.promotable === true &&
      canonical(lock.contract.overrides) === '{}' &&
      digest(Buffer.from(canonical(lock.contract))) === provenance.runtime_contract_sha256, 'Runtime contract differs from provenance');
    requireValue(metadata.source_sha === provenance.gem_source_sha &&
      String(metadata.run_id) === String(provenance.gem_build_run_id) &&
      metadata.ruby_installer_version === provenance.ruby_installer_version, 'Gem metadata differs from provenance');
    requireValue(provenance.accepted_manifest_digest === `sha256:${provenance.recovery_manifest_sha256}`, 'Accepted manifest provenance mismatch');
    return provenance;
  }

  /** With the isolated write token, assemble and read back an unpublished verified release. */
  async draft(directory) {
    this.defaultDispatch();
    const files = {};
    for (const name of FILES) {
      const location = path.join(directory, name);
      requireValue(fs.lstatSync(location).isFile(), 'Release payload must contain regular files');
      files[name] = fs.readFileSync(location);
    }
    const provenance = this.validatePayload(files);
    const manifest = await this.accepted(provenance.recovery_manifest_sha256);
    requireValue(manifest.targets?.some(target => target.contract &&
      digest(Buffer.from(canonical(target.contract))) === provenance.runtime_contract_sha256), 'Accepted contract differs from installer');
    const tag = `R4L5-v${provenance.installer_version}`;
    const hashes = Object.fromEntries(FILES.map(name => [name, `sha256:${digest(files[name])}`]));
    await this.tagSource(tag, true);
    let release = await this.releaseByTag(tag);
    if (release) {
      requireValue(release.draft && !release.prerelease && release.target_commitish === this.context.sha, 'Release already published or has another source');
      this.requireDraftOwner(release);
      requireValue(release.assets.every(asset => hashes[asset.name] === asset.digest), 'Existing draft has conflicting assets; choose a new version');
    } else {
      release = (await this.github.rest.repos.createRelease({...this.repo, tag_name: tag,
        target_commitish: this.context.sha, name: `Ruby4Lich5 ${provenance.installer_version}`, draft: true,
        prerelease: false, make_latest: 'false', body: this.draftBody()})).data;
    }
    for (const name of FILES) {
      if (!release.assets.some(asset => asset.name === name)) {
        await this.github.rest.repos.uploadReleaseAsset({...this.repo, release_id: release.id, name,
          data: files[name], headers: {'content-type': 'application/octet-stream', 'content-length': files[name].length}});
      }
    }
    release = await this.releaseById(release.id, tag);
    await this.tagSource(tag, true);
    this.requireDraftOwner(release);
    await this.verifyAssets(release, hashes, true);
    const receipt = {schema: 1, tag, release_id: release.id, source_sha: this.context.sha,
      installer_run_id: this.context.runId, assets: hashes, recovery_manifest_sha256: provenance.recovery_manifest_sha256, url: release.html_url};
    fs.writeFileSync('installer-release-receipt.json', JSON.stringify(receipt, null, 2) + '\n');
    await this.core.summary.addHeading('Installer draft ready').addLink(tag, release.html_url).addEOL()
      .addRaw('This release remains a draft. Installation and restart acceptance plus explicit administrator approval are required before Latest.').write();
    return receipt;
  }

  /** Verify exact inventory, draft state and all expected asset bytes without executing them. */
  async verifyAssets(release, hashes, draft) {
    requireValue(release && release.draft === draft && !release.prerelease &&
      release.assets.length === FILES.length && FILES.every(name => HEX.test((hashes[name] || '').replace(/^sha256:/, ''))), 'Invalid release state or inventory');
    for (const name of FILES) {
      const bytes = await this.assetBytes(release, name);
      requireValue(`sha256:${digest(bytes)}` === hashes[name], 'Release bytes changed after build or approval');
    }
  }

  /** With the isolated write token, publish the explicitly approved receipt and verify public Latest. */
  async publish(receipt) {
    const previousDeadline = this.operationDeadline;
    this.operationDeadline = this.now() + 15 * 60 * 1000;
    const status = {schema: 1, release_id: receipt.release_id, tag: receipt.tag, source_sha: this.context.sha,
      recovery_manifest_sha256: receipt.recovery_manifest_sha256, assets: receipt.assets,
      state: 'not-published', publication_attempted: false, published: false, latest_verified: false};
    const save = () => fs.writeFileSync('publication-status.json', JSON.stringify(status, null, 2) + '\n');
    save();
    try {
      this.defaultDispatch();
      await this.approval('r4l5-installer-latest');
      requireValue(receipt.schema === 1 && receipt.source_sha === this.context.sha && /^R4L5-v\d{3}\.\d{3}\.\d{3}$/.test(receipt.tag), 'Invalid installer approval receipt');
      let release = await this.releaseById(receipt.release_id, receipt.tag);
      requireValue(release?.id === receipt.release_id && release.target_commitish === this.context.sha, 'Draft identity changed after acceptance');
      await this.tagSource(receipt.tag, true);
      await this.verifyAssets(release, receipt.assets, true);
      await this.accepted(receipt.recovery_manifest_sha256);
      // Persist uncertainty before the single remote write; never retry it.
      requireValue(this.now() < this.operationDeadline, 'Publication deadline exceeded');
      Object.assign(status, {state: 'publication-uncertain', publication_attempted: true, published: null});
      save();
      const signal = AbortSignal.timeout(Math.max(1, Math.ceil(Math.min(120000, this.operationDeadline - this.now()))));
      await withSignal(this.github.rest.repos.updateRelease({...this.repo, release_id: release.id,
        draft: false, make_latest: 'true', request: {signal}}), signal);
      Object.assign(status, {state: 'published-unverified', published: true});
      save();
      release = await this.releaseById(receipt.release_id, receipt.tag);
      await this.verifyAssets(release, receipt.assets, false);
      await this.tagSource(receipt.tag);
      const {data: latest} = await this.read(signal => this.github.rest.repos.getLatestRelease({...this.repo, request: {signal}}));
      requireValue(latest.id === release.id, 'Published release did not become Latest');
      await this.accepted(receipt.recovery_manifest_sha256);
      for (const name of ['Ruby4Lich5.exe', 'installer-provenance.json']) {
        const maxBytes = name.endsWith('.json') ? DOCUMENT_LIMIT : BINARY_LIMIT;
        const bytes = await this.downloadRead(`https://github.com/${this.repo.owner}/${this.repo.repo}/releases/latest/download/${name}`, {maxBytes});
        requireValue(bytes.length <= maxBytes, 'Latest asset exceeds size limit');
        requireValue(`sha256:${digest(bytes)}` === receipt.assets[name], 'Public Latest readback mismatch; hold release work');
      }
      Object.assign(status, {state: 'verified', latest_verified: true, verified_at: new Date().toISOString()});
      await this.core.summary.addHeading('Latest verified').addLink(receipt.tag, release.html_url).write();
    } catch (error) {
      status.error = {name: error.name, message: String(error.message).slice(0, 1000)};
      throw error;
    } finally {
      save();
      this.operationDeadline = previousDeadline;
    }
  }

}

module.exports = {InstallerRelease, FILES, digest, canonical, zipEntry};
