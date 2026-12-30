# frozen_string_literal: true

# Python code to put before an inline script of the provider. It records calls in a file,
# one JSON list for each call.
module PythonShims
  # The calls that make a file durable: ["fsync", path, size] and ["replace", from, size, to]
  def self.disk(trace)
    <<~PYTHON
      import json, os
      _fsync, _replace, _trace = os.fsync, os.replace, open(#{trace.inspect}, 'w')
      def fsync(fd):
          print(json.dumps(['fsync', os.readlink('/proc/self/fd/%d' % fd), os.fstat(fd).st_size]), file=_trace, flush=True)
          _fsync(fd)
      def replace(a, b):
          print(json.dumps(['replace', a, os.path.getsize(a), b]), file=_trace, flush=True)
          _replace(a, b)
      os.fsync, os.replace = fsync, replace
    PYTHON
  end

  # A disk that loses the content of each file whose path matches, without an error
  def self.lossy_disk(pattern)
    <<~PYTHON
      import os, re
      _fsync = os.fsync
      def fsync(fd):
          _fsync(fd)
          if re.search(#{pattern.inspect}, os.readlink('/proc/self/fd/%d' % fd)):
              os.ftruncate(fd, 0)
      os.fsync = fsync
    PYTHON
  end

  # Records the seconds of each sleep, and does not sleep
  def self.sleep(trace)
    <<~PYTHON
      import time
      _trace = open(#{trace.inspect}, 'w')
      time.sleep = lambda s: print('[%g]' % s, file=_trace, flush=True)
    PYTHON
  end

  def self.calls(trace)
    File.readlines(trace).map { |l| JSON.parse(l) }
  end
end
