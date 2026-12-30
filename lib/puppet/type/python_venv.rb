# frozen_string_literal: true

Puppet::Type.newtype(:python_venv) do
  @doc = <<-DOC
    Manages Python virtual environments with dependency installation.

    This type creates a Python virtual environment and installs specified
    dependencies atomically. It supports both requirements.txt files and
    individual package specifications.

    @example Basic usage
      python_venv { '/opt/myapp/venv':
        ensure             => present,
        python_executable  => '/usr/bin/python3',
        system_site_packages => true,
        requirements       => ['requests==2.28.1', 'flask==2.2.2'],
      }

    @example With requirements.txt
      python_venv { '/opt/myapp/venv':
        ensure             => present,
        requirements_files => ['/opt/myapp/requirements.txt'],
        requirements       => ['additional-package==1.0.0'],
      }
  DOC

  ensurable do
    defaultvalues
    defaultto :present
  end

  newparam(:path, namevar: true) do
    desc 'The path where the virtual environment should be created. Must not be a mount point.'

    validate do |value|
      unless Puppet::Util.absolute_path?(value)
        raise ArgumentError, "Path must be absolute, got: #{value}"
      end
    end

    # The shortest form. For the system, `/opt/venv/` is not the symlink `/opt/venv` but the
    # directory behind it.
    munge do |value|
      "/#{value.split('/').reject { |part| part.empty? || part == '.' }.join('/')}"
    end
  end

  newparam(:python_executable) do
    desc 'The Python executable to use for creating the virtual environment.'
    defaultto 'python3'

    validate do |value|
      unless value.is_a?(String) && !value.empty?
        raise ArgumentError, "Python executable must be a non-empty string, got: #{value.inspect}"
      end
    end
  end

  newparam(:system_site_packages) do
    desc 'Whether to give the virtual environment access to system site packages.'
    newvalues(:true, :false, true, false)
    defaultto :false

    munge do |value|
      case value
      when :true, 'true', true
        true
      when :false, 'false', false
        false
      else
        raise ArgumentError, "Invalid value for system_site_packages: #{value.inspect}"
      end
    end
  end

  newparam(:requirements) do
    desc 'Array of package specifications to install (e.g., ["requests==2.28.1", "flask"]).'

    validate do |value|
      unless value.is_a?(Array)
        raise ArgumentError, "Requirements must be an array, got: #{value.class}"
      end

      value.each do |req|
        unless req.is_a?(String) && !req.strip.empty?
          raise ArgumentError, "Each requirement must be a non-empty string, got: #{req.inspect}"
        end
      end
    end

    defaultto []
  end

  newparam(:requirements_files) do
    desc 'Array of paths to requirements.txt files to install.'

    validate do |value|
      unless value.is_a?(Array)
        raise ArgumentError, "Requirements files must be an array, got: #{value.class}"
      end

      value.each do |file|
        unless file.is_a?(String) && Puppet::Util.absolute_path?(file)
          raise ArgumentError, "Each requirements file must be an absolute path, got: #{file.inspect}"
        end
      end
    end

    defaultto []
  end

  newparam(:pip_args) do
    desc 'Additional arguments to pass to pip install commands.'

    validate do |value|
      unless value.is_a?(Array)
        raise ArgumentError, "Pip args must be an array, got: #{value.class}"
      end

      value.each do |arg|
        unless arg.is_a?(String)
          raise ArgumentError, "Each pip arg must be a string, got: #{arg.inspect}"
        end
      end
    end

    defaultto []
  end

  newparam(:verify) do
    desc <<-DESC
      How installed files are checked on every Puppet run (after an install they are
      always checked by sha256 against each package's RECORD before the venv is committed).
      * `size` (default): stat every file listed in RECORD and compare its size. Cheap;
        catches missing, zero-sized and truncated files.
      * `hash`: recompute the sha256 of every file. Catches any content change, but reads
        the whole venv on every run.
      * `none`: only compare the declared inputs with the committed state.
      An egg-info package (from `setup.py install`) has no hashes. For it, `size` and `hash`
      both check that its files exist and have the size that they had at the commit.
      Any failed check builds a new venv and switches to it.
    DESC

    newvalues(:size, :hash, :none)
    defaultto :size
  end

  newparam(:atomic) do
    desc <<-DESC
      How the venv is replaced when it has to be rebuilt.
      * `true` (default): build the new venv next to the active one and switch to it
        atomically (`path` becomes a symlink to the active build). Applications see the old
        venv or the new one, never a partial one, and a failed rebuild keeps the old venv.
        Needs disk space for two venvs during a rebuild. If the free space is less than the
        size of the active venv and 10 % more, the run fails before it writes anything.
      * `false`: delete the venv and build it again in place. Needs disk space for one
        venv; the venv is unavailable during the rebuild, and stays unavailable if the
        rebuild fails, until a later run succeeds.
      Changing it takes effect at the next rebuild. With `true`, a `file`
      resource for the same path must not have `ensure => directory`, except with
      `links => follow`.
    DESC

    newvalues(:true, :false, true, false)
    defaultto :true

    munge do |value|
      case value
      when :true, 'true', true then true
      else false
      end
    end
  end

  newparam(:wheel_dir) do
    desc <<-DESC
      A directory for package files (wheels and source archives). When it is set,
      packages are installed only from this directory (`--no-index --find-links`), and
      the provider fills it before each install:
      * If pip can resolve all requirements from the directory, no network is used.
      * Otherwise pip resolves the requirements with the index options in `pip_args`.
        Each file that is missing is downloaded to `<wheel_dir>/.incoming/`, checked
        against its sha256 from the index (without one: the archive checksums), and
        then renamed into the directory. The directory never has a partial file.
      * A download that stops continues with an HTTP Range request, in the same run and
        at the next Puppet run. Complete files are never downloaded again. A file that
        has a hash is taken from the HTTP cache of pip if it is there.
      * A pip before 25.3 downloads whole files to resolve. It is renewed first, in the
        same way: the pip wheel is stored in the directory too.
      Several `python_venv` resources can share one directory. Files are never deleted.
      The download uses the login of the index from the same places as pip: the URLs in
      `pip_args` and in the pip configuration, and `.netrc`.
      The download does not read `--trusted-host`, `cert` of the pip configuration, or
      index options in a requirements file: put the sources and `--cert` in `pip_args`.
      For a source archive, a wheel is built once and stored in `<wheel_dir>/.built/`. This
      is not possible when a requirements file has hashes: then the directory must have the
      build requirements (for example `setuptools`). Needs pip 22.2 or newer in the venv.
    DESC

    validate do |value|
      unless value.is_a?(String) && Puppet::Util.absolute_path?(value)
        raise ArgumentError, "wheel_dir must be an absolute path, got: #{value.inspect}"
      end
    end
  end

  newparam(:incremental) do
    desc <<-DESC
      How a new build starts when requirements change. Needs `atomic => true`. The default is
      the value of `atomic`.
      * `false`: every build starts from an empty venv.
      * `true`: when requirements were only added or changed, the new build starts as a
        copy of the active venv, and pip installs only the difference. The active venv
        is not modified; the switch is the same as with `atomic => true`. If pip fails
        (for example on a network error), the copy is kept, and the next Puppet run
        continues in it. A failed `pip install` installs nothing, so the downloads that
        are complete come from the pip cache: do not use `--no-cache-dir`. After 3
        installs that did not finish, the copy is deleted and the venv is built from
        scratch. With `wheel_dir`, a failed download is not such an install. A kept copy
        uses the disk space of a second venv.
      A build from scratch is also used when a requirement was removed, when a
      requirements file has `-r`, `-c`, `-e`, a URL or a path, when a marker changed, when
      a hash changed and the version did not, when the interpreter or
      `system_site_packages` changed, and when the active venv fails verification or its
      packages are not those of the last commit.
      A package that is only a dependency of a changed package stays installed, even if
      the new version does not need it. A requirement without a version is not upgraded.
    DESC

    newvalues(:true, :false, true, false)
    # `atomic` is declared before this parameter, so it has its value here
    defaultto { @resource[:atomic] ? :true : :false }

    munge do |value|
      case value
      when :true, 'true', true then true
      else false
      end
    end
  end

  newparam(:combined) do
    desc <<-DESC
      How `requirements_files` and `requirements` are installed.
      * `true` (default): one `pip install` with all files, so one resolver sees all
        requirements. If one file has `--hash` options, pip requires a hash for every
        requirement in every file.
      * `false`: one `pip install` for each file, in order, then one for `requirements`.
        Use it to combine hash-pinned files with files that have no hashes. Each
        install sees only its own file, so a later file can change versions that an
        earlier file installed.
      Changing it takes effect at the next rebuild.
    DESC

    newvalues(:true, :false, true, false)
    defaultto :true

    munge do |value|
      case value
      when :false, 'false', false then false
      else true
      end
    end
  end

  # Property to track whether the venv is committed and verified.
  # Syncing it rebuilds the venv; if that fails the change is reported as failed.
  newproperty(:requirements_state) do
    desc 'Internal property to track requirements synchronization state. DO NOT SET MANUALLY.'

    defaultto :insync

    def retrieve
      # Always return the current state from the provider
      provider.requirements_in_sync? ? :insync : :out_of_sync
    end

    def insync?(is)
      # Check if current state matches what we expect
      is == :insync
    end

    def sync
      provider.sync_requirements
      :insync
    end
  end

  # Validation
  validate do
    if self[:incremental] && !self[:atomic]
      raise ArgumentError, 'incremental => true needs atomic => true'
    end

    if self[:requirements].empty? && self[:requirements_files].empty? && self[:ensure] == :present
      debug('No requirements specified - venv will be created but no packages installed')
    end
  end

  # A `file` resource that puts a directory in place of the symlink of `atomic => true`, or nil.
  # With `links => follow` it looks at the directory behind the symlink, and changes nothing.
  def conflicting_file
    return unless self[:atomic] && self[:ensure] != :absent && catalog

    file = catalog.resource(:file, self[:path])
    file if file && file[:ensure] == :directory && file[:links] != :follow
  end

  def conflicting_file_error
    "#{conflicting_file.ref} makes a directory at #{self[:path]}, and `atomic => true` needs a symlink there. " \
      'Set `links => follow` in that resource, or set `atomic => false` for the venv'
  end

  # Before any resource is applied: later, that resource has deleted the symlink already
  def pre_run_check
    raise Puppet::Error, conflicting_file_error if conflicting_file && File.symlink?(self[:path])
  end

  # Auto-require requirements files
  autorequire(:file) do
    self[:requirements_files]
  end
end
