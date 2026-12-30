#!/usr/bin/env python3
"""Changes the code of build/hiddenlink-cli while it runs, as the app does when the user makes a new one.

The app shows a new code at once if a tablet was there, and says nothing about codes if there was none.
"""

import pathlib
import re
import socket
import subprocess
import threading
import time

PORT = 7897
SERVER = pathlib.Path(__file__).resolve().parent.parent / "build" / "hiddenlink-cli"

ACCEPTED = b"\1\0"
REJECTED = b"\1\1"


def visit():
    """A tablet that has no code yet goes away when it is asked for one."""
    connection = socket.create_connection(("127.0.0.1", PORT), timeout=10)
    connection.sendall(b"\5\1\2")
    assert connection.recv(2) == b"\5\2"
    return connection


def enter(code):
    connection = visit()
    connection.sendall(b"\1\3tab\6" + code.encode())
    return connection, connection.recv(2)


def answer_to(code):
    connection, answer = enter(code)
    connection.close()
    return answer


def wait_until(condition, problem, seconds=10):
    end = time.monotonic() + seconds
    while not condition():
        assert time.monotonic() < end, problem()
        time.sleep(0.05)


def main():
    command = [SERVER, "--port", str(PORT), "--code", "111111", "--egress", "any"]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as server:
        lines = []
        tablets = []  # what the server said about the tablet, without repetitions

        def listen():
            for line in server.stdout:
                lines.append(line)
                found = re.search(r"tablet=(\w+)", line)
                if found and tablets[-1:] != [found[1]]:
                    tablets.append(found[1])

        def change_code(code):
            server.stdin.write(code + "\n")
            server.stdin.flush()

        story = []

        def expect(tablet):
            story.append(tablet)
            wait_until(lambda: tablets == story, lambda: f"expected {story}, not {tablets}")

        threading.Thread(target=listen, daemon=True).start()
        try:
            wait_until(lambda: any(line.startswith("listening") for line in lines), lambda: f"not listening: {lines}")

            change_code("222222")
            time.sleep(2.5)  # The server tells its state once a second.
            expect("absent")

            assert answer_to("111111") == REJECTED, "the first code still works"
            expect("wrongCode")
            visit().close()
            expect("withoutCode")
            tablet, answer = enter("222222")
            assert answer == ACCEPTED, "the second code does not work"
            expect("connected")

            change_code("333333")
            expect("withoutCode")  # before the tablet comes back
            try:
                assert tablet.recv(1) == b"", "the tablet may go on with the second code"
            except ConnectionResetError:
                pass
            tablet.close()
            assert answer_to("222222") == REJECTED, "the second code still works"
            expect("wrongCode")
            assert answer_to("333333") == ACCEPTED, "the third code does not work"
            expect("connected")
        finally:
            server.kill()
    print("ok     a new code")


main()
