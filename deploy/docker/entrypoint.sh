#!/usr/bin/env bash
# Copyright (c) 2026 SPHARX Ltd. All Rights Reserved.
# entrypoint.sh — AgentRT Multi-Daemon Entrypoint
# P1.17: 通过 AGENTRT_SERVICE_NAME 环境变量选择启动对应的 daemon
#
# 支持的 daemon（与 daemons/CMakeLists.txt 安装清单一致，共 14 个）:
#   gateway_d llm_d tool_d monit_d sched_d market_d channel_d notify_d
#   mem_d agent_d a2a_d think_d maths_d supervisor_d
# corekern/coreloopthree/taskflow/memory 为链接库（原子），无独立可执行文件。

set -euo pipefail

SERVICE_NAME="${AGENTRT_SERVICE_NAME:-gateway_d}"
CONFIG_PATH="${AGENTRT_CONFIG_PATH:-}"
HTTP_PORT="${AGENTRT_HTTP_PORT:-2027}"
WS_PORT="${AGENTRT_WS_PORT:-2028}"
SERVICE_PORT="${AGENTRT_SERVICE_PORT:-${HTTP_PORT}}"
DAEMON_ARGS=()
SUPPORTED_DAEMONS="gateway_d llm_d tool_d monit_d sched_d market_d channel_d notify_d mem_d agent_d a2a_d think_d maths_d supervisor_d"

# 根据服务名选择二进制文件（与 agentrt CMake add_executable/install 目标一致）
BINARY=""

case " ${SUPPORTED_DAEMONS} " in
    *" ${SERVICE_NAME} "*)
        BINARY="${SERVICE_NAME}"
        ;;
    *)
        echo "ERROR: Unknown or non-daemon service name: ${SERVICE_NAME}" >&2
        echo "Supported daemon services: ${SUPPORTED_DAEMONS}" >&2
        exit 1
        ;;
esac

# 显式指定的配置必须存在；未指定时按服务约定探测默认位置。
if [[ -n "${CONFIG_PATH}" && ! -f "${CONFIG_PATH}" ]]; then
    echo "ERROR: Explicit config not found: ${CONFIG_PATH}" >&2
    exit 1
fi
if [[ -z "${CONFIG_PATH}" ]]; then
    for candidate in \
        "/etc/agentrt/gateway.yaml" \
        "/app/config/gateway.yaml" \
        "/etc/agentrt/agentrt.yaml" \
        "/app/config/agentrt.yaml"; do
        if [[ -f "${candidate}" ]]; then
            CONFIG_PATH="${candidate}"
            break
        fi
    done
fi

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
    "${AGENTRT_BIN_DIR:+${AGENTRT_BIN_DIR}/${BINARY}}" \
    "/app/bin/${BINARY}" \
    "/usr/bin/${BINARY}" \
    "/usr/local/bin/${BINARY}" \
    "/opt/agentrt/bin/${BINARY}" \
    "/usr/sbin/${BINARY}"; do
    if [[ -n "${candidate}" && -x "${candidate}" ]]; then
        BINARY_PATH="${candidate}"
        break
    fi
done

if [[ -z "${BINARY_PATH}" ]]; then
    echo "ERROR: Binary not found: ${BINARY}" >&2
    echo "Searched paths: /app/bin, /usr/bin, /usr/local/bin, /opt/agentrt/bin, /usr/sbin" >&2
    exit 1
fi
if [[ -n "${CONFIG_PATH}" ]]; then
    echo "  Config:     ${CONFIG_PATH}"
else
    echo "  Config:     (built-in defaults)"
fi

echo "Launching: ${BINARY_PATH}"

# 服务特定参数（按各 daemon CLI 语法）
case "${SERVICE_NAME}" in
    gateway_d)
        # gw_cli.c: -p HTTP 端口, -w WebSocket 端口, -c 配置文件（key=value）
        DAEMON_ARGS+=("-p" "${HTTP_PORT}" "-w" "${WS_PORT}")
        if [[ -n "${CONFIG_PATH}" ]]; then
            DAEMON_ARGS+=("-c" "${CONFIG_PATH}")
        fi
        ;;
    llm_d)
        # llm_d 以 model.yaml 为模型清单 SSoT，必须显式传入（否则 registry 为空）
        MODEL_CONFIG="${AGENTRT_MODEL_CONFIG:-}"
        if [[ -z "${MODEL_CONFIG}" ]]; then
            for candidate in "/etc/agentrt/model.yaml" "/app/config/model.yaml"; do
                if [[ -f "${candidate}" ]]; then
                    MODEL_CONFIG="${candidate}"
                    break
                fi
            done
        fi
        if [[ -z "${MODEL_CONFIG}" || ! -f "${MODEL_CONFIG}" ]]; then
            echo "ERROR: model config missing (set AGENTRT_MODEL_CONFIG)" >&2
            exit 1
        fi
        DAEMON_ARGS+=("--manager" "${MODEL_CONFIG}")
        ;;
    *)
        # 其他 daemon 公共 CLI 仅支持 --manager/--tcp/--help
        if [[ -n "${CONFIG_PATH}" ]]; then
            DAEMON_ARGS+=("--manager" "${CONFIG_PATH}")
        fi
        ;;
esac

# 启动 daemon（exec 保留退出码，失败返回非零）
exec "${BINARY_PATH}" "${DAEMON_ARGS[@]}"
