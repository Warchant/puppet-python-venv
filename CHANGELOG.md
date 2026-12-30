# Changelog

All notable changes to this project will be documented in this file.

## Release 0.2.0

**Behavior changes**

- `atomic` is now `true` by default, and the new `incremental` parameter too. The change does
  not start a rebuild. At its next rebuild, a venv directory becomes a symlink to a build in
  `.<name>.builds/`. The disk must have space for two venvs. When only versions change, a
  requirement without a version is not upgraded, and packages that are not needed any more
  can stay. To keep the behavior of 0.1.x, set `atomic => false`; this also sets
  `incremental` to `false`.

**Features**

- New `wheel_dir` parameter: a local directory for package files. Packages are installed
  only from it (`--no-index --find-links`). Before an install, each missing file is
  downloaded to a part file, checked (sha256 from the index, or the archive checksums),
  and renamed into the directory. A download that stops on a network failure continues
  with an HTTP Range request, in the same run and at the next Puppet run. When the
  directory has all files, a build needs no network. One run continues while a file grows,
  so a link that breaks often does not stop it. An index can need a login (`pip.conf`,
  `.netrc` or `pip_args`), a wheel is built from a package that has only a source archive,
  and files are taken from the HTTP cache of pip if they are there.
- New `incremental` parameter (needs `atomic => true`, and is then the default). When
  requirements were only added or changed, the new build starts as a copy of the active venv,
  and pip installs only the difference. If pip fails, the old venv stays active and the copy is
  kept; the next Puppet run continues in it, and pip takes the complete downloads from
  its cache. The copy can start from a venv of 0.1.0 and of `atomic => false` too. After 3
  installs that did not finish, and in every case where a copy is not safe (a removed
  requirement, a changed interpreter, a failed verification), the venv is built from
  scratch next to the active one.
- With `atomic => true`, a `file` resource with `ensure => directory` for the same path is an
  error, because it would delete the symlink at each run. Set `links => follow` in it.
- With `atomic => true`, an update does not start when the free space is less than the size of
  the active venv and 10 % more. The run fails before it writes anything, and the old venv
  stays. There is no check when a requirement was removed, as the new venv can be smaller.

**Bugfixes**

- A working venv with an egg-info package (from `setup.py install`) always failed
  verification and was rebuilt. With a pip that makes egg-info packages, each rebuild
  failed too. Such a package is now accepted with a warning. The sizes of its files are
  in the commit marker, so missing and truncated files are still found.
- With `atomic => true`, the first switch replaced a directory with a symlink in two
  renames. For a moment there was no venv, and if the run stopped there, the next run
  deleted both complete venvs. The two now exchange their names in one system call. On a
  system without it, the provider writes a warning and uses two renames: if the second one
  fails, the old venv gets its path back, and if the run stops between them, the next run
  finishes the switch, without network.
- With `atomic => true`, if a run stopped just after the switch, the next run was in sync:
  the old venv stayed on the disk, and `notify` did not restart the services. The next run
  now removes the old venv and reports a change.
- A build that was deleted only in part (Puppet was killed) could be used again.
- A login in the URL of a changed requirement is not written to the log any more.
- A `path` that is a mount point fails before anything is built or deleted, with an error that
  tells what to do. Before, the run deleted the files in it and then failed. The provider must
  replace the venv directory, so mount the file system one directory higher.
- An old build that cannot be deleted does not fail each run any more. The provider writes a
  warning, and the next rebuild tries again.
- An empty list of requirements on a damaged disk does not count as a success any more. pip
  installs nothing for it, so a venv without packages could replace the working one.
- A wheel in `.built/` that is damaged does not stop each run. It is deleted, and built again.
  A new wheel is not stored when a file in it is empty, but not empty in the source archive.
  With `wheel_dir`, pip installs only wheels, and never its own build of a source archive.
- An empty file in `bin/` is a failed check. Before, an empty script could count as correct, as
  pip takes its hash from the disk.
- A damaged pip in the copy for an upgrade does not stop each run. The provider makes a new copy.
- A `path` with a slash at the end, or with two slashes, is used in its shortest form.
- On a full disk, the provider built the venv a second time. Now the run fails with the reason,
  and the unfinished build is deleted, so the device has its space back. This also applies when
  the disk becomes full during the upgrade of pip: the provider does not ask the index for pip.
- A requirements file with a byte order mark, with line ends that only python knows, or with
  text that is not UTF-8 is now read as pip reads it.

**Tests**

