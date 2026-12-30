# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'timeout'

# Model-based test of atomic => true, incremental => true with wheel_dir.
#
# A walk is a random sequence of steps: a Puppet run (with a good, bad or no network, and
# sometimes a SIGKILL at a random point, or a disk that becomes full at a random point), a
# change of the requirements, damage to a file, a file system that is mounted in the venv or
# unmounted. The index can also refuse only pip. The disk can lose data in two ways:
#
#   empty  one write reports success, but the file has no bytes
#   power  the power goes off: files that were not written to the disk (fsync, sync) are empty
# Each run is the real provider in a forked process, on a real directory. Only the
# commands (python, pip, cp, sync) are simulated. After each step the disk is compared
# with a small model of these requirements:
#
#   WORKS       a venv that worked is at the path at each moment of a run, whatever happens
#   ALL_OR_NONE the venv has the old packages or the new ones, never a mix
#   DONE        a successful run gives the declared packages, and the next run does nothing
#   ONCE        no part of a file is downloaded twice, if the disk did not lose it
#   OFFLINE     when wheel_dir has all files, a run succeeds and uses no network
#   REUSE       a build from scratch occurs only when a copy is not possible
#   CONVERGES   one good run repairs everything, also after the disk lost data
#   SPACE       a run that fails on a full disk gives back the space that it used, and does not
#               start a second build, which would download again and fill the disk again. A run
#               that would need a second venv does not start when there is no space for it
#   REFUSED     when the index refuses a newer pip, the run continues with the old one
#   ASIDE       a build that cannot be deleted gets another name once, and later runs change
#               nothing. After the unmount, the next rebuild deletes it
#   TERMINATES  each run ends
#
# MODEL_WALKS=<n> and MODEL_SEED=<n> make a long run. A failure prints the shortest walk. A run
# with less than 400 walks from another seed does not check that it reached each rare case.
module PythonVenvModel
  CORE = ['bin/python', 'bin/pip', 'bin/activate', 'pyvenv.cfg'].freeze
  PARTS = 4 # parts of one download
  OLD_PIP = '22.0' # too old for wheel_dir: it must be upgraded first
  BUNDLED_PIP = '23.0' # it must be renewed before it uses the index
  LATEST_PIP = '26.0'
  BASE_PYTHON = '/usr/bin/python3.11'

  # The simulated commands. The state is on the disk, as it must survive a kill.
  class World
    attr_reader :dir, :plan

    # plan: network (:up, :down, :nopip or the number of parts until it breaks), kill (the number of
    # a tick, or [event, n]: the tick n after an event, such as [:install, 1]), space (how many
    # blocks the run can use before the disk is full), df (false: df does not work), empty (the
    # number of the write that gives an empty file), observe (see tick)
    def initialize(dir, plan)
      @dir = dir
      @plan = plan
      @ticks = 0
      @writes = 0
      @capacity = PythonVenvModel.used(dir) + plan[:space] if plan[:space]
      @budget = plan[:network].is_a?(Integer) ? plan[:network] : nil
    end

    def path(*names)
      File.join(dir, *names)
    end

    def log(event)
      @event = event[%r{\A\w+}].to_sym
      @event_tick = @ticks
      IO.write(path('events'), "#{event}\n", mode: 'a')
    end

    # Called before each change of the disk: observe the venv as an application, then maybe die
    def tick
      return if @observing
      @observing = true
      @ticks += 1
      problem = plan[:observe].call
      IO.write(path('violation'), "tick #{@ticks}: #{problem}\n", mode: 'a') if problem
      Process.kill(:KILL, Process.pid) if plan[:kill] && [@ticks, [@event, @ticks - @event_tick.to_i]].include?(plan[:kill])
      @observing = false
    end

    # Called after each write of a file
    def wrote(path)
      @writes += 1
      IO.write(path('unsynced'), "+#{File.stat(path).ino}\n", mode: 'a')
      return unless plan[:empty] == @writes
      File.truncate(path, 0)
      log("emptied #{File.basename(path)}")
    end

    # Called after a sync of one file, or of the complete disk
    def synced(path = nil)
      IO.write(path('unsynced'), path ? "-#{File.stat(path).ino}\n" : "-all\n", mode: 'a')
    end

    # Called before a write that needs a new block
    def need_space
      return if @capacity.nil? || PythonVenvModel.used(dir) < @capacity
      log("full #{@event}") unless @event == :full
      raise Errno::ENOSPC
    end

    # A command writes a part of its files, and then fails with the text of the C library
    def execute(cmd)
      simulate(cmd.map(&:to_s))
    rescue Errno::ENOSPC
      fail('OSError: [Errno 28] No space left on device')
    end

    def simulate(words)
      return venv(words.last) if words[1..2] == ['-m', 'venv']
      return copy(words[2], words[3]) if words.first == 'cp'
      if words.first == 'sync'
        synced
        return ok
      end
      return df if words.first == 'df'

      script = words[3] if words[1..2] == ['-I', '-c']
      provider = Puppet::Type::Python_venv::ProviderPip
      return fail("Could not execute posix command: Permission denied - #{words.first}") if words.first.start_with?(dir) && !File.size?(words.first)
      return relocate(*words.last(3)) if script == provider::RELOCATE_SCRIPT
      return verify(words[4], words[5], words[6]) if script == provider::VERIFY_SCRIPT
      return fetch(words[4], words[5]) if script == provider::FETCH_SCRIPT

      pip(File.dirname(words.first, 2), words)
    end

    def ok(text = '', status = 0)
      Puppet::Util::Execution::ProcessOutput.new(text, status)
    end

    def fail(text)
      ok(text, 1)
    end

    # --- commands -------------------------------------------------------------------
    def df
      return fail('df: not found') unless plan.fetch(:df, true)
      free = @capacity ? [@capacity - PythonVenvModel.used(dir), 0].max : 1_000_000
      log("df #{free}") if @capacity
      ok("Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/root 9999999 1 #{free * 4} 1% /\n")
    end

    def venv(target)
      log('venv')
      FileUtils.mkdir_p(File.join(target, 'bin'))
      FileUtils.mkdir_p(File.join(target, 'site'))
      CORE.each do |f|
        File.write(File.join(target, f), "#{target}\n")
        File.chmod(0o755, File.join(target, f))
      end
      begin
        install(target, 'pip', plan[:pip] || BUNDLED_PIP)
        ok
      rescue Errno::ENOSPC # python does not show the output of ensurepip
        fail("Error: Command '['#{target}/bin/python3', '-m', 'ensurepip']' returned non-zero exit status 1.")
      end
    end

    def copy(from, to)
      log('copy')
      FileUtils.mkdir_p(to)
      Dir.glob('**/*', File::FNM_DOTMATCH, base: from).sort.reject { |f| f.end_with?('.') }.each do |f|
        source = File.join(from, f)
        target = File.join(to, f)
        next FileUtils.mkdir_p(target) if File.directory?(source)
        File.write(target, File.read(source))
        File.chmod(File.stat(source).mode, target)
      end
      ok
    end

    def relocate(tmp, from, to)
      CORE.each do |f|
        file = File.join(tmp, f)
        text = File.read(file)
        File.write(file, text.sub(from, to))
        synced(file)
      end
      ok('{"ok": true}')
    end

    def verify(_mode, target, only = nil)
      packages = PythonVenvModel.packages(target)
      packages = packages.slice(only) if only
      ok = packages.values.none?(&:nil?) && File.size?(File.join(target, 'pyvenv.cfg')) && Dir.glob(File.join(target, 'bin', '*')).none? { |f| File.zero?(f) }
      ok(JSON.generate('ok' => ok, 'errors' => ok ? [] : ['damaged'], 'python' => '3.11', 'executable' => BASE_PYTHON,
                       'distributions' => packages.map { |n, v| "#{n}==#{v}" }.sort, 'files' => packages.size), ok ? 0 : 1)
    end

    # One package is two files: a stop between them leaves a mix. It also has a script.
    def install(target, name, version)
      ['a', 'b'].each { |part| File.write(File.join(target, 'site', "#{name}.#{part}"), "#{version}\n") }
      File.write(File.join(target, 'bin', name), "run\n") unless name == 'pip'
    end

    def pip(target, words)
      installed = PythonVenvModel.packages(target)
      if words.last == '--version' # this needs only one file of pip
        first = File.join(target, 'site', 'pip.a')
        return File.size?(first) ? ok("pip #{File.read(first).strip} from x (python 3.11)") : fail('pip is broken')
      end
      return fail('ImportError: pip is broken') if installed['pip'].nil?

      force = words.include?('--force-reinstall')
      wanted = wanted_packages(words)
      needed = wanted.reject { |name, version| installed[name] == version && !force }
      offline = words.include?('--no-index')
      wheel_dir = words[words.index('--find-links') + 1]
      wheels = needed.to_h { |name, version| [name, File.join(wheel_dir, wheel(name, version))] }
      missing = needed.reject { |name, _| File.exist?(wheels[name]) }
      damaged = (needed.keys - missing.keys).reject { |name| File.size(wheels[name]) == PARTS }

      if words.include?('--report')
        return fail('no route to the index') unless network?
        raise "pip #{installed['pip']} resolves with the index: it downloads whole files" if installed['pip'] < '25.3' && plan[:network] != :nopip
        log("resolve #{missing.map { |n, _| n }.join(',')}")
        File.write(words[words.index('--report') + 1], JSON.generate(needed))
        return ok
      end
      return fail('not in wheel_dir') if offline && missing.any?
      return fail("ERROR: Wheel '#{damaged.first}' is invalid.") if damaged.any?
      raise "pip uses the network: #{words}" unless offline
      return ok if words.include?('--dry-run')

      log("install #{needed.map { |n, _| n }.join(',')}") if needed.any?
      script = File.join(target, 'bin', 'pip')
      File.write(script, "#{target}\n") if needed.key?('pip')
      needed.each { |name, version| install(target, name, version) }
      ok
    rescue Errno::ENOSPC # pip cannot restore its own script on a full disk
      File.truncate(script, 0) if needed&.key?('pip')
      raise
    end

    def wanted_packages(words)
      return { 'pip' => LATEST_PIP } if words.include?('pip') && !words.include?('-r')
      files = words.each_index.select { |i| words[i] == '-r' }.map { |i| words[i + 1] }
      PythonVenvModel.parse(files.flat_map { |f| File.readlines(f, chomp: true) })
    end

    def wheel(name, version)
      "#{name}-#{version}-py3-none-any.whl"
    end

    def network?
      log('network')
      plan[:network] != :down && @budget != 0
    end

    def fetch(wheel_dir, report)
      incoming = File.join(wheel_dir, '.incoming')
      begin
        FileUtils.mkdir_p(incoming)
      rescue Errno::ENOSPC
        return ok('{"ok": false, "errors": ["wheel fetch crashed: OSError(28, \'No space left on device\')"]}', 1)
      end
      result = { 'ok' => true, 'present' => [], 'downloaded' => [], 'errors' => [] }
      if report == '--pip'
        return ok('{"ok": false, "errors": ["pip: no route to the index"]}', 1) unless network?
        return ok('{"ok": false, "refused": true, "errors": ["pip: HTTP 403"]}', 1) if plan[:network] == :nopip
        needed = { 'pip' => LATEST_PIP }
      else
        begin
          needed = JSON.parse(File.read(report))
        rescue JSON::ParserError => e
          return ok(JSON.generate('ok' => false, 'errors' => ["wheel fetch crashed: #{e.class}"]), 1)
        end
      end
      needed.each do |name, version|
        file = wheel(name, version)
        stored = File.join(wheel_dir, file)
        next result['present'] << file if File.size?(stored) == PARTS
        part = File.join(incoming, "#{file}.part")
        have = File.exist?(part) ? File.size(part) : 0
        begin
          while have < PARTS && network?
            @budget -= 1 if @budget
            File.write(part, 'x', mode: 'a')
            size = File.size(part)
            log("part #{file} #{have}") if size == have + 1
            have = size # less when the disk lost the file
          end
        rescue Errno::ENOSPC
          FileUtils.rm_f(part)
          log("dropped #{file}")
          result['errors'] << "#{file}: [Errno 28] No space left on device"
          break
        end
        next result['errors'] << "#{file}: gave up" if have < PARTS
        if File.size(part) != PARTS # the hash is not correct
          File.delete(part)
          log("dropped #{file}")
          next result['errors'] << "#{file}: sha256 mismatch"
        end
        synced(part)
        File.rename(part, stored)
        result['downloaded'] << file
      end
      result['ok'] = result['errors'].empty?
      ok(JSON.generate(result), result['ok'] ? 0 : 1)
    end
  end

  # Makes the changes of the disk visible to World#tick. Used only in a forked run.
  module Observed
    class << self
      attr_accessor :world

      def install(world)
        self.world = world
        hook(File.singleton_class, [:rename, :delete, :unlink])
        hook(File.singleton_class, [:symlink, :write, :binwrite], grows: true)
        watch_writes
        hook(Dir.singleton_class, [:rmdir, :unlink])
        hook(Dir.singleton_class, [:mkdir], grows: true)
        refuse_mounts
      end

      # Each file that has new content: File.write, and File.open as write_file_durably uses it
      def watch_writes
        File.singleton_class.prepend(Module.new do
          [:write, :binwrite].each do |name|
            define_method(name) do |path, *args, **options|
              super(path, *args, **options).tap { Observed.world.wrote(path) }
            end
          end

          def open(path, *args, **options)
            writes = block_given? && args.first.is_a?(Integer) && (args.first & File::WRONLY).positive?
            return super unless writes
            fsync = false
            result = super(path, *args, **options) do |file|
              file.define_singleton_method(:fsync) { (fsync = true) && super() }
              yield file
            end
            Observed.world.wrote(path)
            Observed.world.synced(path) if fsync
            result
          end
        end)
      end

      # A mount point moves with its parent directory, but nothing can delete it
      def refuse_mounts
        Dir.singleton_class.prepend(Module.new do
          def rmdir(path)
            raise Errno::EBUSY, path if PythonVenvModel.mounts(Observed.world.dir).include?(File.stat(path).ino)
            super(path)
          end
        end)
      end

      def hook(target, names, grows: false)
        target.prepend(Module.new do
          names.each do |name|
            define_method(name) do |*args, **options|
              Observed.world.tick
              Observed.world.need_space if grows
              super(*args, **options)
            end
          end
        end)
      end
    end
  end

  module_function

  # The inodes of the mount points: a copy of such a directory is a usual directory
  def mounts(dir)
    file = File.join(dir, 'mounts')
    File.exist?(file) ? File.readlines(file).map(&:to_i) : []
  end

  def parse(lines)
    lines.map { |l| l.split('==') }.to_h
  end

  # The blocks of one directory
  def blocks(dir)
    Dir.glob('**/*', File::FNM_DOTMATCH, base: File.join(dir, '')).count { |f| !f.end_with?('/.') }
  end

  # Blocks on the disk: one for each file, directory and symlink, and one for each downloaded part
  def used(dir)
    names = Dir.glob('**/*', File::FNM_DOTMATCH, base: dir).reject { |f| f.end_with?('/.') || !f.include?('/') }
    names.size + names.grep(%r{\Awhls/.*\.(part|whl)\z}).sum { |f| File.size(File.join(dir, f)) }
  end

  # The same without what each run can leave: the complete files in wheel_dir, for the next
  # run, and two empty directories
  def used_without_wheels(dir)
    used(dir) - (Dir.glob(File.join(dir, 'whls', '*.whl')).size * (PARTS + 1)) -
      ['app/.venv.builds', 'whls/.incoming'].count { |f| File.directory?(File.join(dir, f)) }
  end

  # {name => version}; nil as version when the two files of a package differ
  def packages(venv)
    Dir.glob(File.join(venv, 'site', '*.a')).sort.map { |a|
      versions = [a, a.sub(%r{a\z}, 'b')].map { |f| File.exist?(f) ? File.read(f).strip : '' }
      [File.basename(a, '.a'), (versions.uniq.size == 1 && !versions.first.empty?) ? versions.first : nil]
    }.to_h
  end

  # What an application sees at the path: its packages without pip, or a text with the problem
  def look(path)
    return 'nothing at the path' unless File.exist?(path)
    CORE.each do |f|
      file = File.join(path, f)
      return "#{f} is missing" unless File.size?(file)
      return "#{f} names another venv" unless File.realpath(File.read(file).strip) == File.realpath(path)
    end
    found = packages(path)
    return "mixed package files: #{found}" if found.value?(nil)
    empty = found.keys.reject { |name| File.size?(File.join(path, 'bin', name)) }
    return "empty scripts: #{empty}" if empty.any?
    found.reject { |name, _| name == 'pip' }
  rescue Errno::ENOENT => e
    "not usable: #{e.message}"
  end
