"""MCP 2025-06-18 JSON-RPC 2.0 request router for the Leverage code graph."""

import copy

SERVER_INFO = {
    "name": "leverage-code-graph",
    "title": "Leverage Code & Contract Graph",
    "version": "2.0.0",
}

SUPPORTED_PROTOCOL_VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")
DEFAULT_PROTOCOL_VERSION = "2025-06-18"

SERVER_INSTRUCTIONS = (
    "Read-only local code and contract graph for the Leverage repository "
    "(Ruby API, Swift Mac app, OpenAPI/JSON contracts, PostgreSQL schema, PRD requirements, and ADRs). "
    "Call graph_summary first when orienting; call graph_trace_operation, graph_trace_event, "
    "graph_trace_table, or graph_trace_requirement before broad grep scans; and call graph_impact "
    "or graph_changed_impact before editing or choosing tests. Always verify exact runtime behavior "
    "in source files before making claims or edits."
)


def _supports_2025_06_18(version):
    return version >= "2025-06-18"


def _supports_2025_03_26(version):
    return version >= "2025-03-26"


def _project_tool(tool, version):
    out = copy.deepcopy(tool)
    if not _supports_2025_06_18(version):
        out.pop("title", None)
        out.pop("outputSchema", None)
    if not _supports_2025_03_26(version):
        out.pop("annotations", None)
    return out


def _project_named_item(item, version):
    out = copy.deepcopy(item)
    if not _supports_2025_06_18(version):
        out.pop("title", None)
    return out


def handle_request(
    cg,
    tools_mod,
    resources_mod,
    prompts_mod,
    root,
    db_path,
    msg,
    protocol_version=None,
    session_state=None,
):
    if not isinstance(msg, dict):
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: expected JSON object"},
        }

    has_id = "id" in msg
    req_id = msg.get("id")
    if has_id and not (
        req_id is None
        or isinstance(req_id, str)
        or (isinstance(req_id, int) and not isinstance(req_id, bool))
    ):
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: invalid id"},
        }

    if msg.get("jsonrpc") != "2.0":
        return {
            "jsonrpc": "2.0",
            "id": req_id if has_id else None,
            "error": {"code": -32600, "message": "Invalid Request: jsonrpc must be '2.0'"},
        }

    if has_id and req_id is None:
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: id must not be null"},
        }

    method = msg.get("method")
    if not isinstance(method, str) or not method:
        return {
            "jsonrpc": "2.0",
            "id": req_id if has_id else None,
            "error": {"code": -32600, "message": "Invalid Request: method must be a non-empty string"},
        }

    # Notifications omit "id" and expect no reply.
    if not has_id:
        return None

    raw_params = msg.get("params")
    if raw_params is None:
        params = {}
    elif isinstance(raw_params, dict):
        params = raw_params
    else:
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32602, "message": "Invalid params: expected JSON object"},
        }

    active_version = (
        protocol_version
        or (session_state.get("protocol_version") if isinstance(session_state, dict) else None)
        or DEFAULT_PROTOCOL_VERSION
    )

    if method == "initialize":
        if "protocolVersion" in params:
            proto = params["protocolVersion"]
            if not isinstance(proto, str) or not proto.strip() or len(proto) > 64:
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {
                        "code": -32602,
                        "message": "Invalid params: protocolVersion must be a non-empty string (<= 64 chars)",
                    },
                }
        else:
            proto = None
        negotiated = proto if proto in SUPPORTED_PROTOCOL_VERSIONS else DEFAULT_PROTOCOL_VERSION
        if isinstance(session_state, dict):
            session_state["protocol_version"] = negotiated
        server_info = (
            dict(SERVER_INFO)
            if _supports_2025_06_18(negotiated)
            else {k: v for k, v in SERVER_INFO.items() if k != "title"}
        )
        init_result = {
            "protocolVersion": negotiated,
            "capabilities": {
                "tools": {"listChanged": False},
                "resources": {"subscribe": False, "listChanged": False},
                "prompts": {"listChanged": False},
            },
            "serverInfo": server_info,
        }
        if _supports_2025_03_26(negotiated):
            init_result["instructions"] = SERVER_INSTRUCTIONS
        return {"jsonrpc": "2.0", "id": req_id, "result": init_result}

    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}

    if method == "tools/list":
        tools = [_project_tool(t, active_version) for t in tools_mod.TOOLS]
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": tools}}

    if method == "tools/call":
        tool_name = params.get("name")
        arguments = params.get("arguments")
        if arguments is not None and not isinstance(arguments, dict):
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": "Invalid params: arguments must be a JSON object"},
            }
        try:
            result = tools_mod.dispatch_tool(
                cg,
                root,
                db_path,
                tool_name,
                arguments,
                include_structured=_supports_2025_06_18(active_version),
            )
            return {"jsonrpc": "2.0", "id": req_id, "result": result}
        except tools_mod.InvalidToolParams as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": str(exc)},
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": f"Error: {exc}"}],
                    "isError": True,
                },
            }

    if method == "resources/list":
        resources = [_project_named_item(r, active_version) for r in resources_mod.RESOURCES]
        return {"jsonrpc": "2.0", "id": req_id, "result": {"resources": resources}}

    if method == "resources/templates/list":
        templates = [_project_named_item(t, active_version) for t in resources_mod.RESOURCE_TEMPLATES]
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"resourceTemplates": templates},
        }

    if method == "resources/read":
        uri = params.get("uri")
        try:
            result = resources_mod.read_resource(cg, root, db_path, uri)
            return {"jsonrpc": "2.0", "id": req_id, "result": result}
        except resources_mod.InvalidResourceParams as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": str(exc)},
            }
        except resources_mod.ResourceNotFoundError as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32002, "message": str(exc), "data": {"uri": exc.uri}},
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32603, "message": f"Internal error reading resource: {exc}"},
            }

    if method == "prompts/list":
        prompts = [_project_named_item(p, active_version) for p in prompts_mod.PROMPTS]
        return {"jsonrpc": "2.0", "id": req_id, "result": {"prompts": prompts}}

    if method == "prompts/get":
        prompt_name = params.get("name")
        arguments = params.get("arguments")
        try:
            result = prompts_mod.get_prompt(prompt_name, arguments)
            return {"jsonrpc": "2.0", "id": req_id, "result": result}
        except prompts_mod.InvalidPromptParams as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": str(exc)},
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32603, "message": f"Internal error rendering prompt: {exc}"},
            }

    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }
