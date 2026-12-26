import json
import select
import subprocess
import sys

binary = sys.argv[1]

class Client:
    def __init__(self, version):
        self.p = subprocess.Popen([binary, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        reply = self.call("initialize", {"protocolVersion": version, "capabilities": {},
                                          "clientInfo": {"name": "fixture", "version": "1"}})
        assert reply["result"]["protocolVersion"] == version
        self.send({"method": "notifications/initialized"})

    def send(self, body):
        self.p.stdin.write(json.dumps(dict(body, jsonrpc="2.0")).encode() + b"\n")
        self.p.stdin.flush()

    def read(self):
        assert select.select([self.p.stdout], [], [], 40)[0]
        return json.loads(self.p.stdout.readline())

    def call(self, method, params):
        self.send({"id": "request", "method": method, "params": params})
        value = self.read()
        assert value["id"] == "request", value
        return value

    def tool(self, name, args=None, fail=False):
        reply = self.call("tools/call", {"name": "storage_" + name, "arguments": args or {}})["result"]
        assert reply["isError"] == fail and reply["content"][0]["type"] == "text", reply
        return reply["structuredContent"]["error" if fail else "data"]

    def close(self):
        self.p.stdin.close()
        assert self.p.wait(timeout=10) == 0
