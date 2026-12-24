#!/usr/bin/env bash
# Copyright (c) 2026 SPHARX Ltd. All Rights Reserved.
# AgentRT 模型拉取层（airy-local model）测试
# 离线树外测试：假 gguf bundle + 动态生成模型 pin，零网络依赖。
# 覆盖：bundle 安装、幂等两连跑、毒件 fail-closed、size 漂移重对账、
#       remove 净退回退、list 两态、status 模型条目可见、未知名拒绝。

AGENTRT_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./test_framework.sh
source "$AGENTRT_TEST_DIR/test_framework.sh"

AIRY_LOCAL_BIN="${AGENTRT_SCRIPTS_DIR}/bin/airy-local"

# source 被测 CLI（入口 guard 保证 main 不执行，仅加载函数供直测）
# shellcheck source=../bin/airy-local
source "$AIRY_LOCAL_BIN"

###############################################################################
# 夹具：假 gguf 工件 + 动态模型 pin
###############################################################################

FIXTURE_ROOT=""
MODEL_ASSET=""
MODEL_SIZE=""
MODEL_SHA=""
MODEL_PIN=""

write_model_pin() {
    local pin_file="$1" size="$2" sha="$3"
    {
        echo "version|1"
        echo "model|test-model|${MODEL_ASSET}|${size}|${sha}"
        echo "mem|test-model|3G"
        echo "mirror|broken|file:///nonexistent-airymax-model-test/{asset}"
    } > "$pin_file"
}

cleanup_fixture() {
    if [[ -n "$FIXTURE_ROOT" && -d "$FIXTURE_ROOT" ]]; then
        rm -rf "$FIXTURE_ROOT"
    fi
}

setup_fixture() {
    cleanup_fixture
    FIXTURE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/airy_model_test_XXXXXX")"
    mkdir -p "${FIXTURE_ROOT}/bundle"

    MODEL_ASSET="test-model-Q8_0.gguf"
    # 假 gguf：magic 头 + 随机体（实际格式由 llama-server 冒烟负责，此处仅测链路）
    { printf 'GGUF'; head -c 2041 /dev/urandom; } > "${FIXTURE_ROOT}/payload.raw"
    cp "${FIXTURE_ROOT}/payload.raw" "${FIXTURE_ROOT}/bundle/${MODEL_ASSET}"

    MODEL_SIZE="$(fetch_file_size "${FIXTURE_ROOT}/payload.raw")"
    MODEL_SHA="$(fetch_sha256_of "${FIXTURE_ROOT}/payload.raw")"

    MODEL_PIN="${FIXTURE_ROOT}/models.list"
    write_model_pin "$MODEL_PIN" "$MODEL_SIZE" "$MODEL_SHA"
}

run_airy_local() {
    local home="$1"
    shift
    (
        export AIRY_HOME="$home"
        export AIRY_LOCAL_MODEL_BUNDLE="${FIXTURE_ROOT}/bundle"
        export AIRY_LOCAL_MODEL_PIN="$MODEL_PIN"
        "$AIRY_LOCAL_BIN" "$@"
    )
}

###############################################################################
# 用例
###############################################################################

test_model_install_from_bundle() {
    local home="${FIXTURE_ROOT}/home1"
    run_airy_local "$home" model install test-model
    assert_equal "0" "$?" "model install from bundle should succeed"

    local target="${home}/local/models/${MODEL_ASSET}"
    assert_file_exists "$target"

    local registry="${home}/local/models/installed.env"
    assert_file_exists "$registry"
    assert_equal "$MODEL_SHA" "$(airy_config_get "$registry" model.test-model.sha256)" "registry sha256 should match pin"
    assert_equal "$MODEL_SIZE" "$(airy_config_get "$registry" model.test-model.size)" "registry size should match pin"
    assert_equal "$MODEL_ASSET" "$(airy_config_get "$registry" model.test-model.asset)" "registry asset should match pin"
    assert_equal "3G" "$(airy_config_get "$registry" model.test-model.mem)" "registry mem should carry the pin footprint"

    local list_out
    list_out="$(run_airy_local "$home" model list)"
    assert_contains "$list_out" "test-model [user/installed]" "list should show installed state"
}

test_model_install_idempotent() {
    local home="${FIXTURE_ROOT}/home2"
    run_airy_local "$home" model install test-model
    assert_equal "0" "$?" "first install should succeed"

    local status_first
    status_first="$(run_airy_local "$home" model list)"

    run_airy_local "$home" model install test-model
    assert_equal "0" "$?" "second install should be idempotent success"

    local status_second
    status_second="$(run_airy_local "$home" model list)"
    assert_equal "$status_first" "$status_second" "two consecutive installs must converge to the same state"
}

