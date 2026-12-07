#!/usr/bin/env python3
"""假 DAP 适配器，供 `crates/cli/tests/dap_run.rs` 通过 `--adapter-cmd` 拉起。

走真实 stdio `Content-Length` 帧。每个帧刻意分两次写（header → flush → sleep →
body → flush）：客户端 `read_frame` 面对「一帧分两次到达」才是真链路常态，一次
吐完会把分块读取的 bug 藏起来（单测里的 `FakeAdapter` 直接传 `Value`，帧编解码
从没跑过）。

模式（`--mode`）：
  normal        configurationDone 后直接 terminated → 客户端退出码 0
  breakpoint    停在断点，带栈与 Locals → 退出码 10
  steps-stop    断点后再停一次（第二次 stopped 的 reason 是 "step"）
  steps-end     断点后 next 直接 terminated → 退出码 0（state=running）
  no-response   读了 initialize 但永不回复 → 客户端超时（退出码 3）
  bad-header    回一个 `Content-Length: abc` 的坏帧 → 退出码 3（不走超时）
  bad-body      回 header 但 body 截断 → 退出码 3（不走超时）
"""

import json
import sys
import time

# 触发分块截断用：这行注释保证文件本身是合法 UTF-8 中文
FRAME_PAUSE = 0.01


def read_frame(stream):
    """读一帧；EOF 返回 None。"""
    length = None
    while True:
        line = stream.readline()
        if not line:
            return None
        line = line.rstrip(b"\r\n")
        if not line:
            break
        if line[:15].lower() == b"content-length:":
            length = int(line[15:].strip())
    if length is None:
        return None
    body = b""
    while len(body) < length:
        chunk = stream.read(length - len(body))
        if not chunk:
            return None
        body += chunk
    return json.loads(body)


def main():
    mode = "normal"
    argv = sys.argv[1:]
    if "--mode" in argv:
        mode = argv[argv.index("--mode") + 1]

    out = sys.stdout.buffer
    seq = 0
    state = {"program": None, "reason": "breakpoint"}

    def send(message):
        nonlocal seq
        seq += 1
        message["seq"] = seq
        body = json.dumps(message, ensure_ascii=False).encode("utf-8")
        # header 与 body 分两次写、中间留空档：逼客户端处理半帧。
        out.write(b"Content-Length: " + str(len(body)).encode("ascii") + b"\r\n\r\n")
        out.flush()
        time.sleep(FRAME_PAUSE)
        out.write(body)
        out.flush()

    def respond(request, body=None):
        message = {
            "type": "response",
            "request_seq": request.get("seq"),
            "success": True,
            "command": request.get("command"),
        }
        if body is not None:
            message["body"] = body
        send(message)

    def event(name, body=None):
        message = {"type": "event", "event": name}
        if body is not None:
            message["body"] = body
        send(message)

    def stop(reason):
        event("stopped", {"reason": reason, "threadId": 1, "allThreadsStopped": True})

    while True:
        request = read_frame(sys.stdin.buffer)
        if request is None:
            return 0
        if request.get("type") != "request":
            continue
        command = request.get("command")
        args = request.get("arguments") or {}

        if command == "initialize":
            if mode == "bad-header":
                out.write(b"Content-Length: abc\r\n\r\n")
                out.flush()
                return 0
            if mode == "bad-body":
                out.write(b"Content-Length: 42\r\n\r\n")
                out.write(b'{"type"')
                out.flush()
                return 0
            if mode == "no-response":
                # 永远不回：把判断交给客户端的 --timeout。
                while True:
                    time.sleep(1)
            # body 里放非 ASCII：反向验证「Content-Length 必须按字节算」时，
            # 客户端按字符数算长度会读截断，JSON 立刻坏掉。
            respond(
                request,
                {
                    "supportsConfigurationDoneRequest": True,
                    "note": "假适配器（中文用于验证字节长度）",
                },
            )
            event("initialized")
        elif command in ("launch", "attach"):
            state["program"] = args.get("program")
            respond(request)
        elif command == "setBreakpoints":
            points = [
                {"verified": True, "line": point.get("line")}
                for point in args.get("breakpoints", [])
            ]
            respond(request, {"breakpoints": points})
        elif command == "configurationDone":
            respond(request)
            if mode == "normal":
                event("terminated")
            else:
                stop("breakpoint")
        elif command == "next":
            respond(request)
            if mode == "steps-end":
                event("terminated")
            else:
                state["reason"] = "step"
                stop("step")
        elif command == "stackTrace":
            program = state["program"]
            respond(
                request,
                {
                    "stackFrames": [
                        {
                            "id": 1001,
                            "name": "main",
                            "line": 3,
                            "column": 1,
                            "source": {"path": program},
                        },
                        {
                            "id": 1002,
                            "name": "<module>",
                            "line": 1,
                            "column": 1,
                            "source": {"path": program},
                        },
                    ]
                },
            )
        elif command == "scopes":
            respond(
                request,
                {
                    "scopes": [
                        {
                            "name": "Locals",
                            "presentationHint": "locals",
                            "variablesReference": 2001,
                            "expensive": False,
                        }
                    ]
                },
            )
        elif command == "variables":
            respond(
                request,
                {"variables": [{"name": "count", "value": "6", "type": "int"}]},
            )
        elif command == "evaluate":
            expression = args.get("expression")
            known = {"count": ("6", "int"), "count * 2": ("12", "int")}
            value, type_name = known.get(expression, ("?", "unknown"))
            respond(request, {"result": value, "type": type_name})
        elif command == "disconnect":
            respond(request)
            return 0
        else:
            # 其它请求一律成功，避免客户端在未知能力上卡住。
            respond(request)


if __name__ == "__main__":
    sys.exit(main())
