require "db"
require "file_utils"
require "http/client"
require "option_parser"
require "sqlite3"
require "random"

INDEX_URL = "https://github.com/toxichemicals/BoxD-Packages/raw/refs/heads/main/index.txt"

SCAN_SUBDIRS = [
  "bin",
  "sbin",
  "usr/bin",
  "usr/sbin",
  "lib",
  "lib64",
  "usr/lib",
  "usr/lib64",
  "usr/share",
]

struct RemotePackage
  getter name : String
  getter version : String
  getter url : String
  getter deps : Array(String)

  def initialize(@name : String, @version : String, @url : String, @deps : Array(String) = [] of String)
  end
end

struct Verbosity
  getter quiet : Bool
  getter loud : Bool

  def initialize(@quiet : Bool = false, @loud : Bool = false)
  end

  def info(msg : String)
    return if @quiet
    puts msg
  end

  def detail(msg : String)
    return if @quiet
    puts "  -> #{msg}"
  end

  def trace(msg : String)
    return unless @loud && !@quiet
    puts "  [loud] #{msg}"
  end
end

def shared_library_file?(path : String) : Bool
  base = File.basename(path)
  return true if base.includes?(".so") || base.ends_with?(".so")
  false
end

def main
  local_pkg = nil.as(String?)
  target_dir = "/"
  remove_pkg = nil.as(String?)
  depends_arg = nil.as(String?)
  sync_mode = false
  clean_mode = false
  force_mode = false
  quiet_mode = false
  loud_mode = false
  positional_args = [] of String

  parser = OptionParser.new do |p|
    p.banner = "Usage: tape [options] [package]"
    p.on("-l PATH", "--local=PATH", "Install a local .tar.zst package") { |val| local_pkg = val }
    p.on("-D DIR", "--dir=DIR", "Custom target root directory (default: /)") { |val| target_dir = val }
    p.on("-r PKG", "--remove=PKG", "Remove an installed package") { |val| remove_pkg = val }
    p.on("--depends=PKGS", "Comma-separated package dependencies for local install") { |val| depends_arg = val }
    p.on("-S", "--sync", "Sync index.txt from GitHub (optionally followed by a package name to install)") { sync_mode = true }
    p.on("-C", "--clean", "Clean downloaded synced caches") { clean_mode = true }
    p.on("-f", "--force", "Overwrite existing files during installation (still protects tape's own shared libraries)") { force_mode = true }
    p.on("-q", "--quiet", "Suppress informational output") { quiet_mode = true }
    p.on("--loud", "Print full ldd outputs and detailed package/library matching") { loud_mode = true }
    p.on("--help", "Show help options") do
      puts p
      exit
    end
    p.unknown_args do |args|
      positional_args.concat(args)
    end
  end

  parser.parse
  sync_pkg = positional_args.first? if sync_mode
  verbosity = Verbosity.new(quiet: quiet_mode, loud: loud_mode)

  clean_target = target_dir == "/" ? "/" : target_dir.rstrip('/')
  clean_target = "./" if clean_target.empty? && target_dir.starts_with?(".")
  tape_dir = File.join(clean_target, "Tape")
  db_path = File.join(tape_dir, "pkg.db")
  extract_root = File.expand_path(clean_target)

  verbosity.trace("Target dir: '#{target_dir}', normalized: '#{clean_target}', expanded root: '#{extract_root}'")
  verbosity.trace("Database path: '#{db_path}', force=#{force_mode}")

  db = open_database(db_path)

  begin
    if pkg = local_pkg
      deps = parse_dependencies(depends_arg)
      install_local(pkg, clean_target, extract_root, db, verbosity, deps, "local", force_mode)
    elsif pkg = remove_pkg
      remove_package(pkg, clean_target, extract_root, db, verbosity)
    elsif sync_mode
      sync_and_maybe_install(sync_pkg, clean_target, extract_root, tape_dir, db, verbosity, force_mode)
    elsif clean_mode
      clean_cache(tape_dir, verbosity)
    else
      STDERR.puts "Error: No action specified. Use --help for usage information."
      exit 1
    end
  ensure
    db.close
  end
