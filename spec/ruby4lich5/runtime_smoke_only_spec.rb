# frozen_string_literal: true

require 'ruby4lich5/runtime_smoke'

RSpec.describe Ruby4Lich5::RuntimeSmoke do
  let(:contract) do
    { 'schema' => 1, 'gtk' => true, 'roots' => [
      { 'name' => 'sqlite3', 'version' => '2.10.2', 'requires' => %w[sqlite3] },
      { 'name' => 'curses', 'version' => '1.5.3', 'requires' => %w[curses] },
      { 'name' => 'gtk3', 'version' => '4.4.0', 'requires' => %w[gtk3] }
    ] }
  end
  let(:activated) { [] }

  before do
    allow(Ruby4Lich5::SmokeContract).to receive(:for_lock).with(:lock).and_return(contract)
    allow(Gem::Specification).to receive(:find_by_name) do |name, requirement|
      activated << [name, requirement]
      spec = Gem::Specification.new(name, requirement.delete_prefix('= '))
      allow(spec).to receive(:activate)
      spec
    end
    allow(Gem).to receive(:loaded_specs) { activated.to_h { |name, requirement| [name, Gem::Specification.new(name, requirement.delete_prefix('= '))] } }
    allow(described_class).to receive(:require)
  end

  # A startup set smoke-loads only its own roots; without gtk3 among them the
  # GTK checks are skipped, as that startup never loads GTK.
  it 'limits the smoke to the selected roots and skips GTK when gtk3 is not one of them' do
    expect(described_class.run!(:lock, versions: { 'sqlite3' => '2.10.3' }, only: %w[sqlite3 json])).to be(true)
    expect(activated).to eq([['sqlite3', '= 2.10.3']])
    expect(described_class).to have_received(:require).with('sqlite3')
    expect(described_class).not_to have_received(:require).with('curses')
  end

  # With gtk3-runtime obsolete (the GTK freeze) the lock has no gtk3 root,
  # but a GTK startup set still requests the retained unit, so its graphics
  # checks must still run.
  it 'still runs the GTK checks for a requested gtk3 the build lock omits' do
    contract['roots'].reject! { |entry| entry.fetch('name') == 'gtk3' }
    contract['gtk'] = false
    stub_const('Gtk', Module.new { def self.init = nil })
    allow(Gem::Specification).to receive(:find_by_name).with('gobject-introspection').and_raise('reached the GTK checks')
    expect { described_class.run!(:lock, versions: { 'gtk3' => '4.4.0' }, only: %w[sqlite3 gtk3]) }.to raise_error('reached the GTK checks')
    expect(activated).to include(['gtk3', '= 4.4.0'])
    expect(described_class).to have_received(:require).with('gtk3')
  end

  it 'refuses a selection that names no application root' do
    expect { described_class.run!(:lock, only: %w[json]) }.to raise_error(/names no application root/)
  end
end
