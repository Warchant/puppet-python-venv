# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'net/http'
require 'digest'
require 'openssl'
require 'timeout'

# Runs the provider's inline FETCH_SCRIPT with a real python3 against a local HTTP
# server that can cut connections, refuse Range requests and answer with an error.
describe 'python_venv pip provider FETCH_SCRIPT' do
  # POST /control sets {"cut": {name: [bytes, ...]}, "no_range": bool, "status": {name: code}};
  # each request for a file uses the next "cut" value: send that many bytes, then close.
  # GET /log returns the requests for files as [name, range header].
  # "auth": {name: header} answers 401 for another Authorization header, "redirect":
  # {name: URL} answers 302. GET /auth returns [host header, name, Authorization header].
  # "hang": {name: bytes} sends that many bytes, then nothing until the client is gone.
  server_script = <<-'PYTHON'
import http.server, json, os, sys

root = sys.argv[1]
control = {'cut': {}, 'no_range': False, 'status': {}, 'auth': {}, 'redirect': {}, 'hang': {}}
log = []
auth = []


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def reply(self, code, body, headers=None):
        self.send_response(code)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        control.update(json.loads(self.rfile.read(int(self.headers['Content-Length']))))
        del log[:]
        del auth[:]
        self.reply(200, b'ok')

    def do_GET(self):
        name = self.path.lstrip('/')
        if name == 'log':
            return self.reply(200, json.dumps(log).encode())
        if name == 'auth':
            return self.reply(200, json.dumps(auth).encode())
        rng = self.headers.get('Range')
        log.append([name, rng])
        login = self.headers.get('Authorization')
        auth.append([self.headers['Host'].split(':')[0], name, login])
        if name in control['redirect']:
            return self.reply(302, b'', {'Location': control['redirect'][name]})
        if name in control['auth'] and control['auth'][name] != login:
            return self.reply(401, b'', {'WWW-Authenticate': 'Basic realm="x"'})
        path = os.path.join(root, name)
        if name.endswith('/'):
            path = os.path.join(path, 'index.html')
        if name in control['status'] or not os.path.isfile(path):
            return self.reply(control['status'].get(name, 404), b'')
        with open(path, 'rb') as f:
            data = f.read()
        code, headers, start = 200, {}, 0
        if rng and not control['no_range']:
            start = int(rng[len('bytes='):].rstrip('-'))
            if start >= len(data):
                return self.reply(416, b'', {'Content-Range': 'bytes */%d' % len(data)})
            code, headers = 206, {'Content-Range': 'bytes %d-%d/%d' % (start, len(data) - 1, len(data))}
        body = data[start:]
        cuts = control['cut'].get(name) or []
        hang = control['hang'].pop(name, None)
        if hang is not None:
            cuts = [hang]
        if not cuts:
            return self.reply(code, body, headers)
        self.send_response(code)
        for k, v in headers.items():
            self.send_header(k, v)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body[:cuts.pop(0)])
        self.wfile.flush()
        if hang is not None:
            self.connection.settimeout(30)
            self.connection.recv(1)
        self.close_connection = True
        self.connection.close()


