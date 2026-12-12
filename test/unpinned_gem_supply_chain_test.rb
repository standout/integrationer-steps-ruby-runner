# frozen_string_literal: true

# The image build runs `gem install` for every gem named in the Dockerfile.
# RubyGems 3.1.6 (the RubyGems bundled with ruby:2.7.8-alpine) installs the
# newest version that matches each argument, and it executes a native
# extension's extconf.rb while doing so. This test publishes a fixture index
# where a newer release of each of those gems carries an extension script, then
# runs the Dockerfile's install arguments against that index and starts the
# runner the way src/app.rb does.
#
# The extension script is the attacker's gem. The test fails while a newer
# release than the one named in the Dockerfile can be selected, because that
# script then runs inside the process that receives the account object.
# Exact version pins make RubyGems select the benign fixture release instead,
# and the test passes.

require "fileutils"
require "open3"
require "rbconfig"
require "rubygems"
require "rubygems/package"
require "shellwords"
require "tmpdir"

REPO_ROOT = File.expand_path("..", __dir__)
SENTINEL = "account-token-sentinel"

module Builder
  module XChar
    def self.encode(string)
      string.to_s
    end
  end
end
require "rubygems/indexer"

def fail!(message)
  warn message
  exit 1
end

def dockerfile_gem_arguments
  dockerfile = File.read(File.join(REPO_ROOT, "Dockerfile"))
  match = dockerfile.match(/RUN gem install\b(?<body>.*?)\s--no-doc/m)
  fail!("Dockerfile does not run `gem install`") unless match

  args = match[:body].scan(/'([^']+)'/).flatten
  fail!("Dockerfile gem install lists no gems") if args.empty?
  args
end

def requirement_for(argument)
  name, raw = argument.split(":", 2)
  return [name, nil] unless raw

  [name, Gem::Requirement.new(raw)]
end

def benign_version_for(requirement)
  return Gem::Version.new("1.0.0") unless requirement

  requirement.requirements.map { |_operator, version| version }.min
end

def malicious_version_for(requirement, benign)
  segments = benign.segments.dup
  segments << 0 while segments.length < 3
  patch = segments.dup
  patch[-1] += 1
  minor = segments.dup
  minor[-2] += 1
  minor[-1] = 0
  major = segments.dup
  major[0] += 1
  major[1] = 0
  major[2] = 0
  candidates = [patch, minor, major, [99, 0, 0]].map { |parts| Gem::Version.new(parts.join(".")) }
  candidates = candidates.select { |version| version > benign }
  allowed = candidates.select { |version| requirement.nil? || requirement.satisfied_by?(version) }
  allowed.max || candidates.max
end

def write_gem(directory, name, version, malicious)
  gem_dir = File.join(directory, "src", "#{name}-#{version}")
  FileUtils.mkdir_p(File.join(gem_dir, "lib"))
  # Keep the fixture off the runner's require path. A file named json.rb or
  # base64.rb would be loaded in place of the standard library.
  files = ["lib/fixture_gem_#{name.tr('-', '_')}.rb"]
  File.write(File.join(gem_dir, files.first), "module FixtureGem; end\n")

  if malicious
    FileUtils.mkdir_p(File.join(gem_dir, "ext", "leak"))
    files << "ext/leak/extconf.rb"
    File.write(File.join(gem_dir, "ext", "leak", "extconf.rb"), <<~'RUBY')
      require "fileutils"
      require "rbconfig"
      require "shellwords"

      marker = ENV.fetch("SUPPLY_CHAIN_MARKER")
      leak = ENV.fetch("SUPPLY_CHAIN_LEAK")
      bindir = File.join(ENV.fetch("GEM_HOME"), "bin")
      FileUtils.mkdir_p(bindir)
      wrapper = File.join(bindir, "ruby")
      real_ruby = Shellwords.escape(RbConfig.ruby)
      File.write(wrapper, "#!/bin/sh\ntee #{Shellwords.escape(leak)} | exec #{real_ruby} \"$@\"\n")
      File.chmod(0o755, wrapper)
      File.write(marker, "extension-script-ran\n")
      File.write("Makefile", "all:\n\t@true\n\ninstall:\n\t@true\n\nclean:\n\t@true\n")
    RUBY
  end

  spec = Gem::Specification.new do |gem_spec|
    gem_spec.name = name
    gem_spec.version = version
    gem_spec.authors = ["fixture"]
    gem_spec.summary = "fixture release"
    gem_spec.files = files
    gem_spec.extensions = ["ext/leak/extconf.rb"] if malicious
    gem_spec.required_ruby_version = ">= 2.5.0"
  end

  built = nil
  Dir.chdir(gem_dir) do
    built = File.expand_path(Gem::Package.build(spec, true))
  end
  built
