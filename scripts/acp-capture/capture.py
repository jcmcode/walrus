#!/usr/bin/env python3
"""Record raw ACP traffic under the ignored raw/ directory beside this script."""
import argparse
import json, os, subprocess, threading, time
from pathlib import Path
HOME = os.path.expanduser("~")
AD = f"{HOME}/Library/Application Support/walrus/adapters/node_modules/.bin"
REPO = os.environ.get("ACP_REPO", "/tmp/acp-repo")
OUT = Path(__file__).resolve().parent / "raw"
STATE = OUT / ".state.json"
CMDS = {"agy": ["agy", "acp"], "claude": [f"{AD}/claude-agent-acp"], "codex": [f"{AD}/codex-acp"]}
PROMPTS = {
 "a_basic": "Reply with just OK",
 "b_tools": "Read hello.py, then create a file NOTES.md containing one line 'hi'. Then run `ls`.",
 "c_cancel": "Count slowly from 1 to 50, explaining each number in a full sentence.",
}
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("agent", choices=CMDS)
parser.add_argument("scenario", choices=(*PROMPTS, "d_load", "e_setters", "f_perm"))
args = parser.parse_args()
agent, scenario = args.agent, args.scenario
OUT.mkdir(mode=0o700, exist_ok=True)
agent_dir = OUT / agent
agent_dir.mkdir(exist_ok=True)
logf = (agent_dir / f"{scenario}.jsonl").open("w")
lock = threading.Lock(); t0 = time.time()
def log(d, msg):
    with lock:
        logf.write(json.dumps({"t": round(time.time()-t0, 3), "dir": d, "msg": msg}) + "\n"); logf.flush()
p = subprocess.Popen(CMDS[agent], cwd=REPO, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
def send(m):
    log("out", m); p.stdin.write(json.dumps(m) + "\n"); p.stdin.flush()
resp = {}; cv = threading.Condition(); updates = []
def safe(path):
    rp = os.path.realpath(path)
    if not rp.startswith(os.path.realpath(REPO) + "/"): raise PermissionError(path)
    return rp
def handle(m):
    meth, rid, pr = m["method"], m.get("id"), m.get("params", {})
    try:
        if meth == "fs/read_text_file":
            txt = open(safe(pr["path"])).read()
            if pr.get("line") or pr.get("limit"):
                ls = txt.splitlines(True); s = (pr.get("line") or 1) - 1
                txt = "".join(ls[s: s + pr["limit"]] if pr.get("limit") else ls[s:])
            send({"jsonrpc": "2.0", "id": rid, "result": {"content": txt}})
        elif meth == "fs/write_text_file":
            open(safe(pr["path"]), "w").write(pr["content"]); send({"jsonrpc": "2.0", "id": rid, "result": {}})
        elif meth == "session/request_permission":
            opts = pr.get("options", [])
            o = next((x for x in opts if x.get("kind") == "allow_once"), opts[0] if opts else None)
            send({"jsonrpc": "2.0", "id": rid, "result": {"outcome": {"outcome": "selected", "optionId": o["optionId"]}}})
        else:
            if rid is not None: send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "Method not found"}})
    except Exception as e:
        send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": str(e)}})
def reader():
    for line in p.stdout:
        line = line.strip()
        if not line: continue
        try: m = json.loads(line)
        except Exception: log("in", {"_raw": line}); continue
        log("in", m)
        if "method" in m and "id" in m: threading.Thread(target=handle, args=(m,), daemon=True).start()
        elif "method" in m:
            with cv: updates.append(m); cv.notify_all()
        else:
            with cv: resp[m["id"]] = m; cv.notify_all()
def errreader():
    for line in p.stderr: log("err", line.rstrip("\n"))
threading.Thread(target=reader, daemon=True).start(); threading.Thread(target=errreader, daemon=True).start()
_id = [0]
def req(method, params):
    _id[0] += 1; i = _id[0]; send({"jsonrpc": "2.0", "id": i, "method": method, "params": params}); return i
def wait(i, timeout=180):
    end = time.time() + timeout
    with cv:
        while i not in resp:
            if time.time() > end: return None
            cv.wait(0.5)
            if p.poll() is not None and i not in resp: return None
        return resp[i]
