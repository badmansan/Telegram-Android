#!/usr/bin/env bash
# Usage: TG_API_ID=... TG_API_HASH=... [DEBUG_LOGS=1] ./patch-no-ads.sh [repo-root]
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"

python3 -I - "$ROOT" "${DEBUG_LOGS:-0}" <<'PY'
import os
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
debug_logs = sys.argv[2] == "1"
api_id = os.environ.get("TG_API_ID", "").strip()
api_hash = os.environ.get("TG_API_HASH", "").strip()
src = root / "TMessagesProj/src/main/java/org/telegram"

if sys.stdout.isatty():
    RED, GREEN, YELLOW, BLUE, CYAN, GREY, BOLD, RESET = (
        "\033[31m", "\033[32m", "\033[33m", "\033[34m", "\033[36m", "\033[90m", "\033[1m", "\033[0m")
else:
    RED = GREEN = YELLOW = BLUE = CYAN = GREY = BOLD = RESET = ""

SEND_REQUEST_INTERNAL = "    private void sendRequestInternal(TLObject object, RequestDelegate onComplete, RequestDelegateTimestamp onCompleteTimestamp, QuickAckDelegate onQuickAck, WriteToSocketDelegate onWriteToSocket, int flags, int datacenterId, int connectionType, boolean immediate, int requestToken) {\n"
ABI_FILTERS = '                abiFilters "armeabi-v7a", "arm64-v8a", "x86", "x86_64"\n'
LOGS_FIELD = "    public static boolean LOGS_ENABLED = BuildConfig.DEBUG_VERSION;\n"
LOGS_INIT = '            LOGS_ENABLED = DEBUG_VERSION || sharedPreferences.getBoolean("logsEnabled", DEBUG_VERSION);\n'

# (marker, file, anchor, replacement for the anchor)
always = [
    (
        "// arm64-only",
        root / "TMessagesProj_AppStandalone/build.gradle",
        ABI_FILTERS,
        '                abiFilters "arm64-v8a" // arm64-only\n',
    ),
    (
        "/* no-ads */",
        src / "tgnet/ConnectionsManager.java",
        SEND_REQUEST_INTERNAL,
        SEND_REQUEST_INTERNAL +
        "        /* no-ads */ if (object instanceof TLRPC.TL_messages_getSponsoredMessages\n"
        "                || object instanceof TLRPC.TL_contacts_getSponsoredPeers\n"
        "                || object instanceof org.telegram.tgnet.tl.TL_feed.TL_feed_getSponsoredMessages) {\n"
        "            return;\n"
        "        }\n",
    ),
    (
        "/* no-telemetry */",
        src / "tgnet/ConnectionsManager.java",
        SEND_REQUEST_INTERNAL,
        SEND_REQUEST_INTERNAL +
        "        /* no-telemetry */ if (object instanceof TLRPC.TL_messages_reportReadMetrics\n"
        "                || object instanceof TLRPC.TL_messages_reportFeedEvents\n"
        "                || object instanceof TLRPC.TL_messages_reportMusicListen\n"
        "                || object instanceof TLRPC.TL_help_saveAppLog) {\n"
        "            Utilities.stageQueue.postRunnable(() -> {\n"
        "                if (onComplete != null) {\n"
        "                    onComplete.run(new TLRPC.TL_boolTrue(), null);\n"
        "                } else if (onCompleteTimestamp != null) {\n"
        "                    onCompleteTimestamp.run(new TLRPC.TL_boolTrue(), null, 0);\n"
        "                }\n"
        "            });\n"
        "            return;\n"
        "        }\n",
    ),
    (
        "// own-api:passkeys",
        src / "messenger/BuildVars.java",
        "    public static boolean SUPPORTS_PASSKEYS = true;\n",
        "    public static boolean SUPPORTS_PASSKEYS = false; // own-api:passkeys\n",
    ),
    (
        "// own-api:fpnv",
        src / "messenger/BuildVars.java",
        "    public static boolean SUPPORTS_FPNV = true;\n",
        "    public static boolean SUPPORTS_FPNV = false; // own-api:fpnv\n",
    ),
    (
        "/* no-ads */",
        src / "messenger/MessagesController.java",
        "    public SponsoredMessagesInfo getSponsoredMessages(long dialogId) {\n",
        "    public SponsoredMessagesInfo getSponsoredMessages(long dialogId) {\n"
        "        /* no-ads */ if (true) return null;\n",
    ),
]