end

def open_database(db_path : String) : DB::Database
  Dir.mkdir_p(File.dirname(db_path))
  abs_db_path = File.expand_path(db_path)
  db = DB.open("sqlite3://#{abs_db_path}")

  db.exec("PRAGMA foreign_keys = ON;")

  db.exec(<<-SQL)
    CREATE TABLE IF NOT EXISTS packages (
      name TEXT PRIMARY KEY,
      version TEXT NOT NULL DEFAULT 'local',
      installed_at TEXT NOT NULL
    )
  SQL

  db.exec(<<-SQL)
    CREATE TABLE IF NOT EXISTS package_files (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      package_name TEXT NOT NULL,
      file_path TEXT NOT NULL,
      FOREIGN KEY (package_name) REFERENCES packages(name) ON DELETE CASCADE
    )
  SQL

  db.exec(<<-SQL)
    CREATE TABLE IF NOT EXISTS dependencies (
      package_name TEXT NOT NULL,
      depends_on TEXT NOT NULL,
      PRIMARY KEY (package_name, depends_on),
      FOREIGN KEY (package_name) REFERENCES packages(name) ON DELETE CASCADE
    )
  SQL

  db
end

def parse_dependencies(depends_arg : String?) : Array(String)
  return [] of String unless depends_arg
  depends_arg.split(",").map(&.strip).reject(&.empty?).uniq
end

def read_archive_deps(archive_path : String) : Array(String)
  output = IO::Memory.new
  status = Process.run("tar", ["--zstd", "-xOf", archive_path, ".PKGDEPS"], output: output, error: Process::Redirect::Close)
  return [] of String unless status.success?

  output.to_s.lines.map(&.strip).reject { |line| line.empty? || line.starts_with?('#') }.uniq
end

def fetch_url_bytes(url : String, redirects_left : Int32 = 5) : Bytes
  raise "Too many redirects while fetching #{url}" if redirects_left <= 0

  uri = URI.parse(url)
  raise "Invalid URL: #{url}" unless uri.host

  response = HTTP::Client.get(uri)
  if response.status_code >= 300 && response.status_code < 400
    location = response.headers["Location"]?
    raise "Redirect with no Location header for #{url}" unless location
    next_url = URI.parse(url).resolve(location).to_s
    return fetch_url_bytes(next_url, redirects_left - 1)
  end

  unless response.success?
    raise "HTTP #{response.status_code} when fetching #{url}"
  end

  response.body.to_slice
end

def parse_index_header(header : String) : Tuple(String, Array(String))
  trimmed = header.strip
  if match = trimmed.match(/^([^\[\s]+)\s*\[([^\]]*)\]\s*$/)
    pkg_name = match[1].strip
    bracket_body = match[2].strip
    deps = [] of String

    if !bracket_body.empty?
      bracket_body.split(";").each do |clause|
        clause_trimmed = clause.strip
        next if clause_trimmed.empty?
        if kv = clause_trimmed.split("=", 2)
          key = kv[0].strip.downcase
          val = kv[1].strip
          if key == "dep" || key == "deps"
            deps.concat(val.split(",").map(&.strip).reject(&.empty?))
          end
        end
      end
    end

    return {pkg_name, deps.uniq}
  end

  {trimmed, [] of String}
end

def parse_index_content(content : String) : Hash(String, RemotePackage)
  packages = {} of String => RemotePackage

  content.each_line do |raw_line|
    line = raw_line.strip
    next if line.empty? || line.starts_with?("#")

    parts = line.split(">", 2)
    next unless parts.size == 2

    pkg_name, deps = parse_index_header(parts[0])
    rhs = parts[1].strip
    next if pkg_name.empty? || rhs.empty?

    fields = rhs.split("|").map(&.strip)
    version = "latest"
    url = ""

    if fields.size == 1
      url = fields[0]
    elsif fields.size >= 2
      version = fields[0].empty? ? "latest" : fields[0]
      url = fields[1]
      if fields.size >= 3 && !fields[2].empty?
        deps.concat(fields[2].split(",").map(&.strip).reject(&.empty?))
        deps = deps.uniq
      end
    end

    next if url.empty?
    packages[pkg_name] = RemotePackage.new(pkg_name, version, url, deps)
  end

  packages
end

def package_installed?(pkg_name : String, db : DB::Database) : Bool
  db.scalar("SELECT COUNT(*) FROM packages WHERE name = ?", pkg_name).as(Int64) > 0
end

def resolve_install_plan(
  pkg_name : String,
  index_map : Hash(String, RemotePackage),
  db : DB::Database,
  verbosity : Verbosity,
  visiting : Set(String) = Set(String).new,
  queued : Set(String) = Set(String).new,
  plan : Array(RemotePackage) = [] of RemotePackage
) : Array(RemotePackage)
  if visiting.includes?(pkg_name)
    STDERR.puts "Error: Dependency cycle detected involving '#{pkg_name}'."
    exit 1
  end

  if package_installed?(pkg_name, db)
    verbosity.trace("Dependency '#{pkg_name}' is already installed; skipping.")
    return plan
  end

  remote = index_map[pkg_name]?
  unless remote
    STDERR.puts "Error: Unresolved dependency or unknown package '#{pkg_name}' in index."
    exit 1
  end

  visiting.add(pkg_name)
  verbosity.trace("Resolving dependencies for '#{pkg_name}': #{remote.deps.inspect}")

  remote.deps.each do |dep_name|
    resolve_install_plan(dep_name, index_map, db, verbosity, visiting, queued, plan)
  end

  visiting.delete(pkg_name)

  unless queued.includes?(pkg_name)
    queued.add(pkg_name)
    plan << remote
  end

  plan
end

def download_remote_package(
  remote : RemotePackage,
  cache_dir : String,
  verbosity : Verbosity
) : String
  uri = URI.parse(remote.url)
  archive_name = File.basename(uri.path || "")
  archive_name = "#{remote.name}.tar.zst" if archive_name.empty?
  cached_archive = File.join(cache_dir, archive_name)

  verbosity.info("==> Downloading '#{remote.name}' (#{remote.version}) from #{remote.url}...")
  begin
    archive_bytes = fetch_url_bytes(remote.url)
    File.write(cached_archive, archive_bytes)
  rescue ex
    STDERR.puts "Error: Failed to download '#{remote.name}': #{ex.message}"
    exit 1
  end

  cached_archive
end

def sync_and_maybe_install(
  pkg_name : String?,
  display_target : String,
  extract_root : String,
  tape_dir : String,
  db : DB::Database,
  verbosity : Verbosity,
  force : Bool = false
)
  verbosity.info("==> [Sync] Fetching index from #{INDEX_URL}...")

  index_bytes = begin
    fetch_url_bytes(INDEX_URL)
  rescue ex
    STDERR.puts "Error: Failed to sync index.txt: #{ex.message}"
    exit 1
  end

  Dir.mkdir_p(tape_dir)
  cached_index_path = File.join(tape_dir, "index.txt")
  File.write(cached_index_path, index_bytes)

  index_map = parse_index_content(String.new(index_bytes))
  verbosity.info("==> [Sync] Cached #{index_map.size} package(s) to #{cached_index_path}.")
  index_map.each do |name, pkg|
    verbosity.trace("Index entry: pkg='#{name}' version='#{pkg.version}' url='#{pkg.url}' deps=#{pkg.deps.inspect}")
  end

  return unless target_pkg = pkg_name

  verbosity.trace("Matching requested package '#{target_pkg}' against synced index...")
  unless index_map.has_key?(target_pkg)
    STDERR.puts "Error: Package '#{target_pkg}' not found in remote index."
    exit 1
  end

  install_plan = resolve_install_plan(target_pkg, index_map, db, verbosity)
  verbosity.detail("Resolved install order: #{install_plan.map(&.name).join(" -> ")}")

  cache_dir = File.join(tape_dir, "cache")
  Dir.mkdir_p(cache_dir)

  install_plan.each do |remote|
    cached_archive = download_remote_package(remote, cache_dir, verbosity)
    install_local(cached_archive, display_target, extract_root, db, verbosity, remote.deps, remote.version, force)
  end
