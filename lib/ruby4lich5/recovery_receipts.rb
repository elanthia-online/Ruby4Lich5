# frozen_string_literal: true

require_relative 'recovery_consumers'

module Ruby4Lich5
  # The workflow additionally requires successful jobs in this same run.
  class RecoveryReceipts
    # A platform scope is part of the approved supported-client policy, which
    # the ranged receipt binds by digest, so the required set cannot drift from
    # what inspection approved and the target runner re-derived.
    #
    # The scope is re-checked here because the context is an uploaded artifact
    # read on the runner before any receipt is bound, and a malformed scope must
    # not be able to shrink the required set. Only the fields this method reads
    # are checked, against the receipt consumer names. SupportedStartupPolicy's
    # entry validator is not reused: it checks the clients file and platform
    # table, which this receipts-only check (bin/check_recovery_receipts.rb)
    # does not load.
    def self.required_consumers(context)
      policy = context['supported_startup_policy']
      scope = policy['platform_scope'] if policy.is_a?(Hash)
      if scope.nil?
        return %w[current oldest] unless context.key?('ranged_consumer')

        return (%w[current oldest ranged] + startup_set_ids(context)).sort
      end

      unless scope.is_a?(Hash) && scope['platform'].is_a?(String) && scope['ranged'] == true && context.key?('ranged_consumer') &&
             scope['legacy'].is_a?(Array) && scope['legacy'].uniq == scope['legacy'] && (scope['legacy'] - %w[current oldest]).empty?
        raise ArgumentError, 'invalid approved platform scope for recovery receipts'
      end
      (scope['legacy'] + ['ranged'] + startup_set_ids(context)).sort
    end

    # The ranged consumer's startup sets that inspection recorded. They must be
    # exactly what the reviewed gemcheck.rb derives, so an edited context can
    # neither drop a set nor rename one.
    def self.startup_sets(context)
      sets = context['ranged_startup_sets']
      raise ArgumentError, 'ranged recovery requires the derived startup sets' unless sets == RecoveryConsumers.startup_sets

      sets
    end

    def self.startup_set_ids(context) = startup_sets(context).map { |set| set.fetch('id') }
    private_class_method :startup_set_ids

    def self.verify!(context, receipts)
      raise ArgumentError, 'all required consumer receipts are required' unless receipts.map { |item| item['consumer'] }.sort == required_consumers(context)

      if context.key?('ranged_consumer')
        matrix = context['supported_startup_policy']
        unless matrix.is_a?(Hash) && matrix['clients'].is_a?(Array) && !matrix['clients'].empty?
          raise ArgumentError, 'ranged recovery requires the approved supported startup policy matrix'
        end
      end

      receipts.each do |receipt|
        ranged = receipt.fetch('consumer') == 'ranged' || RecoveryConsumers.startup_set?(receipt.fetch('consumer'))
        consumer = ranged ? context.fetch('ranged_consumer') : RecoveryConsumers.entry(receipt.fetch('consumer'))
        unless receipt['schema'] == 1 && receipt['success'] == true && receipt['consumer_commit'] == consumer.fetch('commit') &&
               receipt['consumer_sha256'] == consumer.fetch('sha256')
          raise ArgumentError, 'recovery receipt has invalid consumer or completion identity'
        end
        %w[candidate_sha256 change_sha256 source_sha assets ruby_archive_digest ruby_installer_version].each do |key|
          raise ArgumentError, "recovery receipt #{key} differs from this candidate" unless receipt.fetch(key) == context.fetch(key)
        end
        if context.fetch('native_restart_required') && receipt['native_restart'] != true
          raise ArgumentError, 'recovery receipt lacks the required native restart'
        end
        expected = context.fetch('expected_members')
        if ranged
          digest = Digest::SHA256.hexdigest(JSON.generate(context.fetch('supported_startup_policy')))
          raise ArgumentError, 'supported startup policy receipt differs' unless receipt['supported_startup_policy_sha256'] == digest
        end
        set = context.key?('ranged_consumer') && startup_sets(context).find { |item| item.fetch('id') == receipt.fetch('consumer') }
        if set
          verify_startup_set!(receipt, set, context)
          next
        end
        expected = context.fetch('ranged_members') if receipt.fetch('consumer') == 'ranged'
        raise ArgumentError, 'recovery receipt omitted members' unless receipt.fetch('members') == expected
      end
      true
    end

    # A startup set recovers what that startup's accepted policy plans for its
    # roots, so its members are not known before the run. They must be a
    # subset of the ranged selection. Each root is either covered by a unit
    # and recovered (a member), or supplied by the candidate's RubyInstaller
    # inventory, which the policy accepts without a unit. Both lists are
    # checked, so a root that is neither cannot pass. The run must also have
    # taken the restart every startup repair schedules.
    def self.verify_startup_set!(receipt, set, context)
      raise ArgumentError, 'startup set receipt covers different groups' unless receipt['groups'] == set.fetch('groups')

      members = receipt.fetch('members')
      covered = receipt['covered_roots']
      supplied = receipt['supplied_roots']
      inventory = context['ruby_inventory_gems']
      sorted = ->(list) { list.is_a?(Array) && list.all?(String) && list == list.uniq.sort }
      unless sorted.call(members) && !members.empty? && (members - context.fetch('ranged_members')).empty?
        raise ArgumentError, 'startup set receipt members are outside the ranged selection'
      end
      unless sorted.call(covered) && !covered.empty? && (covered - members).empty?
        raise ArgumentError, 'startup set receipt covered roots are not all recovered members'
      end
      raise ArgumentError, 'recovery context lacks the RubyInstaller inventory' unless sorted.call(inventory) && !inventory.empty?
      unless sorted.call(supplied) && (supplied & covered).empty? && (supplied - inventory).empty?
        raise ArgumentError, 'startup set receipt supplied roots are not all in the RubyInstaller inventory'
      end
      raise ArgumentError, 'startup set receipt lacks its startup restart' unless receipt['native_restart'] == true
    end
    private_class_method :verify_startup_set!
  end
end
