require "db"
require "file_utils"
require "http/client"
require "option_parser"
require "sqlite3"

INDEX_URL = "https://github.com/toxichemicals/BoxD-Packages/raw/refs/heads/main/index.txt"

struct RemotePackage
  getter name : String
  getter version : String
  getter url : String
  getter deps : Array(String)

  def initialize(@name : String, @version : String, @url : String, @deps : Array(String) = [] of String)
  end
end

def main
  local_pkg = nil.as(String?)
  target_dir = "/"
  remove_pkg = nil.as(String?)
  depends_arg = nil.as(String?)
  sync_mode = false
  clean_mode = false
  positional_args = [] of String

  parser = OptionParser.new do |p|
    p.banner = "Usage: tape [options] [package]"
    p.on("-l PATH", "--local=PATH", "Install a local .tar.zst package") { |val| local_pkg = val }
    p.on("-D DIR", "--dir=DIR", "Custom target root directory (default: /)") { |val| target_dir = val }
    p.on("-r PKG", "--remove=PKG", "Remove an installed package") { |val| remove_pkg = val }
    p.on("--depends=PKGS", "Comma-separated package dependencies for local install") { |val| depends_arg = val }
    p.on("-S", "--sync", "Sync index.txt from GitHub (optionally followed by a package name to install)") { sync_mode = true }
    p.on("-C", "--clean", "Clean downloaded synced caches") { clean_mode = true }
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

  clean_target = target_dir == "/" ? "/" : target_dir.rstrip('/')
  clean_target = "./" if clean_target.empty? && target_dir.starts_with?(".")
  tape_dir = File.join(clean_target, "Tape")
  db_path = File.join(tape_dir, "pkg.db")
  extract_root = File.expand_path(clean_target)

  db = open_database(db_path)

  begin
    if pkg = local_pkg
      deps = parse_dependencies(depends_arg)
      install_local(pkg, clean_target, extract_root, db, deps)
    elsif pkg = remove_pkg
      remove_package(pkg, clean_target, extract_root, db)
    elsif sync_mode
      sync_and_maybe_install(sync_pkg, clean_target, extract_root, tape_dir, db)
    elsif clean_mode
      clean_cache(tape_dir)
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

def parse_index_content(content : String) : Hash(String, RemotePackage)
  packages = {} of String => RemotePackage

  content.each_line do |raw_line|
    line = raw_line.strip
    next if line.empty? || line.starts_with?("#")

    parts = line.split(">", 2)
    next unless parts.size == 2

    pkg_name = parts[0].strip
    rhs = parts[1].strip
    next if pkg_name.empty? || rhs.empty?

    fields = rhs.split("|").map(&.strip)
    version = "latest"
    url = ""
    deps = [] of String

    if fields.size == 1
      url = fields[0]
    elsif fields.size >= 2
      version = fields[0].empty? ? "latest" : fields[0]
      url = fields[1]
      if fields.size >= 3 && !fields[2].empty?
        deps = fields[2].split(",").map(&.strip).reject(&.empty?).uniq
      end
    end

    next if url.empty?
    packages[pkg_name] = RemotePackage.new(pkg_name, version, url, deps)
  end

  packages
end

def sync_and_maybe_install(
  pkg_name : String?,
  display_target : String,
  extract_root : String,
  tape_dir : String,
  db : DB::Database
)
  puts "==> [Sync] Fetching index from #{INDEX_URL}..."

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
  puts "==> [Sync] Cached #{index_map.size} package(s) to #{cached_index_path}."

  return unless target_pkg = pkg_name

  remote = index_map[target_pkg]?
  unless remote
    STDERR.puts "Error: Package '#{target_pkg}' not found in remote index."
    exit 1
  end

  cache_dir = File.join(tape_dir, "cache")
  Dir.mkdir_p(cache_dir)

  uri = URI.parse(remote.url)
  archive_name = File.basename(uri.path || "")
  archive_name = "#{remote.name}.tar.zst" if archive_name.empty?
  cached_archive = File.join(cache_dir, archive_name)

  puts "==> Downloading '#{remote.name}' (#{remote.version}) from #{remote.url}..."
  begin
    archive_bytes = fetch_url_bytes(remote.url)
    File.write(cached_archive, archive_bytes)
  rescue ex
    STDERR.puts "Error: Failed to download '#{remote.name}': #{ex.message}"
    exit 1
  end

  install_local(cached_archive, display_target, extract_root, db, remote.deps, remote.version)
