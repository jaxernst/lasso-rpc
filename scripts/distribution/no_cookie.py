"""Boot a container configured to cluster but given no RELEASE_COOKIE, and check that it
serves reads alone, says why in its log, and listens on no port but its HTTP port."""
import argparse
import json
import secrets
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

from upstream import Upstream


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", required=True)
    args = parser.parse_args()
    credential = secrets.token_hex(24)
    upstream = Upstream(credential)
    name = "lasso-no-cookie-" + secrets.token_hex(4)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]

    def request(path, payload=None):
        data = json.dumps(payload).encode() if payload is not None else None
        req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=20) as response:
                return response.status, response.read().decode()
        except urllib.error.HTTPError as error:
            return error.code, error.read().decode()

    def lasso(*parts):
        return subprocess.run(["docker", "exec", name, "/app/bin/lasso", *parts], text=True, capture_output=True)

    with tempfile.TemporaryDirectory(prefix="lasso-no-cookie-") as directory:
        profiles = Path(directory)
        (profiles / "public.yml").write_text(f'''---
name: No cookie
slug: public
---
chains:
  ethereum:
    chain_id: 1
    providers:
      - id: first
        url: http://host.docker.internal:{upstream.port}/first
        priority: 1
        headers:
          X-Release-Test: ${{LASSO_TEST_CREDENTIAL}}
''')
        (profiles / "public.yml").chmod(0o644)
        profiles.chmod(0o755)
        subprocess.run([
            "docker", "run", "--detach", "--name", name, "--publish", f"127.0.0.1:{port}:4000",
            "--add-host", "host.docker.internal:host-gateway",
            "--mount", f"type=bind,source={profiles},target=/profiles,readonly",
            "--env", "LASSO_PROFILES_DIR=/profiles",
            "--env", f"LASSO_TEST_CREDENTIAL={credential}",
            "--env", "LASSO_NODE_ID=ci-no-cookie",
            "--env", "PHX_HOST=localhost",
            "--env", "PHX_SCHEME=http",
            "--env", f"SECRET_KEY_BASE={secrets.token_hex(64)}",
            "--env", "CLUSTER_DNS_QUERY=lasso.internal",
            "--env", "CLUSTER_NODE_BASENAME=lasso",
            "--env", "RELEASE_DISTRIBUTION=name",
            args.image,
        ], check=True, capture_output=True)
        try:
            for _ in range(60):
                try:
                    if request("/api/health")[0] == 200:
                        break
                except OSError:
                    pass
                time.sleep(1)
            else:
                raise AssertionError("Container without RELEASE_COOKIE did not become healthy")

            read = {"jsonrpc": "2.0", "method": "eth_blockNumber", "params": [], "id": 1}
            status, body = request("/rpc/ethereum", read)
            assert status == 200 and json.loads(body).get("result") == hex(upstream.height), body
            assert upstream.authenticated > 0

            health = json.loads(request("/api/health")[1])
            assert health["cluster"]["enabled"] is False, health["cluster"]

            logs = subprocess.run(["docker", "logs", name], text=True, capture_output=True)
            assert "runs alone without Erlang distribution" in logs.stdout + logs.stderr

            tables = subprocess.run(["docker", "exec", name, "cat", "/proc/net/tcp", "/proc/net/tcp6"],
                                    text=True, capture_output=True, check=True).stdout
            listening = {line.split()[1].split(":")[1] for line in tables.splitlines()[1:]
                         if len(line.split()) > 3 and line.split()[3] == "0A"}
            assert listening == {"0FA0"}, f"Listening ports (hex): {sorted(listening)}"

            for command in [["reload"], ["rpc", "IO.puts(node())"], ["remote"]]:
                result = lasso(*command)
                assert result.returncode != 0, f"{command[0]} reached a node without RELEASE_COOKIE"
                assert "RELEASE_COOKIE is not set" in result.stderr, result.stderr

            print("PASS Without RELEASE_COOKIE a clustered container serves reads alone, says why, "
                  "listens only on 4000 and explains reload, rpc and remote", flush=True)
        except Exception:
            logs = subprocess.run(["docker", "logs", "--tail", "100", name], text=True, capture_output=True)
            print((logs.stdout + logs.stderr).replace(credential, "[redacted]"))
            raise
        finally:
            subprocess.run(["docker", "rm", "--force", name], capture_output=True)
            upstream.close()


if __name__ == "__main__":
    main()
