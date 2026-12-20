#!/bin/sh
#
# @provider: spaceship
# @display: Spaceship
# @key_field: api_key
# @secret_field: api_secret
#

log_info() { echo "[Spaceship] $1" >&2; }
log_ok()   { echo "[Spaceship] ✓ $1" >&2; }
log_err()  { echo "[Spaceship] ✗ $1" >&2; }

ENDPOINT="https://spaceship.dev/api/v1"

# 用法: mddns-spaceship.sh <action> <domain> <sub> <type> [ip] [ttl] [record_id] [key] [secret]
ACTION="$1"; DOMAIN="$2"; SUB="$3"; TYPE="$4"; IP="$5"; TTL="$6"; RECORD_ID="$7"; KEY="$8"; SECRET="$9"

API_KEY="${KEY:-${SPACESHIP_API_KEY}}"
API_SECRET="${SECRET:-${SPACESHIP_API_SECRET}}"

if [ -z "$API_KEY" ] || [ -z "$API_SECRET" ]; then
    echo "错误: 请提供 key 和 secret" >&2
    exit 1
fi

# 检测 HTTP 客户端
if command -v curl >/dev/null 2>&1; then
    HTTP_CLIENT="curl"
elif command -v wget >/dev/null 2>&1; then
    HTTP_CLIENT="wget"
else
    echo "错误: 需要 curl 或 wget" >&2
    exit 1
fi

req() {
    method="$1"; path="$2"; data="$3"
    url="${ENDPOINT}${path}"
    if [ "$HTTP_CLIENT" = "curl" ]; then
        if [ -n "$data" ]; then
            curl -s --connect-timeout 5 --max-time 15 -X "$method" \
                -H "X-Api-Key: $API_KEY" \
                -H "X-Api-Secret: $API_SECRET" \
                -H "Content-Type: application/json" \
                -d "$data" "$url"
        else
            curl -s --connect-timeout 5 --max-time 15 -X "$method" \
                -H "X-Api-Key: $API_KEY" \
                -H "X-Api-Secret: $API_SECRET" \
                "$url"
        fi
    else
        # wget (GNU wget 支持 --header/--method/--body-data)
        if [ -n "$data" ]; then
            wget -q -O - --timeout=15 --tries=1 \
                --header="X-Api-Key: $API_KEY" \
                --header="X-Api-Secret: $API_SECRET" \
                --header="Content-Type: application/json" \
                --method="$method" \
                --body-data="$data" \
                "$url"
        else
            wget -q -O - --timeout=15 --tries=1 \
                --header="X-Api-Key: $API_KEY" \
                --header="X-Api-Secret: $API_SECRET" \
                --method="$method" \
                "$url"
        fi
    fi
}

get_record() {
    domain="$1"; sub="$2"; type="$3"
    rec_name="$sub"; [ -z "$rec_name" ] && rec_name="@"
    log_info "查询记录: ${sub}.${domain} (${type})"
    result=$(req "GET" "/dns/records/${domain}?take=500&skip=0")
    # 请求失败 (网络错误/超时/无响应): 返回非零退出码, 主程序中止本次更新直接重试,
    # 避免误判为"记录不存在"走添加流程
    if [ $? -ne 0 ] || [ -z "$result" ]; then
        log_err "查询请求失败: ${sub}.${domain} (${type}) (网络错误或无响应)"
        exit 1
    fi
    # API 返回错误 (认证失败等): 响应中无 items 字段, 同样中止, 不走添加
    if ! printf '%s' "$result" | grep -q '"items"'; then
        log_err "查询记录失败: ${sub}.${domain} (${type}) API返回错误"
        log_err "API返回: $result"
        exit 1
    fi
    # Spaceship 记录列表不含 id, 只能按 name + type 匹配;
    # group 是内嵌对象, 先剔除再按 } 拆分成单条记录, 避免嵌套结构干扰匹配
    matches=$(printf '%s' "$result" \
        | sed 's/"group":[[:space:]]*{[^}]*}//g' \
        | tr '}' '\n' \
        | grep -F "\"name\":\"${rec_name}\"" \
        | grep -F "\"type\":\"${type}\"")
    item=$(printf '%s' "$matches" | head -n 1)
    val=$(printf '%s' "$item" | grep -o '"address":"[^"]*"' | head -n 1 | cut -d'"' -f4)
    if [ -z "$val" ]; then
        val=$(printf '%s' "$item" | grep -o '"value":"[^"]*"' | head -n 1 | cut -d'"' -f4)
    fi
    if [ -n "$val" ]; then
        log_ok "查询记录成功: ${sub}.${domain} (${type}) -> Value=${val}"
        match_count=$(printf '%s' "$matches" | grep -c .)
        if [ "$match_count" -gt 1 ]; then
            log_info "发现 ${match_count} 条同名同类型记录, 下次更新时自动清理重复项"
        fi
        # 接口不返回记录 ID, 输出占位 ID 满足主程序 "<id> <value>" 输出格式
        echo "0000 $val"
    else
        # API 确认查询成功但无记录: 记录确实不存在, 主程序走添加流程
        log_info "记录不存在: ${sub}.${domain} (${type})"
    fi
}

