#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require_relative '../lib/ruby4lich5/promotion_plan'
require_relative '../lib/ruby4lich5/smoke_contract'
require_relative '../lib/ruby4lich5/supported_startup_policy'

abort "Usage: #{$PROGRAM_NAME} <preparation_directory> <repository> <inspect|promote> [genesis]" unless [3, 4].include?(ARGV.size)
directory, repository, mode, kind = ARGV
begin
  raise ArgumentError, 'mode must be inspect or promote' unless %w[inspect promote].include?(mode)
  raise ArgumentError, 'the optional fourth argument must be genesis' unless kind.nil? || kind == 'genesis'

  genesis = kind == 'genesis'
  live_path = File.join(directory, 'live/R4L5-gem-manifest.json')
  # Genesis has no predecessor: Prepare-GemPromotion -Genesis proved the
  # production release absent and acquired no live bytes, so none may exist.
  raise ArgumentError, 'genesis inspection must not hold predecessor bytes' if genesis && File.exist?(live_path)

  release = JSON.parse(File.read(File.join(directory, 'candidate-release.json'), encoding: 'bom|utf-8'))
  raise ArgumentError, 'candidate must be published for public recovery' unless release['isDraft'] == false

  manifest_path = File.join(directory, 'candidate/R4L5-gem-manifest.json')
  lock_path = File.join(directory, 'bundle/resolution-lock.json')
  lock = Ruby4Lich5::ResolutionLock.from_h(JSON.parse(File.read(lock_path, encoding: 'bom|utf-8')))
  Ruby4Lich5::RuntimeContract.require_promotable!(lock)
  Ruby4Lich5::SmokeContract.for_lock(lock)
  plan_inputs = {
    candidate_bytes: File.binread(manifest_path), candidate_tag: release.fetch('tagName'), repository: repository,
    assets: release.fetch('assets'), source_sha: release.fetch('targetCommitish'),
    supported_startup_policy: Ruby4Lich5::SupportedStartupPolicy.identity(lock.contract, published_releases: Ruby4Lich5::PublishedStartupReleases.capture)
  }
  if genesis
    plan = Ruby4Lich5::PromotionPlan.build_genesis(**plan_inputs)
  else
    plan = Ruby4Lich5::PromotionPlan.build(**plan_inputs, live_bytes: File.binread(live_path))
    rollback_directory = File.join(directory, 'rollback')
    Dir.mkdir(rollback_directory) unless Dir.exist?(rollback_directory)
    File.binwrite(File.join(rollback_directory, 'R4L5-gem-manifest.json'), Ruby4Lich5::PromotionPlan.rollback_bytes(
                                                                             File.binread(live_path), File.binread(manifest_path)
                                                                           ))
  end
  File.write(File.join(directory, 'promotion-plan.json'), JSON.pretty_generate(plan))
  if mode == 'promote'
    Ruby4Lich5::PromotionPlan.approve!(
      plan, candidate_digest: ENV.fetch('APPROVED_CANDIDATE_DIGEST', ''), live_digest: ENV.fetch('APPROVED_LIVE_DIGEST', ''),
      change_digest: ENV.fetch('APPROVED_CHANGE_DIGEST', '')
    )
  end
  targets = JSON.parse(File.binread(manifest_path)).fetch('targets')
  raise ArgumentError, 'this gate requires one runtime target' unless targets.size == 1

  units = targets.first.fetch('units')
  raise ArgumentError, 'candidate manifest contract differs from tested lock' unless targets.first['contract'] == lock.contract
  context = plan.merge(
    'ranged_consumer' => lock.contract.fetch('recovery_consumer'), 'lich_version' => lock.contract.fetch('lich_version'),
    'manifest_path' => 'candidate/R4L5-gem-manifest.json', 'lock_path' => 'bundle/resolution-lock.json',
    'manifest_url' => "https://github.com/#{repository}/releases/download/#{release.fetch('tagName')}/R4L5-gem-manifest.json",
    'ruby_installer_version' => lock.ruby_installer_version,
    'native_restart_required' => units.any? { |unit| unit.fetch('members').include?('gtk3') },
    # GemCheck's startup group sets, each recovered on its own clean runtime
    # as the ranged-<groups> consumer (bin/recovery_smoke.rb).
    'ranged_startup_sets' => Ruby4Lich5::RecoveryConsumers.startup_sets,
    # A startup set's roots RubyInstaller supplies are never recovered members;
    # check_recovery_receipts.rb checks them against this inventory.
    'ruby_inventory_gems' => targets.first.fetch('contract').fetch('ruby_inventory').fetch('gems').keys.sort,
    'ranged_members' => Lich::RecoveryUnitPolicy.select(targets.first, lock.contract.fetch('lich_version')).flat_map { |unit| unit.fetch('members') }.uniq.sort,
    'expected_members' => units.reject { |unit| unit.key?('lich_versions') }.flat_map { |unit| unit.fetch('members') }.uniq.sort,
    'ruby_archive_digest' => JSON.parse(File.read(File.join(directory, 'bundle/gem-build-metadata.json'), encoding: 'bom|utf-8')).fetch('ruby_archive_digest')
  )
  File.write(File.join(directory, 'gate-context.json'), JSON.pretty_generate(context))
  puts JSON.pretty_generate(plan)
rescue StandardError => e
  warn "ERROR: #{e.class}: #{e.message}"
  exit 1
end