state = json.load(open(STATE)) if os.path.exists(STATE) else {}
init = wait(req("initialize", {"protocolVersion": 1, "clientCapabilities": {"fs": {"readTextFile": True, "writeTextFile": True}, "terminal": False}, "clientInfo": {"name": "walrus-capture", "version": "0.0.1"}}), 60)
print("init", json.dumps(init)[:600])
caps = (init or {}).get("result", {}).get("agentCapabilities", {})
def new_session():
    r = wait(req("session/new", {"cwd": REPO, "mcpServers": []}), 60); print("new", json.dumps(r)[:800]); return r
def prompt(sid, text):
    return req("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": text}]})
try:
    if scenario in ("a_basic", "b_tools"):
        r = new_session(); sid = r["result"]["sessionId"]
        if scenario == "a_basic": state[agent] = sid; json.dump(state, open(STATE, "w"))
        r = wait(prompt(sid, PROMPTS[scenario])); print("prompt", json.dumps(r))
    elif scenario == "f_perm":
        r = new_session(); sid = r["result"]["sessionId"]
        mode = {"claude": "default", "codex": "read-only", "agy": "default"}[agent]
        print("set_mode", json.dumps(wait(req("session/set_mode", {"sessionId": sid, "modeId": mode}), 30)))
        r = wait(prompt(sid, PROMPTS["b_tools"])); print("prompt", json.dumps(r))
    elif scenario == "c_cancel":
        r = new_session(); sid = r["result"]["sessionId"]
        i = prompt(sid, PROMPTS[scenario])
        end = time.time() + 60
        while time.time() < end:
            with cv:
                n = sum(1 for u in updates if u.get("params", {}).get("update", {}).get("sessionUpdate") == "agent_message_chunk")
            if n >= 3: break
            time.sleep(0.2)
        time.sleep(1)
        send({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": sid}})
        r = wait(i, 60); print("cancelled prompt", json.dumps(r))
        time.sleep(2)
    elif scenario == "d_load":
        sid = state.get(agent)
        print("loadSession cap:", caps.get("loadSession"))
        if sid:
            r = wait(req("session/load", {"sessionId": sid, "cwd": REPO, "mcpServers": []}), 90); print("load", json.dumps(r)[:800]); time.sleep(2)
    elif scenario == "e_setters":
        r = new_session(); res = r["result"]; sid = res["sessionId"]
        modes = (res.get("modes") or {}).get("availableModes", [])
        if len(modes) > 1:
            cur = res["modes"].get("currentModeId")
            m = next(x for x in modes if x["id"] != cur)
            print("set_mode", json.dumps(wait(req("session/set_mode", {"sessionId": sid, "modeId": m["id"]}), 30)))
            wait(req("session/set_mode", {"sessionId": sid, "modeId": cur}), 30)
        models = (res.get("models") or {}).get("availableModels", [])
        if len(models) > 1:
            cur = res["models"].get("currentModelId")
            m = next(x for x in models if x["modelId"] != cur)
            print("set_model", json.dumps(wait(req("session/set_model", {"sessionId": sid, "modelId": m["modelId"]}), 30)))
            wait(req("session/set_model", {"sessionId": sid, "modelId": cur}), 30)
        for co in res.get("configOptions") or []:
            opts = co.get("options") or []
            flat = [o for o in opts for o in (o.get("options") if "options" in o else [o])]
            alt = next((o for o in flat if o.get("value") != co.get("currentValue")), None)
            if alt:
                print("set_config", co["id"], json.dumps(wait(req("session/set_config_option", {"sessionId": sid, "configId": co["id"], "value": alt["value"]}), 30)))
                wait(req("session/set_config_option", {"sessionId": sid, "configId": co["id"], "value": co.get("currentValue")}), 30)
        # also probe a bogus extension to see error shape
        time.sleep(1)
finally:
    time.sleep(0.5)
    try: p.stdin.close()
    except Exception: pass
    try: p.wait(5)
    except Exception: p.kill()
    logf.close()
