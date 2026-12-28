"""Temporary: with the key of the trust, where does the program wait for other processes?"""
import os, subprocess, sys, time
os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../iphone/app"))
for key in "trust", "handshake":
    environment = dict(os.environ, HL_KEY=key)
    with open(f"/tmp/{key}.log", "w") as log:
        test = subprocess.Popen([sys.executable, "Tests/test-server.py", "--code", "123456", "--phone",
                                 "build/hiddenlink-cli --port 7896 --code 123456 --egress any --tablet {tablet}"], stdout=log, stderr=log, env=environment)
        time.sleep(14)
        pid = subprocess.run(["pgrep", "-x", "hiddenlink-cli"], capture_output=True, text=True).stdout.split()[0]
        subprocess.run(["sample", pid, "12", "1", "-file", f"/tmp/{key}.txt"], capture_output=True)
        test.wait()
    text = open(f"/tmp/{key}.log").read()
    print(f"==== {key}: {text.splitlines()[-1]}")
    print("\n".join(line[:200] for line in text.splitlines() if "NOTOURS" in line or "END call" in line or line.startswith("FAILED"))[:3000])
    subprocess.run([sys.executable, "../../ci/iphone/diag-waits.py", f"/tmp/{key}.txt"])
    print(subprocess.run(["grep", "-c", "pin(by:)\\|pin(from:)", f"/tmp/{key}.txt"], capture_output=True, text=True).stdout.strip(), "lines about the key", flush=True)
