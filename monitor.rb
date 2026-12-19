#!/usr/bin/ruby
# Loopback-only sing-box panel for macOS High Sierra / Ruby 2.3.
require 'webrick'
require 'net/http'
require 'json'
require 'uri'
require 'thread'
require 'securerandom'
require 'fileutils'
require 'resolv'
require 'ipaddr'
require 'time'
require 'openssl'

API = ENV.fetch('SINGBOX_API', 'http://127.0.0.1:9090')
CONFIG = ENV.fetch('SINGBOX_CONFIG', File.expand_path('~/singbox-service-new.json'))
STATE_DIR = ENV.fetch('SINGBOX_MONITOR_STATE', File.expand_path('~/Library/Application Support/sing-box-monitor'))
TOKEN_FILE = File.join(STATE_DIR, 'token')
LOG = ENV.fetch('SINGBOX_MONITOR_LOG', File.expand_path('~/Library/Logs/sing-box-monitor.log'))
COUNTRIES_FILE = File.join(STATE_DIR, 'node-countries.json')
FileUtils.mkdir_p(STATE_DIR, :mode => 0700)
FileUtils.mkdir_p(File.dirname(LOG), :mode => 0700)
unless File.exist?(TOKEN_FILE)
  File.open(TOKEN_FILE, File::WRONLY | File::CREAT | File::EXCL, 0600) { |f| f.write(SecureRandom.hex(32)) }
end
TOKEN = File.read(TOKEN_FILE).strip
MUTEX = Mutex.new
JOB = { 'state' => 'idle', 'checked' => 0, 'total' => 0, 'results' => [], 'message' => nil }
COUNTRY_MUTEX = Mutex.new
COUNTRY_JOB = { 'state' => 'idle', 'checked' => 0, 'total' => 0, 'message' => nil }
PINGS = {}
COUNTRIES = begin
  JSON.parse(File.read(COUNTRIES_FILE))
rescue
  {}
end

NON_PUBLIC_RANGES = %w[
  0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16
  172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.88.99.0/24 192.168.0.0/16
  198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4
  ::/128 ::1/128 fc00::/7 fe80::/10 ff00::/8 2001:db8::/32
].map { |range| IPAddr.new(range) }

def api(path, method = 'GET', payload = nil, timeout = 8)
  uri = URI(API + path)
  request = case method
            when 'PUT' then Net::HTTP::Put.new(uri.request_uri)
            else Net::HTTP::Get.new(uri.request_uri)
            end
  if payload
    request['Content-Type'] = 'application/json'
    request.body = JSON.generate(payload)
  end
  response = Net::HTTP.start(uri.host, uri.port, :open_timeout => timeout, :read_timeout => timeout) { |http| http.request(request) }
  raise "Clash API HTTP #{response.code}: #{response.body}" unless response.code.to_i >= 200 && response.code.to_i < 300
  response.body.to_s.empty? ? {} : JSON.parse(response.body)
end

def nodes
  cfg = JSON.parse(File.read(CONFIG))
  live = api('/proxies/proxy').fetch('all', [])
  allowed = live - ['backup-auto']
  details = {}
  cfg.fetch('outbounds', []).each do |o|
    details[o['tag']] = { 'server' => o['server'], 'port' => o['server_port'] } if o['type'] == 'vless' && allowed.include?(o['tag'])
  end
  allowed.map do |tag|
    host = details.fetch(tag, {})['server']
    country = COUNTRY_MUTEX.synchronize { COUNTRIES[host.to_s] || {} }
    ping = MUTEX.synchronize { PINGS[tag] }
    { 'tag' => tag, 'server' => host, 'port' => details.fetch(tag, {})['port'],
      'ms' => ping && ping['ms'], 'checked' => !!ping,
      'country_name' => country['country_name'], 'country_code' => country['country_code'] }
  end.sort_by { |node| [node['ms'] ? 0 : (node['checked'] ? 1 : 2), node['ms'] || 999999, node['tag']] }
end

def probe(tag)
  query = URI.encode_www_form('url' => 'https://www.gstatic.com/generate_204', 'timeout' => '5000')
  result = api('/proxies/' + URI.escape(tag) + '/delay?' + query, 'GET', nil, 7)
  ms = result['delay'].to_i
  ms > 0 ? ms : nil