test_model_bad_sha_fail_closed() {
    local home="${FIXTURE_ROOT}/home3"
    local bad_pin="${FIXTURE_ROOT}/bad-sha.list"
    write_model_pin "$bad_pin" "$MODEL_SIZE" "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef"

    local rc=0
    (
        export AIRY_HOME="$home"
        export AIRY_LOCAL_MODEL_BUNDLE="${FIXTURE_ROOT}/bundle"
        export AIRY_LOCAL_MODEL_PIN="$bad_pin"
        "$AIRY_LOCAL_BIN" model install test-model
    ) || rc=$?
    assert_false "[[ ${rc} -eq 0 ]]" "poisoned model artifact must be refused"

    assert_false "[[ -f ${home}/local/models/${MODEL_ASSET} ]]" "poisoned artifact must not land"
    assert_false "[[ -n \"$(find ${home}/local/tmp -name '*.part' 2>/dev/null)\" ]]" "no .part residue allowed"
}

test_model_size_drift_reconciles() {
    local home="${FIXTURE_ROOT}/home4"
    run_airy_local "$home" model install test-model
    assert_equal "0" "$?" "initial install should succeed"

    # pin size 漂移：幂等不得早退，重对账走下载路径且无源可用，保旧工件
    local drifted_pin="${FIXTURE_ROOT}/drifted.list"
    write_model_pin "$drifted_pin" "$((MODEL_SIZE + 1))" "$MODEL_SHA"

    local rc=0
    (
        export AIRY_HOME="$home"
        export AIRY_LOCAL_MODEL_BUNDLE="${FIXTURE_ROOT}/bundle"
        export AIRY_LOCAL_MODEL_PIN="$drifted_pin"
        "$AIRY_LOCAL_BIN" model install test-model
    ) || rc=$?
    assert_false "[[ ${rc} -eq 0 ]]" "size drift must trigger reconciliation, not early exit"

    assert_true "[[ -f ${home}/local/models/${MODEL_ASSET} ]]" "old model artifact must be preserved on failed reconciliation"
}

test_model_remove_reverts() {
    local home="${FIXTURE_ROOT}/home5"
    run_airy_local "$home" model install test-model
    assert_equal "0" "$?" "install before remove should succeed"

    run_airy_local "$home" model remove test-model
    assert_equal "0" "$?" "remove should succeed"

    assert_false "[[ -f ${home}/local/models/${MODEL_ASSET} ]]" "artifact must be deleted on remove"
    local registry="${home}/local/models/installed.env"
    assert_equal "" "$(airy_config_get "$registry" model.test-model.sha256)" "registry entry must be deleted on remove"
    assert_equal "" "$(airy_config_get "$registry" model.test-model.mem)" "registry footprint must be deleted on remove"

    local list_out
    list_out="$(run_airy_local "$home" model list)"
    assert_contains "$list_out" "test-model [user/available]" "list should fall back to available after remove"
}

test_model_curated_catalog_visible() {
    local home="${FIXTURE_ROOT}/home8"
    local out alias_out
    out="$(run_airy_local "$home" model list)"
    assert_contains "$out" "qwen3.5-9b [curated/available]" "curated catalog should list shipped presets"
    assert_contains "$out" "args: -t 12" "curated preset should expose optimized args"
    assert_contains "$out" "qwen4-35b-a3b-q4km [curated/available]" "curated catalog should list Qwen4-35B-A3B"
    assert_contains "$out" "2 shard(s)" "Qwen4 entry should expose its two-shard layout"
    assert_contains "$out" "mem: 40G" "curated preset should expose footprint declaration"
    alias_out="$(run_airy_local "$home" list)"
    assert_equal "$out" "$alias_out" "airy-local list alias should match model list output"
}

test_model_user_layer_overrides_curated() {
    local home="${FIXTURE_ROOT}/home9"
    local override="${FIXTURE_ROOT}/override.list"
    {
        echo "version|1"
        echo "model|qwen3.5-9b|Qwen3.5-9B-Q4_K_M.gguf|1|deadbeef"
        echo "args|qwen3.5-9b|-t 4"
    } > "$override"

    local out
    out="$(AIRY_LOCAL_MODEL_PIN="$override" AIRY_HOME="$home" "$AIRY_LOCAL_BIN" model list)"
    assert_contains "$out" "args: -t 4" "user layer must override curated args"

    local count
    count="$(printf '%s\n' "$out" | grep -c '^qwen3.5-9b ' || true)"
    assert_equal "1" "$count" "shadowed entry must be listed exactly once"
}

