# python_venv

[![codecov](https://codecov.io/github/Warchant/puppet-python-venv/graph/badge.svg?token=C3U1bn63qx)](https://codecov.io/github/Warchant/puppet-python-venv)

Manage Python virtual environments with deterministic dependency state in Puppet.

> To activate this badge, enable Codecov for this repository. If the repo is private,
> add `CODECOV_TOKEN` in repository secrets.

This module provides the custom resource type `python_venv`, which:

- creates and removes venvs;
- installs dependencies from one or many `requirements.txt` files;
- supports additional individual dependencies;
- tracks dependency state and detects drift between Puppet runs.


## Compatibility

- Puppet: 7.x and 8.x (`>= 7.24 < 9.0.0`)
- Ruby: 3.1 and 3.2. CI tests Puppet 7 on Ruby 3.1.5 and Puppet 8 on Ruby 3.2.
  Ruby 4.0 is not supported: Puppet 8 does not install on it (facter requires Ruby < 4.0).
- Python: 3.9 or newer on the managed node (CI tests 3.9)
- OS: Linux only
- Scope: Linux distro-independent (no distro-specific logic in the resource type)

## What "deterministic state" means here

A `python_venv` reported as in sync means: the venv was built from the declared inputs,
every installed file was flushed to disk and verified against its package's `RECORD`
(sha256), and it still passes the per-run check.

How a venv is built (on first run, on any change, and on any failed check):

1. A new venv is created with `python -m venv`; pip is upgraded (best effort).
2. All requirements are installed with one `pip install -r ... -r ...`.
3. Everything is flushed to disk (`sync -f <venv>`, or `sync`).
4. Every file listed in every `RECORD` is hashed and compared.
5. The commit marker (`.requirements_state`) is written atomically (temp file, fsync,
   rename, fsync directory).

If any step fails, the build is retried once with `--no-cache-dir` (in case a cached
wheel is corrupted); if it fails again, the resource fails and no new marker is written,
so the next run tries again.

Where the new venv is built depends on `atomic`:

| | `atomic => true` (default) | `atomic => false` |
|---|---|---|
| Rebuild | build in `.<name>.builds/<id>/` next to it, then switch the venv path (a symlink) with one `rename` and fsync the parent | delete the venv (marker first), build at the venv path |
| Disk space | two venvs during a rebuild | one venv |
| Not enough disk space | fails before the build writes anything, or deletes the unfinished build (see [Disk space](#disk-space)) | no venv until a later run succeeds |
| During a rebuild | old venv in use | venv unavailable |
| Failed rebuild / power loss | old venv stays active; the next run continues in the copy (see [Incremental upgrade](#incremental-upgrade-incremental--true)) or deletes the unfinished build | no venv until a later run succeeds |
| Power loss during the switch | the old venv or the new one, never none: a symlink is replaced with one `rename`; a directory (the first switch) and the symlink exchange their names with one system call | - |
| Power loss just after the switch | the next run removes the old venv and reports a change, so `notify` restarts the services | - |

The exchange needs Linux 3.15 or newer and support in the file system (for example ext4, xfs,
btrfs, f2fs, overlayfs, tmpfs). The provider calls it from Ruby (x86_64, arm64, arm), and if that
fails, from Python (glibc 2.28 or newer). Without the exchange, the provider writes a warning and
uses two renames. If the second one fails, the old venv gets its path back. If the run is killed or
the power goes off between the two, the path is missing until the next run, which finishes the
switch without network.

If the files of an old build cannot be deleted, for example because a file system is mounted in
it, the provider writes a warning and renames the build to `.<name>.builds/undeletable-<id>`. The
next rebuild tries again.

#### Disk space

With `atomic => true`, an update needs space for a second venv until it is complete:

- If the free space is less than the size of the active venv and 10 % more, the run fails before
  it writes anything. The old venv stays active. There is no such check for the first install,
  when a kept copy continues, and when a requirement was removed or `system_site_packages`
  changed: the new venv can then be much smaller. Without a usable answer from `df`, there is no
  check too.
- If the disk becomes full during an update, the run fails, the old venv stays active, and the
  unfinished build is deleted. The provider does not start a second build in that run. The
  complete files in `wheel_dir` stay, and the part file is deleted.

#### What cannot become a symlink

With `atomic => true`, the first rebuild replaces the venv directory with a symlink. In these
cases the run fails before the build, and the error tells what to change:

- `path` is a mount point (a volume, a bind mount, a tmpfs). This fails with `atomic => false` too,
  because each rebuild replaces the directory. Mount the file system one directory higher.
- A `file` resource with the same path has `ensure => directory`. It would delete the symlink at
  each run. Set `links => follow` in that resource, or use `atomic => false`. If the path is a
  symlink already, the complete Puppet run stops before the first change, because the `file`
  resource would otherwise delete the working venv.

Use `atomic => false` only for such a `file` resource, or where the disk has no room for a second
copy and the venv can be unavailable. Changing `atomic` takes effect at the next rebuild, which converts the layout
(and removes `.<name>.builds/` when switching back to `false`). Point applications at the
venv path, never at a build directory: builds are deleted when replaced.

### Local package directory (`wheel_dir`)

A network failure is the most common failure of an install. With `wheel_dir => '/opt/whls'`,
pip installs only from that directory, and the provider fills the directory before each
install. A download continues where it stopped, in the same run and at the next Puppet run.

```mermaid
flowchart TD
    A[Install of requirements] --> B{pip resolves from wheel_dir only?}
    B -- yes --> I[pip install --no-index --find-links wheel_dir]
    B -- no --> R[pip resolves with the index: report with URL and sha256 of each file]
    R -- fails --> X[Resource fails. The next run resolves again]
    R --> C{File in wheel_dir and correct?}
    C -- yes --> N{More files?}
    C -- no --> D[Download to .incoming/key.part, continue with HTTP Range]
    D -- 10 requests without progress --> K[Keep the part file, record the error]
    D -- complete --> E{sha256 correct? Without sha256: archive checksums correct?}
    E -- no --> Z[Delete the part file, download again]
    Z --> D
    E -- yes --> M[fsync, rename into wheel_dir, fsync the directory]
    M --> N
    K --> N
    N -- yes --> C
    N -- no, all present --> I
    N -- no, an error --> F[Resource fails. Complete files and part files stay for the next run]
```

- **Reliable.** A file gets its name in `wheel_dir` only after its sha256 from the index is
  correct. If the index gives no hash (a static file server), the archive must read to
  its end with correct checksums (zip CRC, gzip CRC).
- **Atomic.** A file is written to `<wheel_dir>/.incoming/<key>.part`, flushed with fsync,
  and then renamed. `wheel_dir` never has a partial file.
- **Incremental.** A file that is present is not downloaded again. A stopped download
  keeps its part file and continues with an HTTP Range request. One run continues while
  the file grows, and stops after 10 requests in sequence without progress (64 KiB), or
  after 500 requests; the next run continues. An error for one file does not stop the
  other files. A file that has a hash is taken from the HTTP cache of pip if it is there.
- **Offline first.** If pip can resolve all requirements from `wheel_dir`, the index is not
  used and the run needs no network.
- **Shared.** Several `python_venv` resources can use one directory. The provider never
  deletes a package file. Part files that are older than 7 days are deleted, and the part file
  of a download that fills the disk is deleted at once.

Resolution with the index is the one step that does not continue: it starts again at the
next run. It moves little data. pip reads a small metadata file (PEP 658, for example
from PyPI), or for a static file server only the metadata part of a wheel with HTTP Range
requests (`--use-feature=fast-deps`). The server must support Range requests; nginx and
Caddy do.

Notes:

- `pip_args` keep the package sources (`--index-url`, `--extra-index-url`, `--find-links`).
  They are used for resolution only. For the install, the provider removes every source
  from `pip_args` and adds `--no-index --find-links <wheel_dir>`.
- The download uses `HTTPS_PROXY`/`HTTP_PROXY` from the environment and the CA file of
  `--cert` in `pip_args`. It does not read other TLS settings of pip: `--trusted-host`,
  `cert` in the pip configuration and `PIP_CERT`. For an index with a private CA, set
  `--cert` in `pip_args`. An index that needs `--trusted-host` cannot be used with `wheel_dir`.
- The download reads the package sources from `pip_args` and from the pip configuration
  only. It does not read `--index-url`, `--extra-index-url` or `--find-links` lines in a
  requirements file, so a login in such a line is not used. Put these sources in `pip_args`.
- With `--no-index` in `pip_args` (or in the pip configuration), the provider asks no index
  for a newer pip. Put a pip wheel in `wheel_dir` if the venv needs a newer one.
- An index that needs a login: the download takes the login from the same places as pip,
  which are the URLs in `pip_args`, the URLs in the pip configuration (`pip config list`)
  and `.netrc`. It sends a login only to the scheme, host and port that the login is for,
  also after a redirect. pip keyrings and client certificates are not supported.
- A source archive (`.tar.gz`) is stored, and then a wheel is built from it once and stored
  in `<wheel_dir>/.built/`. The build takes its requirements (for example `setuptools`) from
  the index, or from `wheel_dir`. A later install uses the wheel, without network and without a
  build. The provider checks the new wheel, and pip takes only wheels from `wheel_dir`
  (`--only-binary :all:`). pip still builds a package itself, without this check, for a
  requirement that is a URL, a path or `-e`, with `--no-binary`, and with `--hash`.
- With `--hash` in a requirements file, no wheel is built, because the hash is for the source
  archive. Then `wheel_dir` must have the build requirements. Prefer wheels. Such an install
  does not use `.built/`: a wheel that another venv built there has no hash in the file.
- pip before 25.3 downloads whole files to resolve requirements, and cannot continue such a
  download. Thus the provider renews an older pip in the venv before it uses the index. It
  downloads the newest pip for the python of the venv in the same way as other files, and
  stores it in `wheel_dir`. Python 3.8 and older have no such pip: the provider then writes a
  warning and uses the old one. The same occurs when the index refuses that pip (no access, a
  certificate that is not correct). After a network failure, the run fails, and the next one
  continues the download. pip 22.2 is the minimum.
- With `incremental => true`, only the files of new and changed packages are stored. To build
  a venv from scratch without network, `wheel_dir` must have the files of all packages.
- A requirement that is a URL (`name @ https://...`) is stored too, but pip always reads it from
  its URL. Thus a build with such a requirement needs network.
- Only one Puppet run at a time must use the directory.

### Incremental upgrade (`incremental => true`)

A build from scratch downloads and installs every package again. With `incremental => true`
(the default with `atomic => true`), a change of requirements starts the new build as a copy
of the active venv. pip then installs only the difference. The active venv is not modified,
and the switch is the same single `rename`.

```mermaid
flowchart TD
    A[Requirements changed] --> B{Only added or changed?}
    B -- no --> S[Build from scratch next to the active venv]
    B -- yes --> C{Copy from a failed run exists?}
    C -- no --> D[Copy the active venv, fix its paths]
    C -- yes --> E{3 installs in this copy did not finish?}
    D --> F[pip install in the copy]
    E -- no --> F
    E -- yes --> S
    F -- pip fails --> K[Resource fails. Old venv stays active. Copy is kept for the next run]
    F -- ok --> V{Flush and sha256 verification pass?}
    V -- no --> S
    V -- yes --> W[Write the commit marker, switch the symlink, delete the old build]
    S --> W
```

- **Failed install.** If pip fails (network error, index not available), the resource fails
  and the old venv stays active. The copy stays in `.<name>.builds/incremental-<id>/`, and
  the next Puppet run continues in it without a new copy. After 3 installs that did not
  finish, the copy is deleted, and the venv is built from scratch. On a full disk, the copy is
  deleted at once. With `wheel_dir`, a failed
  download is not such an install: on a bad link it can need many runs. A kept copy uses the
  disk space of a second venv.
- **Old venvs.** The copy can start from a venv directory of `atomic => false` or of an older
  version of this module, so the first update downloads only the difference too.
- **What a failed install keeps.** One `pip install` call downloads all packages before it
  installs one. If it fails, it installs nothing. The packages that it downloaded
  completely are in the pip cache, and the next run takes them from there. Thus do not
  put `--no-cache-dir` in `pip_args`. A download that stopped in the middle starts again.
  Use `wheel_dir` to make downloads continue: see
  [Local package directory](#local-package-directory-wheel_dir).
  With `combined => false`, the files that were installed before the failure stay
  installed in the copy.
- **When the copy is not used.** The venv is built from scratch (next to the active one)
  when a requirement was removed, when a requirements file has `-r`, `-c`, `-e`, a URL or
  a path, when pip options in a requirements file changed, when the marker of a requirement
  changed, when the hash of a package changed or was added and its version did not change, when
  the interpreter or
  `system_site_packages` changed, when the active venv fails sha256 verification or its
  packages are not those of the last commit (for example after a `pip install` by hand),
  and when the upgraded copy fails verification.
- **Paths.** A venv contains its own absolute path. After the copy, the provider rewrites
  the shebang of each script in `bin/`, the `activate` scripts and `pyvenv.cfg`, and
  updates the `RECORD` row of each rewritten script. `verify => hash` then passes.

Limits of an incremental upgrade:

- A package that is only a dependency of a changed package stays installed, even if the
  new version does not need it. The next build from scratch removes it.
- A requirement without a version (`requests`) is not upgraded when it is installed already.
- Bytecode (`.pyc`) copied from the old build shows the old build path in tracebacks.
- If the requirements go back to the installed ones after a failed run, no build runs. The
  next run removes the kept copy and reports a change.
- `pip_args` are not part of the tracked inputs. A change of `pip_args` alone does not
  start a build, in this mode and in all others.

Processes already running keep the modules they imported; restart them to use the new
venv, for example with `notify => Service['myapp']` on the `python_venv` resource.

Venvs created by 0.1.0 are verified and kept in place. With `atomic => true`, the first
rebuild of a venv directory exchanges it with the symlink. Every rebuild after that is a
single atomic rename.

On every run the marker is compared with the declared inputs and the interpreter, and
the venv is checked according to `verify`:

| `verify`         | per-run check                                   | catches                               |
|------------------|-------------------------------------------------|---------------------------------------|
| `size` (default) | `stat` every file in `RECORD`, compare its size | missing, zero-sized, truncated files  |
| `hash`           | sha256 of every file in `RECORD`                | any content change (reads whole venv) |
| `none`           | inputs and marker only                          | changed requirements                  |

Packages installed, removed or changed outside Puppet are detected with `size` and `hash`.

> Bytecode (`.pyc`) files are checked only for existence. pip records the `.pyc` files that it
> compiles without hash and size, and Python can write them again at any time.
> Bytecode created at runtime (not listed in `RECORD`) is not checked.
> Use the venv path, not a build directory: builds are deleted when replaced.

> A package with an `.egg-info` (from `setup.py install`, which pip before 23.1 can use) has no
> `RECORD`, thus no hashes. Such a venv is accepted with a warning. The size of each file of
> the package is written to the commit marker. `size` and `hash` both compare the files with
> these sizes: they find missing, zero-sized and truncated files, but no change of the same size.

In practice, your manifest is the source of truth for the venv content.

## Resource reference: `python_venv`

### Parameters

- `path` (namevar): absolute path of the venv. With `atomic => true` it is a symlink to the
  active build in `.<name>.builds/` next to it; point applications at this path.
- `ensure`: `present` (default) or `absent`.
- `python_executable`: Python binary for venv creation. Default: `python3`.
- `system_site_packages`: `true`/`false` (default `false`). if `true` - adds `--system-site-packages` flag to `pip install`
- `requirements`: array of requirement specs (for example `['httpx==0.27.0']`).
- `requirements_files`: array of absolute paths to requirements files.
- `pip_args`: extra args appended to the `pip install` command for requirements.
- `verify`: per-run check of installed files: `size` (default), `hash` or `none`.
  See [What "deterministic state" means here](#what-deterministic-state-means-here).
- `atomic`: `true` (default) builds next to the active venv and switches atomically (needs
  space for two venvs); `false` rebuilds in place.
  See [What "deterministic state" means here](#what-deterministic-state-means-here).
- `wheel_dir`: absolute path of a directory for package files. When set, packages are
  installed only from it, and missing files are downloaded into it with resume.
  See [Local package directory](#local-package-directory-wheel_dir).
- `incremental`: `true` (default with `atomic => true`) starts the build as a copy of the
  active venv when requirements were only added or changed, and continues a failed install at
  the next run. `false` (default with `atomic => false`) starts every build from an empty venv.
  See [Incremental upgrade](#incremental-upgrade-incremental--true).
- `combined`: `true` (default) installs all `requirements_files` and
  `requirements` with one `pip install`, so one resolver sees all of them. `false` runs
  one `pip install` for each file, in order, then one for `requirements`.
  See [Hash-pinned requirements files](#hash-pinned-requirements-files).

> Note: `requirements_state` is an internal property used by the provider. Do not set it manually.

## Usage

### 1) Minimal venv

```puppet
python_venv { '/opt/apps/myapp/.venv':
  ensure => present,
}
```

### 2) One requirements file

```puppet
python_venv { '/opt/apps/myapp/.venv':
  ensure             => present,
  python_executable  => '/usr/bin/python3',
  requirements_files => ['/opt/apps/myapp/requirements.txt'],
}
```

### 3) Multiple requirements files + individual dependencies

```puppet
python_venv { '/opt/apps/myapp/.venv':
  ensure               => present,
  python_executable    => '/usr/bin/python3',
  system_site_packages => false,
  requirements_files   => [
    '/opt/apps/myapp/requirements/base.txt',
    '/opt/apps/myapp/requirements/prod.txt',
  ],
  requirements         => [
    'gunicorn==22.0.0',
    'uvicorn[standard]==0.30.6',
  ],
}
```

### 4) Hash-pinned requirements files

If one requirements file has `--hash` options, pip turns on `--require-hashes` for the
whole `pip install` call. With the default `combined => true`, all files go into
one call, so every requirement in every file must have a hash. Otherwise pip fails with
`Hashes are required in --require-hashes mode, but they are missing from some requirements`.

To combine a hash-pinned lock file with files or `requirements` that have no hashes,
install each file with its own `pip install`:

```puppet
python_venv { '/opt/apps/myapp/.venv':
  ensure             => present,
  requirements_files => [
    '/opt/apps/myapp/requirements.lock',  # every line has --hash
    '/opt/apps/myapp/plugins.txt',        # no hashes
  ],
  combined           => false,
}
```

With `combined => false`, each install sees only its own file. A later file can
change versions that an earlier file installed. Changing `combined` takes effect
at the next rebuild.

### 5) Large packages on an unstable network

```puppet
python_venv { '/opt/apps/myapp/.venv':
  ensure             => present,
  requirements_files => ['/opt/apps/myapp/requirements.txt'],
  pip_args           => ['--extra-index-url', 'https://pkgs.example/simple'],
  wheel_dir          => '/opt/whls',
}
```

Missing files are downloaded to `/opt/whls`, and a stopped download continues at the next
run. A changed requirement is then installed, without network, in a copy of the active
venv. If a step fails, the old venv stays active.

### 6) Remove a venv

```puppet
python_venv { '/opt/apps/myapp/.venv':
  ensure => absent,
}
```

## Notes

- `requirements_files` must be absolute paths.
- The provider auto-requires files listed in `requirements_files`.
- If no dependencies are set, the venv is created without package installation.