rescue => e
  nil
end

def active_connection
  selector = api('/proxies/proxy')
  selected = selector['now']
  tag = selected == 'backup-auto' ? api('/proxies/backup-auto')['now'] : selected
  raise 'Авто-группа пока не выбрала активный узел' if tag.to_s.empty?
  { 'selector' => selected, 'tag' => tag }
end

def public_ip?(value)
  address = IPAddr.new(value)
  !NON_PUBLIC_RANGES.any? { |range| range.include?(address) }
rescue
  false
end

def resolve_public_ip(host)
  return nil if host.to_s.empty?
  return host if public_ip?(host)
  Resolv.getaddresses(host).find { |address| public_ip?(address) }
rescue
  nil
end

def country_for_host(host)
  ip = resolve_public_ip(host)
  return { 'country_name' => nil, 'country_code' => nil, 'server_ip' => nil } unless ip
  cached = COUNTRY_MUTEX.synchronize { COUNTRIES[host.to_s] }
  return cached if cached && cached['server_ip'] == ip
  cached_ip = COUNTRY_MUTEX.synchronize { COUNTRIES.values.find { |entry| entry['server_ip'] == ip && entry['country_name'] } }
  if cached_ip
    result = cached_ip.merge('checked_at' => Time.now.iso8601)
    save_country(host, result)
    return result
  end

  uri = URI('https://ipwho.is/' + URI.escape(ip))
  http = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = true
  http.verify_mode = OpenSSL::SSL::VERIFY_PEER
  http.open_timeout = 5
  http.read_timeout = 5
  response = http.get(uri.request_uri)
  data = JSON.parse(response.body)
  if response.code.to_i == 200 && data['success'] && data['country'] && data['country_code'].to_s =~ /\A[A-Z]{2}\z/
    { 'country_name' => data['country'], 'country_code' => data['country_code'], 'server_ip' => ip,
      'checked_at' => Time.now.iso8601 }
  else
    { 'country_name' => nil, 'country_code' => nil, 'server_ip' => ip, 'checked_at' => Time.now.iso8601 }
  end
rescue
  { 'country_name' => nil, 'country_code' => nil, 'server_ip' => ip, 'checked_at' => Time.now.iso8601 }
end

def country_cache_fresh?(entry, ip)
  return false unless entry && entry['server_ip'] == ip
  return true if entry['country_name']
  entry['checked_at'] && Time.parse(entry['checked_at']) > Time.now - 86400
rescue
  false
end

def save_country(host, result)
  COUNTRY_MUTEX.synchronize do
    COUNTRIES[host.to_s] = result
    tmp = COUNTRIES_FILE + '.tmp'
    File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0600) { |file| file.write(JSON.pretty_generate(COUNTRIES)) }
    File.rename(tmp, COUNTRIES_FILE)
  end
end

def lookup_countries
  begin
    hosts = nodes.map { |node| node['server'] }.compact.map(&:to_s).uniq
    raise 'В списке нет адресов серверов' if hosts.empty?
    pending = hosts.reject do |host|
      ip = resolve_public_ip(host)
      cached = COUNTRY_MUTEX.synchronize { COUNTRIES[host] }
      country_cache_fresh?(cached, ip)
    end
    COUNTRY_MUTEX.synchronize do
      COUNTRY_JOB.update('state' => 'running', 'checked' => 0, 'total' => pending.length,
                         'message' => 'Страна определяется по публичному IP; UUID и ссылка подписки не отправляются')
    end
    if pending.empty?
      COUNTRY_MUTEX.synchronize { COUNTRY_JOB.update('state' => 'done', 'message' => 'Страны уже есть в локальном кэше') }
      return
    end
    q = Queue.new
    pending.each { |host| q << host }
    workers = [8, pending.length].min.times.map do
      Thread.new do
        loop do
          host = q.pop(true) rescue nil
          break unless host
          begin
            result = country_for_host(host)
            save_country(host, result)
          rescue
          ensure
            COUNTRY_MUTEX.synchronize { COUNTRY_JOB['checked'] += 1 }
          end
        end
      end
    end
    workers.each(&:join)
    found = COUNTRY_MUTEX.synchronize { pending.count { |host| COUNTRIES[host] && COUNTRIES[host]['country_name'] } }
    COUNTRY_MUTEX.synchronize { COUNTRY_JOB.update('state' => 'done', 'message' => "Определено стран: #{found} из #{hosts.length}") }
  rescue => e
    COUNTRY_MUTEX.synchronize { COUNTRY_JOB.update('state' => 'error', 'message' => e.message) }
  end
