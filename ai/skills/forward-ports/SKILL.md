---
name: forward-ports
description: Find every TCP port the current project listens on and print a Rex command that forwards them all to a client machine, plus one that removes the forwards. Use when the user invokes `/forward-ports`, or wants to reach this project's dev servers from another device (e.g. "forward the ports to my Air", "which ports do I need to forward").
---

# Forward a project's ports over Rex

This machine is the Rex host; the user runs the printed commands on their client.

## 1. Gather the ports (subagent)

Hand the search to an Explore subagent ("very thorough") scoped to the project root. Ask it to return a table of **port, service, how it's started, and who connects to it**, drawn from:

- dev server scripts and flags (`package.json`, `project.json`, Makefiles, Procfiles)
- env files (`PORT=`, `*_URL=http://localhost:…`) and defaults in code (`process.env.PORT ?? …`)
- `docker-compose*.yml` published ports (note `127.0.0.1:`-only bindings)
- CLIs and tooling (relays, debuggers, docs sites, Metro/Expo, Storybook)

## 2. Decide what the client needs

Sort the ports into three groups:

- **Forward**: something on the client opens it (the browser, a simulator or the app calling a backend).
- **Optional**: dashboards and tools the user might open (Grafana, trace viewers).
- **Skip**: ports only reached from the host (DBs, internal services, gateways).

Check which ports are listening right now (`lsof -iTCP -sTCP:LISTEN`) and mark them.

## 3. Print the commands

The client reaches this host's Rex server at the address in `rex whoami --json` (`.tailscale.https.url`, else ask). The forward blocks go in the current session (`.session_id`).

Forward (runs until Ctrl+C), one `-L` per port in the "Forward" group:

```sh
rex -S <host-url> forward new -s <session> -L 3001:127.0.0.1:3001 -L 8081:127.0.0.1:8081
```

Clear (closes every forward in that session):

```sh
rex -S <host-url> forward close -s <session> --all
```

Use `127.0.0.1` as the target, since many dev servers bind only to loopback. If a port is already in use on the client, map it to a different local port (`-L 13000:127.0.0.1:3000`) and say so.

## Output

Show the three groups as short tables, then the two commands. Nothing else.