- Model-based tests run random sequences of runs, network failures, kills and changes of
  the requirements, and compare the disk with a model after each step. In some runs, the disk
  becomes full.
- Fuzz tests: the download gets random answers from a server, and the reader of requirements
  files gets random files. `spec/e2e/full_disk.sh` runs real puppet and pip on a small disk.
- Tests of a disk that loses data: a written file is empty without an error, or the power goes
  off. The model test does this at each write, and `spec/e2e/lossy_disk.py` with real puppet and
  pip.

## Release 0.1.3

**Bugfixes**

- Verification after install always failed for a wheel that ships a `.pyc` file, for
  example numpy 1.26.4 (`numpy/distutils/__pycache__/conv_template.cpython-310.pyc`):
  `size 8281, expected 8269`. pip compiles the `.pyc` again after it unpacks the wheel,
  so the file never matches the wheel's `RECORD` row. The retry without the pip cache
  failed the same way, and the venv was never built. The verifier now checks only that
  a `.pyc` file exists. pip records the `.pyc` files that it compiles without hash and
  size, so this check was already presence-only for all other `.pyc` files.

## Release 0.1.2

**Features**

- New `combined` parameter. `true` (default) installs all `requirements_files` and
  `requirements` with one `pip install`, as in 0.1.1. `false` runs one `pip install`
  for each requirements file, in order, then one for `requirements`, as in 0.1.0.

**Bugfixes**

- A hash-pinned requirements file combined with files or `requirements` without hashes
  failed with `Hashes are required in --require-hashes mode`: pip turns on
  `--require-hashes` for the whole `pip install` call. Set `combined => false` to
  install each file with its own `pip install`.

## Release 0.1.1

Guarantees that a `python_venv` reported as in sync is fully installed, flushed to
disk and verified. Fixes 0-byte / truncated files and `ImportError`s after power loss
or disk corruption going undetected.

**Features**

- Every installed file is verified against its package's `RECORD` (sha256 and size)
  after each install, before the venv is committed.
- New `verify` parameter selects the check on every run: `size` (default, stat-only),
  `hash` (full sha256) or `none`.
- Installed files are flushed to disk (`sync -f`, falling back to `sync`) before the
  venv is committed; the state file is written atomically (temp file, fsync, rename,
  fsync directory) and serves as the commit marker.
- Any change or failed check rebuilds the venv from scratch. A failed build is retried
  once with `--no-cache-dir`, in case a cached wheel is corrupted.
- New `atomic` parameter. `false` (default) rebuilds in place: one venv on disk.
  `true` builds the new venv next to the active one (`.<name>.builds/<id>`) and
  atomically switches the venv path (a symlink) to it: applications see the old venv or
  the new one, never a partial one, and a failed build leaves the previous venv active,
  at the cost of disk space for two venvs during a rebuild.
- The interpreter (version and real path) and `system_site_packages` are recorded;
  a change triggers a rebuild.
- Venvs created by 0.1.0 with matching requirements are adopted without reinstalling
  if they pass full verification, otherwise they are rebuilt.
- Tested on Puppet 7 and 8 (CI matrix); the inline verifier is tested with a real
  Python 3.9.

**Bugfixes**

- A failing check (e.g. `pip freeze` crashing because of a corrupted file) was treated
  as "in sync"; all checks now fail closed.
- If `pip freeze` failed during install, drift detection was disabled for good.
- Reinstalling did not use `--force-reinstall`, so corrupted files of already-installed
  versions were never repaired. Rebuilding from scratch replaces this.
- Recreating an incomplete venv kept the old `site-packages` and state file.
- Removing a file from `requirements_files` was not detected.
- `ensure => absent` and the zero-sized venv cleanup called the non-existent
  `Puppet::FileSystem.rmtree`.
- A failed install was logged as `requirements_state changed 'out_of_sync' to 'insync'`
  before the error. The rebuild now runs as the property change, so only the failure is
  reported.

**Behavior changes**

- All requirements files are installed with a single `pip install -r ... -r ...`, so
  one resolver sees every requirement. Conflicting pins across files now fail instead
  of the last file winning.
- With the default `atomic => false`, a rebuild deletes the venv first: it is unusable
  during the rebuild, and stays unusable (reported as failed) if the rebuild fails, e.g.
  without network.
- Each Puppet run executes the venv's Python once to verify the venv (instead of
  `pip freeze`).

## Release 0.1.0

**Features**

**Bugfixes**

**Known Issues**
