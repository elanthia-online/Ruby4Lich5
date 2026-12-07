# frozen_string_literal: true

require 'json'
require 'open3'
require 'rbconfig'

# The receipt a real startup-set run writes, built from the real pinned
# Gemfile and each checked-in production manifest, must pass the receipt
# check. The plan comes from the vendored ranged consumer's policy_plan (the
# call AcceptedGemPolicy#check makes) and the split from StartupSetRecovery
# itself. It runs in a separate process because each consumer generation
# defines Lich::DependencyRecovery.
RSpec.describe 'Startup-set receipts from the production manifests' do
  root = File.expand_path('../..', __dir__)

  {
    'x64-mingw-ucrt'     => 'manifest/R4L5-gem-manifest.json',
    'aarch64-mingw-ucrt' => 'manifest/aarch64-mingw-ucrt/R4L5-gem-manifest.json'
  }.each do |platform, manifest|
    it "accepts real #{platform} startup-set receipts, whose RubyInstaller roots are never members" do
      script = <<~'RUBY'
        root, manifest_path, platform = ARGV
        $LOAD_PATH.unshift(File.join(root, 'lib'))
        require 'json'
        require 'tmpdir'
        require File.join(root, 'vendor/lich5/runtime_gem_contract')
        require File.join(root, 'vendor/lich5/recovery_unit_policy')
        require File.join(root, 'vendor/lich5/dependency_recovery-ranged')
        require 'ruby4lich5/recovery_receipts'
        require 'ruby4lich5/startup_set_recovery'
        local = Gem::Platform.new(platform)
        # Select the manifest's Windows target on this host; nothing is downloaded or installed.
        Gem::Platform.define_singleton_method(:local) { |*| local }
        bytes = File.binread(File.join(root, manifest_path))
        target = JSON.parse(bytes).fetch('targets').first
        lich_version = File.read(File.join(root, 'spec/fixtures/lich5-contract/current/lib/version.rb'))[/LICH_VERSION = '([^']+)'/, 1]
        gemfile = File.binread(File.join(root, 'spec/fixtures/lich5-contract/current/Gemfile'))
        inventory = target.fetch('contract').fetch('ruby_inventory').fetch('gems').keys.sort
        recovery = Lich::DependencyRecovery.new(manifest_url: 'https://example.invalid/m.json', http_get: ->(_) { bytes }, lich_version: lich_version)
        policy = Object.new
        policy.define_singleton_method(:check) do |dependencies|
          plan = recovery.policy_plan(dependencies.map(&:name))
          raise plan.error unless plan.success?

          Struct.new(:plan, :needed, :specs).new(plan, [], [])
        end
        policy.define_singleton_method(:activate!) { |_check| true }
        smoke = Object.new
        smoke.define_singleton_method(:run!) { |*_args, **_options| true }
        sets = Ruby4Lich5::RecoveryConsumers.startup_sets
        context = { 'ranged_members' => Lich::RecoveryUnitPolicy.select(target, lich_version).flat_map { |unit| unit['members'] }.uniq.sort,
                    'ruby_inventory_gems' => inventory }
        Dir.mktmpdir do |directory|
          sets.each do |set|
            roots = Lich::RuntimeGemContract.new(gemfile: gemfile, groups: set['groups'].map(&:to_sym)).roots
            result = Ruby4Lich5::StartupSetRecovery.run(recovery: recovery, policy: policy, roots: roots, pending: { 'native_restarts' => 1 },
                                                        pending_path: File.join(directory, 'p'), lock: nil, supplied: inventory, smoke: smoke)
            abort "#{set['id']}: no RubyInstaller-supplied roots" if result[:supplied_roots].empty?
            receipt = { 'groups' => set['groups'], 'members' => result[:members], 'covered_roots' => result[:covered_roots],
                        'supplied_roots' => result[:supplied_roots], 'native_restart' => true }
            Ruby4Lich5::RecoveryReceipts.send(:verify_startup_set!, receipt, set, context)
            puts "#{set['id']}: #{roots.size} roots, #{result[:covered_roots].size} covered, #{result[:supplied_roots].size} supplied, #{result[:members].size} members"
          end
        end
      RUBY
      output, status = Open3.capture2e(RbConfig.ruby, '-e', script, root, manifest, platform)
      expect(status).to be_success, output
      expect(output.lines.grep(/\Aranged-default(-gtk)?: /).size).to eq(2), output
    end
  end
end