server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
  PYTHON

  let(:script) { Puppet::Type.type(:python_venv).provider(:pip)::FETCH_SCRIPT }
  let(:python3) { Puppet::Util.which('python3') }
  let(:tmpdir) { Dir.mktmpdir('fetch_script_spec') }
  let(:served) { File.join(tmpdir, 'served') }
  let(:wheel_dir) { File.join(tmpdir, 'whls') }
  let(:incoming) { File.join(wheel_dir, '.incoming') }
  let(:report) { File.join(tmpdir, 'report.json') }
  let(:name) { 'pkg-1.0-py3-none-any.whl' }
  let(:content) { File.binread(File.join(served, name)) }
  let(:sha256) { Digest::SHA256.hexdigest(content) }
  # stdin, stdout and the wait thread of the test server; it prints its port first
  let(:server) { Open3.popen2(python3, '-c', server_script, served) }
  let(:port) { Timeout.timeout(10) { server[1].gets.to_i } }

  before(:each) do
    unless python3
      raise 'python3 is required to test FETCH_SCRIPT' if ENV['CI']
      skip 'python3 is not available'
    end
    FileUtils.mkdir_p([served, wheel_dir])
    make_wheel(File.join(served, name))
    port # starts the server
  end

  after(:each) do
    if python3
      stdin, stdout, thread = server
      Process.kill('KILL', thread.pid)
      thread.join(10)
      stdin.close
      stdout.close
    end
    FileUtils.rm_rf(tmpdir)
  end

  # A real wheel-like zip of about 300 kB that does not compress
  def make_wheel(path)
    code = 'import os,sys,zipfile; z=zipfile.ZipFile(sys.argv[1],"w"); z.writestr("pkg/data.bin",os.urandom(300000)); z.close()'
    raise 'cannot make a wheel' unless system(python3, '-c', code, path)
  end

  def url(file = name)
    "http://127.0.0.1:#{port}/#{file}"
  end

  def control(settings)
    defaults = { 'cut' => {}, 'no_range' => false, 'status' => {}, 'auth' => {}, 'redirect' => {}, 'hang' => {} }
    Net::HTTP.post(URI(url('control')), JSON.generate(defaults.merge(settings)))
  end

  def requests
    JSON.parse(Net::HTTP.get(URI(url('log'))))
  end

  def entry(link, hash: nil)
    { 'download_info' => { 'url' => link, 'archive_info' => hash ? { 'hash' => "sha256=#{hash}", 'hashes' => { 'sha256' => hash } } : {} } }
  end

  # Run with 3 attempts and no backoff
  def fetch(*entries, attempts: 3, sources: [], env: {}, python: python3)
    File.write(report, JSON.generate('install' => entries))
    run_script(report, attempts: attempts, args: sources.flat_map { |s| ['--extra-index-url', s] }, env: env, python: python)
  end

  # args: the package source options in pip_args
  def run_script(report_or_pip, attempts: 3, args: [], env: {}, python: python3)
    env = { 'PYTHON_VENV_SOURCES' => JSON.generate(args) }.merge(env)
    out, err, status = Open3.capture3(env, python, '-I', '-c', script, wheel_dir, report_or_pip, '', attempts.to_s, '0')
    JSON.parse(out).merge('exitstatus' => status.exitstatus, 'stderr' => err)
  end

  def stored(file = name)
    File.join(wheel_dir, file)
  end

  def part_files
    Dir.exist?(incoming) ? Dir.children(incoming) : []
  end

  it 'downloads a file, checks its sha256 and stores it without leftovers' do
    result = fetch(entry(url, hash: sha256))
    expect(result).to include('ok' => true, 'exitstatus' => 0, 'downloaded' => [name], 'present' => [], 'stderr' => '')
    expect(File.binread(stored)).to eq(content)
    expect(File.stat(stored).mode & 0o777).to eq(0o644)
    expect(part_files).to be_empty
    expect(requests).to eq([[name, nil]])
  end

  it 'does not request a file that is present and correct' do
    FileUtils.cp(File.join(served, name), stored)
    expect(fetch(entry(url, hash: sha256))).to include('ok' => true, 'present' => [name], 'downloaded' => [])
    expect(requests).to be_empty
  end

  it 'replaces a file with the same name and another content' do
    File.write(stored, 'old build of the same version')
    expect(fetch(entry(url, hash: sha256))).to include('ok' => true, 'downloaded' => [name])
    expect(File.binread(stored)).to eq(content)
  end

  it 'continues a download that the connection cut, with Range requests' do
    control('cut' => { name => [100_000, 50_000] })
    expect(fetch(entry(url, hash: sha256))).to include('ok' => true, 'downloaded' => [name])
    expect(File.binread(stored)).to eq(content)
    expect(requests).to eq([[name, nil], [name, 'bytes=100000-'], [name, 'bytes=150000-']])
  end

  it 'gives up after the attempts of one run, keeps the part, and continues at the next run' do
    control('cut' => { name => [100_000, 10_000, 10_000, 10_000] })
    result = fetch(entry(url, hash: sha256))
    expect(result).to include('ok' => false, 'exitstatus' => 1)
    expect(result['errors'].first).to match(%r{gave up after 4 requests, the last 3 without progress .*130000 bytes are kept for the next run})
    expect(File.exist?(stored)).to be false
    expect(part_files).to eq(["#{sha256}.part"])
    expect(requests.size).to eq(4) # the first one made progress, then 3 attempts

    control({})
    expect(fetch(entry(url, hash: sha256))).to include('ok' => true, 'downloaded' => [name])
    expect(requests).to eq([[name, 'bytes=130000-']])
    expect(File.binread(stored)).to eq(content)
    expect(part_files).to be_empty
  end

  it 'continues in the same run while each request makes progress, also after more cuts than attempts' do
    control('cut' => { name => [70_000] * 4 })
    expect(fetch(entry(url, hash: sha256), attempts: 2)).to include('ok' => true, 'downloaded' => [name])
    expect(requests.map(&:last)).to eq([nil, 'bytes=70000-', 'bytes=140000-', 'bytes=210000-', 'bytes=280000-'])
    expect(File.binread(stored)).to eq(content)
  end

  it 'stops when the server never sends the correct content, although each request gets data' do
    control('no_range' => true)
    expect(fetch(entry(url, hash: 'b' * 64))['ok']).to be false
    expect(requests.size).to eq(3)
  end

  describe 'the HTTP cache of pip' do
    let(:cache) { File.join(tmpdir, 'cache') }
    let(:venv_python) { File.join(tmpdir, 'venv', 'bin', 'python') }

    # A venv with a fake pip that prints the cache directory
    before(:each) do
      raise 'cannot make a venv' unless system(python3, '-m', 'venv', '--without-pip', File.join(tmpdir, 'venv'))
      fake_pip = File.join(Dir.glob(File.join(tmpdir, 'venv', 'lib', 'python*', 'site-packages')).first, 'pip')
      FileUtils.mkdir_p(fake_pip)
      File.write(File.join(fake_pip, '__init__.py'), '')
      File.write(File.join(fake_pip, '__main__.py'), "import sys\nif sys.argv[1:] == ['cache', 'dir']: print(#{cache.inspect})\n")
    end

    def cache_file(data)
      key = OpenSSL::Digest::SHA224.hexdigest(url)
      path = File.join(cache, 'http-v2', *key[0, 5].chars, "#{key}.body")
      FileUtils.mkdir_p(File.dirname(path))
      File.binwrite(path, data)
    end

    it 'takes a file with the correct hash from it, without a request' do
      cache_file(content)
      expect(fetch(entry(url, hash: sha256), python: venv_python)).to include('ok' => true, 'cached' => [name], 'downloaded' => [])
      expect(File.binread(stored)).to eq(content)
      expect(File.stat(stored).mode & 0o777).to eq(0o644)
      expect(requests).to be_empty
    end

    it 'downloads the file when the cached one is damaged' do
      cache_file(content[0, 1000])
      expect(fetch(entry(url, hash: sha256), python: venv_python)).to include('ok' => true, 'downloaded' => [name])
    end

    it 'does not use a cached file when the index gives no hash: it can be an old one' do
      cache_file(content)
      expect(fetch(entry(url), python: venv_python)).to include('ok' => true, 'downloaded' => [name], 'cached' => [])
    end
  end

  it 'starts the file again when the server does not support Range' do
    control('cut' => { name => [100_000] }, 'no_range' => true)
    expect(fetch(entry(url, hash: sha256))).to include('ok' => true, 'downloaded' => [name])
    expect(File.binread(stored)).to eq(content)
  end

  it 'never stores a file with a wrong sha256' do
    result = fetch(entry(url, hash: 'a' * 64))
    expect(result['ok']).to be false
    expect(result['errors'].first).to match(%r{sha256 mismatch})
    expect(File.exist?(stored)).to be false
    expect(part_files).to be_empty
    expect(requests.size).to eq(3)
  end

  it 'drops a part file that is not from this file, and downloads again' do
    FileUtils.mkdir_p(incoming)
    File.write(File.join(incoming, "#{sha256}.part"), 'x' * 1000)
    expect(fetch(entry(url, hash: sha256))).to include('ok' => true, 'downloaded' => [name])
    expect(requests).to eq([[name, 'bytes=1000-'], [name, nil]])
    expect(File.binread(stored)).to eq(content)
  end

  it 'treats a part file that is complete already as the file (HTTP 416)' do
    FileUtils.mkdir_p(incoming)
    FileUtils.cp(File.join(served, name), File.join(incoming, "#{sha256}.part"))
    expect(fetch(entry(url, hash: sha256))).to include('ok' => true, 'downloaded' => [name])
    expect(File.binread(stored)).to eq(content)
  end

  context 'when the index gives no hash' do
    it 'stores an archive that reads to its end with correct checksums' do
      expect(fetch(entry(url))).to include('ok' => true, 'downloaded' => [name])
      expect(File.binread(stored)).to eq(content)
    end

    it 'does not store a truncated archive' do
      File.binwrite(File.join(served, name), content[0, 200_000])
      result = fetch(entry(url))
      expect(result['ok']).to be false
      expect(result['errors'].first).to match(%r{not a complete archive})
      expect(File.exist?(stored)).to be false
    end

    it 'does not store an archive with a damaged member' do
      damaged = content.dup
      damaged[150_000] = (damaged.getbyte(150_000) ^ 0xff).chr
      File.binwrite(File.join(served, name), damaged)
      result = fetch(entry(url))
      expect(result['errors'].first).to match(%r{bad checksum|not a complete archive})
      expect(File.exist?(stored)).to be false
    end
  end

  it 'fails at once on HTTP 404, with one request' do
    result = fetch(entry(url('gone-1.0-py3-none-any.whl'), hash: sha256))
    expect(result['errors']).to eq(['gone-1.0-py3-none-any.whl: HTTP 404'])
    expect(requests.size).to eq(1)
  end

  it 'tries again on HTTP 503' do
    control('status' => { name => 503 })
    expect(fetch(entry(url, hash: sha256))['ok']).to be false
    expect(requests.size).to eq(3)
  end

  it 'stores the other files when one file fails' do
    result = fetch(entry(url('gone-1.0-py3-none-any.whl')), entry(url, hash: sha256))
    expect(result).to include('ok' => false, 'exitstatus' => 1, 'downloaded' => [name])
    expect(File.exist?(stored)).to be true
  end

  it 'does not wait again for each file when the network is down' do
    names = Array.new(4) { |i| "p#{i}-1.0-py3-none-any.whl" }
    control('status' => names.map { |n| [n, 503] }.to_h)
    result = fetch(*names.map { |n| entry(url(n), hash: sha256) }, entry(url, hash: sha256), attempts: 5)
    expect(result['errors'].size).to eq(4)
    expect(result['downloaded']).to eq([name])
    expect(names.map { |n| requests.count { |r| r.first == n } }).to eq([5, 2, 2, 2])
  end

  it 'copies a file from a local directory' do
    expect(fetch(entry("file://#{File.join(served, name)}", hash: sha256))).to include('ok' => true, 'downloaded' => [name])
    expect(File.binread(stored)).to eq(content)
  end

  it 'accepts a file that pip found in wheel_dir itself' do
    FileUtils.cp(File.join(served, name), stored)
    expect(fetch(entry("file://#{stored}", hash: sha256))).to include('ok' => true, 'present' => [name])
  end

  it 'removes a damaged file that pip found in wheel_dir, and fails' do
    File.binwrite(stored, content[0, 1000])
    result = fetch(entry("file://#{stored}", hash: Digest::SHA256.hexdigest(content[0, 1000])))
    expect(result['errors'].first).to match(%r{damaged file removed from wheel_dir})
    expect(File.exist?(stored)).to be false
  end

  it 'does not write outside wheel_dir for a name with a path' do
    result = fetch(entry(url('..%2Fevil.whl'), hash: sha256), entry(url('.hidden.whl'), hash: sha256))
    expect(result['errors'].size).to eq(2)
    expect(result['errors']).to all(match(%r{not a file that can be stored}))
    expect(Dir.children(tmpdir).sort).to eq(['report.json', 'served', 'whls'])
    expect(requests).to be_empty
  end

  it 'skips an entry that is a directory' do
    result = fetch({ 'download_info' => { 'url' => 'file:///src/project', 'dir_info' => {} } })
    expect(result).to include('ok' => true, 'skipped' => ['file:///src/project'])
  end

  it 'removes part files that are older than 7 days, and keeps newer ones' do
    FileUtils.mkdir_p(incoming)
    old = File.join(incoming, 'old.part')
    recent = File.join(incoming, 'recent.part')
    [old, recent].each { |f| File.write(f, 'x') }
    File.utime(Time.now - (8 * 86_400), Time.now - (8 * 86_400), old)
    fetch
    expect(part_files).to eq(['recent.part'])
  end

  it 'names the source archives, which need a build' do
    code = 'import sys,tarfile; tarfile.open(sys.argv[1],"w:gz").close()'
    raise 'cannot make an archive' unless system(python3, '-c', code, File.join(served, 'src-1.0.tar.gz'))
    result = fetch(entry(url('src-1.0.tar.gz')), entry(url, hash: sha256))
    expect(result).to include('ok' => true, 'sources' => ['src-1.0.tar.gz'])
    expect(fetch(entry(url('src-1.0.tar.gz')))).to include('present' => ['src-1.0.tar.gz'], 'sources' => ['src-1.0.tar.gz'])
  end

  # pip removes the login from the URLs in the report
  describe 'login of the index' do
    let(:basic) { ->(login) { "Basic #{[login].pack('m0')}" } }

    # The Authorization headers that the server received, as [host, header]
    def logins
      JSON.parse(Net::HTTP.get(URI(url('auth')))).map { |host, _name, login| [host, login] }
    end

    def index(login, path = '', host: '127.0.0.1')
      "http://#{login}@#{host}:#{port}/#{path}"
    end

    before(:each) { control('auth' => { name => basic.call('user:p@ss') }) }

    it 'uses the login of a package source in pip_args' do
      expect(fetch(entry(url, hash: sha256), sources: [index('user:p%40ss')])).to include('ok' => true, 'downloaded' => [name])
    end

    it 'sends the login also when a download continues' do
      control('auth' => { name => basic.call('user:p@ss') }, 'cut' => { name => [100_000] })
      expect(fetch(entry(url, hash: sha256), sources: [index('user:p%40ss')])).to include('ok' => true)
      expect(requests).to eq([[name, nil], [name, 'bytes=100000-']])
    end

    it 'uses the login of .netrc' do
      netrc = File.join(tmpdir, 'netrc')
      File.write(netrc, "machine 127.0.0.1\nlogin user\npassword p@ss\n")
      expect(fetch(entry(url, hash: sha256), env: { 'NETRC' => netrc })).to include('ok' => true)
    end

    it 'ignores a .netrc that it cannot read, as pip does' do
      netrc = File.join(tmpdir, 'netrc')
      File.write(netrc, "machine\n???")
      expect(fetch(entry(url, hash: sha256), env: { 'NETRC' => netrc })['errors'].first).to match(%r{HTTP 401})
    end

    it 'uses the login of an index in the pip configuration' do
      venv = File.join(tmpdir, 'venv')
      raise 'cannot make a venv' unless system(python3, '-m', 'venv', '--without-pip', venv)
      fake_pip = File.join(Dir.glob(File.join(venv, 'lib', 'python*', 'site-packages')).first, 'pip')
      FileUtils.mkdir_p(fake_pip)
      File.write(File.join(fake_pip, '__init__.py'), '')
      File.write(File.join(fake_pip, '__main__.py'), <<~PYTHON)
        import sys
        assert sys.argv[1:] == ['config', 'list']
        print("global.timeout='60'")
        print("global.extra-index-url=" + repr("https://other.example/simple\\n#{index('user:p%40ss')}"))
        print("not a setting")
      PYTHON
      expect(fetch(entry(url, hash: sha256), python: File.join(venv, 'bin', 'python'))).to include('ok' => true)
    end

    it 'fails with a clear message and one request when there is no login' do
      result = fetch(entry(url, hash: sha256))
      expect(result['errors']).to eq(["#{name}: HTTP 401: the server refused the login, or needs one (index URL or .netrc)"])
      expect(requests.size).to eq(1)
    end

    it 'never prints a login' do
      result = fetch(entry(url, hash: sha256), sources: [index('user:wrong')])
      expect(result['ok']).to be false
      expect(result.to_s).not_to match(%r{wrong|#{Regexp.escape(basic.call('user:wrong'))}})
    end

    it 'takes the login with the longest common path when one server has more than one' do
      FileUtils.mkdir_p(File.join(served, 'b'))
      FileUtils.cp(File.join(served, name), File.join(served, 'b', name))
      sources = [index('a:1', 'a/'), index('b:2', 'b/'), index('c:3', 'c/')]
      expect(fetch(entry(url("b/#{name}"), hash: sha256), sources: sources)).to include('ok' => true)
      expect(logins).to eq([['127.0.0.1', basic.call('b:2')]])
    end

    it 'does not send a login to another host, port or scheme' do
      other = ["http://user:p%40ss@localhost:#{port}/", 'http://user:p%40ss@127.0.0.1:1/', "https://user:p%40ss@127.0.0.1:#{port}/"]
      expect(fetch(entry(url, hash: sha256), sources: other)['ok']).to be false
      expect(logins).to eq([['127.0.0.1', nil]])
    end

    it 'does not send a login to the target of a redirect to another host' do
      control('redirect' => { 'moved.whl' => "http://localhost:#{port}/#{name}" })
      expect(fetch(entry(url('moved.whl'), hash: sha256), sources: [index('user:p%40ss')])).to include('ok' => true)
      expect(logins).to eq([['127.0.0.1', basic.call('user:p@ss')], ['localhost', nil]])
    end

    it 'sends the login again after a redirect on the same host' do
      control('redirect' => { 'moved.whl' => url }, 'auth' => { name => basic.call('user:p@ss') })
      expect(fetch(entry(url('moved.whl'), hash: sha256), sources: [index('user:p%40ss')])).to include('ok' => true)
    end
  end

  # A venv starts with the pip of python, which can be too old to resolve on a bad link
  describe '--pip: the newest pip for this python' do
    let(:python_minor) { Open3.capture2(python3, '-c', 'import sys; print("%d.%d" % sys.version_info[:2])').first.strip }

    def pip_file(version)
      "pip-#{version}-py3-none-any.whl"
    end

    # links: {version => attributes}; the hash is correct for each file
    def index_page(links, dir: 'simple')
      FileUtils.mkdir_p(File.join(served, dir, 'pip'))
      anchors = links.map do |version, attributes|
        file = File.join(served, pip_file(version))
        make_wheel(file) unless File.exist?(file)
        "<a href=\"/#{pip_file(version)}#sha256=#{Digest::SHA256.file(file).hexdigest}\" #{attributes}>pip</a>"
      end
      File.write(File.join(served, dir, 'pip', 'index.html'), "<html><a href=\"/pip-99.0.tar.gz\">sdist</a>#{anchors.join("\n")}</html>")
    end

    def find_pip(args: ['--index-url', url('simple')], **options)
      run_script('--pip', args: args, **options)
    end

    it 'stores the newest version, not the last one in the page' do
      index_page({ '9.0.3' => '', '26.3.1' => '', '26.10' => '', '26.9' => '' })
      expect(find_pip).to include('ok' => true, 'downloaded' => [pip_file('26.10')])
      expect(find_pip).to include('ok' => true, 'present' => [pip_file('26.10')], 'downloaded' => [])
    end

    it 'ignores a version that is yanked, or is not for this python' do
      index_page({ '25.3' => 'data-requires-python="&gt;=3.6, !=3.0.*, &lt;4"', '26.0' => 'data-requires-python="&gt;=3.99"', '26.1' => 'data-yanked="bad"',
                 '26.2' => "data-requires-python=\"!=#{python_minor}.*\"", '26.3' => 'data-requires-python="something new"', '26.4' => 'data-requires-python="&lt;3.6"' })
      expect(find_pip).to include('ok' => true, 'downloaded' => [pip_file('25.3')])
    end

    it 'uses all indexes, and an index without pip is no problem' do
      index_page({ '25.3' => '' }, dir: 'one')
      index_page({ '26.0' => '' }, dir: 'two')
      args = ['--index-url', url('one/'), "--extra-index-url=#{url('two')}", '--extra-index-url', url('none'), '--extra-index-url', 'file:///srv/x', '-f', url('links')]
      expect(find_pip(args: args)).to include('ok' => true, 'downloaded' => [pip_file('26.0')])
      expect(requests.map(&:first)).to eq(['one/pip/', 'two/pip/', 'none/pip/', pip_file('26.0')])
    end

    it 'stores nothing, without an error, when no index has pip' do
      expect(find_pip).to include('ok' => true, 'downloaded' => [], 'present' => [])
    end

    it 'fails when the index does not answer' do
      control('status' => { 'simple/pip/' => 503 })
      result = find_pip
      expect(result['ok']).to be false
      expect(result['errors']).to eq(['pip: 127.0.0.1: HTTPError: HTTP Error 503: Service Unavailable'])
      expect(requests.size).to eq(3)
    end

    it 'continues a download that the connection cut, also at the next run' do
      index_page({ '26.0' => '' })
      control('cut' => { pip_file('26.0') => [1000] * 3 })
      expect(find_pip['ok']).to be false
      expect(find_pip).to include('ok' => true, 'downloaded' => [pip_file('26.0')])
      expect(requests.map(&:last).compact).to eq(['bytes=1000-', 'bytes=2000-', 'bytes=3000-'])
    end

    it 'reads the index page again when the connection cut it' do
      index_page({ '26.0' => '' })
      control('cut' => { 'simple/pip/' => [20] })
      expect(find_pip).to include('ok' => true)
    end

    it 'sends the login of the index' do
      index_page({ '26.0' => '' })
      login = "Basic #{['u:p'].pack('m0')}"
      control('auth' => { 'simple/pip/' => login, pip_file('26.0') => login })
      expect(find_pip(args: ['-i', "http://u:p@127.0.0.1:#{port}/simple/"])).to include('ok' => true, 'downloaded' => [pip_file('26.0')])
    end
  end

  # Random runs against a server that cuts, refuses and hangs; some runs get a SIGKILL. The
  # model is the number of bytes that must be on the disk. MODEL_WALKS and MODEL_SEED as in
  # model_spec.rb.
  describe 'model: random runs on a bad link' do
    let(:labels) { Hash.new(0) }

    # The served file changes in a walk, so these cannot be a memoized `let`
    def content
      File.binread(File.join(served, name))
    end

    def sha256
      Digest::SHA256.hexdigest(content)
    end

    def check(property, value, detail)
      raise "#{property}: #{detail}" unless value
    end

    # Start a fetch, wait until the bytes are in the part file, then kill it
    def fetch_and_kill(bytes)
      File.write(report, JSON.generate('install' => [entry(url, hash: sha256)]))
      part = File.join(incoming, "#{sha256}.part")
      _in, out, thread = Open3.popen2(python3, '-I', '-c', script, wheel_dir, report, '', '3', '0')
      Timeout.timeout(20) { Thread.pass until File.exist?(part) && File.size(part) == bytes }
      Process.kill(:KILL, thread.pid)
      thread.value
      out.close
    end

    def walk(random, steps)
      have = 0 # bytes in the part file of the current content
      done = false # is the current content in wheel_dir?
      on_disk = nil # what must be in wheel_dir: a complete file, also of an older content
      steps.times do
        size = File.size(File.join(served, name))
        step = [:good, :cut, :cut, :kill, :kill, :refused, :no_range, :new_content, :damage][random.rand(9)]
        labels[step] += 1
        case step
        when :new_content
          make_wheel(File.join(served, name))
          have = 0
          done = false
          next
        when :damage
          next unless done
          File.truncate(stored, random.rand(size))
          on_disk = File.binread(stored)
          done = false
          have = 0
          next
        end

        cuts = (step == :cut) ? Array.new(3) { random.rand(1..90_000) } : []
        hang = random.rand(1..60_000) if step == :kill
        control('cut' => { name => cuts }, 'no_range' => step == :no_range, 'status' => (step == :refused) ? { name => 503 } : {},
                'hang' => hang ? { name => hang } : {})
        if step == :kill && !done && have + hang < size
          fetch_and_kill(have + hang)
          offsets = [have]
          have += hang
          labels[:killed] += 1
        else
          control('hang' => {}) if step == :kill
          result = fetch(entry(url, hash: sha256))
          # The model: each cut adds its bytes; 3 requests without 64 KiB of progress stop the run
          offsets = done ? [] : [have]
          left = 3
          high = have
          stopped = false
          cuts.each do |bytes|
            break if done || have + bytes >= size
            have += bytes
            if have - high >= 65_536
              left = 3
              high = have
            else
              left -= 1
            end
            break stopped = true if left.zero?
            offsets << have
          end
          expected = done || !(stopped || step == :refused)
          check('RESULT', result['ok'] == expected, "#{step} #{cuts} have #{have}: #{result}")
          offsets *= 3 if step == :refused && !done
          labels[(expected ? :stored : :gave_up)] += 1 unless done
          done = expected
          have = 0 if done
          on_disk = content if done
        end
        ranges = requests.map { |_, r| r ? r[%r{\d+}].to_i : 0 }
        check('ONCE: each request continues at the end of the part file', ranges == offsets, "#{step}: requested #{ranges}, expected #{offsets}")
        check('ALL_OR_NONE: a file in wheel_dir changes only to a complete one', (File.exist?(stored) ? File.binread(stored) : nil) == on_disk, step)
        size_on_disk = part_files.sum { |f| (f == "#{sha256}.part") ? File.size(File.join(incoming, f)) : 0 }
        check('KEPT: no byte is lost', size_on_disk == have, "#{step}: #{size_on_disk} on the disk, expected #{have}")
      end
    end

    it 'keeps each byte, and stores only complete files' do
      seed = Integer(ENV.fetch('MODEL_SEED', '1'))
      count = Integer(ENV.fetch('MODEL_WALKS', '8'))
      count.times do |i|
        FileUtils.rm_rf(wheel_dir)
        FileUtils.mkdir_p(wheel_dir)
        make_wheel(File.join(served, name))
        begin
          walk(Random.new(seed + i), 8)
        rescue RuntimeError => e
          raise "MODEL_SEED=#{seed + i} MODEL_WALKS=1: #{e.message}"
        end
      end
      puts "    #{count} walks from seed #{seed}: #{labels}" if ENV['MODEL_WALKS']
      expect(labels.keys).to include(:good, :cut, :killed, :refused, :no_range, :new_content, :damage, :stored, :gave_up) if count >= 8
    end
  end

  it 'fails closed when the report cannot be read' do
    File.write(report, '{"install": [')
    out, _err, status = Open3.capture3(python3, '-I', '-c', script, wheel_dir, report)
    expect(JSON.parse(out)['ok']).to be false
    expect(status.exitstatus).to eq(1)
  end
end
