# ASCII framing keeps binary SFTP packets intact through the Session Manager PTY.
# This adapter is sent in memory; it opens no listener and installs no remote file.
import base64
import os
import pwd
import subprocess
import sys
import threading

server = subprocess.Popen([sys.argv[1], '-d', pwd.getpwuid(os.geteuid()).pw_dir], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)

def input_loop():
    try:
        while True:
            line = sys.stdin.buffer.readline(65537)
            if not line:
                break
            if len(line) > 65536:
                raise ValueError('oversized frame')
            data = base64.b64decode(line.strip(), validate=True)
            server.stdin.write(data)
            server.stdin.flush()
    except Exception:
        server.terminate()
        os._exit(1)
    finally:
        server.stdin.close()

threading.Thread(target=input_loop, daemon=True).start()
sys.stdout.buffer.write(b'\x1eRMUX_SFTP_READY\x1f')
sys.stdout.buffer.flush()
try:
    while True:
        data = os.read(server.stdout.fileno(), 16384)
        if not data:
            break
        sys.stdout.buffer.write(base64.b64encode(data) + b'\n')
        sys.stdout.buffer.flush()
finally:
    server.terminate()
    server.wait()
