# frozen_string_literal: true

require "socket"
require "fileutils"
require "json"
require "digest"

module Malt
  # Homebrew prefix constant shared across services
  HOMEBREW_PREFIX = ENV["HOMEBREW_PREFIX"] || `brew --prefix`.chomp

  # Base service class providing common functionality for all services
  class BaseService
    # Global registry of malt-started service processes, shared across all
    # malt projects. `malt kill` only terminates processes recorded here,
    # after verifying each pid's identity against the stored pattern.
    # It lives under the user's home because HOMEBREW_PREFIX/var is
    # group-writable on a default install: anyone in that group could swap
    # the registry for one naming arbitrary pids.
    def self.registry_dirs
      return [ENV["MALT_REGISTRY_DIR"]] if ENV["MALT_REGISTRY_DIR"]

      malt_home = File.join(Dir.home, ".malt")
      [malt_home, File.join(malt_home, "pids")]
    end

    def self.registry_dir
      registry_dirs.last
    end

    # Services started before the registry moved recorded their pids here.
    # Entries are read (under the same ownership checks, which reject a
    # directory another account substituted) so `malt kill` can still reach
    # those processes, and are never written, so the directory drains itself.
    def self.legacy_registry_dir
      return nil if ENV["MALT_REGISTRY_DIR"]

      File.join(HOMEBREW_PREFIX, "var", "malt", "pids")
    end

    # Read all registry entries. Each entry is a Hash with "service",
    # "pattern", plus "pid" and/or "pid_file", and "_path" for its file.
    def self.registry_entries
      [registry_dir, legacy_registry_dir].compact.uniq.flat_map { |dir| registry_entries_in(dir) }
    end

    def self.registry_entries_in(dir)
      return [] unless Dir.exist?(dir)

      unless trusted_registry_path?(dir, &:directory?)
        warn "Warning: Ignoring #{dir}: the pid registry must be a directory owned by you and writable only by you."
        return []
      end

      Dir.glob(File.join(dir, "*.json")).filter_map do |path|
        next unless trusted_registry_path?(path, &:file?)

        entry = JSON.parse(read_registry_entry(path))
        next unless entry.is_a?(Hash)

        pattern = Array(entry["pattern"])
        next if pattern.empty? || pattern.any? { |p| !p.is_a?(String) || p.empty? }

        valid_pid = entry["pid"].is_a?(Integer) && entry["pid"].positive?
        valid_pid_file = entry["pid_file"].is_a?(String) && !entry["pid_file"].empty?
        next unless valid_pid || valid_pid_file

        entry.merge("_path" => path)
      rescue JSON::ParserError, SystemCallError
        nil
      end
    end

    # An entry another account can write is an arbitrary kill target, so the
    # path must be ours alone. lstat, so a symlink or a fifo fails the type
    # check instead of being followed.
    def self.trusted_registry_path?(path)
      stat = File.lstat(path)
      yield(stat) && stat.uid == Process.uid && (stat.mode & 0o022).zero?
    rescue SystemCallError
      false
    end

    def self.read_registry_entry(path)
      flags = File::RDONLY
      flags |= File::NOFOLLOW if File.const_defined?(:NOFOLLOW)
      File.open(path, flags, &:read)
    end

    # Record a malt-started process in the registry. `key` must be a stable
    # identifier (e.g. the pid file path) so the entry can be removed on stop.
    # Pass pid: for a known pid, pid_file: when the pid is read from a file.
    def register_process(service, key, expected_pattern, pid: nil, pid_file: nil)
      dirs = self.class.registry_dirs
      FileUtils.mkdir_p(dirs.last, mode: 0o700)
      # mkdir_p only applies the mode to newly created directories, so tighten
      # every level we own every time: a group-writable ~/.malt lets another
      # account replace pids/ wholesale
      dirs.each { |dir| File.chmod(0o700, dir) }
      entry = { "service" => service, "pattern" => Array(expected_pattern).map(&:to_s) }
      entry["pid"] = pid if pid
      entry["pid_file"] = pid_file if pid_file

      # Write via a sibling temp file and rename so a crash never leaves a
      # half-written entry that registry_entries would silently skip
      path = registry_entry_path(key)
      tmp_path = "#{path}.tmp.#{Process.pid}"
      File.write(tmp_path, JSON.generate(entry), perm: 0o600)
      File.rename(tmp_path, path)
    ensure
      FileUtils.rm_f(tmp_path) if tmp_path
    end

    def unregister_process(key)
      FileUtils.rm_f(registry_entry_path(key))
    end

    def registry_entry_path(key)
      File.join(self.class.registry_dir, "#{Digest::MD5.hexdigest(key)}.json")
    end

    # Create temporary config file with variable expansion
    def create_temp_config(config, config_path)
      create_temp_config_with_extras(config, config_path, {})
    end

    # Check if a port is already in use
    def port_in_use?(port)
      self.class.port_in_use?(port)
    end

    def self.port_in_use?(port)
      port = Integer(port) # Validate port is numeric
      if RUBY_PLATFORM =~ /darwin/
        system("lsof", "-i", ":#{port}", "-sTCP:LISTEN", out: File::NULL, err: File::NULL)
      else
        linux_port_in_use?(port)
      end
    end

    def self.linux_port_in_use?(port)
      # `ss` exits 0 even when nothing matches, so judge by its output instead.
      !IO.popen(["ss", "-tlnH", "sport", "=", ":#{port}"], err: File::NULL, &:read).to_s.strip.empty?
    rescue SystemCallError
      # `ss` (iproute2) is not installed: ask the port itself instead of assuming it is free.
      port_accepts_connections?(port)
    end

    def self.port_accepts_connections?(port)
      %w[127.0.0.1 ::1].any? do |host|
        Socket.tcp(host, port, connect_timeout: 0.5) { true }
      rescue SystemCallError, SocketError
        false
      end
    end

    def pid_running_from_file?(pid_file, expected_pattern: nil)
      pid = read_pid_file(pid_file)
      pid && pid_running?(pid) && pid_matches?(pid, expected_pattern)
    end

    def read_pid_file(pid_file)
      return nil unless File.exist?(pid_file)

      pid = File.read(pid_file).strip
      return nil if pid.empty?

      pid = Integer(pid)
      return nil unless pid.positive?

      pid
    rescue ArgumentError
      nil
    end

    def pid_running?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    def stop_pid_file(pid_file, label, timeout: 10, expected_pattern: nil)
      pid = read_pid_file(pid_file)
      unless pid
        puts "[Stopped] #{label} is not running"
        remove_stale_pid_file(pid_file)
        return false
      end

      unless pid_running?(pid)
        puts "[Stopped] #{label} is not running"
        remove_stale_pid_file(pid_file)
        return false
      end

      unless pid_matches?(pid, expected_pattern)
        warn "Warning: #{label} pid #{pid} does not match the expected process. Leaving it untouched."
        remove_stale_pid_file(pid_file)
        return false
      end

      puts "Stopping #{label}..."
      Process.kill("TERM", pid)
      wait_for_pid_stop(pid, timeout: timeout)

      if pid_running?(pid)
        warn "Warning: #{label} still running after SIGTERM, sending SIGKILL..."
        Process.kill("KILL", pid)
        wait_for_pid_stop(pid, timeout: 1)
      end

      if pid_running?(pid)
        warn "Warning: Failed to stop #{label}"
        return false
      end

      remove_stale_pid_file(pid_file)
      true
    rescue Errno::ESRCH
      remove_stale_pid_file(pid_file)
      false
    rescue Errno::EPERM => e
      warn "Warning: Failed to stop #{label}: #{e.message}"
      false
    end

    # nil means the command line could not be read at all (e.g. ps failed),
    # as opposed to false for a process that is genuinely something else
    def pid_matches?(pid, expected_pattern)
      return true if expected_pattern.nil?

      command = process_command(pid)
      return nil if command.nil?
      return false if command.empty?

      Array(expected_pattern).all? do |pattern|
        pattern.is_a?(Regexp) ? command.match?(pattern) : command.include?(pattern.to_s)
      end
    end

    def process_command(pid)
      IO.popen(["ps", "-p", pid.to_s, "-o", "command="], &:read).to_s.strip
    rescue SystemCallError
      nil
    end

    # SIGKILL pid together with the workers it forked. Services are spawned
    # with pgroup: true (or setsid themselves when daemonizing), so the
    # supervisor leads a process group that contains exactly its descendants.
    # A pid that does not lead a group is killed alone.
    def kill_process_group(pid)
      target = Process.getpgid(pid) == pid ? -pid : pid
      Process.kill("KILL", target)
    end

    def terminate_pid(pid, label, timeout: 1)
      return unless pid && pid_running?(pid)

      Process.kill("TERM", pid)
      wait_for_pid_stop(pid, timeout: timeout)
      Process.kill("KILL", pid) if pid_running?(pid)
    rescue Errno::ESRCH
      nil
    rescue Errno::EPERM => e
      warn "Warning: Failed to terminate #{label}: #{e.message}"
    end

    # Create temporary config file with extra variable substitutions
    def create_temp_config_with_extras(config, config_path, extra_vars = {})
      unless File.exist?(config_path)
        puts "Error: Configuration file not found: #{config_path}"
        return nil
      end

      # Set template variables
      template_vars = {
        "MALT_DIR" => config.malt_dir,
        "PROJECT_DIR" => config.project_dir,
        "PHP_VERSION" => config.php_version,
        "HOMEBREW_PREFIX" => HOMEBREW_PREFIX
      }

      # Debug output - check variable values
      if ENV["MALT_DEBUG"]
        puts "Template variables:"
        template_vars.each do |key, value|
          puts "  #{key}: #{value.inspect}"
        end
      end

      # Treat all absolute paths as strings to ensure they are properly replaced
      template_vars.each do |key, value|
        template_vars[key] = value.to_s unless value.nil?
      end

      # Merge in additional variables
      template_vars.merge!(extra_vars)

      # Temporary file path (in the same directory as the original)
      # Prevent .tmp.tmp by checking if path already ends with .tmp
      temp_path = config_path.end_with?(".tmp") ? config_path : "#{config_path}.tmp"

      # Read the original file and perform variable substitution
      begin
        content = File.read(config_path)

        # Optional debug output
        if ENV["MALT_DEBUG"]
          puts "Original config content:"
          puts content
          puts "Template variables:"
          template_vars.each do |key, value|
            puts "  #{key} => #{value}"
          end
        end

        # Variable substitution
        puts "Replacing template variables in content:" if ENV["MALT_DEBUG"]
        template_vars.each do |key, value|
          # {{VARIABLE}} style substitution
          if content.include?("{{#{key}}}")
            puts "  Replacing {{#{key}}} with '#{value}'" if ENV["MALT_DEBUG"]
            content = content.gsub("{{#{key}}}", value)
          elsif ENV["MALT_DEBUG"]
            puts "  Warning: No occurrence of {{#{key}}} found in content"
          end
        end

        # Optional debug output
        if ENV["MALT_DEBUG"]
          puts "Processed config content:"
          puts content
        end

        # Write to temporary file
        begin
          puts "Writing temporary file: #{temp_path}" if ENV["MALT_DEBUG"]
          File.write(temp_path, content)
          if File.exist?(temp_path)
            puts "Temporary file created successfully: #{temp_path}" if ENV["MALT_DEBUG"]
            puts "Content written: #{File.read(temp_path)}" if ENV["MALT_DEBUG"]
          elsif ENV["MALT_DEBUG"]
            puts "Warning: Temporary file was not created!"
          end
          temp_path
        rescue StandardError => e
          puts "Error writing temporary file: #{e.message}"
          puts e.backtrace.join("\n") if ENV["MALT_DEBUG"]
          nil
        end
      rescue StandardError => e
        puts "Error: Failed to create temporary config file: #{e.message}"
        nil
      end
    end

    # Helper method for DRY startup pattern with temp config
    # Yields the temp config path to the block and handles cleanup on failure
    def with_temp_config(config, config_path, extra_vars = {})
      temp_conf = if extra_vars.empty?
                    create_temp_config(config, config_path)
                  else
                    create_temp_config_with_extras(config, config_path, extra_vars)
                  end

      return nil if temp_conf.nil?

      yield temp_conf
    end

    # Wait for a process matching the pattern to terminate.
    # Sends SIGKILL as a fallback if SIGTERM doesn't work within the timeout.
    def wait_for_process_stop(pattern, timeout: 10)
      timeout.times do
        return unless system("pgrep", "-f", pattern, out: File::NULL, err: File::NULL)
        sleep 1
      end

      return unless system("pgrep", "-f", pattern, out: File::NULL, err: File::NULL)

      warn "Warning: #{pattern} still running after SIGTERM, sending SIGKILL..."
      system("pkill", "-9", "-f", pattern, out: File::NULL, err: File::NULL)
      sleep 1
    end

    def wait_for_pid_stop(pid, timeout: 10)
      (timeout * 10).times do
        return unless pid_running?(pid)

        sleep 0.1
      end
    end

    # Remove temporary config file
    def remove_temp_config(temp_path)
      FileUtils.rm(temp_path) if File.exist?(temp_path)
    end

    def remove_stale_pid_file(pid_file)
      FileUtils.rm_f(pid_file) unless ENV["MALT_DEBUG"]
    end

    # Remove all temporary files matching a pattern
    def cleanup_temp_files(config, pattern)
      temp_files = Dir.glob(File.join(config.conf_dir, pattern))
      temp_files.each do |file|
        puts "Cleaning up temporary file: #{file}" if ENV["MALT_DEBUG"]
        FileUtils.rm(file) if File.exist?(file)
      end
    end
  end
end
