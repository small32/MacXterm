#!/usr/bin/env python3
"""用隔离测试配置验证 MACXTERM_SSH_CONFIG 白名单与 ProxyJump。

只使用 /tmp 临时目录、临时密钥、回环 127.0.0.1 与两个临时 sshd；
绝不读取或修改用户真实 ~/.ssh/config、known_hosts 或凭据。
"""
from __future__ import annotations

import getpass
import argparse
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TOOLS = ["/usr/sbin/sshd", "/usr/bin/ssh-keygen", "/usr/bin/ssh", "/usr/bin/ssh-keyscan"]


def run(cmd: list[str], *, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, env=env, capture_output=True, text=True)


def unused_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--keep-running", action="store_true",
                        help="保留隔离 sshd 与配置文件，便于手动在 App 中试连；结束后需自行停止")
    opts = parser.parse_args()
    missing = [t for t in TOOLS if not os.access(t, os.X_OK)]
    if missing:
        print("缺少工具：" + ", ".join(missing), file=sys.stderr)
        return 2
    root = Path(tempfile.mkdtemp(prefix="macxterm-ssh-optin-"))
    processes: list[subprocess.Popen[bytes]] = []
    env_home = dict(os.environ)
    env_home["HOME"] = str(root)

    def path(name: str) -> Path:
        return root / name

    try:
        for name, args in [
            ("host", ["-q", "-t", "ed25519", "-N", "", "-f", str(path("host"))]),
            ("id_ed25519", ["-q", "-t", "ed25519", "-N", "", "-f", str(path("id_ed25519"))]),
        ]:
            r = run(["/usr/bin/ssh-keygen", *args], env=env_home)
            if r.returncode != 0:
                print(f"生成临时密钥 {name} 失败：{r.stderr}", file=sys.stderr)
                return 1
        pub = path("id_ed25519.pub").read_text(encoding="utf-8")
        authorized = path("authorized_keys")
        authorized.write_text(pub, encoding="utf-8")
        authorized.chmod(0o600)

        final_port, jump_port = unused_port(), unused_port()
        for port, pid_name in [(final_port, "final.pid"), (jump_port, "jump.pid")]:
            cfg = path(f"sshd_config_{port}")
            cfg.write_text(
                f"ListenAddress 127.0.0.1\nPort {port}\n"
                f'HostKey "{path("host")}"\n'
                f'AuthorizedKeysFile "{authorized}"\n'
                f'PidFile "{path(pid_name)}"\n'
                f"AllowUsers {getpass.getuser()}\n"
                "PubkeyAuthentication yes\nAuthenticationMethods publickey\n"
                "PasswordAuthentication no\nKbdInteractiveAuthentication no\n"
                "UsePAM no\nStrictModes no\nUseDNS no\nGSSAPIAuthentication no\n"
                "MaxSessions 10\nMaxStartups 10\n",
                encoding="utf-8",
            )
            proc = subprocess.Popen(
                ["/usr/sbin/sshd", "-D", "-e", "-f", str(cfg)],
                env=env_home, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            processes.append(proc)
            deadline = time.time() + 6
            while not path(pid_name).exists() and time.time() < deadline:
                time.sleep(0.02)
            if not path(pid_name).exists():
                print(f"隔离 sshd {port} 未启动", file=sys.stderr)
                return 1

        config = path("ssh_config.isolated")
        config.write_text(
            "# 隔离测试配置：危险指令会被白名单忽略\n"
            "Host *\n"
            "    ProxyCommand /bin/false\n"
            "    LocalCommand /bin/false\n"
            "    Include /etc/passwd\n\n"
            "Host bastion\n"
            "    HostName 127.0.0.1\n"
            f"    Port {jump_port}\n"
            f"    User {getpass.getuser()}\n\n"
            "Host final.test\n"
            "    HostName 127.0.0.1\n"
            f"    Port {final_port}\n"
            f"    User {getpass.getuser()}\n"
            f'    IdentityFile "{path("id_ed25519")}"\n'
            f"    ProxyJump {getpass.getuser()}@bastion\n",
            encoding="utf-8",
        )
        print(f"隔离配置文件：MACXTERM_SSH_CONFIG={config}")
        print(f"隔离最终目标：127.0.0.1:{final_port}，跳板机：127.0.0.1:{jump_port}")
        if opts.keep_running:
            print("已保留隔离夹具与 sshd 进程；可在 App 中设置 MACXTERM_SSH_CONFIG 后试连 final.test")
            print("手动停止：kill $(cat {root}/final.pid) $(cat {root}/jump.pid); rm -rf {root}".format(root=root))

        env = dict(os.environ)
        env["MACXTERM_SSH_CONFIG"] = str(config)
        result = subprocess.run([sys.executable, str(ROOT / "scripts/run-xctest-compat.py")], env=env)
        if opts.keep_running and result.returncode != 0:
            print("测试未通过，隔离夹具仍保留以便排查：" + str(root), file=sys.stderr)
        return result.returncode
    finally:
        if not opts.keep_running:
            for proc in processes:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        proc.kill()
            shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
