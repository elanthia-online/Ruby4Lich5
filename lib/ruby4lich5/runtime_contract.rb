# frozen_string_literal: true

require 'json'
require 'digest'
require_relative '../../vendor/lich5/runtime_gem_contract'
require_relative 'target_platform'
require_relative 'reviewed_archive_reader'
require_relative 'ruby_floor_baseline'

module Ruby4Lich5
  # Producer side of the shared reader; no independently maintained gem list.
  class RuntimeContract
    Error = Lich::RuntimeGemContract::Error
    READER = File.expand_path('../../vendor/lich5/runtime_gem_contract.rb', __dir__)
    TARGET = File.expand_path('../../config/target-ruby.json', __dir__)

    attr_reader :data, :resolved, :pins, :roots, :registry

    def initialize(source_directory:, commit:, inventory:, registry:, gtk_version:, overrides: {}, selection: nil, target: JSON.parse(File.read(TARGET)),
                   platform: TargetPlatform.current.name, baseline: nil)
      @registry = registry
      raise Error, 'lich-5 input requires a full commit SHA' unless commit.is_a?(String) && commit.match?(Lich::RuntimeGemContract::COMMIT)
      source_reader = File.join(source_directory, 'lib/runtime_gem_contract.rb')
      unless File.file?(source_reader) && Digest::SHA256.file(source_reader).hexdigest == Digest::SHA256.file(READER).hexdigest
        raise Error, 'selected lich-5 reader differs from the reviewed vendored reader'
      end
      reader = @reader = Lich::RuntimeGemContract.new(gemfile: File.binread(File.join(source_directory, 'Gemfile')),
                                                      lockfile: File.binread(File.join(source_directory, 'Gemfile.lock')), platform: platform)
      unless inventory['ruby_version'] == target.fetch('ruby_installer_version').split('-').first && inventory['platform'] == platform && inventory['ruby_abi'] == target.fetch('ruby_abi')
        raise Error, 'measured RubyInstaller inventory differs from target-ruby.json'
      end
      policy_path = File.join(source_directory, 'lib/recovery_unit_policy.rb')
      unless File.file?(policy_path) && File.binread(policy_path) == File.binread(File.expand_path('../../vendor/lich5/recovery_unit_policy.rb', __dir__))
        raise Error, 'selected lich-5 range policy differs from reviewed source'
      end
      lich_version = File.read(File.join(source_directory, 'lib/version.rb'))[/^LICH_VERSION = '([^']+)'/, 1]
      raise Error, 'candidate has no valid Lich version' unless lich_version && Gem::Version.correct?(lich_version)
      recovery_digest = Digest::SHA256.file(File.join(source_directory, 'lib/dependency_recovery.rb')).hexdigest
      reviewed_recovery = File.expand_path('../../vendor/lich5/dependency_recovery-ranged.rb', __dir__)
      raise Error, 'selected lich-5 recovery differs from reviewed range consumer' unless recovery_digest == Digest::SHA256.file(reviewed_recovery).hexdigest
      # The startup checker decides which roots each startup recovers, and the
      # ranged recovery gate derives its startup sets from the reviewed copy.
      gemcheck = File.join(source_directory, 'lib/gemcheck.rb')
      unless File.file?(gemcheck) && Digest::SHA256.file(gemcheck).hexdigest == Digest::SHA256.file(File.expand_path('../../vendor/lich5/gemcheck-ranged.rb', __dir__)).hexdigest
        raise Error, 'selected lich-5 startup checker differs from reviewed gemcheck'
      end
      raise Error, 'selected lich-5 archive reader differs from reviewed source' unless ReviewedArchiveReader.matches?(source_directory)
      # +inventory+ is the build installer's exact capture. The contract
      # publishes the reviewed baseline's gems as the RubyInstaller floors
      # instead, and resolves, plans and digests against those; see
      # RubyFloorBaseline.
      measured = inventory
      begin
        baseline ||= RubyFloorBaseline.entry(platform)
        RubyFloorBaseline.require_lich_ruby!(source_directory, baseline)
        inventory = RubyFloorBaseline.floors(measured, baseline)
      rescue RubyFloorBaseline::Error => e
        raise Error, e.message
      end
      @resolved = reader.resolve(inventory)
      expected = resolved.fetch('packages')
      excluded = inventory.fetch('gems').keys | registry.names_for_role('gtk') | registry.names_for_role('tooling')
      locked = reader.locked_packages.reject { |name, _spec| excluded.include?(name) }
      runtime_roots = reader.roots.keys & expected.keys
      expected_roots = runtime_roots + (registry.bundle_default_roots.include?('gtk3') ? ['gtk3'] : [])
      unless registry.bundle_default_roots.sort == expected_roots.sort
        raise Error, "registry roots differ from selected lich-5 roots: required=#{expected_roots.sort.inspect}, registered=#{registry.bundle_default_roots.sort.inspect}"
      end
      raise Error, 'GTK version has no reviewed immutable source' unless target.fetch('gtk_sources').key?(gtk_version)
      unless overrides.is_a?(Hash) && overrides.all? { |name, version| locked.key?(name) && version.is_a?(String) && !version.empty? && Gem::Version.correct?(version) }
        raise Error, 'overrides must map locked non-GTK names to explicit versions'
      end
      obsolete = JSON.parse(File.read(File.expand_path('../../config/gem-lifecycle.json', __dir__))).fetch('units').keys
      defaults = obsolete.include?('gtk3-runtime') ? expected_roots - ['gtk3'] : expected_roots
      selected = selection.nil? || selection.empty? ? defaults : selection
      raise Error, 'selection may only name registry roots' unless (selected - expected_roots).empty? && !selected.empty? && selected.uniq == selected
      @pins = locked.transform_values { |spec| spec.fetch('version') }.merge(overrides)
      @roots = selected.to_h { |name| [name, name == 'gtk3' ? gtk_version : pins.fetch(name)] }
      @data = {
        'schema' => 2, 'lich5_commit' => commit, 'lich_version' => lich_version,
        'recovery_consumer' => { 'commit' => commit, 'sha256' => recovery_digest, 'policy_sha256' => Digest::SHA256.file(policy_path).hexdigest }, 'gemfile_sha256' => reader.gemfile_sha256, 'lock_sha256' => reader.lock_sha256,
        'ruby_installer_version' => target.fetch('ruby_installer_version'),
        'reader_sha256' => Digest::SHA256.file(READER).hexdigest,
        'ruby_inventory' => inventory, 'measured_ruby_inventory' => measured, 'expected_packages' => expected, 'locked_packages' => locked, 'bundled_comparison' => resolved.fetch('bundled'),
        'gtk_source' => target.fetch('gtk_sources').fetch(gtk_version).merge('version' => gtk_version),
        'build_roles' => { 'gtk' => selected.include?('gtk3') ? registry.names_for_role('gtk') : [], 'tooling' => selected.include?('gtk3') ? registry.names_for_role('tooling') : [] },
        'overrides' => overrides, 'selection' => selected.sort,
        'promotable' => overrides.empty? && [expected_roots.sort, runtime_roots.sort].include?(selected.sort) && gtk_version == target.fetch('gtk_version')
      }
      record_windows_identity!(expected.keys)
    end

    # The final closure admits GTK-only non-GTK members without binding unused
    # development lock entries. Diagnostic selections remain unpromotable.
    def record_windows_identity!(members)
      data['windows_contract_sha256'] = @reader.windows_contract_digest(
        data.fetch('ruby_inventory'), build_roles: data.fetch('build_roles'), advertised_members: members
      )
    end

    def self.validate!(data, ruby_installer_version:, closure: nil)
      platform = TargetPlatform.current.name
      unless data.is_a?(Hash) && data['schema'] == 2 && data['lich5_commit'].is_a?(String) && data['lich5_commit'].match?(Lich::RuntimeGemContract::COMMIT) &&
             %w[gemfile_sha256 lock_sha256 reader_sha256 windows_contract_sha256].all? { |key| data[key].is_a?(String) && data[key].match?(Lich::RuntimeGemContract::SHA256) } &&
             data['overrides'].is_a?(Hash) && [true, false].include?(data['promotable']) &&
             data['ruby_inventory'].is_a?(Hash) && data.dig('ruby_inventory', 'gems').is_a?(Hash) &&
             data['build_roles'].is_a?(Hash) && data.dig('build_roles', 'gtk').is_a?(Array) &&
             data['ruby_installer_version'] == ruby_installer_version && data.dig('ruby_inventory', 'ruby_version') == ruby_installer_version.split('-').first &&
             data.dig('ruby_inventory', 'platform') == platform && data.dig('ruby_inventory', 'ruby_abi') == '4.0' &&
             valid_packages?(data['expected_packages'], platform) && valid_packages?(data['locked_packages'], platform)
        raise Error, 'invalid runtime contract metadata'
      end
      # Contracts built before the floor baseline carry only the exact
      # capture; newer ones must keep it at or above the published floors.
      if data.key?('measured_ruby_inventory')
        RubyFloorBaseline.verify_relation!(data['ruby_inventory'], data['measured_ruby_inventory'])
      end
      if data.key?('recovery_consumer')
        consumer = data['recovery_consumer']
        unless consumer.is_a?(Hash) && consumer['commit'] == data['lich5_commit'] &&
               %w[sha256 policy_sha256].all? { |key| consumer[key].is_a?(String) && consumer[key].match?(Lich::RuntimeGemContract::SHA256) } &&
               data['lich_version'].is_a?(String) && Gem::Version.correct?(data['lich_version'])
          raise Error, 'invalid candidate recovery consumer identity'
        end
      end
      if data['promotable'] && !data['overrides'].empty?
        raise Error, 'override builds must be unpromotable'
      end
      if closure && data['promotable']
        by_name = closure.to_h { |entry| [entry.fetch(:name), entry] }
        missing = data.fetch('expected_packages').keys - by_name.keys
        raise Error, "contract closure is missing #{missing.join(', ')}" unless missing.empty?
        data.fetch('locked_packages').each do |name, spec|
          actual = by_name[name]
          next unless actual
          raise Error, "contract closure version mismatch for #{name}" unless actual && actual.fetch(:version) == spec.fetch('version')
          actual_dependencies = actual.fetch(:runtime_dependencies).to_h { |dep| [dep.fetch(:name), dep.fetch(:requirement)] }
          expected_dependencies = spec.fetch('dependencies').transform_values { |requirements| Gem::Requirement.new(requirements) }
          raise Error, "contract dependency graph mismatch for #{name}" unless actual_dependencies == expected_dependencies
        end
        allowed = data.fetch('locked_packages').keys | data.fetch('ruby_inventory').fetch('gems').keys | data.fetch('build_roles').fetch('gtk')
        unexpected = by_name.keys - allowed
        raise Error, "non-GTK closure packages are absent from the selected Windows lock: #{unexpected.join(', ')}" unless unexpected.empty?
      end
      true
    rescue KeyError, TypeError, ArgumentError, RubyFloorBaseline::Error => e
      raise Error, "invalid runtime contract: #{e.message}"
    end

    def self.valid_packages?(packages, platform)
      packages.is_a?(Hash) && !packages.empty? && packages.all? do |name, spec|
        name.is_a?(String) && spec.is_a?(Hash) && spec['version'].is_a?(String) &&
          Gem::Version.correct?(spec['version']) && ['ruby', platform].include?(spec['platform']) &&
          spec['sha256'].is_a?(String) && spec['sha256'].match?(Lich::RuntimeGemContract::SHA256) &&
          spec['dependencies'].is_a?(Hash) && spec['dependencies'].all? do |child, requirements|
            child.is_a?(String) && requirements.is_a?(Array) && requirements.all? { |value| value.is_a?(String) }
          end
      end
    end
    private_class_method :valid_packages?

    def self.require_promotable!(lock)
      validate!(lock.contract, ruby_installer_version: lock.ruby_installer_version, closure: lock.closure)
      raise Error, 'diagnostic or override build is unpromotable; update the lich-5 lock and rebuild' unless lock.contract.fetch('promotable') && lock.contract.fetch('overrides').empty?
      true
    end

    def report
      edits = data.fetch('overrides').map { |name, version| "#{name}: Gemfile.lock #{data.fetch('locked_packages').fetch(name).fetch('version')} -> #{version}; regenerate platform specs/checksums and dependent constraints" }
      { 'promotable' => data.fetch('promotable'), 'required_lich5_lock_edits' => edits,
        'bundled_comparison' => resolved.fetch('bundled'), 'selected_roots' => roots, 'build_tooling' => data.fetch('build_tooling', {}) }
    end
  end
end
