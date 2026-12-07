# frozen_string_literal: true

require 'tmpdir'
require_relative 'smoke_contract'

module Ruby4Lich5
  # Shared acceptance for factory, baked installer and recovered runtimes.
  class RuntimeSmoke
    # @param only [Array<String>, nil] limit the smoke to these application
    #   roots (a startup set's); GTK is checked only when gtk3 is among them
    def self.run!(lock, versions: {}, only: nil)
      contract = SmokeContract.for_lock(lock)
      if only
        roots = contract.fetch('roots').select { |entry| only.include?(entry.fetch('name')) }
        # With gtk3-runtime obsolete (the GTK freeze) the build lock has no
        # gtk3 root, but the candidate still serves the retained unit and the
        # startup set requests it. Smoke it at the version startup accepted.
        if only.include?('gtk3') && roots.none? { |entry| entry.fetch('name') == 'gtk3' }
          roots << { 'name' => 'gtk3', 'version' => versions.fetch('gtk3'), 'requires' => KnownNativeGems.registry.smoke_definitions.fetch('gtk3') }
        end
        raise 'smoke selection names no application root' if roots.empty?

        contract = contract.merge('roots' => roots, 'gtk' => roots.any? { |entry| entry.fetch('name') == 'gtk3' })
      end
      contract.fetch('roots').each do |entry|
        name, version = entry.values_at('name', 'version')
        version = versions.fetch(name, version)
        Gem::Specification.find_by_name(name, "= #{version}").activate
        entry.fetch('requires').each { |path| require path }
        raise "smoke activated the wrong #{name} version" unless Gem.loaded_specs.fetch(name).version.to_s == version
      end
      return true unless contract.fetch('gtk')

      Gtk.init
      spec = Gem::Specification.find_by_name('gobject-introspection')
      expected = File.join(spec.full_gem_path, 'vendor/local/etc/fonts/fonts.conf')
      unless ENV['FONTCONFIG_FILE'] && File.expand_path(ENV['FONTCONFIG_FILE']) == File.expand_path(expected) && File.file?(expected)
        raise 'packaged Fontconfig file is missing or points outside the selected runtime'
      end
      loaders = File.join(spec.full_gem_path, 'vendor/local/lib/gdk-pixbuf-2.0/2.10.0/loaders')
      raise 'packaged SVG loader is missing' if Dir.glob(File.join(loaders, '*svg*.dll')).empty?

      Dir.mktmpdir('runtime image smoke ') do |directory|
        File.write(File.join(directory, 'sample.svg'), '<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"><rect width="1" height="1" fill="red"/></svg>')
        File.binwrite(File.join(directory, 'sample.png'), 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC'.unpack1('m0'))
        %w[png svg].each do |format|
          image = GdkPixbuf::Pixbuf.new(file: File.join(directory, "sample.#{format}"))
          raise "unexpected #{format} image dimensions" unless image.width == 1 && image.height == 1
        end
      end
      true
    end
  end
end
