#!/usr/bin/ruby
# Refresh a V2Ray Base64 URI subscription into sing-box VLESS outbounds.
# This updater intentionally supports the currently supplied VLESS + Reality
# + TCP + Vision feed only; unknown formats fail closed without replacing config.

require "base64"
require "digest"
require "fileutils"
require "json"
require "open3"
require "time"
require "uri"

CONFIG_PATH = ENV.fetch("SINGBOX_CONFIG", File.expand_path("~/Library/Application Support/sing-box/config.json"))
URL_FILE = ENV.fetch("SINGBOX_SUBSCRIPTION_FILE", File.expand_path("~/.config/sing-box/blanc-subscription.url"))
SING_BOX = ENV.fetch("SINGBOX_BIN", "/usr/local/bin/sing-box")
LAUNCHD_SERVICE = ENV.fetch("SINGBOX_LAUNCHD_SERVICE", "gui/#{Process.uid}/com.codex.sing-box")
TAG_PREFIX = "blanc-sub-"
ALLOWED_HOST = "8e57c848.blanc0mba.link"

def log(message)
  puts "[#{Time.now.strftime("%Y-%m-%d %H:%M:%S %z")}] #{message}"
end

def subscription_url
  value = ENV["SINGBOX_SUBSCRIPTION_URL"]
  value = File.read(URL_FILE).strip if value.nil? || value.empty?
  uri = URI.parse(value)
  abort "subscription URL rejected: expected HTTPS provider URL" unless uri.scheme == "https" && uri.host == ALLOWED_HOST && uri.userinfo.nil?
  value
rescue Errno::ENOENT
  abort "subscription URL file is missing"
rescue URI::InvalidURIError
  abort "subscription URL is invalid"
end

def fetch_subscription(url)
  body, _error, status = Open3.capture3(
    "/usr/bin/curl", "--fail", "--silent", "--show-error", "--location",
    "--max-time", "30", "--max-filesize", "2000000", url
  )
  abort "subscription download failed (curl exit #{status.exitstatus || "signal"})" unless status.success?
  abort "subscription response is empty or too large" if body.empty? || body.bytesize > 2_000_000
  body
end

def decode_lines(body)
  candidates = [body]
  decoded = Base64.decode64(body.gsub(/\s+/, ""))
  candidates.unshift(decoded) if decoded.include?("://")
  result = candidates.find { |text| text.lines.any? { |line| line.strip.start_with?("vless://") } }
  abort "subscription does not contain VLESS URI entries" unless result
  result.lines.map(&:strip).reject(&:empty?)
end

def convert_node(line)
  uri = URI.parse(line)
  abort "unsupported subscription protocol" unless uri.scheme == "vless"
  query = URI.decode_www_form(uri.query.to_s).to_h
  required = %w[security type flow sni fp pbk]
  abort "VLESS entry is missing required fields" unless uri.userinfo && uri.host && uri.port && required.all? { |key| query[key] }
  unless query["security"] == "reality" && query["type"] == "tcp" && query["flow"] == "xtls-rprx-vision"
    abort "unsupported VLESS security, transport, or flow; config left unchanged"
  end

  identity = [uri.host, uri.port, uri.userinfo, query["sni"], query["pbk"], query["sid"]].join("|")
  tag = TAG_PREFIX + Digest::SHA256.hexdigest(identity)[0, 12]
  {
    "type" => "vless",
    "tag" => tag,
    "server" => uri.host,
    "server_port" => uri.port,
    "uuid" => uri.userinfo,
    "flow" => query["flow"],
    "tls" => {
      "enabled" => true,
      "server_name" => query["sni"],
      "utls" => {"enabled" => true, "fingerprint" => query["fp"]},
      "reality" => {"enabled" => true, "public_key" => query["pbk"], "short_id" => query["sid"]}
    }
  }
rescue URI::InvalidURIError
  abort "subscription contains an invalid VLESS URI"
end

def check_config(path)
  _out, _err, status = Open3.capture3(SING_BOX, "check", "-c", path)
  status.success?
end

def current_sing_box_pid
  pattern = "#{SING_BOX} run -c #{File.expand_path(CONFIG_PATH)}"
  output, _error, status = Open3.capture3("/usr/bin/pgrep", "-f", pattern)
  status.success? ? output.lines.first.to_i : 0
end

