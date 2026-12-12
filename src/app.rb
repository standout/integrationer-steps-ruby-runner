# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'stringio'
require 'tmpdir'

# RubyEvaluator
class RubyEvaluator
  NOTIFY_EXIT_CODE = 101
  NOTIFY_RETRYABLE_EXIT_CODE = 102

  def initialize(event)
    @event = event
  end

  def evaluate
    gem_home = Dir.mktmpdir('gem-home')
    stdin, stdout, stderr, wait_thr = Open3.popen3(gem_env(gem_home), *command)

    stdin.write(stdin_content)
    stdin.close

    stdout_content = stdout.read
    stdout.close

    stderr_content = stderr.read
    stderr.close

    exit_code = wait_thr.value.exitstatus.to_i

    {
      data: exit_code == 1 ? stderr_content : stdout_content,
      exit_code: special_exit_code(exit_code, stderr_content)
    }
  ensure
    remove_gem_home(gem_home) if gem_home
  end

  private

  # Gems a step installs must not outlive it: any gem directory a step can
  # write to would be loaded by later steps, before they parse their account.
  def gem_env(gem_home)
    {
      'GEM_HOME' => gem_home,
      'GEM_PATH' => [gem_home, *read_only_gem_paths].join(File::PATH_SEPARATOR)
    }
  end

  def remove_gem_home(gem_home)
    FileUtils.chmod_R('u+rwx', gem_home, force: true)
    FileUtils.remove_entry(gem_home, true)
  end

  def read_only_gem_paths
    ENV.fetch('GEM_PATH', '').split(File::PATH_SEPARATOR).reject do |dir|
      dir.empty? || replaceable?(dir)
    end
  end

  def replaceable?(dir)
    paths = [File.expand_path(dir)]
    paths << File.realpath(dir) if File.exist?(dir)
    paths.any? do |path|
      %w[specifications gems extensions].any? { |sub| File.writable?(File.join(path, sub)) } ||
        ancestors(path).any? { |ancestor| File.writable?(ancestor) }
    end
  end

  def ancestors(path)
    [path].tap { |list| list << File.dirname(list.last) until list.last == File.dirname(list.last) }
  end

  def special_exit_code(exit_code, stderr_content)
    return exit_code unless exit_code == 1
    return NOTIFY_EXIT_CODE if stderr_content.include?('NotifyOrganizationError')
    return NOTIFY_RETRYABLE_EXIT_CODE if stderr_content.include?('NotifyOrganizationRetryableError')

    exit_code
  end

  def stdin_content
    {
      code: @event['code'],
      fields: @event['fields'],
      account: @event['account']
    }.to_json
  end

  def command
    ['ruby', '-W0', '-r/home/runner/runner.rb', '-e', 'eval(RUNNER_CODE)']
  end
end

# Handler
class Handler
  def self.process(event: {})
    old_stdout = $stdout.dup

    $stdout = StringIO.new

    eval_result = RubyEvaluator.new(event).evaluate

    $stdout = old_stdout

    response_message('success', eval_result[:data], eval_result[:exit_code])
  rescue SystemExit => e
    response_message('success', '{}', e.status)
  end

  def self.response_message(result, data, exit_code)
    puts JSON.dump({ 'result': result, 'data': parse_data(data), 'exit_code': exit_code })
  end

  def self.parse_data(data)
    JSON.parse(data)
  rescue JSON::ParserError
    data.respond_to?(:strip) ? data.strip : data
  end
end
