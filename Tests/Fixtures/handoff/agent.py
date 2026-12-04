"""ACP peer for the isolated handoff flow. Echo the transcript evidence and actual launch cwd."""
import json
import os
import sys

mode = "auto"
for line in sys.stdin:
    packet = json.loads(line)
    if "id" not in packet:
        continue
    method, params = packet["method"], packet.get("params", {})
    result = {}
    if method == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {}}
    elif method == "session/new":
        assert not params.get("mcpServers")
        result = {"sessionId": "fixture", "modes": {"currentModeId": mode, "availableModes": [
            {"id": name, "name": name} for name in ("auto", "plan")]}}
    elif method == "session/set_mode":
        mode = params["modeId"]
    elif method == "session/prompt":
        text = params["prompt"][0]["text"]
        if mode == "plan":
            assert "Ledger.swift" in text and "Verify the rounding fix" in text
            assert "current-branch" in text and "obsolete-branch" not in text
            reply = "Verify the rounding fix in Ledger.swift."
            if "DecimalTests.swift" in text:
                reply += " Also check DecimalTests.swift."
        else:
            reply = os.getcwd() + "\n" + text
        print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": "fixture", "update": {"sessionUpdate": "agent_message_chunk",
                                               "content": {"type": "text", "text": reply}}}}))
        result = {"stopReason": "end_turn"}
    print(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result}), flush=True)
