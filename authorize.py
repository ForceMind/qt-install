"""One host, one private repository. Run locally from QT-Install.cmd."""

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import string
import subprocess
import sys
import tempfile
import time
from urllib.parse import unquote

from Crypto.Cipher import PKCS1_OAEP
from Crypto.Hash import SHA256
from Crypto.PublicKey import RSA
from tencentcloud.cam.v20190116 import cam_client, models as cam
from tencentcloud.common.credential import Credential
from tencentcloud.common.exception.tencent_cloud_sdk_exception import (
    TencentCloudSDKException,
)
from tencentcloud.sts.v20180813 import sts_client, models as sts
from tencentcloud.tcr.v20190924 import tcr_client, models as tcr

REPO = "forcemind/limit-up-sniper-live"
RESOURCE = "qcs::tcr:::repo/" + REPO
INSTALL_SHA256 = "ef7e80e448855883c31290086fb1c20b8f697b4a9da5f70f60dffe57b223e908"
INSTALL = (
    "(set -e; f=$(mktemp); trap 'rm -f -- \"$f\"' EXIT; "
    'curl -qfsS "https://raw.githubusercontent.com/ForceMind/qt-install/main/install.sh?v='
    + INSTALL_SHA256[:12]
    + '" -o "$f"; echo '
    + INSTALL_SHA256
    + ' "$f" | sha256sum -c -; sudo -n bash "$f")'
)


def require(cond, message):
    if not cond:
        raise RuntimeError(message)


def clipboard(value):
    subprocess.run(
        [
            "powershell.exe",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            "Set-Clipboard -Value ([Console]::In.ReadToEnd())",
        ],
        input=value.encode("ascii"),
        check=True,
    )


def read_public(line):
    require(
        line.startswith("QTREQ1.") and len(line) < 900, "请只复制新机的 QTREQ1 整行。"
    )
    raw = base64.b64decode(line[7:], validate=True)
    key = RSA.import_key(raw)
    require(
        not key.has_private()
        and key.size_in_bits() == 3072
        and key.e == 65537
        and key.export_key("DER") == raw,
        "公钥不符合要求",
    )
    return key, hashlib.sha256(raw).hexdigest()[:16]


def seal(key, uin, password):
    payload = f"{uin}:{password}".encode("ascii")
    data = PKCS1_OAEP.new(key, hashAlgo=SHA256).encrypt(payload)
    return "QTLOGIN1." + base64.b64encode(data).decode("ascii")


