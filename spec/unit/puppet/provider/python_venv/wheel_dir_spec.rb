# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'

# wheel_dir => <dir>: fill the directory, then install only from it
describe Puppet::Type.type(:python_venv).provider(:pip) do
  let(:tmpdir) { Dir.mktmpdir('python_venv_wheel_dir_spec') }
  let(:venv) { File.join(tmpdir, 'venv') }
  let(:wheel_dir) { File.join(tmpdir, 'whls') }
  let(:req_file) { File.join(tmpdir, 'requirements.txt') }
  let(:other_file) { File.join(tmpdir, 'other.txt') }
  let(:pip) { File.join(venv, 'bin', 'pip') }
  let(:pip_args) { ['--index-url', 'https://mirror.example/simple', '--timeout', '30'] }
  # pip_args for a call that uses wheel_dir only: no index of pip_args is left
  let(:local_args) { ['--timeout', '30', '--no-index', '--find-links', wheel_dir, *only_wheels] }
  # pip must not build a package itself: nothing would check the result
  let(:only_wheels) { ['--only-binary', ':all:'] }
  let(:resource_params) do
    { path: venv, python_executable: '/usr/bin/python3', requirements_files: [req_file], pip_args: pip_args, wheel_dir: wheel_dir,
      atomic: false }
  end
  let(:resource) { Puppet::Type.type(:python_venv).new(resource_params) }
  let(:provider) { described_class.new(resource) }
  let(:commands) { [] }
  let(:verifier_ok) do
    { 'ok' => true, 'python' => '3.11', 'executable' => '/usr/bin/python3.11', 'distributions' => ['six==1.16.0'], 'files' => 10 }
  end
  let(:report) { File.join(venv, '.wheel_report.json') }

  # What the stubbed commands answer
  let(:pip_version) { 'pip 26.3 from /somewhere (python 3.11)' }
  let(:in_wheel_dir) { false } # can pip resolve from wheel_dir only?
  let(:with_sources) { false } # can it, when it may take source archives too?
  let(:fast_deps_known) { true } # does this pip know --use-feature=fast-deps?
  let(:index_ok) { true }
  let(:fetch_result) { { 'ok' => true, 'present' => [], 'downloaded' => ['six-1.16.0-py2.py3-none-any.whl'], 'errors' => [] } }
  let(:report_at_fetch) { [] }
  let(:fetch_options) { [] }
  let(:built_wheels) { ['src-1.0-py3-none-any.whl'] }
  let(:build_ok) { true }
  let(:pip_wheel) { 'pip-26.3-py3-none-any.whl' }

  def output(text, status)
    Puppet::Util::Execution::ProcessOutput.new(text, status)
  end

  def answer(cmd)
    return output(pip_version, 0) if cmd.last == '--version'
    return fetch(cmd) if cmd.include?(described_class::FETCH_SCRIPT)
    return build(cmd) if cmd[1] == 'wheel'
    return output('', 0) unless cmd.include?('--dry-run')
    return output('', in_wheel_dir ? 0 : 1) unless cmd.include?('--report')
    if kind(cmd) == :resolve_sources
      File.write(report, '{"install": []}') if with_sources
      return output('', with_sources ? 0 : 1)
    end

    if cmd.include?('--use-feature=fast-deps') && !fast_deps_known
      return output("pip install: error: option --use-feature: invalid choice: 'fast-deps' (choose from 'truststore')", 2)
    end

    File.write(report, '{"install": []}') if index_ok
    output(index_ok ? '' : 'ERROR: connection refused', index_ok ? 0 : 1)
  end

  def fetch(_cmd)
    report_at_fetch << File.exist?(report)
    output(JSON.generate(fetch_result), fetch_result['ok'] ? 0 : 1)
  end

  def build(cmd)
    dir = cmd[cmd.index('--wheel-dir') + 1]
    built_wheels.each { |f| File.write(File.join(dir, f), 'wheel', perm: 0o600) }
    output('', build_ok ? 0 : 1)
  end

  def kind(cmd)
    return :build if cmd[1] == 'wheel'
    return :fetch if cmd.include?(described_class::FETCH_SCRIPT)
    return :install unless cmd.include?('--dry-run')
    return :resolve_offline unless cmd.include?('--report')
    return :resolve_sources if cmd.include?('--no-index') && cmd.last == report

    cmd.include?('--use-feature=fast-deps') ? :resolve_fast : :resolve
  end

  # The commands of the requirements install, without venv creation, pip upgrade, sync, and the
  # checks of built wheels
  def steps
    commands.select { |c| c.include?('-r') || c[1] == 'wheel' || c.include?(described_class::FETCH_SCRIPT) }
            .reject { |c| c.any? { |a| a.start_with?('--built', '--source=') } }
  end

  before(:each) do
    FileUtils.mkdir_p(wheel_dir)
    File.write(File.join(wheel_dir, pip_wheel), 'wheel') if pip_wheel
    File.write(req_file, "six==1.16.0\n")
    File.write(other_file, "idna==3.7\n")
    allow(provider).to receive(:resolved_base_python).and_return('/usr/bin/python3.11')
    allow(provider).to receive(:run_verifier).and_return(verifier_ok)
    allow(provider).to receive(:execute) do |cmd, opts|
      commands << cmd
      fetch_options << opts if cmd.include?(described_class::FETCH_SCRIPT)
      if cmd[1..2] == ['-m', 'venv']
        FileUtils.mkdir_p(File.join(cmd.last, 'bin'))
        ['bin/python', 'bin/pip', 'bin/activate', 'pyvenv.cfg'].each do |f|
          File.write(File.join(cmd.last, f), "content\n")
          File.chmod(0o755, File.join(cmd.last, f))
        end
      end
      result = answer(cmd)
      # As Puppet does, the message has the complete command
      raise Puppet::ExecutionFailure, "Execution of '#{(cmd - [described_class::FETCH_SCRIPT]).join(' ')}' failed: #{result}" if opts[:failonfail] && result.exitstatus != 0
      result
    end
  end

  after(:each) { FileUtils.rm_rf(tmpdir) }

  context 'when wheel_dir has all packages' do
    let(:in_wheel_dir) { true }

    it 'uses no index: it resolves from wheel_dir and installs from it' do
      provider.create
      expect(steps).to eq([
                            [pip, 'install', '--dry-run', '--quiet', '-r', req_file, *local_args],
                            [pip, 'install', '-r', req_file, *local_args],
                          ])
    end
  end

  context 'when a package is missing in wheel_dir' do
    it 'resolves with the index, stores the missing files, then installs from wheel_dir only' do
      provider.create
      resolve = [pip, 'install', '--dry-run', '--quiet', '-r', req_file]
      expect(steps).to eq([
                            [*resolve, *local_args],
                            [*resolve, *pip_args, '--find-links', wheel_dir, '--report', report, '--use-feature=fast-deps'],
                            [File.join(venv, 'bin', 'python'), '-I', '-c', described_class::FETCH_SCRIPT, wheel_dir, report, ''],
                            [pip, 'install', '-r', req_file, *local_args],
                          ])
      expect(Dir.exist?(wheel_dir)).to be true
    end

    it 'says which files it stored' do
      allow(Puppet).to receive(:notice)
      expect(Puppet).to receive(:notice).with(%r{downloaded 1 files}).once
      expect(Puppet).not_to receive(:notice).with(%r{copied from the pip cache})
      provider.create
    end

    it 'says which files it stored from the pip cache' do
      fetch_result['cached'] = ['idna-3.7-py3-none-any.whl', 'wheel-0.43.0-py3-none-any.whl']
      messages = []
      allow(Puppet).to receive(:notice) { |text| messages << text }
      provider.create
      expect(messages.grep(%r{#{wheel_dir}}).map { |m| m.sub(%r{.*?: }, '') })
        .to eq(["downloaded 1 files to #{wheel_dir}: six-1.16.0-py2.py3-none-any.whl",
                "copied from the pip cache 2 files to #{wheel_dir}: idna-3.7-py3-none-any.whl, wheel-0.43.0-py3-none-any.whl"])
    end

    it 'gives the report to the fetch step and deletes it afterwards' do
      provider.create
      expect(report_at_fetch).to eq([true])
      expect(File.exist?(report)).to be false
    end

    context 'when this pip does not know fast-deps' do
      let(:fast_deps_known) { false }

      it 'warns, and resolves again without it' do
        expect(Puppet).to receive(:warning).with(%r{no fast-deps feature.*does not continue after a network failure})
        provider.create
        expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :resolve_fast, :resolve, :fetch, :install])
      end

      context 'when it cannot resolve' do
        let(:index_ok) { false }

        it 'fails before any download or install' do
          expect { provider.create }.to raise_error(described_class::DownloadError, %r{Failed to resolve requirements})
          expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :resolve_fast, :resolve])
        end
      end
    end

    context 'when pip cannot resolve with the index (for example a network failure)' do
      let(:index_ok) { false }

      it 'fails before any download or install' do
        expect { provider.create }.to raise_error(Puppet::Error, %r{Failed to resolve requirements.*connection refused.*next run resolves again})
        expect(steps.map { |c| kind(c) }).not_to include(:fetch, :install)
        expect(File.exist?(venv)).to be false
      end

      it 'never resolves without fast-deps: pip would download whole files, with no resume' do
        expect { provider.create }.to raise_error(Puppet::Error)
        expect(steps.map { |c| kind(c) }).not_to include(:resolve)
      end
    end

    context 'when a download fails' do
      let(:fetch_result) do
        { 'ok' => false, 'downloaded' => ['idna-3.7-py3-none-any.whl'],
          'errors' => ['numpy-2.2.6.whl: gave up after 10 attempts (timeout); 1000 bytes are kept for the next run'] }
      end

      it 'fails without an install, and says that the download continues' do
        expect { provider.create }
          .to raise_error(Puppet::Error, %r{Failed to download packages to #{wheel_dir}: numpy.*continues at the next run})
        expect(steps.map { |c| kind(c) }).not_to include(:install)
        expect(File.exist?(report)).to be false
      end
    end

    context 'when the fetch step prints no JSON' do
      before(:each) { allow(self).to receive(:fetch).and_return(output('Traceback ...', 1)) }

      it 'fails closed' do
        expect { provider.create }.to raise_error(Puppet::Error, %r{wheel fetch could not run})
        expect(steps.map { |c| kind(c) }).not_to include(:install)
      end
    end

    context 'when the fetch step prints another JSON value' do
      before(:each) { allow(self).to receive(:fetch).and_return(output('[]', 0)) }

      it 'fails closed' do
        expect { provider.create }.to raise_error(Puppet::Error, %r{wheel fetch produced no result})
      end
    end

    context 'when the fetch step says ok but exits with an error' do
      before(:each) { allow(self).to receive(:fetch).and_return(output('{"ok": true}', 1)) }

      it 'fails closed' do
        expect { provider.create }.to raise_error(Puppet::Error, %r{Failed to download packages})
      end
    end

    ['--cert', '--cert='].each do |form|
      context "with #{form} in pip_args" do
        let(:pip_args) { ['--pre', *((form == '--cert') ? ['--cert', '/etc/ca.pem'] : ['--cert=/etc/ca.pem']), '--prefer-binary'] }

        it 'gives the CA file to the fetch step' do
          provider.create
          expect(steps.find { |c| kind(c) == :fetch }.last).to eq('/etc/ca.pem')
        end
      end
    end

    context 'with package sources that have a login' do
      let(:pip_args) do
        ['--index-url', 'https://u:secret@a.example/simple', '--timeout', '30', '--extra-index-url=https://b.example/x', '-f', '/srv/pkgs']
      end

      it 'gives the sources to the fetch step in the environment, not on the command line' do
        provider.create
        sources = ['--index-url', 'https://u:secret@a.example/simple', '--extra-index-url', 'https://b.example/x', '--find-links', '/srv/pkgs']
        # combine: a warning on stderr must not get into the JSON on stdout
        expect(fetch_options).to eq([{ failonfail: false, combine: false, custom_environment: { 'PYTHON_VENV_SOURCES' => JSON.generate(sources) } }])
        expect(steps.find { |c| kind(c) == :fetch }.join(' ')).not_to include('secret')
      end
    end

    context 'with package sources in the other forms that pip accepts' do
      let(:pip_args) { ['-ihttps://u:secret@a.example/simple', '--extra-index', 'https://b.example/x', '-f/srv/pkgs', '--pre', '--find-link=/srv/more'] }

      it 'gives them all to the fetch step, with full option names' do
        provider.create
        sources = ['--index-url', 'https://u:secret@a.example/simple', '--extra-index-url', 'https://b.example/x', '--find-links', '/srv/pkgs',
                   '--find-links', '/srv/more']
        expect(fetch_options.first[:custom_environment]).to eq('PYTHON_VENV_SOURCES' => JSON.generate(sources))
      end

      it 'installs from wheel_dir only' do
        provider.create
        expect(steps.last).to eq([pip, 'install', '-r', req_file, '--pre', '--no-index', '--find-links', wheel_dir, *only_wheels])
      end
    end

    context 'with --no-index in pip_args' do
      let(:pip_args) { ['--no-index', '--find-links', 'https://pkgs.example/'] }

      it 'tells the fetch step, so it asks no index for pip' do
        provider.create
        expect(fetch_options.first[:custom_environment]).to include('PYTHON_VENV_NO_INDEX' => '1')
      end

      context 'when pip is old, and no pip is in wheel_dir' do
        let(:pip_wheel) { nil }
        let(:pip_version) { 'pip 25.2 from /somewhere (python 3.11)' }

        it 'warns and continues with the old pip' do
          expect(Puppet).to receive(:warning).with(%r{no pip 25\.3 or newer for this python}).once
          expect { provider.create }.not_to raise_error
          expect(commands.none? { |c| c.include?('--upgrade') }).to be true
        end
      end
    end

    context 'when a package has only a source archive' do
      let(:fetch_result) { super().merge('sources' => ['src-1.0.tar.gz']) }
      let(:pip_args) { ['--index-url', 'https://mirror.example/simple', '--force-reinstall', '--cert=/etc/ca.pem'] }
      let(:build_dir) { File.join(wheel_dir, '.incoming', 'build') }
      let(:built_dir) { File.join(wheel_dir, '.built') }

      it 'builds a wheel with the index, stores it, and installs from wheel_dir only' do
        provider.create
        expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :resolve_fast, :fetch, :build, :install])
        # `pip wheel` does not know --force-reinstall
        expect(steps[3]).to eq([pip, 'wheel', '--quiet', '--no-deps', '--wheel-dir', build_dir, '--index-url', 'https://mirror.example/simple',
                                '--cert=/etc/ca.pem', '--find-links', wheel_dir, File.join(wheel_dir, 'src-1.0.tar.gz')])
        # Not in wheel_dir itself: an install with hashes would take the wheel, and its hash is another one
        expect(File.read(File.join(built_dir, 'src-1.0-py3-none-any.whl'))).to eq('wheel')
        expect(File.stat(File.join(built_dir, 'src-1.0-py3-none-any.whl')).mode & 0o777).to eq(0o644)
        expect(File.exist?(File.join(wheel_dir, 'src-1.0-py3-none-any.whl'))).to be false
        expect(File.exist?(build_dir)).to be false
        expect(steps.last).to eq([pip, 'install', '-r', req_file, '--force-reinstall', '--cert=/etc/ca.pem', '--no-index', '--find-links', wheel_dir,
                                  '--find-links', built_dir, *only_wheels])
      end

      # A run can stop after the download and before the build. Or the user put the archive there.
      context 'when the source archive is in wheel_dir already, and has no wheel' do
        let(:with_sources) { true }
        let(:archive) { 'src-1.0.tar.gz' }

        before(:each) { File.write(File.join(wheel_dir, archive), 'source') }

        it 'builds and checks the wheel without the index to resolve, then installs only the wheel' do
          provider.create
          expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :resolve_sources, :fetch, :build, :install])
          expect(steps[1]).to eq([pip, 'install', '--dry-run', '--quiet', '-r', req_file, '--force-reinstall', '--cert=/etc/ca.pem',
                                  '--no-index', '--find-links', wheel_dir, '--report', report])
          expect(commands.count { |c| c.include?("--source=#{File.join(wheel_dir, archive)}") }).to eq(1)
          expect(steps.last.last(2)).to eq(only_wheels)
          expect(File.exist?(report)).to be false
        end

        context 'when another file is missing too' do
          let(:with_sources) { false }

          it 'resolves with the index' do
            provider.create
            expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :resolve_sources, :resolve_fast, :fetch, :build, :install])
          end
        end

        it 'does not build when a requirements file has hashes' do
          File.write(req_file, "src==1.0 --hash=sha256:#{'a' * 64}\n")
          provider.create
          expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :resolve_fast, :fetch, :install])
          expect(steps.none? { |c| c.include?('--only-binary') }).to be true
        end
      end

      # The names of the two files can have different separators
      [['src-1.0.tar.gz', 'src-1.0-py3-none-any.whl'], ['My.Src-1.0.zip', 'my_src-1.0-cp311-cp311-linux_aarch64.whl']].each do |archive, wheel|
        it "does not look for a build of #{archive} when #{wheel} is there" do
          FileUtils.mkdir_p(built_dir)
          File.write(File.join(wheel_dir, archive), 'source')
          File.write(File.join(built_dir, wheel), 'wheel')
          provider.create
          expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :resolve_fast, :fetch, :build, :install])
        end
      end

      it 'compares the wheel with its source before it is stored' do
        built = File.join(build_dir, 'src-1.0-py3-none-any.whl')
        check = [File.join(venv, 'bin', 'python'), '-I', '-c', described_class::FETCH_SCRIPT, built, "--source=#{File.join(wheel_dir, 'src-1.0.tar.gz')}", '/etc/ca.pem']
        provider.create
        expect(commands.count(check)).to eq(1)
      end

      it 'does not store a wheel that lost the content of a file' do
        original = method(:fetch)
        lost = { 'ok' => false, 'errors' => ['src/data.py is empty in the wheel, but not in the source archive'] }
        allow(self).to receive(:fetch) { |cmd| (cmd.any? { |a| a.start_with?('--source=') }) ? output(JSON.generate(lost), 1) : original.call(cmd) }
        expect { provider.create }.to raise_error(described_class::DownloadError, %r{Failed to build a wheel from src-1\.0\.tar\.gz: src/data\.py is empty in the wheel.*the next run builds again})
        expect(File.exist?(built_dir) ? Dir.children(built_dir) : []).to be_empty
        expect(File.exist?(build_dir)).to be false
        expect(commands.last).to eq([pip, 'cache', 'remove', 'src-1.0-py3-none-any'])
      end

      context 'when a wheel was built before' do
        let(:in_wheel_dir) { true }
        let(:damaged) { [] }

        before(:each) do
          FileUtils.mkdir_p(built_dir)
          ['src-1.0-py3-none-any.whl', 'other-1.0-py3-none-any.whl'].each { |f| File.write(File.join(built_dir, f), '') }
          original = method(:fetch)
          allow(self).to receive(:fetch) { |cmd| cmd.include?('--built') ? output(JSON.generate('ok' => true, 'damaged' => damaged), 0) : original.call(cmd) }
        end

        it 'is checked before pip can use it' do
          expect(Puppet).not_to receive(:warning)
          provider.create
          check = [File.join(venv, 'bin', 'python'), '-I', '-c', described_class::FETCH_SCRIPT, built_dir, '--built', '/etc/ca.pem']
          expect(commands.count(check)).to eq(1)
          expect(commands.index(check)).to be < commands.index { |c| c.include?('--dry-run') }
          expect(Dir.children(built_dir).size).to eq(2)
        end

        context 'when it is damaged' do
          let(:damaged) { ['src-1.0-py3-none-any.whl'] }

          it 'is deleted, so that it is built again' do
            expect(Puppet).to receive(:warning).with(%r{src-1\.0-py3-none-any\.whl in #{built_dir} is damaged.*built again}).once
            provider.create
            expect(Dir.children(built_dir)).to eq(['other-1.0-py3-none-any.whl'])
          end
        end

        it 'is not checked when a requirements file has hashes' do
          File.write(req_file, "src==1.0 --hash=sha256:#{'a' * 64}\n")
          provider.create
          expect(commands.none? { |c| c.include?('--built') }).to be true
        end
      end

      it 'does not use the built wheels when a requirements file has hashes' do
        FileUtils.mkdir_p(built_dir)
        File.write(req_file, "src==1.0 --hash=sha256:#{'a' * 64}\n")
        provider.create
        expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :resolve_fast, :fetch, :install])
        expect(steps.none? { |c| c.include?(built_dir) }).to be true
      end

      context 'with --no-index and a login in pip_args' do
        let(:pip_args) { ['--no-index', '--find-links', 'https://u:secret@pkgs.example/'] }

        it 'builds without an index too' do
          provider.create
          expect(steps[3]).to include('--no-index')
        end

        it 'does not show the login when the build fails' do
          allow(self).to receive(:build_ok).and_return(false)
          expect { provider.create }.to raise_error(described_class::DownloadError) { |e|
            expect(e.message).to include('https://****@pkgs.example/')
            expect(e.message).not_to include('secret')
          }
        end
      end

      it 'writes the wheel to the disk before it gets its name, and then the directory' do
        built = File.join(build_dir, 'src-1.0-py3-none-any.whl')
        target = File.join(built_dir, 'src-1.0-py3-none-any.whl')
        allow(File).to receive(:open).and_call_original
        allow(provider).to receive(:fsync_dir).and_call_original
        expect(File).to receive(:open).with(built, File::RDONLY) { expect(File.exist?(target)).to be false }
        expect(provider).to receive(:fsync_dir).with(built_dir) { expect(File.exist?(target)).to be true }
        provider.create
      end

      context 'with all options for the connection in pip_args' do
        let(:connection) do
          ['--cert', 'a', '--client-cert', 'b', '--trusted-host=c', '--proxy', 'd', '--timeout', '9', '--retries=8', '--extra-index-url', 'e', '-f', 'f', '-i', 'g']
        end
        let(:pip_args) { [*connection, '--pre'] }

        it 'gives them to pip wheel, and no other option' do
          provider.create
          expect(steps[3]).to eq([pip, 'wheel', '--quiet', '--no-deps', '--wheel-dir', build_dir, *connection, '--find-links', wheel_dir,
                                  File.join(wheel_dir, 'src-1.0.tar.gz')])
        end
      end

      it 'removes the leftovers of an interrupted build first' do
        FileUtils.mkdir_p(build_dir)
        File.write(File.join(build_dir, 'aaa-0.1-py3-none-any.whl'), 'partial')
        provider.create
        expect(Dir.children(wheel_dir).sort).to eq(['.built', '.incoming', pip_wheel])
        expect(Dir.children(built_dir)).to eq(['src-1.0-py3-none-any.whl'])
      end

      context 'when the build fails' do
        let(:build_ok) { false }

        it 'fails without an install, and stores nothing' do
          expect { provider.create }.to raise_error(Puppet::Error, %r{Failed to build a wheel from src-1\.0\.tar\.gz.*next run builds again})
          expect(steps.map { |c| kind(c) }).not_to include(:install)
          expect(Dir.children(wheel_dir).sort).to eq(['.incoming', pip_wheel])
          expect(File.exist?(build_dir)).to be false
        end
      end

      context 'when pip makes no wheel' do
        let(:built_wheels) { [] }

        it 'fails closed' do
          expect { provider.create }.to raise_error(Puppet::Error, %r{pip made no wheel})
          expect(steps.map { |c| kind(c) }).not_to include(:install)
        end
      end

      # The hash is for the source archive, so pip would refuse a local wheel
      { 'a --hash in the file' => ["six==1.16.0 --hash=sha256:abc\n", []],
        'a --hash on its own line' => ["six==1.16.0 \\\n    --hash=sha256:abc\n", []],
        '--require-hashes in pip_args' => ["six==1.16.0\n", ['--require-hashes']] }.each do |name, (text, args)|
        context "with #{name}" do
          let(:pip_args) { args }

          it 'builds no wheel' do
            File.write(req_file, text)
            provider.create
            expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :resolve_fast, :fetch, :install])
          end
        end
      end
    end

    context 'with combined => false' do
      let(:resource_params) { super().merge(requirements_files: [req_file, other_file], combined: false) }

      it 'fills wheel_dir for each file before the install of that file' do
        provider.create
        expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :resolve_fast, :fetch, :install] * 2)
        expect(steps.select { |c| kind(c) == :install }.map { |c| c[3] }).to eq([req_file, other_file])
      end
    end
  end

  ['pip 22.0.3 from /usr/lib/python3.10/site-packages/pip (python 3.10)', 'no pip here', ''].each do |version|
    context "when pip --version prints #{version.inspect}" do
      let(:pip_version) { version }

      it 'fails with the version that wheel_dir needs' do
        expect { provider.create }.to raise_error(Puppet::Error, %r{wheel_dir needs pip 22\.2 or newer})
        expect(steps.map { |c| kind(c) }.uniq).to eq([:fetch]) # of pip
      end
    end
  end

  describe 'pip itself' do
    let(:upgrade) { [pip, 'install', '--upgrade', '--no-index', '--find-links', wheel_dir, 'pip'] }

    # The commands about pip, and the requirements steps after them
    def pip_steps
      commands.select { |c| c == upgrade || c.include?('--pip') || c == [pip, 'install', '--upgrade', 'pip'] }
    end

    it 'comes from wheel_dir, without network' do
      provider.create
      expect(pip_steps).to eq([upgrade])
    end

    context 'when the disk is full during its upgrade' do
      let(:in_wheel_dir) { true }

      before(:each) do
        original = method(:answer)
        allow(self).to receive(:answer) { |cmd| (cmd == upgrade) ? output('OSError: [Errno 28] No space left on device', 1) : original.call(cmd) }
      end

      # pip could not restore its own script
      ['', 'Could not execute posix command: Permission denied'].each do |text|
        it "fails without the index when pip then prints #{text.inspect}" do
          allow(self).to receive(:pip_version) { commands.include?(upgrade) ? text : 'pip 23.0.1 from /x' }
          expect { provider.create }.to raise_error(Puppet::Error, %r{Failed to upgrade pip in .*No space left on device})
          expect(commands.none? { |c| c.include?('--pip') }).to be true
          expect(steps).to be_empty
        end
      end

      it 'warns and continues when the old pip still works' do
        allow(self).to receive(:pip_version).and_return('pip 23.0.1 from /x')
        expect(Puppet).to receive(:warning).with(%r{Failed to upgrade pip in .*No space left on device}).once
        provider.create
        expect(kind(steps.last)).to eq(:install)
      end
    end

    context 'when wheel_dir has no pip' do
      let(:pip_wheel) { nil }

      it 'is not renewed when it is new enough' do
        provider.create
        expect(pip_steps).to be_empty
      end

      context 'when it downloads whole files to resolve' do
        let(:pip_version) { 'pip 25.2 from /somewhere (python 3.11)' }

        it 'is renewed through the download with resume, before the index is used' do
          allow(Puppet).to receive(:warning)
          provider.create
          fetch_pip = [File.join(venv, 'bin', 'python'), '-I', '-c', described_class::FETCH_SCRIPT, wheel_dir, '--pip', '']
          expect(pip_steps).to eq([fetch_pip, upgrade])
          expect(commands.index(upgrade)).to be < commands.index { |c| c.include?('--report') }
        end

        it 'fails when the new pip cannot be installed' do
          original = method(:answer)
          allow(self).to receive(:answer) { |cmd| (cmd == upgrade) ? output('', 1) : original.call(cmd) }
          expect { provider.create }.to raise_error(described_class::DownloadError, %r{Failed to upgrade pip})
          expect(commands.none? { |c| c.include?('--report') }).to be true
        end

        context 'when the download of the new pip fails' do
          let(:fetch_result) { { 'ok' => false, 'refused' => refused, 'errors' => ['pip: a.example: the reason'] } }
          let(:refused) { true }

          it 'warns with the reason and continues with the old pip, when each run gets the same answer' do
            original = method(:fetch)
            allow(self).to receive(:fetch) { |cmd| cmd.include?('--pip') ? original.call(cmd) : output('{"ok": true}', 0) }
            expect(Puppet).to receive(:warning).with(%r{no pip 25\.3 or newer for this python \(.*the reason.*\)\. To resolve}).once
            expect { provider.create }.not_to raise_error
            expect(commands.none? { |c| c.include?('--upgrade') }).to be true
            expect(kind(steps.last)).to eq(:install)
          end

          context 'when the network fails' do
            let(:refused) { false }

            it 'fails, so the next run continues the download of pip' do
              expect(Puppet).not_to receive(:warning)
              expect { provider.create }.to raise_error(described_class::DownloadError, %r{the reason})
              expect(commands.none? { |c| c.include?('--report') }).to be true
            end
          end

          context 'when the old pip is too old for wheel_dir' do
            let(:pip_version) { 'pip 22.1 from /somewhere (python 3.11)' }

            it 'fails with the reason' do
              expect { provider.create }.to raise_error(described_class::DownloadError, %r{the reason})
            end
          end
        end

        it 'gives no warning when the new pip is new enough' do
          allow(self).to receive(:pip_version) { commands.include?(upgrade) ? 'pip 25.3 from /x' : 'pip 25.2 from /x' }
          expect(Puppet).not_to receive(:warning)
          provider.create
        end

        it 'warns and continues when there is no newer pip for this python' do
          expect(Puppet).to receive(:warning).with(%r{no pip 25\.3 or newer for this python}).once
          expect { provider.create }.not_to raise_error
        end

        context 'when the index is not necessary' do
          let(:in_wheel_dir) { true }

          it 'is not renewed' do
            provider.create
            expect(pip_steps).to be_empty
          end
        end

        context 'when the download fails' do
          let(:fetch_result) { { 'ok' => false, 'errors' => ['pip: timeout'] } }

          it 'fails, and the old pip never uses the index' do
            expect { provider.create }.to raise_error(described_class::DownloadError, %r{pip: timeout})
            expect(commands.none? { |c| c.include?('--report') }).to be true
          end
        end
      end
    end

    context 'when it is too old for wheel_dir, and wheel_dir has a pip' do
      let(:in_wheel_dir) { true }

      before(:each) do
        allow(self).to receive(:pip_version) { (commands.count(upgrade) >= 2) ? 'pip 26.3 from /x' : 'pip 22.0.4 from /x' }
      end

      it 'takes that pip, and does not ask the index' do
        provider.create
        expect(commands.none? { |c| c.include?('--pip') }).to be true
        expect(steps.map { |c| kind(c) }).to eq([:resolve_offline, :install])
      end

      it 'fails without the index when the disk has no space for that pip' do
        original = method(:answer)
        allow(self).to receive(:pip_version).and_return('pip 22.0.4 from /x')
        allow(self).to receive(:answer) { |cmd| (cmd == upgrade) ? output('OSError: [Errno 28] No space left on device', 1) : original.call(cmd) }
        expect { provider.create }.to raise_error(Puppet::Error, %r{Failed to upgrade pip in .*No space left on device})
        expect(commands.none? { |c| c.include?('--pip') }).to be true
        expect(commands.count { |c| c[1..2] == ['-m', 'venv'] }).to eq(1)
      end

      it 'is downloaded when that pip cannot be installed for another reason' do
        original = method(:answer)
        allow(self).to receive(:pip_version).and_return('pip 22.0.4 from /x')
        allow(self).to receive(:answer) { |cmd| (cmd == upgrade) ? output('ERROR: invalid wheel', 1) : original.call(cmd) }
        expect { provider.create }.to raise_error(Puppet::Error)
        expect(commands.count { |c| c.include?('--pip') }).to eq(1)
      end
    end

    context 'when it is too old for wheel_dir' do
      let(:pip_wheel) { nil }
      let(:in_wheel_dir) { true }
      let(:pip_version) { 'pip 22.0.4 from /somewhere (python 3.10)' }

      it 'is renewed first' do
        expect { provider.create }.to raise_error(Puppet::Error, %r{wheel_dir needs pip})
        expect(pip_steps.size).to eq(2)
        expect(commands.none? { |c| c.include?('--dry-run') }).to be true
      end
    end
  end

  # A new venv does not make the network better
  context 'when the download fails' do
    let(:fetch_result) { { 'ok' => false, 'errors' => ['six: gave up'] } }

    it 'does not build a second time in the same run' do
      expect { provider.create }.to raise_error(described_class::DownloadError)
      expect(commands.count { |c| c[1..2] == ['-m', 'venv'] }).to eq(1)
    end
  end

  it 'does not read a warning on stderr as the version of pip' do
    expect(provider).to receive(:execute).with([pip, '--version'], failonfail: false, combine: false).and_return(output(pip_version, 0))
    expect(provider.send(:pip_version, [pip])).to eq('26.3')
  end

  context 'when pip is 22.2' do
    let(:pip_version) { 'pip 22.2 from /somewhere (python 3.10)' }

    it 'accepts it' do
      expect { provider.create }.not_to raise_error
    end
  end

  describe 'package sources in pip_args' do
    # `--no-index` does not turn off `--find-links`: a remote one would make the
    # "offline" resolution and the install use the network, and pip would download
    # the files itself, without resume.
    [
      [['--no-index', '--find-links', 'http://pkgs.example/', '--trusted-host', 'pkgs.example'], ['--trusted-host', 'pkgs.example']],
      [['-f', 'http://pkgs.example/', '-i', 'https://a.example/simple', '--retries', '2'], ['--retries', '2']],
      [['--find-links=http://pkgs.example/', '--index-url=https://a.example/simple'], []],
      [['--extra-index-url', 'https://b.example/simple', '--extra-index-url=https://c.example/simple', '--pre'], ['--pre']],
      [['--cert', '/etc/ca.pem', '--prefer-binary'], ['--cert', '/etc/ca.pem', '--prefer-binary']],
      [[], []],
    ].each do |args, kept|
      context "with pip_args #{args.inspect}" do
        let(:pip_args) { args }

        it "installs with #{kept.inspect} and wheel_dir as the only source" do
          provider.create
          expected = [*kept, '--no-index', '--find-links', wheel_dir, *only_wheels]
          expect(steps.find { |c| kind(c) == :install }[4..]).to eq(expected)
          expect(steps.find { |c| kind(c) == :resolve_offline }[6..]).to eq(expected)
        end

        it 'resolves with all of pip_args when a file is missing' do
          provider.create
          expect(steps.find { |c| kind(c) == :resolve_fast }[6..]).to eq([*args, '--find-links', wheel_dir, '--report', report, '--use-feature=fast-deps'])
        end
      end
    end
  end

  # The user does not want a wheel for this package, and wheel_dir can have one for another venv
  [['--no-binary', 'six'], ['--no-binary=six']].each do |args|
    context "with #{args.inspect} in pip_args" do
      let(:pip_args) { args }

      it 'does not limit pip to wheels' do
        provider.create
        expect(steps.last).to eq([pip, 'install', '-r', req_file, *args, '--no-index', '--find-links', wheel_dir])
      end
    end
  end

  context 'without wheel_dir' do
    let(:resource_params) { super().reject { |k, _| k == :wheel_dir } }

    it 'installs as before' do
      provider.create
      expect(steps).to eq([[pip, 'install', '-r', req_file, *pip_args]])
    end
  end
end
