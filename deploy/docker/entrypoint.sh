#!/usr/bin/env bash
# Copyright (c) 2026 SPHARX Ltd. All Rights Reserved.
# entrypoint.sh — AgentRT Multi-Daemon Entrypoint
# P1.17: 通过 AGENTRT_SERVICE_NAME 环境变量选择启动对应的 daemon
#
# 支持的 daemon（CMake install 目标，安装到 /usr/bin/<name>）:
#   channel_d, monit_d（吸收 info/observe，M4）,
#   llm_d, tool_d（吸收 plugin，M4）, market_d, sched_d,
#   notify_d（吸收 hook，R7）,
#   gateway_d
# corekern/coreloopthree/taskflow/memory 为链接库（原子），无独立可执行文件。

set -euo pipefail

SERVICE_NAME="${AGENTRT_SERVICE_NAME:-gateway_d}"
CONFIG_PATH="${AGENTRT_CONFIG_PATH:-/etc/agentrt/agentrt.yaml}"
HTTP_PORT="${AGENTRT_HTTP_PORT:-2027}"
WS_PORT="${AGENTRT_WS_PORT:-2028}"
SERVICE_PORT="${AGENTRT_SERVICE_PORT:-${HTTP_PORT}}"
DAEMON_ARGS=()

# 根据服务名选择二进制文件（与 agentrt CMake add_executable/install 目标一致）
BINARY=""

case "${SERVICE_NAME}" in
    corekern|coreloopthree|taskflow|memory)
        echo "ERROR: ${SERVICE_NAME} is an atom library, not a standalone daemon" >&2
        echo "Supported daemon services: channel_d, monit_d, llm_d, tool_d, market_d, sched_d, notify_d, gateway_d" >&2
        exit 1
        ;;
    channel_d|monit_d|llm_d|tool_d|market_d|sched_d|notify_d|gateway_d)
        BINARY="${SERVICE_NAME}"
        ;;
    *)
        echo "ERROR: Unknown service name: ${SERVICE_NAME}" >&2
        echo "Supported daemon services: channel_d, monit_d, llm_d, tool_d, market_d, sched_d, notify_d, gateway_d" >&2
        exit 1
        ;;
esac

echo "=== AgentRT Daemon Starting ==="
echo "  Service:    ${SERVICE_NAME}"
echo "  Port:       ${SERVICE_PORT}"
echo "  Config:     ${CONFIG_PATH}"
echo "  Log Level:  ${AGENTRT_LOG_LEVEL:-INFO}"
echo "  Test Mode:  ${AGENTRT_TEST_MODE:-0}"
echo "================================"

# 查找二进制文件路径
BINARY_PATH=""
for candidate in \
    "/usr/bin/${BINARY}" \
    "/usr/local/bin/${BINARY}" \
    "/opt/agentrt/bin/${BINARY}" \
    "/usr/sbin/${BINARY}"; do
    if [[ -x "${candidate}" ]]; then
        BINARY_PATH="${candidate}"
        break
    fi
done

if [[ -z "${BINARY_PATH}" ]]; then
    echo "ERROR: Binary not found: ${BINARY}" >&2
    echo "Searched paths: /usr/bin, /usr/local/bin, /opt/agentrt/bin, /usr/sbin" >&2
    exit 1
fi

echo "Launching: ${BINARY_PATH}"

# 服务特定参数（按各 daemon CLI 语法）
case "${SERVICE_NAME}" in
    gateway_d)
        # gw_cli.c: -p HTTP 端口, -w WebSocket 端口, -c 配置文件（key=value）
        DAEMON_ARGS+=("-p" "${HTTP_PORT}" "-w" "${WS_PORT}")
        if [[ -f "${CONFIG_PATH}" ]]; then
            DAEMON_ARGS+=("-c" "${CONFIG_PATH}")
        fi
        ;;
    llm_d)
        # llm_d 以 model.yaml 为模型清单 SSoT，必须显式传入（否则 registry 为空）
        DAEMON_ARGS+=("--manager" "${AGENTRT_MODEL_CONFIG:-/etc/agentrt/model.yaml}")
        ;;
    *)
        # 其他 daemon 公共 CLI 仅支持 --manager/--tcp/--help
        if [[ -f "${CONFIG_PATH}" ]]; then
            DAEMON_ARGS+=("--manager" "${CONFIG_PATH}")
        fi
        ;;
esac

# 启动 daemon（exec 保留退出码，失败返回非零）
exec "${BINARY_PATH}" "${DAEMON_ARGS[@]}"
