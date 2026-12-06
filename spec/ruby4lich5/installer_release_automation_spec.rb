# frozen_string_literal: true

require 'yaml'
require 'open3'
require 'json'
require_relative '../../vendor/lich5/runtime_gem_contract'

RSpec.describe 'Installer release automation' do
  let(:root) { File.expand_path('../..', __dir__) }
  let(:workflow) { YAML.load_file(File.join(root, '.github/workflows/release-installer.yml')) }

  it 'executes the release state machine and adversarial API/byte probes without network access' do
    files = Dir.glob(File.join(root, 'spec/javascript/*.test.cjs')).sort
    output, status = Open3.capture2e('node', '--test', *files)
    expect(status.success?).to be(true), output
  end

  it 'shares canonical contract hashes with the actual Ruby consumer for supported values' do
    documents = [{ 'schema' => 2, 'roots' => { 'sequel' => ['>= 1'] }, 'inventory' => [{ 'version' => '1.0', 'bundled' => false }] },
                 { 'schema' => 1, 'empty' => {}, 'nothing' => nil, 'text' => [0xe9].pack('U'), 'integer' => 9_007_199_254_740_991 }]
    script = "const {canonical, digest} = require('./.github/scripts/release-common.cjs'); " \
             "const fs = require('node:fs'); process.stdout.write(JSON.stringify(JSON.parse(fs.readFileSync(0, 'utf8')).map(value => digest(Buffer.from(canonical(value))))));"
    output, status = Open3.capture2e('node', '-e', script, stdin_data: JSON.generate(documents), chdir: root)
    expect(status.success?).to be(true), output
    expect(JSON.parse(output)).to eq(documents.map { |document| Lich::RuntimeGemContract.digest(document) })
  end

  it 'requires separate protected approvals for recovery and Latest and never runs on external events' do
    expect(workflow.fetch(true).keys).to eq(['workflow_dispatch'])
    jobs = workflow.fetch('jobs')
    expect(jobs.fetch('promote_and_build').fetch('needs')).to eq('prepare')
    expect(jobs.fetch('promote_and_build').fetch('environment')).to eq('r4l5-recovery-promotion')
    acceptance = jobs.fetch('approve_latest')
    expect(acceptance.fetch('needs')).to eq('promote_and_build')
    expect(acceptance.fetch('environment')).to eq('r4l5-installer-latest')
    expect(acceptance).not_to have_key('concurrency')
    expect(acceptance).not_to have_key('permissions')
    expect(workflow.fetch('permissions')).to eq('contents' => 'read', 'actions' => 'read')
    approval = acceptance.fetch('steps').find { |step| step.fetch('name', '') == 'Verify recorded administrator acceptance' }
    expect(approval.dig('with', 'script')).to include(".approval('r4l5-installer-latest')")
    expect(approval.fetch('with')).not_to have_key('github-token')
    publication = jobs.fetch('publish_latest')
    expect(publication.fetch('needs')).to eq('approve_latest')
    expect(publication).not_to have_key('environment')
    expect(publication.fetch('permissions')).to eq('contents' => 'write', 'actions' => 'read')
    expect(publication.fetch('timeout-minutes')).to eq(20)
    script = publication.fetch('steps').find { |step| step.fetch('name', '') == 'Publish only approved unchanged bytes and verify Latest' }
    expect(script.fetch('timeout-minutes')).to eq(17)
    expect(script.dig('with', 'script')).to include('.publish(receipt)')
    expect(script.fetch('with')).not_to have_key('github-token')
    receipt = publication.fetch('steps').find { |step| step.dig('with', 'name') == 'published-installer-receipt' }
    expect(receipt.fetch('if')).to include('always()')
    expect(receipt.dig('with', 'path')).to include('publication-status.json')
    expect(workflow.dig('concurrency', 'cancel-in-progress')).to be(false)
    jobs.each_value do |job|
      expect(job.fetch('steps')).to include(hash_including('uses' => './.github/actions/require-admin-dispatch', 'with' => { 'default-branch-only' => 'true' }))
    end
  end

  it 'requires draft-visible default-token preflight before the factory job, which dispatches with its own run token' do
    jobs = workflow.fetch('jobs')
    preflight = jobs.fetch('preflight_version')
    expect(preflight.fetch('permissions')).to eq('contents' => 'write')
    expect(preflight.fetch('timeout-minutes')).to eq(5)
    check = preflight.fetch('steps').find { |step| step.fetch('name', '') == 'Check draft and tag identities with the job credential' }
    expect(check.dig('with', 'script')).to include(".preflightVersion(context.payload.inputs['installer-version'])")
    expect(check.fetch('with')).not_to have_key('github-token')
    preparation = jobs.fetch('prepare')
    expect(preparation.fetch('needs')).to eq('preflight_version')
    expect(preparation).not_to have_key('if')
    dispatch = preparation.fetch('steps').find { |step| step.fetch('name', '') == "Build and inspect with this run's dispatch token" }
    expect(dispatch.fetch('with')).not_to have_key('github-token')
    expect(dispatch.dig('with', 'script')).to include('.prepare(context.payload.inputs)')
  end

  # The factory child checks its lich5-commit and accepted-candidate-tag
  # against this artifact, so it must be uploaded before the dispatch.
  it 'uploads the factory request before prepare dispatches the factory' do
    steps = workflow.fetch('jobs').fetch('prepare').fetch('steps')
    record = steps.index { |step| step.dig('with', 'script').to_s.include?('.writeFactoryRequest(context.payload.inputs)') }
    upload = steps.index { |step| step['uses'].to_s.start_with?('actions/upload-artifact@') && step.dig('with', 'name') == 'factory-request' }
    dispatch = steps.index { |step| step.dig('with', 'script').to_s.include?('.prepare(context.payload.inputs)') }
    expect([record, upload, dispatch]).to all(be_a(Integer))
    expect(record).to be < upload
    expect(upload).to be < dispatch
    expect(steps.fetch(upload).fetch('with')).to include('path' => 'factory-request.json', 'if-no-files-found' => 'error')
  end

  it 'stores no dispatch credential: only the two dispatching jobs get actions: write, on their own run token' do
    jobs = workflow.fetch('jobs')
    writers = jobs.select { |_id, job| job.dig('permissions', 'actions') == 'write' }.keys
    expect(writers).to eq(%w[prepare promote_and_build])
    writers.each { |id| expect(jobs.dig(id, 'permissions')).to eq('contents' => 'read', 'actions' => 'write') }
    Dir.glob(File.join(root, '.github/**/*.{yml,yaml,cjs,ps1,rb}')).each do |path|
      text = File.read(path)
      expect(text).not_to include('RELEASE_DISPATCH_TOKEN'), path
      expect(text).not_to match(/github-token:\s*\$\{\{\s*secrets\./), path
    end
    jobs.each_value do |job|
      job.fetch('steps').each { |step| expect(step.fetch('with', {})).not_to have_key('github-token') }
    end
  end

  it 'routes every child job through the shared dispatch check, with the read access a coordinator dispatch needs' do
    action = YAML.load_file(File.join(root, '.github/actions/require-admin-dispatch/action.yml'))
    script = action.dig('runs', 'steps', 0, 'with', 'script')
    expect(script).to include('.authorizeDispatch(', 'GITHUB_WORKFLOW_REF', 'GITHUB_TRIGGERING_ACTOR')
    expect(action.dig('runs', 'steps', 0, 'with')).not_to have_key('github-token')
    %w[ruby4-bundled-gems-suite.yml promote-gem-candidate.yml build-ruby4lich5-installer.yaml].each do |name|
      child = YAML.load_file(File.join(root, '.github/workflows', name))
      guarded = child.fetch('jobs').select do |_id, job|
        job.fetch('steps', []).any? { |step| step['uses'] == './.github/actions/require-admin-dispatch' }
      end
      expect(guarded).not_to be_empty
      guarded.each do |id, job|
        permissions = job.fetch('permissions', child.fetch('permissions'))
        expect(permissions.fetch('actions')).to eq('read'), "#{name}:#{id}"
      end
    end
  end

  it 'assembles a draft only after successful installer output, outside the native execution job' do
    installer = YAML.load_file(File.join(root, '.github/workflows/build-ruby4lich5-installer.yaml'))
    job = installer.fetch('jobs').fetch('draft_release')
    expect(job.fetch('needs')).to eq('build_installer')
    expect(job.fetch('if')).to include('github.event.repository.default_branch')
    expect(job.fetch('permissions')).to include('contents' => 'write')
    expect(installer.fetch('permissions')).to include('contents' => 'read')
    expect(job.fetch('steps')).to include(hash_including('with' => hash_including('name' => 'ruby4lich5-installer', 'digest-mismatch' => 'error')))
    expect(job.fetch('concurrency')).to eq(workflow.dig('jobs', 'publish_latest', 'concurrency'))
    expect(installer.dig('jobs', 'build_installer', 'needs')).to eq('preflight_version')
    version = installer.fetch(true).dig('workflow_dispatch', 'inputs', 'installer-version')
    expect(version.fetch('required')).to be(true)
    expect(version).not_to have_key('default')
  end

  it 'correlates child dispatches without weakening the completed manual factory run guard' do
    %w[ruby4-bundled-gems-suite.yml promote-gem-candidate.yml build-ruby4lich5-installer.yaml].each do |name|
      child = YAML.load_file(File.join(root, '.github/workflows', name))
      expect(child.fetch('run-name')).to include('inputs.release-request')
      expect(child.fetch(true).keys).to eq(['workflow_dispatch'])
    end
    guard = File.read(File.join(root, 'gem-bundle-artifact.ps1'))
    expect(guard).to include("$Run.path -ne '.github/workflows/ruby4-bundled-gems-suite.yml'", "$Run.status -ne 'completed'", "$Run.conclusion -ne 'success'")
  end
end
