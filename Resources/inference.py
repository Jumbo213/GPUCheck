"""GPUCheck vLLM controller. Read a JSON request from stdin when run directly."""
import fcntl
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

ROOT = Path("/vepfs")
STATE = Path.home() / ".cache/GPUCheck/inference"
HTTP = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def catalog():
    # Scan the top-level model folders and the dedicated models directory only.
    result = {}
    for parent in (ROOT, ROOT / "models"):
        if not parent.is_dir():
            continue
        for path in sorted(parent.iterdir()):
            if "235b" in path.name.lower() or not (path / "config.json").is_file():
                continue
            try:
                config = json.loads((path / "config.json").read_text())
                if not any("ConditionalGeneration" in arch or "CausalLM" in arch
                           for arch in config.get("architectures", [])):
                    continue
                weights = list(path.glob("*.safetensors")) or list(path.glob("pytorch_model*.bin"))
                size = sum(item.stat().st_size for item in weights)
                if size:
                    result[str(path)] = size
            except (ValueError, OSError, TypeError):
                continue
    return result


def live(state):
    try:
        pid = state["pid"]
        stat = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
        return stat[0] != "Z" and stat[19] == state["ticks"] and os.getpgid(pid) == pid
    except (KeyError, OSError):
        return False


def devices(size):
    output = subprocess.check_output(["nvidia-smi", "--query-gpu=uuid,memory.total,memory.free,utilization.gpu",
                                      "--format=csv,noheader,nounits"], text=True, timeout=8)
    eligible = []
    for line in output.splitlines():
        uuid, total, free, load = (item.strip() for item in line.split(","))
        if int(load) < 20 and int(free) >= int(total) * .90:
            eligible.append((uuid, int(total)))
    for n in (1, 2, 4, 8):
        if len(eligible) >= n and min(row[1] for row in eligible[:n]) * n * .85 >= size / 2**20 * 1.1 + 2048 * n:
            return [row[0] for row in eligible[:n]]
    raise RuntimeError("可用 GPU 不足。需要利用率低于 20%、至少 90% 显存空闲的 GPU 来加载所选权重。")


def start(path):
    models = catalog()
    if path not in models:
        raise ValueError("模型已移动或缺少权重，请刷新列表。")
    cards = devices(models[path])
    command = next((str(item) for item in (ROOT / "code/gpucheck-vllm/bin/vllm", shutil.which("vllm"))
                    if item and os.access(item, os.X_OK)), None)
    if not command:
        raise RuntimeError("未找到可执行的 vllm，请安装到 PATH 或 /vepfs/code/gpucheck-vllm/bin/vllm。")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    key = "sk-" + secrets.token_urlsafe(32)
    model = Path(path).name
    env = dict(os.environ, CUDA_VISIBLE_DEVICES=",".join(cards), VLLM_API_KEY=key,
               HF_HUB_OFFLINE="1", TOKENIZERS_PARALLELISM="false")
    args = [command, "serve", path, "--host", "127.0.0.1", "--port", str(port),
            "--served-model-name", model, "--tensor-parallel-size", str(len(cards)),
            "--gpu-memory-utilization", "0.85", "--max-model-len", "4096"]
    with (STATE / "service.log").open("w") as log:
        proc = subprocess.Popen(args, env=env, stdin=subprocess.DEVNULL, stdout=log,
                                stderr=subprocess.STDOUT, start_new_session=True)
    try:
        ticks = Path(f"/proc/{proc.pid}/stat").read_text().rsplit(")", 1)[1].split()[19]
        state = dict(pid=proc.pid, ticks=ticks, port=port, key=key, model=model)
        tmp = STATE / "state.tmp"
        tmp.write_text(json.dumps(state))
        tmp.replace(STATE / "state.json")
    except Exception:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
        raise
    return state


def run(request):
    action = request["action"]
    if action == "list":
        return {"models": sorted(catalog())}
    os.umask(0o077)
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (STATE / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        file = STATE / "state.json"
        state = json.loads(file.read_text()) if file.exists() else {}
        if action == "stop":
            if live(state):
                os.killpg(state["pid"], signal.SIGTERM)
                for _ in range(50):
                    if not live(state):
                        break
                    time.sleep(.1)
                if live(state):
                    os.killpg(state["pid"], signal.SIGKILL)
            file.unlink(missing_ok=True)
            return {"phase": "idle"}
        if action == "start":
            if live(state):
                raise ValueError("已有推理服务在运行，请先停止。")
            state = start(request["path"])
        if not state:
            return {"phase": "idle"}
        if not live(state):
            return {"phase": "failed", "message": "vLLM 已退出。服务器日志位于 ~/.cache/GPUCheck/inference/service.log"}
        url = f"http://127.0.0.1:{state['port']}/v1/models"
        try:
            # Refuse to present credentials if a runtime has silently disabled auth.
            try:
                HTTP.open(url, timeout=1).close()
                raise ValueError("推理服务未启用 API 鉴权，请停止并检查 vLLM 环境。")
            except urllib.error.HTTPError as error:
                if error.code not in (401, 403):
                    raise
            req = urllib.request.Request(url, headers={"Authorization": "Bearer " + state["key"]})
            with HTTP.open(req, timeout=2) as response:
                if any(x["id"] == state["model"] for x in json.load(response)["data"]):
                    return {k: state[k] for k in ("port", "key", "model")} | {"phase": "ready"}
        except OSError:
            pass
        return {"phase": "loading", "model": state["model"]}


def main(request):
    try:
        print(json.dumps(run(request)))
    except Exception as error:
        print(json.dumps({"error": str(error)}))


if __name__ == "__main__":
    main(json.load(sys.stdin))
