#!/usr/bin/env ruby
# frozen_string_literal: true

require 'English'
require 'net/http'
require 'json'
require 'date'
require_relative 'lib/gemfile-lock-packages'

MIN_AGE_DAYS = Integer(ENV.fetch('MIN_AGE_DAYS', '7'))
MIN_AGE_SECONDS = MIN_AGE_DAYS * 24 * 60 * 60
CUTOFF_DATE = Time.now - MIN_AGE_SECONDS
BASE_REF = ENV.fetch('BASE_REF', 'origin/main')
ROOT = File.expand_path('..', __dir__)
# Reviewed, version- and checksum-pinned exceptions to the minimum age (e.g. an urgent
# security fix). Each entry needs name, version, sha256 (of the reviewed .gem), reason and
# expires (YYYY-MM-DD). Entries never match other versions, other artifacts, or after expiry.
EXEMPTIONS_FILE = File.join(ROOT, '.github', 'gem-age-gate-exemptions.json')

RED = "\e[31m"
YELLOW = "\e[33m"
GREEN = "\e[32m"
RESET = "\e[0m"

def read_lock_at_ref(ref)
  out = `git -C #{ROOT} show #{ref}:Gemfile.lock 2>/dev/null`
  [ $CHILD_STATUS.success?, out ]
end

def get_version_info(name, version)
  # Lockfile versions carry the platform for native gems ("1.19.7-x86_64-linux-gnu"); RubyGems
  # versions never contain "-". Ask for that exact platform: without it the API returns an
  # arbitrary platform (e.g. java), and platform-suffixed versions 404 and went unchecked.
  number, platform = version.split('-', 2)
  uri = URI("https://rubygems.org/api/v2/rubygems/#{name}/versions/#{number}.json?platform=#{platform || 'ruby'}")
  http = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = true
  http.open_timeout = 10
  http.read_timeout = 10
  response = http.request(Net::HTTP::Get.new(uri))
  return nil unless response.code == '200'

  body = JSON.parse(response.body)
  { published: DateTime.parse(body['created_at']).to_time, sha: body['sha'] }
rescue StandardError
  nil
end

def load_exemptions
  return [] unless File.exist?(EXEMPTIONS_FILE)

  JSON.parse(File.read(EXEMPTIONS_FILE)).map do |e|
    missing = %w[name version sha256 reason expires] - e.keys
    raise "#{EXEMPTIONS_FILE}: entry #{e.inspect} missing #{missing.join(', ')}" if missing.any?

    e.merge('expires_at' => Date.parse(e['expires']))
  end
end

def exemption_for(gem, info, exemptions)
  exemptions.find do |e|
    e['name'] == gem[:name] && e['version'] == gem[:version] &&
      Date.today <= e['expires_at'] && info[:sha] && e['sha256'] == info[:sha]
  end
end

puts "\n#{GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━#{RESET}"
puts "#{GREEN}  🔒 GEM DELTA AGE GATE#{RESET}"
puts "#{GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━#{RESET}"
puts "   Base ref: #{BASE_REF}"
puts "   Minimum age: #{MIN_AGE_DAYS} days\n"

head_content = File.read(File.join(ROOT, 'Gemfile.lock'))
ok, base_content = read_lock_at_ref(BASE_REF)
unless ok
  puts "#{YELLOW}⚠️  No base Gemfile.lock at #{BASE_REF}; treating all gems as new#{RESET}"
  base_content = "GEM\n  specs:\n"
end

added = GemfileLockPackages.diff(head_content, base_content)
exemptions = load_exemptions
if added.empty?
  puts "#{GREEN}✅ No new gems in lockfile delta.#{RESET}\n"
  exit 0
end

puts "   Checking #{added.length} new gem version(s)...\n"
recent = []
exempted = []
added.each_with_index do |g, i|
  info = get_version_info(g[:name], g[:version])
  if info && info[:published] > CUTOFF_DATE
    if (e = exemption_for(g, info, exemptions))
      exempted << g.merge(published: info[:published], exemption: e)
    else
      recent << g.merge(published: info[:published])
    end
  end
  print "   #{i + 1}/#{added.length} checked...\r"
  $stdout.flush
  sleep 0.05
end
puts "\n"

exempted.each do |g|
  days = ((Time.now - g[:published]) / (24 * 60 * 60)).to_i
  e = g[:exemption]
  puts "   #{YELLOW}⚠ EXEMPT: #{g[:name]} (#{g[:version]}) is #{days}d old — #{e['reason']} (expires #{e['expires']})#{RESET}"
end

if recent.any?
  puts "\n#{RED}❌ GEM DELTA AGE GATE BLOCKED#{RESET}"
  recent.each do |g|
    days = ((Time.now - g[:published]) / (24 * 60 * 60)).to_i
    puts "   #{RED}• #{g[:name]} (#{g[:version]})#{RESET} (#{days}d old)"
  end
  puts "\n#{YELLOW}   PR can stay open; re-run gates when versions age in.#{RESET}\n"
  exit 1
end

suffix = exempted.any? ? " (#{exempted.length} via reviewed exemption)" : ""
puts "#{GREEN}✅ All #{added.length} new gem version(s) meet #{MIN_AGE_DAYS}-day minimum age#{suffix}.#{RESET}\n"
exit 0
