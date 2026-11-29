require "db"
require "option_parser"
require "sqlite3"

def main
  local_pkg = nil.as(String?)
  target_dir = "/"
  remove_pkg = nil.as(String?)
  depends_arg = nil.as(String?)
  sync_mode = false
  clean_mode = false

  OptionParser.parse do |parser|
    parser.banner = "Usage: tape [options]"
    parser.on("-l PATH", "--local=PATH", "Install a local .tar.zst package") { |p| local_pkg = p }
    parser.on("-D DIR", "--dir=DIR", "Custom target root directory (default: /)") { |d| target_dir = d }
    parser.on("-r PKG", "--remove=PKG", "Remove an installed package") { |r| remove_pkg = r }
    parser.on("--depends=PKGS", "Comma-separated package dependencies for local install") { |d| depends_arg = d }
    parser.on("-S", "--sync", "Sync with remote package repositories from GitHub") { sync_mode = true }
    parser.on("-C", "--clean", "Clean downloaded synced caches") { clean_mode = true }
    parser.on("--help", "Show help options") do
      puts parser
      exit
    end
  end

  clean_target = target_dir == "/" ? "/" : target_dir.rstrip('/')
  clean_target = "./" if clean_target.empty? && target_dir.starts_with?(".")
  db_path = File.join(clean_target, "Tape", "pkg.db")
  extract_root = File.expand_path(clean_target)

  db = open_database(db_path)

  begin
    if pkg = local_pkg
      deps = parse_dependencies(depends_arg)
      install_local(pkg, clean_target, extract_root, db, deps)
    elsif pkg = remove_pkg
      remove_package(pkg, clean_target, extract_root, db)
    elsif sync_mode
      puts "==> [Sync] Syncing repository lists from GitHub... (To be implemented)"
    elsif clean_mode
      puts "==> [Clean] Cleaning downloaded sync caches... (To be implemented)"
    else
      puts "Error: No action specified. Use --help for usage information."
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

  db.exec <<-SQL
    PRAGMA foreign_keys = ON;

    CREATE TABLE IF NOT EXISTS packages (
      name TEXT PRIMARY KEY,
      version TEXT NOT NULL DEFAULT 'local',
      installed_at TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS package_files (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      package_name TEXT NOT NULL,
      file_path TEXT NOT NULL,
      FOREIGN KEY (package_name) REFERENCES packages(name) ON DELETE CASCADE
    );

    CREATE TABLE IF NOT EXISTS dependencies (
      package_name TEXT NOT NULL,
      depends_on TEXT NOT NULL,
      PRIMARY KEY (package_name, depends_on),
      FOREIGN KEY (package_name) REFERENCES packages(name) ON DELETE CASCADE
    );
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

def install_local(
  archive_path : String,
  display_target : String,
  extract_root : String,
  db : DB::Database,
  cli_deps : Array(String)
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
      "local",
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
