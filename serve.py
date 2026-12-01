import http.server
import socket
import socketserver
import os
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8080
DIRECTORY = os.path.join(os.path.dirname(os.path.abspath(__file__)), "build", "web")

class NoCacheHTTPRequestHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=DIRECTORY, **kwargs)

    def do_GET(self):
        # Clean query parameters and trailing slashes for routing checks
        clean_path = self.path.split('?')[0].rstrip('/')
        if clean_path in ('/admin', '/store'):
            self.send_response(302)
            self.send_header('Location', '/#/admin')
            self.end_headers()
            return
        super().do_GET()

    def do_HEAD(self):
        clean_path = self.path.split('?')[0].rstrip('/')
        if clean_path in ('/admin', '/store'):
            self.send_response(302)
            self.send_header('Location', '/#/admin')
            self.end_headers()
            return
        super().do_HEAD()

    def end_headers(self):
        # On the app page itself, tell the browser to drop every file it cached
        # for this site (e.g. an old main.dart.js saved by an earlier server),
        # so a normal reload always runs the latest build. "cache" leaves
        # cookies, local storage and sign-in untouched.
        if self.path.split('?')[0] in ('/', '/index.html'):
            self.send_header('Clear-Site-Data', '"cache"')
        self.send_header('Cache-Control', 'no-store, no-cache, must-revalidate, max-age=0')
        self.send_header('Pragma', 'no-cache')
        self.send_header('Expires', '0')
        super().end_headers()

socketserver.TCPServer.allow_reuse_address = True
# Threaded: a single-threaded server lets one open browser connection (e.g. an
# admin tab) block every other request, so other pages hang and never open.
socketserver.ThreadingTCPServer.daemon_threads = True


class DualStackServer(socketserver.ThreadingTCPServer):
    """Listens on IPv6 and IPv4. On Windows 'localhost' tries ::1 first; an
    IPv4-only server makes every request wait ~2 s for that to time out."""
    address_family = socket.AF_INET6

    def server_bind(self):
        try:
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        except (AttributeError, OSError):
            pass
        super().server_bind()


try:
    with DualStackServer(("::", PORT), NoCacheHTTPRequestHandler) as httpd:
        print(f"Quick Basket server running at http://localhost:{PORT} with cache-busting headers")
        sys.stdout.flush()
        httpd.serve_forever()
except Exception as e:
    print(f"Server error on port {PORT}: {e}")
    sys.stdout.flush()
