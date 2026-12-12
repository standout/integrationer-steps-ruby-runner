# frozen_string_literal: true

require 'json'
require 'base64'
require 'ostruct'

class NotifyOrganizationError < StandardError; end
class NotifyOrganizationRetryableError < StandardError; end

stdin = ''

while s = (ARGV.shift or (!STDIN.tty? and STDIN.gets))
  stdin += s
end

begin
  RUNNER_INPUT = JSON.parse(stdin)
rescue JSON::ParserError
  RUNNER_INPUT = {}.freeze
end

def parse_input(runner_input, environment, key)
  caps_key = "RUNNER_#{key.upcase}"
  base64_key = "#{caps_key}_BASE64"

  value = runner_input.fetch(key, nil)
  return value unless value.nil?

  value = environment.fetch(caps_key, nil)
  return JSON.parse(value) unless value.nil?

  value = environment.fetch(base64_key, nil)
  return {} if value.nil?

  decoded_value = Base64.decode64(value)
  decoded_value.to_s == '' ? {} : JSON.parse(decoded_value)
end

RUNNER_CODE = parse_input(RUNNER_INPUT, ENV, 'code')
FIELDS = parse_input(RUNNER_INPUT, ENV, 'fields')
ACCOUNT = parse_input(RUNNER_INPUT, ENV, 'account')

# Step code runs as the same user as the runner. Landlock confines this process,
# and everything it executes, to the system and Ruby directories plus the
# step's own TMPDIR, so step code cannot read files the runner user owns,
# mounted service account tokens, or /proc entries of other processes.
# The restriction cannot be lifted once applied. If it cannot be applied the
# step is refused rather than run unconfined.
module StepSandbox
  PR_SET_NO_NEW_PRIVS = 38
  SYS_LANDLOCK_CREATE_RULESET = 444
  SYS_LANDLOCK_ADD_RULE = 445
  SYS_LANDLOCK_RESTRICT_SELF = 446
  LANDLOCK_CREATE_RULESET_VERSION = 1
  LANDLOCK_RULE_PATH_BENEATH = 1

  EXECUTE = 1 << 0
  WRITE_FILE = 1 << 1
  READ_FILE = 1 << 2
  READ_DIR = 1 << 3
  REFER = 1 << 13
  TRUNCATE = 1 << 14
  IOCTL_DEV = 1 << 15
  ABI_1_ACCESS = (1 << 13) - 1

  FILE_ACCESS = EXECUTE | WRITE_FILE | READ_FILE | TRUNCATE | IOCTL_DEV
  READ_ONLY_ACCESS = EXECUTE | READ_FILE | READ_DIR
  DEVICE_ACCESS = READ_FILE | WRITE_FILE | TRUNCATE

  READ_ONLY_DIRS = %w[/bin /sbin /usr /lib /lib64 /etc].freeze
  DEVICES = %w[/dev/null /dev/zero /dev/full /dev/random /dev/urandom].freeze

  class << self
    def apply!(writable_dir)
      require 'fiddle'
      require 'rbconfig'

      handled = handled_access(abi_version)
      attr = [handled].pack('Q')
      ruleset = check(syscall(SYS_LANDLOCK_CREATE_RULESET, Fiddle::Pointer[attr].to_i, attr.bytesize, 0),
                      'landlock_create_ruleset')

      read_only_dirs.each { |path| allow(ruleset, path, READ_ONLY_ACCESS & handled) }
      DEVICES.each { |path| allow(ruleset, path, DEVICE_ACCESS & handled) }
      allow(ruleset, writable_dir, handled) if writable_dir && File.directory?(writable_dir)

      check(prctl(PR_SET_NO_NEW_PRIVS, 1), 'prctl(PR_SET_NO_NEW_PRIVS)')
      check(syscall(SYS_LANDLOCK_RESTRICT_SELF, ruleset, 0), 'landlock_restrict_self')
    rescue LoadError, SystemCallError => e
      abort("Step sandbox could not be applied: #{e.message}")
    end

    private

    def abi_version
      check(syscall(SYS_LANDLOCK_CREATE_RULESET, 0, 0, LANDLOCK_CREATE_RULESET_VERSION), 'landlock ABI')
    end

    def handled_access(abi)
      access = ABI_1_ACCESS
      access |= REFER if abi >= 2
      access |= TRUNCATE if abi >= 3
      access |= IOCTL_DEV if abi >= 5
      access
    end

    def read_only_dirs
      ruby_dirs = Gem.path + $LOAD_PATH + [RbConfig::CONFIG['prefix'], RbConfig::CONFIG['rubylibprefix']]
      (READ_ONLY_DIRS + ruby_dirs.compact.map { |dir| File.expand_path(dir) }).uniq
    end

    def allow(ruleset, path, access)
      return unless File.exist?(path)

      File.open(path, File::RDONLY) do |file|
        access &= FILE_ACCESS unless file.stat.directory?
        attr = [access, file.fileno].pack('Ql')
        check(syscall(SYS_LANDLOCK_ADD_RULE, ruleset, LANDLOCK_RULE_PATH_BENEATH, Fiddle::Pointer[attr].to_i, 0),
              "landlock_add_rule(#{path})")
      end
    end

    def syscall(number, *args)
      args += [0] * (4 - args.size)
      libc_function('syscall', 5).call(number, *args)
    end

    def prctl(option, value)
      libc_function('prctl', 5).call(option, value, 0, 0, 0)
    end

    def libc_function(name, arity)
      @libc_functions ||= {}
      @libc_functions[name] ||= Fiddle::Function.new(
        Fiddle::Handle::DEFAULT[name], [Fiddle::TYPE_LONG] * arity, Fiddle::TYPE_LONG
      )
    end

    def check(result, call)
      return result unless result == -1

      errno = Fiddle.last_error
      raise SystemCallError.new(call, errno)
    end
  end
end

StepSandbox.apply!(ENV['TMPDIR'])