end

def ping_all
  begin
    list = nodes
    raise 'Селектор proxy не содержит узлов для проверки' if list.empty?
    MUTEX.synchronize { JOB.update('state' => 'running', 'checked' => 0, 'total' => list.length, 'results' => [], 'message' => 'Проверяю узлы; маршрут не меняется') }
    q = Queue.new
    list.each { |n| q << n }
    workers = [12, list.length].min.times.map do
      Thread.new do
        loop do
          n = q.pop(true) rescue nil
          break unless n
          ms = probe(n['tag'])
          entry = n.merge('ms' => ms, 'checked' => true)
          MUTEX.synchronize do
            PINGS[n['tag']] = { 'ms' => ms, 'checked' => true }
            JOB['results'] << entry
            JOB['results'].sort_by! { |x| [x['ms'] ? 0 : 1, x['ms'] || 999999, x['tag']] }
            JOB['checked'] += 1
          end
        end
      end
    end
    workers.each(&:join)
    ok = MUTEX.synchronize { JOB['results'].count { |x| x['ms'] } }
    MUTEX.synchronize { JOB.update('state' => 'done', 'message' => "Готово: отвечают #{ok} из #{list.length}; текущий маршрут не изменён") }
  rescue => e
    MUTEX.synchronize { JOB.update('state' => 'error', 'message' => e.message) }
  end
end

