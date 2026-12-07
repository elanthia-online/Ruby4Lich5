# Releasing a Ruby4Lich5 installer

Operator runbook for Ruby4Lich5 installer releases. Only repository administrators can run
these workflows.

There are two ways to cut a release:

- **The coordinator**, `Release Ruby4Lich5 installer` (`release-installer.yml`), sections 1
  to 4 below. One administrator dispatch builds the x64 candidate, inspects it, waits for an
  approval to promote, promotes, builds the installer draft, waits for an approval to
  publish, and publishes. It dispatches each child workflow with its own run's built-in token,
  so no personal token or repository secret is stored anywhere.
- **By hand**, one child workflow at a time, as described in
  [Manual release](#manual-release). This is the fallback, and the path for anything the
  coordinator does not do: an aarch64 promotion, an installer-only release, and recovery
  after a coordinator run fails partway.

Every installer release so far was cut by hand. The model runs are R4L5-v040.004.007 and
R4L5-v040.005.008, recorded in issue #62, and R4L5-v040.006.009, recorded in issue #101. That
last one moved to a new RubyInstaller and Ruby-GNOME, shipped a lich-5 lockfile refresh, and
promoted both platforms' manifests in one release (see [Both platforms](#both-platforms)).

Related documents:

- [`PLATFORM-GENESIS.md`](PLATFORM-GENESIS.md): a new platform's first gem manifest. It is not
  cut here. After genesis, the platform follows the ordinary promotion flow below.
- [`ACCEPTED-PACKAGE-REUSE.md`](ACCEPTED-PACKAGE-REUSE.md): what `accepted-candidate-tag`
  reuses and what forces a rebuild.
- [`PACKAGE-POLICY.md`](PACKAGE-POLICY.md): the `minimum` and `self_build_equivalent`
  package keys, which appear in the inspected plan as `package_policy_changes`.
- [`RUBY-FLOORS.md`](RUBY-FLOORS.md): the RubyInstaller gem floors, and the baseline
  RubyInstaller the older-Ruby check installs.

## Manual release

The sequence is: build a candidate, inspect it, check it on an older RubyInstaller, promote
it, propose a version, build the installer draft, accept the installer, publish it, then sync
the checked-in manifest and clear lich-5 CI. A release that changes only the installer, with
the live manifest unchanged, takes a shorter path: see
[Installer-only release](#installer-only-release). Each step names what to record. Keep
those values in one place, such as a draft of the issue comment from
[After the release](#after-the-release).

The commands assume:

```sh
R=elanthia-online/Ruby4Lich5
```

Every `gh workflow run` uses `--ref main`. Every workflow dispatched here refuses other
events, and non-administrator dispatch and rerun actors, through
`.github/actions/require-admin-dispatch`. That guard also accepts the coordinator's own
dispatches ([Coordinator dispatches](#coordinator-dispatches)); leave `release-request` blank
on a manual dispatch. The two release checks, both promote-workflow jobs
that use that guard (`inspect` and `promote`) and the installer's `draft_release` job also
refuse any branch but the default branch. The factory and the installer build do not: a
factory run from another branch still publishes a candidate, and an installer build from one
builds but assembles no draft. Never use another branch for a release. A dispatch command
prints the run URL;
its number is the run id. If it does not, find the id with
`gh run list --repo $R --workflow <file> --event workflow_dispatch --limit 3`.

### Before you start

- **lich-5 commit.** The factory accepts only a lich-5 commit whose contract files equal the
  copies reviewed under `vendor/lich5/`: the reader, recovery, range policy, archive reader
  and startup checker `lib/gemcheck.rb` (`Ruby4Lich5::RuntimeContract`). `gemcheck.rb` is
  pinned whole, so any lich-5 change to it, wording included, needs a re-pin before the
  factory builds against that commit. Copy the upstream file to
  `vendor/lich5/gemcheck-ranged.rb`, update its digest and `source_commit` in
  `ranged-source.json`, advance `contract-source.json` to the same commit, and refresh the
  matching bytes and identities in `spec/fixtures/lich5-contract/current/` (as `7ea77ba` did).
  When `startup_groups` or `required_dependencies`
  changed, check the derived sets too (`Ruby4Lich5::StartupGroups.sets_for`) and add any new
  `ranged-<groups>` name to the `recover` matrix in `promote-gem-candidate.yml`. Use the vendored pin:
  `git show origin/main:vendor/lich5/contract-source.json | jq -r .commit`. Record it as
  `LICH5`.
  - **A lich-5 lockfile change that alters the accepted x64 Windows contract** ships by
    pinning to the head commit of the lich-5 PR that makes it, before that PR merges: the
    PR's "Windows recovery and installer contract" check can only pass once a manifest built
    from its lock is live. Re-pin as #103 did for elanthia-online/lich-5#2521. Ask that nobody push
    to the PR until it merges after step 8 (see step 10). The check compares the lock's
    Windows projection (`windows_contract_sha256`), not the raw lock. The projection holds
    the locked versions of the gems recovery serves and of the RubyInstaller-supplied gems
    (json, openssl, zlib and others), so a lone `json` bump alters it. A development-only
    lock change leaves it unchanged and passes against the current release as it is, and a
    squash merge that keeps the projection stays accepted. To tell which case a lich-5 PR is,
    when no release is in flight: it needs this procedure exactly when its contract job fails
    with "served runtime contract does not match this Windows projection" on a fresh run
    against current main. A PR result from before the last release can show that error for a
    development-only change; refresh its run first (step 10 says how).
- **Accepted candidate to reuse (optional).** Reuse needs the candidate whose manifest is
  live now; any other tag fails with "Reuse requires the currently accepted candidate."
  Latest's `installer-provenance.json` names it in `gem_candidate_tag`, if Latest was built
  after the last promotion:
  `gh release download --repo $R -p installer-provenance.json -O - | jq -r .gem_candidate_tag`.
  Confirm it by comparing two digests, which must be equal:
  `gh release view <tag> --repo $R --json assets --jq '.assets[] | select(.name == "R4L5-gem-manifest.json") | .digest'`
  and the same command for `R4L5-gem-bundle-x64-mingw-ucrt`. Leave reuse blank for a full
  build, which you need after changing the build code (see
  [Consequences](ACCEPTED-PACKAGE-REUSE.md#consequences)). Record it as `ACCEPTED`.
- **lich-5 releases.** Promotion requires every published lich-5 release that ships
  `lib/accepted_gem_policy.rb` to be registered as a supported startup client. Registration
  means an entry in `config/supported-startup-clients.json` plus the release's files under
  `vendor/lich5/supported-startup-clients/<tag>/`, as PR #67 did for v5.24.2 in commit
  `7f837b7`. The retention check (`lib/ruby4lich5/published_startup_releases.rb`) counts
  every published, non-draft release, prereleases included. Register any new release on main
  before step 2. Agree with lich-5 maintainers that no such release is published between
  step 2 and step 4.
- **Time.** Steps 4 to 8 open a window in which lich-5 CI fails (see step 10). Start step 4
  only when you can carry the release through publish.
- **Manual writes take no lock.** The jobs that write the live manifest or an installer
  release share a per-platform concurrency group, `gem-manifest-promotion-<platform>`. Every
  `promote-gem-candidate.yml` run joins its own platform's group (the group is
  workflow-level and named from the `platform` input). The `draft_release` job of
  `build-ruby4lich5-installer.yaml` and the coordinator's `publish_latest` job in
  `release-installer.yml` join the x64 group, `gem-manifest-promotion-x64-mingw-ucrt`. So an
  x64 promote and an aarch64 promote do not serialize each other.
  A `gh` command you type cannot join that group. Two steps here write by hand: a rollback
  restore after a failed promote (step 4) and the publish (step 8). Before either one, agree
  with the other administrators that nobody else is releasing. Then check that no run of
  those workflows is queued, waiting or in progress; this must print nothing. A failed read
  prints `error ...`, which also blocks the write:

  ```sh
  for w in promote-gem-candidate.yml build-ruby4lich5-installer.yaml release-installer.yml; do
    for s in requested queued pending waiting in_progress; do
      gh run list --repo $R --workflow $w --status $s --limit 100 \
        --json databaseId,status,displayTitle --jq '.[]' || echo "error: $w $s"
    done
  done
  ```

  Do not dispatch any of them until your write is read back. Nothing in the code stops a run
  from starting between this check and your write, so the check narrows the race but does
  not close it.

### Both platforms

`x64-mingw-ucrt` and `aarch64-mingw-ucrt` each have a live manifest. When a change reaches
both, such as a new RubyInstaller, a Ruby-GNOME bump or a lich-5 lockfile refresh, ship
both in the same release, so both manifests serve the same Ruby and gems. R4L5-v040.006.009
did this. aarch64 takes the same steps with `-f platform=aarch64-mingw-ucrt`, and
`genesis` left `false`:

- **Step 1:** dispatch both factory runs from the same `main` commit and `LICH5`. They can
  run at the same time; each publishes only its own candidate.
- **Step 2:** inspect each candidate; pass `-f platform=aarch64-mingw-ucrt` for aarch64.
- **Step 3:** x64 only (the workflow has no `platform` input).
- **Step 4:** promote only once both candidates have passed inspect. Then promote x64,
  wait for that run to finish, then promote aarch64 with its own three hashes. Waiting is up
  to you: each platform has its own concurrency group, so nothing else serializes them, and
  an aarch64 promote dispatched early runs alongside the x64 one. Recheck the "Manual writes take no lock" query before
  each one. If the aarch64 build fails, x64 is then not left live on its own.
- **Steps 5 to 8:** x64 only. The installer builds only x64 (#70), and lich-5 CI reads only
  the x64 manifest.
- **Step 9:** sync both checked-in copies.

### 1. Build and publish a gem candidate

```sh
gh workflow run ruby4-bundled-gems-suite.yml --repo $R --ref main \
  -f publish=true -f lich5-commit=$LICH5 -f accepted-candidate-tag=$ACCEPTED
```

A dispatch for `aarch64-mingw-ucrt` adds `-f platform=aarch64-mingw-ucrt` and leaves out
`accepted-candidate-tag`: the lookup in [Before you start](#before-you-start) gives the x64
candidate, which an aarch64 build refuses. See [Both platforms](#both-platforms).

Omit `-f accepted-candidate-tag=...` for a full build. A full build is required whenever
`config/target-ruby.json`'s `ruby_installer_version` differs from the accepted candidate's,
for example the first build for 4.0.10-1: reuse refuses a RubyInstaller change and the run
stops before building. Leave every other input at its default: `platform` is
`x64-mingw-ucrt`, and `version-overrides` is diagnostic and always unpromotable.

- **Record:** the factory run id, and the candidate tag
  `R4L5-gem-bundle-x64-mingw-ucrt-candidate-<run id>-<attempt>`. The step summary's
  `Candidate:` line prints the tag. Record it as `CANDIDATE`.
- **Pass:** the run succeeds, and
  `gh release view $CANDIDATE --repo $R --json isDraft,targetCommitish` shows
  `"isDraft": false`.
- **On failure:** nothing in production changed. The publish job writes only the new
  candidate release. Fix the cause, then start a fresh dispatch rather than re-running the
  old one. Common refusals:
  - "selected lich-5 ... differs from the reviewed ..." means the lich-5 commit is not the
    vendored pin.
  - "Reuse requires the currently accepted candidate." means `ACCEPTED` is not the live
    candidate.

### 2. Inspect the candidate

```sh
gh workflow run promote-gem-candidate.yml --repo $R --ref main \
  -f mode=inspect -f candidate-tag=$CANDIDATE
```

- **Record:** the inspect run id, and the three hashes from `promotion-plan.json`. The plan is
  in the step summary and in the `gem-promotion-preparation` artifact:

  ```sh
  gh run download $INSPECT_RUN --repo $R -n gem-promotion-preparation -D inspect-$INSPECT_RUN
  jq '{candidate_tag, candidate_sha256, live_sha256, change_sha256, source_sha}' inspect-$INSPECT_RUN/promotion-plan.json
  ```

  Also record `package_policy_changes`, and the packages whose bytes change. The query
  compares both sides: a package only in the candidate prints as `added`, one only in live
  as `removed`, and a changed hash as both. Each line ends in `native` or `pure`. A native
  package is a platform gem, whose filename ends in `-x64-mingw-ucrt.gem` (or
  `-aarch64-mingw-ucrt.gem` in an aarch64 plan). Today these are
  exactly the gems the reviewed registry (`config/curated-gems.json`) classifies as
  `native_pass_through` or `native_self_contained`. For x64, any `native` line, `added` or
  `removed`, means step 3 is required:

  ```sh
  jq -r 'def rows: [.[]? | .id as $u | .packages[]? | "\($u) \(.name) \(.sha256) \(
      if (.filename | test("-(x64|aarch64)-mingw-ucrt\\.gem$")) then "native" else "pure" end)"];
    .changes[] | (.before | rows) as $b | (.after | rows) as $a |
    (($b - $a)[] | "removed \(.)"), (($a - $b)[] | "added \(.)")' inspect-$INSPECT_RUN/promotion-plan.json
  ```

- **Pass:** `inspect` and all five `recover` legs succeed: `current`, `oldest`, `ranged`,
  `ranged-default` and `ranged-default-gtk`. `live_sha256` equals the live manifest's current
  digest. The changes are the ones you meant to ship.
  - `ranged` recovers the candidate Lich's whole range-selected closure in one startup
    transaction. It is stricter than any real startup.
  - `ranged-default` and `ranged-default-gtk` each recover one set that Lich's Windows startup
    actually requests, as `GemCheck.verify_windows!` does: the plain start (`default` and
    `gtk`) and a `--no-gtk`/`--no-gui` start (`default` only). Each runs on its own clean
    RubyInstaller, restarts once, and must then start with nothing left to repair. The sets
    are derived from the reviewed `gemcheck.rb`'s `startup_groups`
    (`Ruby4Lich5::StartupGroups`), and each receipt records its groups and roots.
- **On failure:** inspect mode has no write job, so nothing changed. Fix the cause, then
  inspect again. If the candidate itself must change, start again at step 1. A refusal such
  as "Range consumer must already have a published release" names the missing
  prerequisite.

### 3. Older-RubyInstaller load check

For x64, run this check if step 2 lists any `native` line, added or removed, or if the Ruby floors
changed ([`RUBY-FLOORS.md`](RUBY-FLOORS.md)). A removal counts too: whatever replaces the
removed extension, or does without it, must still load on the older Ruby. The native
packages today are the ten platform gems of `gtk3-runtime` (every member but `red-colors`),
plus `curses`, `ffi`, `ox` and `sqlite3`.
Every release so far ran it: F3 for the floors, 040.005.008 for seven rebuilt GTK members,
and 040.006.009 for a new RubyInstaller and Ruby-GNOME. It is read-only, so run it whenever
you are unsure. It has no `platform` input: it installs the x64 baseline RubyInstaller and
checks an x64 candidate only, so an aarch64 candidate gets no older-Ruby check.

```sh
gh workflow run release-check-older-ruby.yml --repo $R --ref main \
  -f candidate-tag=$CANDIDATE -f candidate-sha256=<candidate_sha256>
```

`lich5-commit` is optional. Blank starts the candidate contract's `lich5_commit`.

The workflow first downloads the candidate manifest and refuses it unless it matches
`candidate-sha256`. Candidate releases are not immutable, so that check alone does not bind
the later steps: the startup probe also refuses any manifest read, in the first run or the
relaunch, that does not hash to `candidate-sha256` (`.github/scripts/manifest_digest_pin.rb`).
It then installs the baseline RubyInstaller from
`config/ruby-floor-baseline.json` (4.0.0-1 today), verified against the baseline's archive
SHA-256. Lich's real startup gem check runs against the candidate: recovery installs the
bundle through its detached helper and relaunches Lich. The relaunched process must load
every unit (`.github/scripts/lich_startup_probe.rb`).

- **Record:** the run id.
- **Pass:** the run succeeds, and its summary ends with "Lich started on Ruby 4.0.0 (openssl
  ...) with every unit loaded, manifest <candidate_sha256>". The control step prints what the
  startup policy needs from the live manifest and from the candidate, for information only.
  On a clean install both usually list every package. When a floor is the point of the
  release, as with F3, the live-manifest line shows the floor refusal and the candidate line
  does not.
- **On failure:** do not promote. The probe step prints every `run-*.json` marker and the
  Lich logs. Re-running this check is safe. If the candidate is at fault, fix it and start
  again at step 1.

### 4. Promote

Use the exact three hashes recorded in step 2. Set `P` to the platform you are promoting
(`x64-mingw-ucrt` or `aarch64-mingw-ucrt`, as in step 9); an aarch64 dispatch adds
`-f platform=aarch64-mingw-ucrt`. Every readback and manual restore below uses that
platform's live release:

```sh
LIVE_TAG="R4L5-gem-bundle-$P"
```

```sh
gh workflow run promote-gem-candidate.yml --repo $R --ref main \
  -f mode=promote -f candidate-tag=$CANDIDATE \
  -f candidate-sha256=<candidate_sha256> -f live-sha256=<live_sha256> -f change-sha256=<change_sha256>
```

The run repeats `inspect` and every `recover` leg from step 2. The `promote` job then checks the
recovery receipts, rechecks the published lich-5 clients and the candidate release, and
uploads the candidate manifest over the live one. It reads the result back through the
consumer URL, and restores the approved rollback if the readback fails. An ordinary promote
binds no environment and waits for no approval; run 44227967048 confirmed this. Only genesis
waits for `r4l5-recovery-promotion`.

- **Record:** the promote run id as `PROMOTE_RUN`, and the time you dispatched it in UTC
  (step 10 uses the x64 dispatch time). The new live digest equals `candidate_sha256`.
- **Pass:** the run succeeds, and the summary says "Promotion verified through the consumer
  URL". Confirm independently that both of these print `candidate_sha256` (`sha256sum` prints
  it without the `sha256:` prefix):

  ```sh
  gh release view "$LIVE_TAG" --repo $R --json assets \
    --jq '.assets[] | select(.name == "R4L5-gem-manifest.json") | .digest'
  curl -fsSL "https://github.com/$R/releases/download/$LIVE_TAG/R4L5-gem-manifest.json" | sha256sum
  ```

  On x64, the release's `R4L5-gem-bundle-x64-mingw-ucrt.zip` asset is unchanged (the
  aarch64 release holds only the manifest). Promotion uploads
  only the manifest.
- **On failure:** **never re-run the failed run or any of its jobs.** The ordinary path has no
  run-attempt guard (only genesis checks the attempt), so nothing in the code stops a re-run
  from repeating a write against state that has moved. Read the promote step's error:
  - **"published clients changed after inspection"**: a lich-5 release was published or
    changed after step 2. Register it if it ships `lib/accepted_gem_policy.rb` (see
    [Before you start](#before-you-start)), then inspect again (step 2) and promote with the
    new hashes. Nothing was uploaded.
  - **"Live predecessor changed after approval; nothing uploaded."**: go back to step 2.
  - **"... approved rollback sha256:... is live and verified ..."**: the upload or readback
    failed and production holds the approved rollback. Go back to step 2 for fresh hashes.
    The rollback can differ from the old live bytes, because the lifecycle policy may rewrite
    it (`rollback_sha256` in the plan), and only a new inspect reads the current state.
  - **"... restoration is unconfirmed ..."**: stop. The script either failed to restore or
    refused to. It refuses when live holds a digest that is none of the candidate, the
    approved live predecessor and the rollback ("Concurrent manifest detected; restoration
    would overwrite unapproved bytes.", `gem-manifest-promotion.ps1`), because uploading
    would replace a manifest someone else wrote. A manual restore must follow the same rules:

    1. Take sole ownership of the write as in [Before you start](#before-you-start)
       ("Manual writes take no lock").
    2. Download the run's `gem-promotion-result` artifact. From its `promotion-plan.json`,
       check that its `candidate_tag` starts with `R4L5-gem-bundle-$P-candidate-` (the plan's
       `platform` field is null), then record `rollback_sha256`, `candidate_sha256` and
       `live_sha256`. Check that `rollback/R4L5-gem-manifest.json` hashes to
       `rollback_sha256`; if not, stop.

       ```sh
       gh run download $PROMOTE_RUN --repo $R -n gem-promotion-result -D result-$PROMOTE_RUN
       jq '{candidate_tag, rollback_sha256, candidate_sha256, live_sha256}' result-$PROMOTE_RUN/promotion-plan.json
       sha256sum result-$PROMOTE_RUN/rollback/R4L5-gem-manifest.json
       ```

    3. Read the live digest. This lookup names each state, so a failed read cannot pass for
       a missing asset:

       ```sh
       live=$(gh api "repos/$R/releases/tags/$LIVE_TAG" \
         --jq '[.assets[] | select(.name == "R4L5-gem-manifest.json")] |
           if length == 0 then "absent"
           elif length == 1 and (.[0].digest | type) == "string" then .[0].digest
           else "unknown" end') || live="read failed"
       echo "$live"
       ```

       Act on what it prints:
       - **`rollback_sha256`:** the rollback is already live. Upload nothing; read it back
         through the consumer URL (the `curl` command above) until it matches. The CDN can
         lag the API.
       - **`candidate_sha256`, `live_sha256`, or `absent`:** these are the only states the
         script restores over. Upload the rollback, then read it back with both
         commands above:

         ```sh
         gh release upload "$LIVE_TAG" \
           result-$PROMOTE_RUN/rollback/R4L5-gem-manifest.json --repo $R --clobber
         ```

       - **`read failed` or `unknown`:** upload nothing. Read again; only one of the
         answers above allows a restore.
       - **Any other digest:** stop and upload nothing. Someone else changed the live
         manifest. Find out who and why before anything else writes it.

    Then go back to step 2 for fresh hashes. Never delete or replace the bundle ZIP.
  - **A failure in `inspect` or `recover`**: `promote` did not run, so nothing changed.
    Dispatch a fresh promote with the same hashes. If its inspect refuses them, go back to
    step 2.

### 5. Propose the installer version, after promote

`propose-installer-version.yaml` runs only on `pull_request`, so it cannot be dispatched. You
must re-run an existing run of it **after step 4**. A proposal from before the promote compares
against the old live manifest. It then misses the Gems bump: F3 shipped as 040.004.007 that way.

The proposal's baseline is the highest-numbered published installer: of the releases that
are neither drafts nor prereleases and are tagged `R4L5-vNNN.NNN.NNN`, the last tag in sorted
order (`propose-installer-version.yaml`). That is usually GitHub Latest, but not always:
Latest is whichever release was last marked Latest, and an administrator can mark an older
one, for example while recovering from a bad publish. Find the baseline with:

```sh
BASELINE=$(gh api --paginate "repos/$R/releases?per_page=100" \
  --jq '.[] | select(.draft == false and .prerelease == false) | .tag_name' \
  | grep -E '^R4L5-v[0-9]{3}\.[0-9]{3}\.[0-9]{3}$' | sort | tail -1)
gh release download $BASELINE --repo $R -p installer-provenance.json -O - | jq .
```

The proposal compares the baseline's `installer-provenance.json` with two things:

- **Gems field:** the live manifest and its runtime contract. Any PR's run gives the right
  answer once step 4 is done.
- **CI field:** that PR's **head commit**, not main. It is bumped if the baseline's
  `ruby_installer_version` differs from `config/target-ruby.json`, or if an installer input
  changed between the baseline's `installer_source_sha` and that head. The inputs are the
  files in the workflow's `paths:` list, minus the workflow itself.

Pick a run whose PR head contains every installer-input change on the main commit you will
build, usually the most recent merged PR that touched those files. On 2026-11-18 that was
PR #85's run 44212856298. To check, list what changed between the baseline's source and main:

```sh
gh release download $BASELINE --repo $R -p installer-provenance.json -O - | jq -r .installer_source_sha
gh api "repos/$R/compare/<installer_source_sha>...main" --jq '[.files[].filename]'
gh run list --repo $R --workflow propose-installer-version.yaml --limit 10 \
  --json databaseId,headBranch,headSha,displayTitle,createdAt
gh run rerun <proposer run id> --repo $R
```

Both the original actor and the rerun actor must be administrators; otherwise the run logs
"Version proposal skipped". The re-run rewrites the `<!-- r4l5-version-proposal -->` comment
on the PR it ran for. Read it with:

```sh
gh api "repos/$R/issues/<PR>/comments?per_page=100" \
  --jq '.[] | select(.body | contains("r4l5-version-proposal")) | .body'
```

- **Record:** the proposed version `NNN.NNN.NNN` as `VERSION`, and the proposer run id.
- **Pass:** the comment names `R4L5-v<VERSION>` with its reasons. If step 4 changed the
  manifest, the Gems field is bumped.
- **On failure:** "Version proposal unavailable: ..." covers transient API failures and
  missing provenance. Re-run the run once more. If it is still unavailable, apply the same
  rules by hand. The fields are Ruby, Gems and CI:
  - **Ruby:** `ruby_abi` from `config/target-ruby.json`, without the dot and padded to three
    digits (`040`).
  - **Gems:** add 1 if the live manifest digest or its contract digest differs from the
    baseline's `recovery_manifest_sha256` or `runtime_contract_sha256`.
  - **CI:** add 1 under the rule above.

  Each counter starts from the baseline's tag, not Latest's.

  Never reuse a published version.

### 6. Build the installer draft

```sh
gh workflow run build-ruby4lich5-installer.yaml --repo $R --ref main \
  -f gem-source=accepted-candidate -f gem-candidate-tag=$CANDIDATE -f installer-version=$VERSION
```

- **Record:** the build run id as `BUILD_RUN`, and the receipt:

  ```sh
  gh run download $BUILD_RUN --repo $R -n installer-release-receipt -D build-$BUILD_RUN
  jq . build-$BUILD_RUN/installer-release-receipt.json
  ```

  From the receipt, record `release_id`, `tag`, `source_sha`, `assets` and
  `recovery_manifest_sha256`. The draft's `url` reads `.../releases/tag/untagged-...`: a
  draft has no git tag until it is published.
- **Pass:** all three jobs succeed: `preflight_version`, `build_installer` and
  `draft_release`. `recovery_manifest_sha256` equals `candidate_sha256` without its prefix,
  and `source_sha` is the main commit you dispatched.
- **On failure:**
  - **"Installer version already exists; inspect it and choose a new version"**, **"Installer
    version belongs to another build"** or **"Draft ownership is missing or belongs to another
    build"**: an unpublished draft is tied to the build run that created it, through its
    `Source:` and `Build run:` body lines and its provenance. Only a re-run of that same build
    run can resume it. A fresh dispatch of that version is refused, even from the same
    commit. To rebuild the same version, for example from a newer main, find the draft and
    delete it by id:

    ```sh
    gh api --paginate "repos/$R/releases?per_page=100" \
      --jq '.[] | select(.tag_name == "R4L5-v'"$VERSION"'") | {id, draft, target_commitish}'
    gh api -X DELETE repos/$R/releases/<id>
    ```

    Delete only a release whose `draft` is `true`. A draft has no git tag, so
    `gh release delete --cleanup-tag` would fail on the tag. If the version is already
    published, choose a new version instead.
  - **"Accepted recovery changed; inspect and rebuild before release"**: the live manifest
    moved since the build read it. Find out why before you continue.
  - Other failures in `build_installer` or `draft_release` may be re-run on the same run
    (`gh run rerun $BUILD_RUN --repo $R --failed`), because a re-run keeps its run id and
    so still owns its draft.

### 7. Installer acceptance

```sh
gh workflow run release-check-installer-acceptance.yml --repo $R --ref main \
  -f installer-run-id=$BUILD_RUN \
  -f installer-sha256=<receipt assets["Ruby4Lich5.exe"]> \
  -f lich5-refs=main
```

The `plan` job runs four checks:

- the run is a successful default-branch dispatch of `build-ruby4lich5-installer.yaml`;
- the `ruby4lich5-installer` artifact's `Ruby4Lich5.exe` hashes to `installer-sha256`;
- that hash agrees with `installer-provenance.json`;
- `installer-provenance.json` and `resolution-lock.json` name the same `lich5_commit`.

It also passes the provenance's `recovery_manifest_sha256`, the manifest the draft was
built for, to every leg. The job then lists the legs:

- `installed`: the Lich the installer itself fetched, which is the latest published lich-5
  release;
- `pinned`: the installer contract's `lich5_commit`;
- each ref in `lich5-refs`: space-separated branches, tags or full SHAs. The default is
  `main`. Pass `-f lich5-refs=` for none.

Each leg runs on a clean `windows-latest` runner. It drives the real Inno Setup wizard by UI
Automation (`.github/scripts/drive_installer.ps1`), with the full type, the `LichDR` task and
`C:\Ruby4Lich5`. It then starts that Lich on the installed Ruby against the live manifest.
The probe pins that manifest read to `recovery_manifest_sha256`
(`.github/scripts/manifest_digest_pin.rb`), so a leg passes only on the bytes the draft
names.

- **Record:** the run id, and the legs table in the summary, which gives each leg's lich-5
  commit. Also record the installed Lich version, which the install step logs.
- **Pass:** `plan` and every leg succeed. Each leg ends with "Lich <leg> (...) started with no
  repair on Ruby <version>, manifest sha256:<recovery_manifest_sha256>". "No repair" means the first start loaded every unit, so only one
  `run-*.json` marker exists.
- **On failure:** do not publish.
  - **The wizard failed or timed out, and the `install.log` tail shows "Failed to download
    Lich"**: `fetch-lich.ps1` got a GitHub API error, such as a 403. Attempt 1 of the
    040.005.008 acceptance hit this, and the wizard hung until the 15-minute timeout. The
    check is read-only, so re-run the failed legs:
    `gh run rerun <run id> --repo $R --failed`.
  - **"installer showed a message box ..."**: the box's text is in the error.
  - **"manifest ... is sha256:..., not the expected ..."** or **"Lich read manifest ...,
    not the draft's ..."**: the live manifest is not the one the draft was built for.
    Something was promoted or restored after step 6. Find out what before anything else;
    the draft does not match production.
  - **"startup needed a repair ..." or "Lich did not reach the loaded state"**: the baked gems
    do not satisfy the live manifest. Find the cause. Then rebuild: delete the draft by id as
    in step 6 and repeat steps 6 and 7. If the candidate is wrong, start again at step 1.

### 8. Publish as Latest

Take sole ownership of the write first, as in [Before you start](#before-you-start)
("Manual writes take no lock"): a promote or a replacement draft that starts now can change
what you are about to publish. Then check the draft against the receipt from step 6:

```sh
gh api --paginate "repos/$R/releases?per_page=100" \
  --jq '.[] | select(.tag_name == "R4L5-v'"$VERSION"'") | {id, draft}'
gh api repos/$R/releases/<release_id> \
  --jq '{draft, prerelease, tag_name, target_commitish, assets: (.assets | length)}'
diff <(jq -S .assets build-$BUILD_RUN/installer-release-receipt.json) \
  <(gh api repos/$R/releases/<release_id> --jq '[.assets[] | {(.name): .digest}] | add' | jq -S .) \
  && echo assets match
curl -fsSL https://github.com/$R/releases/download/R4L5-gem-bundle-x64-mingw-ucrt/R4L5-gem-manifest.json | sha256sum
```

The REST release listing can lag. On 2026-12-02 it left out both the new draft and that
day's candidates for some minutes, so the first command printed nothing. If it does, check
through GraphQL, which `gh release list` uses and which includes drafts:

```sh
gh release list --repo $R --limit 100 --json tagName,isDraft,createdAt \
  --jq '.[] | select(.tagName == "R4L5-v'"$VERSION"'")'
```

Expect:

- exactly one release has the tag, and its `id` is the receipt's `release_id`;
- `draft` is `true` and `prerelease` is `false`;
- `tag_name` equals the receipt's `tag`, and `target_commitish` equals its `source_sha`;
- there are exactly 4 assets, and the diff prints `assets match`;
- the live manifest still hashes to `recovery_manifest_sha256`.

Then publish by the receipt's release id, as the coordinator does
(`installer-release.cjs`, `publish`). Publishing by tag could pick up another draft that
carries the same tag:

```sh
gh api -X PATCH repos/$R/releases/<release_id> -F draft=false -f make_latest=true \
  --jq '{id, draft, tag_name}'
```

Read it back by id, then without authentication, and check the tag and the live manifest:

```sh
gh api repos/$R/releases/<release_id> --jq '{id, draft, tag_name, target_commitish}'
curl -fsSL https://api.github.com/repos/$R/releases/latest | jq '{id, tag_name, draft}'
for f in Ruby4Lich5.exe installer-provenance.json; do
  curl -fsSL "https://github.com/$R/releases/latest/download/$f" | sha256sum
done
gh api repos/$R/commits/R4L5-v$VERSION --jq .sha
curl -fsSL https://github.com/$R/releases/download/R4L5-gem-bundle-x64-mingw-ucrt/R4L5-gem-manifest.json | sha256sum
```

- **Record:** the time you published, and the readback results.
- **Pass:**
  - `/releases/latest` returns `id` equal to the receipt's `release_id`, with `draft` false;
  - both downloads hash to the receipt's `assets` values;
  - the release read by id has `draft` false and the receipt's `tag`;
  - the tag resolves to the receipt's `source_sha`;
  - the live manifest still hashes to `recovery_manifest_sha256`. If it does not, a promote
    ran while you published: Latest now disagrees with the live manifest, as in steps 4
    to 8. Hold release communication and find out what was promoted;
  - the asset diff above, run again, still prints `assets match`.
- **On failure:**
  - **The edit returned an error:** read the release by id before you try again; it may
    already be published.
  - **A readback does not match:** hold all release communication. Re-read after a minute,
    because the CDN can lag the API.
  - **Another release became Latest:** treat marking yours again as a new publish decision,
    not a retry. Find out who marked the other release and why; if it was deliberate, for
    example a newer release or a recovery, leave it. Otherwise, repeat the "Manual writes
    take no lock" check, and run the pre-publish commands above again for your
    `release_id`, except that `draft` is now `false`. The live manifest must still hash to
    the receipt's `recovery_manifest_sha256`; if it does not, do not mark this release
    Latest. Only then mark it by id,
    `gh api -X PATCH repos/$R/releases/<release_id> -f make_latest=true`, and repeat the
    whole readback above.

### 9. Sync the checked-in manifest

Open a PR that makes the platform's checked-in manifest a byte-for-byte copy of its new live
manifest. #78 did this for F3, and #87 for 040.005.008. Each platform has one copy:

| Platform | Checked-in copy |
|---|---|
| `x64-mingw-ucrt` | `manifest/R4L5-gem-manifest.json` |
| `aarch64-mingw-ucrt` | `manifest/aarch64-mingw-ucrt/R4L5-gem-manifest.json` |

A new platform's copy goes under `manifest/<platform>/`. The promote summary names the path.
Use the PR title `chore(gems): reconcile <platform> manifest with the promoted live manifest`.
Set `P` to the promoted platform (`x64-mingw-ucrt` or `aarch64-mingw-ucrt`):

```sh
P=x64-mingw-ucrt
F=manifest/R4L5-gem-manifest.json
[ "$P" = x64-mingw-ucrt ] || F="manifest/$P/R4L5-gem-manifest.json"
mkdir -p "$(dirname "$F")"
curl -fsSL -o "$F" \
  "https://github.com/$R/releases/download/R4L5-gem-bundle-$P/R4L5-gem-manifest.json"
sha256sum "$F"
bundle exec rspec
```

- **Pass:** the hash equals `candidate_sha256`, and the suite passes. Some specs compare
  generated output with the checked-in manifest, or build fixtures from it. #87 had to update
  one for the new `self_build_equivalent` flags. #105 had to update two: `sequel` and
  `kramdown` moved from zip units to upstream `.gem` units, and redis moved off 6.0.0. Fix a
  spec like that to read the value from the manifest, and check it still passes against the
  previous copy.
- When both platforms were promoted, one PR can sync both copies (#105).

### 10. Clear lich-5 CI

lich-5's CI job "Windows recovery and installer contract" runs
`.github/scripts/check_r4l5_contract.rb`, and `ci-gate` requires it. The check compares the
Latest installer's provenance with the live manifest. From step 4 until step 8, the two
disagree, so lich-5 CI runs started in that window fail. If the release shipped a lich-5
lockfile change that altered the accepted x64 Windows contract, skip to its bullet below:
re-running old runs can't clear that case. Otherwise,
once Latest is published, re-run main's contract job:

```sh
L=elanthia-online/lich-5
gh run list --repo $L --workflow ci.yml --branch main --limit 1 --json databaseId,headSha,conclusion
gh run view <main run id> --repo $L --json jobs \
  --jq '.jobs[] | select(.name == "Windows recovery and installer contract") | .databaseId'
gh run rerun <main run id> --repo $L --job <job id>
gh run view <main run id> --repo $L --log | grep "R4L5 contract accepted"
```

Then check every PR run created between the two recorded times, the x64 step 4 dispatch and
the step 8 publish (UTC, for example `2026-11-18T02:10:00Z`). The query pages through all
runs in the window, whatever their overall state, and judges each by its contract job
alone (the latest attempt), so runs that failed for other reasons are left alone. It prints
`failed <id>` for a finished run whose contract job failed, and `unsettled <id>` for a run
that is still going and whose contract job has failed or not finished yet. A failed
contract job cannot be re-run until its run finishes. A contract job that exists but has not
completed is `unsettled` even if the run list said the run was done: a re-run attempt can start
between the two reads. A failed API read prints `error`
rather than nothing, so it cannot pass for a clean window:

```sh
runs=$(gh api --paginate "repos/$L/actions/workflows/ci.yml/runs?event=pull_request&created=<x64 step 4 time>..<step 8 time>&per_page=100" \
  --jq '.workflow_runs[] | "\(.id) \(.status)"') || echo "error listing runs"
printf '%s\n' "$runs" | while read -r id status; do
  [ -n "$id" ] || continue
  job=$(gh api --paginate "repos/$L/actions/runs/$id/jobs?per_page=100" \
    --jq '.jobs[] | select(.name == "Windows recovery and installer contract") | "\(.status) \(.conclusion)"') \
    || { echo "error $id"; continue; }
  case "$job" in
    "completed failure") if [ "$status" = completed ]; then echo "failed $id"; else echo "unsettled $id"; fi ;;
    completed*) ;;
    "") [ "$status" = completed ] || echo "unsettled $id" ;;
    *) echo "unsettled $id" ;;
  esac
done
gh run rerun <failed id> --repo $L --failed
```

Re-run each `failed` run, wait for any `unsettled` one, then run the query again. Repeat
until it prints nothing. A contract job that fails again on a re-run after the publish is a
real failure: see **On failure**.

A run created shortly before step 4 can also have failed, if its contract job ran after the
upload. To include those, start the range earlier; the contract-job check still applies.

- **Pass:** main's log reads "R4L5 contract accepted: <n> locked Windows packages; matching
  installer predecessor", and the query prints nothing.
- **When the release shipped a lich-5 lockfile change that altered the accepted x64
  Windows contract** (see
  [Before you start](#before-you-start)): main's contract job fails until that PR merges,
  because main still has the old lock. Every other lich-5 PR fails it too until it gets a
  new run on a merge commit that includes the new lock: a push, "Update branch", or close
  and reopen. Re-running an old run is not enough, because a re-run keeps the run's original
  `GITHUB_SHA`, and for a pull request that is the merge commit built before the lock
  changed; the contract job's plain checkout then reads the old lock. The lockfile PR's own
  re-run is fine, because its lock is the one the new manifest was built from. So: re-run
  the lockfile PR's contract job (that also re-runs `ci-gate`, which depends on it), merge
  the PR once it passes, and check main's run for the merge commit. Then, for each PR whose
  contract job failed from the x64 step 4 dispatch until that merge and that is still open,
  check the contract job on its new run. Before closing out, check each affected open PR's
  current contract result, so a run that started before the merge and finished after it
  isn't missed. Close out when main and those results pass; the window query above won't
  clear, because the failed runs keep their ids.
- **On failure:** if main still fails after the publish, compare the error with steps 4 and
  8. The live manifest and Latest's `installer-provenance.json`
  (`recovery_manifest_sha256`) must agree.

### Installer-only release

Use this path when only installer inputs change and the live manifest stays as it is, for
example the `fetch-lich.ps1` fix in #90. Nothing is promoted, so steps 1 to 4 and 9 do not
apply, and no lich-5 CI window opens.

1. **Candidate.** Find the candidate whose manifest is live, as in
   [Before you start](#before-you-start) ("Accepted candidate to reuse"). Both digests must
   be equal. Record it as `CANDIDATE`. The build accepts no other candidate: its
   `R4L5-gem-manifest.json` asset must equal the live manifest (`Resolve-AcceptedGemCandidate`
   in `gem-candidate-bundle.ps1`). The installer's RubyInstaller comes from that candidate's
   build metadata, so a change to `config/target-ruby.json` is not installer-only: start at
   step 1.
2. **Version (step 5).** Re-run the proposer run of the PR that made the installer change,
   once it is merged into the main commit you will build. Expect the CI field bumped. The
   Gems field stays unchanged only if the step 5 baseline, the highest-numbered published
   installer, already records the live manifest and contract digests. After a rollback that
   restored an older manifest and marked an older installer Latest, the baseline records
   the newer manifest instead, and a Gems bump is correct. If nothing is bumped, there is
   nothing to release.
3. **Draft, acceptance and publish (steps 6 to 8)**, as written, with one difference in
   step 6: `recovery_manifest_sha256` equals the live manifest's digest without its
   `sha256:` prefix (the first command under step 4's **Pass**), because no promote produced
   a new `candidate_sha256`.
4. **lich-5 CI (step 10).** Only confirm main: the contract check compares Latest's
   `recovery_manifest_sha256` and `runtime_contract_sha256` with the live manifest, and both
   are unchanged. No PR runs need a re-run.

### Rules

- Dispatch only from `main`, with exact SHAs, tags and hashes copied from the recorded
  outputs, never retyped or abbreviated.
- Never re-run a failed promote run or any of its jobs. Find out what is live, then start
  again from inspect (step 4, "On failure").
- Never delete the production bundle ZIP `R4L5-gem-bundle-x64-mingw-ucrt.zip`
  (`sha256:e80213ff...`) on `R4L5-gem-bundle-x64-mingw-ucrt`. Live manifest units still
  download it. Likewise, keep every candidate release that a unit's `artifact.url` names in
  a live manifest, on any platform, or in a rollback that can still be restored. Since
  R4L5-v040.006.009, the aarch64 manifest downloads its GitHub assets from
  `R4L5-gem-bundle-aarch64-mingw-ucrt-candidate-46933408785-1`. Its genesis candidate
  (`R4L5-gem-bundle-aarch64-mingw-ucrt-candidate-44416075824-1`) is still named by that
  promotion's rollback (promote run 46935611336). A rollback is restorable
  while its promote run's `gem-promotion-result` artifact has not expired (30 days, step 4
  "On failure"). It can name candidates that no live manifest does: on 2026-11-19 the
  rollbacks still named `R4L5-gem-bundle-x64-mingw-ucrt-candidate-42439882153-1`. Read the
  live manifests, not the checked-in copies, which lag until step 9 merges. Add a platform
  to the loop when its genesis runs. The command below prints the list only when every read
  succeeds. It skips a result's rollback only when the plan says `"genesis": true`. If it
  exits non-zero or prints a `STOP` line, prune nothing:

  ```sh
  urls=$(
    for p in x64-mingw-ucrt aarch64-mingw-ucrt; do
      m=$(curl -fsSL "https://github.com/$R/releases/download/R4L5-gem-bundle-$p/R4L5-gem-manifest.json") ||
        { echo "STOP: could not download the $p live manifest" >&2; exit 1; }
      printf '%s' "$m" | jq -er '.targets[].units[].artifact.url' ||
        { echo "STOP: could not read the $p live manifest" >&2; exit 1; }
    done
    runs=$(mktemp) || exit 1
    gh api --paginate "repos/$R/actions/artifacts?name=gem-promotion-result&per_page=100" \
        --jq '.artifacts[] | select(.expired | not) | .workflow_run.id' > "$runs" ||
      { echo "STOP: could not list promotion results" >&2; rm -f "$runs"; exit 1; }
    while read -r run; do
      d=$(mktemp -d) || { rm -f "$runs"; exit 1; }
      stop() { echo "STOP: $1 in promotion result $run" >&2; rm -rf "$d" "$runs"; exit 1; }
      gh run download "$run" --repo "$R" -n gem-promotion-result -D "$d" || stop "could not download"
      kind=$(jq -r 'if .genesis == true then "genesis" else "ordinary" end' "$d/promotion-plan.json") ||
        stop "could not read the plan"
      if [ "$kind" != genesis ]; then
        jq -er '.targets[].units[].artifact.url' "$d/rollback/R4L5-gem-manifest.json" ||
          stop "could not read the rollback"
      fi
      rm -rf "$d"
    done < "$runs"
    rm -f "$runs"
  ) && printf '%s\n' "$urls" | sort -u
  ```
- An unpublished installer draft is owned by the build run that created it. To build the same
  version from another run or a newer commit, delete the draft by its release id (step 6).
  Never delete a published release.
- No lich-5 release that ships `lib/accepted_gem_policy.rb` may be published between inspect
  and promote. If one is, promote refuses with "published clients changed after inspection".
  Register the client (supported startup clients), then inspect and promote again. Retention
  counts every published, non-draft lich-5 release, prereleases included
  (`lib/ruby4lich5/published_startup_releases.rb`).
- An ordinary promote binds no environment and waits for no approval (verified on run
  44227967048).
- If an x64 manifest change adds, removes or changes any native package (any `native` line in
  step 2), or the Ruby floors, run the older-Ruby check (step 3) before promote.
- Re-run the version proposal after promote, not before (step 5).
- `gh run watch` can exit non-zero while the run is still going (it did on an API error during
  the 040.006.009 acceptance). Before reading a failure into it, check
  `gh run view <id> --json status,conclusion`, and poll `status` until it is `completed`.
- Publish only after acceptance passes and the draft's assets match
  `installer-release-receipt.json` (steps 7 and 8), and publish by the receipt's
  `release_id`, never by tag.
- Manual writes (a rollback restore, the publish) take no lock. Make sure nobody else is
  releasing and no promote or installer build run is active first (Before you start).

### After the release

- [ ] **Manifest sync PR** opened and green (step 9).
- [ ] **lich-5 CI:** main's contract job re-run and reading "R4L5 contract accepted". The
      step 10 query over the promote-to-publish window, run again after the last re-run,
      prints nothing. For a release that shipped such a lockfile change instead: main's run
      after the lockfile PR merges, and each affected open PR's current contract result,
      pass (step 10).
- [ ] **Issue updates:** post a release record on the tracking issue (#62 so far). Use the
      table in the two earlier records: factory, inspect, older-Ruby check, promote,
      installer, acceptance, publish and the lich-5 contract check, each with its run id and
      result. Add what changed in the live manifest, and any follow-ups such as a failed
      acceptance attempt and its cause. Then update or close the issues the release resolves.
- [ ] **Clean-up:** delete any installer draft you abandoned (by id, step 6). Delete any
      throwaway branch used for the release.

## 1. One-time setup

The coordinator needs no personal access token and no repository or environment secret. Each
job that starts a child workflow asks for `actions: write` on its own run's built-in token,
and that token expires with the job.

It needs two environments, which exist since 2026-11-16:

| Environment | Bound to | Approval means |
|---|---|---|
| `r4l5-recovery-promotion` | `promote_and_build` | promote the inspected candidate and build the installer draft |
| `r4l5-installer-latest` | `approve_latest` | acceptance passed; publish the draft as Latest |

Each must have exactly one required-reviewers rule whose reviewers are all named repository
administrators, as users. A team is refused, even a visible one. The coordinator checks both
environments before it builds anything (`InstallerRelease#environment`), and the aarch64
genesis promotion checks `r4l5-recovery-promotion` the same way, so changing either
reviewer list affects both. Restrict deployment branches to `main`. To check them:

```sh
for e in r4l5-recovery-promotion r4l5-installer-latest; do
  gh api repos/$R/environments/$e \
    --jq '{name, rules: [.protection_rules[] | {type, reviewers: [.reviewers[]? | {type, login: .reviewer.login}]}],
           branches: .deployment_branch_policy}'
done
gh secret list --repo $R
```

Expect one `required_reviewers` rule per environment, every reviewer of type `User`, and no
secrets. Nothing else is set up: a repository whose default workflow token is read-only still
works, because the two dispatching jobs ask for `actions: write` explicitly.

### Coordinator dispatches

GitHub records a run that the built-in token starts as `github-actions[bot]`, not as the
administrator who started the coordinator. So the child workflows' first step,
`.github/actions/require-admin-dispatch`, accepts two kinds of dispatch, both through
`InstallerRelease#authorizeDispatch` in `.github/scripts/installer-release.cjs`:

- **A manual dispatch**, exactly as before: a `workflow_dispatch` whose actor and rerun actor
  are both repository administrators. `release-request` is then only a label.
- **A coordinator dispatch**: actor and rerun actor are both `github-actions[bot]`, and
  `release-request` is `r4l5-release-<run id>-1-<phase>`, naming the coordinator run. The
  child reads that run and requires:
  - this repository's `.github/workflows/release-installer.yml`, dispatched
    (`workflow_dispatch`) from the default branch;
  - started and, if re-run, re-run by repository administrators;
  - its first attempt, still `in_progress`, at the child's exact commit;
  - the phase the coordinator sends to this workflow: `factory` to the gem factory,
    `inspect` or `promote` (matching `mode`) to the promotion workflow, `installer` to the
    installer build;
  - the child on the default branch, on its own first attempt, with `platform` x64 and
    `genesis` off;
  - for `promote`, a recorded `r4l5-recovery-promotion` approval on the coordinator run,
    checked by the same `InstallerRelease#approval` that the coordinator and genesis use;
  - for `promote` and `installer`, inputs equal to the coordinator's own `release-request`
    artifact: the candidate tag and its three hashes, or the candidate tag and installer
    version.

  A mix, such as an administrator re-running a child the coordinator started, is refused.
  Start a fresh coordinator run instead.

**What a child accepts from the coordinator.** Every child input is bound to what the
coordinator chose:

- **Factory:** before dispatching it, the coordinator uploads a `factory-request` artifact
  (`factory-request.json`: the commit, `lich5-commit` and `accepted-candidate-tag` from its
  own inputs). The factory child requires its `lich5-commit` and `accepted-candidate-tag` to
  equal that file, `publish` to be true, and every other input (`version-overrides`,
  `runtime-gems`, the RubyInstaller and Ruby-GNOME versions, `diagnostic-mkmf-logs`,
  `platform`, `genesis`) to be absent or at its default. An input added to the factory later
  is refused until the check lists it.
- **Promote and installer:** the inputs must equal the coordinator's `release-request.json`
  artifact, and promote also needs the coordinator run's recorded `r4l5-recovery-promotion`
  approval.

**Known limit.** GitHub does not tell a run which run dispatched it. Any workflow in this
repository whose token has `actions: write`, on any branch, could dispatch a child from
`main` that names a coordinator run while that run is in progress. The child still runs
`main`'s code, with its inputs bound as above. What it can reach:

- while the coordinator builds or inspects: an extra read-only inspection, of any candidate
  tag; or an extra factory build, which publishes an extra candidate prerelease, but only
  from the `lich5-commit` and reuse tag the coordinator's administrator chose;
- after the recovery approval: a second promotion or installer build with exactly the inputs
  the administrators approved.

Whichever of two identical children runs first wins. A repeated promotion of the now-live
candidate refuses, because its `live-sha256` no longer matches, and a second build of the same
installer version is refused by draft ownership. If the extra child gets there first (it wins
the promotion concurrency queue, or creates the installer draft first), it is the
coordinator's own child that fails. The live manifest or draft then still holds exactly the
approved bytes, so this stops the release but changes nothing that wasn't approved; section 3
says how to continue.

It cannot promote a candidate, build an installer version, or build a candidate from inputs
that the coordinator's administrators did not choose. Only someone who can push a branch to this repository can run
such a workflow; a pull request from a fork gets a read-only token.

## 2. Cutting a release

The coordinator releases x64 only. For a release that also promotes aarch64, see
[Both platforms with the coordinator](#both-platforms-with-the-coordinator). For an
installer-only release, use the [manual path](#installer-only-release): the coordinator
always builds and promotes a new candidate.

Before you start, take the lich-5 commit (`LICH5`) and, for reuse, the live candidate
(`ACCEPTED`) from [Before you start](#before-you-start), and choose the version as in
[section 4](#4-choosing-the-installer-version). Then:

```sh
gh workflow run release-installer.yml --repo $R --ref main \
  -f lich5-commit=$LICH5 -f installer-version=$VERSION -f accepted-candidate-tag=$ACCEPTED
```

Omit `accepted-candidate-tag` for a full build (manual step 1 says when one is required).
Don't push to `main` until the coordinator has dispatched its last child: each dispatch
refuses a moved `main` ("Default branch moved; start a fresh release request"), and every
child must run the coordinator's commit.

The run has five jobs. Each child it starts is titled `r4l5-release-<run id>-1-<phase>`, and
the run summary links each one.

1. **`preflight_version`** refuses a version that is already a tag, a draft or a release.
2. **`prepare`** checks both environments, dispatches the factory (manual step 1) and waits
   for it, then dispatches inspect (manual step 2) and waits for it. Its summary shows the
   inspected `promotion-plan.json`, and it uploads `release-request.json`.
3. **`promote_and_build`** waits for `r4l5-recovery-promotion`. Before you approve:
   - review the plan in `prepare`'s summary, as in manual step 2 (**Record** and **Pass**),
     including the `native` query on the inspect run's `gem-promotion-preparation` artifact;
   - run the older-RubyInstaller check (manual step 3) on the candidate when step 3 says so,
     and wait for it to pass.

   On approval it dispatches promote (manual step 4) with the inspected hashes, then the
   installer build (manual step 6), and uploads the draft's
   `installer-release-receipt.json`.
4. **`approve_latest`** waits for `r4l5-installer-latest`. Before you approve, run
   installer acceptance (manual step 7) on the installer build run the summary links, and
   wait for it to pass. Re-run the version proposal (manual step 5) now too; see
   [section 4](#4-choosing-the-installer-version).
5. **`publish_latest`** publishes the draft by its release id and reads it back as Latest
   (manual step 8). It holds the `gem-manifest-promotion-x64-mingw-ucrt` concurrency group,
   so unlike a manual publish it cannot race a promote or another draft.

Then, as for a manual release: sync the checked-in manifest (step 9), clear lich-5 CI
(step 10) and work through [After the release](#after-the-release). Record the coordinator
run id and each child run id.

### Both platforms with the coordinator

The coordinator does not touch aarch64. Run aarch64's steps 1, 2 and 4 by hand, as in
[Both platforms](#both-platforms), around the coordinator:

- Dispatch the aarch64 factory and inspect alongside the coordinator's `prepare` job.
- Approve `r4l5-recovery-promotion` only after the aarch64 inspect has passed, so a failing
  aarch64 build does not leave x64 promoted alone.
- After the coordinator's x64 promote child succeeds, dispatch the aarch64 promotion by
  hand with its own inspected hashes. Check only for competing aarch64 work
  (`promote-gem-candidate.yml` runs with `platform=aarch64-mingw-ucrt`). The coordinator
  run and its installer build are expected to be in progress at this point, and they use
  the x64 concurrency group, not aarch64's. Keep the empty-result "Manual writes take no
  lock" check for direct manual writes such as a rollback restore or publish.

## 3. If a run fails

Never re-run the coordinator or any job in it. Every job refuses a second attempt ("Start a
fresh release request instead of rerunning ..."), and so does every child the coordinator
started. Find out what changed, then continue by hand or start a fresh coordinator run.

- **`preflight_version`**: the version is taken. Choose another (section 4) and start again.
- **`prepare`**, or an approval rejected at `promote_and_build`: nothing in production
  changed. The factory may have published a candidate prerelease; keep it if it's named
  anywhere (see Rules), otherwise it can be deleted. Fix the cause and start a fresh run.
- **The promote child failed**: follow manual step 4 "On failure" to find out what is live
  and whether to restore the rollback. Then start again from a fresh coordinator run, or by
  hand from inspect.
- **The installer child failed, or acceptance failed and you rejected
  `r4l5-installer-latest`**: the candidate is already promoted. Don't start a fresh
  coordinator run, which would build and promote another candidate. Continue by hand from
  manual step 6 with the same candidate. A draft for that version may belong to the failed
  installer child or to another build (a manual build can create it first). Delete one
  only after its body's `Source:` and `Build run:` lines name the failed child's commit
  and run, and its release ID and draft state are what you expect (manual step 6, "On
  failure"). If ownership differs or is unclear, leave the draft and coordinate with
  whoever started that build.
- **A child timed out** ("... timed out: <url>; inspect before starting another request"):
  the coordinator stops polling after 180 minutes, but the child may still be running. Open
  the child run and wait for it to finish before deciding which case above applies.
- **`publish_latest` failed**: read `publication-status.json` in the
  `published-installer-receipt` artifact. `not-published` means the job did not attempt
  the write. It is recorded before the job rechecks the administrator approval, draft
  identity, assets and live manifest, so it does not mean those checks passed. Read the
  job's error and resolve that check first: for example, a lost `r4l5-installer-latest`
  approval needs a fresh approval, which manual step 8 does not check for you. Only then
  publish by hand (manual step 8). `publication-uncertain` or
  `published-unverified` means the write may have happened: check the release by id and
  Latest, as in manual step 8, before doing anything else. The write is never retried.
- **"... must be a repository administrator", "... requires configured administrator
  reviewers"**: an environment's reviewer rule or a reviewer's role changed. Fix the setup
  (section 1) and start a fresh run.
- **A child refuses its dispatch** ("Release request ...", "Input ... is not one the release
  coordinator sends", "... factory request ..."): the child could not verify the coordinator
  run or its inputs. Most often `main` moved, or the coordinator run was re-run or cancelled.
  Start a fresh coordinator run.
- **The coordinator's own promote or installer child lost to a duplicate** (see "Known
  limit"): its promotion refuses on `live-sha256`, or its draft refuses on ownership, while
  another run of the same workflow with the same `release-request` succeeded. Treat that as
  suspicious: find which workflow dispatched the duplicate, and tell the other
  administrators. Then check what is live:
  - **Promotion:** if the live manifest's digest equals the approved `candidate_sha256` (in
    the coordinator's `release-request` artifact), the approved candidate is promoted.
    Continue by hand from manual step 5 with that candidate; don't start a fresh coordinator
    run, which would build and promote another.
  - **Installer draft:** the draft belongs to the duplicate run. Delete it by id (manual step
    6, "On failure") and build the installer by hand from manual step 6 with the same
    candidate and version.

## 4. Choosing the installer version

The coordinator takes the version when it starts, before it promotes. So the version
proposal (manual step 5) can't run first: before the promote, it compares against the old
live manifest. Apply its rules by hand instead, from the same baseline, the highest-numbered
published installer:

- **Ruby:** `ruby_abi` from `config/target-ruby.json`, without the dot and padded to three
  digits (`040`).
- **Gems:** add 1. A coordinator run always promotes a new candidate, so the live manifest
  will differ from the baseline's `recovery_manifest_sha256`.
- **CI:** add 1 if the baseline's `ruby_installer_version` differs from
  `config/target-ruby.json`, or if an installer input changed between the baseline's
  `installer_source_sha` and the `main` commit you will dispatch (manual step 5 lists the
  inputs and the compare command).

Each counter starts from the baseline's tag, not Latest's. Never reuse a published version.

Then confirm it while `approve_latest` waits: re-run the proposer as in manual step 5, now
that the promote is live. If it proposes another version, reject `r4l5-installer-latest`,
delete the draft by id, and build, accept and publish the proposed version by hand (manual
steps 6 to 8).
