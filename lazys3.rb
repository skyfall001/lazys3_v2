#!/usr/bin/env ruby
require 'net/http'
require 'timeout'
require 'optparse'
require 'thread'

# ─── Colour helpers ────────────────────────────────────────────────────────────
class String
  def red;     "\e[31m#{self}\e[0m" end
  def green;   "\e[32m#{self}\e[0m" end
  def yellow;  "\e[33m#{self}\e[0m" end
  def cyan;    "\e[36m#{self}\e[0m" end
  def bold;    "\e[1m#{self}\e[0m"  end
  def grey;    "\e[90m#{self}\e[0m" end
end

# ─── Thread-safe logger ────────────────────────────────────────────────────────
class Logger
  def initialize(verbose)
    @verbose = verbose
    @mutex   = Mutex.new
  end

  def probe(msg)
    return unless @verbose
    @mutex.synchronize do
      @last_probe = "[~] #{msg}"
      print "\r\e[2K#{@last_probe.cyan}"
      $stdout.flush
    end
  end

  def found(msg)
    @mutex.synchronize do
      # Move to a clean line, print the hit, then restore the probe line
      print "\r\e[2K"
      puts "[+] #{msg}".red.bold
      if @verbose && @last_probe
        print @last_probe.cyan
        $stdout.flush
      end
    end
  end

  def error(msg)
    @mutex.synchronize do
      print "\r\e[2K"
      $stderr.puts "[!] #{msg}".yellow
      if @verbose && @last_probe
        print @last_probe.cyan
        $stdout.flush
      end
    end
  end

  def newline
    @mutex.synchronize { puts } if @verbose
  end
end

# ─── S3 bucket probe ───────────────────────────────────────────────────────────
class S3
  TIMEOUT_SECS = 5

  attr_reader :bucket, :domain, :code, :error

  def initialize(bucket)
    @bucket = bucket
    @domain = format('http://%s.s3.amazonaws.com', bucket)
    @code   = nil
    @error  = nil
  end

  # Returns true when the bucket exists (any non-404 response).
  # Sets @error if a network/timeout problem occurs.
  def probe!
    Timeout.timeout(TIMEOUT_SECS) do
      response = Net::HTTP.get_response(URI.parse(@domain))
      @code    = response.code.to_i
    end
  rescue Timeout::Error
    @error = "Timeout after #{TIMEOUT_SECS}s probing #{@domain}"
  rescue SocketError => e
    @error = "DNS/socket error probing #{@domain}: #{e.message}"
  rescue => e
    @error = "Unexpected error probing #{@domain}: #{e.class} – #{e.message}"
  end

  def exists?
    !@code.nil? && @code != 404
  end
end

# ─── Multi-threaded scanner ────────────────────────────────────────────────────
class Scanner
  def initialize(list, threads:, logger:)
    @list    = list
    @threads = threads
    @logger  = logger
  end

  def scan
    total    = @list.length
    queue    = Queue.new
    @list.each { |w| queue << w }

    done_count = 0
    counter_mx = Mutex.new

    workers = @threads.times.map do
      Thread.new do
        until queue.empty?
          word = begin
                   queue.pop(true)   # non-blocking pop
                 rescue ThreadError
                   nil               # queue emptied between empty? and pop
                 end
          next unless word

          n = counter_mx.synchronize { done_count += 1 }
          @logger.probe "#{n}/#{total}: #{word}"
          bucket = S3.new(word)
          bucket.probe!

          if bucket.error
            @logger.error bucket.error
          elsif bucket.exists?
            status_label = status_text(bucket.code)
            @logger.found "Found bucket: #{bucket.bucket} (#{bucket.code} #{status_label})"
          end
          
        end
      end
    end

    workers.each(&:join)
    @logger.newline
  end

  private

  def status_text(code)
    case code
    when 200 then '– PUBLIC / LISTABLE'
    when 403 then '– exists, access denied'
    when 301 then '– redirect'
    else          ''
    end
  end
end

# ─── Wordlist generator ────────────────────────────────────────────────────────
class Wordlist
  ENVIRONMENTS = %w(dev development stage s3 staging prod production test)
  PERMUTATIONS = %i(permutation_raw permutation_envs permutation_host)

  class << self
    def generate(common_prefix, prefix_wordlist)
      [].tap do |list|
        PERMUTATIONS.each { |p| list << send(p, common_prefix, prefix_wordlist) }
      end.flatten.uniq
    end

    def from_file(prefix, file)
      raise "Wordlist file not found: #{file}" unless File.exist?(file)
      generate(prefix, IO.read(file).split("\n").map(&:strip).reject(&:empty?))
    end

    def permutation_raw(common_prefix, _)
      common_prefix
    end

    def permutation_envs(common_prefix, prefix_wordlist)
      [].tap do |perms|
        prefix_wordlist.each do |word|
          ENVIRONMENTS.each do |env|
            ['%s-%s-%s', '%s-%s.%s', '%s-%s%s', '%s.%s-%s', '%s.%s.%s'].each do |fmt|
              perms << format(fmt, common_prefix, word, env)
            end
          end
        end
      end
    end

    def permutation_host(common_prefix, prefix_wordlist)
      [].tap do |perms|
        prefix_wordlist.each do |word|
          ['%s.%s', '%s-%s', '%s%s'].each do |fmt|
            perms << format(fmt, common_prefix, word)
            perms << format(fmt, word, common_prefix)
          end
        end
      end
    end
  end
end

# ─── CLI option parsing ────────────────────────────────────────────────────────
options = {
  threads: 5,
  verbose: true,
  wordlist: 'common_bucket_prefixes.txt'
}

parser = OptionParser.new do |opts|
  opts.banner = "Usage: lazys3.rb [options] <target-prefix>".bold

  opts.on('-t', '--threads N', Integer,
          "Number of threads (1–10, default: #{options[:threads]})") do |n|
    raise OptionParser::InvalidArgument, "threads must be between 1 and 10" unless (1..10).include?(n)
    options[:threads] = n
  end

  opts.on('-w', '--wordlist FILE',
          "Path to bucket prefix wordlist (default: #{options[:wordlist]})") do |f|
    options[:wordlist] = f
  end

  opts.on('-q', '--quiet', 'Suppress progress/info output (only show found buckets)') do
    options[:verbose] = false
  end

  opts.on('-h', '--help', 'Show this help') do
    puts opts
    exit
  end
end

begin
  parser.parse!
rescue OptionParser::InvalidArgument => e
  $stderr.puts "Error: #{e.message}".yellow
  $stderr.puts parser
  exit 1
end

if ARGV.empty?
  $stderr.puts "Error: target prefix is required.".yellow
  $stderr.puts parser
  exit 1
end

target  = ARGV[0]
logger  = Logger.new(options[:verbose])

# ─── Main ──────────────────────────────────────────────────────────────────────
begin
  logger.probe "Target prefix : #{target}  |  Threads: #{options[:threads]}  |  Wordlist: #{options[:wordlist]}"

  wordlist = Wordlist.from_file(target, options[:wordlist])
  puts "Generated wordlist: #{wordlist.length} candidates".green.bold

  Scanner.new(wordlist, threads: options[:threads], logger: logger).scan

  puts "\nScan complete.".green.bold
rescue => e
  $stderr.puts "\nFatal: #{e.message}".red
  exit 1
end
