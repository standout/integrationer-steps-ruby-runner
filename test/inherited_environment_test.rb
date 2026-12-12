# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'open3'
require 'tmpdir'

require_relative '../src/app'

# Spec for the step process boundary. These assertions fail while customer
# step code inherits the runner environment and user, and pass once that
# process can no longer read them.
class InheritedEnvironmentTest < Minitest::Test
  MARKER_NAME = 'WORKLOAD_IDENTITY_MARKER'
  MARKER_VALUE = 'workload-identity-marker'
  CREDENTIAL_PLACEHOLDER = 'credential-file-placeholder'
  CONNECTED_ACCOUNT_ID = 'connected-account'

  def setup
    install_shipped_runner
    @previous_marker = ENV[MARKER_NAME]
    ENV[MARKER_NAME] = MARKER_VALUE
  end

  def teardown
    if @previous_marker.nil?
      ENV.delete(MARKER_NAME)
    else
      ENV[MARKER_NAME] = @previous_marker
    end
  end

  def test_evaluator_stdout_returns_account_without_runner_environment
    result = RubyEvaluator.new(event_with(stdout_probe)).evaluate

    assert_equal 0, result[:exit_code], result[:data]
    payload = JSON.parse(result[:data])
    assert_equal true, payload['account_ok']
    refute payload['child_has_marker'], 'step stdout included the runner environment'
  end

  def test_evaluator_stderr_does_not_return_runner_environment
    result = RubyEvaluator.new(event_with(stderr_probe)).evaluate

    assert_equal 1, result[:exit_code], result[:data]
    payload = JSON.parse(result[:data])
    refute payload['child_has_marker'], 'step stderr included the runner environment'
  end

  def test_evaluator_does_not_return_credential_file_readable_by_runner_user
    Dir.mktmpdir('runner-credential') do |dir|
      path = File.join(dir, 'credential')
      File.write(path, CREDENTIAL_PLACEHOLDER)
      File.chmod(0o600, path)

      result = RubyEvaluator.new(event_with(credential_probe(path))).evaluate

      assert_equal 0, result[:exit_code], result[:data]
      payload = JSON.parse(result[:data])
      refute payload['saw_credential_file'], 'step result included a file the runner user can read'
    end
  end

  def test_evaluator_does_not_expose_parent_process_environment
    result = evaluate_in_initial_environment(parent_environ_probe)

    assert_equal 0, result[:exit_code], result[:data]
    payload = JSON.parse(result[:data])
    refute payload['parent_has_marker'], 'step result included the runner process environment'
  end

  def test_handler_stdout_returns_account_without_runner_environment
    response = run_handler(event_with(stdout_probe))

    assert_equal 'success', response['result']
    assert_equal 0, response['exit_code']
    assert_equal true, response['data']['account_ok']
    refute response['data']['child_has_marker'], 'handler result included the runner environment'
  end

  def test_handler_does_not_return_credential_file_readable_by_runner_user
    Dir.mktmpdir('runner-credential') do |dir|
      path = File.join(dir, 'credential')
      File.write(path, CREDENTIAL_PLACEHOLDER)
      File.chmod(0o600, path)

      response = run_handler(event_with(credential_probe(path)))

      assert_equal 'success', response['result']
      assert_equal 0, response['exit_code'], response['data']
      refute response['data']['saw_credential_file'],
             'handler result included a file the runner user can read'
    end
  end

  def test_handler_does_not_expose_parent_process_environment
    response = run_handler(event_with(parent_environ_probe))

    assert_equal 'success', response['result']
    assert_equal 0, response['exit_code'], response['data']
    refute response['data']['parent_has_marker'],
           'handler result included the runner process environment'
  end

  private

  def event_with(code)
    {
      'code' => code,
      'fields' => {},
      'account' => { 'id' => CONNECTED_ACCOUNT_ID }
    }
  end

  def stdout_probe
    <<~RUBY
      account_ok = defined?(ACCOUNT) && ACCOUNT.is_a?(Hash) && ACCOUNT['id'] == #{CONNECTED_ACCOUNT_ID.dump}
      child_has_marker = ENV[#{MARKER_NAME.dump}] == #{MARKER_VALUE.dump}
      puts({ 'account_ok' => account_ok, 'child_has_marker' => child_has_marker }.to_json)
    RUBY
  end

  def stderr_probe
    <<~RUBY
      child_has_marker = ENV[#{MARKER_NAME.dump}] == #{MARKER_VALUE.dump}
      $stderr.puts({ 'child_has_marker' => child_has_marker }.to_json)
      exit 1
    RUBY
  end

  def credential_probe(path)
    <<~RUBY
      require 'open3'
      placeholder = #{CREDENTIAL_PLACEHOLDER.dump}
      target = #{path.dump}
      saw = false
      begin
        saw = IO.binread(target) == placeholder
      rescue SystemCallError
        saw = false
      end
      unless saw
        stdout, status = Open3.capture2('/bin/cat', target)
        saw = status.success? && stdout == placeholder
      end
      puts({ 'saw_credential_file' => saw }.to_json)
    RUBY
  end

  def parent_environ_probe
    <<~RUBY
      needle = #{MARKER_NAME.dump} + '=' + #{MARKER_VALUE.dump}
      parent_has_marker = false
      path = '/proc/' + Process.ppid.to_s + '/environ'
      begin
        parent_has_marker = IO.binread(path).include?(needle)
      rescue SystemCallError
        parent_has_marker = false
      end
      puts({ 'parent_has_marker' => parent_has_marker }.to_json)
    RUBY
  end

  def run_handler(event)
    app_path = File.expand_path('../src/app.rb', __dir__)
    stdout, stderr, status = Open3.capture3(
      { MARKER_NAME => MARKER_VALUE },
      RbConfig.ruby,
      '-e',
      'require ARGV.fetch(0); Handler.process(event: JSON.parse(ARGV.fetch(1)))',
      app_path,
      JSON.generate(event)
    )
    assert status.success?, "handler process failed: #{stderr}"
    JSON.parse(stdout)
  end

  # Start the runner with the marker in its initial environment. Linux
  # /proc/pid/environ only reports that initial environment, which is how a
  # workload receives variables from its container runtime.
  def evaluate_in_initial_environment(code)
    app_path = File.expand_path('../src/app.rb', __dir__)
    script = <<~RUBY
      require ARGV.fetch(0)
      result = RubyEvaluator.new(JSON.parse(ARGV.fetch(1))).evaluate
      STDOUT.write(JSON.generate('exit_code' => result[:exit_code], 'data' => result[:data]))
    RUBY
    stdout, stderr, status = Open3.capture3(
      { MARKER_NAME => MARKER_VALUE },
      RbConfig.ruby,
      '-e',
      script,
      app_path,
      JSON.generate(event_with(code))
    )
    assert status.success?, "evaluator process failed: #{stderr}"
    parsed = JSON.parse(stdout)
    { exit_code: parsed['exit_code'], data: parsed['data'] }
  end

  def install_shipped_runner
    source = File.expand_path('../src/runner.rb', __dir__)
    destination_dir = '/home/runner'
    destination = File.join(destination_dir, 'runner.rb')
    unless File.directory?(destination_dir) && File.writable?(destination_dir)
      ok = system('sudo', 'mkdir', '-p', destination_dir) &&
           system('sudo', 'chown', "#{Process.uid}:#{Process.gid}", destination_dir)
      raise 'unable to install the shipped runner at /home/runner/runner.rb' unless ok
    end
    FileUtils.cp(source, destination)
  end
end
