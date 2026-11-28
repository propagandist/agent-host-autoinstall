#!/usr/bin/env python3
"""QEMU の QMP のソケットにコマンドを送り、返事を JSON で 1 行ずつ出す(win-vm.sh から使う)。

使い方: qmp.py <ソケット> <コマンドの JSON>...
  例: qmp.py build/win-vm/win11/qmp.sock '{"execute":"query-status"}'
エラーが返ったら、その内容を標準エラーに出して 1 で終わる。
"""
import json
import socket
import sys


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(30)
    s.connect(sys.argv[1])
    f = s.makefile("rw", encoding="utf-8")

    def read_reply() -> dict:
        # 非同期のイベント(event)は読み飛ばす
        while True:
            line = f.readline()
            if not line:
                raise ConnectionError("QMP のソケットが閉じた")
            msg = json.loads(line)
            if "event" not in msg:
                return msg

    read_reply()  # あいさつ(QMP)
    f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n")
    f.flush()
    read_reply()
    rc = 0
    for cmd in sys.argv[2:]:
        f.write(json.dumps(json.loads(cmd)) + "\n")
        f.flush()
        reply = read_reply()
        if "error" in reply:
            print(json.dumps(reply["error"], ensure_ascii=False), file=sys.stderr)
            rc = 1
        else:
            print(json.dumps(reply.get("return"), ensure_ascii=False))
    return rc


if __name__ == "__main__":
    sys.exit(main())
