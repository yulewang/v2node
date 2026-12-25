#!/bin/bash

# 颜色定义
red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
plain='\033[0m'

# 检查root
[[ $EUID -ne 0 ]] && echo -e "${red}错误：${plain} 必须使用root用户运行此脚本！\n" && exit 1

# 检查系统版本 (此处简化，逻辑保持一致)
# ... [系统检测逻辑] ...

########################
# 参数解析 (增强版：支持 --key value 和 --key=value)
########################
API_HOST_ARG=""
NODE_ID_ARG=""
API_KEY_ARG=""

# 在脚本最开始就进行解析，确保变量全局可用
while [[ $# -gt 0 ]]; do
    case "$1" in
        --api-host)
            API_HOST_ARG="$2"; shift 2 ;;
        --api-host=*)
            API_HOST_ARG="${1#*=}"; shift ;;
        --node-id)
            NODE_ID_ARG="$2"; shift 2 ;;
        --node-id=*)
            NODE_ID_ARG="${1#*=}"; shift ;;
        --api-key)
            API_KEY_ARG="$2"; shift 2 ;;
        --api-key=*)
            API_KEY_ARG="${1#*=}"; shift ;;
        *)
            shift ;;
    esac
done

# 打印调试信息 (你可以根据需要删掉这几行)
echo "--- 调试参数信息 ---"
echo "Host: ${API_HOST_ARG}"
echo "ID:   ${NODE_ID_ARG}"
echo "Key:  ${API_KEY_ARG}"
echo "--------------------"

# 架构检测
arch=$(uname -m)
case $arch in
    x86_64|x64|amd64) arch="64" ;;
    aarch64|arm64) arch="arm64-v8a" ;;
    *) arch="64" ;;
esac

install_base() {
    # 强制创建配置和日志文件夹
    mkdir -p /etc/v2node /var/log/v2node
    if [[ -f /etc/debian_version ]]; then
        apt-get update && apt-get install -y wget curl unzip tar pv logrotate
    elif [[ -f /etc/redhat-release ]]; then
        yum install -y wget curl unzip tar epel-release pv logrotate
    elif [[ -f /etc/alpine-release ]]; then
        apk add --no-cache wget curl unzip tar pv logrotate
    fi
}

setup_v2node_logrotate() {
    mkdir -p /var/log/v2node /etc/logrotate.d
    cat > /etc/logrotate.d/v2node <<'EOF'
/var/log/v2node/*.log {
    daily
    maxsize 50M
    rotate 3
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
EOF
    chmod 644 /etc/logrotate.d/v2node

    # 每小时检查一次，防止高并发下日志在每日轮转前暴涨撑爆磁盘
    if [[ -d /etc/cron.hourly ]]; then
        cat > /etc/cron.hourly/v2node-logrotate <<'EOF'
#!/bin/sh
/usr/sbin/logrotate /etc/logrotate.d/v2node >/dev/null 2>&1 || true
EOF
        chmod 755 /etc/cron.hourly/v2node-logrotate
    fi
    echo -e "${green}已配置 v2node 日志轮转限制: /etc/logrotate.d/v2node (单文件上限 50M x 保留 3 份压缩)${plain}"
}

generate_v2node_config() {
    # 再次确保文件夹存在
    mkdir -p /etc/v2node /var/log/v2node
    
    echo -e "${yellow}正在写入配置文件...${plain}"
    cat > /etc/v2node/config.json <<EOF
{
    "Log": {
        "Level": "warning",
        "Output": "/var/log/v2node/error.log",
        "Access": "/var/log/v2node/access.log"
    },
    "Nodes": [
        {
            "ApiHost": "${API_HOST_ARG}",
            "NodeID": ${NODE_ID_ARG},
            "ApiKey": "${API_KEY_ARG}",
            "Timeout": 15
        }
    ]
}
EOF
    chmod 600 /etc/v2node/config.json
    # 适配自定义逻辑的 dns.json
    if [[ ! -f /etc/v2node/dns.json ]]; then
        echo '{"servers":["localhost"]}' > /etc/v2node/dns.json
    fi
    echo -e "${green}配置文件生成成功: /etc/v2node/config.json${plain}"
}

ensure_default_config_template() {
    mkdir -p /etc/v2node /var/log/v2node
    if [[ ! -f /etc/v2node/config.json ]]; then
        cat > /etc/v2node/config.json <<'EOF'
{
    "Log": {
        "Level": "warning",
        "Output": "/var/log/v2node/error.log",
        "Access": "/var/log/v2node/access.log"
    },
    "Nodes": [
        {
            "ApiHost": "https://your-panel-domain.com",
            "NodeID": 1,
            "ApiKey": "your-api-key",
            "Timeout": 15
        }
    ]
}
EOF
        chmod 600 /etc/v2node/config.json
        echo -e "${yellow}已创建默认配置模板: /etc/v2node/config.json（请填入实际 ApiHost / NodeID / ApiKey）${plain}"
    fi
    if [[ ! -f /etc/v2node/dns.json ]]; then
        echo '{"servers":["localhost"]}' > /etc/v2node/dns.json
    fi
}

install_v2node() {
    local repo="yulewang/v2node"
    mkdir -p /usr/local/v2node /etc/v2node /var/log/v2node
    cd /usr/local/v2node

    # 获取版本
    last_version=$(curl -Ls "https://api.github.com/repos/${repo}/releases/latest" | grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/')
    [[ -z "$last_version" ]] && { echo "获取版本失败"; exit 1; }
    echo -e "${green}获取版本成功${last_version}${plain}"

    # 下载与解压
    wget -qO v2node-linux.zip "https://github.com/${repo}/releases/download/${last_version}/v2node-linux-${arch}.zip"
    unzip -o v2node-linux.zip && rm -f v2node-linux.zip
    chmod +x v2node
    cp -f geoip.dat geosite.dat /etc/v2node/ 2>/dev/null

    # 配置 logrotate 防磁盘爆满
    setup_v2node_logrotate

    # Systemd 服务
    if [[ ! -f /etc/alpine-release ]]; then
        cat <<EOF > /etc/systemd/system/v2node.service
[Unit]
Description=v2node
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/usr/local/v2node/
ExecStart=/usr/local/v2node/v2node server
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable v2node
    fi

    # 【关键判断】判断变量是否捕获成功
    if [[ -n "$API_HOST_ARG" ]] && [[ -n "$NODE_ID_ARG" ]] && [[ -n "$API_KEY_ARG" ]]; then
        generate_v2node_config
        # 启动服务
        [[ -f /etc/alpine-release ]] && service v2node restart || systemctl restart v2node
    else
        ensure_default_config_template
        echo -e "${yellow}未传入完整 API 参数，已保留/创建默认配置模板。填写后请执行 systemctl restart v2node${plain}"
    fi

    # 下载管理脚本
    curl -o /usr/bin/v2node -Ls "https://raw.githubusercontent.com/${repo}/yulewang-patch-1/script/v2node.sh"
    chmod +x /usr/bin/v2node
}

# 流程开始
install_base
install_v2node
