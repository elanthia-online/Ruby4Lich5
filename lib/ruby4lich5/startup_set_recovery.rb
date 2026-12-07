# frozen_string_literal: true

require 'json'
require_relative 'runtime_smoke'

module Ruby4Lich5
  # One ranged startup set (StartupGroups), recovered the way the sealed
  # release's Windows startup does it: GemCheck.verify_windows!(groups).
  #
  # First run: check the set's roots against the accepted policy, then repair
  # what it needs in one forced, deferred replacement with a restart, exactly
  # as startup calls recover. The native helper then replaces the gems and
  # relaunches the probe. Second run: the same check must need nothing and
  # activate, as the restarted Lich would, and the set's own roots must load.
  class StartupSetRecovery
    # @param recovery [Lich::DependencyRecovery] the sealed consumer
    # @param policy [Lich::AcceptedGemPolicy] built on +recovery+
    # @param roots [Hash{String=>Array<String>}] the set's Gemfile roots
    #   (Lich::RuntimeGemContract#roots for its groups)
    # @param pending [Hash] the restart state; +native_restarts+ is 0 on the
    #   first run
    # @param pending_path [String] where the restart state is kept
    # @param lock [ResolutionLock] the tested lock, for the runtime smoke
    # @param supplied [Array<String>] the gems the candidate's RubyInstaller
    #   inventory supplies (its contract's ruby_inventory)
    # @return [Symbol, Hash] :restarting after scheduling the repair (the caller
    #   exits so the helper can replace gems), else the planned members and the
    #   set's roots split into those a unit covers and those RubyInstaller
    #   supplies. AcceptedGemPolicy accepts a supplied root without a unit, so
    #   it is never a member; a root that is neither fails here.
    def self.run(recovery:, policy:, roots:, pending:, pending_path:, lock:, supplied:, smoke: RuntimeSmoke)
      dependencies = roots.map { |name, requirements| Gem::Dependency.new(name, *requirements) }
      check = policy.check(dependencies)
      if pending.fetch('native_restarts').zero?
        raise 'clean runtime needed no startup repair, so recovery was not exercised' if check.needed.empty?

        result = recovery.recover(check.needed, force: true, plan: check.plan, restart: true, preserve_newer: true)
        raise "recovery failed: #{result.error}" unless result.success?
        raise 'accepted-version repair did not schedule its required restart' unless result.restart_required

        pending['state'] = 'awaiting-restart'
        pending['native_restarts'] += 1
        File.write(pending_path, JSON.generate(pending))
        return :restarting
      end
      raise "startup repair left #{check.needed.join(', ')} pending after its restart" unless check.needed.empty?

      policy.activate!(check)
      members = check.plan.units.flat_map { |unit| unit.fetch('members') }.uniq.sort
      covered = roots.keys & members
      uncovered = roots.keys - members
      orphaned = uncovered - supplied
      raise "startup roots #{orphaned.join(', ')} are neither recovered nor supplied by RubyInstaller" unless orphaned.empty?

      smoke.run!(lock, versions: check.specs.to_h { |spec| [spec.name, spec.version.to_s] }, only: roots.keys)
      { covered_roots: covered.sort, supplied_roots: uncovered.sort, members: members }
    end
  end
end
