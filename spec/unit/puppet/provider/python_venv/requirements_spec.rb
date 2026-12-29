# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'

# How the provider reads requirements files. An upgrade in a copy is correct only when no package
# was removed, so a name that is not seen is a fault: the removed package stays installed.
describe Puppet::Type.type(:python_venv).provider(:pip) do
  let(:tmpdir) { Dir.mktmpdir('python_venv_requirements') }
  let(:req_file) { File.join(tmpdir, 'requirements.txt') }
  let(:resource_params) { { path: File.join(tmpdir, 'venv'), requirements_files: [req_file] } }
  let(:provider) { described_class.new(Puppet::Type.type(:python_venv).new(resource_params)) }

  after(:each) { FileUtils.rm_rf(tmpdir) }

  def parse(bytes)
    File.binwrite(req_file, bytes)
    provider.parse_requirements_file(req_file)
  end

  def blocker(old, new)
    provider.incremental_blocker(*[old, new].map { |bytes| { 'file_list:/r' => parse(bytes) } })
  end

  {
    'a byte order mark' => "\uFEFFsix==1\nflask==2\n",
    'Windows line ends' => "six==1\r\nflask==2\r\n",
    'old Mac line ends' => "six==1\rflask==2\r",
    'a form feed' => "six==1\fflask==2",
    'a line separator of Unicode' => "six==1\u2028flask==2",
    'a comment that is not UTF-8' => "# -*- coding: latin-1 -*-\n# caf\xE9\nsix==1\nflask==2\n",
  }.each do |name, text|
    it "reads each requirement of a file with #{name}" do
      expect(Puppet).not_to receive(:warning)
      expect(parse(text)).to eq(['flask==2', 'six==1'])
    end
  end

  it 'joins continued lines, and starts a comment only after a space, as pip does' do
    text = "six==1 \\\n  --hash=sha256:aa \\\n  --hash=sha256:bb # note\nx @ https://h.example/x.whl#sha256=cc # note\n  # y==1 \\\nz==1\n"
    expect(parse(text)).to eq(['six==1   --hash=sha256:aa   --hash=sha256:bb', 'x @ https://h.example/x.whl#sha256=cc', 'z==1'])
  end

  it 'finds a --hash also in a file that is not UTF-8' do
    File.binwrite(req_file, "# caf\xE9\nsix==1 --hash=sha256:aa\n")
    expect(provider.send(:hash_checking?, [req_file])).to be true
  end

  ['-rother.txt', '--requirem other.txt', '--cons=c.txt', '--edit .', 'file:/x/six.whl', 'six @ file:/x/six.whl', 'six@file:x.whl'].each do |line|
    it "does not compare a file with `#{line}`" do
      expect(blocker("flask==2\n", "flask==2\n#{line}\n")).to match(%r{cannot be compared: #{Regexp.escape(line)}})
    end
  end

  it 'still compares a file with an option that only starts like a known one' do
    expect(blocker("flask==1\n--require-hashes\n", "flask==2\n--require-hashes\n")).to be_nil
  end

  it 'does not compare the empty list that an older version wrote for a file that is not UTF-8' do
    expect(provider.incremental_blocker({ 'file_list:/r' => [] }, { 'file_list:/r' => ['six==1'] })).to match(%r{empty requirements list})
  end

  it 'reads each line of one item in requirements' do
    old, new = ["six==1\nflask==2", 'six==1'].map { |r| { 'individual_requirements_list' => [r] } }
    expect(provider.incremental_blocker(old, new)).to match(%r{removed: flask})
  end

  # Random files, together with what pip reads from them. MODEL_WALKS and MODEL_SEED as in
  # model_spec.rb.
  describe 'fuzz: the upgrade in a copy is refused when pip reads something that forbids it' do
    packages = ['six', 'My_Pkg.Name', 'flask', 'a', 'Zope.Interface', 'ruamel.yaml', 'b2', 'req', 'e-x']
    versions = ['==1.0', '>=1,<2', '~=1.4', '', '===1.0', '!=2', ' == 1.0', ' (>=1)', '<2']
    options = ['--index-url https://a.example/s', '-i https://a.example/s', '--extra-index-url=https://b.example/s', '--no-binary :all:',
               '--pre', '--require-hashes', '--prefer-binary', '--trusted-host h', '--find-links ./w']
    others = ['-r other.txt', '-rother.txt', '--requirement=o.txt', '--requirem o.txt', '-c c.txt', '--cons c.txt', '-e .', '--editable=.', '--edit .',
              './w/x.whl', '../y', '/z/x.whl', 'file:/z/x.whl', 'https://h.example/x-1.whl', 'six @ https://h.example/six-1.whl', 'six @ file:/z/six-1.whl']
    line_ends = ["\r\n", "\r", "\f", "\v"]

    markers = ['', '', ' ; python_version >= "3"', ";sys_platform=='linux'"]
    hashes = [['aa'], ['bb'], ['aa', 'cc']]

    define_method(:pick) { |random, list| list[random.rand(list.size)] }

    # The parts of one requirement. The keys that pip reads: name, version, marker, hashes
    define_method(:parts) do |random, name|
      { written: pick(random, [name, name, name.upcase, name.tr('._', '-'), name.gsub(%r{[._-]}, '__')]), extra: pick(random, ['', '', '[std]', '[a,b]', ' [x]']),
        name: name.downcase.gsub(%r{[-_.]+}, '-'), version: pick(random, versions), marker: pick(random, markers), hashes: random.rand(5).zero? ? pick(random, hashes) : [] }
    end

    # Each returns [text, kind, what pip reads]
    define_method(:package) do |random, parts|
      text = parts[:written] + parts[:extra] + parts[:version] + parts[:marker]
      text += parts[:hashes].map { |h| "#{pick(random, [' ', " \\\n    ", " \\\n"])}--hash=sha256:#{h}" }.join
      text = text.sub(%r{ ?\\\n--hash}, ' --hash') # pip needs a space before the option
      text += pick(random, [' # note', "\t# x==1", '  #']) if random.rand(6).zero?
      text = pick(random, [' ', "\t"]) + text if random.rand(10).zero?
      cut = parts[:written].size
      text = text.dup.insert(random.rand(1...cut), "\\\n") if random.rand(20).zero? && cut > 1 && !text.start_with?(' ', "\t")
      [text, :name, parts]
    end

    define_method(:other_line) do |random|
      case random.rand(4)
      when 0 then (line = others[random.rand(others.size)]) && [line, :other, line]
      when 1 then [['', '# comment', '# six==1 \\', '   '][random.rand(4)], :nothing, nil]
      else (line = options[random.rand(options.size)]) && [line, :option, line]
      end
    end

    define_method(:bytes) do |random, lines|
      line_end = random.rand(8).zero? ? line_ends[random.rand(line_ends.size)] : "\n"
      text = lines.map(&:first).join(line_end) + (random.rand(4).zero? ? '' : line_end)
      case random.rand(20)
      when 0 then "\uFEFF#{text}".b
      when 1 then "# -*- coding: latin-1 -*-\n# caf\xE9\n".b + text.b
      when 2 then text.tr("\n", "\u2028").gsub("\\\u2028", "\\\n").b
      else text.b
      end
    end

    define_method(:change) do |random, lines|
      lines = lines.dup
      random.rand(1..2).times do
        at = random.rand(lines.size + 1)
        case random.rand(8)
        when 0, 1 then lines.delete_at(at)
        when 2 then lines.insert(at, package(random, parts(random, pick(random, packages))))
        when 3 then lines[at] = package(random, parts(random, pick(random, packages)))
        when 6, 7 # one part of a requirement changes
          at = lines.index { |l| l[1] == :name } || next
          key = pick(random, [:marker, :hashes, :hashes, :version])
          lines[at] = package(random, lines[at].last.merge(key => pick(random, { marker: markers, hashes: hashes + [[]], version: versions }[key])))
        when 4 then lines.insert(at, other_line(random))
        else lines = lines.shuffle(random: random)
        end
      end
      lines
    end

    def read_by_pip(lines, kind)
      lines.select { |l| l[1] == kind }.map(&:last)
    end

    # What pip does not see as a change, but a new venv would be different
    def silent_changes(old, new)
      both = old.group_by { |r| r[:name] }.map { |name, list| [list, new.select { |r| r[:name] == name }] }.reject { |_, list| list.empty? }
      changed = both.reject { |lists| lists.map { |l| l.map { |r| r[:marker].delete(' ') }.uniq.sort }.uniq.one? }
      # The installed file must be one that the new hashes allow, if the version is the same
      replaced = both.select do |before, after|
        after.any? do |r|
          same = before.select { |o| o[:version].delete(' ()') == r[:version].delete(' ()') }
          known = same.flat_map { |o| o[:hashes] }
          same.any? && r[:hashes].any? && (known.empty? || (known - r[:hashes]).any?)
        end
      end
      { 'marker' => changed, 'hash' => replaced }
    end

    it 'never misses a removed package, another file, a URL, a path, or a changed option, marker or hash' do
      labels = Hash.new(0)
      seed = ENV.fetch('MODEL_SEED', '1').to_i
      (ENV.fetch('MODEL_WALKS', '60').to_i * 50).times do |i|
        random = Random.new(seed + i)
        old = packages.sample(random.rand(1..5), random: random).map { |name| package(random, parts(random, name)) }
        old.insert(random.rand(old.size + 1), other_line(random)) if random.rand(3).zero?
        new = change(random, old)
        files = [bytes(random, old), bytes(random, new)]
        reason = blocker(*files)

        before, after = [old, new].map { |lines| read_by_pip(lines, :name) }
        removed = before.map { |r| r[:name] } - after.map { |r| r[:name] }
        same_options = [old, new].map { |lines| read_by_pip(lines, :option).uniq.sort }.uniq.one?
        forbidden = { 'removed' => removed, 'other' => read_by_pip(old + new, :other), 'options' => same_options ? [] : ['changed'] }
                    .merge(silent_changes(before, after)).reject { |_, v| v.empty? }
        raise "MODEL_SEED=#{seed + i}: the copy is allowed, but #{forbidden}: #{files.inspect}" if reason.nil? && forbidden.any?
        labels[reason.nil? ? 'allowed' : "refused: #{forbidden.keys.first || 'without need'}"] += 1
      end
      puts "    #{labels.sort_by { |_, n| -n }.map { |l| l.join(' ') }.join(', ')}"
      expect(labels.keys).to include('allowed', 'refused: removed', 'refused: other', 'refused: options', 'refused: marker', 'refused: hash')
      # A reader that refuses all files is safe, but has no use
      expect(labels['refused: without need']).to be < labels['allowed'] / 10
    end
  end
end