test_model_use_switches_active() {
    local home="${FIXTURE_ROOT}/home10"
    run_airy_local "$home" model install test-model
    assert_equal "0" "$?" "install should succeed"

    local registry="${home}/local/models/installed.env"
    assert_equal "test-model" "$(airy_config_get "$registry" active_model)" "first installed model should become active"

    # 伪组件 + 第二件已安装模型：验证 use 切换与声明片段 ARGS 收敛
    local comp="${home}/local/llamacpp"
    mkdir -p "${comp}/bin"
    cp /bin/sh "${comp}/bin/llama-server"
    airy_config_set "${comp}/installed.env" "server" "${comp}/bin/llama-server"
    : > "${home}/local/models/alt.gguf"
    airy_config_set "$registry" "model.alt-model.asset" "alt.gguf"
    airy_config_set "$registry" "model.alt-model.args" "-t 3"

    run_airy_local "$home" model use alt-model
    assert_equal "0" "$?" "model use on installed model should succeed"
    assert_equal "alt-model" "$(airy_config_get "$registry" active_model)" "active_model should switch"

    local frag="${home}/config/managed.d/llamacpp.env"
    assert_contains "$(airy_config_get "$frag" AIRYRT_MANAGED_ARGS)" "-t 3" "declaration should carry active model args"

    local rc=0
    run_airy_local "$home" model use no-such-model || rc=$?
    assert_false "[[ ${rc} -eq 0 ]]" "model use on uninstalled model must fail closed"
}

test_model_multishard_install_and_remove() {
    local home="${FIXTURE_ROOT}/home11"
    local pin="${FIXTURE_ROOT}/shards.list"
    local a1="parts/shard-model-00001-of-00002.gguf"
    local a2="parts/shard-model-00002-of-00002.gguf"
    mkdir -p "${FIXTURE_ROOT}/bundle/parts"
    { printf 'GGUF'; head -c 1023 /dev/urandom; } > "${FIXTURE_ROOT}/bundle/${a1}"
    { printf 'GGUF'; head -c 2047 /dev/urandom; } > "${FIXTURE_ROOT}/bundle/${a2}"
    local s1 s2 h1 h2
    s1="$(fetch_file_size "${FIXTURE_ROOT}/bundle/${a1}")"
    h1="$(fetch_sha256_of "${FIXTURE_ROOT}/bundle/${a1}")"
    s2="$(fetch_file_size "${FIXTURE_ROOT}/bundle/${a2}")"
    h2="$(fetch_sha256_of "${FIXTURE_ROOT}/bundle/${a2}")"
    {
        echo "version|1"
        echo "model|shard-model|${a1}|${s1}|${h1}"
        echo "shard|shard-model|${a2}|${s2}|${h2}"
        echo "mem|shard-model|40G"
        echo "mirror|broken|file:///nonexistent-airymax-model-test/{asset}"
    } > "$pin"

    local rc=0
    (
        export AIRY_HOME="$home"
        export AIRY_LOCAL_MODEL_BUNDLE="${FIXTURE_ROOT}/bundle"
        export AIRY_LOCAL_MODEL_PIN="$pin"
        "$AIRY_LOCAL_BIN" model install shard-model
    ) || rc=$?
    assert_equal "0" "$rc" "multi-shard install should succeed"
    assert_true "[[ -f ${home}/local/models/${a1} ]]" "primary shard should land"
    assert_true "[[ -f ${home}/local/models/${a2} ]]" "second shard should land"

    local registry="${home}/local/models/installed.env"
    assert_equal "2" "$(airy_config_get "$registry" model.shard-model.shard.count)" "registry should record shard count"
    assert_equal "$a2" "$(airy_config_get "$registry" model.shard-model.shard.2.asset)" "registry should record second shard asset"
    assert_equal "$s2" "$(airy_config_get "$registry" model.shard-model.shard.2.size)" "registry should record second shard size"
    assert_equal "$h2" "$(airy_config_get "$registry" model.shard-model.shard.2.sha256)" "registry should record second shard sha256"
    assert_equal "shard-model" "$(airy_config_get "$registry" active_model)" "first installed multi-shard model should be active"

    local list_out
    list_out="$(AIRY_LOCAL_MODEL_PIN="$pin" AIRY_HOME="$home" "$AIRY_LOCAL_BIN" model list)"
    assert_contains "$list_out" "shard-model [user/installed]" "list should show installed multi-shard model"
    assert_contains "$list_out" "2 shard(s)" "list should show shard count"

    # active_model 缺失时按声明序回退：不得把 shard.<i>.asset 当成独立模型
    sed -i '/^active_model=/d' "$registry"
    assert_equal "shard-model" "$(AIRY_HOME="$home" airy_local_model_active)" "active fallback must skip shard keys"

    # 任一已登记分片缺失即视为不在位：use 必须拒绝
    rm -f "${home}/local/models/${a2}"
    rc=0
    (
        export AIRY_HOME="$home"
        export AIRY_LOCAL_MODEL_PIN="$pin"
        "$AIRY_LOCAL_BIN" model use shard-model
    ) || rc=$?
    assert_false "[[ ${rc} -eq 0 ]]" "model use must fail when a registered shard is missing"

    # 重装补齐缺失分片：首个分片已在位且校验通过则复用
    rc=0
    (
        export AIRY_HOME="$home"
        export AIRY_LOCAL_MODEL_BUNDLE="${FIXTURE_ROOT}/bundle"
        export AIRY_LOCAL_MODEL_PIN="$pin"
        "$AIRY_LOCAL_BIN" model install shard-model
    ) || rc=$?
    assert_equal "0" "$rc" "reinstall should restore missing shard"
    assert_true "[[ -f ${home}/local/models/${a2} ]]" "second shard should be restored"

    (
        export AIRY_HOME="$home"
        export AIRY_LOCAL_MODEL_PIN="$pin"
        "$AIRY_LOCAL_BIN" model remove shard-model
    )
    assert_equal "0" "$?" "multi-shard remove should succeed"
    assert_false "[[ -f ${home}/local/models/${a1} ]]" "primary shard must be removed"
    assert_false "[[ -f ${home}/local/models/${a2} ]]" "second shard must be removed"
    assert_equal "" "$(airy_config_get "$registry" model.shard-model.shard.count)" "shard count key must be cleared"
    assert_equal "" "$(airy_config_get "$registry" model.shard-model.shard.2.asset)" "shard key must be cleared"
}

