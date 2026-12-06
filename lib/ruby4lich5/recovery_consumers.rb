# frozen_string_literal: true

require 'json'
require 'digest'
require_relative 'reviewed_archive_reader'
require_relative 'startup_groups'

module Ruby4Lich5
  # Each consumer runs in a separate clean process to keep its namespace intact.
  class RecoveryConsumers
    ROOT = File.expand_path('../..', __dir__)
    CONFIG = File.join(ROOT, 'config/recovery-consumers.json')
    # The reviewed startup checker of the ranged consumer; see StartupGroups.
    RANGED_GEMCHECK = File.join(ROOT, 'vendor/lich5/gemcheck-ranged.rb')

    # The ranged consumer's startup sets, one recovery consumer each
    # (ranged-default, ranged-default-gtk), derived from the reviewed
    # gemcheck.rb. The factory refuses a lich-5 commit whose gemcheck.rb
    # differs, so these are the sets the candidate's own startup recovers.
    def self.startup_sets
      StartupGroups.sets_for(RANGED_GEMCHECK)
    end

    def self.startup_set?(key)
      startup_sets.any? { |set| set.fetch('id') == key }
    end

    # Whether +key+ names a consumer: a configured one, the ranged consumer
    # derived from the candidate, or one of its startup sets. Reads only the
    # configuration and the reviewed gemcheck.rb's startup_groups; it neither
    # loads nor hashes consumer source.
    def self.known?(key)
      key == 'ranged' || startup_set?(key) || JSON.parse(File.read(CONFIG)).key?(key)
    end

    # A startup-set consumer runs the ranged consumer's sealed source, so it
    # has the ranged entry's identity.
    def self.entry(key, context: nil)
      if key == 'ranged' || startup_set?(key)
        raise 'ranged consumer context is required' unless context
        entry = context.fetch('ranged_consumer')
        path = File.expand_path('preparation/range-consumer/lib/dependency_recovery.rb', ROOT)
        policy = File.join(File.dirname(path), 'recovery_unit_policy.rb')
        raise 'ranged consumer policy digest mismatch' unless Digest::SHA256.file(policy).hexdigest == entry.fetch('policy_sha256')
        raise 'ranged consumer source digest mismatch' unless Digest::SHA256.file(path).hexdigest == entry.fetch('sha256')
        # Recovery extracts with the sealed archive reader, which the digests
        # above do not cover.
        raise 'ranged consumer archive reader differs from reviewed source' unless ReviewedArchiveReader.matches?(File.expand_path('..', File.dirname(path)))
        return entry.merge('absolute_path' => path)
      end
      entry = JSON.parse(File.read(CONFIG)).fetch(key)
      path = File.join(ROOT, entry.fetch('path'))
      raise 'pinned consumer digest mismatch' unless Digest::SHA256.file(path).hexdigest == entry.fetch('sha256')
      # The same release's startup checker, vendored beside it for review and
      # for deriving its startup sets; this consumer does not load it.
      gemcheck = entry.fetch('gemcheck')
      unless Digest::SHA256.file(File.join(ROOT, gemcheck.fetch('path'))).hexdigest == gemcheck.fetch('sha256')
        raise 'pinned consumer startup checker digest mismatch'
      end

      entry.merge('absolute_path' => path)
    end
  end
end
