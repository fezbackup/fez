#!/usr/bin/ruby

#
# Drop-in replacement for openssl s_client, which on macOS does not have
# good no_ign_eof support. Meant to be run as an inetd socket, with fd
# 0/1 connected to read and write ends of the network socket.
#

require 'openssl'
require 'socket'

# Not in the arg list where ps shows it, nor ENV where a stale value could stand in.
config = {}
File.readlines('/etc/fez/config').each { |l| k, v = l.split('=', 2); config[k.strip] = v.strip if v }

CONF = '/etc/fez'
HOST, PORT, SNI = config['HOST'], config['PORT'], config[ARGV[0].to_s]
abort 'usage: tunnel.rb SMB|ADMIN' if SNI.to_s.empty? || HOST.to_s.empty?

# The key arrives on fd 4, opened by root before privileges were dropped.
key = IO.new(4).read

ctx = OpenSSL::SSL::SSLContext.new
ctx.cert = OpenSSL::X509::Certificate.new(File.read("#{CONF}/client-cert.pem"))
ctx.key = OpenSSL::PKey.read(key)
ctx.ca_file = "#{CONF}/server-ca.pem"
ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
# The server certificate is deliberately generic, so it is pinned by its issuer
# rather than by name; the SNI below is what selects the route, not an identity.
ctx.verify_hostname = false
ctx.min_version = OpenSSL::SSL::TLS1_2_VERSION

$stdin.binmode
$stdout.binmode
$stdout.sync = true

tcp = TCPSocket.new(HOST, PORT.to_i)
tcp.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, true)
ssl = OpenSSL::SSL::SSLSocket.new(tcp, ctx)
ssl.hostname = SNI
ssl.sync_close = true
ssl.connect

# One thread per direction. copy_stream reads through the ssl object, so records
# already decrypted into its buffer are not stranded the way a bare select
# would strand them, and it returns on eof instead of spinning on a ready fd.
done = Thread::Queue.new
up = Thread.new do
  IO.copy_stream($stdin, ssl) rescue nil
  done << :up
end
down = Thread.new do
  IO.copy_stream(ssl, $stdout) rescue nil
  done << :down
end

# Either direction finishing ends the session: ruby cannot half close a tls
# socket, so there is no way to shut one way down and keep draining the other.
done.pop
[up, down].each(&:kill)
ssl.close rescue nil
