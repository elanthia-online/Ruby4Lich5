# frozen_string_literal: true

require 'json'
require 'tmpdir'
require 'ruby4lich5/startup_set_recovery'

# The Windows-only parts (download, the native helper, the restart) run in the
# promotion workflow's recover job. This drives the sequence around them with
# a recorded consumer and policy.
RSpec.describe Ruby4Lich5::StartupSetRecovery do
  let(:roots) { { 'sqlite3' => ['>= 0'], 'gtk3' => ['>= 0'], 'json' => ['>= 0'] } }
  let(:supplied) { %w[json openssl] }
  let(:plan) { Struct.new(:units).new([{ 'members' => %w[sqlite3] }, { 'members' => %w[gtk3 cairo] }]) }
  let(:spec_for) { ->(name, version) { Gem::Specification.new(name, version) } }
  let(:checks) { [] }
  let(:policy) do
    calls = checks
    double('policy').tap do |policy|
      allow(policy).to receive(:check) { |dependencies| calls.shift.call(dependencies) }
      allow(policy).to receive(:activate!)
    end
  end
  let(:result) { Struct.new(:success?, :restart_required, :error).new(true, true, nil) }
  let(:recovery) { double('recovery', recover: result) }
  let(:smoke) { double('smoke', run!: true) }

  def check(needed)
    ->(_deps) { Lich::AcceptedGemPolicy::Check.new(plan: plan, needed: needed, specs: [spec_for.call('sqlite3', '2.10.2'), spec_for.call('gtk3', '4.4.0')]) }
  end

  before do
    stub_const('Lich::AcceptedGemPolicy::Check', Struct.new(:plan, :needed, :specs, keyword_init: true))
  end

  def run(pending, path)
    described_class.run(recovery: recovery, policy: policy, roots: roots, pending: pending, pending_path: path, lock: :lock, supplied: supplied, smoke: smoke)
  end

  it 'repairs as startup does, restarts, then activates and smoke-loads only its roots' do
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'ranged-default-gtk.json.pending')
      pending = { 'native_restarts' => 0 }
      checks << check(%w[sqlite3 gtk3])
      expect(run(pending, path)).to eq(:restarting)
      expect(recovery).to have_received(:recover).with(%w[sqlite3 gtk3], force: true, plan: plan, restart: true, preserve_newer: true)
      expect(policy).to have_received(:check).with([Gem::Dependency.new('sqlite3', '>= 0'), Gem::Dependency.new('gtk3', '>= 0'), Gem::Dependency.new('json', '>= 0')])
      expect(JSON.parse(File.read(path))).to eq('native_restarts' => 1, 'state' => 'awaiting-restart')
      expect(smoke).not_to have_received(:run!)

      checks << check([])
      expect(run(JSON.parse(File.read(path)), path)).to eq(covered_roots: %w[gtk3 sqlite3], supplied_roots: %w[json], members: %w[cairo gtk3 sqlite3])
      expect(policy).to have_received(:activate!).once
      expect(smoke).to have_received(:run!).with(:lock, versions: { 'sqlite3' => '2.10.2', 'gtk3' => '4.4.0' }, only: %w[sqlite3 gtk3 json])
    end
  end

  it 'fails when a clean runtime needs nothing, when no restart is scheduled, or when the restart leaves work' do
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'pending')
      checks << check([])
      expect { run({ 'native_restarts' => 0 }, path) }.to raise_error(/needed no startup repair/)

      checks << check(%w[sqlite3])
      allow(recovery).to receive(:recover).and_return(Struct.new(:success?, :restart_required, :error).new(true, false, nil))
      expect { run({ 'native_restarts' => 0 }, path) }.to raise_error(/did not schedule its required restart/)

      checks << check(%w[sqlite3])
      allow(recovery).to receive(:recover).and_return(Struct.new(:success?, :restart_required, :error).new(false, false, 'download refused'))
      expect { run({ 'native_restarts' => 0 }, path) }.to raise_error(/recovery failed: download refused/)

      checks << check(%w[gtk3])
      expect { run({ 'native_restarts' => 1 }, path) }.to raise_error(/left gtk3 pending after its restart/)
      expect(policy).not_to have_received(:activate!)

      # A root no unit covers and RubyInstaller does not supply.
      roots['orphan'] = ['>= 0']
      checks << check([])
      expect { run({ 'native_restarts' => 1 }, path) }.to raise_error(/orphan are neither recovered nor supplied/)
    end
  end
end
