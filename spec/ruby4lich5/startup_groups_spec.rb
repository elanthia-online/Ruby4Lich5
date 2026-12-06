# frozen_string_literal: true

require 'json'
require 'digest'
require 'ruby4lich5/startup_groups'
require 'ruby4lich5/recovery_consumers'

RSpec.describe Ruby4Lich5::StartupGroups do
  let(:root) { File.expand_path('../..', __dir__) }
  let(:reviewed) { File.binread(File.join(root, 'vendor/lich5/gemcheck-ranged.rb')) }

  def gemcheck(body)
    <<~RUBY
      module Lich
        module GemCheck
          module_function

          #{body}
        end
      end
    RUBY
  end

  it 'derives the plain and --no-gtk startup sets from the reviewed ranged gemcheck.rb' do
    expect(described_class.derive(reviewed)).to eq([%w[default], %w[default gtk]])
    expect(described_class.sets_for(File.join(root, 'vendor/lich5/gemcheck-ranged.rb'))).to eq(
      [{ 'id' => 'ranged-default', 'groups' => %w[default] }, { 'id' => 'ranged-default-gtk', 'groups' => %w[default gtk] }]
    )
  end

  # Every vendored copy, legacy consumers and registered startup clients
  # included, still parses and derives; the older copies are vendored for this.
  it 'derives the same sets from every vendored lich-5 gemcheck.rb' do
    paths = Dir[File.join(root, 'vendor/lich5/gemcheck*.rb')] + Dir[File.join(root, 'vendor/lich5/supported-startup-clients/*/lib/gemcheck.rb')]
    expect(paths.size).to eq(3 + JSON.parse(File.read(File.join(root, 'config/supported-startup-clients.json'))).fetch('startup').size)
    paths.each { |path| expect(described_class.derive(File.binread(path))).to eq([%w[default], %w[default gtk]]), path }
  end

  it 'runs only the startup_groups definition, not the rest of the file' do
    source = gemcheck(<<~'RUBY')
      raise 'top-level code ran'
      def startup_groups(argv = ARGV)
        groups = [:default]
        groups << :gtk if self_healing_supported? && argv.none? { |arg| arg.match?(/^--no-(?:gtk|gui)$/i) }
        groups
      end
    RUBY
    expect(described_class.derive(source)).to eq([%w[default], %w[default gtk]])
  end

  it 'follows a changed derivation instead of restating it' do
    source = gemcheck(<<~'RUBY')
      def startup_groups(argv = ARGV)
        argv.include?('--no-gui') ? [:default] : [:default, :profanity, :gtk]
      end
    RUBY
    expect(described_class.derive(source)).to eq([%w[default], %w[default profanity gtk]])
  end

  it 'fails instead of guessing when the definition is missing, duplicated, calls an unknown helper or returns other values' do
    {
      gemcheck('def other = [:default]')                                                                 => /found 0/,
      gemcheck("def startup_groups(argv = ARGV) = [:default]\ndef startup_groups(argv = ARGV) = [:gtk]") => /found 2/,
      gemcheck('def startup_groups(argv = ARGV) = [:default] + optional_groups(argv)')                   => /could not be evaluated/,
      gemcheck('def startup_groups(argv = ARGV) = [:gtk]')                                               => /returned \[:gtk\]/,
      gemcheck("def startup_groups(argv = ARGV) = ['default']")                                          => /returned/,
      gemcheck('def startup_groups(argv = ARGV) = []')                                                   => /returned \[\]/,
      "module Lich\n  def startup_groups(argv = ARGV) = [:default]\nend\n"                               => /no Lich::GemCheck/,
      'module Lich; module GemCheck; def startup_groups('                                                => /does not parse/
    }.each do |source, message|
      expect { described_class.derive(source) }.to raise_error(described_class::Error, message), source
    end
  end

  it 'names one recovery consumer per set' do
    expect(described_class.consumer_id(%w[default gtk])).to eq('ranged-default-gtk')
  end
end

RSpec.describe Ruby4Lich5::RecoveryConsumers do
  let(:root) { File.expand_path('../..', __dir__) }

  it 'knows the derived startup-set consumers' do
    expect(described_class.startup_sets.map { |set| set.fetch('id') }).to eq(%w[ranged-default ranged-default-gtk])
    expect(described_class.known?('ranged-default-gtk')).to be(true)
    expect(described_class.known?('ranged-default-profanity')).to be(false)
  end

  it 'pins each legacy consumer release gemcheck.rb next to its recovery source' do
    config = JSON.parse(File.read(File.join(root, 'config/recovery-consumers.json')))
    expect(config.transform_values { |entry| entry.fetch('gemcheck').fetch('path') }).to eq(
      'current' => 'vendor/lich5/gemcheck.rb', 'oldest' => 'vendor/lich5/gemcheck-v5.19.0.rb'
    )
    %w[current oldest].each { |key| expect(described_class.entry(key).fetch('gemcheck').fetch('sha256')).to match(/\A[0-9a-f]{64}\z/) }
  end

  it 'refuses a legacy consumer whose vendored gemcheck.rb changed' do
    config = JSON.parse(File.read(File.join(root, 'config/recovery-consumers.json')))
    config['current']['gemcheck']['sha256'] = '0' * 64
    allow(File).to receive(:read).and_call_original
    allow(File).to receive(:read).with(described_class::CONFIG).and_return(JSON.generate(config))
    expect { described_class.entry('current') }.to raise_error(/startup checker digest mismatch/)
  end
end
