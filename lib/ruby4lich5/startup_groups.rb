# frozen_string_literal: true

require 'prism'

module Ruby4Lich5
  # The Bundler group sets a pinned lich-5 Windows startup recovers, derived
  # from that release's own GemCheck.startup_groups rather than restated here.
  #
  # lib/gemcheck.rb cannot be loaded on its own (it requires the rest of Lich),
  # so only the startup_groups definition is taken from the parsed source and
  # run in an empty module that defines self_healing_supported? as true (it is
  # true on Windows, the only platform this gate recovers on).
  #
  # Limits: only a call to a name the module does not define fails the
  # derivation. Anything that exists on the host still runs there, so a
  # definition reading Gem.win_platform?, ENV or the file system would answer
  # for the host. The derivation runs on the Windows promotion runners
  # (prepare_promotion.rb in inspect, and recovery_smoke.rb re-derives from the
  # candidate's sealed copy and compares), not on a developer machine. When
  # re-pinning a gemcheck.rb whose startup_groups changed, read the new
  # definition for such reads before trusting the derived sets.
  #
  # Each set's roots are then Lich::RuntimeGemContract.new(gemfile:, groups:)
  # roots, which is GemCheck.required_dependencies' self-healing branch in every
  # consumer since 5.24.0. The whole gemcheck.rb is pinned
  # (SupportedStartupPolicy::REVIEWED_FILES), so a change to either method
  # stops the factory until it is reviewed and re-pinned.
  class StartupGroups
    Error = Class.new(StandardError)

    # Every startup option that changes the groups (lich-5 --no-gtk/--no-gui),
    # plus a plain start. A derivation that reacts to other arguments is not
    # covered here, but the whole-file pin means it cannot appear unreviewed.
    ARGUMENTS = [[], ['--no-gtk'], ['--no-gui']].freeze

    # @param source [String] the bytes of a lich-5 lib/gemcheck.rb
    # @return [Array<Array<String>>] the distinct startup group sets, each
    #   starting with "default", ordered from smallest
    # @raise [Error] when the definition is missing or does not evaluate to
    #   symbol group lists
    def self.derive(source)
      definition = startup_groups_definition(source)
      sandbox = Module.new do
        module_function

        def self_healing_supported? = true
      end
      sandbox.module_eval(definition, 'gemcheck.rb#startup_groups')
      sandbox.send(:module_function, :startup_groups)
      sets = ARGUMENTS.map do |argv|
        groups = sandbox.startup_groups(argv.dup)
        unless groups.is_a?(Array) && !groups.empty? && groups.all?(Symbol) && groups.uniq == groups && groups.first == :default
          raise Error, "startup_groups returned #{groups.inspect} for #{argv.inspect}"
        end

        groups.map(&:to_s)
      end
      sets.uniq.sort_by { |groups| [groups.size, groups] }
    rescue NameError, ArgumentError, TypeError => e
      raise Error, "startup_groups could not be evaluated: #{e.message}"
    end

    # @param path [String] a lich-5 lib/gemcheck.rb on disk
    # @return [Array<Hash>] one entry per set: its consumer id and groups
    def self.sets_for(path)
      derive(File.binread(path)).map { |groups| { 'id' => consumer_id(groups), 'groups' => groups } }
    end

    # The recovery consumer that runs one set, e.g. "ranged-default-gtk".
    def self.consumer_id(groups) = "ranged-#{groups.join('-')}"

    def self.startup_groups_definition(source)
      result = Prism.parse(source)
      raise Error, "gemcheck.rb does not parse: #{result.errors.map(&:message).join('; ')}" unless result.success?

      gem_check = find_module(result.value, %w[Lich GemCheck])
      raise Error, 'gemcheck.rb has no Lich::GemCheck module' unless gem_check

      definitions = gem_check.body&.body.to_a.select { |node| node.is_a?(Prism::DefNode) && node.name == :startup_groups && node.receiver.nil? }
      raise Error, "expected one GemCheck.startup_groups definition, found #{definitions.size}" unless definitions.size == 1

      definitions.first.slice
    end
    private_class_method :startup_groups_definition

    def self.find_module(node, path)
      return node if path.empty?

      statements = node.is_a?(Prism::ProgramNode) ? node.statements.body : node.body&.body.to_a
      child = statements.find { |item| item.is_a?(Prism::ModuleNode) && item.constant_path.slice == path.first }
      child && find_module(child, path.drop(1))
    end
    private_class_method :find_module
  end
end
