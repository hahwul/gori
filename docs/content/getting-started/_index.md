+++
title = "Install gori and Capture Your First Request"
description = "Install gori, trust its CA, and capture your first HTTP request with the terminal proxy."
weight = 10
+++

Install gori, get live traffic into History, learn a few Day-1 keys, and send your first Repeater request.

## What You'll Learn

1. How to install and build gori
2. Starting the proxy and trusting the root CA (including a pre-trusted browser)
3. Capturing, filtering, and inspecting your first flows
4. The two discovery surfaces: command palette (`Ctrl-P`) and space menu (`Space`)
5. Sending a flow to Repeater / Fuzzer and running one send
6. Where gori stores its data and how to configure it
7. Connecting an AI agent to the same project over MCP

## What Is gori?

gori (고리, Korean for *ring, link, loop*) is a keyboard-driven HTTP/HTTPS **intercepting proxy** and web-hacking toolkit that runs in your terminal. It sits *in the loop* between your client and the target, records every request/response as a *flow*, and gives you a pentest workbench to inspect, replay, fuzz, and scan that traffic without leaving the shell.

It understands **HTTP/1.1, HTTP/2, HTTP/3, WebSocket, gRPC, and Server-Sent Events**, and decodes common formats inline: JWT, SAML, GraphQL, protobuf, MessagePack and CBOR. The core project and testing workflows use the same engines in the TUI, `gori run`, and the built-in [MCP server](/guide/mcp/), so agents and scripts can drive the same project. TUI navigation is not part of that surface. The [capability matrix](/reference/capabilities/) lists the boundaries.

## Next Steps

- [Installation](/getting-started/installation/): Homebrew, Chocolatey, the AUR, Nix, Docker, a binary, or from source
- [Quick Start](/getting-started/quick-start/): capture, keys, and your first Repeater
- [Playbooks](/playbooks/): follow-along lessons for each workflow, from scoping to reporting
- [AI Setup](/getting-started/ai-setup/): connect an AI agent to the project over MCP
- [Configuration](/getting-started/configuration/): settings, storage, and the CA
