# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'open3'
require 'tmpdir'

class ExtensionStartupTest < Minitest::Test
  PLUGIN_SOURCE = File.expand_path('../../src/dcc_mcp_sketchup/sketchup_plugin', __dir__)

  def test_enabled_extension_returns_to_host_on_failure_and_keeps_diagnostics
    Dir.mktmpdir do |plugins|
      FileUtils.cp_r(PLUGIN_SOURCE, File.join(plugins, 'dcc_mcp_sketchup'))
      FileUtils.mv(
        File.join(plugins, 'dcc_mcp_sketchup', 'registration.rb'),
        File.join(plugins, 'dcc_mcp_sketchup.rb')
      )

      File.write(File.join(plugins, 'sketchup.rb'), <<~'RUBY')
        module Sketchup
          class AppObserver; end

          def self.register_extension(extension, enabled)
            return unless enabled

            $stderr.puts('host entering enabled extension loader')
            load(File.expand_path("#{extension.entry}.rb", __dir__))
            $stderr.puts('host resumed from enabled extension loader')
          end
        end

        module UI
          def self.messagebox(message)
            $stderr.puts("modal entered before acknowledgement: #{message}")
          end
        end

        def file_loaded?(_path)
          false
        end

        def file_loaded(_path); end
      RUBY
      File.write(File.join(plugins, 'extensions.rb'), <<~'RUBY')
        class SketchupExtension
          attr_reader :entry
          attr_accessor :description, :version, :creator, :copyright

          def initialize(_name, entry)
            @entry = entry
          end
        end
      RUBY

      # A missing sidecar is a normal installation failure. The real plugin
      # runtime encounters it before spawning anything or touching SketchUp UI.
      env = { 'DCC_MCP_SKETCHUP_SERVER' => File.join(plugins, 'missing-sidecar') }
      code = <<~'RUBY'
        require 'dcc_mcp_sketchup'
        begin
          DccMcp::SketchupAdapter.start
        rescue RuntimeError => error
          $stderr.puts("explicit start raised: #{error.message}")
        end
      RUBY
      _stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, '-I', plugins, '-e', code)
      assert status.success?, stderr
      assert_match(
        /host entering enabled extension loader.*DCC Buddy for SketchUp failed to start:.*host resumed from enabled extension loader/m,
        stderr
      )
      assert_includes stderr, 'explicit start raised: DCC-MCP SketchUp server not found:'
      diagnostic = File.join(plugins, '.dcc-mcp', 'logs', 'sketchup-bootstrap-errors.jsonl')
      record = JSON.parse(File.readlines(diagnostic).last)
      assert_equal 'startup', record['stage']
      assert_equal 'RuntimeError', record['error_class']
      assert_includes record['message'], 'DCC-MCP SketchUp server not found:'
      refute_includes stderr, 'modal entered before acknowledgement:'
    end
  end
end