end

def clean_cache(tape_dir : String)
  cache_dir = File.join(tape_dir, "cache")
  cached_index = File.join(tape_dir, "index.txt")

  puts "==> [Clean] Cleaning downloaded sync caches..."
  FileUtils.rm_rf(cache_dir) if Dir.exists?(cache_dir)
  File.delete(cached_index) if File.exists?(cached_index)
  puts "==> [Clean] Done."
end

def install_local(
  archive_path : String,
  display_target : String,
  extract_root : String,
  db : DB::Database,
  cli_deps : Array(String) = [] of String,
  version : String = "local"
)
  unless File.exists?(archive_path)
    STDERR.puts "Error: Package archive '#{archive_path}' not found."
    exit 1
  end

  pkg_filename = File.basename(archive_path)
  pkg_name = pkg_filename.chomp(".tar.zst").sub(/\.tar$/, "")

  archive_deps = read_archive_deps(archive_path)
  all_deps = (archive_deps + cli_deps).uniq

  missing_deps = all_deps.reject do |dep|
    db.scalar("SELECT COUNT(*) FROM packages WHERE name = ?", dep).as(Int64) > 0
  end

  unless missing_deps.empty?
    STDERR.puts "Error: Cannot install '#{pkg_name}'. Missing dependencies: #{missing_deps.join(", ")}"
    exit 1
  end

  puts "==> Installing local package '#{pkg_name}' into target root: #{display_target}..."

  file_list_output = IO::Memory.new
  status = Process.run("tar", ["--zstd", "-tf", archive_path], output: file_list_output)
  unless status.success?
    STDERR.puts "Error: Failed to read package contents."
    exit 1
  end

  files = file_list_output.to_s.split("\n").map(&.strip).reject(&.empty?)

  Dir.mkdir_p(extract_root)
  extract_status = Process.run("tar", ["--zstd", "-xf", archive_path, "-C", extract_root])
  unless extract_status.success?
    STDERR.puts "Error: Failed to extract package into #{display_target}."
    exit 1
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

    files.each do |rel_path|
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

  puts "==> Successfully installed #{pkg_name}!"
end

def remove_package(
  pkg_name : String,
  display_target : String,
  extract_root : String,
  db : DB::Database
)
  exists = db.scalar("SELECT COUNT(*) FROM packages WHERE name = ?", pkg_name).as(Int64) > 0
  unless exists
    STDERR.puts "Error: Package '#{pkg_name}' is not recorded as installed in #{display_target}."
    exit 1
  end

  dependents = [] of String
  db.query(
    "SELECT package_name FROM dependencies WHERE depends_on = ? AND package_name != ? ORDER BY package_name",
    pkg_name,
    pkg_name
  ) do |rs|
    rs.each do
      dependents << rs.read(String)
    end
  end

  unless dependents.empty?
    STDERR.puts "Error: Cannot remove '#{pkg_name}'. Required by installed packages: #{dependents.join(", ")}"
    exit 1
  end

  puts "==> Removing package '#{pkg_name}' from target root: #{display_target}..."

  files = [] of String
  db.query("SELECT file_path FROM package_files WHERE package_name = ? ORDER BY id DESC", pkg_name) do |rs|
    rs.each do
      files << rs.read(String)
    end
  end

  files.each do |rel_path|
    next if rel_path == "." || rel_path == "./"

    clean_rel = rel_path.sub(/^\.\//, "")
    full_path = File.join(extract_root, clean_rel)

    if File.file?(full_path) || File.symlink?(full_path)
      File.delete(full_path)
      print "  -> Removed file: #{clean_rel}\n"
    elsif Dir.exists?(full_path)
      if Dir.children(full_path).empty?
        Dir.delete(full_path)
        print "  -> Removed directory: #{clean_rel}\n"
      end
    end
  end

  db.exec("DELETE FROM packages WHERE name = ?", pkg_name)
  puts "==> Successfully removed #{pkg_name}!"
end

main
