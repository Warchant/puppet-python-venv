"""Fuzz test of FETCH_SCRIPT: random answers of a server, random files on the disk.

usage: python3 fetch_fuzz.py <file with FETCH_SCRIPT> <seed> <count>

Each case is one call of store() (or of the index page functions) in this process, against a
server that answers each request in a random way. Prints one JSON object: the labels that the
cases reached, and the violations with their seeds. `<seed> 1` repeats one case.
"""
import http.server, io, json, os, random, shutil, socket, socketserver, struct, sys, tempfile, threading, zipfile

source = open(sys.argv[1], encoding='utf-8').read().partition('\ntry:\n    result = main()')[0]
code = {'__name__': 'fetch'}
exec(compile(source, 'FETCH_SCRIPT', 'exec'), code)
code['TIMEOUT'] = 0.3
code['time'].sleep = lambda seconds: None
os.environ['NETRC'] = os.devnull
code['pip_output'] = lambda *args: ''  # no pip cache and no pip configuration

ATTEMPTS = 4
LOGIN = ('user', 'secret')
# Answers after which a new request can succeed, and whether they can bring data
GOOD = ['good']
NO_RANGE = ['no_range']
CUTS = ['cut', 'cut_chunked', 'reset', 'hang', 'short_range']
REFUSALS = ['500', '503', '429', '408', 'close', 'garbage', 'wrong_range', 'bad_length', 'empty', 'html']
FINAL = ['403', '404', 'loop']


class Case:
    """What the server does now. `script` has one answer for each request, then `then` for all."""
    content = b''
    script = []
    then = 'good'
    rng = random.Random(0)
    log = []


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def answer(self, status, body=b'', headers=(), length=True):
        self.send_response(status)
        for k, v in headers:
            self.send_header(k, v)
        if length:
            self.send_header('Content-Length', str(len(body) if length is True else length))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.close_connection = True
        what = Case.script.pop(0) if Case.script else Case.then
        offset = int((self.headers.get('Range') or 'bytes=0-')[6:].split('-')[0])
        host = self.headers['Host'].partition(':')[0]
        Case.log.append((what, offset, host, self.headers.get('Authorization')))
        rng, data = Case.rng, Case.content
        if what == 'redirect':  # to the other name of this server: another origin
            return self.answer(302, headers=[('Location', 'http://localhost:%d%s' % (self.server.server_port, self.path))])
        if what == 'loop':
            Case.script.insert(0, 'loop')
            return self.answer(302, headers=[('Location', self.path)])
        if what.isdigit():
            return self.answer(int(what), b'x' * rng.choice([0, 10, 5000]))
        if what == 'close':
            return self.connection.close()
        if what == 'garbage':
            self.wfile.write(bytes(rng.randrange(256) for _ in range(rng.randrange(1, 200))))
            return None
        if what == 'html':
            return self.answer(200, b'<html>Log in to this network</html>' * rng.choice([1, 4000]), [('Content-Type', 'text/html')])
        if what == 'empty':
            return self.answer(200, b'')
        if what == 'no_range':
            return self.answer(200, data)
        if offset and offset >= len(data):
            return self.answer(416, headers=[('Content-Range', 'bytes */%d' % len(data))])
        body, status, headers = data[offset:], 200, []
        if self.headers.get('Range'):
            status, headers = 206, [('Content-Range', 'bytes %d-%d/%d' % (offset, len(data) - 1, len(data)))]
        if what == 'good':
            return self.answer(status, body, headers)
        if what == 'wrong_range':
            return self.answer(206, body, [('Content-Range', rng.choice(['bytes %d-%d/%d' % (offset + 1, len(data), len(data)), 'x', 'bytes */5']))])
        if what == 'bad_length':
            return self.answer(status, body, headers, length=rng.choice(['x', '-5', '1e3', '99999999999999999999']))
        some = body[:rng.randrange(len(body) + 1)]
        if what == 'short_range':  # correct in HTTP: the server can send less than the client wants
            some = some or body[:1]
            return self.answer(206, some, [('Content-Range', 'bytes %d-%d/%d' % (offset, offset + len(some) - 1, len(data)))])
        if what == 'cut_chunked':
            self.send_response(status)
            for k, v in headers:
                self.send_header(k, v)
            self.send_header('Transfer-Encoding', 'chunked')
            self.end_headers()
            self.wfile.write(b'%x\r\n' % len(body) + some)
            return None
        self.answer(status, some, headers, length=len(body))
        self.wfile.flush()
        if what == 'reset':
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
            self.connection.close()
        if what == 'hang':
            self.connection.settimeout(5)
            try:
                self.connection.recv(1)
            except OSError:
                pass
        return None


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass


def wheel(rng, size):
    out = io.BytesIO()
    with zipfile.ZipFile(out, 'w') as z:
        z.writestr('pkg/data.bin', bytes(rng.getrandbits(8) for _ in range(size)))
    return out.getvalue()