def sign_in():
    # Official browser authorization. A fresh home prevents using or replacing
    # a pre-existing CLI profile. No access/refresh token is printed.
    with tempfile.TemporaryDirectory(prefix="qt-tccli-") as folder:
        env = {
            k: v
            for k, v in os.environ.items()
            if not k.upper().startswith(("TENCENTCLOUD_", "TCCLI_"))
        }
        env.update(HOME=folder, USERPROFILE=folder, PYTHONUTF8="1")
        cli = Path(sys.executable).with_name("tccli.exe")
        require(cli.is_file(), "未找到隔离环境的 tccli")
        print("正在打开腾讯云授权页。请使用拥有目标仓库、可管理 CAM 的账号确认。")
        result = subprocess.run(
            [str(cli), "auth", "login", "--profile", "qt-install"],
            env=env,
            cwd=folder,
            timeout=300,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        require(result.returncode == 0, "腾讯云浏览器授权未完成")
        info = json.loads(
            (Path(folder) / ".tccli/qt-install.credential").read_text("utf-8")
        )
        require(info["type"] == "oauth" and info["token"], "浏览器临时授权无效")
        return Credential(info["secretId"], info["secretKey"], info["token"])


def call(client, models, action, **params):
    request = getattr(models, action + "Request")()
    for name, value in params.items():
        require(hasattr(request, name), "SDK 参数不匹配")
        setattr(request, name, value)
    return getattr(client, action)(request)


def policy(action, resources):
    return {
        "version": "2.0",
        "statement": [{"effect": "allow", "action": [action], "resource": resources}],
    }


def create_identity(user, password):
    child = Credential(user.SecretId, user.SecretKey)
    registry = tcr_client.TcrClient(child, "ap-guangzhou")
    # Only initialize an identity just created by this run. Never reset.
    for delay in (2, 4, 8, 16):
        time.sleep(delay)
        try:
            call(registry, tcr, "CreateUserPersonal", Password=password)
            return
        except TencentCloudSDKException as exc:
            if delay == 16 or exc.get_code() not in (
                "AuthFailure.UnauthorizedOperation",
                "UnauthorizedOperation",
                "AuthFailure.SecretIdNotFound",
                "AuthFailure.UnauthorizedOperation.CAM",
            ):
                raise


def provision(api, name, public, saved):
    def run(action, **params):
        return call(api, cam, action, **params)

    def make_policy(suffix, doc):
        return int(
            run(
                "CreatePolicy",
                PolicyName=name + suffix,
                PolicyDocument=json.dumps(doc),
                Description="QT " + suffix,
            ).PolicyId
        )

    def attach(pid):
        run("AttachUserPolicy", PolicyId=pid, AttachUin=uid)

    print("新建专用子用户", name, "。若网络中断，请核对该名称，勿重复新建。")
    user = run("AddUser", Name=name, ConsoleLogin=0, UseApi=1, Remark="QT Docker pull")
    uid = int(user.Uin)
    temp = None
    cleanup_errors = []
    try:
        require(
            user.Name == name and uid > 0 and user.SecretId and user.SecretKey,
            "新子用户回读不完整",
        )
        temp = make_policy("-init", policy("tcr:CreateUserPersonal", ["*"]))
        attach(temp)
        rng = secrets.SystemRandom()
        password = list(
            "".join(
                rng.choice(chars)
                for chars in (
                    string.ascii_uppercase,
                    string.ascii_lowercase,
                    string.digits,
                    "!@_",
                )
            )
        )
        password += [
            rng.choice(string.ascii_letters + string.digits) for _ in range(12)
        ]
        rng.shuffle(password)
        password = "".join(password)
        create_identity(user, password)
        envelope = seal(public, uid, password)
    finally:
        # No long-lived cloud API key or initialization grant is needed for Docker.
        try:
            run("DeleteAccessKey", TargetUin=uid, AccessKeyId=user.SecretId)
        except Exception:
            cleanup_errors.append("API 密钥")
        if temp is not None:
            try:
                run("DetachUserPolicy", PolicyId=temp, DetachUin=uid)
            except Exception:
                cleanup_errors.append("初始化策略绑定")
            try:
                run("DeletePolicy", PolicyId=[temp])
            except Exception:
                cleanup_errors.append("初始化策略")
        if cleanup_errors:
            print(
                "清理未完全确认，请在 CAM 检查", name, "的", "、".join(cleanup_errors)
            )
    require(not cleanup_errors, "清理异常，未放行授权码")
    doc = policy("tcr:PullRepositoryPersonal", [RESOURCE, RESOURCE + "/*"])
    pid = make_policy("-pull", doc)
    attach(pid)
    # Allow a bounded propagation window, then fail closed.
    for delay in (1, 3, 6, 10):
        time.sleep(delay)
        keys = run("ListAccessKeys", TargetUin=uid)
        bound = run("ListAttachedUserPolicies", TargetUin=uid)
        groups = run("ListGroupsForUser", SubUin=uid)
        actual = run("GetUser", Name=name)
        checked = run("GetPolicy", PolicyId=pid)
        if (
            not keys.AccessKeys
            and groups.TotalNum == 0
            and bound.TotalNum == 1
            and len(bound.List) == 1
            and int(bound.List[0].PolicyId) == pid
            and actual.Uin == uid
            and actual.ConsoleLogin == 0
            and json.loads(unquote(checked.PolicyDocument)) == doc
        ):
            with saved.open("x", encoding="ascii") as f:
                f.write(envelope)
            return envelope
    raise RuntimeError("无法确认仅有指定仓库拉取权限，停止。请核对 CAM 新用户。")


def main():
    clipboard(INSTALL)
    print("已复制一条安装命令。请在新机 Bash 执行，再将 QTREQ1 整行粘贴在下方。")
    public, fingerprint = read_public(input("QTREQ1 > ").strip())
    name = "qt-pull-" + fingerprint
    store = Path(os.environ["LOCALAPPDATA"]) / "QT-New-Server"
    store.mkdir(exist_ok=True)
    saved = store / (name + ".sealed")
    if saved.exists():
        encrypted = saved.read_text("ascii")
        require(
            re.fullmatch(r"QTLOGIN1\.[A-Za-z0-9+/]{512}", encrypted), "本地配对记录异常"
        )
    else:
        print("核对新机公钥指纹", fingerprint, "。不一致请关闭窗口。")
        cred = sign_in()
        identity = call(
            sts_client.StsClient(cred, "ap-guangzhou"), sts, "GetCallerIdentity"
        )
        print("腾讯云账号", identity.AccountId, "，仅用于", REPO)
        print("将创建", name, "用于拉取，初始化后撤销临时 API 密钥和初始化授权。")
        require(
            input("确认账号及指纹后输入 YES > ").strip() == "YES",
            "已取消，未创建用户。",
        )
        encrypted = provision(cam_client.CamClient(cred, ""), name, public, saved)
        print("已核对拉取策略、无控制台登录、无保留 API 密钥。")
    clipboard(encrypted)
    print("加密授权码已复制，粘贴回原服务器控制台按回车。请勿发到聊天。")


if __name__ == "__main__":
    try:
        main()
    except TencentCloudSDKException as exc:
        print(
            "腾讯云请求失败，停止。错误码",
            exc.get_code(),
            "请求 ID",
            exc.get_request_id(),
        )
        sys.exit(1)
    except RuntimeError as exc:
        print(exc)
        sys.exit(1)
    except Exception as exc:
        print("操作未完成，停止。异常类型", type(exc).__name__)
        sys.exit(1)