end

describe 'python_venv: model of atomic, incremental installs from wheel_dir' do
  model = PythonVenvModel
  provider_class = Puppet::Type.type(:python_venv).provider(:pip)

  # One walk against one directory
  walker = Class.new do
    attr_reader :labels

    define_method(:initialize) do |dir, start|
      @dir = dir
      @labels = []
      @mounts = 0 # all mounts of the walk
      @declared = { 'app' => '1', 'lib' => '1' }
      @exchange = start[:exchange]
      @list = start[:list] # the module writes the requirements to a file
      @pip = start[:pip]
      @active = nil # the packages that the path must have; nil when no working venv is known
      @blocked = nil # the reason why the next build cannot start as a copy
      # The path can be missing after a kill, but only without the exchange of names. The next
      # run then gives the old packages or those of the killed run.
      @gap = nil
      build_start(start[:venv])
    end

    define_method(:path) { |*names| File.join(@dir, *names) }
    define_method(:venv) { path('app', 'venv') }
    define_method(:wheel_dir) { path('whls') }
    define_method(:lines) { |packages| packages.map { |n, v| "#{n}==#{v}\n" }.join }
    define_method(:events) { File.exist?(path('events')) ? File.readlines(path('events'), chomp: true) : [] }

    define_method(:resource) do
      File.write(path('requirements.txt'), lines(@declared))
      source = @list ? { requirements: lines(@declared).split("\n") } : { requirements_files: [path('requirements.txt')] }
      Puppet::Type.type(:python_venv).new(path: venv, python_executable: '/usr/bin/python3', atomic: true, incremental: true, wheel_dir: wheel_dir, **source)
    end

    # The venv before the first run: none, or a directory from an older module version
    define_method(:build_start) do |kind|
      FileUtils.mkdir_p([path('app'), wheel_dir])
      return if kind == :none

      world = model::World.new(@dir, network: :up, observe: -> {}, pip: @pip)
      world.venv(venv)
      @declared.each { |name, version| world.install(venv, name, version) }
      inputs = provider_class.new(resource).calculate_expected_state
      state = if kind == :legacy
                inputs.reject { |k, _| k == 'system_site_packages' }.merge('pip_freeze_hash' => 'x')
              else
                { 'format' => 2, 'inputs' => inputs, 'interpreter' => { 'python' => '3.11', 'executable' => model::BASE_PYTHON, 'base_executable' => model::BASE_PYTHON },
                  'distributions' => (@declared.map { |n, v| "#{n}==#{v}" } + ["pip==#{@pip || model::BUNDLED_PIP}"]).sort }
              end
      if kind == :no_marker # 0.1.3 was stopped before it wrote the marker
        @blocked = 'no marker'
      else
        File.write(File.join(venv, '.requirements_state'), JSON.generate(state))
      end
      File.delete(path('events'))
      @active = @declared.dup
      label("start #{kind}")
    end

    define_method(:label) { |name| @labels << name }

    # The real provider in a child process, as Puppet uses it. Returns :ok, :failed or :killed.
    define_method(:puppet_run) do |plan|
      res = resource
      allowed = [@active, @declared, @gap]
      observe = -> do
        seen = model.look(venv)
        next if @active.nil? || allowed.include?(seen)
        next if !@exchange && seen == 'nothing at the path'
        "the application sees #{seen}, allowed: #{allowed.uniq}"
      end
      exchange = @exchange
      pid = fork do
        world = model::World.new(@dir, plan.merge(observe: observe, pip: @pip))
        provider = provider_class.new(res)
        provider.define_singleton_method(:resolved_base_python) { model::BASE_PYTHON }
        provider.define_singleton_method(:execute) do |cmd, options = {}|
          result = world.execute(cmd)
          raise Puppet::ExecutionFailure, result.to_s if options[:failonfail] && result.exitstatus != 0
          result
        end
        provider.define_singleton_method(:exchange) do |first, second|
          world.tick
          exchange ? super(first, second) : false
        end
        Puppet::Util::Log.level = :crit
        model::Observed.install(world)
        # A venv of 0.1.0 in the walk is based on a file, not on a real python
        provider.define_singleton_method(:committed_base_python) { |_state| model::BASE_PYTHON }
        # The size of a directory entry is not the same on each filesystem
        provider.define_singleton_method(:disk_usage) { |d| model.blocks(d) * 4096 }
        begin
          if !provider.exists?
            provider.create
          elsif !provider.requirements_in_sync?
            provider.sync_requirements
          end
          exit!(0)
        rescue Puppet::Error, Errno::ENOSPC # Puppet reports both as a failed resource
          exit!(1)
        rescue Exception => e # rubocop:disable Lint/RescueException
          IO.write(path('violation'), "unexpected #{e.class}: #{e.message} #{e.backtrace.first(3)}\n", mode: 'a')
          exit!(2)
        end
      end
      begin
        _, status = Timeout.timeout(60) { Process.wait2(pid) }
      rescue Timeout::Error
        Process.kill(:KILL, pid)
        Process.wait(pid)
        raise "TERMINATES: the run did not end, events #{events.last(5)}"
      end
      status.signaled? ? :killed : { 0 => :ok, 1 => :failed }.fetch(status.exitstatus, :crashed)
    end

    # --- steps ----------------------------------------------------------------------
    define_method(:step) do |name, *args|
      send(name, *args)
    end

    # `lost`: {empty: number of the write}, or {power: seed}, for a kill that is a power failure
    define_method(:run) do |network, kill = nil, space = nil, df = true, lost = {}|
      have = (@declared.map { |n, v| "#{n}-#{v}-py3-none-any.whl" } + ["pip-#{model::LATEST_PIP}-py3-none-any.whl"])
             .all? { |f| File.size?(File.join(wheel_dir, f)) == model::PARTS }
      FileUtils.rm_f(path('unsynced'))
      committed = @active == @declared
      before = events.size
      used = model.used_without_wheels(@dir)
      size = model.blocks(venv)
      result = puppet_run(network: network, kill: kill, space: space, df: df, empty: lost[:empty])
      power_failure(Random.new(lost[:power])) if lost[:power] && result == :killed
      new_events = events.drop(before)
      emptied = new_events.grep(%r{\Aemptied })
      if emptied.any?
        @blocked ||= 'a file was emptied'
        label("#{result} emptied")
        emptied.each { |e| label("emptied #{e[%r{\.(part|whl)|[a-z_]+\z|\.[a-z_]+}]}") }
      end
      full = new_events.grep(%r{\Afull }).first
      free = new_events.map { |e| e[%r{\Adf (\d+)}, 1] }.compact.first&.to_i
      refused = result == :failed && new_events.last.to_s.start_with?('df ')
      check('REFUSED', network != :nopip || kill || space || emptied.any? || @pip || result == :ok) { "the run failed, events #{new_events}" }
      check('no violation', !File.exist?(path('violation'))) { File.read(path('violation')) }

      seen = model.look(venv)
      gap = !@exchange && seen == 'nothing at the path' && result == :killed
      check('WORKS and ALL_OR_NONE after the run', @active.nil? || gap || [@active, @declared, @gap].include?(seen)) { "seen #{seen}, was #{@active}, declared #{@declared}" }
      parts = events.each_with_object([]) do |e, list|
        list << e if e.start_with?('part ')
        list.reject! { |p| p.start_with?(e.sub('dropped', 'part')) } if e.start_with?('dropped ')
        list.reject! { |p| p.start_with?(e.sub('emptied', 'part').sub(%r{\.part\z}, '')) } if e.start_with?('emptied ')
      end
      check('ONCE', parts.uniq.size == parts.size) { parts.tally.select { |_, n| n > 1 }.to_s }
      check('OFFLINE uses no network', !have || emptied.any? || new_events.grep(%r{\A(network|part|resolve)}).empty?) { new_events.to_s }
      check('OFFLINE succeeds', !have || emptied.any? || full || refused || result != :failed) { "failed with all files in wheel_dir, events #{new_events}" }
      check('REUSE', !new_events.include?('venv') || @active.nil? || @blocked || attempts_used?(new_events)) { "built from scratch, events #{new_events}" }
      check('one build in a failed download', new_events.count('venv') <= 1 || have || emptied.any?) { new_events.to_s }
      check('SPACE: a second venv only with space for it', free.nil? || refused == (free < size * 1.1)) { "#{free} blocks free, the venv has #{size}, events #{new_events}" }
      if refused
        check('SPACE: a refused run writes nothing', new_events.size == 1 && model.used_without_wheels(@dir) <= used) { new_events.to_s }
        label('refused')
      end
      if full
        check('SPACE: no build after the disk was full', new_events.drop(new_events.index(full)).none?('venv')) { new_events.to_s }
        now = model.used_without_wheels(@dir)
        check('SPACE: the space is given back', result != :failed || now <= used) { "used #{used} blocks before the run, #{now} after it, events #{new_events}" }
        label("#{result} #{full}")
        label("#{result} full disk")
      end

      label("#{result} #{network.is_a?(Integer) ? 'bad' : network} network")
      label('gap repaired') if @gap && !gap
      label('gap') if gap
      @active = @gap if @gap && seen == @gap
      @gap = (@gap || @declared.dup if gap)
      label('upgrade in a copy') if result == :ok && new_events.include?('copy') && !new_events.include?('venv')
      label('continued in a copy') if result == :ok && new_events.grep(%r{\Ainstall}).any? && (new_events & ['copy', 'venv']).empty?
      label('build from scratch') if result == :ok && new_events.include?('venv')
      label('finished without network') if result == :ok && have && !committed
      label('attempts used') if attempts_used?(new_events)
      label('switched, then killed') if result == :killed && seen == @declared && !committed
      if seen == @declared && (result == :ok || !committed)
        @active = @declared.dup
        @blocked = nil if result == :ok
      end
      finished if result == :ok
    end

    # A copy in which MAX_INCREMENTAL_ATTEMPTS installs stopped is not used again
    define_method(:attempts_used?) do |new_events|
      new_events.include?('venv') && events.take(events.size - new_events.size).reverse.take_while { |e| e != 'copy' }.grep(%r{\Ainstall}).size >= provider_class::MAX_INCREMENTAL_ATTEMPTS
    end

    # Files that were not written to the disk are empty after the next start. Not each one: the
    # system writes some of them earlier.
    define_method(:power_failure) do |random|
      label('power failure')
      return unless File.exist?(path('unsynced'))
      unsynced = File.readlines(path('unsynced'), chomp: true).each_with_object([]) do |line, list|
        next list.clear if line == '-all'
        line.start_with?('+') ? list << line[1..].to_i : list.delete(line[1..].to_i)
      end
      Dir.glob('{app,whls}/**/*', File::FNM_DOTMATCH, base: @dir).sort.each do |f|
        file = path(f)
        next if File.symlink?(file) || !File.file?(file) || !unsynced.include?(File.stat(file).ino) || random.rand(4).zero?
        File.truncate(file, 0)
        IO.write(path('events'), "emptied #{File.basename(f)}\n", mode: 'a')
      end
    end

    define_method(:finished) do
      check('DONE', model.look(venv) == @declared) { "seen #{model.look(venv)}, declared #{@declared}" }
      left = Dir.children(path('app')) - ['.venv.builds', 'venv'] + Dir.glob(path('app', '.venv.builds', '*')).reject { |f| File.realpath(f) == File.realpath(venv) }
      aside = left.grep(%r{/undeletable-\h{8}\z})
      check('no leftovers', (left - aside).empty?) { left.to_s }
      check('ASIDE: one for each mount', aside.size <= @mounts) { "#{aside}, #{@mounts} mounts" }
      label('set aside') if aside.any?
      before = events.size
      files = all_files
      check('DONE: the next run succeeds', puppet_run(network: :down) == :ok) { File.exist?(path('violation')) ? File.read(path('violation')) : 'it failed' }
      check('DONE: the next run does nothing', events.size == before) { events.drop(before).to_s }
      check('DONE: the next run changes no file', all_files == files) { "#{files - all_files} -> #{all_files - files}" }
    end

    define_method(:all_files) { Dir.glob('**/*', File::FNM_DOTMATCH, base: path('app')).sort }

    define_method(:change) do |kind, version|
      @declared = case kind
                  when :bump then @declared.merge('app' => version)
                  when :add then @declared.merge('extra' => version)
                  else @declared.reject { |n, _| n == 'extra' }
                  end
      # Compared with the committed venv, not with the last declared packages
      @blocked = 'removed' if @active && (@active.keys - @declared.keys).any?
      @blocked = nil if @blocked == 'removed' && @active && (@active.keys - @declared.keys).empty?
      label("change #{kind}")
    end

    define_method(:damage) do
      target = File.join(venv, 'site', 'app.a')
      return unless File.exist?(target)
      File.truncate(target, 0)
      @active = nil # nothing can work until a run repairs it
      @blocked = 'damaged'
      label('damage')
    end

    define_method(:mount) do
      point = File.join(venv, 'data')
      return if !File.exist?(File.join(venv, 'bin')) || File.exist?(point)
      Dir.mkdir(point)
      File.write(path('mounts'), "#{File.stat(point).ino}\n", mode: 'a')
      @mounts += 1
      label('mount')
    end

    define_method(:unmount) do
      return unless File.exist?(path('mounts'))
      File.delete(path('mounts'))
      label('unmount')
    end

    # The last step of a walk with a mount
    define_method(:clean_up) do
      return if @mounts.zero?
      unmount
      change(:bump, '9')
      run(:up)
      left = Dir.glob(path('app', '.venv.builds', 'undeletable-*'))
      check('ASIDE: deleted after the unmount', left.empty? && @active == @declared) { "#{left}, active #{@active}" }
    end

    define_method(:converge) do
      run(:up)
      check('CONVERGES', @active == @declared) do
        builds = Dir.glob(path('app', '.venv.builds', '*')).map { |f| File.basename(f) }
        "seen #{model.look(venv)}, declared #{@declared}, last events #{events.last(12)}, builds #{builds}"
      end
    end

    define_method(:check) do |property, value, &detail|
      raise "#{property}: #{detail.call}" unless value
    end
  end

  # Choice 0 of each list is the simplest one
  define_method(:random_walk) do |random|
    start = { venv: [:none, :format2, :legacy, :no_marker][random.rand(4)], exchange: random.rand(4) != 3, pip: (model::OLD_PIP if random.rand(4) == 3),
              list: random.rand(2) == 1 }
    versions = ['1', '2', '3']
    steps = Array.new(random.rand(2..9)) do
      case random.rand(13)
      when 0..5
        [:run, [:up, :down, random.rand(1..9), random.rand(1..9), :nopip][random.rand(5)], [nil, nil, random.rand(1..90)][random.rand(3)],
         [nil, nil, random.rand(0..50)][random.rand(3)], random.rand(2).zero?, [{}, {}, { empty: random.rand(1..60) }, { power: random.rand(1000) }][random.rand(4)]]
      when 6..7 then [:change, :bump, versions[random.rand(3)]]
      when 8 then [:change, [:add, :remove][random.rand(2)], versions[random.rand(3)]]
      when 9 then [:damage]
      when 10..11 then [:mount]
      else [:unmount]
      end
    end
    [start, steps]
  end

  # Returns [labels, nil] or [labels, error text]
  define_method(:walk) do |start, steps|
    dir = Dir.mktmpdir('python_venv_model')
    walker_instance = walker.new(dir, start)
    begin
      (steps + [[:converge], [:clean_up]]).each { |s| walker_instance.step(*s) }
      [walker_instance.labels, nil]
    rescue RuntimeError => e
      [walker_instance.labels, e.message]
    end
  ensure
    FileUtils.rm_rf(dir)
  end

  # Remove steps while the walk still fails. Bound: each pass removes a step or is the last.
  def shorten(start, steps)
    steps.size.times do
      shorter = steps.each_index.map { |i| steps[0...i] + steps[i + 1..] }.find { |s| walk(start, s).last }
      return steps unless shorter
      steps = shorter
    end
    steps
  end

  def expect_walk(start, steps, wanted = [])
    labels, error = walk(start, steps)
    if error
      steps = shorten(start, steps)
      raise "#{walk(start, steps).last || error}\n  start: #{start}\n  steps: #{steps}"
    end
    expect(labels).to include(*wanted) unless wanted.empty?
    labels
  end

  # Rare cases, each with the labels that it must reach
  {
    'a first install on a bad link, over several runs' =>
      [{ venv: :none, exchange: true }, [[:run, 3], [:run, 3], [:run, :down], [:run, 9]], ['failed bad network', 'failed down network', 'ok bad network']],
    'an upgrade that needs many runs to download stays in one copy' =>
      [{ venv: :format2, exchange: true }, [[:change, :bump, '2']] + ([[:run, 1]] * 14), ['start format2', 'failed bad network', 'continued in a copy']],
    'an old marker is upgraded in a copy' =>
      [{ venv: :legacy, exchange: true }, [[:change, :bump, '2'], [:run, :up]], ['start legacy', 'upgrade in a copy']],
    'a venv without a marker stays until a new one is complete' =>
      [{ venv: :no_marker, exchange: true }, [[:run, :down], [:run, 3], [:run, :down], [:run, :up]], ['start no_marker', 'failed down network', 'failed bad network', 'build from scratch']],
    'an old pip in the venv is upgraded in the copy' =>
      [{ venv: :format2, exchange: true, pip: model::OLD_PIP }, [[:change, :bump, '2'], [:run, :down], [:run, :up]], ['failed down network', 'continued in a copy']],
    'a removed package needs a build from scratch' =>
      [{ venv: :format2, exchange: true }, [[:change, :add, '1'], [:run, :up], [:change, :remove, '1'], [:run, :up]], ['build from scratch']],
    'a damaged venv is repaired without network' =>
      [{ venv: :none, exchange: true }, [[:run, :up], [:damage], [:run, :down]], ['damage', 'finished without network']],
    'an old build with a mount point is set aside once' =>
      [{ venv: :format2, exchange: true }, [[:mount], [:change, :bump, '2'], [:run, :up], [:change, :bump, '3'], [:run, :up]], ['mount', 'set aside', 'unmount']],
    'an index without pip does not stop an upgrade' =>
      [{ venv: :format2, exchange: true }, [[:change, :bump, '2'], [:run, :nopip]], ['ok nopip network', 'upgrade in a copy']],
    'a pip that is too old for wheel_dir needs the newer one' =>
      [{ venv: :format2, exchange: true, pip: model::OLD_PIP }, [[:change, :bump, '2'], [:run, :nopip]], ['failed nopip network']],
  }.each do |name, (start, steps, wanted)|
    it(name) { expect_walk(start, steps, wanted) }
  end

  # A kill at each point of an upgrade from a directory, with and without the exchange
  [[true, []], [false, ['gap', 'gap repaired']]].each do |exchange, wanted|
    it "an upgrade that is killed at each point, #{exchange ? 'with' : 'without'} the exchange of names" do
      labels = []
      (1..400).each do |kill|
        found = expect_walk({ venv: :format2, exchange: exchange }, [[:change, :bump, '2'], [:run, :up, kill], [:run, :down]])
        labels |= found
        break unless found.include?('killed up network')
      end
      expect(labels).to include('killed up network', 'ok up network', 'switched, then killed', *wanted)
    end
  end

  it 'a venv without a marker, with a new build that is killed at each point' do
    walks = (1..400).lazy.map { |kill| expect_walk({ venv: :no_marker, exchange: true }, [[:run, :up, kill], [:run, :down], [:run, :up]]) }
    labels = walks.take_while { |found| found.include?('killed up network') }.to_a.flatten
    expect(labels).to include('failed down network', 'ok down network', 'build from scratch')
  end

  # The kill can leave the old directory next to the path, and the next run has a new version
  it 'an upgrade of a venv with a mount point, killed at each point' do
    walks = (1..400).lazy.map do |kill|
      expect_walk({ venv: :format2, exchange: true }, [[:mount], [:change, :bump, '2'], [:run, :up, kill], [:change, :bump, '3'], [:run, :up]])
    end
    labels = walks.take_while { |found| found.include?('killed up network') }.to_a.flatten
    expect(labels).to include('switched, then killed', 'set aside', 'unmount')
  end

  # The same for a disk that becomes full. Then there is space again, but no network. Without
  # df, the run does not know that the space is too small.
  {
    'an upgrade in a copy' => [{ venv: :format2, exchange: true }, [[:change, :bump, '2']], ['refused', 'failed full copy', 'failed full install', 'failed full network']],
    'a first install' => [{ venv: :none, exchange: true }, [], ['failed full venv', 'failed full install', 'failed full network']],
    'a build from scratch' => [{ venv: :none, exchange: false }, [[:change, :add, '1'], [:run, :up], [:change, :remove, '1']], ['failed full venv', 'failed full install']],
    'a repair' => [{ venv: :none, exchange: true }, [[:run, :up], [:damage]], ['failed full venv', 'failed full install']],
    'a repair with an old pip' => [{ venv: :none, exchange: true, pip: model::OLD_PIP }, [[:run, :up], [:damage]], ['failed full venv', 'failed full install']],
  }.each do |name, (start, steps, wanted)|
    it "#{name} on a disk that is full at each point" do
      labels = [true, false].flat_map do |df|
        walks = 200.times.lazy.map { |space| expect_walk(start, steps + [[:run, :up, nil, space, df], [:run, :up], [:run, :down]]) }
        walks.take_while { |found| found.grep(%r{full|refused}).any? }.to_a.flatten
      end
      expect(labels).to include(*wanted)
    end
  end

  # A disk that loses data: one empty file for each write of a run, and a power failure at each
  # point of a run. The next run has network, and the run after it does not.
  {
    'a first install' => [{ venv: :none, exchange: true }, []],
    'an upgrade in a copy' => [{ venv: :format2, exchange: true }, [[:change, :bump, '2']]],
    'a build from scratch' => [{ venv: :none, exchange: true }, [[:change, :add, '1'], [:run, :up], [:change, :remove, '1']]],
    'an upgrade from a directory without the exchange of names' => [{ venv: :format2, exchange: false }, [[:change, :bump, '2']]],
  }.each do |name, (start, steps)|
    [false, true].each do |list|
      from = list ? 'the list of the module' : 'a requirements file'
      it "#{name} from #{from}: an empty file at each write" do
        walks = (1..400).lazy.map { |write| expect_walk(start.merge(list: list), steps + [[:run, :up, nil, nil, true, { empty: write }], [:run, :up], [:run, :down]]) }
        labels = walks.take_while { |found| found.grep(%r{emptied}).any? }.to_a.flatten
        expect(labels).to include('ok emptied', 'failed emptied')
      end

      next if list && name != 'an upgrade in a copy'

      it "#{name} from #{from}: a power failure at each point" do
        walks = (1..400).lazy.map { |kill| expect_walk(start.merge(list: list), steps + [[:run, :up, kill, nil, true, { power: kill }], [:run, :up], [:run, :down]]) }
        labels = walks.take_while { |found| found.include?('power failure') }.to_a.flatten
        expect(labels).to include('power failure', 'killed emptied')
      end
    end
  end

  it 'a pip that a killed upgrade broke in the copy does not block the next runs' do
    # Tick 1 is before the script of pip, tick 3 is between the two files of the package
    expect_walk({ venv: :format2, exchange: true, pip: model::OLD_PIP }, [[:change, :bump, '2'], [:run, :up, [:install, 3]], [:run, :up]],
                ['killed up network', 'upgrade in a copy'])
  end

  # Killed while it deletes a copy, and then the requirements of that copy are declared again
  it 'a copy that was deleted in part is not used again' do
    labels = (1..30).flat_map do |kill|
      expect_walk({ venv: :format2, exchange: true },
                  [[:change, :bump, '2'], [:run, 1], [:change, :bump, '3'], [:run, :down, kill], [:change, :bump, '2'], [:run, :up]])
    end
    expect(labels).to include('killed down network', 'upgrade in a copy', 'continued in a copy')
  end

  it 'installs that are killed again and again end in a build from scratch' do
    expect_walk({ venv: :none, exchange: true },
                [[:run, :up], [:change, :bump, '2'], [:run, :up, [:install, 1]], [:run, :down, [:install, 1]], [:run, :down, [:install, 1]], [:run, :down]],
                ['killed down network', 'attempts used'])
  end

  it 'random walks' do
    seed = Integer(ENV.fetch('MODEL_SEED', '4000'))
    count = Integer(ENV.fetch('MODEL_WALKS', '60'))
    labels = Hash.new(0)
    count.times do |i|
      random = Random.new(seed + i)
      start, steps = random_walk(random)
      begin
        expect_walk(start, steps).each { |l| labels[l] += 1 }
      rescue RuntimeError => e
        raise "MODEL_SEED=#{seed + i} MODEL_WALKS=1: #{e.message}"
      end
    end
    puts "    #{count} walks from seed #{seed}: #{labels.sort_by { |_, n| -n }.map { |l, n| "#{l} #{n}" }.join(', ')}" if ENV['MODEL_WALKS']
    next if count < 400 && (ENV['MODEL_SEED'] || ENV['MODEL_WALKS'])
    expect(labels.keys).to include('start format2', 'start legacy', 'start no_marker', 'ok up network', 'ok bad network', 'ok down network', 'failed bad network',
                                   'failed down network', 'killed up network', 'killed bad network', 'upgrade in a copy', 'continued in a copy',
                                   'build from scratch', 'finished without network', 'change bump', 'change add', 'change remove', 'damage',
                                   'failed full disk', 'refused', 'mount', 'unmount', 'set aside', 'ok nopip network', 'failed nopip network',
                                   'power failure', 'ok emptied', 'failed emptied', 'killed emptied')
  end
end
