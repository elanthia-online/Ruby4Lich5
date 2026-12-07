#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'digest'
require_relative '../lib/ruby4lich5/recovery_consumers'
require_relative '../lib/ruby4lich5/recovery_receipts'
require_relative '../lib/ruby4lich5/runtime_smoke'
require_relative '../lib/ruby4lich5/verified_https'
require_relative '../lib/ruby4lich5/recovery_sequence'
require_relative '../lib/ruby4lich5/ruby_inventory'
require_relative '../lib/ruby4lich5/supported_startup_policy'
require_relative '../lib/ruby4lich5/startup_groups'
require_relative '../lib/ruby4lich5/startup_set_recovery'

abort "Usage: #{$PROGRAM_NAME} <consumer> <context_json> <receipt_json>" unless ARGV.size == 3
key, context_path, receipt_path = ARGV
begin
  raise 'recovery acceptance requires Windows RubyInstaller' unless Gem.win_platform?

  context = JSON.parse(File.read(context_path, encoding: 'bom|utf-8'))
  bytes = File.binread(File.expand_path(context.fetch('manifest_path'), File.dirname(context_path)))
  expected_digest = context.fetch('candidate_sha256')
  raise 'candidate manifest changed before smoke' unless "sha256:#{Digest::SHA256.hexdigest(bytes)}" == expected_digest

  # An unknown name selects no consumer, so it may not skip either.
  raise ArgumentError, "unknown recovery consumer #{key.inspect}" unless Ruby4Lich5::RecoveryConsumers.known?(key)

  # A consumer outside the approved platform scope loads no consumer code and
  # recovers nothing. It leaves a skip marker, which is not a receipt, so the
  # recover job's wait completes; the receipt check never accepts one.
  unless Ruby4Lich5::RecoveryReceipts.required_consumers(context).include?(key)
    policy = Ruby4Lich5::SupportedStartupPolicy
    platform = policy.candidate_platform(policy.candidate_contract(bytes))
    unless context.dig('supported_startup_policy', 'platform_scope', 'platform') == platform
      raise "#{key} is not a required consumer and the candidate platform has no approved scope"
    end
    File.write(receipt_path, JSON.pretty_generate('schema' => 1, 'consumer' => key, 'skipped' => true, 'platform' => platform, 'candidate_sha256' => expected_digest))
    puts "#{key} consumer is out of scope for #{platform}; no recovery run and no receipt."
    exit 0
  end

  # A startup set (ranged-default, ranged-default-gtk) runs the ranged
  # consumer's sealed source the way that release's Windows startup does:
  # GemCheck.verify_windows! for one group set (StartupSetRecovery).
  startup_set = Ruby4Lich5::RecoveryReceipts.startup_sets(context).find { |set| set.fetch('id') == key } if context.key?('ranged_consumer')
  ranged = key == 'ranged' || startup_set
  consumer = Ruby4Lich5::RecoveryConsumers.entry(key, context: context)
  require consumer.fetch('absolute_path')
  lock = Ruby4Lich5::ResolutionLock.from_h(JSON.parse(File.read(File.expand_path(context.fetch('lock_path'), File.dirname(context_path)), encoding: 'bom|utf-8')))
  raise 'wrong RubyInstaller version or platform' unless RUBY_VERSION == lock.ruby_installer_version.split('-').first && Gem::Platform.local.to_s == lock.platform

  manifest = JSON.parse(bytes)
  target = manifest.fetch('targets').find { |item| item['ruby_abi'] == lock.ruby_abi && item['platform'] == lock.platform }
  raise 'candidate lacks the selected runtime target' unless target

  if ranged
    source_directory = File.expand_path('..', File.dirname(consumer.fetch('absolute_path')))
    # Also checks the sealed lib/gemcheck.rb against the reviewed copy.
    policy_digest = Ruby4Lich5::SupportedStartupPolicy.verify!(manifest_bytes: bytes, context: context, source_directory: source_directory)
    if startup_set && Ruby4Lich5::StartupGroups.sets_for(File.join(source_directory, 'lib/gemcheck.rb')) != context.fetch('ranged_startup_sets')
      raise 'candidate startup checker derives different startup sets than inspection recorded'
    end
    target = target.merge('units' => Lich::RecoveryUnitPolicy.select(target, context.fetch('lich_version')))
  else
    units = target.fetch('units').reject { |unit| unit.key?('lich_versions') }
    first_matches = units.flat_map { |unit| unit.fetch('members') }.uniq.map { |name| units.find { |unit| unit.fetch('members').include?(name) } }.uniq
    target = target.merge('units' => first_matches)
  end
  packages = target.fetch('units').flat_map { |unit| unit.fetch('packages') }
  names = target.fetch('units').flat_map { |unit| unit.fetch('members') }.uniq
  pending_path = "#{receipt_path}.pending"
  resumed = File.file?(pending_path)
  if resumed
    pending = JSON.parse(File.read(pending_path))
    unless pending['state'] == 'awaiting-restart' && pending['candidate_sha256'] == expected_digest && pending['consumer'] == key && pending['parent_pid'] != Process.pid
      raise 'invalid native recovery restart state'
    end
  else
    Ruby4Lich5::RuntimeContract.require_promotable!(lock)
    Ruby4Lich5::RubyInventory.verify_contract!(lock.contract)
    raise 'clean recovery runner contains preinstalled application gems' if packages.any? { |package| !Gem::Specification.find_all_by_name(package.fetch('name')).empty? }
    pending = { 'consumer' => key, 'candidate_sha256' => expected_digest, 'native_restarts' => 0 }
  end
  pending['state'] = 'preparing'
  pending['parent_pid'] = Process.pid
  File.write(pending_path, JSON.generate(pending))
  fetch = lambda do |url|
    result = Ruby4Lich5::VerifiedHttps.read(url)
    if url == context.fetch('manifest_url') && "sha256:#{Digest::SHA256.hexdigest(result)}" != expected_digest
      raise 'remote manifest changed since inspection'
    end
    result
  end
  recovery = Lich::DependencyRecovery.new(manifest_url: context.fetch('manifest_url'), temp_dir: File.dirname(receipt_path), http_get: fetch, **(ranged ? { lich_version: context.fetch('lich_version') } : {}))
  target.fetch('units').each { |unit| recovery.send(:validate_unit!, unit) }
  if startup_set
    require File.join(source_directory, 'lib/accepted_gem_policy.rb')
    roots = Lich::RuntimeGemContract.new(gemfile: File.binread(File.join(source_directory, 'Gemfile')), groups: startup_set.fetch('groups').map(&:to_sym)).roots
    result = Ruby4Lich5::StartupSetRecovery.run(recovery: recovery, policy: Lich::AcceptedGemPolicy.new(recovery: recovery), roots: roots,
                                                pending: pending, pending_path: pending_path, lock: lock,
                                                supplied: target.fetch('contract').fetch('ruby_inventory').fetch('gems').keys)
    exit 0 if result == :restarting
    receipt = {
      'schema' => 1, 'consumer' => key, 'consumer_commit' => consumer.fetch('commit'), 'consumer_sha256' => consumer.fetch('sha256'),
      'candidate_sha256' => expected_digest, 'change_sha256' => context.fetch('change_sha256'),
      'source_sha' => context.fetch('source_sha'), 'assets' => context.fetch('assets'),
      'ruby_installer_version' => lock.ruby_installer_version, 'ruby_archive_digest' => context.fetch('ruby_archive_digest'),
      'groups' => startup_set.fetch('groups'), 'covered_roots' => result.fetch(:covered_roots),
      'supplied_roots' => result.fetch(:supplied_roots), 'members' => result.fetch(:members),
      'native_restart' => true, 'success' => true, 'supported_startup_policy_sha256' => policy_digest
    }
    File.write(receipt_path, JSON.pretty_generate(receipt))
    exit 0
  end
  # The ranged consumer's Windows startup (GemCheck.verify_windows!) repairs the
  # whole pending plan in one deferred replacement and always restarts; mirror
  # those exact arguments. Older consumers keep one native unit per recovery.
  single_transaction = key == 'ranged'
  startup_options = single_transaction ? { force: true, restart: true, preserve_newer: true } : {}
  while (batch = Ruby4Lich5::RecoverySequence.next_plan(recovery, names, single_transaction: single_transaction,
                                                                         completed_restarts: pending.fetch('native_restarts')))
    # Call below consent UI, retaining real download, verification, installation,
    # GTK helper, parent-exit wait and restart. The restarted program is this probe.
    result = recovery.recover(names, plan: batch, **startup_options)
    raise "recovery failed: #{result.error}" unless result.success?
    if result.restart_required
      pending['state'] = 'awaiting-restart'
      pending['native_restarts'] += 1
      File.write(pending_path, JSON.generate(pending))
      exit 0
    end
    unless batch.units.flat_map { |unit| unit.fetch('packages') }.all? { |package| !Gem::Specification.find_all_by_name(package.fetch('name'), "= #{package.fetch('version')}").empty? }
      raise 'recovery returned without registering the requested package versions'
    end
  end
  restart_used = pending.fetch('native_restarts').positive?
  if Ruby4Lich5::SmokeContract.for_lock(lock).fetch('gtk') && !restart_used
    raise 'GTK recovery did not exercise its native helper and restart'
  end
  packages.each do |package|
    Gem::Specification.find_by_name(package.fetch('name'), "= #{package.fetch('version')}")
  end
  Ruby4Lich5::RuntimeSmoke.run!(lock, versions: packages.to_h { |package| [package.fetch('name'), package.fetch('version')] })
  receipt = {
    'schema' => 1, 'consumer' => key, 'consumer_commit' => consumer.fetch('commit'), 'consumer_sha256' => consumer.fetch('sha256'),
    'candidate_sha256' => expected_digest, 'change_sha256' => context.fetch('change_sha256'),
    'source_sha' => context.fetch('source_sha'), 'assets' => context.fetch('assets'),
    'ruby_installer_version' => lock.ruby_installer_version, 'ruby_archive_digest' => context.fetch('ruby_archive_digest'),
    'members' => names.sort, 'native_restart' => restart_used, 'success' => true
  }
  receipt['supported_startup_policy_sha256'] = policy_digest if ranged
  File.write(receipt_path, JSON.pretty_generate(receipt))
rescue StandardError, LoadError => e
  File.write("#{receipt_path}.error", "#{e.class}: #{e.message}\n") if receipt_path
  warn "ERROR: #{e.class}: #{e.message}"
  exit 1
end