# The Blanc and AccessByMe launch daemons share one sing-box config. Serialize
# their read/modify/validate/replace cycles so simultaneous refreshes cannot
# overwrite each other's pool changes.
lock_path = ENV.fetch("SINGBOX_LOCK_FILE", File.expand_path("~/Library/Application Support/sing-box/subscription-refresh.lock"))
FileUtils.mkdir_p(File.dirname(lock_path), :mode => 0700)
lock_file = File.open(lock_path, File::RDWR | File::CREAT, 0600)
lock_file.flock(File::LOCK_EX)
log("shared refresh lock acquired")

url = subscription_url
body = fetch_subscription(url)
nodes = decode_lines(body).map { |line| convert_node(line) }
abort "subscription has no nodes" if nodes.empty?
abort "duplicate nodes/tags in subscription" unless nodes.map { |node| node["tag"] }.uniq.size == nodes.size

config_path = File.expand_path(CONFIG_PATH)
config = JSON.parse(File.read(config_path))
outbounds = config["outbounds"] || []
group = outbounds.find { |item| item["tag"] == "backup-auto" && item["type"] == "urltest" }
abort "backup-auto URLTest group is missing; config left unchanged" unless group
selector = outbounds.find { |item| item["tag"] == "proxy" && item["type"] == "selector" }
abort "proxy Selector group is missing; config left unchanged" unless selector

old_nodes = outbounds.select { |item| item["tag"].to_s.start_with?(TAG_PREFIX) }
old_tags = old_nodes.map { |item| item["tag"] }
members = group["outbounds"] || []
new_tags = nodes.map { |item| item["tag"] }
updated_members = (members - old_tags) | new_tags
selector_members = selector["outbounds"] || []
updated_selector_members = (selector_members - old_tags) | updated_members | ["backup-auto"]
updated_outbounds = (outbounds - old_nodes) + nodes
config["outbounds"] = updated_outbounds
group["outbounds"] = updated_members
selector["outbounds"] = updated_selector_members

log("feed parsed: #{nodes.size} VLESS/Reality nodes; old subscription nodes: #{old_nodes.size}")
if old_nodes.sort_by { |item| item["tag"] } == nodes.sort_by { |item| item["tag"] } && members == updated_members && selector_members == updated_selector_members
  log("subscription unchanged; no config write or restart needed")
  exit 0
end

stat = File.stat(config_path)
backup = nil
previous_pid = 0
stage_path = "#{config_path}.stage-subscription-#{Time.now.strftime("%Y%m%d-%H%M%S")}-#{Process.pid}"
begin
  File.open(stage_path, File::WRONLY | File::CREAT | File::EXCL, 0600) do |file|
    file.write(JSON.pretty_generate(config) + "\n")
    file.flush
    file.fsync
  end
  File.chmod(stat.mode & 07777, stage_path)
  File.chown(stat.uid, stat.gid, stage_path) if Process.uid == 0
  abort "updated config validation failed; live config left unchanged" unless check_config(stage_path)
  if ARGV.include?("--dry-run")
    log("dry-run validation passed; config not changed")
    exit 0
  end

  backup = "#{config_path}.before-subscription-#{Time.now.strftime("%Y%m%d-%H%M%S")}"
  FileUtils.cp(config_path, backup, :preserve => true)
  previous_pid = current_sing_box_pid
  File.rename(stage_path, config_path)
  log("config updated; backup saved: #{backup}")
ensure
  File.unlink(stage_path) if File.exist?(stage_path)
end

unless system("/bin/launchctl", "kickstart", "-k", LAUNCHD_SERVICE)
  log("launchd restart failed; restoring previous config")
  FileUtils.cp(backup, config_path, :preserve => true)
  system("/bin/launchctl", "kickstart", "-k", LAUNCHD_SERVICE)
  abort "restart failed; previous config restored"
end

sleep 2
new_pid = current_sing_box_pid
if new_pid.zero? || (previous_pid > 0 && new_pid == previous_pid)
  log("sing-box process did not restart; restoring previous config")
  FileUtils.cp(backup, config_path, :preserve => true)
  system("/bin/launchctl", "kickstart", "-k", LAUNCHD_SERVICE)
  abort "new process was not verified; previous config restored"
end

log("sing-box restarted successfully with #{nodes.size} refreshed subscription nodes")