test_model_multishard_bad_shard_fail_closed() {
    local home="${FIXTURE_ROOT}/home12"
    local pin="${FIXTURE_ROOT}/shards-bad.list"
    local a1="parts/bad-shard-00001-of-00002.gguf"
    local a2="parts/bad-shard-00002-of-00002.gguf"
    cp "${FIXTURE_ROOT}/bundle/parts/shard-model-00001-of-00002.gguf" "${FIXTURE_ROOT}/bundle/${a1}"
    cp "${FIXTURE_ROOT}/bundle/parts/shard-model-00002-of-00002.gguf" "${FIXTURE_ROOT}/bundle/${a2}"
    local s1 s2 h1
    s1="$(fetch_file_size "${FIXTURE_ROOT}/bundle/${a1}")"
    h1="$(fetch_sha256_of "${FIXTURE_ROOT}/bundle/${a1}")"
    s2="$(fetch_file_size "${FIXTURE_ROOT}/bundle/${a2}")"
    {
        echo "version|1"
        echo "model|bad-shard|${a1}|${s1}|${h1}"
        echo "shard|bad-shard|${a2}|${s2}|deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
        echo "mirror|broken|file:///nonexistent-airymax-model-test/{asset}"
    } > "$pin"

    local rc=0
    (
        export AIRY_HOME="$home"
        export AIRY_LOCAL_MODEL_BUNDLE="${FIXTURE_ROOT}/bundle"
        export AIRY_LOCAL_MODEL_PIN="$pin"
        "$AIRY_LOCAL_BIN" model install bad-shard
    ) || rc=$?
    assert_false "[[ ${rc} -eq 0 ]]" "poisoned extra shard must fail the install"
    assert_false "[[ -f ${home}/local/models/${a1} ]]" "unregistered shards must not land on failure"
    assert_false "[[ -f ${home}/local/models/${a2} ]]" "poisoned shard must not land"
    local registry="${home}/local/models/installed.env"
    assert_equal "" "$(airy_config_get "$registry" model.bad-shard.sha256)" "failed multi-shard install must not register model"
}

test_model_unknown_fatal() {
    local home="${FIXTURE_ROOT}/home6"
    local rc=0
    run_airy_local "$home" model install no-such-model || rc=$?
    assert_false "[[ ${rc} -eq 0 ]]" "unknown model must fail closed"
}

test_model_status_visible() {
    local home="${FIXTURE_ROOT}/home7"
    run_airy_local "$home" model install test-model
    assert_equal "0" "$?" "install should succeed"

    local status_out
    status_out="$(run_airy_local "$home" status)"
    assert_contains "$status_out" "model: test-model" "status should list the registered model entry"
}

run_all_tests() {
    setup_fixture

    local tests=(
        "test_model_install_from_bundle"
        "test_model_install_idempotent"
        "test_model_bad_sha_fail_closed"
        "test_model_size_drift_reconciles"
        "test_model_remove_reverts"
        "test_model_curated_catalog_visible"
        "test_model_user_layer_overrides_curated"
        "test_model_use_switches_active"
        "test_model_multishard_install_and_remove"
        "test_model_multishard_bad_shard_fail_closed"
        "test_model_unknown_fatal"
        "test_model_status_visible"
    )

    echo "=========================================="
    echo "  AgentRT airy-local model Tests"
    echo "=========================================="
    echo ""

    for test in "${tests[@]}"; do
        run_test "$test" "$test"
    done

    cleanup_fixture
    print_test_report
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    run_all_tests
fi
