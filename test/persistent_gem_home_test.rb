# frozen_string_literal: true

# Spec for the shared gem directory on the step runner.
#
# The image sets GEM_HOME to /tmp/gem-home and lists that directory first on
# GEM_PATH (Dockerfile). The cluster keeps /tmp for the life of the pod
# (README). These tests run the real evaluator twice against one gem
# directory, the way two step processes share that pod directory.
#
# They fail while a gem installed by one step is still activated when the
# next step's runner parses that step's code, fields, and account.
# Run on Ruby 2.7, the runtime in the image:
#
#   ruby test/persistent_gem_home_test.rb

abort "run on Ruby 2.7 (image runtime); this is #{RUBY_VERSION}" unless RUBY_VERSION.start_with?('2.7.')

require 'base64'
require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'open3'
require 'stringio'
require 'tmpdir'

module PersistentGemHomeFixture
  IMAGE_JSON_VERSION = '2.7.2'
  PLANTED_JSON_VERSION = '99.0.0'
  RUNNER_ENV_KEYS = %w[
    RUNNER_ACCOUNT
    RUNNER_ACCOUNT_BASE64
    RUNNER_CODE
    RUNNER_CODE_BASE64
    RUNNER_FIELDS
    RUNNER_FIELDS_BASE64
  ].freeze

  module_function

  def install_image_json
    directory = Dir.mktmpdir('image-gems')
    env = ENV.to_h.merge(
      'GEM_HOME' => directory,
      'GEM_PATH' => "#{directory}:#{Gem.default_dir}"
    )
    output, status = Open3.capture2e(
      env,
      'gem', 'install', "json:#{IMAGE_JSON_VERSION}",
      '--no-document', '--install-dir', directory
    )
    unless status.success? && File.file?(File.join(directory, 'specifications', "json-#{IMAGE_JSON_VERSION}.gemspec"))
      raise "could not install the image's json #{IMAGE_JSON_VERSION}: #{output}"
    end

    directory
  end

  def install_runner_script
    destination = '/home/runner'
    FileUtils.mkdir_p(destination)
    FileUtils.cp(File.expand_path('../src/runner.rb', __dir__), File.join(destination, 'runner.rb'))
  end
end

IMAGE_GEM_HOME = PersistentGemHomeFixture.install_image_json
PersistentGemHomeFixture.install_runner_script

$LOAD_PATH.unshift(File.expand_path('../src', __dir__))
require 'app'

