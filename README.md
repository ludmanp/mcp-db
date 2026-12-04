# mcp-db

Global launcher for read-only MySQL MCP servers, usable from any project's
`.mcp.json`. Generalized from the per-project script in Chatsurf
(`scripts/mcp-mysql-ssh-tunnel.sh`) so one script serves every project.

It loads a named profile, opens a tunnel when needed, then starts
[`@hovecapital/read-only-mysql-mcp-server`](https://www.npmjs.com/package/@hovecapital/read-only-mysql-mcp-server)
(SELECT-only queries) wired to that database.

## Prerequisites

- macOS or Linux with `bash`, `nc` and `readlink -f`.
- Node.js with `npx` (the MCP server runs via `npx -y`).
- `npm install` in this repo once: `check-db.js` needs the repo-local `mysql2`.
- kube mode: `kubectl` with a context that may create pods and port-forward in the
  target namespace. ssh mode: key-based `ssh` to the jump host.
- direct mode: network access to the database (often a VPN).

## Install

```bash
git clone https://github.com/ludmanp/mcp-db.git ~/Projects/AI/mcp-db
cd ~/Projects/AI/mcp-db && npm install
mkdir -p ~/.local/bin ~/.config/mcp-db
ln -s ~/Projects/AI/mcp-db/mcp-mysql-tunnel.sh ~/.local/bin/mcp-mysql-tunnel.sh
```

## Profiles

One env file per database in `~/.config/mcp-db/<profile>.env` (chmod 600 —
they hold credentials and are never committed anywhere). The variables present
select the connection mode:

| Mode   | Trigger                | Path |
|--------|------------------------|------|
| ssh    | `MCP_SSH_DEST` set     | `ssh -L` tunnel through a jump host |
| kube   | `MCP_KUBE_CONTEXT` set | socat proxy pod + `kubectl port-forward` |
| direct | neither set            | straight TCP to `MYSQL_HOST` |

See `examples/` for a template of each mode. `MYSQL_USER`, `MYSQL_PASS`,
`MYSQL_DB` are always required.

The kube mode exists for databases reachable only from inside a cluster VNet
(e.g. Azure Database for MySQL with public access disabled). It creates a
small `alpine/socat` pod named `mcp-db-proxy-<profile>` on first use and
leaves it running for fast reconnects; remove it with:

```bash
kubectl --context <ctx> -n <ns> delete pod mcp-db-proxy-<profile>
```

## TLS

`@hovecapital/read-only-mysql-mcp-server` passes no `ssl` option to mysql2, so on
its own it cannot log in as a user created with `REQUIRE SSL`. With `MYSQL_SSL=1`
in the profile the launcher preloads `mysql2-tls.cjs` (`NODE_OPTIONS=--require`),
which adds `ssl` to every mysql2 `createConnection`/`createPool` call:

| Variable | Effect |
|---|---|
| `MYSQL_SSL=1` | TLS on; the server certificate chain is verified against Node's bundled root CAs |
| `MYSQL_SSL_CA=<path>` | verify against this PEM file instead |
| `MYSQL_SSL_VERIFY_IDENTITY=1` | also check the certificate name against `MYSQL_HOST` (direct mode only: a tunnel ends at `127.0.0.1`) |
| `MYSQL_SSL_REJECT_UNAUTHORIZED=0` | encrypt without verifying the chain (last resort) |

TLS is negotiated inside the MySQL protocol, so it passes through the ssh and
kube tunnels end to end. With `MYSQL_SSL=1` the health check below runs through
mysql2 and this hook, and prints the login user and the TLS cipher.

## Wiring into a project

`.mcp.json` in the project (or workspace) root:

```json
{
    "mcpServers": {
        "db-prod": {
            "command": "/Users/<you>/.local/bin/mcp-mysql-tunnel.sh",
            "args": ["tron-prod"]
        }
    }
}
```

Use the absolute path: the MCP client does not always start servers with a PATH
that contains `~/.local/bin`. The client reads the profile only when it starts
the server, so after changing a profile reconnect the server (`/mcp` in Claude
Code) or start a new session.

If the database is unreachable when the client starts the server (VPN down, no
`kubectl` access), the server fails and its tools are missing for the whole
session. Fix the access, then reconnect.

## Health check without starting the MCP server

```bash
MCP_TUNNEL_CHECK_ONLY=1 mcp-mysql-tunnel.sh tron-prod                        # tunnel only
MCP_TUNNEL_CHECK_ONLY=1 MCP_TUNNEL_CHECK_DB=1 mcp-mysql-tunnel.sh tron-prod  # tunnel + SELECT 1
```

The DB check uses the `mysql` CLI when installed and `MYSQL_SSL` is not set,
otherwise `check-db.js`
with the repo-local `mysql2` (the same driver the MCP server uses — run
`npm install` in this repo once to get it).

Tunnel logs: `$TMPDIR/mcp-db-<profile>.log`.

## Setting it up with an AI agent

The steps an agent (Claude Code, Codex) follows to set this up for its user:

1. Check the prerequisites above; run Install.
2. Copy the matching `examples/*.env.example` to `~/.config/mcp-db/<profile>.env`
   and `chmod 600` it. Fill in every value except `MYSQL_PASS`.
3. **The user writes `MYSQL_PASS` into the file in their own editor.** The agent
   never asks for the password in chat, never reads it back, never prints the
   profile file and never passes the password on a command line. To show the
   profile, mask the value: `sed -E 's/^(MYSQL_PASS)=.*/\1=<set>/' <file>`.
4. Run the health check with `MCP_TUNNEL_CHECK_DB=1`. It must end with
   `MySQL query OK`; with `MYSQL_SSL=1` it also prints `user=... tls=<cipher>`.
5. Add the server to the project's `.mcp.json` (see Wiring), then reconnect it.
6. Run one read-only query through the MCP tool to confirm the user it logs in as.

Typical failures:

| Output | Cause |
|---|---|
| `unreachable (VPN down?) - failing fast` | direct mode: no route to the database |
| `Proxy pod ... did not become ready` | kube mode: no `kubectl` access or the image cannot be pulled |
| MySQL error 1045 | wrong password, or TLS required and `MYSQL_SSL=1` missing |
| `self-signed certificate` / `unable to verify` | set `MYSQL_SSL_CA` to the server's CA file |
| `Hostname/IP does not match` | `MYSQL_SSL_VERIFY_IDENTITY=1` through a tunnel: drop it there |