optional_logs = [
    (
        "// debug-logs:field",
        src / "messenger/BuildVars.java",
        LOGS_FIELD,
        "    public static boolean LOGS_ENABLED = true; // debug-logs:field\n",
    ),
    (
        "// debug-logs:init",
        src / "messenger/BuildVars.java",
        LOGS_INIT,
        "            LOGS_ENABLED = true; // debug-logs:init\n",
    ),
]

failed = False


def fail(rel, mark, msg):
    global failed
    print(f"{RED}FAIL    {rel} {mark}: {msg}{RESET}", file=sys.stderr)
    failed = True


def apply(mark, path, anchor, replacement):
    rel = path.relative_to(root)
    text = path.read_text(encoding="utf-8")
    if mark in text:
        print(f"{GREY}skip    {rel} {mark} (already patched){RESET}")
        return
    count = text.count(anchor)
    if count != 1:
        fail(rel, mark, f"anchor found {count} times, upstream code changed")
        return
    path.write_text(text.replace(anchor, replacement), encoding="utf-8")
    print(f"{GREEN}patched {rel} {mark}{RESET}")


def set_line(mark, path, pattern, line):
    rel = path.relative_to(root)
    text = path.read_text(encoding="utf-8")
    matches = re.findall(pattern, text, flags=re.M)
    if len(matches) != 1:
        fail(rel, mark, f"line found {len(matches)} times, upstream code changed")
        return
    if matches[0] == line:
        print(f"{GREY}skip    {rel} {mark} (already set){RESET}")
        return
    path.write_text(re.sub(pattern, lambda _: line, text, flags=re.M), encoding="utf-8")
    print(f"{GREEN}patched {rel} {mark}{RESET}")


def revert(mark, path, anchor, replacement):
    rel = path.relative_to(root)
    text = path.read_text(encoding="utf-8")
    if mark not in text:
        return
    if text.count(replacement) != 1:
        fail(rel, mark, "patched line was modified, revert manually or run git checkout on the file")
        return
    path.write_text(text.replace(replacement, anchor), encoding="utf-8")
    print(f"{YELLOW}revert  {rel} {mark}{RESET}")


print()
api_ok = re.fullmatch(r"[0-9]+", api_id) and re.fullmatch(r"[0-9a-f]{32}", api_hash)
if api_ok:
    print(f"{BOLD}{GREEN}  API id/hash: ok{RESET}")
else:
    print(f"{BOLD}{RED}  API id/hash: missing or invalid{RESET}")
    print(f"{RED}  The public api_id from the sources is rejected by Telegram (API_ID_PUBLISHED_FLOOD).{RESET}")
    print(f"{CYAN}  Get your own at https://my.telegram.org -> API development tools, then:{RESET}")
    print(f"{CYAN}  TG_API_ID=<number> TG_API_HASH=<32 hex chars> ./patch-no-ads.sh{RESET}")
    print()
    sys.exit(1)
print()
if debug_logs:
    print(f"{BOLD}{RED}  Debug logs: ENABLED{RESET}")
    print(f"{RED}  The APK will write detailed logs (including MTProto requests) to logcat and to app files.{RESET}")
    print(f"{CYAN}  Disable: ./patch-no-ads.sh   (without DEBUG_LOGS, reverts the logs patch){RESET}")
else:
    print(f"{BOLD}{GREEN}  Debug logs: disabled{RESET}")
    print(f"{CYAN}  Enable:  DEBUG_LOGS=1 ./patch-no-ads.sh{RESET}")
print(f"{BLUE}  Rebuild the APK after changing this setting.{RESET}")
print()

for patch in always:
    apply(*patch)
set_line("// own-api:id", src / "messenger/BuildVars.java",
         r"^    public static int APP_ID = .*$",
         f"    public static int APP_ID = {api_id}; // own-api:id")
set_line("// own-api:hash", src / "messenger/BuildVars.java",
         r"^    public static String APP_HASH = .*$",
         f'    public static String APP_HASH = "{api_hash}"; // own-api:hash')
for patch in optional_logs:
    (apply if debug_logs else revert)(*patch)

sys.exit(1 if failed else 0)
PY