def html
  <<-HTML
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>iMac-R sing-box</title>
<style>body{font:16px -apple-system,BlinkMacSystemFont,sans-serif;background:#101820;color:#eef;margin:24px auto;max-width:1100px;padding:0 16px}main{background:#1b2935;border-radius:12px;padding:20px}button{padding:9px 13px;margin:4px;background:#287df0;color:white;border:0;border-radius:6px;cursor:pointer}button:disabled{opacity:.55;cursor:wait}.table-wrap{overflow-x:auto}table{width:100%;border-collapse:collapse}td,th{text-align:left;padding:7px;border-bottom:1px solid #42505b;white-space:nowrap}.good{color:#55db9a}.bad{color:#ff7373}#cards{display:flex;gap:12px;flex-wrap:wrap}.card{background:#263846;padding:12px;border-radius:8px;min-width:180px}</style>
<main><h1>sing-box · iMac-R</h1><div id="cards">Загрузка…</div>
<p><button id="current" onclick="pingCurrent()">Проверить текущее подключение</button> <button id="all" onclick="pingAll()">Проверить все серверы</button> <button id="countries" onclick="lookupCountries()">Определить страны серверов</button> <button onclick="pickFastest()">Выбрать самый быстрый из проверенных</button> <button onclick="choose('backup-auto')">Авто-режим</button> <button onclick="restart()">Перезапустить sing-box</button></p>
<p>Проверки не переключают маршрут. Задержка — HTTP URLTest, не ICMP ping. Для стран по отдельному нажатию отправляется только публичный IP сервера в GeoIP-сервис; результат кэшируется локально.</p><p id="msg"></p><p id="countryMsg"></p>
<div class="table-wrap"><table><thead><tr><th>Тег</th><th>Сервер</th><th>Страна сервера</th><th>Задержка</th><th>Действие</th></tr></thead><tbody id="rows"></tbody></table></div></main>
<script>
const token=#{TOKEN.to_json};const esc=s=>String(s==null?'—':s).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
async function req(path,method='GET',body){let r=await fetch(path,{method,headers:{'X-Panel-Token':token,'Content-Type':'application/json'},body:body?JSON.stringify(body):undefined,cache:'no-store'});let d=await r.json();if(!r.ok||d.ok===false)throw Error(d.error||r.status);return d}
async function refresh(){try{let d=await req('/api');document.querySelector('#cards').innerHTML=`<div class="card">Статус API<br><b class="good">${esc(d.api)}</b></div><div class="card">Режим<br><b>${esc(d.selected)}</b></div><div class="card">Текущее подключение<br><b>${esc(d.current)}</b><br>Задержка: ${d.current_checked?(d.current_ms?esc(d.current_ms)+' ms':'нет ответа'):'ещё не проверена'}</div><div class="card">Активный узел auto-пула<br><b>${esc(d.member)}</b></div><div class="card">Узлов в ручном выборе<br><b>${esc(d.count)}</b></div>`;document.querySelector('#rows').innerHTML=d.nodes.map(n=>`<tr><td>${esc(n.tag)}</td><td>${esc(n.server)}:${esc(n.port)}</td><td>${n.country_name?esc(n.country_name)+' ('+esc(n.country_code)+')':'— нажмите «Определить страны»'}</td><td>${n.checked?(n.ms?esc(n.ms)+' ms':'нет ответа'):'—'}</td><td><button onclick="choose('${esc(n.tag)}')">Выбрать узел</button></td></tr>`).join('')}catch(e){document.querySelector('#cards').innerHTML='<span class="bad">Ошибка API: '+esc(e.message)+'</span>'}}
async function pingAll(){let m=document.querySelector('#msg');document.querySelector('#all').disabled=true;try{await req('/ping-all','POST',{});for(;;){let j=await req('/ping-all/status');m.textContent=j.state==='running'?`Проверено ${j.checked}/${j.total}…`:j.message;if(j.state!=='running')break;await new Promise(r=>setTimeout(r,700))}await refresh()}catch(e){m.textContent=e.message}finally{document.querySelector('#all').disabled=false}}
async function pingCurrent(){let b=document.querySelector('#current'),m=document.querySelector('#msg');b.disabled=true;m.textContent='Проверяю текущий узел; переключения не будет…';try{let d=await req('/ping-current','POST',{});m.innerHTML='<span class="'+(d.ms?'good':'bad')+'">'+esc(d.name)+': '+(d.ms?esc(d.ms)+' ms':'нет ответа')+'</span>';await refresh()}catch(e){m.innerHTML='<span class="bad">'+esc(e.message)+'</span>'}finally{b.disabled=false}}
async function lookupCountries(){let b=document.querySelector('#countries'),m=document.querySelector('#countryMsg');b.disabled=true;try{await req('/countries','POST',{});for(;;){let j=await req('/countries/status');m.textContent=j.state==='running'?`Определено ${j.checked}/${j.total}…`:j.message;if(j.state!=='running')break;await new Promise(r=>setTimeout(r,700))}await refresh()}catch(e){m.textContent=e.message}finally{b.disabled=false}}
async function choose(tag){let m=document.querySelector('#msg');try{let d=await req('/select','POST',{tag});m.innerHTML='<span class="good">Выбран '+esc(d.name)+'; подтверждено API</span>';await refresh()}catch(e){m.innerHTML='<span class="bad">'+esc(e.message)+'</span>'}}
async function pickFastest(){try{let d=await req('/fastest','POST',{});document.querySelector('#msg').innerHTML='<span class="good">Выбран '+esc(d.name)+' ('+esc(d.ms)+' ms)</span>';await refresh()}catch(e){document.querySelector('#msg').innerHTML='<span class="bad">'+esc(e.message)+'</span>'}}
async function restart(){if(!confirm('Перезапустить sing-box? Проксируемые соединения кратко прервутся.'))return;try{let d=await req('/restart','POST',{});document.querySelector('#msg').textContent=d.message}catch(e){document.querySelector('#msg').textContent=e.message}}
refresh();setInterval(refresh,5000)
</script>
HTML
end

server = WEBrick::HTTPServer.new(:BindAddress => '127.0.0.1', :Port => 8765, :AccessLog => [], :Logger => WEBrick::Log.new(LOG, WEBrick::Log::WARN))
server.mount_proc('/') do |req, res|
  begin
  res['Cache-Control'] = 'no-store'
  res['X-Content-Type-Options'] = 'nosniff'
  if req.path == '/'
    res['Content-Type'] = 'text/html; charset=utf-8'; res.body = html
  elsif req['X-Panel-Token'] != TOKEN
    res.status = 403; res['Content-Type'] = 'application/json'; res.body = JSON.generate('ok' => false, 'error' => 'Требуется токен панели')
  elsif req.path == '/api' && req.request_method == 'GET'
    selector = api('/proxies/proxy'); member = selector['now'] == 'backup-auto' ? api('/proxies/backup-auto')['now'] : nil
    current_ping = MUTEX.synchronize { PINGS[member || selector['now']] }
    res['Content-Type'] = 'application/json'; res.body = JSON.generate('api' => 'online', 'selected' => selector['now'], 'member' => member,
      'current' => member || selector['now'], 'current_ms' => current_ping && current_ping['ms'], 'current_checked' => !!current_ping,
      'nodes' => nodes, 'count' => selector.fetch('all', []).length)
  elsif req.path == '/ping-current' && req.request_method == 'POST'
    current = active_connection
    ms = probe(current['tag'])
    MUTEX.synchronize { PINGS[current['tag']] = { 'ms' => ms, 'checked' => true } }
    res['Content-Type'] = 'application/json'; res.body = JSON.generate('ok' => true, 'name' => current['tag'], 'ms' => ms)
  elsif req.path == '/countries/status' && req.request_method == 'GET'
    res['Content-Type'] = 'application/json'; res.body = JSON.generate(COUNTRY_MUTEX.synchronize { COUNTRY_JOB.dup })
  elsif req.path == '/countries' && req.request_method == 'POST'
    if COUNTRY_MUTEX.synchronize { COUNTRY_JOB['state'] == 'running' }
      res.status = 409; res.body = JSON.generate('ok' => false, 'error' => 'Определение стран уже выполняется')
    else
      Thread.new { lookup_countries }; res['Content-Type'] = 'application/json'; res.body = JSON.generate('ok' => true)
    end
  elsif req.path == '/ping-all/status' && req.request_method == 'GET'
    res['Content-Type'] = 'application/json'; res.body = JSON.generate(MUTEX.synchronize { JOB.dup })
  elsif req.path == '/ping-all' && req.request_method == 'POST'
    if MUTEX.synchronize { JOB['state'] == 'running' }
      res.status = 409; res.body = JSON.generate('ok' => false, 'error' => 'Проверка уже выполняется')
    else
      Thread.new { ping_all }; res['Content-Type'] = 'application/json'; res.body = JSON.generate('ok' => true)
    end
  elsif req.path == '/select' && req.request_method == 'POST'
    tag = JSON.parse(req.body.to_s)['tag'].to_s
    allowed = api('/proxies/proxy').fetch('all', [])
    raise 'Узел отсутствует в selector proxy' unless allowed.include?(tag)
    api('/proxies/proxy', 'PUT', { 'name' => tag })
    current = api('/proxies/proxy')['now']; raise 'sing-box не подтвердил выбор' unless current == tag
    res['Content-Type'] = 'application/json'; res.body = JSON.generate('ok' => true, 'name' => current)
  elsif req.path == '/fastest' && req.request_method == 'POST'
    result = MUTEX.synchronize { JOB['state'] == 'done' ? JOB['results'].find { |n| n['ms'] } : nil }
    raise 'Сначала нажми «Проверить все серверы» и дождись завершения' unless result
    api('/proxies/proxy', 'PUT', { 'name' => result['tag'] })
    current = api('/proxies/proxy')['now']; raise 'sing-box не подтвердил выбор' unless current == result['tag']
    res['Content-Type'] = 'application/json'; res.body = JSON.generate('ok' => true, 'name' => current, 'ms' => result['ms'])
  elsif req.path == '/restart' && req.request_method == 'POST'
    command = ['/bin/launchctl', 'kickstart', '-k', 'gui/' + Process.uid.to_s + '/com.codex.sing-box']
    raise 'sing-box LaunchAgent restart failed' unless system(*command)
    res['Content-Type'] = 'application/json'; res.body = JSON.generate('ok' => true, 'message' => 'Команда перезапуска выполнена')
  else
    res.status = 404; res.body = 'not found'
  end
  rescue => e
    res.status = 500; res['Content-Type'] = 'application/json'; res.body = JSON.generate('ok' => false, 'error' => e.message)
  end
end
trap('INT') { server.shutdown }; trap('TERM') { server.shutdown }
server.start
