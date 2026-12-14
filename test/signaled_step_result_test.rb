# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'open3'
require 'tmpdir'

require_relative '../src/app'

# A step that dies from a signal must not be reported as a completed success.
# Callers treat exit code 0 as a finished successful run and keep the output
# flushed before the process died. These examples fail while that death is
# reported as exit code 0, and pass once a signaled step is a failure.
class SignaledStepResultTest < Minitest::Test
  def setup
    install_shipped_runner
  end

  def test_handler_does_not_report_sigkill_after_partial_output_as_success
    report = run_handler(partial: true)

    assert report[:signaled], 'step child was not killed by SIGKILL'
    assert_equal report[:marker], report[:seen], 'caller payload did not reach the step'
    refute successful_completion?(report[:stdout]), report[:stdout]
  end

  def test_handler_does_not_report_sigkill_without_output_as_success
    report = run_handler(partial: false)

    assert report[:signaled], 'step child was not killed by SIGKILL'
    assert_equal report[:marker], report[:seen], 'caller payload did not reach the step'
    refute successful_completion?(report[:stdout]), report[:stdout]
  end

  def test_evaluator_does_not_report_sigkill_as_success
    report = run_evaluator

    assert report[:signaled], 'step child was not killed by SIGKILL'
    assert_equal report[:marker], report[:seen], 'caller payload did not reach the step'
    refute_equal 0, report[:exit_code], report[:data]
    refute_equal '0', report[:exit_code].to_s, report[:data]
  end

  def test_finished_step_still_reports_success_for_exit_zero
    marker = new_marker
    event = event_with(<<~RUBY, marker)
      puts({ 'ok' => true, 'marker' => FIELDS.fetch('marker') }.to_json)
    RUBY

    stdout = capture_handler(event)
    report = JSON.parse(stdout)

    assert_equal 0, report.fetch('exit_code'), stdout
    assert_equal marker, report.fetch('data').fetch('marker')
  end

  private

  def run_handler(partial:)
    Dir.mktmpdir('signaled-step') do |dir|
      pid_path = File.join(dir, 'pid')
      seen_path = File.join(dir, 'seen')
      marker = new_marker
      event = event_with(step_code(pid_path, seen_path, partial), marker)
      signaled = false
      stdout = nil

      killer = Thread.new do
        Process.kill('KILL', wait_for_pid(pid_path))
        signaled = true
      end

      begin
        stdout = capture_handler(event)
      ensure
        killer.join(12)
        if killer.alive?
          killer.kill
          killer.join(1)
        end
      end
      killer.value

      {
        stdout: stdout,
        signaled: signaled,
        marker: marker,
        seen: File.read(seen_path)
      }
    end
  end

  def run_evaluator
    Dir.mktmpdir('signaled-step') do |dir|
      pid_path = File.join(dir, 'pid')
      seen_path = File.join(dir, 'seen')
      marker = new_marker
      event = event_with(step_code(pid_path, seen_path, true), marker)
      signaled = false
      result = nil

      killer = Thread.new do
        Process.kill('KILL', wait_for_pid(pid_path))
        signaled = true
      end

      begin
        result = RubyEvaluator.new(event).evaluate
      ensure
        killer.join(12)
        if killer.alive?
          killer.kill
          killer.join(1)
        end
      end
      killer.value

      {
        exit_code: result[:exit_code],
        data: result[:data],
        signaled: signaled,
        marker: marker,
        seen: File.read(seen_path)
      }
    end
  end

  def capture_handler(event)
    app_path = File.expand_path('../src/app.rb', __dir__)
    stdout, stderr, status = Open3.capture3(
      RbConfig.ruby,
      '-e',
      'require ARGV.fetch(0); Handler.process(event: JSON.parse(ARGV.fetch(1)))',
      app_path,
      JSON.generate(event)
    )
    assert status.success?, "handler process failed: #{stderr}"
    stdout
  end

  def successful_completion?(stdout)
    report = JSON.parse(stdout)
    return false unless report.is_a?(Hash) && report.key?('exit_code')

    code = report['exit_code']
    code == 0 || code == '0'
  rescue JSON::ParserError
    false
  end

  def event_with(code, marker)
    {
      'code' => code,
      'fields' => { 'marker' => marker },
      'account' => { 'id' => 'connected-account' }
    }
  end

  def step_code(pid_path, seen_path, partial)
    lines = []
    if partial
      lines << "STDOUT.write({ 'accepted' => true, 'marker' => FIELDS['marker'] }.to_json)"
      lines << 'STDOUT.flush'
    end
    lines << "File.write(#{seen_path.dump}, FIELDS.fetch('marker').to_s)"
    lines << "File.write(#{pid_path.dump}, Process.pid.to_s)"
    lines << 'sleep 60'
    lines.join("\n")
  end

  def new_marker
    "payload-#{Process.pid}-#{object_id}-#{rand(1_000_000)}"
  end

  def wait_for_pid(path)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    loop do
      if File.exist?(path)
        text = File.read(path).strip
        return Integer(text) unless text.empty?
      end
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        raise "step process did not publish its pid at #{path}"
      end

      sleep 0.02
    end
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