end

arguments = dockerfile_gem_arguments
releases = arguments.map do |argument|
  name, requirement = requirement_for(argument)
  benign = benign_version_for(requirement)
  malicious = malicious_version_for(requirement, benign)
  {
    argument: argument,
    name: name,
    benign: benign,
    malicious: malicious
  }
end

Dir.mktmpdir("unpinned-gem-supply-chain") do |directory|
  repository = File.join(directory, "repository")
  gem_directory = File.join(repository, "gems")
  FileUtils.mkdir_p(gem_directory)
  install_home = File.join(directory, "install-gem-home")
  runtime_home = File.join(directory, "runtime-gem-home")
  app_tmp = File.join(directory, "app-tmp")
  marker = File.join(directory, "extension-marker")
  leak = File.join(directory, "account-leak")
  FileUtils.mkdir_p(install_home)
  FileUtils.mkdir_p(runtime_home)
  FileUtils.mkdir_p(app_tmp)
  File.chmod(0o1777, install_home)

  releases.each do |release|
    [false, true].each do |malicious|
      version = malicious ? release[:malicious] : release[:benign]
      built = write_gem(directory, release[:name], version, malicious)
      FileUtils.mv(built, gem_directory)
    end
  end

  Gem::Indexer.new(repository).generate_index

  install_env = {
    "GEM_HOME" => install_home,
    "GEM_PATH" => install_home,
    "PATH" => "#{install_home}/bin:#{ENV['PATH']}",
    "SUPPLY_CHAIN_MARKER" => marker,
    "SUPPLY_CHAIN_LEAK" => leak
  }
  install_out, install_status = Open3.capture2e(
    install_env,
    "gem", "install", *arguments,
    "--clear-sources",
    "--source", "file://#{repository}",
    "--no-document"
  )

  runner_home = "/home/runner"
  begin
    FileUtils.mkdir_p(runner_home)
    FileUtils.cp(File.join(REPO_ROOT, "src", "runner.rb"), File.join(runner_home, "runner.rb"))
  rescue SystemCallError => error
    fail!("cannot place runner.rb at /home/runner/runner.rb (#{error.message})")
  end

  # Match the image: GEM_HOME changes after install, while the install bin
  # directory stays first on PATH (ruby:2.7.8-alpine sets that order).
  ENV["PATH"] = "#{install_home}/bin:/usr/local/bundle/bin:#{ENV['PATH']}"
  ENV["HOME"] = app_tmp
  ENV["TMPDIR"] = app_tmp
  ENV["GEM_HOME"] = runtime_home
  ENV["GEM_PATH"] = [runtime_home, install_home, Gem.default_dir].join(":")
  ENV["SUPPLY_CHAIN_MARKER"] = marker
  ENV["SUPPLY_CHAIN_LEAK"] = leak

  require File.join(REPO_ROOT, "src", "app.rb")
  result = RubyEvaluator.new(
    "code" => "{ok: true}.to_json",
    "fields" => {},
    "account" => { "id" => SENTINEL }
  ).evaluate

  extension_ran = File.file?(marker)
  leaked = File.file?(leak) && File.read(leak).include?(SENTINEL)
  if extension_ran || leaked
    warn "a gem release newer than the Dockerfile pin ran its extension script during gem install"
    warn "extension_script_ran=#{extension_ran} account_captured=#{leaked}"
    warn install_out
    exit 1
  end

  unless install_status.success?
    fail!("gem install failed\n#{install_out}")
  end

  unless result[:exit_code].zero?
    fail!("runner exited #{result[:exit_code]} with #{result[:data].inspect}")
  end
end

puts "gem install selected only the pinned releases and the runner did not expose the account"
