"""Test both routes with client TLS and read-only protocol handshakes."""
import socket
import ssl
import struct
import sys
import time

def probe(host, port, context):
    phase = 'TCP'
    try:
        with socket.create_connection((host, port), timeout=3) as raw:
            phase = 'TLS'
            with context.wrap_socket(raw, server_hostname='flowrun-bridge') as stream:
                if port == 15432:
                    phase = 'PostgreSQL'
                    stream.sendall(struct.pack('!II', 8, 80877103))
                    if stream.recv(1) not in (b'S', b'N'):
                        raise ValueError('no PostgreSQL negotiation response')
                else:
                    phase = 'Redis'
                    stream.sendall(b'*1\r\n$4\r\nPING\r\n')
                    with stream.makefile('rb') as reply:
                        if reply.readline(100) != b'+PONG\r\n':
                            raise ValueError('no Redis PONG')
    except (OSError, ValueError) as exc:
        print(f'{host}:{port} FAIL at {phase}: {type(exc).__name__} {exc}', flush=True)
        return False
    print(f'{host}:{port} TCP + mTLS + {phase} OK', flush=True)
    return True

def main():
    context = ssl.create_default_context(cafile='/tls/ca.crt')
    context.load_cert_chain('/tls/client.pem')
    for host in ('172.28.20.10', 'host.docker.internal'):
        checks = [probe(host, port, context) for port in (15432, 16379)]
        if all(checks):
            print('ROUTE=' + ('direct' if host == '172.28.20.10' else 'host'), flush=True)
            return
    sys.exit('No route passed both protocol checks')

if __name__ == '__main__':
    main()
