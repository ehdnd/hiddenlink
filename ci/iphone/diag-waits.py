"""Temporary: in a sample, all ways from a queue to a message that waits for the answer of another process."""
import re, sys
ways, path, thread, busy = {}, [], "", {}
for line in open(sys.argv[1]).read().split("Binary Images:")[0].split("Total number in stack")[0].splitlines():
    match = re.match(r"^([ +!:|]*)(\d+) (.*)$", line)
    if not match:
        continue
    depth, count, name = len(match[1]), int(match[2]), re.sub(r"\s+\(in .*", "", match[3])
    if name.startswith("Thread_"):
        thread, path = match[3], []
        busy[thread] = count
        continue
    while path and path[-1][0] >= depth:
        path.pop()
    path.append((depth, name))
    if name == "xpc_connection_send_message_with_reply_sync":
        steps = [n for _, n in path if not re.match(r"_?dispatch|_pthread|start_wq|_dispatch|\?\?\?|DYLD", n)]
        key = (re.sub(r"^Thread_\S+\s*", "", thread), " > ".join(s[:70] for s in steps[-9:]))
        ways[key] = ways.get(key, 0) + count
for (queue, way), count in sorted(ways.items(), key=lambda item: -item[1])[:14]:
    print(f"{count:5} {queue[:70]}\n        {way}")
print("threads:", "; ".join(f"{t[:80]} {n}" for t, n in busy.items())[:1500])