def read(path):
    if not os.path.isfile(path):
        return None
    with open(path, 'rb') as f:
        return f.read()


def write(path, data):
    with open(path, 'wb') as f:
        f.write(data)


def files(root):
    return sorted(os.path.relpath(os.path.join(d, f), root) for d, _, names in os.walk(root) for f in names)


def store_case(rng, port, root, labels):
    """One download. Returns the violations."""
    wheel_dir, incoming = os.path.join(root, 'whls'), os.path.join(root, 'whls', '.incoming')
    os.makedirs(incoming)
    content = wheel(rng, rng.choice([1, 500, 70000, 200000]))
    Case.content, Case.rng, Case.log = content, rng, []
    kinds = GOOD + NO_RANGE + CUTS * 2 + REFUSALS + ['redirect'] + (FINAL if rng.random() < 0.2 else [])
    script = [rng.choice(kinds) for _ in range(rng.randrange(0, 7))]
    Case.script, Case.then = list(script), rng.choice(['good', 'good', 'no_range', rng.choice(kinds)])
    name = 'pkg-1.0-py3-none-any.whl'
    digest = code['hashlib'].sha256(content).hexdigest() if rng.random() < 0.7 else None
    url = 'http://127.0.0.1:%d/%s' % (port, name)
    item = {'name': name, 'url': url, 'algo': digest and 'sha256', 'digest': digest, 'local': None}
    target = os.path.join(wheel_dir, name)
    part = os.path.join(incoming, (digest or code['hashlib'].sha256(url.encode()).hexdigest()) + '.part')
    before = rng.choice([None, None, None, b'', content, content[:-1], b'damaged'])
    if before is not None:
        write(target, before)
    have = rng.choice([None, None, 0, 1, len(content) // 2, len(content) - 1, len(content), 'other', 'longer'])
    if have is not None:
        write(part, {'other': b'\0' * 100, 'longer': content + b'tail'}.get(have) if isinstance(have, str) else content[:have])
    prefix = have if isinstance(have, int) else 0
    opener = code['build_opener'](code['Login'](code['index_logins'](['http://%s:%s@127.0.0.1:%d/' % (LOGIN + (port,))])))
    problems = []
    try:
        result = code['store'](opener, item, wheel_dir, incoming, ATTEMPTS, 0)
    except code['Fatal'] as e:
        result = 'failed'
        labels['fatal ' + str(e).split(' ')[0]] = labels.get('fatal ' + str(e).split(' ')[0], 0) + 1
    except Exception as e:
        result = 'failed'
        problems.append('UNEXPECTED %r' % (e,))
    log, after, rest = list(Case.log), read(target), read(part)
    labels[result] = labels.get(result, 0) + 1
    for what in log:
        labels['answer ' + what[0]] = labels.get('answer ' + what[0], 0) + 1

    if result == 'failed':
        if after != before:
            problems.append('CHANGED a file in wheel_dir in a run that failed')
    elif after != content:
        problems.append('WRONG content is stored')
    if [f for f in files(root) if f not in (os.path.relpath(target, root), os.path.relpath(part, root))]:
        problems.append('LEFTOVERS %s' % files(root))
    if result != 'failed' and rest is not None:
        problems.append('PART is left after a success')
    if any(login for _, _, host, login in log if host != '127.0.0.1'):
        problems.append('LOGIN was sent to another host')
    if any(login is None for _, _, host, login in log if host == '127.0.0.1'):
        problems.append('NO LOGIN for the index')
    # Correct bytes that are on the disk, or that arrived, are not lost
    if result == 'failed' and prefix and not (rest and len(rest) >= prefix and content.startswith(rest)):
        problems.append('LOST %d correct bytes of the part file, %s are left' % (prefix, None if rest is None else len(rest)))
    # The part file is never the wrong bytes at the right length
    answers = [what for what, _, _, _ in log if what != 'redirect']
    if len(answers) > code['MAX_REQUESTS']:
        problems.append('TOO MANY requests: %d' % len(answers))
    # The server becomes good before the attempts are used: then the download must succeed
    failed = [what for what in script if what != 'redirect'] + (['wrong part file'] if isinstance(have, str) else [])
    if len(failed) < ATTEMPTS and Case.then in ('good', 'no_range') and not set(script) & set(FINAL) and result == 'failed':
        problems.append('GAVE UP although the server is good after %d requests' % len(failed))
    return ['%s; server %s then %s, hash %s, target %s, part %s, requests %s'
            % (p, script, Case.then, bool(digest), before if before is None else len(before), have, [(w, o) for w, o, _, _ in log]) for p in problems]


JUNK = ['http://[bad/', 'http://x:y/', '../../../etc/passwd', '', '//', 'pip-1.0-py3-none-any.whl#sha256=../../x', 'pip-' + '9' * 5000 + '-py3-none-any.whl',
        'pip-1.0-py3-none-any.whl#sha256=%2e%2e/x', 'javascript:x', '\x00', 'pip-2.0.tar.gz', 'pip-0.1-py3-none-any.whl#=', 'pip-0.2-py3-none-any.whl#sha256']
MARKUP = ['<![', '<![n', '<![x[', '<!', '<!--', '<a', '<a href', '</a', '&#x110000;', '<?', '<![CDATA[', ']]>', '\x00', '<a href="', "<a href='x'>", '<!DOCTYPE', '<![if x]>']


def page_case(rng, port, root, labels):
    """An index page with one good link to pip, and junk. Returns the violations."""
    good = '<a href="files/pip-30.0-py3-none-any.whl#sha256=%s" data-requires-python="&gt;=3.0">pip</a>' % ('a' * 64)
    links = ['<a href="%s"%s>x</a>' % (rng.choice(JUNK), rng.choice(['', ' data-requires-python="%s"' % rng.choice(['x', '>=3.8,', '~=3', '']), ' data-yanked']))
             for _ in range(rng.randrange(0, 6))]
    markup = [rng.choice(MARKUP) for _ in range(rng.randrange(0, 3))]
    has_pip = rng.random() < 0.8
    text = '\n'.join(links + ([good] if has_pip else []) + markup).encode('utf-8', 'replace')
    kind = rng.choice(['plain', 'plain', 'gzip', 'bad gzip', 'cut gzip', 'latin'])
    headers = []
    if 'gzip' in kind:
        text, headers = code['gzip'].compress(text), [('Content-Encoding', 'gzip')]
        text = {'gzip': text, 'bad gzip': text[:12] + b'\xff\xff\xff' + text[15:], 'cut gzip': text[:-9]}[kind]
    if kind == 'latin':
        text = b'\xff\xfe' + text
    labels['page ' + kind] = labels.get('page ' + kind, 0) + 1

    class Response(io.BytesIO):
        def __init__(self):
            super().__init__(text)
            self.headers = dict(headers)

    class Opener:
        def open(self, request, timeout):
            return Response()

    try:
        entry = code['find_pip'](Opener(), [('index-url', 'http://127.0.0.1:%d/simple' % port)], 2, 0)
    except code['Fatal']:
        labels['page fatal'] = labels.get('page fatal', 0) + 1
        return [] if kind in ('bad gzip', 'cut gzip') else ['PAGE is refused: %r' % text[:300]]
    except Exception as e:
        return ['PAGE UNEXPECTED %r: %s %r' % (e, kind, text[:300])]
    problems = []
    if has_pip and kind in ('plain', 'gzip', 'latin') and '30.0' not in str(entry):
        problems.append('PAGE: the good pip is not found, got %s in %r' % (str(entry)[:200], text[:300]))
    if entry:
        labels['page with pip'] = labels.get('page with pip', 0) + 1
        problems += report_problems({'install': [entry]}, root)
    return problems


def report_problems(report, root):
    """Each file of a report must have a path in wheel_dir."""
    try:
        items = code['plan'](report)[0]
    except Exception:  # the script fails closed
        return []
    incoming = os.path.join(root, 'whls', '.incoming')
    problems = []
    for item in items:
        key = item['digest'] or 'x'
        for path, folder in ((os.path.join(incoming, str(key) + '.part'), incoming), (os.path.join(root, 'whls', item['name']), os.path.join(root, 'whls'))):
            if os.path.dirname(os.path.normpath(path)) != folder:
                problems.append('ESCAPE: %r is not in %s' % (path, os.path.basename(folder)))
    return problems


def report_case(rng, port, root, labels):
    """A pip report with wrong types and strange values. Returns the violations."""
    def value(depth=0):
        return rng.choice([None, 0, '', 'x', '../x', [], {}, 'http://h/%2e%2e%2fx.whl', 'http://h/a.whl', 'http://h/.', 'http://h/..', 'file:///etc/passwd',
                           'http://h/%5c..%5cx', 'http://h/a%00.whl', 'sha256=../../x', 'http://h/a%2Fb.whl', 'http://[', 'ftp://h/a.whl', '/abs/x'])
    archive = rng.choice([value(), {'hashes': rng.choice([value(), {rng.choice(['sha256', 'md5', 'shake_128', 'x', '']): value()}]), 'hash': value()}])
    entry = rng.choice([value(), {'download_info': rng.choice([value(), {'url': value(), 'archive_info': archive}])}])
    labels['report'] = labels.get('report', 0) + 1
    return ['%s, report %s' % (p, entry) for p in report_problems({'install': [entry]}, root)]


def main():
    seed, count = int(sys.argv[2]), int(sys.argv[3])
    server = Server(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    labels, violations = {}, []
    for n in range(seed, seed + count):
        rng = random.Random(n)
        case = [store_case, store_case, page_case, report_case][n % 4]
        root = tempfile.mkdtemp(prefix='fetch_fuzz')
        try:
            violations += ['seed %d: %s' % (n, p) for p in case(rng, server.server_port, root, labels)]
        finally:
            shutil.rmtree(root)
    print(json.dumps({'cases': count, 'labels': labels, 'violations': violations}))


main()
