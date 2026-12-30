# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'net/http'
require 'digest'
require 'openssl'
require 'timeout'
require 'support/python_shims'

# Runs the provider's inline FETCH_SCRIPT with a real python3 against a local HTTP
# server that can cut connections, refuse Range requests and answer with an error.
describe 'python_venv pip provider FETCH_SCRIPT' do
  # POST /control sets {"cut": {name: [bytes, ...]}, "no_range": bool, "status": {name: code}};
  # each request for a file uses the next "cut" value: send that many bytes, then close.
  # GET /log returns the requests for files as [name, range header].
  # "auth": {name: header} answers 401 for another Authorization header, "redirect":
  # {name: URL} answers 302. GET /auth returns [host header, name, Authorization header].
  # "hang": {name: bytes} sends that many bytes, then nothing until the client is gone.
  # "wrong_range": the range in an answer starts at 0. "no_length": no Content-Length.
  # "gzip": compress the index pages. With a second argument (a PEM file) it uses HTTPS.
  server_script = <<-'PYTHON'
import gzip, http.server, json, os, ssl, sys

root = sys.argv[1]
control = {'cut': {}, 'no_range': False, 'status': {}, 'auth': {}, 'redirect': {}, 'hang': {},
           'wrong_range': False, 'no_length': False, 'gzip': False}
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
        if control['gzip'] and self.headers.get('Accept-Encoding') == 'gzip':
            return self.reply(200, gzip.compress(data), {'Content-Encoding': 'gzip'})
        if control['no_length']:
            self.send_response(200)
            self.end_headers()
            self.wfile.write(data)
            self.close_connection = True
            return
        if rng and not control['no_range']:
            start = int(rng[len('bytes='):].rstrip('-'))
            if start >= len(data):
                return self.reply(416, b'', {'Content-Range': 'bytes */%d' % len(data)})
            first = 0 if control['wrong_range'] else start
            code, headers = 206, {'Content-Range': 'bytes %d-%d/%d' % (first, len(data) - 1, len(data))}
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
if len(sys.argv) > 2:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[2])
    server.socket = context.wrap_socket(server.socket, server_side=True)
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
    defaults = { 'cut' => {}, 'no_range' => false, 'status' => {}, 'auth' => {}, 'redirect' => {}, 'hang' => {},
                 'wrong_range' => false, 'no_length' => false, 'gzip' => false }
    Net::HTTP.post(URI(url('control')), JSON.generate(defaults.merge(settings)))
  end

  def requests
    JSON.parse(Net::HTTP.get(URI(url('log'))))
  end

  def entry(link, hash: nil)
    { 'download_info' => { 'url' => link, 'archive_info' => hash ? { 'hash' => "sha256=#{hash}", 'hashes' => { 'sha256' => hash } } : {} } }
  end

  # Run with 3 attempts and no backoff
  def fetch(*entries, sources: [], **options)
    File.write(report, JSON.generate('install' => entries))
    run_script(report, args: sources.flat_map { |s| ['--extra-index-url', s] }, **options)
  end

  # args: the package source options in pip_args. attempts: nil uses the default values of
  # the script. shim: Python code that runs before the script.
  def run_script(report_or_pip, attempts: 3, args: [], env: {}, python: python3, cafile: '', shim: '')
    env = { 'PYTHON_VENV_SOURCES' => JSON.generate(args) }.merge(env)
    limits = attempts ? [attempts.to_s, '0'] : []
    out, err, status = Open3.capture3(env, python, '-I', '-c', shim + script, wheel_dir, report_or_pip, cafile, *limits)
    JSON.parse(out).merge('exitstatus' => status.exitstatus, 'stderr' => err)
  end

  # The value of a Python expression that uses the functions of the script
  def python_value(expression, env: {})
    code = "#{script.partition("\ntry:\n    result = main()").first}\nprint(json.dumps(#{expression}))"
    out, err, status = Open3.capture3(env, python3, '-I', '-c', code)
    raise err unless status.success?
    JSON.parse(out)
  end

  # Runs the block with a shim that records each sleep; returns the seconds
  def sleeps
    trace = File.join(tmpdir, 'trace')
    yield PythonShims.sleep(trace)
    PythonShims.calls(trace).flatten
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

  it 'waits longer after each request without progress, and gives up after 10 of them' do
    control('status' => { name => 503 })
    expect(sleeps { |shim| fetch(entry(url, hash: sha256), attempts: nil, shim: shim) }).to eq([1, 2, 4, 8, 16, 30, 30, 30, 30])
    expect(requests.size).to eq(10)
  end

  it 'does not wait after a request that got 64 KiB, and then starts again with short waits' do
    control('cut' => { name => [10, 10, 65_536, 65_535, 1] })
    expect(sleeps { |shim| fetch(entry(url, hash: sha256), attempts: nil, shim: shim) }).to eq([1, 2, 1])
    expect(File.binread(stored)).to eq(content)
  end

  it 'stops after MAX_REQUESTS also when each request makes progress' do
    limited = script.sub('MAX_REQUESTS = 500', 'MAX_REQUESTS = 4')
    expect(limited).not_to eq(script)
    allow(self).to receive(:script).and_return(limited)
    control('cut' => { name => [70_000] * 4 })
    result = fetch(entry(url, hash: sha256))
    expect(result['errors'].first).to match(%r{gave up after 4 requests, the last 0 without progress .*280000 bytes are kept})
    expect(requests.size).to eq(4)
  end

  it 'does not add bytes from another position to the part file' do
    control('cut' => { name => [100_000] }, 'wrong_range' => true)
    expect(fetch(entry(url, hash: sha256))['errors'].first).to match(%r{unexpected Content-Range 'bytes 0-.*100000 bytes are kept})
    control({})
    expect(fetch(entry(url, hash: sha256))).to include('ok' => true)
    expect(requests).to eq([[name, 'bytes=100000-']])
  end

  it 'continues also when only the last byte is missing' do
    control('cut' => { name => [content.bytesize - 1] })
    expect(fetch(entry(url, hash: sha256))['ok']).to be true
    expect(requests).to eq([[name, nil], [name, "bytes=#{content.bytesize - 1}-"]])
  end

  it 'makes a file that all users can read, also with a strict umask' do
    fetch(entry(url, hash: sha256), shim: "import os\nos.umask(0o077)\n")
    expect(File.stat(stored).mode & 0o777).to eq(0o644)
  end

  it 'accepts an answer without Content-Length' do
    control('no_length' => true)
    expect(fetch(entry(url, hash: sha256))).to include('ok' => true, 'downloaded' => [name])
  end

  it 'writes a file to the disk before it gets its name, and then the directory' do
    trace = File.join(tmpdir, 'trace')
    control('cut' => { name => [100_000] })
    expect(fetch(entry(url, hash: sha256), shim: PythonShims.disk(trace))['ok']).to be true
    part = File.join(incoming, "#{sha256}.part")
    calls = PythonShims.calls(trace)
    expect(calls.take(3)).to eq([['fsync', part, 100_000], ['fsync', part, content.bytesize], ['replace', part, content.bytesize, stored]])
    expect(calls.drop(3).map { |c| c.take(2) }).to eq([['fsync', wheel_dir]])
  end

  it 'keeps the part file when a page of a proxy comes in place of the file' do
    control('cut' => { name => [100_000, 10, 10, 10] })
    fetch(entry(url, hash: sha256))
    File.write(File.join(served, 'page.html'), '<html>Log in to this network</html>')
    control('redirect' => { name => url('page.html') }, 'no_range' => true)
    expect(fetch(entry(url, hash: sha256))['errors'].first).to match(%r{100030 bytes are kept})
    control({})
    expect(fetch(entry(url, hash: sha256))).to include('ok' => true)
    expect(requests).to eq([[name, 'bytes=100030-']])
  end

  it 'refuses a hash that is a path' do
    expect(fetch(entry(url, hash: '../../x'))['errors'].first).to match(%r{not a hash})
    expect(requests).to be_empty
  end

  # The write that comes after 100 kB fails, as on a full disk
  full_disk = <<~PYTHON
    import errno, os
    _fsync = os.fsync
    def fsync(fd):
        _fsync(fd)
        if os.fstat(fd).st_size >= 100000:
            raise OSError(errno.ENOSPC, 'No space left on device')
    os.fsync = fsync
  PYTHON

  it 'stops on a full disk, deletes the part file, and does not start the next file' do
    make_wheel(File.join(served, 'other-1.0-py3-none-any.whl'))
    result = fetch(entry(url, hash: sha256), entry(url('other-1.0-py3-none-any.whl')), shim: full_disk)
    expect(result).to include('ok' => false, 'exitstatus' => 1)
    expect(result['errors']).to match([%r{\A#{name}: .*No space left on device; the part file is deleted\z}])
    expect(part_files).to be_empty
    expect(requests).to eq([[name, nil]])
  end

  it 'deletes a file that only a killed run can have left' do
    FileUtils.mkdir_p(incoming)
    File.write(File.join(incoming, 'x.new'), 'x')
    fetch(entry(url, hash: sha256))
    expect(part_files).to be_empty
  end

  # Random answers of a server, random files on the disk, random index pages and reports: see
  # spec/support/fetch_fuzz.py. MODEL_WALKS and MODEL_SEED as in model_spec.rb.
  it 'fuzz: stores only correct files, only in wheel_dir, and loses no correct byte' do
    File.write(File.join(tmpdir, 'script.py'), script)
    seed = ENV.fetch('MODEL_SEED', '1').to_i
    count = ENV.fetch('MODEL_WALKS', '60').to_i * 4
    fuzz = File.expand_path('../../../../support/fetch_fuzz.py', __dir__)
    runs = Array.new(3) do |n|
      Thread.new { Open3.capture2e(python3, '-I', fuzz, File.join(tmpdir, 'script.py'), (seed + (n * count)).to_s, count.to_s).first }
    end
    results = runs.map { |t| JSON.parse(t.value) }
    expect(results.flat_map { |r| r['violations'] }).to eq([])

    labels = results.map { |r| r['labels'] }.reduce { |a, b| a.merge(b) { |_, x, y| x + y } }
    puts "    #{labels.sort_by { |_, n| -n }.map { |l| l.join(' ') }.join(', ')}"
    expect(labels.keys).to include('downloaded', 'present', 'failed', 'fatal gave', 'fatal HTTP', 'page with pip', 'page fatal', 'report',
                                   *['good', 'no_range', 'cut', 'cut_chunked', 'reset', 'hang', 'short_range', '503', 'close', 'garbage', 'wrong_range',
                                     'bad_length', 'empty', 'html', 'redirect'].map { |a| "answer #{a}" })
  end

  describe 'HTTPS' do
    let(:pem) { File.join(tmpdir, 'server.pem') }
    let(:tls_server) { Open3.popen2(python3, '-c', server_script, served, pem) }
    let(:tls_url) { "https://127.0.0.1:#{Timeout.timeout(10) { tls_server[1].gets.to_i }}/#{name}" }

    before(:each) do
      key = OpenSSL::PKey::RSA.new(2048)
      cert = OpenSSL::X509::Certificate.new
      cert.version = 2
      cert.serial = 1
      cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=test')
      cert.public_key = key.public_key
      cert.not_before = Time.now - 3600
      cert.not_after = Time.now + 3600
      factory = OpenSSL::X509::ExtensionFactory.new(cert, cert)
      [['basicConstraints', 'CA:TRUE', true], ['keyUsage', 'keyCertSign,digitalSignature', true],
       ['subjectKeyIdentifier', 'hash', false], ['subjectAltName', 'IP:127.0.0.1', false]].each do |args|
        cert.add_extension(factory.create_extension(*args))
      end
      cert.sign(key, OpenSSL::Digest.new('SHA256'))
      File.write(pem, key.to_pem + cert.to_pem)
    end

    after(:each) do
      stdin, stdout, thread = tls_server
      Process.kill('KILL', thread.pid)
      thread.join(10)
      stdin.close
      stdout.close
    end

    it 'trusts the given CA file' do
      expect(fetch(entry(tls_url, hash: sha256), cafile: pem)).to include('ok' => true, 'downloaded' => [name])
    end

    it 'does not get a file from a server that it does not trust' do
      result = nil
      # Without a wait: another request does not make the certificate correct
      expect(sleeps { |shim| result = fetch(entry(tls_url, hash: sha256), attempts: nil, shim: shim) }).to eq([])
      expect(result['errors'].first).to match(%r{certificate verify failed.*set --cert in pip_args}i)
      expect(File.exist?(stored)).to be false
    end

    it 'does not read an index page again when it does not trust the server' do
      result = nil
      expect(sleeps { |shim| result = run_script('--pip', args: ['-i', tls_url], attempts: nil, shim: shim) }).to eq([])
      expect(result['refused']).to be true
      expect(result['errors'].first).to match(%r{certificate verify failed.*set --cert in pip_args}i)
    end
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

    it 'writes the copy to the disk before it gets its name' do
      cache_file(content)
      trace = File.join(tmpdir, 'trace')
      fetch(entry(url, hash: sha256), python: venv_python, shim: PythonShims.disk(trace))
      expect(PythonShims.calls(trace).map { |c| [c[0], File.basename(c[1])] }).to eq([['fsync', "#{sha256}.part"], ['replace', "#{sha256}.part"], ['fsync', 'whls']])
    end

    it 'takes the file from it also when a part of the file is there' do
      FileUtils.mkdir_p(incoming)
      File.write(File.join(incoming, "#{sha256}.part"), content[0, 1000])
      cache_file(content)
      expect(fetch(entry(url, hash: sha256), python: venv_python)).to include('ok' => true, 'cached' => [name])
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

    it 'continues its download' do
      control('cut' => { name => [100_000] })
      expect(fetch(entry(url))).to include('ok' => true, 'downloaded' => [name])
      expect(requests).to eq([[name, nil], [name, 'bytes=100000-']])
    end

    { 'zip' => nil, 'tar.gz' => 'w:gz', 'tgz' => 'w:gz', 'tar.bz2' => 'w:bz2' }.each do |suffix, mode|
      it "stores a complete .#{suffix}, and not a truncated or damaged one" do
        archive = "src-1.0.#{suffix}"
        path = File.join(served, archive)
        code = 'import io,os,sys,tarfile; t=tarfile.open(sys.argv[1],sys.argv[2]); i=tarfile.TarInfo("a"); i.size=3000000; t.addfile(i,io.BytesIO(os.urandom(i.size))); t.close()'
        mode ? system(python3, '-c', code, path, mode) : make_wheel(path)
        good = File.binread(path)
        expect(fetch(entry(url(archive)))).to include('ok' => true, 'downloaded' => [archive])
        File.delete(stored(archive))
        middle = good.bytesize / 2
        damaged = good.dup.tap { |s| s.setbyte(middle, s.getbyte(middle) ^ 1) }
        [good[0...-100_000], damaged].each do |bad|
          File.binwrite(path, bad)
          expect(fetch(entry(url(archive)))['errors'].first).to match(%r{not a complete archive|bad checksum})
          expect(File.exist?(stored(archive))).to be false
        end
      end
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

  { 3 => [408, 429, 500, 503], 1 => [400, 403, 407, 409, 410, 416, 428, 430, 499] }.each do |count, codes|
    it "makes #{count} of 3 requests on HTTP #{codes.join(', ')}" do
      codes.each do |code|
        control('status' => { name => code })
        expect(fetch(entry(url, hash: sha256))['errors'].first).to match(%r{HTTP (Error )?#{code}})
        expect([code, requests.size]).to eq([code, count])
      end
    end
  end

  it 'stores the other files after an error that it does not expect' do
    other = 'other-1.0-py3-none-any.whl'
    FileUtils.mkdir_p(stored(other))
    make_wheel(File.join(served, other))
    result = fetch(entry(url(other)), entry(url, hash: sha256))
    expect(result).to include('ok' => false, 'downloaded' => [name])
    expect(result['errors'].first).to match(%r{\A#{other}: })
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

  it 'copies a local file from its start when there is a part file' do
    FileUtils.mkdir_p(incoming)
    File.write(File.join(incoming, "#{sha256}.part"), content[0, 1000])
    expect(fetch(entry("file://#{File.join(served, name)}", hash: sha256))).to include('ok' => true)
    expect(File.binread(stored)).to eq(content)
  end

  it 'fails when a file that pip found in wheel_dir is not there now' do
    expect(fetch(entry("file://#{stored}", hash: sha256))['errors']).to eq(["#{name}: file is missing"])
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
    bad = [url('..%2Fevil.whl'), url('a%2Fevil.whl'), url('a%5Cevil.whl'), url('.hidden.whl'), url('dir/'), 'ftp://127.0.0.1/a.whl']
    result = fetch(*bad.map { |link| entry(link, hash: sha256) })
    expect(result['errors'].size).to eq(bad.size)
    expect(result['errors']).to all(match(%r{not a file that can be stored}))
    expect(Dir.children(tmpdir).sort).to eq(['report.json', 'served', 'whls'])
    expect(requests).to be_empty
  end

  it 'skips an entry that is a directory' do
    result = fetch({ 'download_info' => { 'url' => 'file:///src/project', 'dir_info' => {} } })
    expect(result).to include('ok' => true, 'skipped' => ['file:///src/project'])
  end

  it 'removes part files that are older than 7 days, and no other file' do
    FileUtils.mkdir_p(incoming)
    { 'old.part' => 1, 'recent.part' => -1, 'old.other' => 1 }.each do |file, hours|
      File.write(File.join(incoming, file), 'x')
      time = Time.now - (7 * 86_400) - (hours * 3600)
      File.utime(time, time, File.join(incoming, file))
    end
    fetch
    expect(part_files.sort).to eq(['old.other', 'recent.part'])
  end

  describe 'the hash in the report' do
    let(:md5) { Digest::MD5.hexdigest(content) }

    def with_hashes(archive_info)
      { 'download_info' => { 'url' => url, 'archive_info' => archive_info } }
    end

    it 'can be in the old form, `hash`' do
      expect(fetch(with_hashes('hash' => "sha256=#{'a' * 64}"))['errors'].first).to match(%r{sha256 mismatch})
      expect(fetch(with_hashes('hash' => "sha256=#{sha256}"))['ok']).to be true
    end

    it 'can use another algorithm than sha256' do
      expect(fetch(with_hashes('hashes' => { 'md5' => 'a' * 32 }))['errors'].first).to match(%r{md5 mismatch})
      expect(fetch(with_hashes('hashes' => { 'md5' => md5 }))['ok']).to be true
    end

    it 'is sha256 when there is more than one' do
      expect(fetch(with_hashes('hashes' => { 'md5' => md5, 'sha256' => 'a' * 64 }))['errors'].first).to match(%r{sha256 mismatch})
      expect(fetch(with_hashes('hashes' => { 'md5' => 'a' * 32, 'sha256' => sha256 }))['ok']).to be true
    end

    it 'is not used when this python does not know the algorithm: the archive is checked' do
      expect(fetch(with_hashes('hashes' => { 'new-algorithm' => 'a' }))['ok']).to be true
    end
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

    it 'uses only the file in NETRC when this variable is set, as pip does' do
      File.write(File.join(tmpdir, '.netrc'), "machine 127.0.0.1\nlogin user\npassword p@ss\n", perm: 0o600)
      expect(fetch(entry(url, hash: sha256), env: { 'HOME' => tmpdir, 'NETRC' => File.join(tmpdir, 'none') })['errors'].first).to match(%r{HTTP 401})
      expect(fetch(entry(url, hash: sha256), env: { 'HOME' => tmpdir, 'NETRC' => nil })).to include('ok' => true)
    end

    it 'uses the default port of the scheme' do
      logins = "index_logins(['http://a:1@h/', 'https://b:2@h/', 'http://c:3@h:81/', 'http://h:bad/'])"
      urls = ['http://h:80/x', 'https://h:443/x', 'http://h:81/x', 'http://h:443/x']
      expect(python_value("[index_login(u, #{logins}) for u in #{urls}]")).to eq([['a', '1'], ['b', '2'], ['c', '3'], nil])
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

  describe 'the package sources of pip' do
    it 'are in the order of priority: the last argument is first' do
      args = ['--index-url', 'a', '-i', 'b', '-f', 'c', '--extra-index-url=d=e']
      expect(python_value("parse_pip_args(#{args})")).to eq([['extra-index-url', 'd=e'], ['find-links', 'c'], ['index-url', 'b'], ['index-url', 'a']])
    end

    it 'are in the order of priority: variables, [install], [global]' do
      text = <<~CONFIG
        :env:.index-url='env'
        download.index-url='other command'
        global.find-links='f1\\nf2'
        global.index-url='global'
        global.proxy='http://u:p@proxy'
        install.index-url='install'
        install.extra-index-url=(not a text
      CONFIG
      expected = [['index-url', 'env'], ['index-url', 'install'], ['find-links', 'f1'], ['find-links', 'f2'], ['index-url', 'global']]
      expect(python_value("parse_pip_config(#{text.inspect})")).to eq(expected)
    end

    it 'are only those of pip_args when pip does not start' do
      expect(python_value("setattr(sys, 'executable', '/none') or pip_sources()", env: { 'PYTHON_VENV_SOURCES' => '["-i", "a"]' })).to eq([['index-url', 'a']])
    end
  end

  describe '--source: a wheel that was built from a source archive' do
    # Both arguments: {path => content}
    def problem(source, wheel, type: 'tar.gz')
      archive = File.join(tmpdir, "pkg-1.0.#{type}")
      built = File.join(tmpdir, 'pkg-1.0-py3-none-any.whl')
      code = <<~PYTHON
        import io, json, sys, tarfile, zipfile
        source, wheel = json.loads(sys.argv[3])
        with zipfile.ZipFile(sys.argv[2], 'w') as z:
            [z.writestr(n, c) for n, c in wheel.items()]
        if sys.argv[1].endswith('.zip'):
            with zipfile.ZipFile(sys.argv[1], 'w') as z:
                [z.writestr('pkg-1.0/' + n, c) for n, c in source.items()]
        else:
            with tarfile.open(sys.argv[1], 'w:gz') as t:
                for n, c in source.items():
                    info = tarfile.TarInfo('pkg-1.0/' + n)
                    info.size = len(c)
                    t.addfile(info, io.BytesIO(c.encode()))
      PYTHON
      raise 'no archives' unless system(python3, '-c', code, archive, built, JSON.generate([source, wheel]))
      out, = Open3.capture3({ 'PYTHON_VENV_SOURCES' => '[]' }, python3, '-I', '-c', script, built, "--source=#{archive}", '')
      JSON.parse(out)
    end

    ['tar.gz', 'zip'].each do |type|
      it "finds a file that is empty only in the wheel (#{type})" do
        result = problem({ 'src/pkg/data.py' => 'X = 1', 'setup.py' => 's' }, { 'pkg/data.py' => '' }, type: type)
        expect(result).to include('ok' => false, 'errors' => ['pkg/data.py is empty in the wheel, but not in the source archive'])
      end
    end

    it 'finds an empty script' do
      expect(problem({ 'bin/run' => 'echo' }, { 'pkg-1.0.data/scripts/run' => '' })['errors']).to eq(['pkg-1.0.data/scripts/run is empty in the wheel, but not in the source archive'])
    end

    it 'accepts a file that is empty in the source, or that the build made' do
      expect(problem({ 'pkg/__init__.py' => '', 'pkg/data.py' => 'X = 1' }, { 'pkg/__init__.py' => '', 'pkg/data.py' => 'X = 1', 'pkg/made.py' => '' })).to include('ok' => true, 'errors' => [])
    end

    it 'does not take a file with a similar name or in another directory' do
      expect(problem({ 'mypkg/__init__.py' => 'X = 1', 'pkg/__init__.py' => '' }, { 'pkg/__init__.py' => '' })['ok']).to be true
      expect(problem({ 'other/__init__.py' => 'X = 1' }, { 'pkg/__init__.py' => '' })['ok']).to be true
    end

    it 'finds a wheel that is not complete' do
      File.binwrite(File.join(tmpdir, 'x.whl'), '')
      out, = Open3.capture3({ 'PYTHON_VENV_SOURCES' => '[]' }, python3, '-I', '-c', script, File.join(tmpdir, 'x.whl'), '--source=/none.tar.gz', '')
      expect(JSON.parse(out)).to include('ok' => false, 'errors' => [%r{not a complete archive}])
    end
  end

  describe '--built: the wheels that were built here' do
    it 'names the damaged ones, and changes nothing' do
      make_wheel(File.join(wheel_dir, 'good-1.0-py3-none-any.whl'))
      whole = File.binread(File.join(wheel_dir, 'good-1.0-py3-none-any.whl'))
      File.binwrite(File.join(wheel_dir, 'empty-1.0-py3-none-any.whl'), '')
      File.binwrite(File.join(wheel_dir, 'short-1.0-py3-none-any.whl'), whole[0, whole.size / 2])
      File.binwrite(File.join(wheel_dir, 'zeros-1.0-py3-none-any.whl'), "\0" * whole.size)
      File.write(File.join(wheel_dir, 'notes.txt'), '')
      before = Dir.children(wheel_dir).sort
      expect(run_script('--built')).to include('ok' => true, 'damaged' => ['empty', 'short', 'zeros'].map { |n| "#{n}-1.0-py3-none-any.whl" })
      expect(Dir.children(wheel_dir).sort).to eq(before)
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
      expect(requests.map(&:first)).to contain_exactly('one/pip/', 'two/pip/', 'none/pip/', pip_file('26.0'))
    end

    it 'uses the last --index-url, as pip does' do
      index_page({ '26.1' => '' }, dir: 'one')
      index_page({ '26.0' => '' }, dir: 'two')
      expect(find_pip(args: ['--index-url', url('one'), '--index-url', url('two')])).to include('downloaded' => [pip_file('26.0')])
    end

    it 'stores nothing, without an error, when no index has pip' do
      expect(find_pip).to include('ok' => true, 'downloaded' => [], 'present' => [])
    end

    it 'asks no index when the user turned the indexes off' do
      index_page({ '26.0' => '' })
      expect(find_pip(env: { 'PYTHON_VENV_NO_INDEX' => '1' })).to include('ok' => true, 'downloaded' => [], 'present' => [])
      expect(find_pip(env: { 'PIP_NO_INDEX' => '1' })).to include('ok' => true, 'downloaded' => [], 'present' => [])
      expect(requests).to be_empty
      expect(find_pip).to include('downloaded' => [pip_file('26.0')])
    end

    it 'stores nothing, without an error, when the index has no pip for this python, or is a directory' do
      index_page({ '26.0' => 'data-requires-python="&gt;=3.99"' })
      expect(find_pip).to include('ok' => true, 'downloaded' => [])
      expect(find_pip(args: ['--index-url', 'file:///srv/none'])).to include('ok' => true, 'downloaded' => [])
      expect(requests.size).to eq(1)
    end

    it 'fails when the index does not answer' do
      control('status' => { 'simple/pip/' => 503 })
      result = find_pip
      expect(result['ok']).to be false
      expect(result['errors']).to eq(['pip: 127.0.0.1: HTTPError: HTTP Error 503: Service Unavailable'])
      expect(requests.size).to eq(3)
    end

    it 'waits longer after each failure, gives up after 5 requests, and tries the next index 2 times' do
      control('status' => { 'one/pip/' => 503, 'two/pip/' => 503 })
      args = ['--index-url', url('one'), '--extra-index-url', url('two')]
      expect(sleeps { |shim| find_pip(args: args, attempts: nil, shim: shim) }).to eq([1, 2, 4, 8, 1])
      expect(requests.map(&:first).tally).to eq('one/pip/' => 5, 'two/pip/' => 2)
    end

    { 3 => [408, 429, 500], 1 => [401, 403, 409, 430, 499] }.each do |count, codes|
      it "fails after #{count} requests on HTTP #{codes.join(', ')}" do
        codes.each do |code|
          control('status' => { 'simple/pip/' => code })
          # refused: another run gets the same answer
          expect(find_pip).to include('ok' => false, 'refused' => count == 1)
          expect([code, requests.size]).to eq([code, count])
        end
      end
    end

    it 'is refused only when no index can have another answer at the next run' do
      { [403, 401] => true, [403, 503] => false, [503, 403] => false, [404, 403] => true }.each do |(one, two), refused|
        control('status' => { 'one/pip/' => one, 'two/pip/' => two })
        expect([one, two, find_pip(args: ['--index-url', url('one'), '--extra-index-url', url('two')])['refused']]).to eq([one, two, refused])
      end
    end

    it 'is refused also when the index has the page, but not the file' do
      index_page({ '26.0' => '' })
      control('status' => { pip_file('26.0') => 403 })
      expect(find_pip).to include('ok' => false, 'refused' => true)
      control('status' => { pip_file('26.0') => 503 })
      expect(find_pip).to include('ok' => false, 'refused' => false)
      control({})
      expect(find_pip).to include('ok' => true, 'refused' => false)
    end

    context 'when `pip config list` fails' do
      # Any request to an index fails the spec
      let(:broken) { "import urllib.request\nurllib.request.OpenerDirector.open = lambda *a, **k: 1 / 0\nimport sys\n" }

      { 'cannot start' => '/none', 'gives an error' => '/bin/false' }.each do |name, python|
        it "does not take PyPI as the index, when pip #{name}" do
          result = find_pip(args: [], shim: "#{broken}sys.executable = '#{python}'\n")
          expect(result).to include('ok' => false, 'refused' => true)
          expect(result['errors']).to match([%r{`pip config list` failed, so the index is not known; set --index-url in pip_args}])
        end
      end

      it 'uses the --index-url of pip_args' do
        index_page({ '26.0' => '' })
        expect(find_pip(shim: "import sys\nsys.executable = '/none'\n")).to include('ok' => true, 'downloaded' => [pip_file('26.0')])
      end
    end

    it 'accepts HTTP 410 for an index without pip' do
      control('status' => { 'simple/pip/' => 410 })
      expect(find_pip).to include('ok' => true, 'downloaded' => [])
    end

    it 'reads a compressed index page' do
      index_page({ '26.0' => '' })
      control('gzip' => true)
      expect(find_pip).to include('ok' => true, 'downloaded' => [pip_file('26.0')])
    end

    it 'checks the hash in the link, and a link can have no hash' do
      index_page({ '26.0' => '' })
      page = File.join(served, 'simple', 'pip', 'index.html')
      html = File.read(page)
      File.write(page, html.sub(%r{#sha256=\h+}, "#sha256=#{'a' * 64}"))
      expect(find_pip['errors'].first).to match(%r{sha256 mismatch})
      File.write(page, html.sub(%r{#sha256=\h+}, ''))
      expect(find_pip).to include('ok' => true)
    end

    it 'uses only the tags <a> of the page' do
      html = '<link href="pip-99.0-py3-none-any.whl"><a href="pip-9.0-py3-none-any.whl">x</a><a>y</a>'
      expect(python_value("newest_pip(Links(#{html.inspect}).found, 'http://h/pip/', (3, 9, 0))[1]['download_info']['url']")).to eq('http://h/pip/pip-9.0-py3-none-any.whl')
    end

    it 'compares requires-python as pip does' do
      yes = { '' => [3, 9, 0], '>=3.9' => [3, 9, 0], '>3.9' => [3, 9, 1], '<=3.9' => [3, 9, 0], '<4' => [3, 99, 0], '==3.9' => [3, 9, 0],
              '==3.9.*' => [3, 9, 7], '!=3.9.*' => [3, 10, 0], '!=3.9' => [3, 9, 1], '<=3.9.5' => [3, 9, 5], '>= 3.7, <3.10' => [3, 9, 1], '>=3' => [3, 0, 0] }
      no = { '>=3.9' => [3, 8, 20], '>3.9' => [3, 9, 0], '<=3.9' => [3, 9, 1], '<3.10' => [3, 10, 0], '==3.9' => [3, 9, 1], '==3.9.*' => [3, 10, 0],
             '!=3.9.*' => [3, 9, 7], '!=3.9' => [3, 9, 0], '<=3.9.5' => [3, 9, 6], '>=3.7,<3.10' => [3, 10, 0], '~=3.9' => [3, 9, 0] }
      wrong = [[yes, true], [no, false]].map do |cases, expected|
        list = cases.map { |requires, python| "(#{requires.inspect}, (#{python.join(', ')}))" }.join(', ')
        python_value("[r for r, p in [#{list}] if supports(r, p) is not #{expected.to_s.capitalize}]")
      end
      expect(wrong).to eq([[], []])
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
      expect(find_pip).to include('ok' => true, 'downloaded' => [pip_file('26.0')])
    end

    # Which markup python refuses is not the same in each version
    it 'keeps the links before markup that python refuses' do
      refuse = "setattr(HTMLParser, 'parse_html_declaration', lambda self, i: (_ for _ in ()).throw(AssertionError('x')))"
      expect(python_value("#{refuse} or Links('<a href=\"1\">x</a><!x>').found")).to eq([{ 'href' => '1' }])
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

    it 'keeps the last bytes before a kill, also when they are few' do
      control('hang' => { name => 1000 })
      fetch_and_kill(1000)
      expect(fetch(entry(url, hash: sha256))['ok']).to be true
      expect(requests).to eq([[name, nil], [name, 'bytes=1000-']])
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
    result = run_script(report)
    expect(result).to include('ok' => false, 'exitstatus' => 1)
    expect(result['errors'].first).to match(%r{wheel fetch crashed: JSONDecodeError})
  end
end
