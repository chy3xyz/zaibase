# Tooling Module

Tool registry, tool runner, script host, MCP client/server and the command
surface that exposes tools as commands.

## Module Layout

```
src/tooling/
├── root.zig             # Public API re-exports
├── tool_definition.zig  # ToolDefinition, execution kinds, authorities
├── tool_registry.zig    # Registry of known tools
├── tool_runner.zig      # Executes native and script tools
├── tool_context.zig     # Context handed to a native tool
├── script_contract.zig  # Script request/result contract
├── script_host.zig      # Runs external scripts over stdio
├── runtime.zig          # ToolingRuntime: wires registry + runner + events
├── adapters/            # Command surface over tools
├── bundled/             # Tools shipped with the framework
└── mcp/                 # MCP client, server, transports and protocol types
```

## Tool Runner

```zig
var runner = ToolRunner.init(allocator, &registry, &effects, &script_host, logger, bus);

var result = try runner.run(.{
    .tool_id = "repo.health",
    .request = .{ .request_id = "r1", .source = .cli, .authority = .public },
    .params = &.{.{ .key = "path", .value = .{ .string = "." } }},
});
defer result.deinit(allocator);
```

The runner enforces the authority of the request, validates the parameters
against the tool definition and emits `tool.started` / `tool.completed` /
`tool.failed` events.

## MCP

The framework implements the MCP protocol side; the wire is supplied by the
product.

### Server

```zig
var server = McpServer.init(allocator);
defer server.deinit();

try server.registerTool(.{
    .name = "echo",
    .description = "Echo the given text",
    .input_schema = "{\"type\":\"object\"}",
});
try server.registerToolHandler("echo", echo_handler);

const response = try server.handleRequest(.{ .id = 1, .method = "tools/list" });
defer server.freeResponse(response);
```

Supported methods: `tools/list` (advertises the registered tools) and
`tools/call` (dispatches to the registered handler). Unknown methods answer
with JSON-RPC error `-32601`, unknown tools with `-32601`, invalid params
with `-32602` and handler failures with `-32000`.

### Client

```zig
var client = McpClient.init(allocator);
defer client.deinit();

const tools = try client.listTools(transport);
defer allocator.free(tools);

var result = try client.callTool(transport, "echo", "{\"text\":\"hi\"}");
defer result.deinit(allocator);
```

### Transports

`McpTransport` is a vtable (`send`, optional `close`). Three transports ship
with the framework:

| Transport | Use |
|-----------|-----|
| `InProcess` | Forwards to a local `McpServer` — local calls and tests. |
| `Lines` | Newline delimited JSON over any byte stream the product provides. |
| `Stdio` | Spawns an MCP server process and speaks JSON lines over its pipes. |

```zig
var stdio = try McpStdio.init(allocator, io, &.{ "mcp-server", "--stdio" });
defer stdio.deinit();

var result = try client.callTool(stdio.asTransport(), "echo", "{\"text\":\"hi\"}");
```

An http transport is supplied by the product.

Runnable example: `examples/mcp_tools_demo.zig`.