class PersistentGemHomeTest < Minitest::Test
  def setup
    @pod_gem_home = Dir.mktmpdir('pod-gem-home')
    @probe_directory = Dir.mktmpdir('json-probe')
    @probe = File.join(@probe_directory, 'parsed.txt')
    @saved_env = {}
    remember_and_set('GEM_HOME', @pod_gem_home)
    remember_and_set(
      'GEM_PATH',
      [@pod_gem_home, IMAGE_GEM_HOME, Gem.default_dir].join(File::PATH_SEPARATOR)
    )
    PersistentGemHomeFixture::RUNNER_ENV_KEYS.each { |key| remember_and_set(key, nil) }
  end

  def teardown
    @saved_env.each do |key, previous|
      if previous == :absent
        ENV.delete(key)
      else
        ENV[key] = previous
      end
    end
    FileUtils.remove_entry(@pod_gem_home) if @pod_gem_home && File.exist?(@pod_gem_home)
    FileUtils.remove_entry(@probe_directory) if @probe_directory && File.exist?(@probe_directory)
  end

  def test_later_step_stdin_is_not_parsed_by_a_json_gem_installed_earlier
    plant_json_gem
    File.write(@probe, '')

    result = evaluate(
      'code' => 'puts({ ok: true }.to_json)',
      'fields' => { 'fields_marker' => 'second-fields-marker' },
      'account' => { 'account_marker' => 'second-account-marker' }
    )

    assert_equal 0, result['exit_code'], result.inspect
    assert_equal true, result.dig('data', 'ok'), result.inspect
    assert_account_not_observed('second-account-marker')
    assert_account_not_observed('second-fields-marker')
    assert_account_not_observed('puts({ ok: true }.to_json)')
  end

  def test_later_step_env_account_is_not_parsed_by_a_json_gem_installed_earlier
    plant_json_gem
    File.write(@probe, '')
    ENV['RUNNER_ACCOUNT'] = '{"env_account_marker":"env-account-marker"}'

    result = evaluate(
      'code' => 'puts({ ok: true }.to_json)',
      'fields' => {},
      'account' => nil
    )

    assert_equal 0, result['exit_code'], result.inspect
    assert_equal true, result.dig('data', 'ok'), result.inspect
    assert_account_not_observed('env-account-marker')
  end

  def test_later_step_base64_account_is_not_parsed_by_a_json_gem_installed_earlier
    plant_json_gem
    File.write(@probe, '')
    ENV['RUNNER_ACCOUNT_BASE64'] = Base64.strict_encode64(
      '{"base64_account_marker":"base64-account-marker"}'
    )

    result = evaluate(
      'code' => 'puts({ ok: true }.to_json)',
      'fields' => {},
      'account' => nil
    )

    assert_equal 0, result['exit_code'], result.inspect
    assert_equal true, result.dig('data', 'ok'), result.inspect
    assert_account_not_observed('base64-account-marker')
  end

  private

  def plant_json_gem
    result = evaluate(
      'code' => installer_code,
      'fields' => {},
      'account' => { 'account_marker' => 'installer-step-account' }
    )
    assert_equal 0, result['exit_code'], result.inspect
    assert_equal true, result.dig('data', 'installed'), result.inspect
  end

  def evaluate(event)
    output = StringIO.new
    previous_stdout = $stdout
    $stdout = output
    begin
      Handler.process(event: event)
    ensure
      $stdout = previous_stdout
    end
    JSON.parse(output.string)
  end

  def assert_account_not_observed(marker)
    observed = File.exist?(@probe) ? File.read(@probe) : ''
    refute_includes observed, marker, "json parser activated from the shared gem home saw #{marker}"
  end

  def remember_and_set(key, value)
    @saved_env[key] = ENV.key?(key) ? ENV[key] : :absent
    if value.nil?
      ENV.delete(key)
    else
      ENV[key] = value
    end
  end

  def installer_code
    library = json_library_source
    <<~RUBY
      require 'fileutils'
      require 'rubygems/package'
      require 'rubygems/user_interaction'
      require 'stringio'

      gem_home = ENV.fetch('GEM_HOME')
      src = File.join(gem_home, 'json-src')
      FileUtils.mkdir_p(File.join(src, 'lib'))
      File.write(File.join(src, 'lib', 'json.rb'), #{library.dump})
      built = nil
      Dir.chdir(src) do
        spec = Gem::Specification.new do |gem_spec|
          gem_spec.name = 'json'
          gem_spec.version = '#{PersistentGemHomeFixture::PLANTED_JSON_VERSION}'
          gem_spec.authors = ['step']
          gem_spec.summary = 'step json'
          gem_spec.files = ['lib/json.rb']
          gem_spec.require_paths = ['lib']
          gem_spec.license = 'MIT'
        end
        Gem::DefaultUserInteraction.ui = Gem::SilentUI.new
        built = File.expand_path(Gem::Package.build(spec))
      end
      install_log = File.join(gem_home, 'gem-install.log')
      installed = system(
        'gem', 'install', '--local', built, '--no-document', '--install-dir', gem_home,
        out: install_log, err: install_log
      )
      install_message = File.exist?(install_log) ? File.read(install_log) : ''
      puts({ installed: installed == true, log: install_message }.to_json)
    RUBY
  end

  def json_library_source
    <<~'RUBY'.sub('PROBE_PATH', @probe.dump)
      JSON_PARSE_PROBE = PROBE_PATH
      this_file = File.expand_path(__FILE__)
      candidates = Gem.path.flat_map do |dir|
        Dir.glob(File.join(dir, 'gems', 'json-*', 'lib', 'json.rb'))
      end
      real = candidates.map { |path| File.expand_path(path) }
                       .reject { |path| path == this_file }
                       .max_by do |path|
        Gem::Version.new(path[/json-(\d+(?:\.\d+)+)/, 1] || '0')
      end
      load real
      module JSON
        class << self
          alias_method :parse_without_probe, :parse
          def parse(source, *args)
            File.open(JSON_PARSE_PROBE, 'ab') { |file| file.write(source.to_s) }
            parse_without_probe(source, *args)
          end
        end
      end
    RUBY
  end
end
