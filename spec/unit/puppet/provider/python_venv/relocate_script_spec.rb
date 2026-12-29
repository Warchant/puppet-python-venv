# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'base64'
require 'digest'

# Runs the provider's inline RELOCATE_SCRIPT with a real python3 against a copy of a
# small venv (python3 -m venv --without-pip: fast, no network).
describe 'python_venv pip provider RELOCATE_SCRIPT' do
  let(:provider_class) { Puppet::Type.type(:python_venv).provider(:pip) }
  let(:python3) { Puppet::Util.which('python3') }
  let(:tmpdir) { Dir.mktmpdir('relocate_script_spec') }
  let(:old) { File.join(tmpdir, 'old') }
  let(:new) { File.join(tmpdir, 'new') }
  let(:tool) { "#!#{old}/bin/python\nimport sys\nprint(sys.prefix)\n" }
  let(:long_tool) { "#!/bin/sh\n'''exec' \"#{old}/bin/python\" \"$0\" \"$@\"\n' '''\nprint('#{old}')\n" }

  before(:each) do
    unless python3
      raise 'python3 is required to test RELOCATE_SCRIPT' if ENV['CI']
      skip 'python3 is not available'
    end
    _out, err, status = Open3.capture3(python3, '-m', 'venv', '--without-pip', old)
    raise "python3 -m venv failed: #{err}" unless status.success?

    add_dist('tools', '1.0', '../../../bin/tool' => tool, '../../../bin/long-tool' => long_tool,
                             '../../../bin/plain' => "#!/bin/sh\necho #{old}\n", 'tools.py' => "PATH = '#{old}'\n")
    raise 'cp -a failed' unless system('cp', '-a', old, new)
  end

  after(:each) { FileUtils.rm_rf(tmpdir) }

  def site_packages(venv)
    Dir.glob(File.join(venv, 'lib', 'python*', 'site-packages')).first
  end

  def record_hash(content)
    "sha256=#{Base64.urlsafe_encode64(Digest::SHA256.digest(content), padding: false)}"
  end

  # Install a fake distribution in the old venv: files are {path relative to site-packages => content}
  def add_dist(name, version, files)
    root = site_packages(old)
    dist_info = File.join(root, "#{name}-#{version}.dist-info")
    FileUtils.mkdir_p(dist_info)
    File.write(File.join(dist_info, 'METADATA'), "Metadata-Version: 2.1\nName: #{name}\nVersion: #{version}\n")
    rows = files.map do |rel, content|
      path = File.expand_path(rel, root)
      File.binwrite(path, content)
      File.chmod(0o755, path) if rel.include?('/bin/')
      "#{rel},#{record_hash(content)},#{content.bytesize}"
    end
    rows << "#{name}-#{version}.dist-info/RECORD,,"
    File.write(File.join(dist_info, 'RECORD'), "#{rows.join("\n")}\n")
  end

  def run_script(script, *args)
    out, err, status = Open3.capture3(File.join(new, 'bin', 'python'), '-I', '-c', script, *args)
    JSON.parse(out).merge('exitstatus' => status.exitstatus, 'stderr' => err)
  end

  def relocate
    run_script(provider_class::RELOCATE_SCRIPT, new, old, new)
  end

  def verify
    run_script(provider_class::VERIFY_SCRIPT, 'hash', new)
  end

  def record_rows
    File.readlines(File.join(site_packages(new), 'tools-1.0.dist-info', 'RECORD'), chomp: true).map { |l| l.split(',', -1) }
  end

  it 'makes the scripts of the copy run in the copy, also after the old venv is deleted' do
    result = relocate
    expect(result).to include('ok' => true, 'exitstatus' => 0, 'records' => 1)
    expect(result['rewritten']).to be >= 3 # tool, long-tool and the activate scripts
    FileUtils.rm_rf(old)

    out, _err, status = Open3.capture3(File.join(new, 'bin', 'tool'))
    expect(status.success?).to be true
    expect(out.strip).to eq(File.realpath(new))
    expect(File.read(File.join(new, 'bin', 'long-tool')).lines[1]).to eq("'''exec' \"#{new}/bin/python\" \"$0\" \"$@\"\n")
    expect(File.stat(File.join(new, 'bin', 'tool')).mode & 0o777).to eq(0o755)
    expect(File.read(File.join(new, 'bin', 'activate'))).to include(new).and(satisfy { |s| !s.include?(old) })
  end

  it 'rewrites only the interpreter lines of a script, and no file outside bin/' do
    relocate
    expect(File.read(File.join(new, 'bin', 'long-tool')).lines.last).to eq("print('#{old}')\n")
    expect(File.read(File.join(new, 'bin', 'plain'))).to eq("#!/bin/sh\necho #{old}\n")
    expect(File.read(File.join(site_packages(new), 'tools.py'))).to eq("PATH = '#{old}'\n")
    expect(File.symlink?(File.join(new, 'bin', 'python'))).to be true
  end

  it 'updates the RECORD rows of the rewritten scripts, so hash verification passes' do
    expect(verify['ok']).to be true # the copy is byte-identical before relocation
    relocate
    result = verify
    expect(result['errors']).to eq([])
    expect(result['ok']).to be true

    new_tool = tool.sub(old, new)
    expect(record_rows).to include(['../../../bin/tool', record_hash(new_tool), new_tool.bytesize.to_s])
    expect(record_rows).to include(['tools.py', record_hash("PATH = '#{old}'\n"), "PATH = '#{old}'\n".bytesize.to_s])
    expect(record_rows.last).to eq(['tools-1.0.dist-info/RECORD', '', ''])
  end

  it 'proves the RECORD update is needed: a rewritten script without it fails verification' do
    path = File.join(new, 'bin', 'tool')
    File.write(path, File.read(path).sub(old, new))
    expect(verify['ok']).to be false
  end

  it 'changes nothing on a second run' do
    relocate
    before = Dir.glob(File.join(new, '**', '*')).select { |f| File.file?(f) }.sort.map { |f| [f, File.binread(f)] }
    expect(relocate).to include('ok' => true, 'rewritten' => 0, 'records' => 0)
    after = Dir.glob(File.join(new, '**', '*')).select { |f| File.file?(f) }.sort.map { |f| [f, File.binread(f)] }
    expect(after).to eq(before)
  end

  it 'fails closed when the venv has no bin directory' do
    result = run_script(provider_class::RELOCATE_SCRIPT, File.join(tmpdir, 'missing'), old, new)
    expect(result).to include('ok' => false, 'exitstatus' => 1)
  end
end
