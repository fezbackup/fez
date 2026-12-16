#!/usr/bin/ruby
# Relays the launchd socket on fd 0 and 1 to the server over mutual TLS.
# Replaces openssl s_client, whose LibreSSL build spins at 100% cpu on a closed
# connection and cannot be told to stop without it eating bytes of the stream.
require 'openssl'
require 'socket'

CONF, HOST, PORT, SNI = ARGV
abort "usage: tunnel.rb CONF_DIR HOST PORT SNI" if SNI.nil?

# The key arrives on fd 4, opened by root before privileges were dropped, so
# this process never needs read access to the file itself.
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
