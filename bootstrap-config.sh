#!/bin/sh
set -eu
URL_FILE=$1 CONFIG=$2 BIN=$3 VERSION=$4 ARCH=$5 OS_MAJOR=$6
TMP=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/sing-box-bootstrap.XXXXXX")
trap '/bin/rm -rf "$TMP"' EXIT HUP INT TERM
URL=$(cat "$URL_FILE")
case "$URL" in https://8e57c848.blanc0mba.link/s/*) ;; *) echo "Rejected subscription URL" >&2; exit 1 ;; esac
if [ "$ARCH" = x86_64 ]; then
  ASSET="sing-box-${VERSION}-darwin-amd64-legacy-macos-10.13.tar.gz"
else
  ASSET="sing-box-${VERSION}-darwin-arm64.tar.gz"
fi
if [ ! -x "$BIN" ]; then
  /usr/bin/curl --fail --location --proto '=https' --max-time 120 \
    "https://github.com/SagerNet/sing-box/releases/download/v${VERSION}/${ASSET}" -o "$TMP/sing-box.tar.gz"
  /usr/bin/tar -xzf "$TMP/sing-box.tar.gz" -C "$TMP"
  FOUND=$(/usr/bin/find "$TMP" -type f -name sing-box -perm -111 | /usr/bin/head -1)
  [ -n "$FOUND" ] || { echo "Binary missing from release archive" >&2; exit 1; }
  /usr/bin/install -m 0755 "$FOUND" "$BIN"
fi

SUB_BODY="$TMP/subscription.txt"
/usr/bin/curl --fail --location --proto '=https' --max-time 45 --max-filesize 2000000 "$URL" -o "$SUB_BODY"
unset URL
/usr/bin/ruby -rjson -rbase64 -rdigest -ruri -e '
  raw=File.read(ARGV[0]); cfg_path=ARGV[1]; cfg_dir=File.dirname(cfg_path)
  decoded=Base64.decode64(raw.gsub(/\s+/, "")); text=decoded.include?("vless://") ? decoded : raw
  lines=text.lines.map(&:strip).reject(&:empty?).select{|x|x.start_with?("vless://")}
  abort "No VLESS subscription nodes" if lines.empty?
  nodes=lines.map do |line|
    u=URI.parse(line); q=URI.decode_www_form(u.query.to_s).to_h
    abort "Only VLESS Reality TCP Vision is supported" unless u.scheme=="vless" && u.host && u.port && u.userinfo && q["security"]=="reality" && q["type"]=="tcp" && q["flow"]=="xtls-rprx-vision" && q["sni"] && q["pbk"] && q["fp"]
    tag="blanc-sub-"+Digest::SHA256.hexdigest([u.host,u.port,u.userinfo,q["sni"],q["pbk"],q["sid"]].join("|"))[0,12]
    {"type"=>"vless","tag"=>tag,"server"=>u.host,"server_port"=>u.port,"uuid"=>u.userinfo,"flow"=>q["flow"],"tls"=>{"enabled"=>true,"server_name"=>q["sni"],"utls"=>{"enabled"=>true,"fingerprint"=>q["fp"]},"reality"=>{"enabled"=>true,"public_key"=>q["pbk"],"short_id"=>q["sid"]}}}
  end
  abort "Duplicate nodes" unless nodes.map{|n|n["tag"]}.uniq.length==nodes.length
  tags=nodes.map{|n|n["tag"]}
  cfg={"log"=>{"level"=>"info","output"=>File.join(cfg_dir,"sing-box.log"),"timestamp"=>true},
    "inbounds"=>[{"type"=>"socks","tag"=>"socks-in","listen"=>"127.0.0.1","listen_port"=>1080},{"type"=>"http","tag"=>"http-in","listen"=>"127.0.0.1","listen_port"=>8080}],
    "outbounds"=>nodes+[{"type"=>"urltest","tag"=>"backup-auto","outbounds"=>tags,"url"=>"https://www.gstatic.com/generate_204","interval"=>"10m","tolerance"=>500},{"type"=>"selector","tag"=>"proxy","outbounds"=>tags+["backup-auto"],"default"=>"backup-auto"},{"type"=>"direct","tag"=>"direct"}],
    "route"=>{"final"=>"direct","auto_detect_interface"=>true},
    "experimental"=>{"clash_api"=>{"external_controller"=>"127.0.0.1:9090","secret"=>""}}}
  File.open(cfg_path,"w",0600){|f|f.write(JSON.pretty_generate(cfg)+"\n")}
  puts "Created local config with #{nodes.length} VLESS nodes (subscription not printed)."
' "$SUB_BODY" "$CONFIG"
chmod 600 "$CONFIG"
"$BIN" check -c "$CONFIG"
