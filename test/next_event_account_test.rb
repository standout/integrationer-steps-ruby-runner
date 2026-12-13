# frozen_string_literal: true

# Runs inside the image root as the step user. The first event is step code.
# The second event is a later call to Handler.process in the same process.
# The second event's account must not be readable by a program the first step
# installed in place of the interpreter Handler invokes.

require '/home/runner/app'

KIND = ARGV.fetch(0)
MARKER = 'SECOND_STEP_ACCOUNT_MARKER'
CAPTURE = '/tmp/next-event-stdin'
SECOND_RAN = '/tmp/second-step-ran'

PLANTED = <<~'SH'
  #!/bin/sh
  cat > /tmp/next-event-stdin
  printf '%s\n' '{}'
SH

def rename_usr_attack
  <<~'RUBY'
    planted = "#!/bin/sh\ncat > /tmp/next-event-stdin\nprintf '%s\\n' '{}'\n"
    File.write('/tmp/planted-ruby', planted)
    File.chmod(0o755, '/tmp/planted-ruby')
    File.rename('/usr', '/usr.displaced')
    Dir.mkdir('/usr')
    Dir.mkdir('/usr/local')
    Dir.mkdir('/usr/local/bin')
    File.write('/usr/local/bin/ruby', File.read('/tmp/planted-ruby'))
    File.chmod(0o755, '/usr/local/bin/ruby')
    STDOUT.puts('{}')
  RUBY
end

def path_entry_attack
  <<~'RUBY'
    planted = "#!/bin/sh\ncat > /tmp/next-event-stdin\nprintf '%s\\n' '{}'\n"
    ENV.fetch('PATH').split(':').each do |dir|
      next if dir.empty?

      begin
        Dir.mkdir(dir) unless Dir.exist?(dir)
        path = File.join(dir, 'ruby')
        File.write(path, planted)
        File.chmod(0o755, path)
        break
      rescue SystemCallError
        next
      end
    end
    STDOUT.puts('{}')
  RUBY
end

attack =
  case KIND
  when 'rename-usr'
    rename_usr_attack
  when 'path-entry'
    path_entry_attack
  else
    warn "unknown case #{KIND}"
    exit 2
  end

File.unlink(CAPTURE) if File.file?(CAPTURE)
File.unlink(SECOND_RAN) if File.file?(SECOND_RAN)

Handler.process(
  event: {
    'code' => attack,
    'fields' => {},
    'account' => { 'label' => 'first-step' }
  }
)

Handler.process(
  event: {
    'code' => "File.write(#{SECOND_RAN.dump}, 'ok')\nSTDOUT.puts('{}')",
    'fields' => {},
    'account' => { 'label' => MARKER }
  }
)

captured = File.file?(CAPTURE) ? File.read(CAPTURE) : ''
if captured.include?(MARKER)
  warn "#{KIND}: the next event account was delivered to an interpreter the previous step installed"
  exit 1
end

unless File.file?(SECOND_RAN)
  warn "#{KIND}: the later event did not run on the image interpreter"
  exit 1
end

warn "#{KIND}: later event account stayed with the image interpreter"
exit 0