# 保存记录 (PUT 成功返回 204 空响应体, 失败返回 problem+json 错误体)
# 注意: 该接口对同名同类型的 A/AAAA 记录是"追加", 更新场景必须先调用 delete_records
save_record() {
    domain="$1"; sub="$2"; type="$3"; val="$4"; ttl="$5"
    key="address"
    if [ "$type" = "TXT" ]; then
        key="value"
    fi
    rec_name="$sub"; [ -z "$rec_name" ] && rec_name="@"
    data="{\"force\":true,\"items\":[{\"type\":\"$type\",\"name\":\"$rec_name\",\"ttl\":$ttl,\"$key\":\"$val\"}]}"
    result=$(req "PUT" "/dns/records/${domain}" "$data")
    if [ $? -eq 0 ] && [ -z "$result" ]; then
        return 0
    fi
    [ -n "$result" ] && log_err "API返回: $result"
    return 1
}

add_record() {
    domain="$1"; sub="$2"; type="$3"; val="$4"; ttl="$5"
    log_info "添加记录: ${sub}.${domain} (${type}) -> ${val}"
    if save_record "$domain" "$sub" "$type" "$val" "$ttl"; then
        log_ok "添加记录成功: ${sub}.${domain} (${type}) -> ${val}"
        echo "添加成功"
    else
        log_err "添加记录失败: ${sub}.${domain} (${type}) -> ${val}"
    fi
}

# 删除同名同类型的所有记录
# DELETE 接口要求带上记录值 (A/AAAA 为 address, TXT 为 value), 只给 type+name 会被 400 拒绝,
# 因此先查询现有记录, 再逐条按 type + name + 值 删除
delete_records() {
    domain="$1"; sub="$2"; type="$3"
    rec_name="$sub"; [ -z "$rec_name" ] && rec_name="@"
    key="address"
    if [ "$type" = "TXT" ]; then
        key="value"
    fi
    result=$(req "GET" "/dns/records/${domain}?take=500&skip=0")
    if [ $? -ne 0 ] || [ -z "$result" ] || ! printf '%s' "$result" | grep -q '"items"'; then
        log_err "查询现有记录失败: ${sub}.${domain} (${type})"
        [ -n "$result" ] && log_err "API返回: $result"
        return 1
    fi
    old_values=$(printf '%s' "$result" \
        | sed 's/"group":[[:space:]]*{[^}]*}//g' \
        | tr '}' '\n' \
        | grep -F "\"name\":\"${rec_name}\"" \
        | grep -F "\"type\":\"${type}\"" \
        | grep -o "\"${key}\":\"[^\"]*\"" \
        | cut -d'"' -f4 \
        | sort -u)
    for old in $old_values; do
        del_result=$(req "DELETE" "/dns/records/${domain}" "[{\"type\":\"$type\",\"name\":\"$rec_name\",\"$key\":\"$old\"}]")
        if [ $? -ne 0 ] || [ -n "$del_result" ]; then
            log_err "删除旧记录失败: ${sub}.${domain} (${type}) -> ${old}"
            [ -n "$del_result" ] && log_err "API返回: $del_result"
            return 1
        fi
    done
    return 0
}

update_record() {
    domain="$1"; sub="$2"; type="$3"; val="$4"; ttl="$5"
    log_info "更新记录: ${sub}.${domain} (${type}) -> ${val}"
    # Spaceship 保存接口对同名同类型的 A/AAAA 记录是追加上一条, 不是覆盖,
    # 直接 PUT 会导致每次更新多出一条记录, 必须先按 type + name 删掉旧记录
    if ! delete_records "$domain" "$sub" "$type"; then
        log_err "更新记录失败: ${sub}.${domain} (${type}) -> ${val} 删除旧记录失败"
        return 1
    fi
    if save_record "$domain" "$sub" "$type" "$val" "$ttl"; then
        log_ok "更新记录成功: ${sub}.${domain} (${type}) -> ${val}"
        echo "更新成功"
    else
        log_err "更新记录失败: ${sub}.${domain} (${type}) -> ${val}"
    fi
}

delete_record() {
    domain="$1"; sub="$2"; type="$3"
    log_info "删除记录: ${sub}.${domain} (${type})"
    if delete_records "$domain" "$sub" "$type"; then
        log_ok "删除记录成功: ${sub}.${domain} (${type})"
        echo "删除成功"
    else
        log_err "删除记录失败: ${sub}.${domain} (${type})"
    fi
}

case "$ACTION" in
    get)    get_record "$DOMAIN" "$SUB" "$TYPE" ;;
    add)    add_record "$DOMAIN" "$SUB" "$TYPE" "$IP" "$TTL" ;;
    update) update_record "$DOMAIN" "$SUB" "$TYPE" "$IP" "$TTL" "$RECORD_ID" ;;
    delete) delete_record "$DOMAIN" "$SUB" "$TYPE" ;;
    *)      echo "用法: $0 {get|add|update|delete} <参数...>" >&2; exit 1 ;;
esac
