+++
title = "Install gori and Capture Your First Request"
description = "Install gori, trust its CA, and capture your first HTTP request with the terminal proxy."
weight = 10
+++

New to gori? The [Quick Start](/getting-started/quick-start/) introduces the keyboard shortcuts as you follow a request from History to Repeater.

## What You'll Learn

1. Install gori or build it from source.
2. Start the proxy and choose how your browser trusts the root CA.
3. Capture, filter, and inspect your first flows.
4. Find commands in the Space menu (`Space`) and command palette (`Ctrl-P`).
5. Send a flow to Repeater or Fuzzer and run it once.
6. Find your project data and change your settings.
7. Connect an AI agent to the same project over MCP.

## What Is gori?

gori (고리, Korean for *ring* or *link*) is a keyboard-driven HTTP/HTTPS **intercepting proxy** for the terminal. It records each request and response between your client and the server as a *flow*. You can inspect, replay, fuzz, and scan that traffic in the terminal.

gori supports **HTTP/1.1, HTTP/2, HTTP/3, WebSocket, gRPC, and Server-Sent Events**. It decodes JWT, SAML, GraphQL, protobuf, MessagePack, and CBOR inline.

The TUI, `gori run`, and the built-in [MCP server](/guide/mcp/) share the same engine, so scripts and agents can work on the same project as you. Some actions, such as navigating between tabs, are specific to the TUI. The [capability matrix](/reference/capabilities/) lists what each interface supports.

## Next Steps

- [Installation](/getting-started/installation/) lists packages, prebuilt binaries, and instructions for building from source.
- [Quick Start](/getting-started/quick-start/) covers keyboard shortcuts, your first capture, and replaying a request in Repeater.
- [Playbooks](/playbooks/) cover tasks from defining scope to writing a report.
- [AI Setup](/getting-started/ai-setup/) explains how to connect an agent to your project over MCP.
- [Configuration](/getting-started/configuration/) covers storage locations, preferences, and the CA.
