# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'

# incremental => true (the default): upgrade a copy of the active venv, then switch to it
describe Puppet::Type.type(:python_venv).provider(:pip) do
  let(:tmpdir) { Dir.mktmpdir('python_venv_incremental_spec') }
  let(:venv) { File.join(tmpdir, 'venv') }
  let(:builds) { File.join(tmpdir, '.venv.builds') }
  let(:req_file) { File.join(tmpdir, 'requirements.txt') }
  let(:base_python) { '/usr/bin/python3.11' }
  let(:resource_params) do
    {
      path: venv,
      python_executable: '/usr/bin/python3',
      requirements: ['requests==2.28.1'],
      requirements_files: [req_file],
    }
  end
  let(:resource) { Puppet::Type.type(:python_venv).new(resource_params) }
  let(:provider) { described_class.new(resource) }
  let(:commands) { [] }
  let(:verifier_ok) do
    { 'ok' => true, 'python' => '3.11', 'executable' => base_python, 'distributions' => ['six==1.16.0'], 'files' => 10 }
  end
  let(:verifier_failed) { { 'ok' => false, 'errors' => ['six.py: sha256 mismatch'] } }
  # One result for each verifier call; the last one repeats
  let(:verifier_results) { [verifier_ok] }
  let(:verified_dirs) { [] }
  let(:free_kb) { [1_000_000] }
  let(:pip_version) { 'pip 26.3 from /somewhere (python 3.11)' }

  def make_venv(dir)
    FileUtils.mkdir_p(File.join(dir, 'bin'))
    ['bin/python', 'bin/pip', 'bin/activate', 'pyvenv.cfg'].each do |f|
      path = File.join(dir, f)
      File.write(path, "content\n")
      File.chmod(0o755, path)
    end
  end

  # `python -m venv <dir>` and `cp -a <from> <to>` act on the disk; all other commands
  # are only recorded, but not `df`. `fail_on` makes the matching commands fail.
  def stub_execute(fail_on: nil, error: nil)
    allow(provider).to receive(:execute) do |cmd, opts|
      if cmd.first == 'df'
        text = "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/root 9999999 1 #{free_kb.first} 1% /\n"
        next Puppet::Util::Execution::ProcessOutput.new(text, 0)
      end
      commands << cmd
      failed = fail_on&.call(cmd)
      raise Puppet::ExecutionFailure, error || "#{cmd.first(4).join(' ')} failed" if failed && opts[:failonfail]
      next Puppet::Util::Execution::ProcessOutput.new('failed', 1) if failed
      make_venv(cmd.last) if cmd[1..2] == ['-m', 'venv']
      FileUtils.cp_r(cmd[2], cmd[3]) if cmd[0..1] == ['cp', '-a']
      Puppet::Util::Execution::ProcessOutput.new((cmd.last == '--version') ? pip_version : '', 0)
    end
  end

  def build_dirs
    Dir.exist?(builds) ? Dir.children(builds).sort : []
  end

  def active
    File.basename(File.readlink(venv))
  end

  def staging_name
    (build_dirs - [active]).first
  end

  def pip_install?(cmd)
    cmd.include?('install') && cmd.include?('-r')
  end

  def from_scratch?
    commands.any? { |c| c[1..2] == ['-m', 'venv'] }
  end

  # A new Puppet run: the provider forgets what it computed, the command log is cleared
  def next_run
    provider.remove_instance_variable(:@out_of_sync_reason) if provider.instance_variable_defined?(:@out_of_sync_reason)
    commands.clear
    verified_dirs.clear
    provider.sync_requirements
  end

  before(:each) do
    File.write(req_file, "six==1.16.0\n")
    allow(provider).to receive(:resolved_base_python).and_return(base_python)
    stub_execute
    allow(provider).to receive(:run_verifier) do |_mode|
      verified_dirs << provider.venv_dir
      (verifier_results.length > 1) ? verifier_results.shift : verifier_results.first
    end
    provider.create
    provider.remove_instance_variable(:@out_of_sync_reason)
    File.write(File.join(venv, 'from_old_venv'), 'x')
    commands.clear
    verified_dirs.clear
  end

  after(:each) { FileUtils.rm_rf(tmpdir) }

  context 'when a requirement changes' do
    before(:each) { File.write(req_file, "six==1.17.0\n") }

    it 'copies the active venv, relocates the copy, installs in it, verifies, commits and switches' do
      old = File.join(builds, active)
      provider.sync_requirements

      new = File.join(builds, active)
      expect(new).not_to eq(old)
      expect(File.basename(new)).to match(%r{\Aincremental-\h{12}\z})
      expect(commands).to eq([
                               ['cp', '-a', old, "#{new}.copying"],
                               [File.join("#{new}.copying", 'bin', 'python'), '-I', '-c', described_class::RELOCATE_SCRIPT,
                                "#{new}.copying", old, new],
                               [File.join(new, 'bin', 'python'), '-I', '-m', 'pip', 'install', '-r', req_file,
                                '-r', File.join(new, '.individual_requirements.txt')],
                               ['sync', '-f', new],
                             ])
      # The active venv before the copy, then the copy before the commit
      expect(verified_dirs).to eq([venv, new])
      expect(File.exist?(File.join(new, 'from_old_venv'))).to be true
      expect(JSON.parse(File.read(File.join(new, '.requirements_state')))['inputs']).to eq(provider.calculate_expected_state)
      expect(File.exist?(File.join(new, '.incremental_attempts'))).to be false
      expect(build_dirs).to eq([File.basename(new)])
    end

    it 'never installs through a script in bin/ (its shebang can point at the active venv)' do
      provider.sync_requirements
      installs = commands.select { |c| pip_install?(c) }
      # -I: without it, `-m pip` takes a pip.py from the current directory
      expect(installs.map { |c| c[0..3] }).to eq([[File.join(builds, active, 'bin', 'python'), '-I', '-m', 'pip']])
    end

    it 'builds from scratch when the active venv has a package that the marker does not have' do
      verifier_results.replace([verifier_ok.merge('distributions' => ['debugpy==1.8.0', 'six==1.16.0']), verifier_ok])
      expect(Puppet).to receive(:notice).with(%r{no incremental upgrade \(installed distributions of the active venv differ})
      allow(Puppet).to receive(:notice)
      provider.sync_requirements
      expect(from_scratch?).to be true
      expect(commands.none? { |c| c.first == 'cp' }).to be true
    end

    it 'builds from scratch when the interpreter of the active venv is not the committed one' do
      verifier_results.replace([verifier_ok.merge('python' => '3.12'), verifier_ok])
      provider.sync_requirements
      expect(from_scratch?).to be true
    end

    it 'builds from scratch when a file of an egg-info package has another size' do
      verifier_results.replace([verifier_ok.merge('unhashed' => { 'lib/old.py' => 3 }), verifier_ok])
      provider.sync_requirements
      expect(from_scratch?).to be true
    end

    it 'fails before the build when the venv directory is a mount point' do
      File.delete(venv)
      FileUtils.mv(File.join(builds, build_dirs.first), venv)
      # A bind mount in the same file system: the device number is that of the parent
      allow(File).to receive(:binread).and_call_original
      allow(File).to receive(:binread).with('/proc/self/mountinfo').and_return("36 1 8:1 / / rw - ext4 /dev/sda1 rw\n40 36 8:1 /data #{venv} rw - ext4 /dev/sda1 rw\n")
      expect { provider.sync_requirements }.to raise_error(Puppet::Error, %r{is a mount point.*one directory higher})
      expect(commands).to be_empty
    end

    describe '#mount_point?' do
      def mounts(path)
        allow(File).to receive(:binread).with('/proc/self/mountinfo').and_return("36 1 8:1 / / rw shared:1 - ext4 /dev/sda1 rw\n40 36 8:1 /x #{path} rw - ext4 /dev/sda1 rw\n".b)
      end

      it 'reads the table of the kernel, also for a name with a space or with a letter that is not ASCII' do
        dir = File.join(tmpdir, "my v\u00E9nv")
        FileUtils.mkdir_p(dir)
        mounts(dir.gsub(' ', '\\\\040'))
        expect(provider.send(:mount_point?, dir)).to be true
      end

      it 'is false for the parent of a mount point, for a directory in it, and for a similar name' do
        mounts("#{tmpdir}/app/venv")
        FileUtils.mkdir_p(File.join(tmpdir, 'app', 'venv', 'bin'))
        FileUtils.mkdir_p(File.join(tmpdir, 'app', 'venv2'))
        expect(['app', 'app/venv/bin', 'app/venv2', 'app/venv'].map { |d| provider.send(:mount_point?, File.join(tmpdir, d)) }).to eq([false, false, false, true])
      end

      it 'compares the device with that of the parent when there is no /proc' do
        allow(File).to receive(:binread).with('/proc/self/mountinfo').and_raise(Errno::ENOENT)
        allow(File).to receive(:stat).and_call_original
        expect(provider.send(:mount_point?, tmpdir)).to be false
        allow(File).to receive(:stat).with(tmpdir).and_return(instance_double(File::Stat, dev: -1))
        expect(provider.send(:mount_point?, tmpdir)).to be true
      end
    end

    # The file resource makes a directory in place of the symlink at each run
    it 'fails before the build when a file resource makes a directory at the path' do
      file = Puppet::Type.type(:file).new(path: venv, ensure: :directory)
      Puppet::Resource::Catalog.new.add_resource(file, resource)
      before = active
      expect { provider.sync_requirements }.to raise_error(Puppet::Error, %r{File\[#{venv}\] makes a directory at #{venv}.*links => follow.*atomic => false})
      expect(commands).to be_empty
      expect(build_dirs).to eq([before])
    end

    it 'removes the commit marker from the copy before it installs' do
      marker_at_install = nil
      check = ->(cmd) { pip_install?(cmd) && (marker_at_install = File.exist?(File.join(builds, staging_name, '.requirements_state'))) }
      stub_execute(fail_on: check)
      provider.sync_requirements
      expect(marker_at_install).to be false
    end

    it 'does not modify the active venv' do
      old = File.join(builds, active)
      before = Dir.glob(File.join(old, '**', '*'), File::FNM_DOTMATCH).sort.map { |f| [f, File.file?(f) ? File.read(f) : nil] }
      stub_execute(fail_on: ->(cmd) { pip_install?(cmd) })
      expect { provider.sync_requirements }.to raise_error(Puppet::Error)
      after = Dir.glob(File.join(old, '**', '*'), File::FNM_DOTMATCH).sort.map { |f| [f, File.file?(f) ? File.read(f) : nil] }
      expect(after).to eq(before)
    end

    context 'when pip fails' do
      before(:each) { stub_execute(fail_on: ->(cmd) { pip_install?(cmd) }) }

      it 'fails, keeps the active venv, and keeps the copy for the next run' do
        old = active
        expect { provider.sync_requirements }.to raise_error(Puppet::Error, %r{Failed to install requirements.*continues at the next run})
        expect(active).to eq(old)
        expect(File.exist?(File.join(venv, '.requirements_state'))).to be true
        expect(build_dirs.size).to eq(2)
        expect(staging_name).to match(%r{\Aincremental-\h{12}\z})
        expect(File.exist?(File.join(builds, staging_name, '.requirements_state'))).to be false
      end

      # Such a pip starts, but fails before an install. Only an install counts as an attempt.
      it 'makes a new copy when a file of pip in the kept copy is damaged' do
        expect { provider.sync_requirements }.to raise_error(Puppet::Error)
        allow(provider).to receive(:run_verifier).with('hash', 'pip').and_return('ok' => false, 'errors' => ['pip/_vendor/x.py: size 0, expected 9'])
        allow(Puppet).to receive(:notice)
        expect(Puppet).to receive(:notice).with(%r{cannot continue in #{builds}/#{staging_name} \(pip/_vendor/x\.py: size 0, expected 9\), making a new copy}).once
        stub_execute
        commands.clear
        next_run
        expect(commands.count { |c| c.first == 'cp' }).to eq(1)
        expect(from_scratch?).to be false
        expect(active).to match(%r{\Aincremental-})
      end

      it 'continues in the copy at the next run, without a new copy' do
        expect { provider.sync_requirements }.to raise_error(Puppet::Error)
        staging = staging_name
        File.write(File.join(builds, staging, 'downloaded_before'), 'x')

        stub_execute
        next_run
        expect(commands.none? { |c| c.first == 'cp' }).to be true
        expect(from_scratch?).to be false
        expect(active).to eq(staging)
        expect(File.exist?(File.join(venv, 'downloaded_before'))).to be true
        expect(build_dirs).to eq([staging])
      end

      it 'makes a new copy when pip in the copy does not work' do
        expect { provider.sync_requirements }.to raise_error(Puppet::Error)
        File.write(File.join(builds, staging_name, 'from_failed_run'), 'x')

        stub_execute
        allow(provider).to receive(:pip_version).and_return(nil)
        next_run
        expect(commands.count { |c| c.first == 'cp' }).to eq(1)
        expect(from_scratch?).to be false
        expect(File.exist?(File.join(venv, 'from_failed_run'))).to be false
        expect(build_dirs).to eq([active])
      end

      it 'builds from scratch after MAX_INCREMENTAL_ATTEMPTS failed runs' do
        max = described_class::MAX_INCREMENTAL_ATTEMPTS
        expect { provider.sync_requirements }.to raise_error(Puppet::Error)
        (max - 1).times { expect { next_run }.to raise_error(Puppet::Error, %r{continues at the next run}) }
        staging = staging_name

        stub_execute
        next_run
        expect(from_scratch?).to be true
        expect(commands.none? { |c| c.first == 'cp' }).to be true
        expect(build_dirs).to eq([active])
        expect(active).not_to eq(staging)
      end

      it 'makes a new copy when the requirements change again before the next run' do
        expect { provider.sync_requirements }.to raise_error(Puppet::Error)
        stale = staging_name
        File.write(req_file, "six==1.18.0\n")

        stub_execute
        next_run
        expect(commands.count { |c| c.first == 'cp' }).to eq(1)
        expect(active).not_to eq(stale)
        expect(build_dirs).to eq([active])
      end
    end

    context 'when the disk has not enough space for a second venv' do
      def size_kb
        Dir.glob(File.join(builds, active, '**', '*'), File::FNM_DOTMATCH).uniq.sum { |f| File.lstat(f).blocks } / 2
      end

      # Free space, compared with the size of the active venv
      def disk(factor)
        File.binwrite(File.join(venv, 'large'), 'x' * 1_000_000)
        free_kb[0] = (size_kb * factor).to_i
      end

      it 'fails before it writes anything' do
        disk(1.05)
        before = active
        expect { provider.sync_requirements }
          .to raise_error(described_class::DiskFull, %r{\Anot enough disk space for a new build of #{venv}: it needs about 1 MB .* and 1 MB are free\. The active venv stays\z})
        expect(commands).to be_empty
        expect(verified_dirs).to be_empty
        expect(build_dirs).to eq([before])
      end

      it 'starts when there is space for the same size and 10 % more' do
        disk(1.15)
        provider.sync_requirements
        expect(active).to match(%r{\Aincremental-})
      end

      it 'deletes old builds before it looks at the free space' do
        FileUtils.mkdir_p(File.join(builds, 'old'))
        disk(0)
        expect { provider.sync_requirements }.to raise_error(described_class::DiskFull)
        expect(build_dirs).to eq([active])
      end

      it 'continues in a copy that is there already' do
        stub_execute(fail_on: ->(cmd) { pip_install?(cmd) })
        expect { provider.sync_requirements }.to raise_error(Puppet::Error, %r{is kept})
        stub_execute
        disk(0)
        next_run
        expect(active).to match(%r{\Aincremental-})
      end

      it 'refuses also a build from scratch, but not when a requirement was removed' do
        disk(0)
        File.write(req_file, "six==1.17.0\n--pre\n")
        expect { provider.sync_requirements }.to raise_error(described_class::DiskFull)
        expect(commands).to be_empty

        File.write(req_file, "idna==3.7\n")
        next_run
        expect(from_scratch?).to be true
      end

      it 'counts the space of a venv while an application deletes a file in it' do
        gone = File.join(venv, 'gone')
        allow(Find).to receive(:find).and_return([File.join(venv, 'from_old_venv'), gone].each)
        expect(provider.send(:disk_usage, venv)).to eq(File.lstat(File.join(venv, 'from_old_venv')).blocks * 512)
      end

      it 'starts when df gives no number' do
        disk(0)
        allow(provider).to receive(:free_space).and_return(nil)
        provider.sync_requirements
        expect(active).to match(%r{\Aincremental-})
      end
    end

    context 'when the disk is full' do
      { 'cp' => ->(cmd) { cmd.first == 'cp' }, 'the change of the paths' => ->(cmd) { cmd.include?(described_class::RELOCATE_SCRIPT) },
        'pip' => ->(cmd) { cmd.include?('-r') }, 'sync' => ->(cmd) { cmd.first == 'sync' } }.each do |name, matches|
        it "deletes the copy when #{name} fails, and does not build from scratch" do
          before = active
          stub_execute(fail_on: matches, error: 'OSError: [Errno 28] No space left on device')
          expect { provider.sync_requirements }.to raise_error(described_class::DiskFull, %r{No space left on device.*the active venv stays, and the unfinished copy is deleted})
          expect(build_dirs).to eq([before])
          expect(active).to eq(before)
          expect(from_scratch?).to be false

          stub_execute
          next_run
          expect(active).to match(%r{\Aincremental-})
        end
      end

      it 'deletes the copy when a file of the module does not fit' do
        allow(File).to receive(:write).and_call_original
        allow(File).to receive(:write).with(%r{\.incremental_attempts\z}, anything).and_raise(Errno::ENOSPC)
        expect { provider.sync_requirements }.to raise_error(described_class::DiskFull)
        expect(build_dirs).to eq([active])
      end

      it 'keeps the copy when a file cannot be written for another reason' do
        allow(File).to receive(:write).and_call_original
        allow(File).to receive(:write).with(%r{\.incremental_attempts\z}, anything).and_raise(Errno::EIO)
        expect { provider.sync_requirements }.to raise_error(Errno::EIO)
        expect(staging_name).to match(%r{\Aincremental-})
      end
    end

    # 0.1.x can have read the file in another way, for example with a byte order mark
    it 'does nothing when only the list of a file is different in the committed state' do
      File.write(req_file, "six==1.16.0\n")
      state = JSON.parse(File.read(File.join(venv, '.requirements_state')))
      state['inputs']["file_list:#{req_file}"] = ["\uFEFFsix==1.16.0"]
      File.write(File.join(venv, '.requirements_state'), JSON.generate(state))
      expect(provider.requirements_in_sync?).to be true
    end

    context 'when the upgraded copy fails verification' do
      let(:verifier_results) { [verifier_ok, verifier_ok, verifier_failed, verifier_ok] }

      it 'deletes the copy and builds from scratch in the same run' do
        provider.sync_requirements
        expect(from_scratch?).to be true
        expect(active).not_to match(%r{\Aincremental-})
        expect(build_dirs).to eq([active])
      end
    end

    context 'when the copy and the build from scratch both fail verification' do
      let(:verifier_results) { [verifier_ok, verifier_ok, verifier_failed] }

      it 'fails, keeps the active venv and leaves no other build' do
        old = active
        expect { provider.sync_requirements }.to raise_error(Puppet::Error, %r{sha256 mismatch})
        expect(active).to eq(old)
        expect(build_dirs).to eq([old])
      end
    end

    context 'when the active venv fails verification' do
      let(:verifier_results) { [verifier_ok, verifier_failed, verifier_ok] }

      it 'does not copy it and builds from scratch' do
        provider.sync_requirements
        expect(commands.none? { |c| c.first == 'cp' }).to be true
        expect(from_scratch?).to be true
        expect(build_dirs).to eq([active])
      end
    end

    it 'builds from scratch when the copy cannot be made, and leaves no partial copy' do
      stub_execute(fail_on: ->(cmd) { cmd.first == 'cp' })
      provider.sync_requirements
      expect(from_scratch?).to be true
      expect(build_dirs).to eq([active])
    end

    it 'builds from scratch when the copy cannot be relocated' do
      stub_execute(fail_on: ->(cmd) { cmd.include?(described_class::RELOCATE_SCRIPT) })
      provider.sync_requirements
      expect(from_scratch?).to be true
      expect(build_dirs).to eq([active])
    end

    it 'removes an interrupted copy and starts a new one' do
      interrupted = File.join(builds, 'incremental-000000000000.copying')
      FileUtils.mkdir_p(interrupted)
      provider.sync_requirements
      expect(build_dirs).to eq([active])
      expect(active).to match(%r{\Aincremental-})
    end

    it 'builds from scratch when the base python changed too' do
      allow(provider).to receive(:resolved_base_python).and_return('/usr/bin/python3.12')
      provider.sync_requirements
      expect(from_scratch?).to be true
    end

    context 'with incremental => false' do
      let(:resource_params) { super().merge(incremental: false) }

      it 'builds from scratch' do
        provider.sync_requirements
        expect(from_scratch?).to be true
        expect(commands.none? { |c| c.first == 'cp' }).to be true
      end
    end
  end

  # The venv of an older version of this module, or of atomic => false
  describe 'a venv that is a directory' do
    before(:each) do
      File.delete(venv)
      FileUtils.rm_rf(builds)
      make_venv(venv)
      File.write(File.join(venv, 'from_old_venv'), 'x')
      File.write(File.join(venv, 'pyvenv.cfg'), "include-system-site-packages = false\n")
    end

    def write_marker(state)
      File.write(File.join(venv, '.requirements_state'), JSON.generate(state))
      File.write(req_file, "six==1.17.0\n")
    end

    it 'is upgraded in a copy, with its own path as the old path' do
      write_marker('format' => 2, 'inputs' => provider.calculate_expected_state, 'distributions' => verifier_ok['distributions'],
                   'interpreter' => { 'base_executable' => base_python, 'python' => verifier_ok['python'], 'executable' => verifier_ok['executable'] })
      provider.sync_requirements
      expect(commands[0]).to eq(['cp', '-a', venv, "#{File.join(builds, active)}.copying"])
      expect(commands[1].last(3)).to eq(["#{File.join(builds, active)}.copying", venv, File.join(builds, active)])
      expect(from_scratch?).to be false
      expect(File.exist?(File.join(venv, 'from_old_venv'))).to be true
      expect(build_dirs).to eq([active])
    end

    context 'when it has a marker of 0.1.0' do
      let(:legacy) { provider.calculate_expected_state.reject { |k, _| k == 'system_site_packages' }.merge('pip_freeze_hash' => 'x') }

      it 'is upgraded in a copy' do
        write_marker(legacy)
        allow(File).to receive(:realpath).and_call_original
        allow(File).to receive(:realpath).with(File.join(venv, 'bin', 'python')).and_return(base_python)
        provider.sync_requirements
        expect(from_scratch?).to be false
        expect(active).to match(%r{\Aincremental-})
      end

      it 'is built from scratch when it is based on another python' do
        write_marker(legacy)
        provider.sync_requirements
        expect(from_scratch?).to be true
      end

      it 'is built from scratch when system_site_packages is different' do
        write_marker(legacy)
        allow(File).to receive(:realpath).and_call_original
        allow(File).to receive(:realpath).with(File.join(venv, 'bin', 'python')).and_return(base_python)
        File.write(File.join(venv, 'pyvenv.cfg'), "include-system-site-packages = true\n")
        provider.sync_requirements
        expect(from_scratch?).to be true
      end
    end
  end

  it 'rebuilds a venv of 0.1.0 that has no pyvenv.cfg' do
    marker = File.join(venv, '.requirements_state')
    File.write(marker, JSON.generate(JSON.parse(File.read(marker))['inputs'].reject { |k, _| k == 'system_site_packages' }))
    File.delete(File.join(venv, 'pyvenv.cfg'))
    provider.create
    expect(from_scratch?).to be true
  end

  context 'when the upgrade and the build from scratch fail' do
    before(:each) { File.write(req_file, "six==1.17.0\n") }

    it 'leaves no part of a copy, and does not use it' do
      stub_execute(fail_on: ->(cmd) {
        FileUtils.cp_r(cmd[2], cmd[3]) if cmd[0..1] == ['cp', '-a'] # for example the disk is full
        cmd[0..1] == ['cp', '-a'] || cmd[1..2] == ['-m', 'venv']
      })
      expect { provider.sync_requirements }.to raise_error(Puppet::Error)
      expect(commands.none? { |c| c.include?(described_class::RELOCATE_SCRIPT) }).to be true
      expect(build_dirs).to eq([active])
    end

    it 'leaves no copy that failed too many times' do
      stub_execute(fail_on: ->(cmd) { pip_install?(cmd) })
      described_class::MAX_INCREMENTAL_ATTEMPTS.times { expect { next_run }.to raise_error(Puppet::Error, %r{the copy .* is kept}) }
      expect(build_dirs.size).to eq(2)
      expect { next_run }.to raise_error(Puppet::Error)
      expect(from_scratch?).to be true
      expect(build_dirs).to eq([active])
    end
  end

  it 'builds from scratch when pip damages a file that no RECORD has' do
    File.write(req_file, "six==1.17.0\n")
    stub_execute(fail_on: ->(cmd) { File.write(File.join(provider.venv_dir, 'bin', 'activate'), '') && false if pip_install?(cmd) && !from_scratch? })
    provider.sync_requirements
    expect(from_scratch?).to be true
    expect(File.size(File.join(venv, 'bin', 'activate'))).to be > 0
  end

  it 'deletes the file of the individual requirements when they are all in a file now' do
    resource[:requirements] = []
    File.write(req_file, "six==1.16.0\nrequests==2.28.1\n")
    provider.sync_requirements
    expect(from_scratch?).to be false
    expect(commands.find { |c| pip_install?(c) }.count('-r')).to eq(1)
    expect(File.exist?(File.join(venv, '.individual_requirements.txt'))).to be false
  end

  # The requirements are the same: a copy would keep the difference
  it 'builds from scratch when only the installed packages are different' do
    verifier_results.replace([verifier_ok.merge('distributions' => ['extra==1.0', 'six==1.16.0']), verifier_ok])
    provider.sync_requirements
    expect(from_scratch?).to be true
    expect(commands.none? { |c| c.first == 'cp' }).to be true
  end

  it 'builds from scratch when the path is a symlink to a venv in another place' do
    other = File.join(tmpdir, 'other')
    FileUtils.cp_r(File.join(builds, active), other)
    File.delete(venv)
    File.symlink(other, venv)
    File.write(req_file, "six==1.17.0\n")
    provider.sync_requirements
    expect(from_scratch?).to be true
    expect(commands.none? { |c| c.first == 'cp' }).to be true
    expect(File.exist?(File.join(other, 'bin', 'pip'))).to be true
  end

  it 'never upgrades the active build in its own directory' do
    File.write(req_file, "six==1.17.0\n")
    provider.sync_requirements
    name = active
    marker = File.join(venv, '.requirements_state')
    File.write(marker, File.read(marker).gsub('1.17.0', '1.16.0').gsub(Digest::SHA256.file(req_file).hexdigest, 'a' * 64))
    next_run
    expect(from_scratch?).to be true
    expect(active).not_to eq(name)
  end

  it 'builds from scratch when the marker has no interpreter' do
    marker = File.join(venv, '.requirements_state')
    File.write(marker, JSON.generate(JSON.parse(File.read(marker)).merge('interpreter' => nil)))
    File.write(req_file, "six==1.17.0\n")
    provider.sync_requirements
    expect(from_scratch?).to be true
  end

  it 'builds from scratch when a requirement is removed' do
    File.write(req_file, "idna==3.7\n")
    allow(Puppet).to receive(:notice)
    expect(Puppet).to receive(:notice).with(%r{no incremental upgrade \(requirements were removed: six\)})
    provider.sync_requirements
    expect(from_scratch?).to be true
    expect(commands.none? { |c| c.first == 'cp' }).to be true
  end

  it 'builds from scratch when the venv is rebuilt for another reason' do
    File.delete(File.join(venv, '.requirements_state'))
    allow(Puppet).to receive(:notice)
    expect(Puppet).not_to receive(:notice).with(%r{no incremental upgrade})
    provider.sync_requirements
    expect(from_scratch?).to be true
    expect(commands.none? { |c| c.first == 'cp' }).to be true
  end

  describe '#can_shrink?' do
    def inputs(lines, system_site_packages: false)
      { 'file_list:/r.txt' => lines, 'system_site_packages' => system_site_packages }
    end

    [
      ['a version changes', ['six==1'], ['six==2'], false],
      ['a requirement is added', ['six==1'], ['idna==3', 'six==1'], false],
      ['only an option changes', ['six==1'], ['--pre', 'six==1'], false],
      ['a URL stays', ['six==1', 'x @ https://h.example/x-1.whl'], ['six==2', 'x @ https://h.example/x-1.whl'], false],
      ['a requirement is removed', ['idna==3', 'six==1'], ['six==1'], true],
      ['a URL is removed', ['six==1', 'x @ https://h.example/x-1.whl', 'y @ https://h.example/y-1.whl'], ['six==1', 'x @ https://h.example/x-1.whl'], true],
    ].each do |description, old, new, expected|
      it "is #{expected} when #{description}" do
        expect(provider.can_shrink?(inputs(old), inputs(new))).to be expected
      end
    end

    it 'is true when system_site_packages changes, and when the old inputs are not known' do
      expect(provider.can_shrink?(inputs(['six==1']), inputs(['six==1'], system_site_packages: true))).to be true
      expect(provider.can_shrink?(nil, inputs(['six==1']))).to be true
    end
  end

  describe '#incremental_blocker' do
    def inputs(file_lines, individual = [], system_site_packages: false)
      { 'file:/r.txt' => 'hash', 'file_list:/r.txt' => file_lines,
        'individual_requirements_list' => individual, 'system_site_packages' => system_site_packages }
    end

    [
      ['a version changes', ['six==1.16.0'], ['six==1.17.0']],
      ['a requirement is added', ['six==1.16.0'], ['idna==3.7', 'six==1.16.0']],
      ['a name is written in another form', ['My_Pkg.Name==1'], ['my-pkg-name==2']],
      ['extras change', ['uvicorn[standard]==0.30.6'], ['uvicorn==0.31.0']],
      ['a version changes and the marker stays', ['six==1.16.0 ; python_version >= "3.9"'], ['six==1.17.0;python_version>="3.9"']],
      ['hashes change with the version', ['six==1.16.0 --hash=sha256:aaa'], ['six==1.17.0 --hash=sha256:bbb']],
      ['all hashes are removed', ['six==1.16.0 --hash=sha256:aaa'], ['six==1.16.0']],
      ['the version changes for one marker', ['a==1;python_version<"3.8"', 'a==2;python_version>="3.8"'], ['a==1;python_version<"3.8"', 'a==3;python_version>="3.8"']],
      # 0.1.x wrote each --hash as an item of its own
      ['a package is added to a state of 0.1.x with hashes', ['six==1.16.0 \\', '--hash=sha256:aaa'], ['six==1.16.0 --hash=sha256:aaa', 'idna==3 --hash=sha256:bbb']],
      ['a hash is added', ['six==1.16.0 --hash=sha256:aaa'], ['six==1.16.0 --hash=sha256:aaa --hash=sha256:bbb']],
      ['the same pip options stay', ['--index-url https://mirror.example/simple', 'six==1.16.0'],
       ['--index-url https://mirror.example/simple', 'six==1.17.0']],
    ].each do |description, old, new|
      it "allows an upgrade when #{description}" do
        expect(provider.incremental_blocker(inputs(old), inputs(new))).to be_nil
      end
    end

    [
      # pip says "already satisfied" for a package in each of the first eleven, so a copy would not get what a new venv gets
      ['a marker changes', ['six==1.16.0 ; python_version < "3.12"'], ['six==1.16.0 ; python_version < "3"'], %r{marker of a requirement changed: six}],
      ['a marker is added', ['idna==3.7', 'six==1.16.0'], ['idna==3.8', 'six==1.16.0 ; sys_platform == "win32"'], %r{marker of a requirement changed: six}],
      ['the first of two markers changes', ['a==1;python_version<"3.8"', 'a==2;python_version>="3.8"'], ['a==1;python_version<"3.12"', 'a==2;python_version>="3.8"'],
       %r{marker of a requirement changed: a}],
      ['one of two lines is removed', ['a==1;python_version<"3.8"', 'a==2;python_version>="3.8"'], ['a==2;python_version>="3.8"'], %r{marker of a requirement changed: a}],
      ['a package gets its first hash, in the state of 0.1.x', ['idna==3', 'six==1.16.0 \\', '--hash=sha256:aaa'],
       ['idna==3 --hash=sha256:bbb', 'six==1.16.0 --hash=sha256:aaa'], %r{which package a hash is for}],
      ['a hash changes in the state of 0.1.x', ['six==1.16.0 \\', '--hash=sha256:aaa'], ['six==1.16.0 --hash=sha256:bbb'], %r{which package a hash is for}],
      ['a hash changes, and the version of another package', ['idna==3 --hash=sha256:x', 'six==1.16.0 --hash=sha256:aaa'],
       ['idna==4 --hash=sha256:y', 'six==1.16.0 --hash=sha256:bbb'], %r{hash of a requirement changed, and its version did not: six}],
      ['one of two hashes is removed', ['six==1.16.0 --hash=sha256:aaa --hash=sha256:bbb'], ['Six[x] == 1.16.0 --hash=sha256:bbb'], %r{hash of a requirement changed.*: six}],
      ['the first hash is added', ['six==1.16.0'], ['six==1.16.0 --hash=sha256:aaa'], %r{hash of a requirement changed.*: six}],
      ['a hash on the same line changes', ['six==1.16.0 --hash=sha256:aaa'], ['six==1.16.0 --hash=sha256:bbb'], %r{hash of a requirement changed}],
      ['a requirement is removed', ['idna==3.7', 'six==1.16.0'], ['six==1.16.0'], %r{removed: idna}],
      ['a requirement is replaced', ['six==1.16.0'], ['idna==3.7'], %r{removed: six}],
      ['a pip option changes', ['--index-url https://a.example/simple', 'six==1'], ['six==2'], %r{pip options}],
      ['the old file has a nested file', ['-r other.txt', 'six==1'], ['-r other.txt', 'six==2'], %r{cannot be compared: -r other.txt}],
      ['the new file has constraints', ['six==1'], ['-c constraints.txt', 'six==2'], %r{cannot be compared}],
      ['the new file has an editable install', ['six==1'], ['-e .', 'six==2'], %r{cannot be compared}],
      ['a requirement is a URL', ['six==1'], ['six @ https://user:secret@example.com/six.whl'], %r{cannot be compared: six @ https://\*{4}@example\.com/six\.whl\z}],
      ['a requirement is a path', ['six==1'], ['./wheels/six.whl'], %r{cannot be compared}],
    ].each do |description, old, new, reason|
      it "blocks an upgrade when #{description}" do
        expect(provider.incremental_blocker(inputs(old), inputs(new))).to match(reason)
      end
    end

    it 'blocks an upgrade when a line has no name' do
      expect(provider.incremental_blocker(inputs(['six==1.16.0']), inputs(['six==1.16.0', '==1.0']))).to match(%r{cannot be compared: ==1\.0})
    end

    it 'blocks an upgrade when an individual requirement is removed' do
      expect(provider.incremental_blocker(inputs([], ['flask==2', 'six==1']), inputs([], ['six==1']))).to match(%r{removed: flask})
    end

    it 'allows a requirement that moves from a file to the individual requirements' do
      expect(provider.incremental_blocker(inputs(['six==1']), inputs([], ['six==1']))).to be_nil
    end

    it 'blocks an upgrade when system_site_packages changes' do
      expect(provider.incremental_blocker(inputs(['six==1']), inputs(['six==2'], system_site_packages: true)))
        .to match(%r{system_site_packages})
    end

    it 'blocks an upgrade when the committed state has no inputs' do
      expect(provider.incremental_blocker(nil, inputs(['six==1']))).to match(%r{no inputs})
    end
  end
end