end

def clean_cache(tape_dir : String, verbosity : Verbosity)
  cache_dir = File.join(tape_dir, "cache")
  cached_index = File.join(tape_dir, "index.txt")

  verbosity.info("==> [Clean] Cleaning downloaded sync caches...")
  FileUtils.rm_rf(cache_dir) if Dir.exists?(cache_dir)
  File.delete(cached_index) if File.exists?(cached_index)
  verbosity.info("==> [Clean] Done.")
end

def collect_self_protected_libraries(extract_root : String, verbosity : Verbosity) : Set(String)
  self_libs = Set(String).new

  exe_candidates = [] of String
  if exe = Process.executable_path
    exe_candidates << exe
  end
  exe_candidates << "/proc/self/exe" if File.exists?("/proc/self/exe")

  target_exe = exe_candidates.find { |p| File.exists?(p) }
  return self_libs unless target_exe

  stdout_buf = IO::Memory.new
  status = Process.run("ldd", [target_exe], output: stdout_buf, error: Process::Redirect::Close)
  return self_libs unless status.success?

  stdout_buf.to_s.each_line do |line|
    trimmed = line.strip
    next if trimmed.empty?

    raw_path = if match = trimmed.match(/=>\s+(\/[^\s]+)/)
                 match[1]
               elsif match = trimmed.match(/^(\/[^\s]+)\s+\(0x/)
                 match[1]
               end

    next unless raw_path
    register_library_path(raw_path, extract_root, self_libs, verbosity)
  end

  verbosity.trace("Protected #{self_libs.size} shared library path(s) used by tape itself.")
  self_libs
end

def protected_by_tape?(dest_path : String, self_libs : Set(String)) : Bool
  expanded = File.expand_path(dest_path)
  return true if self_libs.includes?(expanded)

  begin
    real = File.realpath(expanded)
    return true if self_libs.includes?(real)
  rescue
  end

  false
end

def install_local(
  archive_path : String,
  display_target : String,
  extract_root : String,
  db : DB::Database,
  verbosity : Verbosity,
  cli_deps : Array(String) = [] of String,
  version : String = "local",
  force : Bool = false
)
  unless File.exists?(archive_path)
    STDERR.puts "Error: Package archive '#{archive_path}' not found."
    exit 1
  end

  pkg_filename = File.basename(archive_path)
  pkg_name = pkg_filename.chomp(".tar.zst").sub(/\.tar$/, "")

  archive_deps = read_archive_deps(archive_path)
  all_deps = (archive_deps + cli_deps).uniq
  verbosity.trace("Package '#{pkg_name}' dependencies: #{all_deps.inspect}")

  missing_deps = all_deps.reject do |dep|
    installed = package_installed?(dep, db)
    verbosity.trace("Checking dependency '#{dep}' in pkg.db -> #{installed ? "installed" : "MISSING"}")
    installed
  end

  unless missing_deps.empty?
    STDERR.puts "Error: Cannot install '#{pkg_name}'. Missing dependencies: #{missing_deps.join(", ")}"
    exit 1
  end

  verbosity.info("==> Installing local package '#{pkg_name}' into target root: #{display_target}#{force ? " (--force)" : ""}...")

  self_libs = collect_self_protected_libraries(extract_root, verbosity)

  stage_dir = File.join(Dir.tempdir, "tape-stage-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(stage_dir)

  begin
    extract_status = Process.run("tar", ["--zstd", "-xf", archive_path, "-C", stage_dir])
    unless extract_status.success?
      STDERR.puts "Error: Failed to extract package archive."
      exit 1
    end

    Dir.mkdir_p(extract_root)
    installed_files = [] of String

    # First pass: directories
    walk_staged_entries(stage_dir) do |rel_path, staged_path, info|
      next unless info.directory?
      dest_path = File.join(extract_root, rel_path)
      Dir.mkdir_p(dest_path) unless Dir.exists?(dest_path)
      installed_files << rel_path
    end

    # Second pass: files and symlinks
    walk_staged_entries(stage_dir) do |rel_path, staged_path, info|
      next if info.directory?
      dest_path = File.join(extract_root, rel_path)
      Dir.mkdir_p(File.dirname(dest_path))

      if protected_by_tape?(dest_path, self_libs)
        verbosity.detail("Skipped overwriting tape shared library: #{rel_path}")
        next
      end

      already_exists = File.exists?(dest_path) || File.symlink?(dest_path)
      if already_exists && !force
        verbosity.detail("Skipped existing file (use --force to overwrite): #{rel_path}")
        next
      end

      FileUtils.rm_rf(dest_path) if already_exists
      if info.symlink?
        link_target = File.readlink(staged_path)
        File.symlink(link_target, dest_path)
      else
        FileUtils.cp(staged_path, dest_path)
        File.chmod(dest_path, info.permissions)
      end

      verbosity.trace("Installed '#{rel_path}' -> '#{dest_path}'")
      installed_files << rel_path
    end

    db.transaction do |tx|
      conn = tx.connection
      conn.exec(
        "INSERT OR REPLACE INTO packages (name, version, installed_at) VALUES (?, ?, ?)",
        pkg_name,
        version,
        Time.utc.to_rfc3339
      )
      conn.exec("DELETE FROM package_files WHERE package_name = ?", pkg_name)
      conn.exec("DELETE FROM dependencies WHERE package_name = ?", pkg_name)

      installed_files.uniq.each do |rel_path|
        conn.exec(
          "INSERT INTO package_files (package_name, file_path) VALUES (?, ?)",
          pkg_name,
          rel_path
        )
      end

      all_deps.each do |dep|
        conn.exec(
          "INSERT OR IGNORE INTO dependencies (package_name, depends_on) VALUES (?, ?)",
          pkg_name,
          dep
        )
      end
    end

    verbosity.info("==> Successfully installed #{pkg_name}!")
  ensure
    FileUtils.rm_rf(stage_dir) if Dir.exists?(stage_dir)
  end
end

def walk_staged_entries(stage_dir : String, &block : String, String, File::Info ->)
  stack = [stage_dir]
  while current = stack.pop?
    entries = begin
      Dir.entries(current)
    rescue
      next
    end

    entries.sort.each do |entry|
      next if entry == "." || entry == ".."
      staged_path = File.join(current, entry)
      rel_path = staged_path.lchop(stage_dir).lstrip('/')
      next if rel_path.empty?

      info = begin
        File.info(staged_path, follow_symlinks: false)
      rescue
        next
      end

      if info.directory?
        yield rel_path, staged_path, info
        stack << staged_path
      elsif info.file? || info.symlink?
        yield rel_path, staged_path, info
      end
    end
  end
end

def elf_file?(path : String) : Bool
  return false unless File.file?(path)
  File.open(path, "rb") do |f|
    magic = Bytes.new(4)
    bytes_read = f.read(magic)
    return bytes_read == 4 && magic[0] == 0x7f && magic[1] == 'E'.ord && magic[2] == 'L'.ord && magic[3] == 'F'.ord
  end
rescue
  false
end

def collect_binaries_in_dir(
  dir_path : String,
  skip_set : Set(String),
  seen_paths : Set(String),
  binaries : Array(String),
  verbosity : Verbosity
)
  unless Dir.exists?(dir_path)
    verbosity.trace("Skipping missing directory: #{dir_path}")
    return
  end

  verbosity.trace("Walking directory for binaries & libraries: #{dir_path}")
  stack = [dir_path]
  while current = stack.pop?
    entries = begin
      Dir.entries(current)
    rescue ex
      verbosity.trace("Could not read '#{current}': #{ex.message}")
      next
    end

    entries.each do |entry|
      next if entry == "." || entry == ".."
      full = File.join(current, entry)
      expanded = File.expand_path(full)

      if skip_set.includes?(expanded)
        verbosity.trace("Skipping candidate removal path during scan: #{expanded}")
        next
      end

      next if seen_paths.includes?(expanded)

      info = begin
        File.info(full, follow_symlinks: false)
      rescue
        next
      end

      if info.directory?
        stack << full
      elsif info.file? || info.symlink?
        seen_paths.add(expanded)
        if elf_file?(full)
          if shared_library_file?(full)
            verbosity.info("Found library [#{full}]")
          else
            verbosity.info("Found binary [#{full}]")
          end
          binaries << full
        end
      end
    end
  end
end

def collect_target_binaries(extract_root : String, skip_set : Set(String), verbosity : Verbosity) : Array(String)
  binaries = [] of String
  seen_paths = Set(String).new

  SCAN_SUBDIRS.each do |subdir|
    target_subdir = File.join(extract_root, subdir)
    collect_binaries_in_dir(target_subdir, skip_set, seen_paths, binaries, verbosity)
  end

  binaries.sort!
end

def register_library_path(
  raw_path : String,
  extract_root : String,
  protected_libs : Set(String),
  verbosity : Verbosity
)
  return if raw_path.empty? || raw_path.starts_with?("linux-vdso") || raw_path.starts_with?("linux-gate")
  return unless raw_path.starts_with?("/")

  expanded = File.expand_path(raw_path)
  protected_libs.add(expanded)
  verbosity.trace("Protecting library path: #{expanded}")

  root_prefix = extract_root == "/" ? "/" : "#{extract_root}/"
  if expanded.starts_with?(root_prefix)
    rel = expanded.sub(root_prefix, "")
    root_mapped = File.expand_path(File.join(extract_root, rel))
    protected_libs.add(root_mapped)
    verbosity.trace("Protecting root-mapped library path: #{root_mapped}")
  elsif extract_root != "/"
    mapped_in_root = File.expand_path(File.join(extract_root, raw_path.lstrip('/')))
    if File.exists?(mapped_in_root)
      protected_libs.add(mapped_in_root)
      verbosity.trace("Protecting target-root library path: #{mapped_in_root}")
    end
  end

  begin
    real = File.realpath(expanded)
    protected_libs.add(real)
    verbosity.trace("Protecting real library target: #{real}") if real != expanded
  rescue
  end
end

def collect_protected_libraries(
  extract_root : String,
  candidate_removals : Set(String),
  verbosity : Verbosity
) : Set(String)
  protected_libs = Set(String).new
  binaries = collect_target_binaries(extract_root, candidate_removals, verbosity)

  verbosity.detail("Scanning #{binaries.size} binary/library file(s) in #{SCAN_SUBDIRS.join(", ")} with ldd (taking our time)...")
  sleep 0.25.seconds

  binaries.each do |bin_path|
    sleep 0.03.seconds
    stdout_buf = IO::Memory.new
    stderr_buf = IO::Memory.new
    status = Process.run("ldd", [bin_path], output: stdout_buf, error: stderr_buf)

    if verbosity.loud && !verbosity.quiet
      puts "  [loud] --- ldd output for #{bin_path} (exit=#{status.exit_code}) ---"
      stdout_buf.to_s.each_line do |line|
        puts "  [loud]   #{line}"
      end
      stderr_buf.to_s.each_line do |err_line|
        puts "  [loud]   [stderr] #{err_line}"
      end
    end

    next unless status.success?

    stdout_buf.to_s.each_line do |line|
      trimmed = line.strip
      next if trimmed.empty?

      if match = trimmed.match(/=>\s+(\/[^\s]+)/)
        register_library_path(match[1], extract_root, protected_libs, verbosity)
      elsif match = trimmed.match(/^(\/[^\s]+)\s+\(0x/)
        register_library_path(match[1], extract_root, protected_libs, verbosity)
      end
    end
  end

  protected_libs
end

def remove_package(
  pkg_name : String,
  display_target : String,
  extract_root : String,
  db : DB::Database,
  verbosity : Verbosity
)
  verbosity.info("==> Removing package '#{pkg_name}' from target root: #{display_target}...")
  sleep 0.4.seconds

  verbosity.detail("Step 1/5: Checking whether package '#{pkg_name}' exists in package database...")
  verbosity.trace("SQL query: SELECT COUNT(*) FROM packages WHERE name = '#{pkg_name}'")
  exists = db.scalar("SELECT COUNT(*) FROM packages WHERE name = ?", pkg_name).as(Int64) > 0
  unless exists
    STDERR.puts "Error: Package '#{pkg_name}' is not recorded as installed in #{display_target}."
    exit 1
  end
  verbosity.trace("Matched installed package '#{pkg_name}' in database.")

  verbosity.detail("Step 2/5: Checking reverse dependencies so installed dependents are not broken...")
  dependents = [] of String
  db.query(
    "SELECT package_name FROM dependencies WHERE depends_on = ? AND package_name != ? ORDER BY package_name",
    pkg_name,
    pkg_name
  ) do |rs|
    rs.each do
      dep_pkg = rs.read(String)
      verbosity.trace("Package '#{dep_pkg}' depends on '#{pkg_name}'")
      dependents << dep_pkg
    end
  end

  unless dependents.empty?
    STDERR.puts "Error: Cannot remove '#{pkg_name}'. Required by installed packages: #{dependents.join(", ")}"
    exit 1
  end
  verbosity.trace("No installed packages depend on '#{pkg_name}'.")

  verbosity.detail("Step 3/5: Loading tracked file list for '#{pkg_name}' from package_files...")
  files = [] of String
  db.query("SELECT file_path FROM package_files WHERE package_name = ? ORDER BY id DESC", pkg_name) do |rs|
    rs.each do
      files << rs.read(String)
    end
  end
  verbosity.trace("Loaded #{files.size} tracked file entry(s) for '#{pkg_name}'.")

  candidate_removals = Set(String).new
  files.each do |rel_path|
    next if rel_path == "." || rel_path == "./"
    clean_rel = rel_path.sub(/^\.\//, "")
    full_path = File.expand_path(File.join(extract_root, clean_rel))
    candidate_removals.add(full_path)
    verbosity.trace("Candidate removal path: #{full_path}")
  end

  verbosity.detail("Step 4/5: Discovering binaries & libraries and auditing shared library dependencies with ldd...")
  protected_libs = collect_protected_libraries(extract_root, candidate_removals, verbosity)
  verbosity.detail("Protected #{protected_libs.size} shared library path(s) still needed by binaries.")
  sleep 0.35.seconds

  verbosity.detail("Step 5/5: Removing unreferenced package files, cleaning empty directories, and updating database...")
  files.each do |rel_path|
    next if rel_path == "." || rel_path == "./"

    clean_rel = rel_path.sub(/^\.\//, "")
    full_path = File.expand_path(File.join(extract_root, clean_rel))
    verbosity.trace("Evaluating tracked path '#{clean_rel}' -> '#{full_path}'")

    if File.file?(full_path) || File.symlink?(full_path)
      real_target = begin
        File.realpath(full_path)
      rescue
        full_path
      end

      matched_full = protected_libs.includes?(full_path)
      matched_real = protected_libs.includes?(real_target)
      verbosity.trace("Protection check for '#{clean_rel}': full_match=#{matched_full}, real_match=#{matched_real} (real='#{real_target}')")

      if matched_full || matched_real
        verbosity.detail("Kept shared library (in use): #{clean_rel}")
        sleep 0.05.seconds
        next
      end

      File.delete(full_path)
      verbosity.detail("Removed file: #{clean_rel}")
      sleep 0.05.seconds
    elsif Dir.exists?(full_path)
      if Dir.children(full_path).empty?
        Dir.delete(full_path)
        verbosity.detail("Removed directory: #{clean_rel}")
        sleep 0.05.seconds
      else
        verbosity.trace("Directory not empty, keeping: #{clean_rel}")
      end
    else
      verbosity.trace("Path already absent on disk, skipping: #{clean_rel}")
    end
  end

  verbosity.trace("Deleting package record '#{pkg_name}' from SQLite packages table...")
  db.exec("DELETE FROM packages WHERE name = ?", pkg_name)
  verbosity.info("==> Successfully removed #{pkg_name}!")
end

main
