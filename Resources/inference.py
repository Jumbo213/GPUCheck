"""GPUCheck vLLM controller. Read a JSON request from stdin when run directly."""
import fcntl
import json
import os
from pathlib import Path
import re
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


def endpoint(state):
    # Called under the per-user lock, including before removing a legacy run.
    file = STATE / "endpoint.json"
    if file.exists():
        saved = json.loads(file.read_text())
        if not isinstance(saved.get("key"), str) or not saved["key"].startswith("sk-"):
            raise ValueError("无法读取已保存的 API Key，请检查 endpoint.json。")
        return saved
    if state:
        saved = {"key": state["key"], "port": state["port"]}
    else:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            saved = {"key": "sk-" + secrets.token_urlsafe(32), "port": sock.getsockname()[1]}
    tmp = STATE / "endpoint.tmp"
    tmp.write_text(json.dumps(saved))
    tmp.chmod(0o600)
    tmp.replace(file)
    return saved


def start(path, previous):
    models = catalog()
    if path not in models:
        raise ValueError("模型已移动或缺少权重，请刷新列表。")
    cards = devices(models[path])
    command = next((str(item) for item in (ROOT / "code/gpucheck-vllm/bin/vllm", shutil.which("vllm"))
                    if item and os.access(item, os.X_OK)), None)
    if not command:
        raise RuntimeError("未找到可执行的 vllm，请安装到 PATH 或 /vepfs/code/gpucheck-vllm/bin/vllm。")
    saved = endpoint(previous)
    port, key = saved["port"], saved["key"]
    with socket.socket() as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("127.0.0.1", port))
        except OSError as error:
            raise RuntimeError(f"固定端口 {port} 正被占用，请稍后重试。") from error
    model = Path(path).name
    env = dict(os.environ, CUDA_VISIBLE_DEVICES=",".join(cards), VLLM_API_KEY=key,
               HF_HUB_OFFLINE="1", TOKENIZERS_PARALLELISM="false")
    args = [command, "serve", path, "--host", "127.0.0.1", "--port", str(port),
            "--served-model-name", "Qwen", "--tensor-parallel-size", str(len(cards)),
            "--gpu-memory-utilization", "0.85", "--max-model-len", "4096"]
    with (STATE / "service.log").open("w") as log:
        proc = subprocess.Popen(args, env=env, stdin=subprocess.DEVNULL, stdout=log,
                                stderr=subprocess.STDOUT, start_new_session=True)
    try:
        ticks = Path(f"/proc/{proc.pid}/stat").read_text().rsplit(")", 1)[1].split()[19]
        state = dict(started=time.time(), pid=proc.pid, ticks=ticks, port=port, key=key, model=model, apiModel="Qwen", path=path)
        tmp = STATE / "state.tmp"
        tmp.write_text(json.dumps(state))
        tmp.replace(STATE / "state.json")
    except Exception:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
        raise
    return state


def log_tail():
    try:
        with (STATE / "service.log").open("rb") as log:
            log.seek(max(0, os.fstat(log.fileno()).st_size - 65536))
            return re.sub(r"\x1b\[[0-9;]*[a-zA-Z]", "", log.read().decode(errors="replace"))
    except OSError:
        return ""


def deployment_progress(state):
    progress = {"stage": "正在启动 vLLM"}
    if "started" in state:
        progress["elapsed"] = max(0, int(time.time() - state["started"]))
    for line in reversed(log_tail().lower().splitlines()):
        if "application startup complete" in line or "starting vllm api server" in line:
            progress["stage"] = "正在验证 API 鉴权"
        elif "graph capturing finished" in line or "init engine (" in line:
            progress["stage"] = "正在启动 API 服务"
        elif "checkpoint shards" in line or "capturing cuda graph" in line:
            progress["stage"] = "正在加载权重分片" if "shards" in line else "正在捕获 CUDA 图"
            match = re.search(r"(\d+)\s*/\s*(\d+)\s*\[", line)
            if match:
                done, total = map(int, match.groups())
                if 0 <= done <= total and total:
                    progress.update(completed=done, total=total)
        elif "torch.compile" in line or "compile range" in line or "compiling" in line:
            progress["stage"] = "正在编译模型"
        elif any(word in line for word in ("loading weights took", "model loading took", "kv cache", "warmup")):
            progress["stage"] = "正在初始化缓存并预热"
        elif "starting to load model" in line or "loading model weights" in line:
            progress["stage"] = "正在读取模型权重"
        elif "initializing a" in line or "resolved architecture" in line:
            progress["stage"] = "正在初始化推理引擎"
        else:
            continue
        break
    return progress


def failure_message():
    log = log_tail().lower()
    if "does not recognize this architecture" in log or "not supported for now" in log:
        return "当前推理环境无法识别模型架构，请检查 Transformers 和 vLLM 版本。"
    if "out of memory" in log or "free memory on device" in log:
        return "GPU 可用显存不足，模型加载失败。"
    if "address already in use" in log:
        return "服务端口已被占用，请重新启动。"
    return "vLLM 已退出。服务器日志位于 ~/.cache/GPUCheck/inference/service.log"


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
        if state:
            endpoint(state)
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
            state = start(request["path"], state)
        if not state:
            return {"phase": "idle"}
        if not live(state):
            return {"phase": "failed", "model": state["model"], "message": failure_message()}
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
                api_model = state.get("apiModel", state["model"])
                if any(x["id"] == api_model for x in json.load(response)["data"]):
                    return {k: state[k] for k in ("port", "key", "model")} | {
                        "phase": "ready", "apiModel": api_model, "path": state.get("path"),
                        "runID": f"{state['pid']}-{state['ticks']}"
                    }
        except OSError:
            pass
        return {"phase": "loading", "model": state["model"], **deployment_progress(state)}


def main(request):
    try:
        print(json.dumps(run(request)))
    except Exception as error:
        print(json.dumps({"error": str(error)}))


if __name__ == "__main__":
    main(json.load(sys.stdin))
