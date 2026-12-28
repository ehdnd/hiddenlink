"""Temporary: a TLS server that plays the tablet, a name for it, and the probe."""
import hashlib, os, socket, ssl, struct, subprocess, sys, tempfile, threading, time

folder = tempfile.mkdtemp()
key, cert = f"{folder}/key.pem", f"{folder}/cert.pem"
subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-subj", "/CN=HiddenLink",
                "-days", "3000", "-keyout", key, "-out", cert], check=True, stderr=subprocess.DEVNULL)
point = subprocess.run(["openssl", "ec", "-in", key, "-pubout", "-outform", "DER"], check=True, capture_output=True).stdout[-65:]
pin = hashlib.sha256(point).hexdigest()
print(sys.version, ssl.OPENSSL_VERSION, len(point), point[0], flush=True)
began = time.monotonic()

def say(text):
    print(f"    server [{(time.monotonic() - began) * 1000:.0f}] {text}", flush=True)

def serve(raw, context, peer):
    try:
        conn = context.wrap_socket(raw, server_side=True)
        hello = b""
        while len(hello) < 33:
            part = conn.recv(33 - len(hello))
            if not part:
                return say(f"ended before the hello from {peer}")
            hello += part
        mode = hello[1:].rstrip(b"\0").decode()
        say(f"{peer} says {hello[0]} {mode}, {conn.version()} {conn.cipher()[0]}")
        if mode == "close":
            conn.close()
        elif mode == "unwrap":
            conn.unwrap()
            conn.close()
        elif mode == "reset":
            conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            conn.close()
        elif mode.startswith("talk"):
            time.sleep(0.3)
            conn.sendall(b"\5\2\0\2")
            if mode == "talkclose":
                conn.close()
            else:
                time.sleep(30)
        elif mode == "watch":
            say(f"watch: {conn.recv(100)!r}")
            conn.close()
        else:
            time.sleep(60)
    except OSError as error:
        say(f"{peer}: {error!r}")

def listen():
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.num_tickets = 0
    context.sni_callback = lambda sock, name, ctx: say(f"asks for the name {name!r}")
    listener = socket.create_server(("::", 0), family=socket.AF_INET6, dualstack_ipv6=True, backlog=200)
    def accept():
        while True:
            conn, peer = listener.accept()
            threading.Thread(target=serve, args=(conn, context, peer[:2]), daemon=True).start()
    threading.Thread(target=accept, daemon=True).start()
    return listener.getsockname()[1]

def announce(name, port, host="127.0.0.1"):
    return subprocess.Popen(["dns-sd", "-P", name, "_hiddenlink-tab._tcp", "local", str(port), name + ".local", host], stdout=subprocess.DEVNULL)

port = listen()
first = announce("tab" + os.urandom(4).hex(), port)
command = sys.argv[1:]
say(f"port {port}, runs {command}")
probe = subprocess.Popen(command + [pin, "16"])
time.sleep(11)
say("the name goes, another one comes")
first.terminate()
second = announce("tab" + os.urandom(4).hex(), listen())
probe.wait(timeout=30)
second.terminate()
say("done")
