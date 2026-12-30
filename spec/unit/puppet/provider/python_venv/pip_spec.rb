# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'open3'

describe Puppet::Type.type(:python_venv).provider(:pip) do
  let(:tmpdir) { Dir.mktmpdir('python_venv_spec') }
  let(:venv) { File.join(tmpdir, 'venv') }
  let(:req_file) { File.join(tmpdir, 'requirements.txt') }
  let(:base_python) { '/usr/bin/python3.11' }
  let(:verify) { :size }
  let(:resource_params) do
    {
      path: venv,
      python_executable: '/usr/bin/python3',
      requirements: ['requests==2.28.1', 'flask==2.2.2'],
      requirements_files: [req_file],
      pip_args: ['--index-url', 'https://mirror.example/simple'],
      verify: verify,
      atomic: false,
    }
  end
  let(:resource) { Puppet::Type.type(:python_venv).new(resource_params) }
  let(:provider) { described_class.new(resource) }

  let(:verifier_ok) do
    {
      'ok' => true,
      'python' => '3.11',
      'executable' => base_python,
      'distributions' => ['flask==2.2.2', 'pip==24.0', 'requests==2.28.1'],
      'files' => 1234,
    }
  end

  # Lay out the files exists? looks at, as python -m venv would
  def make_venv(dir)
    FileUtils.mkdir_p(File.join(dir, 'bin'))
    ['bin/python', 'bin/pip', 'bin/activate', 'pyvenv.cfg'].each do |f|
      path = File.join(dir, f)
      File.write(path, "content\n")
      File.chmod(0o755, path)
    end
  end

  def state_file
    File.join(venv, '.requirements_state')
  end

  def write_committed_state(overrides = {})
    state = {
      'format' => 2,
      'inputs' => provider.calculate_expected_state,
      'interpreter' => { 'python' => '3.11', 'executable' => base_python, 'base_executable' => base_python },
      'distributions' => verifier_ok['distributions'],
      'files' => 1234,
    }.merge(overrides)
    File.write(state_file, JSON.generate(state))
  end

  def process_output(text, status)
    Puppet::Util::Execution::ProcessOutput.new(text, status)
  end

  before(:each) do
    File.write(req_file, "six==1.16.0\n# comment\n")
    allow(provider).to receive(:resolved_base_python).and_return(base_python)
  end

  after(:each) { FileUtils.rm_rf(tmpdir) }

  describe '#exists?' do
    it 'is true for a complete venv' do
      make_venv(venv)
      expect(provider.exists?).to be true
    end

    it 'is false when the directory is missing' do
      expect(provider.exists?).to be false
    end

    ['bin/python', 'bin/pip', 'bin/activate', 'pyvenv.cfg'].each do |f|
      it "is false when #{f} is zero-sized" do
        make_venv(venv)
        File.write(File.join(venv, f), '')
        expect(provider.exists?).to be false
      end
    end

    it 'is false when pyvenv.cfg is missing' do
      make_venv(venv)
      File.delete(File.join(venv, 'pyvenv.cfg'))
      expect(provider.exists?).to be false
    end
  end

  describe '#calculate_expected_state' do
    it 'tracks files, individual requirements and system_site_packages' do
      state = provider.calculate_expected_state
      expect(state["file:#{req_file}"]).to eq(Digest::SHA256.hexdigest(File.read(req_file)))
      expect(state["file_list:#{req_file}"]).to eq(['six==1.16.0'])
      expect(state['individual_requirements_list']).to eq(['flask==2.2.2', 'requests==2.28.1'])
      expect(state['individual_requirements']).to eq(Digest::SHA256.hexdigest("flask==2.2.2\nrequests==2.28.1"))
      expect(state['system_site_packages']).to be false
    end

    it 'has no keys for individual requirements when there are none' do
      resource[:requirements] = []
      expect(provider.calculate_expected_state.keys).to eq(["file:#{req_file}", "file_list:#{req_file}", 'system_site_packages'])
    end

    it 'tracks a file that is not valid UTF-8' do
      File.binwrite(req_file, "six==1.16.0 # \xff\n")
      expect(provider.calculate_expected_state).to include("file:#{req_file}" => Digest::SHA256.file(req_file).hexdigest, "file_list:#{req_file}" => ['six==1.16.0'])
    end

    it 'raises when a requirements file is missing' do
      File.delete(req_file)
      expect { provider.calculate_expected_state }.to raise_error(Puppet::Error, %r{does not exist})
    end
  end

  describe '#resolved_base_python' do
    let(:python) { File.join(tmpdir, 'python3.99') }

    before(:each) do
      allow(provider).to receive(:resolved_base_python).and_call_original
      File.write(python, '')
      File.chmod(0o755, python)
      File.symlink(python, File.join(tmpdir, 'python-link'))
    end

    it 'is the real path of python_executable' do
      resource[:python_executable] = File.join(tmpdir, 'python-link')
      expect(provider.resolved_base_python).to eq(File.realpath(python))
    end

    it 'is python3 from the PATH by default' do
      resource.delete(:python_executable)
      allow(described_class).to receive(:command).with(:python3).and_return('python3')
      allow(Puppet::Util).to receive(:which).with('python3').and_return(File.join(tmpdir, 'python-link'))
      expect(provider.resolved_base_python).to eq(File.realpath(python))
    end

    it 'raises when there is no such file or command' do
      resource[:python_executable] = File.join(tmpdir, 'none')
      expect { provider.resolved_base_python }.to raise_error(Puppet::Error, %r{Python executable not found: .*/none})
      resource.delete(:python_executable)
      allow(described_class).to receive(:command).and_raise(Puppet::MissingCommand.new('python3'))
      allow(Puppet::Util).to receive(:which).with('python3').and_return(nil)
      expect { provider.resolved_base_python }.to raise_error(Puppet::Error, %r{Python executable not found: python3})
    end
  end

  describe '#requirements_in_sync?' do
    before(:each) do
      make_venv(venv)
      allow(provider).to receive(:run_verifier).and_return(verifier_ok)
    end

    it 'is true when the venv does not exist (ensure handles it)' do
      FileUtils.rm_rf(venv)
      expect(provider.requirements_in_sync?).to be true
    end

    it 'is true when committed, unchanged and verified' do
      write_committed_state
      expect(provider).to receive(:run_verifier).with('size').and_return(verifier_ok)
      expect(provider.requirements_in_sync?).to be true
    end

    it 'is false when the commit marker is missing' do
      expect(Puppet).not_to receive(:warning)
      expect(provider.requirements_in_sync?).to be false
      expect(provider.out_of_sync_reason).to match(%r{marker is missing})
    end

    ['[]', 'null', '1'].each do |json|
      it "is false when the commit marker is #{json}" do
        File.write(state_file, json)
        expect(provider.out_of_sync_reason).to match(%r{marker is missing or unreadable})
      end
    end

    ['inputs', 'interpreter'].each do |key|
      it "is false when the commit marker has no #{key}" do
        write_committed_state(key => nil)
        expect(provider.requirements_in_sync?).to be false
      end
    end

    it 'is true with files in the builds directory when atomic is false: it is not used then' do
      write_committed_state
      FileUtils.mkdir_p(File.join(tmpdir, '.venv.builds', 'x'))
      expect(provider.requirements_in_sync?).to be true
    end

    it 'is false when the commit marker is corrupted' do
      File.write(state_file, '{"format": 2, "inpu')
      expect(provider.requirements_in_sync?).to be false
    end

    it 'is false when the commit marker is zero-sized' do
      File.write(state_file, '')
      expect(provider.requirements_in_sync?).to be false
    end

    it 'is false when a requirement changes' do
      write_committed_state
      File.write(req_file, "six==1.17.0\n")
      expect(provider.requirements_in_sync?).to be false
      expect(provider.out_of_sync_reason).to eq('declared requirements changed')
    end

    it 'is false when a requirements file is removed from the resource' do
      write_committed_state
      resource[:requirements_files] = []
      expect(provider.requirements_in_sync?).to be false
    end

    it 'is false when system_site_packages changes' do
      write_committed_state
      resource[:system_site_packages] = true
      expect(provider.requirements_in_sync?).to be false
    end

    it 'is false when the base python changes' do
      write_committed_state
      allow(provider).to receive(:resolved_base_python).and_return('/usr/bin/python3.12')
      expect(provider.requirements_in_sync?).to be false
      expect(provider.out_of_sync_reason).to match(%r{base python changed})
    end

    it 'is false when verification fails' do
      write_committed_state
      allow(provider).to receive(:run_verifier).and_return('ok' => false, 'errors' => ['/x/six.py: size 0, expected 34549'])
      expect(provider.requirements_in_sync?).to be false
      expect(provider.out_of_sync_reason).to match(%r{verification failed: /x/six.py: size 0})
    end

    it 'is false when installed distributions differ from the committed state' do
      write_committed_state
      allow(provider).to receive(:run_verifier).and_return(verifier_ok.merge('distributions' => ['flask==2.2.2']))
      expect(provider.requirements_in_sync?).to be false
    end

    context 'with an egg-info package' do
      let(:verifier_ok) { super().merge('legacy' => ['old==1.0'], 'unhashed' => { 'lib/old.py' => 10 }) }

      it 'is true when its files have the committed sizes' do
        write_committed_state('unhashed' => { 'lib/old.py' => 10 })
        allow(provider).to receive(:run_verifier).and_return(verifier_ok)
        expect(provider.requirements_in_sync?).to be true
      end

      it 'is false when a file has another size' do
        write_committed_state('unhashed' => { 'lib/old.py' => 11 })
        allow(provider).to receive(:run_verifier).and_return(verifier_ok)
        expect(provider.requirements_in_sync?).to be false
        expect(provider.out_of_sync_reason).to match(%r{egg-info})
      end
    end

    it 'is false when the venv interpreter differs from the committed one' do
      write_committed_state
      allow(provider).to receive(:run_verifier).and_return(verifier_ok.merge('python' => '3.12'))
      expect(provider.requirements_in_sync?).to be false
    end

    context 'with verify => hash' do
      let(:verify) { :hash }

      it 'runs the full hash check' do
        write_committed_state
        expect(provider).to receive(:run_verifier).with('hash').and_return(verifier_ok)
        expect(provider.requirements_in_sync?).to be true
      end
    end

    context 'with verify => none' do
      let(:verify) { :none }

      it 'does not run the verifier' do
        write_committed_state
        expect(provider).not_to receive(:run_verifier)
        expect(provider.requirements_in_sync?).to be true
      end
    end

    context 'with a state file from 0.1.0' do
      def write_legacy_state(inputs)
        File.write(state_file, JSON.generate(inputs.merge('pip_freeze_hash' => 'abc')))
      end

      it 'reports it for adoption when the requirements match' do
        write_legacy_state(provider.calculate_expected_state.reject { |k, _| k == 'system_site_packages' })
        expect(provider.requirements_in_sync?).to be false
        expect(provider.out_of_sync_reason).to eq(described_class::LEGACY_STATE)
      end

      it 'reports changed requirements when they differ' do
        write_legacy_state('individual_requirements' => 'x', 'individual_requirements_list' => ['other==1.0'])
        expect(provider.out_of_sync_reason).to eq(described_class::REQUIREMENTS_CHANGED)
      end

      it 'reports an unknown format for a marker that is not from 0.1.0' do
        [{ 'format' => 99 }, { 'format' => 99, 'file:/r.txt' => 'x' }, { 'other' => 1 }].each do |state|
          File.write(state_file, JSON.generate(state))
          expect(described_class.new(resource).tap { |p| allow(p).to receive(:resolved_base_python).and_return(base_python) }.out_of_sync_reason).to match(%r{unknown format})
        end
      end
    end

    it 'says what changed' do
      write_committed_state
      File.write(req_file, "six==1.17.0\n")
      allow(Puppet).to receive(:info)
      expect(Puppet).to receive(:info).with(%r{~ six==1\.16\.0 => six==1\.17\.0})
      expect(provider.requirements_in_sync?).to be false
    end

    it 'has a reason also when there is no venv' do
      FileUtils.rm_rf(venv)
      expect(provider.out_of_sync_reason).to match(%r{missing or incomplete})
    end

    it 'propagates a missing requirements file instead of reporting out of sync' do
      write_committed_state
      File.delete(req_file)
      expect { provider.requirements_in_sync? }.to raise_error(Puppet::Error, %r{does not exist})
    end
  end

  describe '#run_verifier' do
    before(:each) { make_venv(venv) }

    it 'runs the venv python in isolated mode with mode and venv path' do
      expect(provider).to receive(:execute).with(
        [File.join(venv, 'bin', 'python'), '-I', '-c', described_class::VERIFY_SCRIPT, 'hash', venv],
        failonfail: false, combine: false,
      ).and_return(process_output(JSON.generate(verifier_ok), 0))
      expect(provider.run_verifier('hash')['ok']).to be true
    end

    it 'fails on a non-zero exit status even if the output says ok' do
      allow(provider).to receive(:execute).and_return(process_output(JSON.generate(verifier_ok), 1))
      expect(provider.run_verifier('size')['ok']).to be false
    end

    it 'fails when the output is not JSON (e.g. the interpreter crashed)' do
      allow(provider).to receive(:execute).and_return(process_output('ImportError: bad magic number', 1))
      result = provider.run_verifier('size')
      expect(result['ok']).to be false
      expect(result['errors'].first).to match(%r{no result})
    end

    it 'fails when the interpreter cannot be executed' do
      allow(provider).to receive(:execute).and_raise(Errno::ENOEXEC)
      expect(provider.run_verifier('size')['ok']).to be false
    end
  end

  describe 'a venv path that is a mount point' do
    let(:commands) { [] }

    before(:each) do
      make_venv(venv)
      allow(provider).to receive(:mount_point?).with(venv).and_return(true)
      allow(provider).to receive(:execute) { |cmd, _| commands << cmd }
    end

    [true, false].each do |atomic|
      context "with atomic => #{atomic}" do
        let(:resource_params) { super().merge(atomic: atomic) }

        ['create', 'sync_requirements', 'destroy'].each do |action|
          it "fails before #{action} builds or deletes anything" do
            File.delete(File.join(venv, 'pyvenv.cfg')) if action == 'create'
            before = Dir.glob(File.join(tmpdir, '**', '*'), File::FNM_DOTMATCH).sort
            expect { provider.public_send(action) }.to raise_error(Puppet::Error, %r{#{venv} is a mount point.* one directory higher, at #{tmpdir}\z})
            expect(commands).to be_empty
            expect(Dir.glob(File.join(tmpdir, '**', '*'), File::FNM_DOTMATCH).sort).to eq(before)
          end
        end
      end
    end

    it 'does not matter for a symlink to a build' do
      FileUtils.mv(venv, "#{venv}.real")
      File.symlink("#{venv}.real", venv)
      expect { provider.destroy }.not_to raise_error
    end
  end

  describe '#free_space' do
    # A long device name, and spaces in the mount point
    [["Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/root 14384136 11244904 2386864 83% /\n", 2_386_864 * 1024],
     ["Filesystem 1024-blocks Used Available Capacity Mounted on\noverlay 10 10 0 100% /my 5% disk\n", 0],
     ["Filesystem 1024-blocks Used Available Capacity Mounted on\nnone - - - - /x\n", nil], ['', nil]].each do |text, bytes|
      it "is #{bytes.inspect} for #{text.lines.last.inspect}" do
        expect(provider).to receive(:execute).with(['df', '-Pk', tmpdir], failonfail: true, combine: false).and_return(process_output(text, 0))
        expect(provider.send(:free_space, tmpdir)).to eq(bytes)
      end
    end

    it 'is nil when df fails' do
      allow(provider).to receive(:execute).and_raise(Puppet::ExecutionFailure, 'df: not found')
      expect(provider.send(:free_space, tmpdir)).to be_nil
    end
  end

  describe '#create with atomic => true (build aside, then switch)' do
    let(:resource_params) { super().merge(atomic: true, incremental: false) }
    let(:commands) { [] }
    let(:verifier_results) { [verifier_ok] }
    let(:verifier_modes) { [] }
    let(:builds) { File.join(tmpdir, '.venv.builds') }

    # python -m venv <dir> creates the venv in the build directory passed to it
    def stub_execute(fail_on: nil, zero_sized: nil, error: nil)
      allow(provider).to receive(:free_space).and_return(nil)
      allow(provider).to receive(:execute) do |cmd, opts|
        commands << cmd
        if cmd[1..2] == ['-m', 'venv']
          make_venv(cmd.last)
          File.write(File.join(cmd.last, zero_sized), '') if zero_sized
        end
        failed = fail_on&.call(cmd)
        raise Puppet::ExecutionFailure, error || "#{cmd.join(' ')} failed" if failed && opts[:failonfail]
        process_output('', failed ? 1 : 0)
      end
    end

    def build_dirs
      Dir.exist?(builds) ? Dir.children(builds).sort : []
    end

    before(:each) do
      stub_execute
      allow(provider).to receive(:run_verifier) do |mode|
        verifier_modes << mode
        (verifier_results.length > 1) ? verifier_results.shift : verifier_results.first
      end
    end

    it 'builds in a new directory, installs once, flushes, verifies, commits and switches' do
      provider.create

      expect(File.symlink?(venv)).to be true
      expect(build_dirs.size).to eq(1)
      build = File.join(builds, build_dirs.first)
      expect(File.readlink(venv)).to eq(File.join('.venv.builds', build_dirs.first))

      venv_cmd = ['/usr/bin/python3', '-m', 'venv', build]
      install_cmd = [File.join(build, 'bin', 'pip'), 'install', '-r', req_file,
                     '-r', File.join(build, '.individual_requirements.txt'),
                     '--index-url', 'https://mirror.example/simple']
      sync_cmd = ['sync', '-f', build]
      expect(commands).to eq([venv_cmd, [File.join(build, 'bin', 'pip'), 'install', '--upgrade', 'pip'], install_cmd, sync_cmd])
      expect(verifier_modes).to eq(['hash'])

      expect(File.read(File.join(build, '.individual_requirements.txt'))).to eq("requests==2.28.1\nflask==2.2.2\n")
      state = JSON.parse(File.read(state_file))
      expect(state['format']).to eq(2)
      expect(state['inputs']).to eq(provider.calculate_expected_state)
      expect(state['interpreter']).to eq('python' => '3.11', 'executable' => base_python, 'base_executable' => base_python)
      expect(state['distributions']).to eq(verifier_ok['distributions'])
      expect(Dir.glob(File.join(build, '.requirements_state.tmp*'))).to be_empty
      expect(Dir.glob(File.join(tmpdir, '.venv.link*'))).to be_empty
    end

    context 'with combined => false' do
      let(:resource_params) { super().merge(combined: false) }

      it 'installs each requirements file with its own pip invocation, in order' do
        provider.create
        build = File.join(builds, build_dirs.first)
        pip = File.join(build, 'bin', 'pip')
        mirror = ['--index-url', 'https://mirror.example/simple']
        installs = commands.select { |c| c[1] == 'install' && c.include?('-r') }
        expect(installs).to eq([
                                 [pip, 'install', '-r', req_file, *mirror],
                                 [pip, 'install', '-r', File.join(build, '.individual_requirements.txt'), *mirror],
                               ])
      end

      it 'stops at the first failed install' do
        stub_execute(fail_on: ->(cmd) { cmd.include?(req_file) })
        expect { provider.create }.to raise_error(Puppet::Error, %r{Failed to install requirements})
        installs = commands.select { |c| c[1] == 'install' && c.include?('-r') }
        expect(installs.map { |c| c[3] }.uniq).to eq([req_file])
      end
    end

    it 'commits the build before switching to it' do
      marker_at_switch = nil
      allow(File).to receive(:rename).and_wrap_original do |m, from, to|
        marker_at_switch = File.exist?(File.join(from, '.requirements_state')) if to == venv
        m.call(from, to)
      end
      provider.create
      expect(marker_at_switch).to be true
    end

    it 'replaces the previous build and removes it after switching' do
      provider.create
      old = build_dirs.first
      File.write(req_file, "six==1.17.0\n")
      provider.create
      expect(build_dirs.size).to eq(1)
      expect(build_dirs.first).not_to eq(old)
      expect(File.readlink(venv)).to end_with(build_dirs.first)
    end

    # Version 0.1.3 leaves such a directory when it is stopped in an install. The application can
    # work with it, and without a network there is nothing that can replace it.
    { 'all files' => nil, 'no pip' => 'bin/pip', 'no pyvenv.cfg' => 'pyvenv.cfg' }.each do |name, missing|
      it "keeps a venv without a commit marker, with #{name}, until a new one is complete" do
        make_venv(venv)
        File.write(File.join(venv, 'package.py'), 'VERSION = 1')
        File.delete(File.join(venv, missing)) if missing
        files = -> { Dir.glob(File.join(venv, '**', '*'), File::FNM_DOTMATCH).sort.map { |f| [f, File.file?(f) && File.binread(f)] } }
        before = files.call
        run = -> { provider.exists? ? provider.sync_requirements : provider.create }

        stub_execute(fail_on: ->(cmd) { cmd.include?('-r') })
        2.times do
          expect { run.call }.to raise_error(Puppet::Error, %r{Failed to install requirements})
          expect(files.call).to eq(before)
          expect(build_dirs).to be_empty
        end

        stub_execute
        run.call
        expect(File.symlink?(venv)).to be true
        expect(File.exist?(File.join(venv, 'package.py'))).to be false
      end
    end

    it 'removes leftovers of interrupted builds' do
      FileUtils.mkdir_p(File.join(builds, 'interrupted'))
      provider.create
      expect(build_dirs).not_to include('interrupted')
    end

    context 'when an old build cannot be deleted' do
      # As with a mount point in it: it can get another name, but its files stay
      def undeletable(text)
        allow(FileUtils).to receive(:rm_r).and_wrap_original do |original, path, **options|
          raise Errno::EBUSY, path if path.is_a?(String) && File.exist?(File.join(path, text))
          original.call(path, **options)
        end
      end

      def next_run
        provider.remove_instance_variable(:@out_of_sync_reason) if provider.instance_variable_defined?(:@out_of_sync_reason)
        provider.requirements_in_sync?
      end

      before(:each) do
        provider.create
        undeletable('busy')
      end

      ['.venv.builds/interrupted', '.venv.link.123'].each do |name|
        it "warns once, and later runs change nothing (#{name})" do
          old = File.join(tmpdir, name)
          FileUtils.mkdir_p(File.join(old, 'busy'))
          expect(next_run).to be false
          expect(Puppet).to receive(:warning).with(%r{could not delete all files of an old build \(.*busy.*\)\. They are in #{builds}/undeletable-\h{8}; the next rebuild tries again}i).once
          provider.sync_requirements
          expect(next_run).to be true
          expect(File.exist?(old)).to be false
          expect(build_dirs.grep(%r{\Aundeletable-}).size).to eq(1)
          expect(File.exist?(File.join(venv, 'bin', 'python'))).to be true
        end
      end

      it 'deletes the other files' do
        ['a', 'b', 'c'].each { |f| FileUtils.mkdir_p(File.join(builds, f)) }
        FileUtils.mkdir_p(File.join(builds, 'b', 'busy'))
        allow(Puppet).to receive(:warning)
        next_run
        provider.sync_requirements
        expect(build_dirs.size).to eq(2)
      end

      it 'switches to a new build also when the old directory of a first switch cannot be deleted' do
        FileUtils.mkdir_p(File.join(tmpdir, '.venv.link.123', 'busy'))
        File.write(req_file, "six==1.17.0\n")
        expect(Puppet).to receive(:warning).with(%r{could not delete all files}).once
        provider.create
        expect(next_run).to be true
      end

      it 'tries again at the next rebuild' do
        aside = File.join(builds, 'undeletable-00000000')
        FileUtils.mkdir_p(File.join(aside, 'busy'))
        File.write(req_file, "six==1.17.0\n")
        expect(Puppet).to receive(:warning).with(%r{could not delete all files}).once
        provider.create
        expect(next_run).to be true

        Dir.glob(File.join(builds, 'undeletable-*', 'busy')).each { |dir| Dir.rmdir(dir) }
        File.write(req_file, "six==1.18.0\n")
        provider.create
        expect(build_dirs.size).to eq(1)
      end

      it 'fails when the files cannot get another name too' do
        FileUtils.mkdir_p(File.join(builds, 'interrupted', 'busy'))
        next_run
        allow(File).to receive(:rename).and_raise(Errno::EROFS)
        expect { provider.sync_requirements }.to raise_error(Errno::EROFS)
      end
    end

    context 'when a file that the module writes is empty on the disk' do
      # The first `count` writes of the file report success
      def empty_writes(name, count)
        left = count
        allow(File).to receive(:open).and_wrap_original do |original, path, *args, &block|
          result = original.call(path, *args, &block)
          if path.to_s.include?(name) && args.first.is_a?(Integer) && left.positive?
            left -= 1
            File.truncate(path, 0)
          end
          result
        end
        allow(File).to receive(:write).and_wrap_original do |original, path, text, *args|
          empty = path.to_s.include?(name) && left.positive?
          left -= 1 if empty
          original.call(path, empty ? '' : text, *args)
        end
      end

      let(:resource_params) { super().merge(requirements: ['idna==3.7']) }

      ['.individual_requirements.txt', '.requirements_state'].each do |name|
        it "keeps the old venv, and does not report success (#{name})" do
          provider.create
          active = File.readlink(venv)
          resource[:requirements] = ['idna==3.8']
          empty_writes(name, 99)
          expect { provider.create }.to raise_error(Puppet::Error, %r{#{Regexp.escape(name)}\S* does not have the text that was written to it})
          expect(File.readlink(venv)).to eq(active)
          expect(build_dirs.size).to eq(1)
        end

        it "builds again when it occurs once (#{name})" do
          allow(Puppet).to receive(:warning)
          empty_writes(name, 1)
          provider.create
          expect(File.read(File.join(venv, '.individual_requirements.txt'))).to eq("idna==3.7\n")
          expect(provider.load_requirements_state['inputs']).to include('individual_requirements_list' => ['idna==3.7'])
        end
      end
    end

    it 'does not touch the files of a venv with a name that starts with its link name' do
      other_builds = File.join(tmpdir, '.venv.link.blue.builds')
      FileUtils.mkdir_p(File.join(other_builds, 'active'))
      File.write(File.join(tmpdir, '.venv.link.notes'), 'x')
      File.symlink('.venv.builds/x', File.join(tmpdir, '.venv.link.123'))
      provider.create
      expect(provider.send(:leftovers)).to eq([])
      expect(File.directory?(File.join(other_builds, 'active'))).to be true
      expect(File.exist?(File.join(tmpdir, '.venv.link.notes'))).to be true
      expect(File.symlink?(File.join(tmpdir, '.venv.link.123'))).to be false
    end

    context 'with a path that is not in its shortest form' do
      # File.dirname removes a double slash only at the end, so it is in the middle here
      let(:resource_params) { super().merge(path: venv.sub('/python_venv_spec', '//python_venv_spec')) }

      it 'keeps the active build' do
        provider.create
        expect(provider.send(:active_build)).to eq(build_dirs.first)
        expect(build_dirs.size).to eq(1)
        expect(File.exist?(File.join(venv, 'bin', 'python'))).to be true
        expect(provider.send(:leftovers)).to eq([])
      end
    end

    it 'moves a venv directory created by 0.1.0 out of the way and deletes it' do
      make_venv(venv)
      File.write(File.join(venv, 'stale'), 'x')
      write_committed_state
      provider.create
      expect(File.symlink?(venv)).to be true
      expect(File.exist?(File.join(venv, 'stale'))).to be false
      expect(build_dirs.size).to eq(1)
    end

    it 'replaces a venv directory in one step, so the path always exists' do
      make_venv(venv)
      write_committed_state('inputs' => { 'old' => true })
      missing = []
      allow(File).to receive(:rename).and_wrap_original do |m, from, to|
        m.call(from, to)
        missing << [from, to] unless File.exist?(venv)
      end
      provider.create
      expect(missing).to be_empty
      expect(File.symlink?(venv)).to be true
      expect(build_dirs.size).to eq(1)
      expect(Dir.children(tmpdir).grep(%r{link})).to be_empty
    end

    # Killed between the switch and the end of the resource: the services were not notified
    it 'reports a change for the old venv that a stopped run left, and removes only that' do
      provider.create
      active = build_dirs.first
      make_venv(File.join(builds, 'old'))
      make_venv(File.join(tmpdir, '.venv.link.1'))
      commands.clear
      next_run = described_class.new(resource)
      allow(next_run).to receive(:resolved_base_python).and_return(base_python)
      allow(next_run).to receive(:run_verifier).and_return(verifier_ok)
      expect(next_run.requirements_in_sync?).to be false
      next_run.sync_requirements
      expect(next_run.requirements_in_sync?).to be true
      expect(build_dirs).to eq([active])
      expect(Dir.children(tmpdir).grep(%r{link})).to be_empty
      expect(commands).to be_empty
    end

    it 'removes the old venv directory that a run left after the exchange' do
      make_venv(File.join(tmpdir, '.venv.link.1'))
      provider.create
      expect(Dir.children(tmpdir).grep(%r{link})).to be_empty
    end

    # This system cannot exchange two names, and Puppet stopped (power loss, kill) between
    # the rename of the old venv directory and the rename of the new symlink: both venvs
    # are complete, but none is at the path
    context 'when a run stopped in the middle of the first switch' do
      let(:next_run) { described_class.new(resource) }

      before(:each) do
        allow(provider).to receive(:exchange).and_return(false)
        make_venv(venv)
        File.write(File.join(venv, 'old'), 'x')
        write_committed_state('inputs' => { 'old' => true })
        killed = false
        allow(File).to receive(:rename).and_wrap_original do |m, from, to|
          killed ||= to == venv
          raise Interrupt if killed # a killed process does not rename anything any more
          m.call(from, to)
        end
        expect { provider.create }.to raise_error(Interrupt)
        killed = nil
        allow(File).to receive(:rename).and_call_original
        File.symlink('.venv.builds/x', File.join(tmpdir, '.venv.link.1')) # a killed process leaves it
        expect(File.exist?(venv)).to be false
        commands.clear

        allow(next_run).to receive(:resolved_base_python).and_return(base_python)
        allow(next_run).to receive(:run_verifier) { verifier_ok }
        allow(next_run).to receive(:execute) do |cmd, _opts|
          commands << cmd
          raise Puppet::ExecutionFailure, 'no network'
        end
      end

      it 'finishes the switch at the next run without any command' do
        next_run.create
        expect(commands).to be_empty
        expect(File.symlink?(venv)).to be true
        expect(File.exist?(File.join(venv, 'old'))).to be false
        expect(build_dirs.size).to eq(1)
        expect(File.readlink(venv)).to end_with(build_dirs.first)
        expect(Dir.children(tmpdir).grep(%r{link})).to be_empty
      end

      it 'keeps a working venv when the requirements changed again and the new build fails' do
        File.write(req_file, "six==1.17.0\n")
        expect { next_run.create }.to raise_error(Puppet::Error)
        expect(File.exist?(File.join(venv, 'pyvenv.cfg'))).to be true
      end

      it 'moves the old venv back when the new one is not committed' do
        File.delete(File.join(builds, build_dirs.reject { |d| d.start_with?('retired-') }.first, '.requirements_state'))
        expect(next_run).to receive(:fsync_dir).with(tmpdir) { expect(File.exist?(File.join(venv, 'old'))).to be true }
        expect { next_run.create }.to raise_error(Puppet::Error) # it is out of sync, and the build fails
        expect(File.symlink?(venv)).to be false
        expect(File.exist?(File.join(venv, 'old'))).to be true
      end
    end

    describe 'the exchange of a directory and a symlink' do
      let(:link) { File.join(tmpdir, 'link') }

      before(:each) do
        make_venv(venv)
        File.symlink('new', link)
      end

      def run_scripts
        allow(provider).to receive(:python_cmd).and_return('python3')
        allow(provider).to receive(:execute) do |cmd, _opts|
          commands << cmd
          text, status = Open3.capture2e(*cmd)
          raise Puppet::ExecutionFailure, text unless status.success?
          process_output(text, 0)
        end
      end

      def exchanged?
        File.symlink?(venv) && File.readlink(venv) == 'new' && File.exist?(File.join(link, 'pyvenv.cfg'))
      end

      it 'uses the system call of ruby, and no python' do
        expect(provider.send(:exchange, link, venv)).to be true
        expect(exchanged?).to be true
        expect(commands).to be_empty
      end

      it 'uses python when the system call of ruby fails' do
        run_scripts
        allow(provider).to receive(:syscall).and_raise(Errno::ENOSYS)
        expect(provider.send(:exchange, link, venv)).to be true
        expect(exchanged?).to be true
        expect(commands.size).to eq(1)
      end

      it 'uses python when ruby has no system call for this processor or system' do
        run_scripts
        expect(provider).not_to receive(:syscall)
        stub_const('RbConfig::CONFIG', RbConfig::CONFIG.merge('host_cpu' => 'riscv64'))
        expect(provider.send(:exchange, link, venv)).to be true
        stub_const('RbConfig::CONFIG', RbConfig::CONFIG.merge('host_cpu' => 'x86_64'))
        stub_const('RUBY_PLATFORM', 'x86_64-freebsd')
        File.delete(venv)
        File.rename(link, venv)
        File.symlink('new', link)
        expect(provider.send(:exchange, link, venv)).to be true
        expect(exchanged?).to be true
      end

      it 'does not exchange again when the call reports an error after a success' do
        run_scripts
        allow(provider).to receive(:syscall).and_wrap_original do |m, *args|
          m.call(*args)
          raise Errno::EINTR
        end
        expect(provider.send(:exchange, link, venv)).to be true
        expect(exchanged?).to be true
        expect(commands).to be_empty
      end

      it 'does not trust a call that reports a success and changes nothing' do
        allow(provider).to receive(:syscall).and_return(0)
        expect(provider.send(:exchange, link, venv)).to be false # the fake python does nothing too
        expect(commands.size).to eq(1)
      end

      it 'reports a failure of both, and changes nothing' do
        run_scripts
        allow(provider).to receive(:syscall).and_raise(NotImplementedError)
        expect(provider.send(:exchange, link, File.join(tmpdir, 'missing'))).to be false
        expect(File.readlink(link)).to eq('new')
        allow(provider).to receive(:python_cmd).and_return('/no/python')
        expect(provider.send(:exchange, link, venv)).to be false
        expect(File.readlink(link)).to eq('new')
        expect(File.symlink?(venv)).to be false
      end
    end

    context 'when this system cannot exchange two names' do
      before(:each) do
        allow(provider).to receive(:exchange).and_return(false)
        make_venv(venv)
        File.write(File.join(venv, 'old'), 'x')
      end

      it 'uses two renames, with a warning' do
        expect(Puppet).to receive(:warning).with(%r{#{venv}: this system cannot replace a directory}).once
        provider.create
        expect(File.symlink?(venv)).to be true
        expect(build_dirs.size).to eq(1)
      end

      it 'gives no warning for a venv that is a symlink already' do
        provider.create
        expect(Puppet).not_to receive(:warning)
        described_class.new(resource).tap { |p|
          allow(p).to receive(:execute) do |cmd, _opts|
            make_venv(cmd.last) if cmd[1..2] == ['-m', 'venv']
            process_output('', 0)
          end
          allow(p).to receive_messages(resolved_base_python: base_python, run_verifier: verifier_ok)
        }.create
      end

      # Interrupt: a signal between the two renames
      [Errno::EIO, Interrupt].each do |error|
        it "moves the old venv back when the second rename ends with #{error}" do
          allow(File).to receive(:rename).and_wrap_original do |m, from, to|
            raise error if to == venv && File.symlink?(from)
            m.call(from, to)
          end
          expect { provider.create }.to raise_error(error)
          expect(File.symlink?(venv)).to be false
          expect(File.exist?(File.join(venv, 'old'))).to be true
          expect(build_dirs.grep(%r{retired})).to be_empty
          expect(Dir.children(tmpdir).grep(%r{link})).to be_empty
        end
      end

      it 'leaves the old venv when the first rename fails' do
        allow(File).to receive(:rename).and_wrap_original do |m, from, to|
          raise Errno::EACCES if from == venv
          m.call(from, to)
        end
        expect { provider.create }.to raise_error(Errno::EACCES)
        expect(File.exist?(File.join(venv, 'old'))).to be true
      end
    end

    it 'leaves no symlink when it cannot replace the old one' do
      allow(File).to receive(:rename).and_call_original
      allow(File).to receive(:rename).with(anything, venv).and_raise(Errno::EACCES)
      expect { provider.create }.to raise_error(Errno::EACCES)
      expect(Dir.children(tmpdir).grep(%r{link})).to be_empty
    end

    it 'writes the commit marker and then the switch to the disk' do
      synced = []
      allow(provider).to receive(:fsync_dir) { |dir| synced << [dir, File.exist?(File.join(dir, '.requirements_state')), File.symlink?(venv)] }
      provider.create
      expect(synced.last(2)).to eq([[File.join(builds, build_dirs.first), true, false], [tmpdir, false, true]])
    end

    # The arguments of the block: the new file, and the path that it gets
    def when_marker_is_written
      allow(File).to receive(:open).and_wrap_original do |original, path, *args, &block|
        next original.call(path, *args, &block) unless path.to_s.include?('.requirements_state.tmp')
        original.call(path, *args) do |file|
          yield file, path.sub(%r{\.tmp.*}, '')
          block.call(file)
        end
      end
    end

    it 'writes the content of the commit marker to the disk before the marker gets its name' do
      synced = []
      when_marker_is_written do |file, path|
        allow(file).to receive(:fsync) { synced << [File.size(file.path), File.exist?(path)] }
      end
      provider.create
      expect(synced).to eq([[File.size(state_file), false]])
      expect(File.stat(state_file).mode & 0o777).to eq(0o644)
    end

    it 'flushes a directory with fsync' do
      synced = false
      allow(File).to receive(:open).with(tmpdir, File::RDONLY).and_wrap_original do |original, *args, &block|
        original.call(*args) do |dir|
          allow(dir).to receive(:fsync) { synced = true }
          block.call(dir)
        end
      end
      provider.send(:fsync_dir, tmpdir)
      expect(synced).to be true
    end

    it 'leaves no part of a commit marker when it cannot be written' do
      active = File.join(tmpdir, 'left')
      when_marker_is_written do |file, _path|
        allow(file).to receive(:fsync).and_raise(Errno::ENOSPC)
      end
      FileUtils.mkdir_p(active)
      expect { provider.send(:write_file_durably, File.join(active, '.requirements_state'), 'x') }.to raise_error(Errno::ENOSPC)
      expect(Dir.children(active)).to be_empty
    end

    it 'replaces a dangling symlink' do
      FileUtils.mkdir_p(tmpdir)
      File.symlink('.venv.builds/gone', venv)
      provider.create
      expect(File.exist?(File.join(venv, 'pyvenv.cfg'))).to be true
    end

    it 'falls back to plain sync when sync -f is not supported' do
      stub_execute(fail_on: ->(cmd) { cmd[0..1] == ['sync', '-f'] })
      provider.create
      expect(commands).to include(['sync'])
      expect(File.symlink?(venv)).to be true
    end

    it 'continues when the pip upgrade fails (verification still guards the result)' do
      stub_execute(fail_on: ->(cmd) { cmd.include?('--upgrade') })
      expect(Puppet).to receive(:warning).with(%r{Failed to upgrade pip})
      provider.create
      expect(File.symlink?(venv)).to be true
    end

    # python, pip and cp write the text of the C library
    { 'python -m venv' => ->(cmd) { cmd[1..2] == ['-m', 'venv'] }, 'pip' => ->(cmd) { cmd.include?('-r') }, 'sync' => ->(cmd) { cmd.first == 'sync' } }.each do |name, matches|
      it "does not build a second time when the disk is full in #{name}" do
        stub_execute(fail_on: matches, error: 'OSError: [Errno 28] No space left on device')
        expect { provider.create }.to raise_error(Puppet::Error, %r{No space left on device})
        expect(commands.count { |c| c[1..2] == ['-m', 'venv'] }).to eq(1)
        expect(build_dirs).to be_empty
      end
    end

    # python does not show the output of ensurepip
    it 'finds a full disk also when python does not show it, and does not build a second time' do
      stub_execute(fail_on: ->(cmd) { cmd[1..2] == ['-m', 'venv'] }, error: "Error: Command '['python3', '-m', 'ensurepip']' returned non-zero exit status 1.")
      allow(File).to receive(:binwrite).with(%r{\A#{builds}/.*/\.space\z}, anything).and_raise(Errno::ENOSPC)
      expect { provider.create }.to raise_error(Puppet::Error, %r{returned non-zero exit status 1\.; No space left on device})
      expect(commands.size).to eq(1)
      expect(build_dirs).to be_empty
    end

    it 'deletes the finished build when the disk is too full for the switch' do
      allow(File).to receive(:symlink).and_raise(Errno::ENOSPC)
      expect { provider.create }.to raise_error(Errno::ENOSPC)
      expect(build_dirs).to be_empty
    end

    it 'keeps the active build when the disk is full after the switch' do
      allow(provider).to receive(:fsync_dir).and_call_original
      allow(provider).to receive(:fsync_dir).with(tmpdir).and_raise(Errno::ENOSPC)
      expect { provider.create }.to raise_error(Errno::ENOSPC)
      expect(File.exist?(File.join(venv, 'bin', 'python'))).to be true
    end

    it 'keeps the finished build when the switch fails for another reason' do
      allow(File).to receive(:symlink).and_raise(Errno::EIO)
      expect { provider.create }.to raise_error(Errno::EIO)
      expect(build_dirs.size).to eq(1)
    end

    context 'when the first attempt fails verification' do
      let(:verifier_results) { [{ 'ok' => false, 'errors' => ['six.py: sha256 mismatch'] }, verifier_ok] }

      it 'builds again without the pip cache, switches, and removes the failed build' do
        provider.create
        installs = commands.select { |c| c[1] == 'install' && c.include?('-r') }
        expect(installs.size).to eq(2)
        expect(installs.first).not_to include('--no-cache-dir')
        expect(installs.last.last).to eq('--no-cache-dir')
        expect(build_dirs.size).to eq(1)
        expect(File.exist?(state_file)).to be true
      end
    end

    # `break_build` makes every following build fail with `message`
    shared_examples 'a failed build' do |message|
      it 'fails, keeps the active venv and removes the failed build' do
        provider.create
        active = File.readlink(venv)
        File.write(req_file, "six==1.17.0\n")
        break_build
        expect { provider.create }.to raise_error(Puppet::Error, message)
        expect(File.readlink(venv)).to eq(active)
        expect(File.exist?(state_file)).to be true
        expect(build_dirs).to eq([File.basename(active)])
      end

      it 'fails without creating the venv when there is none yet' do
        break_build
        expect { provider.create }.to raise_error(Puppet::Error, message)
        expect(File.exist?(venv) || File.symlink?(venv)).to be false
        expect(build_dirs).to be_empty
      end
    end

    context 'when verification keeps failing' do
      def break_build
        allow(provider).to receive(:run_verifier).and_return('ok' => false, 'errors' => ['six.py: sha256 mismatch'])
      end

      it_behaves_like 'a failed build', %r{sha256 mismatch}
    end

    context 'when pip install fails' do
      def break_build
        stub_execute(fail_on: ->(cmd) { cmd.include?('-r') })
      end

      it_behaves_like 'a failed build', %r{Failed to install requirements}
    end

    context 'when the disk cannot be flushed' do
      def break_build
        stub_execute(fail_on: ->(cmd) { cmd.first == 'sync' })
      end

      it_behaves_like 'a failed build', %r{flush}
    end

    it 'gives --system-site-packages to python -m venv' do
      resource[:system_site_packages] = true
      provider.create
      expect(commands.first).to eq(['/usr/bin/python3', '-m', 'venv', '--system-site-packages', File.join(builds, build_dirs.first)])
    end

    it 'fails when python -m venv fails, also when it made all files' do
      stub_execute(fail_on: ->(cmd) { cmd[1..2] == ['-m', 'venv'] })
      expect { provider.create }.to raise_error(Puppet::Error, %r{Failed to create virtual environment})
      expect(build_dirs).to be_empty
    end

    ['python', 'pip'].each do |file|
      it "fails when bin/#{file} is not executable" do
        allow(File).to(receive(:executable?).and_wrap_original { |m, path| File.basename(path) != file && m.call(path) })
        expect { provider.create }.to raise_error(Puppet::Error, %r{not functional})
        expect(build_dirs).to be_empty
      end
    end

    it 'does not put an old venv in the place of a damaged one' do
      make_venv(venv)
      File.write(File.join(venv, 'bin', 'pip'), '')
      make_venv(File.join(builds, 'retired-x'))
      provider.create
      expect(commands.first[1..2]).to eq(['-m', 'venv'])
      expect(build_dirs.size).to eq(1)
    end

    it 'uses two renames when each system call fails' do
      make_venv(venv)
      stub_execute(fail_on: ->(cmd) { cmd.include?(described_class::EXCHANGE_SCRIPT) })
      expect(provider).to receive(:syscall).and_raise(Errno::EINVAL)
      provider.create
      expect(File.symlink?(venv)).to be true
      expect(build_dirs.size).to eq(1)
    end

    it 'fails when python -m venv produces zero-sized files' do
      stub_execute(zero_sized: 'bin/activate')
      expect { provider.create }.to raise_error(Puppet::Error, %r{zero-sized})
      expect(build_dirs).to be_empty
    end

    it 'does not touch anything when a requirements file is missing' do
      make_venv(venv)
      File.delete(req_file)
      expect { provider.create }.to raise_error(Puppet::Error, %r{does not exist})
      expect(File.exist?(File.join(venv, 'pyvenv.cfg'))).to be true
      expect(commands).to be_empty
      expect(Dir.exist?(builds)).to be false
    end

    context 'without requirements' do
      let(:resource_params) { { path: venv, python_executable: '/usr/bin/python3' } }

      it 'still verifies and commits the venv' do
        provider.create
        expect(commands.select { |c| c.include?('install') }.map(&:last)).to eq(['pip']) # the upgrade of pip
        expect(verifier_modes).to eq(['hash'])
        expect(File.exist?(state_file)).to be true
      end
    end
  end

  describe '#create with atomic => false (rebuild in place)' do
    let(:commands) { [] }
    let(:verifier_results) { [verifier_ok] }
    let(:builds) { File.join(tmpdir, '.venv.builds') }

    def stub_execute(fail_on: nil)
      allow(provider).to receive(:execute) do |cmd, _opts|
        commands << cmd
        make_venv(cmd.last) if cmd[1..2] == ['-m', 'venv']
        raise Puppet::ExecutionFailure, "#{cmd.join(' ')} failed" if fail_on&.call(cmd)
        process_output('', 0)
      end
    end

    before(:each) do
      stub_execute
      allow(provider).to receive(:run_verifier) { (verifier_results.length > 1) ? verifier_results.shift : verifier_results.first }
    end

    it 'builds at the venv path itself, without a builds directory' do
      provider.create
      expect(File.directory?(venv) && !File.symlink?(venv)).to be true
      expect(commands.first).to eq(['/usr/bin/python3', '-m', 'venv', venv])
      expect(commands).to include(['sync', '-f', venv])
      expect(JSON.parse(File.read(state_file))['format']).to eq(2)
      expect(Dir.exist?(builds)).to be false
    end

    it 'deletes the existing venv, including stale packages, before building' do
      make_venv(venv)
      File.write(File.join(venv, 'stale'), 'x')
      write_committed_state
      provider.create
      expect(File.exist?(File.join(venv, 'stale'))).to be false
      expect(File.exist?(state_file)).to be true
    end

    it 'removes the commit marker before deleting the venv' do
      make_venv(venv)
      write_committed_state
      steps = []
      allow(provider).to receive(:fsync_dir).and_wrap_original do |m, dir|
        steps << [:fsync, File.exist?(state_file)] if dir == venv
        m.call(dir)
      end
      allow(FileUtils).to receive(:rm_r).and_wrap_original do |m, path, **opts|
        steps << [:rm, File.exist?(state_file)] if path == venv
        m.call(path, **opts)
      end
      provider.create
      expect(steps.take(2)).to eq([[:fsync, false], [:rm, false]])
    end

    it 'replaces a venv built with atomic => true and removes its builds' do
      make_venv(File.join(builds, 'b1'))
      File.symlink('.venv.builds/b1', venv)
      provider.create
      expect(File.directory?(venv) && !File.symlink?(venv)).to be true
      expect(Dir.exist?(builds)).to be false
    end

    context 'when the first attempt fails verification' do
      let(:verifier_results) { [{ 'ok' => false, 'errors' => ['six.py: sha256 mismatch'] }, verifier_ok] }

      it 'rebuilds again without the pip cache and commits' do
        provider.create
        installs = commands.select { |c| c[1] == 'install' && c.include?('-r') }
        expect(installs.map(&:last)).to eq(['https://mirror.example/simple', '--no-cache-dir'])
        expect(File.exist?(state_file)).to be true
      end
    end

    it 'fails and leaves no venv when the build keeps failing' do
      make_venv(venv)
      write_committed_state
      File.write(req_file, "six==1.17.0\n")
      stub_execute(fail_on: ->(cmd) { cmd.include?('-r') })
      expect { provider.create }.to raise_error(Puppet::Error, %r{Failed to install requirements})
      expect(File.exist?(venv)).to be false
    end

    it 'does not touch the venv when a requirements file is missing' do
      make_venv(venv)
      File.delete(req_file)
      expect { provider.create }.to raise_error(Puppet::Error, %r{does not exist})
      expect(File.exist?(File.join(venv, 'pyvenv.cfg'))).to be true
      expect(commands).to be_empty
    end
  end

  describe 'messages' do
    it 'have at most 5 errors, and the number of all errors' do
      { nil => 'unknown error', 5 => 'e1; e2; e3; e4; e5', 6 => 'e1; e2; e3; e4; e5; ... (6 errors total)' }.each do |count, text|
        expect(provider.send(:format_errors, 'errors' => count && Array.new(count) { |i| "e#{i + 1}" })).to eq(text)
      end
      expect(provider.send(:format_errors, 'errors' => ['a'], 'error_count' => 60)).to eq('a; ... (60 errors total)')
    end

    it 'say what changed in the requirements' do
      messages = []
      allow(Puppet).to receive(:info) { |text| messages << text.strip }
      old = { 'file:/a' => 1, 'file_list:/a' => ['w==1', 'x==1', 'Y>=1'], 'file:/gone' => 1, 'individual_requirements' => 1,
              'individual_requirements_list' => ['i==1'], 'system_site_packages' => false, 'file:/same' => 1 }
      new = { 'file:/a' => 2, 'file_list:/a' => ['w==1', 'x==2', 'y==2', 'z==1'], 'file:/new' => 1, 'individual_requirements' => 2,
              'individual_requirements_list' => ['j==1'], 'system_site_packages' => true, 'file:/same' => 1 }
      provider.send(:log_input_changes, new, old)
      expect(messages.drop(1)).to eq(['- Requirements file: /a changed:', '+ z==1', '~ x==1 => x==2', '~ Y>=1 => y==2',
                                      '- Requirements file changed: /new',
                                      '- Individual requirements changed:', '+ j==1', '- i==1',
                                      '- system_site_packages changed: false => true',
                                      '- Requirements file removed: /gone'])
    end

    it 'do not have the login of a URL' do
      messages = []
      allow(Puppet).to receive(:info) { |text| messages << text.strip }
      old = ['a==1 @ https://u:p%40ss@x.example/a.whl', '--index-url https://u:p@ss@x.example/simple']
      new = ['a==2 @ https://token@x.example/a.whl', 'b @ https://u:p@x.example/b@1.whl', 'c @ https://x.example/c@1.whl']
      provider.send(:log_requirement_list_changes, 'File', new, old)
      expect(messages.drop(1)).to eq(['+ b @ https://****@x.example/b@1.whl', '+ c @ https://x.example/c@1.whl',
                                      '- --index-url https://****@x.example/simple',
                                      '~ a==1 @ https://****@x.example/a.whl => a==2 @ https://****@x.example/a.whl'])
    end
  end

  describe '#sync_requirements' do
    before(:each) do
      make_venv(venv)
      allow(provider).to receive(:run_verifier).and_return(verifier_ok)
    end

    it 'does nothing when in sync' do
      write_committed_state
      expect(provider).not_to receive(:rebuild)
      provider.sync_requirements
    end

    it 'rebuilds when out of sync' do
      expect(provider).to receive(:rebuild).with(%r{marker is missing})
      provider.sync_requirements
    end

    it 'does not check again after a rebuild in the same run' do
      allow(provider).to receive(:execute) do |cmd, _opts|
        make_venv(cmd.last) if cmd[1..2] == ['-m', 'venv']
        process_output('', 0)
      end
      FileUtils.rm_rf(venv)
      expect(provider).to receive(:run_verifier).once.and_return(verifier_ok)
      provider.create
      provider.sync_requirements
    end

    context 'with a matching 0.1.0 state file' do
      before(:each) do
        legacy = provider.calculate_expected_state.reject { |k, _| k == 'system_site_packages' }
        File.write(state_file, JSON.generate(legacy.merge('pip_freeze_hash' => 'abc')))
      end

      it 'adopts the venv when it passes full verification' do
        expect(provider).not_to receive(:rebuild)
        expect(Puppet).not_to receive(:notice)
        expect(provider).to receive(:run_verifier).with('hash').and_return(verifier_ok)
        provider.sync_requirements
        expect(JSON.parse(File.read(state_file))['format']).to eq(2)
      end

      it 'adopts a venv with an egg-info package, commits the file sizes and warns' do
        expect(provider).not_to receive(:rebuild)
        allow(provider).to receive(:run_verifier).and_return(verifier_ok.merge('legacy' => ['old==1.0'], 'unhashed' => { 'lib/old.py' => 10 }))
        expect(Puppet).to receive(:warning).with(%r{no hashes for old==1\.0})
        provider.sync_requirements
        expect(JSON.parse(File.read(state_file))['unhashed']).to eq('lib/old.py' => 10)
      end

      it 'rebuilds the venv when it fails verification' do
        allow(provider).to receive(:run_verifier).and_return('ok' => false, 'errors' => ['broken'])
        expect(provider).to receive(:rebuild).with(%r{0\.1\.0 failed verification})
        provider.sync_requirements
      end
    end
  end

  describe '#destroy' do
    it 'writes the removal of the venv to the disk before it removes the builds' do
      builds = File.join(tmpdir, '.venv.builds')
      make_venv(File.join(builds, 'b1'))
      File.symlink('.venv.builds/b1', venv)
      expect(provider).to receive(:fsync_dir).with(tmpdir) { expect([File.symlink?(venv), Dir.exist?(builds)]).to eq([false, true]) }
      provider.destroy
    end

    it 'accepts a parent directory that does not exist' do
      resource[:path] = File.join(tmpdir, 'none', 'venv')
      expect { provider.destroy }.not_to raise_error
    end

    it 'removes a venv created by 0.1.0' do
      make_venv(venv)
      provider.destroy
      expect(File.exist?(venv)).to be false
    end

    it 'removes the symlink and all builds' do
      builds = File.join(tmpdir, '.venv.builds')
      make_venv(File.join(builds, 'b1'))
      File.symlink('.venv.builds/b1', venv)
      provider.destroy
      expect(File.symlink?(venv)).to be false
      expect(Dir.exist?(builds)).to be false
    end
  end
end
